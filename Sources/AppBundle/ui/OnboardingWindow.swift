import AppKit
import Common
import SwiftUI

enum OnboardingStep {
    case permission, ready
}

/// The window is created on demand and released once it's closed
@MainActor
enum OnboardingWindow {
    private static var window: NSWindow? = nil

    static func show(_ step: OnboardingStep) {
        let window = window ?? newWindow()
        self.window = window
        let view = NSHostingView(rootView: OnboardingView(step: step))
        window.contentView = view
        window.setContentSize(view.fittingSize)
        window.center()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    static func close() {
        window?.close()
        window = nil
    }

    private static func newWindow() -> NSWindow {
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.title = "\(aeroshiftAppName) Setup"
        window.isReleasedWhenClosed = false
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
            MainActor.assumeIsolated { self.window = nil }
        }
        return window
    }
}

private struct OnboardingView: View {
    let step: OnboardingStep

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch step {
                case .permission: permission
                case .ready: ready
            }
        }
        .padding(24)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var permission: some View {
        Text("Allow \(aeroshiftAppName) to manage windows").font(.title2).bold()
        Text("macOS requires the Accessibility permission to move and resize windows of other apps.")
        VStack(alignment: .leading, spacing: 8) {
            Text("1. Open Accessibility settings")
            Text("2. Turn on \(aeroshiftAppName) in the list")
        }
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Waiting for the permission. \(aeroshiftAppName) starts automatically once it's granted.")
                .foregroundStyle(.secondary)
        }
        HStack {
            Button("Ask Again") { Task { await requestAccessibilityPermission() } }
                .help("Use it if \(aeroshiftAppName) isn't in the list, or if the toggle is on but nothing happens")
            Spacer()
            Button("Quit") { requestAppTermination() }
            Button("Open Accessibility Settings") { openAccessibilitySettings() }.keyboardShortcut(.defaultAction)
        }
    }

    @ViewBuilder private var ready: some View {
        Text("\(aeroshiftAppName) is ready").font(.title2).bold()
        Text("Your windows are now tiled. Default shortcuts:")
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
            shortcut("⌥ H J K L", "Focus window left, down, up, right")
            shortcut("⌥ ⇧ H J K L", "Move window")
            shortcut("⌥ 1 … 9", "Switch workspace")
            shortcut("⌥ ⇧ 1 … 9", "Move window to workspace")
            shortcut("⌥ /", "Change tiles orientation")
        }
        Text("Config: \(configUrl.path)").foregroundStyle(.secondary).textSelection(.enabled)
        HStack {
            openConfigButton()
            Spacer()
            Button("Done") { OnboardingWindow.close() }.keyboardShortcut(.defaultAction)
        }
    }

    private func shortcut(_ keys: String, _ description: String) -> some View {
        GridRow {
            Text(keys).monospaced().bold()
            Text(description)
        }
    }
}
