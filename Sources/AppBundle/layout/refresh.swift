import AppKit
import Common

@MainActor
private var activeRefreshTask: Task<(), any Error>? = nil
@MainActor
private var activeRefreshId: UniqueToken? = nil
@MainActor
private var isAppBundleTerminating = false

@MainActor
func scheduleCancellableCompleteRefreshSession(
    _ event: RefreshSessionEvent,
    optimisticallyPreLayoutWorkspaces: Bool = false,
) {
    runIfAppBundleIsActive {
        activeRefreshTask?.cancel()
        let id = UniqueToken()
        activeRefreshId = id
        activeRefreshTask = Task { @MainActor in
            defer {
                if activeRefreshId == id { // Don't touch the newer task
                    activeRefreshTask = nil
                    activeRefreshId = nil
                }
            }
            try checkCancellation()
            await runHeavyCompleteRefreshSession(
                event,
                cancellable: true,
                optimisticallyPreLayoutWorkspaces: optimisticallyPreLayoutWorkspaces,
            )
        }
    }
}

@MainActor
func runHeavyCompleteRefreshSession(
    _ event: RefreshSessionEvent,
    cancellable: Bool,
    layoutWorkspaces shouldLayoutWorkspaces: Bool = true,
    optimisticallyPreLayoutWorkspaces: Bool = false,
) async {
    let state = signposter.beginInterval(#function, "event: \(event) axTaskLocalAppThreadToken: \(axTaskLocalAppThreadToken?.idForDebug)")
    defer { signposter.endInterval(#function, state) }
    if !TrayMenuModel.shared.isEnabled || !isAccessibilityPermissionStillGranted() { return }
    invalidateMonitorsCache()
    let res = await Result {
        try await runIfAppBundleIsActive {
            try await $refreshSessionEvent.withValue(event) {
                try await $_isStartup.withValue(event.isStartup) {
                    try await syncFocusFromMacOs()

                    if shouldLayoutWorkspaces && optimisticallyPreLayoutWorkspaces { try await layoutWorkspaces() }

                    refreshModel()
                    try await refresh()
                    gcMonitors()
                    if event.isStartup {
                        try await replayStartupWindowDetectedCallbacks()
                    }

                    updateTrayText()
                    SecureInputPanel.refreshIfNeeded()
                    try await normalizeLayoutReason()
                    if shouldLayoutWorkspaces { try await layoutWorkspaces() }
                }
            }
        }
    }
    switch res {
        case .success(()): break
        case .failure(let err as CancellationError): check(cancellable, "Non cancellable refresh session was canceled: \(err) (\(type(of: err)))")
        case .failure(let err): die("Illegal error: \(err)")
    }
}

@MainActor
func runLightSession<T>(
    _ event: RefreshSessionEvent,
    _: RunSessionGuard,
    scheduleFollowupRefresh: Bool = true,
    normalizeLayoutAfterBody: Bool = false,
    normalizeOnlyPid: pid_t? = nil,
    body: @MainActor () async throws -> T,
) async throws -> T {
    let state = signposter.beginInterval(#function, "event: \(event) axTaskLocalAppThreadToken: \(axTaskLocalAppThreadToken?.idForDebug)")
    defer { signposter.endInterval(#function, state) }
    try throwIfAppBundleIsTerminating()
    if !isAccessibilityPermissionStillGranted() { throw CancellationError() }
    invalidateMonitorsCache()
    let didInterruptRefresh = activeRefreshTask != nil
    activeRefreshTask?.cancel() // Give priority to runSession
    activeRefreshTask = nil
    activeRefreshId = nil
    var isFollowupScheduled = false
    defer {
        // Interrupted refresh must be eventually completed, otherwise the updates it was supposed to process are lost
        if didInterruptRefresh && !isFollowupScheduled && activeRefreshTask == nil {
            scheduleCancellableCompleteRefreshSession(event)
        }
    }
    return try await $refreshSessionEvent.withValue(event) {
        try await $_isStartup.withValue(event.isStartup) {
            try await syncFocusFromMacOs()
            let focusBefore = focus.windowOrNil

            refreshModel()
            let result = try await body()
            return try await finishLightSessionIfAppBundleIsActive(returning: result) {
                refreshModel()

                let focusAfter = focus.windowOrNil

                updateTrayText()
                SecureInputPanel.refreshIfNeeded()
                if normalizeLayoutAfterBody {
                    try await normalizeLayoutReason(pid: normalizeOnlyPid)
                }
                try await layoutWorkspaces()
                if focusBefore != focusAfter {
                    focusAfter?.nativeFocus() // syncFocusToMacOs
                }
                if scheduleFollowupRefresh {
                    scheduleCancellableCompleteRefreshSession(event)
                    isFollowupScheduled = true
                }
            }
        }
    }
}

@MainActor
func beginAppBundleTermination() {
    isAppBundleTerminating = true
    activeRefreshTask?.cancel()
    activeRefreshTask = nil
    TrayMenuModel.shared.isEnabled = false
}

@MainActor
private func runIfAppBundleIsActive(_ body: @MainActor () -> Void) {
    if isAppBundleTerminating { return }
    body()
}

@MainActor
private func runIfAppBundleIsActive(_ body: @MainActor () async throws -> Void) async rethrows {
    if isAppBundleTerminating { return }
    try await body()
}

@MainActor
private func finishLightSessionIfAppBundleIsActive<T>(
    returning result: T,
    _ body: @MainActor () async throws -> Void,
) async rethrows -> T {
    if isAppBundleTerminating { return result }
    try await body()
    return result
}

@MainActor
private func throwIfAppBundleIsTerminating() throws {
    if isAppBundleTerminating { throw CancellationError() }
}

@MainActor
func runAppBundleWindowMutation(_ body: @MainActor () -> Void) {
    if isAppBundleTerminating { return }
    body()
}

@MainActor
func runAppBundleWindowMutation(_ body: @MainActor () async throws -> Void) async rethrows {
    if isAppBundleTerminating { return }
    try await body()
}

@MainActor
func resetAppBundleTerminationForTests() {
    if isUnitTest {
        isAppBundleTerminating = false
        activeRefreshTask?.cancel()
        activeRefreshTask = nil
    }
}

struct RunSessionGuard: Sendable {
    @MainActor
    static var isServerEnabled: RunSessionGuard? { TrayMenuModel.shared.isEnabled && !TrayMenuModel.shared.isWaitingForPermission ? forceRun : nil }
    @MainActor
    static func isServerEnabled(orIsEnableCommand command: (any Command)?) -> RunSessionGuard? {
        command is EnableCommand ? .forceRun : .isServerEnabled
    }
    static let forceRun = RunSessionGuard()
    private init() {}
}

@MainActor
func refreshModel() {
    Workspace.garbageCollectUnusedWorkspaces()
    checkOnFocusChangedCallbacks()
    normalizeContainers()
}

@MainActor
private func refresh() async throws {
    // Garbage collect terminated apps and windows before working with all windows
    let mapping = try await MacApp.refreshAllAndGetAliveWindowIds(frontmostAppBundleId: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
    let aliveWindowIds = mapping.values.flatMap(id).toSet()

    for window in MacWindow.allWindows {
        if !aliveWindowIds.contains(window.windowId) {
            window.garbageCollect(skipClosedWindowsCache: false)
        }
    }
    for (app, windowIds) in mapping {
        for windowId in windowIds {
            try await MacWindow.getOrRegister(windowId: windowId, macApp: app)
        }
    }

    // Garbage collect workspaces after apps, because workspaces contain apps.
    Workspace.garbageCollectUnusedWorkspaces()
}

@MainActor
func refreshApp(pid: pid_t) async throws {
    let frontmostAppBundleId = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    let (app, aliveWindowIdsArray) = try await MacApp.refreshAppAndGetAliveWindowIds(pid: pid, frontmostAppBundleId: frontmostAppBundleId)
    let aliveWindowIds = aliveWindowIdsArray.toSet()

    for window in MacWindow.allWindows where window.macApp.pid == pid && !aliveWindowIds.contains(window.windowId) {
        window.garbageCollect(skipClosedWindowsCache: false)
    }
    if let app {
        for windowId in aliveWindowIds {
            try await MacWindow.getOrRegister(windowId: windowId, macApp: app)
        }
    }
    Workspace.garbageCollectUnusedWorkspaces()
}

enum OptimalHideCorner {
    case bottomLeftCorner, bottomRightCorner
}

@MainActor
private func layoutWorkspaces() async throws {
    if !TrayMenuModel.shared.isEnabled {
        for workspace in Workspace.all {
            workspace.allLeafWindowsRecursive.forEach { ($0 as! MacWindow).unhideFromCorner() } // todo as!
            try await workspace.layoutWorkspace() // Unhide tiling windows from corner
        }
        return
    }
    let monitors = monitors
    var monitorToOptimalHideCorner: [CGPoint: OptimalHideCorner] = [:]
    for monitor in monitors {
        let xOff = monitor.width * 0.1
        let yOff = monitor.height * 0.1
        // brc = bottomRightCorner
        let brc1 = monitor.rect.bottomRightCorner + CGPoint(x: 2, y: -yOff)
        let brc2 = monitor.rect.bottomRightCorner + CGPoint(x: -xOff, y: 2)
        let brc3 = monitor.rect.bottomRightCorner + CGPoint(x: 2, y: 2)

        // blc = bottomLeftCorner
        let blc1 = monitor.rect.bottomLeftCorner + CGPoint(x: -2, y: -yOff)
        let blc2 = monitor.rect.bottomLeftCorner + CGPoint(x: xOff, y: 2)
        let blc3 = monitor.rect.bottomLeftCorner + CGPoint(x: -2, y: 2)

        func contains(_ monitor: Monitor, _ point: CGPoint) -> Int { monitor.rect.contains(point) ? 1 : 0 }
        let important = 10

        let corner: OptimalHideCorner =
            monitors.sumOfInt { contains($0, blc1) + contains($0, blc2) + important * contains($0, blc3) } <
            monitors.sumOfInt { contains($0, brc1) + contains($0, brc2) + important * contains($0, brc3) }
            ? .bottomLeftCorner
            : .bottomRightCorner
        monitorToOptimalHideCorner[monitor.rect.topLeftCorner] = corner
    }

    // to reduce flicker, first unhide visible workspaces, then hide invisible ones
    for monitor in monitors {
        let workspace = monitor.activeWorkspace
        workspace.allLeafWindowsRecursive.forEach { ($0 as! MacWindow).unhideFromCorner() } // todo as!
        try await workspace.layoutWorkspace()
    }
    for workspace in Workspace.all where !workspace.isVisible {
        let corner = monitorToOptimalHideCorner[workspace.workspaceMonitor.rect.topLeftCorner] ?? .bottomRightCorner
        for window in workspace.allLeafWindowsRecursive {
            try await (window as! MacWindow).hideInCorner(corner) // todo as!
        }
    }
}

@MainActor
private func normalizeContainers() {
    // Can't do it only for visible workspace because most of the commands support --window-id and --workspace flags
    for workspace in Workspace.all {
        workspace.normalizeContainers()
    }
}
