@testable import AppBundle
import Common
import XCTest

final class NativeFocusTrackerTest: XCTestCase {
    func testUserFocusIsFollowedOnce() {
        var tracker = NativeFocusTracker()
        assertTrue(tracker.shouldFollow(1, at: 0))
        XCTAssertFalse(tracker.shouldFollow(1, at: 1))
        assertTrue(tracker.shouldFollow(2, at: 2))
        XCTAssertFalse(tracker.shouldFollow(nil, at: 3))
        assertTrue(tracker.shouldFollow(2, at: 4))
    }

    // workspace 1, workspace 2, workspace 1 in quick succession. macOS reports the focus of workspace 2 with a delay
    func testOutdatedReportOfOwnRequestDoesntUndoNewerCommand() {
        var tracker = NativeFocusTracker()
        tracker.didRequest(1, at: 0)
        tracker.didRequest(2, at: 1)
        tracker.didRequest(1, at: 2)
        XCTAssertFalse(tracker.shouldFollow(2, at: 3))
        XCTAssertFalse(tracker.shouldFollow(1, at: 4))
        // Not ours any more
        assertTrue(tracker.shouldFollow(2, at: 5))
    }

    func testUserFocusIsFollowedWhileRequestIsPending() {
        var tracker = NativeFocusTracker()
        tracker.didRequest(1, at: 0)
        assertTrue(tracker.shouldFollow(3, at: 1))
    }

    func testClickWinsOverPendingRequest() {
        var tracker = NativeFocusTracker()
        tracker.didRequest(1, at: 0)
        tracker.didClick()
        assertTrue(tracker.shouldFollow(1, at: 1))
    }

    func testRequestExpires() {
        var tracker = NativeFocusTracker()
        tracker.didRequest(1, at: 0)
        assertTrue(tracker.shouldFollow(1, at: NativeFocusTracker.echoTimeoutNs + 1))
    }
}

final class RunInLoopTimeoutTest: XCTestCase {
    func testHungThreadDoesntBlockTheCaller() async throws {
        let thread = Thread {
            RunLoop.current.add(Port(), forMode: .default)
            CFRunLoopRun()
        }
        thread.start()

        let quick = try await thread.runInLoop(timeoutMs: 5000, onLate: { XCTFail() }) { _ in 1 }
        assertEquals(quick, 1)

        let late = expectation(description: "late")
        let start = Date()
        let slow = try await thread.runInLoop(timeoutMs: 50, onLate: { late.fulfill() }) { _ -> Int in
            Thread.sleep(forTimeInterval: 0.6)
            return 2
        }
        assertNil(slow)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)
        await fulfillment(of: [late], timeout: 5)
        thread.runInLoopAsync { _ in CFRunLoopStop(CFRunLoopGetCurrent()) }
    }
}
