import AppKit
import Common

@MainActor
var appForTests: (any AbstractApp)? = nil

@MainActor
private var focusedApp: (any AbstractApp)? {
    get async throws {
        if isUnitTest {
            return appForTests
        } else {
            check(appForTests == nil)
            return switch NSWorkspace.shared.frontmostApplication {
                case let frontmostApplication?: try await MacApp.getOrRegister(frontmostApplication)
                case nil: nil
            }
        }
    }
}

@MainActor
func getNativeFocus() async throws -> NativeFocus? {
    switch try await focusedApp {
        case nil: nil
        case let app as MacApp: try await app.getNativeFocus()
        case let app?: NativeFocus(window: try await app.getFocusedWindow(), pid: app.pid, isGuess: false)
    }
}

@MainActor
func getNativeFocusedWindow() async throws -> Window? {
    try await focusedApp?.getFocusedWindow()
}
