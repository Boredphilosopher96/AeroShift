@testable import AppBundle
import Common
import XCTest

@MainActor
final class ClosedWindowsCacheTest: XCTestCase {
    override func setUp() async throws {
        setUpWorkspacesForTests()
        resetClosedWindowsCache()
    }

    func testReappearedWindowDoesntSwitchWorkspaceBack() async throws {
        let old = Workspace.get(byName: "old")
        let clicked = Workspace.get(byName: "clicked")
        let window = TestWindow.new(id: 1, parent: clicked.rootTilingContainer)
        let flickering = TestWindow.new(id: 2, parent: old.rootTilingContainer)
        assertTrue(old.focusWorkspace())
        cacheClosedWindowIfNeeded()

        assertTrue(window.focusWindow()) // The user clicks the window
        let isRestored = try await restoreClosedWindowsCacheIfNeeded(newlyDetectedWindow: flickering)

        assertTrue(isRestored)
        assertEquals(focus.workspace, clicked)
        assertEquals(mainMonitor.activeWorkspace, clicked)
        assertTrue(clicked.isVisible)
        XCTAssertFalse(old.isVisible)
    }

    func testWindowsAreStillRestoredToTheirWorkspaces() async throws {
        let a = Workspace.get(byName: "a")
        let b = Workspace.get(byName: "b")
        let window1 = TestWindow.new(id: 1, parent: a.rootTilingContainer)
        let window2 = TestWindow.new(id: 2, parent: b.rootTilingContainer)
        assertTrue(a.focusWorkspace())
        cacheClosedWindowIfNeeded()

        window1.bind(to: b.rootTilingContainer, adaptiveWeight: 1, index: INDEX_BIND_LAST) // The world after unlock
        let new = TestWindow.new(id: 3, parent: b.rootTilingContainer)
        _ = try await restoreClosedWindowsCacheIfNeeded(newlyDetectedWindow: window1)

        assertEquals(window1.nodeWorkspace, a)
        assertEquals(window2.nodeWorkspace, b)
        assertEquals(new.nodeWorkspace, b)
        assertEquals(focus.workspace, a)
        assertEquals(mainMonitor.activeWorkspace, a)
    }

    func testClickOnFocusedMonitorNeverChangesWorkspace() {
        let focused = Workspace.get(byName: "focused")
        assertTrue(focused.focusWorkspace())
        // The visible workspace is temporarily out of sync with the focus
        assertTrue(mainMonitor.setActiveWorkspace(Workspace.get(byName: "stale")))

        let plan = planLeftMouseUpRepair(LeftMouseUpContext(monitorTopLeftCorner: mainMonitor.rect.topLeftCorner))
        if case .focusWorkspace(let name) = plan { XCTFail("Unexpected switch to \(name)") }
    }
}
