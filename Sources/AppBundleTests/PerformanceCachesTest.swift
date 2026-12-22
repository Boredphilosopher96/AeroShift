@testable import AppBundle
import Collections
import Common
import XCTest

private let sec: UInt64 = 1_000_000_000

final class AxAppHealthTest: XCTestCase {
    func testTimeoutStopsReadsUntilBackoffExpires() {
        var health = AxAppHealth()
        assertEquals(health.currentMode(at: 0), .healthy)
        assertEquals(health.recordTransientFailure(at: 1 * sec, tookNs: 1 * sec), 2 * sec)
        assertEquals(health.currentMode(at: 3 * sec - 1), .unresponsive)
        assertEquals(health.currentMode(at: 3 * sec), .healthy)
    }

    func testBackoffGrowsAndIsCapped() {
        var health = AxAppHealth()
        var now: UInt64 = sec
        var backoffs: [UInt64] = []
        for _ in 0 ..< 6 {
            let backoff = health.recordTransientFailure(at: now, tookNs: sec).orDie()
            backoffs.append(backoff / sec)
            now += backoff
            assertEquals(health.currentMode(at: now), .healthy)
        }
        assertEquals(backoffs, [2, 4, 8, 16, 30, 30])
    }

    func testBackoffIsResetAfterCalmPeriod() {
        var health = AxAppHealth()
        _ = health.recordTransientFailure(at: sec, tookNs: sec)
        _ = health.currentMode(at: 3 * sec)
        _ = health.recordTransientFailure(at: 3 * sec, tookNs: sec)
        _ = health.currentMode(at: 100 * sec)
        assertEquals(health.recordTransientFailure(at: 100 * sec, tookNs: sec), 2 * sec)
    }

    func testQuickFailureOnlyDisablesRetries() {
        var health = AxAppHealth()
        assertEquals(health.recordTransientFailure(at: sec, tookNs: 1000), 2 * sec)
        assertEquals(health.currentMode(at: 2 * sec), .dontRetry)
        assertNil(health.recordTransientFailure(at: 2 * sec, tookNs: 1000)) // Backoff isn't prolonged
        assertNotNil(health.recordTransientFailure(at: 2 * sec, tookNs: sec))
        assertEquals(health.currentMode(at: 2 * sec), .unresponsive)
    }
}

final class AxWindowFrameTrackerTest: XCTestCase {
    private let rect = Rect(topLeftX: 10, topLeftY: 20, width: 300, height: 400)

    func testWindowInPlaceIsNotMoved() {
        var tracker = AxWindowFrameTracker()
        XCTAssertFalse(tracker.shouldSet(topLeft: rect.topLeftCorner, size: rect.size, current: rect))
        XCTAssertFalse(tracker.shouldSet(topLeft: CGPoint(x: 10.4, y: 19.6), size: nil, current: rect))
        assertTrue(tracker.shouldSet(topLeft: CGPoint(x: 11, y: 20), size: nil, current: rect))
        assertTrue(tracker.shouldSet(topLeft: nil, size: CGSize(width: 301, height: 400), current: rect))
    }

    func testStubbornWindowIsEventuallyLeftAlone() {
        var tracker = AxWindowFrameTracker()
        let wanted = CGSize(width: 100, height: 100)
        let attempts = (0 ..< 10).count(where: { _ in tracker.shouldSet(topLeft: rect.topLeftCorner, size: wanted, current: rect) })
        XCTAssertLessThanOrEqual(attempts, AxWindowFrameTracker.maxAttempts + 1)
        XCTAssertFalse(tracker.shouldSet(topLeft: rect.topLeftCorner, size: wanted, current: rect))
        // New target
        assertTrue(tracker.shouldSet(topLeft: rect.topLeftCorner, size: CGSize(width: 101, height: 100), current: rect))
    }

    func testStubbornWindowIsRetriedWhenMovedByUser() {
        var tracker = AxWindowFrameTracker()
        let wanted = CGSize(width: 100, height: 100)
        for _ in 0 ..< 10 { _ = tracker.shouldSet(topLeft: rect.topLeftCorner, size: wanted, current: rect) }
        let moved = Rect(topLeftX: 500, topLeftY: 20, width: 300, height: 400)
        assertTrue(tracker.shouldSet(topLeft: rect.topLeftCorner, size: wanted, current: moved))
    }

    func testCachedRectExpires() {
        var tracker = AxWindowFrameTracker()
        assertNil(tracker.freshRect(at: 0, generation: 0))
        tracker.didRead(rect, at: sec, generation: 1)
        assertNotNil(tracker.freshRect(at: sec, generation: 1))
        assertNil(tracker.freshRect(at: sec, generation: 2)) // The app has moved some of its windows
        assertNil(tracker.freshRect(at: sec + AxWindowFrameTracker.maxAgeNs + 1, generation: 1))
        tracker.invalidate()
        assertNil(tracker.freshRect(at: sec, generation: 1))
    }
}

final class PlannerIntentQueueTest: XCTestCase {
    func testSameIntentsAreCoalesced() {
        var queue: OrderedSet<PlannerIntent> = []
        queue.enqueue([.refreshApp(1), .refreshApp(2)])
        queue.enqueue([.refreshApp(1), .mouseMove(5, 1), .mouseMove(5, 1)])
        assertEquals(Array(queue), [.refreshApp(1), .refreshApp(2), .mouseMove(5, 1)])
    }

    func testMouseResetAlwaysGoesAfterTheLatestMouseMove() {
        var queue: OrderedSet<PlannerIntent> = []
        queue.enqueue([.resetManipulatedMouse, .mouseMove(5, 1), .resetManipulatedMouse])
        assertEquals(Array(queue), [.mouseMove(5, 1), .resetManipulatedMouse])
    }
}

final class ExpiringCacheTest: XCTestCase {
    func testValueIsQueriedAgainOnlyWhenExpiredOrInvalidated() {
        var cache = ExpiringCache<Int>(maxAgeNs: 10)
        var counter = 0
        func get(at now: UInt64) -> Int { cache.get(at: now) { counter += 1; return counter } }
        assertEquals(get(at: 100), 1)
        assertEquals(get(at: 110), 1)
        assertEquals(get(at: 111), 2)
        cache.invalidate()
        assertEquals(get(at: 112), 3)
    }
}
