import ApplicationServices
import Common
import Foundation

/// How long a single AX request is allowed to block. The macOS default is 6 seconds, which is enough for one hung app to
/// freeze window management altogether
let axMessagingTimeoutSeconds: Float = 1

private let slowFailureThresholdNs: UInt64 = 250_000_000
private let minBackoffNs: UInt64 = 2_000_000_000
private let maxBackoffNs: UInt64 = 30_000_000_000

/// Circuit breaker for AX requests of a single app.
///
/// - When a request times out, the app is hung. Reads fail immediately until the backoff expires instead of blocking for one more timeout
/// - When all the retries fail quickly, the subsequent requests aren't retried until the backoff expires
struct AxAppHealth {
    enum Mode: Equatable { case healthy, dontRetry, unresponsive }

    private(set) var mode: Mode = .healthy
    private(set) var backoffDeadlineNs: UInt64 = 0
    private var backoffNs: UInt64 = 0

    mutating func currentMode(at nowNs: UInt64) -> Mode {
        if mode != .healthy && nowNs >= backoffDeadlineNs { mode = .healthy } // Let one request probe the app
        return mode
    }

    /// Returns the backoff if it has just started. The app must be refreshed after it expires, because some data might be missed
    ///
    /// A successful request intentionally doesn't stop the backoff. Some apps persistently fail only a subset of requests
    mutating func recordTransientFailure(at nowNs: UInt64, tookNs: UInt64) -> UInt64? {
        let newMode: Mode = Self.isTimeout(tookNs: tookNs) ? .unresponsive : .dontRetry
        if mode == newMode { return nil }
        let isCalm = nowNs > backoffDeadlineNs + maxBackoffNs
        backoffNs = isCalm ? minBackoffNs : min(max(backoffNs * 2, minBackoffNs), maxBackoffNs)
        backoffDeadlineNs = nowNs + backoffNs
        mode = newMode
        return backoffNs
    }

    static func isTimeout(tookNs: UInt64) -> Bool { tookNs >= slowFailureThresholdNs }
}

/// Every app has its own dedicated thread, that's why it's enough to keep the state in the thread
private final class AxAppThreadState {
    var health = AxAppHealth()
    var geometryGeneration: UInt64 = 0
}

private let axAppThreadStateKey = "aeroshift.axAppThreadState"

/// Changes every time any window of the app of the current thread is moved or resized
var axAppGeometryGeneration: UInt64 { currentThreadState?.geometryGeneration ?? 0 }
func axAppGeometryDidChange() { currentThreadState?.geometryGeneration += 1 }

private var currentThreadState: AxAppThreadState? {
    guard axTaskLocalAppThreadToken != nil else { return nil }
    let dict = Thread.current.threadDictionary
    if let existing = dict[axAppThreadStateKey] as? AxAppThreadState { return existing }
    let new = AxAppThreadState()
    dict[axAppThreadStateKey] = new
    return new
}

/// Must be used for all AX reads
func axRead<T>(_ query: () -> AxQueryResult<T>, fallback: @autoclosure () -> T) -> AxQueryResult<T> {
    guard let box = currentThreadState else { return retryTransientAxFailures(query) }
    let mode = box.health.currentMode(at: DispatchTime.now().uptimeNanoseconds)
    if mode == .unresponsive { return AxQueryResult(status: .cannotComplete, value: fallback()) }

    var lastAttemptNs: UInt64 = 0
    let result = retryTransientAxFailures(attempts: mode == .dontRetry ? 1 : transientAxRetryAttemptCount) {
        let start = DispatchTime.now().uptimeNanoseconds
        defer { lastAttemptNs = DispatchTime.now().uptimeNanoseconds - start }
        return query()
    }
    if result.status.isTransientAxFailure,
       let backoffNs = box.health.recordTransientFailure(at: DispatchTime.now().uptimeNanoseconds, tookNs: lastAttemptNs),
       let pid = axTaskLocalAppThreadToken?.pid
    {
        // We might have missed some updates in the meantime
        DispatchQueue.global().asyncAfter(deadline: .now() + .nanoseconds(Int(backoffNs))) {
            ObserverIngress.publish(kind: .appRecoveryProbe, pid: pid, windowId: nil)
        }
    }
    return result
}

func initAxMessagingTimeout() {
    // Setting timeout for the system wide element changes the default for the whole process
    AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), axMessagingTimeoutSeconds)
}
