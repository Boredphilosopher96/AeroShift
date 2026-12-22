import AppKit
import Common

struct NativeFocus {
    let window: Window?
    let pid: pid_t
    /// The app is active, but it doesn't respond. The window is the best guess
    let isGuess: Bool
}

/// How long the user can wait because of a slow app
private let axPatienceMs = 150
private let axRefreshPatienceMs = 300
private let axMaxRefreshPatienceMs = 5000

// Potential alternative implementation
// https://github.com/swiftlang/swift-evolution/blob/main/proposals/0392-custom-actor-executors.md
// (only available since macOS 14)
final class MacApp: AbstractApp {
    /*conforms*/ let pid: Int32
    /*conforms*/ let rawAppBundleId: String?
    let appId: KnownBundleId?
    let nsApp: NSRunningApplication
    private let axApp: ThreadGuardedValue<AXUIElement>
    private let appAxSubscriptions: ThreadGuardedValue<[AxSubscription]> // keep subscriptions in memory
    private let windows: ThreadGuardedValue<[UInt32: AxWindow]> = .init([:])
    private var windowsCount = 0
    var lastNativeFocusedWindowId: UInt32? = nil
    private var thread: Thread?
    private var setFrameJobs: [UInt32: RunLoopJob] = [:]
    private var windowStates: [UInt32: AxWindowState] = [:]
    private var windowStatesTimestampNs: UInt64 = 0
    private var wasRefreshLate = false
    @MainActor private var lateRequestsCount = 0
    @MainActor private static var focusJob: RunLoopJob? = nil

    /*conforms*/ private(set) lazy var name: String? = nsApp.localizedName
    /*conforms*/ var execPath: String? { nsApp.executableURL?.path }
    /*conforms*/ var bundlePath: String? { nsApp.bundleURL?.path }

    // todo think if it's possible to integrate this global mutable state to https://github.com/nikitabobko/AeroSpace/issues/1215
    //      and make deinitialization automatic in deinit
    @MainActor static var allAppsMap: [pid_t: MacApp] = [:]
    @MainActor private static var wipPids: [pid_t: AwaitableOneTimeBroadcastLatch] = [:]

    private init(_ nsApp: NSRunningApplication, _ axApp: AXUIElement, _ axSubscriptions: [AxSubscription], _ thread: Thread) {
        self.nsApp = nsApp
        self.axApp = .init(axApp)
        self.pid = nsApp.processIdentifier
        self.rawAppBundleId = nsApp.bundleIdentifier
        self.appId = nsApp.bundleIdentifier.flatMap { KnownBundleId.init(rawValue: $0) }
        self.appAxSubscriptions = .init(axSubscriptions)
        self.thread = thread
    }

    @MainActor
    @discardableResult
    static func getOrRegister(_ nsApp: NSRunningApplication) async throws -> MacApp? {
        // Don't perceive any of the lock screen windows as real windows
        // Otherwise, false positive ax notifications might trigger that lead to gcWindows
        if nsApp.bundleIdentifier == lockScreenAppBundleId { return nil }
        let pid = nsApp.processIdentifier
        // AX requests crash if you send them to yourself
        if pid == myPid { return nil }

        while true {
            if let existing = allAppsMap[pid] { return existing }
            try checkCancellation()
            if let wip = wipPids[pid] {
                try await wip.await()
                continue
            }
            let wip = AwaitableOneTimeBroadcastLatch()
            wipPids[pid] = wip

            let thread = Thread {
                $axTaskLocalAppThreadToken.withValue(AxAppThreadToken(pid: pid, idForDebug: nsApp.idForDebug)) {
                    let axApp = AXUIElementCreateApplication(nsApp.processIdentifier)
                    let job = RunLoopJob()
                    let keepAliveSource = newKeepAliveRunLoopSource()
                    CFRunLoopAddSource(CFRunLoopGetCurrent(), keepAliveSource, .defaultMode)
                    let registration = (try? unsafe AxSubscription.bulkSubscribeDetailed(
                        nsApp,
                        axApp,
                        job,
                        ObserverIngress.appAxObserverHandlers,
                    )) ?? ObserverRegistrationResult(subscriptions: [], failedNotifications: [])
                    ObserverIngress.publishRegistrationResult(registration, pid: pid, windowId: nil)
                    let app = MacApp(nsApp, axApp, registration.subscriptions, Thread.current)
                    Task { @MainActor in
                        allAppsMap[pid] = app
                        await wip.signalToAll()
                        wipPids[pid] = nil
                    }
                    CFRunLoopRun()
                }
            }
            thread.name = "AxAppThread \(nsApp.idForDebug)"
            thread.start()
        }
    }

    func closeAndUnregisterAxWindow(_ windowId: UInt32) {
        if serverArgs.isReadOnly { return }
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        _ = withWindowAsync(windowId) { [windows] window, job in
            guard let closeButton = window.get(Ax.closeButtonAttr) else { return }
            if AXUIElementPerformAction(closeButton.cast, kAXPressAction as CFString) == .success {
                windows.threadGuarded.removeValue(forKey: windowId)
            }
        }
    }

    func getAxSize(_ windowId: UInt32) async throws -> CGSize? {
        try await getAxRect(windowId)?.size
    }

    // todo merge together with detectNewWindows
    @MainActor
    func getFocusedWindow() async throws -> Window? { try await getNativeFocus().window }

    @MainActor
    func getNativeFocus() async throws -> NativeFocus {
        enum Response { case known(UInt32?), unknown }
        let response = try await runImpatiently(timeoutMs: axPatienceMs) { [nsApp, axApp, windows] job -> Response in
            let result = axApp.threadGuarded.getWithStatus(Ax.focusedWindowAttr)
            if result.value == nil && result.status.isTransientAxFailure { return .unknown }
            return .known(
                try result.value
                    .flatMap { try windows.threadGuarded.getOrRegisterAxWindow(windowId: $0.windowId, $0.ax.cast, nsApp, job) }?
                    .windowId,
            )
        }
        switch response {
            case .known(let windowId?):
                return NativeFocus(window: try await MacWindow.getOrRegister(windowId: windowId, macApp: self), pid: pid, isGuess: false)
            case .known(nil):
                return NativeFocus(window: nil, pid: pid, isGuess: false)
            case .unknown, nil:
                return NativeFocus(window: mostRecentFocusableWindow, pid: pid, isGuess: true)
        }
    }

    @MainActor var mostRecentFocusableWindow: Window? {
        if let id = lastNativeFocusedWindowId, let window = MacWindow.allWindowsMap[id] { return window }
        return MacWindow.allWindows
            .filter { $0.macApp === self && $0.visualWorkspace != nil }
            .min { $0.windowId < $1.windowId }
    }

    /// Returns nil if the app doesn't respond in time. All the subsequent requests don't wait at all until it responds.
    /// When it finally responds, the app is refreshed
    @MainActor
    private func runImpatiently<T: Sendable>(timeoutMs: Int, _ body: @Sendable @escaping (RunLoopJob) throws -> T) async throws -> T? {
        guard let thread, lateRequestsCount <= 0 else { return nil }
        let result = try await thread.runInLoop(timeoutMs: timeoutMs, onLate: { [pid] in
            _ = Task { @MainActor in
                MacApp.allAppsMap[pid]?.lateRequestsCount -= 1
                ObserverIngress.publish(kind: .appRecoveryProbe, pid: pid, windowId: nil)
            }
        }, body)
        if result == nil { lateRequestsCount += 1 }
        return result
    }

    @MainActor func nativeFocus(_ windowId: UInt32) {
        if serverArgs.isReadOnly { return }
        requestNativeFocus(windowId)
        // Sometimes macOS ignores the activation request
        _ = Task { @MainActor in
            try await Task.sleep(for: .milliseconds(250))
            if isNativeFocusRequestPending(windowId) && focus.windowOrNil?.windowId == windowId && !isLeftMouseButtonDown &&
                NSWorkspace.shared.frontmostApplication?.processIdentifier != pid
            {
                MacApp.focusJob?.cancel()
                MacApp.focusJob = withWindowAsync(windowId) { [axApp] window, job in
                    window.set(Ax.isMainAttr, true)
                    AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                    try job.checkCancellation()
                    AXUIElementSetAttributeValue(axApp.threadGuarded, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                }
            }
        }
    }

    @MainActor private func requestNativeFocus(_ windowId: UInt32) {
        MacApp.focusJob?.cancel()
        // Performance optimization. If possible avoid doing AX requests
        // (important for apps which are slow at responding even such basic AX requests. E.g. Godot)
        // Beware of the macOS bug: https://github.com/nikitabobko/AeroSpace/issues/101
        if (!NSScreen.screensHaveSeparateSpaces || monitors.count == 1) &&
            (lastNativeFocusedWindowId == windowId || windowsCount == 1)
        {
            nsApp.activate(options: .activateIgnoringOtherApps)
        } else {
            MacApp.focusJob = withWindowAsync(windowId) { [nsApp] window, job in
                // Raise firstly to make sure that by the time we activate the app, the window would be already on top
                window.set(Ax.isMainAttr, true)
                AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                nsApp.activate(options: .activateIgnoringOtherApps)
            }
        }
    }

    func setAxFrame(_ windowId: UInt32, _ topLeft: CGPoint?, _ size: CGSize?) {
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        setFrameJobs[windowId] = thread?.runInLoopAsync { [axApp, windows] job in
            guard let window = windows.threadGuarded[windowId] else { return }
            // If the frame can't be read then set it unconditionally
            if let current = window.getPossiblyCachedRect(), !window.frameTracker.shouldSet(topLeft: topLeft, size: size, current: current) {
                return
            }
            window.frameTracker.invalidate()
            try? disableAnimations(app: axApp.threadGuarded, job) {
                try setFrame(window.ax, topLeft, size, job)
            }
        }
    }

    func setAxFrameBlocking(_ windowId: UInt32, _ topLeft: CGPoint?, _ size: CGSize?) async throws {
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        try await thread?.runInLoop { [axApp, windows] job in
            guard let window = windows.threadGuarded[windowId] else { return }
            window.frameTracker.invalidate()
            try disableAnimations(app: axApp.threadGuarded, job) {
                try setFrame(window.ax, topLeft, size, job)
            }
        }
    }

    func getAxWindowsCount() async throws -> Int? {
        try await thread?.runInLoop { [axApp] job in
            axApp.threadGuarded.get(Ax.windowsAttr)?.count
        }
    }

    func getAxRect(_ windowId: UInt32) async throws -> Rect? {
        try await thread?.runInLoop { [windows] job in
            windows.threadGuarded[windowId]?.readState()?.rect
        }
    }

    /// Good enough for layout, but not for processing mouse manipulations
    @MainActor
    func getPossiblyCachedAxRect(_ windowId: UInt32) async throws -> Rect? {
        let response: Rect?? = try await runImpatiently(timeoutMs: axPatienceMs) { [windows] job in
            windows.threadGuarded[windowId]?.getPossiblyCachedRect()
        }
        // The outer nil means timeout, the inner nil means that the window state can't be read
        if case .some(.some(let rect)) = response { return rect }
        return getCachedWindowState(windowId)?.rect // The app is hung
    }

    func isWindowHeuristic(_ windowId: UInt32, _ windowLevel: MacOsWindowLevel?) async throws -> Bool {
        return try await withWindow(windowId) { [nsApp, axApp, appId] window, job in
            window.isWindowHeuristic(axApp: axApp.threadGuarded, appId, nsApp.activationPolicy, windowLevel)
        } == true
    }

    func getAxUiElementWindowType(_ windowId: UInt32, _ windowLevel: MacOsWindowLevel?) async throws -> AxUiElementWindowType {
        return try await withWindow(windowId) { [nsApp, axApp, appId] window, job in
            window.getWindowType(axApp: axApp.threadGuarded, appId, nsApp.activationPolicy, windowLevel)
        } ?? .window
    }

    func isDialogHeuristic(_ windowId: UInt32, _ windowLevel: MacOsWindowLevel?) async throws -> Bool {
        try await withWindow(windowId) { [appId] window, job in
            window.isDialogHeuristic(appId, windowLevel)
        } == true
    }

    func setNativeFullscreen(_ windowId: UInt32, _ value: Bool) {
        windowStatesTimestampNs = 0
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        setFrameJobs[windowId] = withWindowAsync(windowId) { window, job in
            window.set(Ax.isFullscreenAttr, value)
        }
    }

    func setNativeMinimized(_ windowId: UInt32, _ value: Bool) {
        windowStatesTimestampNs = 0
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        setFrameJobs[windowId] = withWindowAsync(windowId) { window, job in
            window.set(Ax.minimizedAttr, value)
        }
    }

    func dumpWindowAxInfo(windowId: UInt32) async throws -> [String: Json] {
        try await withWindow(windowId) { window, job in
            dumpAxRecursive(window, .window)
        } ?? [:]
    }

    func dumpAppAxInfo() async throws -> [String: Json] {
        try await thread?.runInLoop { [axApp] job in
            dumpAxRecursive(axApp.threadGuarded, .app)
        } ?? [:]
    }

    func getAxTitle(_ windowId: UInt32) async throws -> String? {
        try await withWindow(windowId) { window, job in
            window.get(Ax.titleAttr)
        }
    }

    func isMacosNativeFullscreen(_ windowId: UInt32) async throws -> Bool? {
        try await withWindow(windowId) { window, job in
            window.get(Ax.isFullscreenAttr)
        }
    }

    func isMacosNativeMinimized(_ windowId: UInt32) async throws -> Bool? {
        try await withWindow(windowId) { window, job in
            window.get(Ax.minimizedAttr)
        }
    }

    /// Returns nil if the state is unknown (e.g. the app is hung)
    @MainActor
    func getCachedWindowState(_ windowId: UInt32) -> AxWindowState? { windowStates[windowId] }

    /// Usually it's no-op, because the state is received as part of refreshAndGetAliveWindowIds
    @MainActor
    func refreshWindowStatesIfStale() async throws {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        if windowStatesTimestampNs != 0 && nowNs - windowStatesTimestampNs < AxWindowFrameTracker.maxAgeNs { return }
        guard let states = try await runImpatiently(timeoutMs: axRefreshPatienceMs, { [windows] job in
            try windows.threadGuarded.readStates(job)
        }) else { return }
        windowStates = states
        windowStatesTimestampNs = nowNs
    }

    @MainActor
    static func refreshAllAndGetAliveWindowIds(frontmostAppBundleId: String?) async throws -> [MacApp: [UInt32]] {
        for (_, app) in MacApp.allAppsMap { // gc dead apps
            try checkCancellation()
            if app.nsApp.isTerminated {
                invalidateRunningAppsCache()
                await app.destroy()
            }
        }
        return try await withThrowingTaskGroup(of: (pid_t, [UInt32]).self, returning: [MacApp: [UInt32]].self) { group in
            func refreshTheApp(_ nsApp: NSRunningApplication, _ pid: pid_t) {
                group.addTask { @Sendable @MainActor in
                    var app = MacApp.allAppsMap[pid]
                    if app == nil { app = try await MacApp.getOrRegister(nsApp) }
                    guard let app else { return (pid, []) }
                    return (pid, try await app.refreshAndGetAliveWindowIds(frontmostAppBundleId: frontmostAppBundleId))
                }
            }
            // Register new apps
            let regularApps = getRegularRunningApps()
            for (nsApp, pid) in regularApps {
                try checkCancellation()
                refreshTheApp(nsApp, pid)
            }
            let regularPids = regularApps.map(\.pid).toSet()
            for (pid, app) in MacApp.allAppsMap where !regularPids.contains(pid) {
                try checkCancellation()
                // "About this Mac" window, TouchID, and a lot of other utility windows
                // We don't monitor them actively as we do for regular apps, but if a window of one of those utility
                // apps got focused it will end up in allAppsMap
                refreshTheApp(app.nsApp, pid)
            }
            var result: [MacApp: [UInt32]] = [:]
            for try await (pid, windowIds) in group {
                if let app = MacApp.allAppsMap[pid] {
                    result[app] = windowIds
                }
            }
            return result
        }
    }

    @MainActor
    static func refreshAppAndGetAliveWindowIds(pid: pid_t, frontmostAppBundleId: String?) async throws -> (MacApp?, [UInt32]) {
        if let app = allAppsMap[pid] {
            if app.nsApp.isTerminated {
                await app.destroy()
                return (nil, [])
            }
            return (app, try await app.refreshAndGetAliveWindowIds(frontmostAppBundleId: frontmostAppBundleId))
        }
        guard let nsApp = NSWorkspace.shared.runningApplications.first(where: { $0.processIdentifier == pid }) else {
            return (nil, [])
        }
        guard let app = try await getOrRegister(nsApp) else {
            return (nil, [])
        }
        return (app, try await app.refreshAndGetAliveWindowIds(frontmostAppBundleId: frontmostAppBundleId))
    }

    @MainActor
    private func refreshAndGetAliveWindowIds(frontmostAppBundleId: String?) async throws -> [UInt32] {
        if nsApp.isTerminated {
            await destroy()
            return []
        }
        if thread == nil { return [] }
        let startedAtNs = DispatchTime.now().uptimeNanoseconds
        typealias RefreshResult = (states: [UInt32: AxWindowState], alive: [UInt32], dead: [UInt32])
        // If the app was late the previous time, then the refresh was caused by the fact that it responds again. Take the time
        let timeoutMs = wasRefreshLate ? axMaxRefreshPatienceMs : axRefreshPatienceMs
        let result = try await runImpatiently(timeoutMs: timeoutMs) { [nsApp, windows, axApp] (job) -> RefreshResult in
            let old: [UInt32: AxWindow] = windows.threadGuarded
            // The windows that are listed by the app are alive for sure
            let listed = axApp.threadGuarded.get(Ax.windowsAttr) ?? []
            let listedIds = listed.map(\.windowId).toSet()

            var alive: [UInt32: AxWindow] = old
            var dead: [UInt32] = []
            // Second line of defence against lock screen. See the first line of defence: closedWindowsCache
            // Second and third lines of defence are technically needed only to avoid potential flickering
            if frontmostAppBundleId != lockScreenAppBundleId {
                for (id, window) in old where !listedIds.contains(id) {
                    try job.checkCancellation()
                    if !window.isAlive() {
                        alive.removeValue(forKey: id)
                        dead.append(id)
                    }
                }
            }

            for (id, window) in listed {
                try job.checkCancellation()
                try alive.getOrRegisterAxWindow(windowId: id, window, nsApp, job)
            }

            windows.threadGuarded = alive
            return (try alive.readStates(job), Array(alive.keys), dead)
        }
        guard let (states, alive, dead) = result else {
            wasRefreshLate = true
            return MacWindow.allWindows.filter { $0.macApp === self }.map(\.windowId)
        }
        wasRefreshLate = false
        windowsCount = alive.count
        windowStates = states
        windowStatesTimestampNs = startedAtNs
        for windowId in dead {
            setFrameJobs.removeValue(forKey: windowId)?.cancel()
        }
        return alive
    }

    private func destroy() async {
        _ = await Task { @MainActor [pid] in _ = MacApp.allAppsMap.removeValue(forKey: pid) }.result
        for (_, job) in setFrameJobs {
            job.cancel()
        }
        setFrameJobs = [:]
        thread?.runInLoopAsync { [windows, appAxSubscriptions, axApp] job in
            appAxSubscriptions.destroy() // Destroy AX objects in reverse order of their creation
            windows.destroy()
            axApp.destroy()
            CFRunLoopStop(CFRunLoopGetCurrent())
        }
        thread = nil // Disallow all future job submissions
    }

    private func withWindow<T>(_ windowId: UInt32, _ body: @Sendable @escaping (AXUIElement, RunLoopJob) throws -> T?) async throws -> T? {
        try await thread?.runInLoop { [windows] job in
            guard let window = windows.threadGuarded[windowId] else { return nil }
            return try body(window.ax, job)
        }
    }

    private func withWindowAsync(_ windowId: UInt32, _ body: @Sendable @escaping (AXUIElement, RunLoopJob) throws -> ()) -> RunLoopJob {
        thread?.runInLoopAsync { [windows] job in
            guard let window = windows.threadGuarded[windowId] else { return }
            try? body(window.ax, job)
        } ?? .cancelled
    }
}

private final class AxWindow {
    let windowId: UInt32
    let ax: AXUIElement
    // periphery:ignore
    private let axSubscriptions: [AxSubscription] // keep subscriptions in memory
    var frameTracker = AxWindowFrameTracker()

    func readState() -> AxWindowState? {
        let state = ax.getWindowState()
        if let rect = state?.rect {
            frameTracker.didRead(rect, at: DispatchTime.now().uptimeNanoseconds, generation: axAppGeometryGeneration)
        } else {
            frameTracker.invalidate()
        }
        return state
    }

    func getPossiblyCachedRect() -> Rect? {
        frameTracker.freshRect(at: DispatchTime.now().uptimeNanoseconds, generation: axAppGeometryGeneration) ?? readState()?.rect
    }

    func isAlive() -> Bool {
        let result = ax.containingWindowIdWithStatus()
        if result.value != nil { return true }
        // Hung app isn't a reason to forget where its windows were
        return result.status.isTransientAxFailure && AXIsProcessTrusted() && doesWindowExistInWindowServer(windowId)
    }

    private init(windowId: UInt32, _ ax: AXUIElement, _ axSubscriptions: [AxSubscription]) {
        self.windowId = windowId
        self.ax = ax
        self.axSubscriptions = axSubscriptions
    }

    static func new(windowId: UInt32, _ ax: AXUIElement, _ nsApp: NSRunningApplication, _ job: RunLoopJob) throws -> AxWindow? {
        let registration = try unsafe AxSubscription.bulkSubscribeDetailed(nsApp, ax, job, ObserverIngress.windowAxObserverHandlers)
        ObserverIngress.publishRegistrationResult(registration, pid: nsApp.processIdentifier, windowId: windowId)
        return AxWindow(windowId: windowId, ax, registration.subscriptions)
    }
}

extension [UInt32: AxWindow] {
    fileprivate func readStates(_ job: RunLoopJob) throws -> [UInt32: AxWindowState] {
        var result: [UInt32: AxWindowState] = [:]
        result.reserveCapacity(count)
        for (id, window) in self {
            try job.checkCancellation()
            result[id] = window.readState()
        }
        return result
    }

    @discardableResult
    fileprivate mutating func getOrRegisterAxWindow(windowId id: UInt32, _ axWindow: AXUIElement, _ nsApp: NSRunningApplication, _ job: RunLoopJob) throws -> AxWindow? {
        if let existing = self[id] { return existing }
        if let window = try AxWindow.new(windowId: id, axWindow, nsApp, job) {
            self[id] = window
            return window
        } else {
            return nil
        }
    }
}

private func newKeepAliveRunLoopSource() -> CFRunLoopSource {
    var context = unsafe CFRunLoopSourceContext()
    return unsafe CFRunLoopSourceCreate(nil, 0, &context).orDie()
}

private func setFrame(_ window: AXUIElement, _ topLeft: CGPoint?, _ size: CGSize?, _ job: RunLoopJob) throws {
    // Set size and then the position. The order is important https://github.com/nikitabobko/AeroSpace/issues/143
    //                                                        https://github.com/nikitabobko/AeroSpace/issues/335
    if let size { window.set(Ax.sizeAttr, size) }
    try job.checkCancellation()
    if let topLeft { window.set(Ax.topLeftCornerAttr, topLeft) } else { return }
    try job.checkCancellation()
    if let size { window.set(Ax.sizeAttr, size) }
}

// Some undocumented magic
// References: https://github.com/koekeishiya/yabai/commit/3fe4c77b001e1a4f613c26f01ea68c0f09327f3a
//             https://github.com/rxhanson/Rectangle/pull/285
private func disableAnimations<T>(app: AXUIElement, _ job: RunLoopJob, _ body: () throws -> T) throws -> T {
    let wasEnabled = app.get(Ax.enhancedUserInterfaceAttr) == true
    if wasEnabled {
        app.set(Ax.enhancedUserInterfaceAttr, false)
    }
    defer {
        if wasEnabled {
            app.set(Ax.enhancedUserInterfaceAttr, true)
        }
    }
    try job.checkCancellation()
    return try body()
}
