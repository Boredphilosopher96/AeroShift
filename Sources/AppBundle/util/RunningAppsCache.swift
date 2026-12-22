import AppKit

/// Everything in NSRunningApplication (processIdentifier, activationPolicy, even isEqual) may be a blocking round trip to
/// LaunchServices, and NSWorkspace returns new objects without any cached data every time. Finding regular apps among all
/// the processes of the system used to take most of the refresh session time.
struct ExpiringCache<Value> {
    let maxAgeNs: UInt64
    private var entry: (value: Value, timestampNs: UInt64)? = nil

    init(maxAgeNs: UInt64) { self.maxAgeNs = maxAgeNs }

    mutating func get(at nowNs: UInt64, _ query: () -> Value) -> Value {
        if let entry, nowNs >= entry.timestampNs, nowNs - entry.timestampNs <= maxAgeNs { return entry.value }
        let value = query()
        entry = (value, nowNs)
        return value
    }

    mutating func invalidate() { entry = nil }
}

/// The cache is invalidated when the list of running apps changes, or when any app is activated.
/// The age is limited only because activation policy may silently change
@MainActor private var regularAppsCache = ExpiringCache<[(app: NSRunningApplication, pid: pid_t)]>(maxAgeNs: 5_000_000_000)
@MainActor private var runningAppsObservation: NSKeyValueObservation? = nil

@MainActor
func invalidateRunningAppsCache() { regularAppsCache.invalidate() }

@MainActor
func getRegularRunningApps() -> [(app: NSRunningApplication, pid: pid_t)] {
    if runningAppsObservation == nil {
        // didLaunchApplicationNotification isn't posted for background apps
        runningAppsObservation = NSWorkspace.shared.observe(\.runningApplications) { _, _ in
            _ = Task { @MainActor in invalidateRunningAppsCache() }
        }
    }
    return regularAppsCache.get(at: DispatchTime.now().uptimeNanoseconds) {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .map { ($0, $0.processIdentifier) }
    }
}
