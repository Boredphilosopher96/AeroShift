import CoreGraphics

/// Decides whether it's necessary to send 'set frame' AX requests.
///
/// Every layout pass "sets" frames of all windows, but almost always the windows are already in place. Setting a frame
/// costs several blocking round trips, forces the app to layout itself, and may trigger moved/resized notifications which
/// schedule one more layout pass.
struct AxWindowFrameTracker {
    private struct Known {
        let rect: Rect
        let timestampNs: UInt64
        let generation: UInt64
    }
    private struct Attempt {
        let topLeft: CGPoint?
        let size: CGSize?
        var resultedIn: Rect?
        var count: Int
    }

    static let maxAgeNs: UInt64 = 500_000_000
    /// Some windows can't take arbitrary sizes (e.g. terminals snap to the character grid, some windows have min size)
    static let maxAttempts = 3

    private var known: Known? = nil
    private var lastAttempt: Attempt? = nil

    func freshRect(at nowNs: UInt64, generation: UInt64) -> Rect? {
        guard let known, known.generation == generation, nowNs >= known.timestampNs, nowNs - known.timestampNs <= Self.maxAgeNs else { return nil }
        return known.rect
    }

    mutating func didRead(_ rect: Rect, at nowNs: UInt64, generation: UInt64) {
        known = Known(rect: rect, timestampNs: nowNs, generation: generation)
    }

    mutating func invalidate() { known = nil }

    mutating func shouldSet(topLeft: CGPoint?, size: CGSize?, current: Rect) -> Bool {
        if current.satisfies(topLeft: topLeft, size: size) {
            lastAttempt = nil
            return false
        }
        guard var attempt = lastAttempt, isSame(attempt.topLeft, topLeft), isSame(attempt.size, size) else {
            lastAttempt = Attempt(topLeft: topLeft, size: size, resultedIn: nil, count: 1)
            return true
        }
        if let resultedIn = attempt.resultedIn, resultedIn.satisfies(topLeft: current.topLeftCorner, size: current.size) {
            if attempt.count >= Self.maxAttempts { return false }
            attempt.count += 1
        } else {
            attempt.count = 1 // The window was moved by someone else, or the previous result wasn't known yet
        }
        attempt.resultedIn = current
        lastAttempt = attempt
        return true
    }
}

private let frameTolerance: CGFloat = 0.51 // macOS rounds frames to whole points

private func isSame(_ a: CGPoint?, _ b: CGPoint?) -> Bool { a == b }
private func isSame(_ a: CGSize?, _ b: CGSize?) -> Bool { a == b }

extension Rect {
    fileprivate func satisfies(topLeft: CGPoint?, size: CGSize?) -> Bool {
        if let topLeft, abs(topLeft.x - topLeftX) > frameTolerance || abs(topLeft.y - topLeftY) > frameTolerance { return false }
        if let size, abs(size.width - width) > frameTolerance || abs(size.height - height) > frameTolerance { return false }
        return true
    }
}
