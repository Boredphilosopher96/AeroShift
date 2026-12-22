import AppKit
import Common

private let dockQueue = DispatchQueue(label: "\(aeroshiftAppId).dockClick")

/// Returns the bundle of the app if there is its Dock icon at the point
func getDockAppUrl(at point: CGPoint) async -> URL? {
    await withCheckedContinuation { cont in
        dockQueue.async {
            guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else {
                return cont.resume(returning: nil)
            }
            let axDock = AXUIElementCreateApplication(dock.processIdentifier)
            AXUIElementSetMessagingTimeout(axDock, 0.25)
            var element: AXUIElement?
            guard unsafe AXUIElementCopyElementAtPosition(axDock, Float(point.x), Float(point.y), &element) == .success, let element else {
                return cont.resume(returning: nil)
            }
            var subrole: AnyObject?
            var url: AnyObject?
            guard unsafe AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole) == .success,
                  subrole as? String == kAXApplicationDockItemSubrole,
                  unsafe AXUIElementCopyAttributeValue(element, kAXURLAttribute as CFString, &url) == .success
            else {
                return cont.resume(returning: nil)
            }
            cont.resume(returning: url as? URL)
        }
    }
}

/// If the app is already active then macOS doesn't report the click in any way. It happens when the app was left by
/// switching to an empty workspace: the app stays active, but its windows are hidden.
@MainActor
func revealAppAfterDockClick(_ appUrl: URL) async throws {
    try await Task.sleep(for: .milliseconds(150)) // Let macOS activate the app
    guard let frontmost = NSWorkspace.shared.frontmostApplication,
          frontmost.bundleURL?.standardizedFileURL.path == appUrl.standardizedFileURL.path,
          let app = MacApp.allAppsMap[frontmost.processIdentifier],
          let token: RunSessionGuard = .isServerEnabled
    else { return }
    let isVisible = MacWindow.allWindows.contains { $0.macApp === app && $0.visualWorkspace?.isVisible == true }
    if isVisible { return }
    try await runLightSession(.globalObserverLeftMouseUp, token, scheduleFollowupRefresh: false) {
        if focus.windowOrNil?.app.pid == app.pid { return } // The session has already followed the native focus
        _ = app.mostRecentFocusableWindow?.focusWindow()
    }
}
