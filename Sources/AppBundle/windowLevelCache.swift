import CoreGraphics
import Foundation

@MainActor
private var cache: [UInt32: MacOsWindowLevel] = [:]

@MainActor
func getWindowLevel(for windowId: UInt32) -> MacOsWindowLevel? {
    if let existing = cache[windowId] { return existing }

    // Query only the requested window. Listing all windows is ~20 times slower, and off-screen windows are never cached
    guard let info = getWindowServerInfo(windowId), info[kCGWindowIsOnscreen] as? Bool == true else { return nil }
    guard let layer = (info[kCGWindowLayer] as? NSNumber)?.intValue else { return nil }
    let result = MacOsWindowLevel.new(windowLevel: layer)
    cache[windowId] = result
    return result
}

@MainActor
func forgetWindowLevel(for windowId: UInt32) { cache.removeValue(forKey: windowId) }

/// Unlike AX requests, it doesn't depend on whether the app is responsive
func doesWindowExistInWindowServer(_ windowId: UInt32) -> Bool { getWindowServerInfo(windowId) != nil }

private func getWindowServerInfo(_ windowId: UInt32) -> NSDictionary? {
    // The array must contain raw window ids instead of CFNumbers
    var ids: [UnsafeRawPointer?] = unsafe [UnsafeRawPointer(bitPattern: UInt(windowId))]
    guard let array = unsafe CFArrayCreate(nil, &ids, 1, nil) else { return nil }
    return (CGWindowListCreateDescriptionFromArray(array) as? [NSDictionary])?.first
}

enum MacOsWindowLevel: Sendable, Equatable {
    case normalWindow
    case alwaysOnTopWindow
    case unknown(windowLevel: Int)

    static func new(windowLevel: Int) -> MacOsWindowLevel {
        switch windowLevel {
            case 0: .normalWindow
            case 3: .alwaysOnTopWindow
            default: .unknown(windowLevel: windowLevel)
        }
    }

    static func fromJson(_ json: Json) -> MacOsWindowLevel? {
        switch json {
            case .string("normalWindow"): .normalWindow
            case .string("alwaysOnTopWindow"): .alwaysOnTopWindow
            case .int(let int): .new(windowLevel: Int(exactly: int).orDie())
            default: nil
        }
    }

    func toJson() -> Json {
        switch self {
            case .normalWindow: .string("normalWindow")
            case .alwaysOnTopWindow: .string("alwaysOnTopWindow")
            case .unknown(let layerNumber): .int(layerNumber)
        }
    }
}
