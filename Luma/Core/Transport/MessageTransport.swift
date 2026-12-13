import Foundation

/// Local simulation keeps events pending until the receiver commits them.
@MainActor
protocol MessageTransport {
    func sendMessage(_ event: MessageEvent, to endpoint: String) throws
    func pendingMessages(for endpoint: String) throws -> [MessageEvent]
    func completeMessage(_ eventID: UUID, for endpoint: String) throws
}

/// In-memory two-endpoint simulator. It does not report real delivery or network state.
@MainActor
final class MockMessageTransport: MessageTransport {
    private var mailboxes: [String: [MessageEvent]] = [:]

    func sendMessage(_ event: MessageEvent, to endpoint: String) throws {
        mailboxes[endpoint, default: []].append(event)
    }

    func pendingMessages(for endpoint: String) throws -> [MessageEvent] { mailboxes[endpoint] ?? [] }

    func completeMessage(_ eventID: UUID, for endpoint: String) throws {
        mailboxes[endpoint]?.removeAll { $0.id == eventID }
    }
}
