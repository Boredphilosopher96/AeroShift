import Common
import Foundation

/// Decides whether a change of the native focus should be followed.
///
/// The native focus changes either because the user clicked/cmd-tabbed/launched something, or because we requested it.
/// In the latter case macOS reports it with a delay. If by that time a newer command has already moved the focus somewhere
/// else, then following the outdated report would undo the newer command.
struct NativeFocusTracker {
    static let echoTimeoutNs: UInt64 = 1_000_000_000

    private var lastKnownWindowId: UInt32? = nil
    private var requests: [UInt32: UInt64] = [:]

    mutating func didRequest(_ windowId: UInt32, at nowNs: UInt64) { requests[windowId] = nowNs + Self.echoTimeoutNs }

    /// Whatever is focused after the click is what the user wants
    mutating func didClick() { requests = [:] }

    func isPending(_ windowId: UInt32) -> Bool { requests[windowId] != nil }

    mutating func shouldFollow(_ windowId: UInt32?, at nowNs: UInt64) -> Bool {
        requests = requests.filter { $0.value >= nowNs }
        let isEcho = windowId.map { requests.removeValue(forKey: $0) != nil } ?? false
        if windowId == lastKnownWindowId { return false }
        lastKnownWindowId = windowId
        return windowId != nil && !isEcho
    }
}

@MainActor private var lastKnownNativeFocusedPid: pid_t? = nil
@MainActor private var tracker = NativeFocusTracker()

@MainActor func nativeFocusWasRequested(_ windowId: UInt32) { tracker.didRequest(windowId, at: DispatchTime.now().uptimeNanoseconds) }
@MainActor func nativeFocusTrackerDidClick() { tracker.didClick() }
@MainActor func isNativeFocusRequestPending(_ windowId: UInt32) -> Bool { tracker.isPending(windowId) }

/// The data should flow (from nativeFocused to focused) and
///                      (from nativeFocused to lastKnownWindowId)
/// Alternative names: takeFocusFromMacOs, syncFocusFromMacOs
@MainActor func updateFocusCache(_ nativeFocused: Window?) {
    if nativeFocused?.parent is MacosPopupWindowsContainer {
        return
    }
    if tracker.shouldFollow(nativeFocused?.windowId, at: DispatchTime.now().uptimeNanoseconds) {
        _ = nativeFocused?.focusWindow()
    }
    nativeFocused?.macAppUnsafe.lastNativeFocusedWindowId = nativeFocused?.windowId
}

/// Must be used by all sessions
@MainActor func syncFocusFromMacOs() async throws {
    let generation = focusGeneration
    let nativeFocus = try await getNativeFocus()
    if let nativeFocus, nativeFocus.isGuess && nativeFocus.pid == lastKnownNativeFocusedPid { return } // Nothing new is known
    let nativeFocused = nativeFocus?.window
    if let nativeFocused { try await debugWindowsIfRecording(nativeFocused) }
    // A concurrent session might have changed the focus while we were waiting for the app to respond.
    // Then what we have is older than what the user has just asked for
    if generation == focusGeneration {
        lastKnownNativeFocusedPid = nativeFocus?.pid
        updateFocusCache(nativeFocused)
    }
}
