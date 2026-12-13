import Foundation

struct RemoteSyncEvent: Decodable, Identifiable {
    let eventID: UUID
    let deviceSeq: Int64
    let type: String
    let payloadCiphertext: String
    let routing: RemoteEventRouting
    let createdAt: String
    var id: UUID { eventID }
}

struct RemoteEventRouting: Decodable {
    let messageID: UUID?
    let conversationID: UUID?
    let senderDeviceID: UUID?
    let senderUserID: UUID?
    let encryptionVersion: Int?
    let keyVersion: Int?
    let messageKeyIndex: Int64?
    let revision: Int?
    let recipientDeviceID: UUID?
    let revokedDeviceID: UUID?
    let mutationEventID: UUID?
    var controlID: UUID? = nil
}

struct RemoteSyncPage: Decodable {
    let events: [RemoteSyncEvent]
    let nextCursor: Int64
}

/// Fetches server events without applying them as local MessageEvent values.
/// Ack is deliberately separate: an unauthenticated envelope must not advance the cursor.
struct RemoteMessageSyncProvider {
    let client: RemoteAPIClient

    func fetch(after cursor: Int64, limit: Int = 100) async throws -> RemoteSyncPage {
        try await client.json(RemoteSyncPage.self, path: "/sync/events?cursor=\(cursor)&limit=\(limit)")
    }

    func acknowledge(_ cursor: Int64) async throws {
        _ = try await client.request("POST", path: "/sync/ack",
                                     body: JSONEncoder().encode(["cursor": cursor]))
    }
}

/// A WebSocket frame is only a hint to call cursor sync; it is never applied as a message.
final class WebSocketTransport {
    private let client: RemoteAPIClient
    private let session: URLSession

    init(client: RemoteAPIClient, session: URLSession = RemoteAPIClient.ephemeralSession) {
        self.client = client
        self.session = session
    }

    func listen(onHint: @escaping @Sendable () -> Void) async {
        var delay = 3
        while !Task.isCancelled {
            let started = ContinuousClock.now
            do { try await connect(onHint: onHint) }
            catch {
                guard !Task.isCancelled else { return }
                // A renewed access token is obtained by the normal HTTP path.
                // Reconnects also recover events missed between socket lifetimes.
                if started.duration(to: .now) >= .seconds(60) { delay = 3 }
                onHint()
                do { try await Task.sleep(for: .seconds(delay)) }
                catch { return }
                delay = min(60, delay * 2)
            }
        }
    }

    private func connect(onHint: @escaping @Sendable () -> Void) async throws {
        struct Hint: Decodable { let deviceSeq: Int64? }
        let request = try await client.authenticatedWebSocketRequest()
        let socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = 64 * 1024
        socket.resume()
        defer { socket.cancel(with: .normalClosure, reason: nil) }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                socket.sendPing { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                }
            }
            onHint()
            while !Task.isCancelled {
                let frame = try await socket.receive()
                let payload: Data
                switch frame {
                case .string(let text): payload = Data(text.utf8)
                case .data(let data): payload = data
                @unknown default: continue
                }
                // Presence and typing are transient and do not advance the cursor.
                if (try? JSONDecoder().decode(Hint.self, from: payload))?.deviceSeq != nil {
                    onHint()
                }
            }
        } onCancel: {
            socket.cancel(with: .normalClosure, reason: nil)
        }
    }
}
