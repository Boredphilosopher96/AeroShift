import AppKit
import Common

private let pollInterval: Duration = .milliseconds(500)

/// Suspends until the user grants the permission. The app doesn't need to be restarted after that.
///
/// - Returns: true if the permission had to be requested
@MainActor
func waitForAccessibilityPermission() async -> Bool {
    if AXIsProcessTrusted() { return false }
    TrayMenuModel.shared.isWaitingForPermission = true
    await requestAccessibilityPermission()
    OnboardingWindow.show(.permission)
    await waitTillAccessibilityPermissionIsGranted()
    TrayMenuModel.shared.isWaitingForPermission = false
    return true
}

/// macOS ties the permission to the code signature. When an ad-hoc signed app is updated, System Settings keeps showing
/// the enabled toggle, but the toggle belongs to the previous version. That's why we have to drop the outdated entry.
/// It's safe because this code runs only when the current version is not trusted anyway.
@MainActor
func requestAccessibilityPermission() async {
    if AXIsProcessTrusted() { return }
    await resetAccessibilityPermission()
    _ = AXIsProcessTrustedWithOptions([axTrustedCheckOptionPrompt: true] as CFDictionary)
}

@MainActor
func openAccessibilitySettings() {
    guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else { return }
    NSWorkspace.shared.open(url)
}

/// If the permission is revoked while Aeroshift is running then all windows look like if they were closed.
/// Stop managing windows and start from scratch once the permission is granted again.
@MainActor
func isAccessibilityPermissionStillGranted() -> Bool {
    if isUnitTest || AXIsProcessTrusted() { return true }
    if TrayMenuModel.shared.isWaitingForPermission { return false }
    TrayMenuModel.shared.isWaitingForPermission = true
    resetHotKeys()
    OnboardingWindow.show(.permission)
    Task { @MainActor in
        await waitTillAccessibilityPermissionIsGranted()
        relaunch() // AX observers don't survive revocation of the permission
    }
    return false
}

@MainActor
private func waitTillAccessibilityPermissionIsGranted() async {
    while !AXIsProcessTrusted() {
        try? await Task.sleep(for: pollInterval)
    }
}

@MainActor
private func relaunch() {
    if Bundle.main.bundleURL.pathExtension != "app" { // Debug builds
        eprint("Accessibility permission is granted again. Please restart \(aeroshiftAppName)")
        Darwin.exit(EXIT_FAILURE)
    }
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.createsNewApplicationInstance = true
    configuration.arguments = Array(CommandLine.arguments.dropFirst())
    NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, error in
        if let error { eprint("Failed to relaunch: \(error.localizedDescription)") }
        Darwin.exit(error == nil ? EXIT_SUCCESS : EXIT_FAILURE)
    }
}

private func resetAccessibilityPermission() async {
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/tccutil")
        process.arguments = ["reset", "Accessibility", aeroshiftAppId]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in cont.resume() }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            cont.resume()
        }
    }
}
