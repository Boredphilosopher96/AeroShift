import AppKit
import Common

/// pid - normalize only windows of the specified app. nil means all apps
@MainActor
func normalizeLayoutReason(pid: pid_t? = nil) async throws {
    func filterByPid(_ windows: [Window]) -> [Window] {
        pid.map { pid in windows.filter { $0.app.pid == pid } } ?? windows
    }
    for workspace in Workspace.all {
        try await _normalizeLayoutReason(workspace: workspace, windows: filterByPid(workspace.allLeafWindowsRecursive))
    }
    try await _normalizeLayoutReason(workspace: focus.workspace, windows: filterByPid(macosMinimizedWindowsContainer.children.filterIsInstance(of: Window.self)))
    try await validateStillPopups(pid: pid)
}

@MainActor
private func validateStillPopups(pid: pid_t?) async throws {
    for node in macosPopupWindowsContainer.children {
        let popup = (node as! MacWindow)
        if let pid, popup.app.pid != pid { continue }
        let windowLevel = getWindowLevel(for: popup.windowId)
        if try await popup.isWindowHeuristic(windowLevel) {
            if !popup.isBound { continue } // Closed while we were waiting for the app
            try await popup.relayoutWindow(on: focus.workspace)
            try await tryOnWindowDetected(popup)
        }
    }
}

@MainActor
private func _normalizeLayoutReason(workspace: Workspace, windows: [Window]) async throws {
    for window in windows {
        guard let nativeState = try await window.macosNativeState else { continue }
        if !window.isBound { continue } // Closed while we were waiting for the app
        let isMacosFullscreen = nativeState.isFullscreen
        let isMacosMinimized = !isMacosFullscreen && nativeState.isMinimized
        let isMacosWindowOfHiddenApp = !isMacosFullscreen && !isMacosMinimized &&
            !config.automaticallyUnhideMacosHiddenApps && window.macAppUnsafe.nsApp.isHidden
        switch window.layoutReason {
            case .standard:
                guard let parent = window.parent else { continue }
                switch true {
                    case isMacosFullscreen:
                        window.layoutReason = .macos(prevParentKind: parent.kind)
                        window.bind(to: workspace.macOsNativeFullscreenWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER, index: INDEX_BIND_LAST)
                    case isMacosMinimized:
                        window.layoutReason = .macos(prevParentKind: parent.kind)
                        window.bind(to: macosMinimizedWindowsContainer, adaptiveWeight: 1, index: INDEX_BIND_LAST)
                    case isMacosWindowOfHiddenApp:
                        window.layoutReason = .macos(prevParentKind: parent.kind)
                        window.bind(to: workspace.macOsNativeHiddenAppsWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER, index: INDEX_BIND_LAST)
                    default: break
                }
            case .macos(let prevParentKind):
                if !isMacosFullscreen && !isMacosMinimized && !isMacosWindowOfHiddenApp {
                    try await exitMacOsNativeUnconventionalState(window: window, prevParentKind: prevParentKind, workspace: workspace)
                }
        }
    }
}

@MainActor
func exitMacOsNativeUnconventionalState(window: Window, prevParentKind: NonLeafTreeNodeKind, workspace: Workspace) async throws {
    window.layoutReason = .standard
    switch prevParentKind {
        case .workspace:
            window.bindAsFloatingWindow(to: workspace)
        case .tilingContainer:
            try await window.relayoutWindow(on: workspace, forceTile: true)
        case .macosPopupWindowsContainer: // Since the window was minimized/fullscreened it was mistakenly detected as popup. Relayout the window
            try await window.relayoutWindow(on: workspace)
        case .macosMinimizedWindowsContainer, .macosFullscreenWindowsContainer, .macosHiddenAppsWindowsContainer: // wtf case, should never be possible. But If encounter it, let's just re-layout window
            try await window.relayoutWindow(on: workspace)
    }
}
