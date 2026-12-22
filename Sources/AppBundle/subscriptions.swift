import Common
import Foundation
import Network

private struct Subscriber {
    let connection: NWConnection
    let events: Set<ServerEventType>
    var pendingEventsCount = 0
}

/// Disconnect subscribers that don't read events. Otherwise, unsent events occupy more and more memory
private let maxPendingEventsCount = 256

@MainActor private var subscribers: [UniqueToken: Subscriber] = [:]

@MainActor
func handleSubscribeAndWaitTillError(_ connection: NWConnection, _ args: SubscribeCmdArgs) async {
    let id = UniqueToken()
    subscribers[id] = Subscriber(connection: connection, events: args.events)
    defer { subscribers.removeValue(forKey: id) }
    if args.sendInitial {
        let f = focus
        for eventType in args.events {
            let event: ServerEvent
            switch eventType {
                case .focusChanged:
                    event = .focusChanged(windowId: f.windowOrNil?.windowId, workspace: f.workspace.name)
                case .workspaceChanged:
                    event = .workspaceChanged(workspace: f.workspace.name, prevWorkspace: f.workspace.name)
                case .modeChanged:
                    event = .modeChanged(mode: activeMode)
                case .focusedMonitorChanged:
                    event = .focusedMonitorChanged(
                        workspace: f.workspace.name,
                        monitorId_oneBased: f.workspace.workspaceMonitor.monitorId_oneBased ?? 0,
                    )
                case .windowDetected, .bindingTriggered: continue
            }
            if await connection.writeAtomic(event, jsonEncoder).error != nil {
                return
            }
        }
    }

    // Keep connection alive - wait for client to disconnect
    await connection.readTillError()
}

private let jsonEncoder: JSONEncoder = {
    let e = JSONEncoder()
    e.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
    return e
}()

@MainActor
func broadcastEvent(_ event: ServerEvent) {
    if subscribers.isEmpty { return }
    Task { @MainActor in
        for (id, subscriber) in subscribers where subscriber.events.contains(event.eventType) {
            if subscriber.pendingEventsCount >= maxPendingEventsCount {
                subscribers.removeValue(forKey: id)?.connection.cancel()
                continue
            }
            subscribers[id]?.pendingEventsCount += 1
            Task { @MainActor in // One slow subscriber must not block the others
                let error = await subscriber.connection.writeAtomic(event, jsonEncoder).error
                subscribers[id]?.pendingEventsCount -= 1
                if error != nil { subscribers.removeValue(forKey: id) }
            }
        }
    }
}
