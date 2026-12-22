import AppKit
import Common
import ServiceManagement

@MainActor
func syncStartAtLogin() {
    cleanupPlistFromPrevVersions()
    let service = SMAppService.mainApp
    switch true {
        case !config.startAtLogin:
            if service.status != .notRegistered { try? service.unregister() }
        case isDebug: print("'start-at-login = true' has no effect in debug builds")
        case service.status == .enabled: break
        default:
            do {
                try service.register()
            } catch {
                eprint("Failed to enable start-at-login: \(error.localizedDescription)")
            }
    }
}

private func cleanupPlistFromPrevVersions() { // todo Drop after a couple of versions
    let launchAgentsDir = FileManager.default.homeDirectoryForCurrentUser.appending(component: "Library/LaunchAgents/")
    let url: URL = launchAgentsDir.appending(path: "io.github.boredphilosopher96.aeroshift.plist")
    try? FileManager.default.removeItem(at: url)
}
