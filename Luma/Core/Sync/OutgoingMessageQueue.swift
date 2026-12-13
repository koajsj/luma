import Foundation
import SwiftData

enum OutgoingQueueError: LocalizedError {
    case missing, identityChanged, recipientRevoked, readPaused, unconfirmed
    var errorDescription: String? {
        switch self {
        case .missing: "待发请求已不存在，请复制消息内容后重新发送"
        case .unconfirmed: "与该好友的加密请求尚未确认，暂时无法更改身份或移除好友。请保留本机数据并核对同步状态。"
        case .readPaused: "已读回执已关闭。未确认的回执包含首次握手，相关发送已暂停。重新开启后将重试原回执。"
        case .recipientRevoked: "原请求包含已撤销设备，无法重试。请先核对其他设备的消息状态。"
        case .identityChanged: "好友身份密钥已变化，请重新核对后重新发送消息"
        }
    }
}

/// Persists the exact encrypted request before transmission. Retries reuse its ID and envelopes.
@MainActor
struct OutgoingMessageQueue {
    let context: ModelContext
    let ownerID: UUID
    let backendDeviceID: UUID
    let encryption: EncryptionService
    let client: RemoteAPIClient
    private static var draining = Set<UUID>()
    private let maxAttempts = 5

    func enqueue(messageID: UUID, request: Data) throws -> OutgoingMessageQueueItem {
        let item = OutgoingMessageQueueItem(ownerID: ownerID, backendDeviceID: backendDeviceID,
                                             messageID: messageID, encryptedRequest: Data())
        item.encryptedRequest = try encryption.encrypt(request, authenticatedData: binding(item)).bytes
        context.insert(item)
        return item
    }

    func requestBytes(_ item: OutgoingMessageQueueItem) throws -> Data {
        try encryption.decrypt(EncryptedData(bytes: item.encryptedRequest), authenticatedData: binding(item))
    }

    func drain(validate: ((OutgoingMessageQueueItem) async throws -> Void)? = nil,
               checkAccess: ((OutgoingMessageQueueItem) throws -> Void)? = nil,
               prepare: (OutgoingMessageQueueItem, Data) async throws -> Data,
               afterPrepared: ((OutgoingMessageQueueItem, Data) throws -> Void)? = nil,
               send: ((Data, UUID) async throws -> Void)? = nil) async throws {
        guard !Self.draining.contains(backendDeviceID) else { return }
        Self.draining.insert(backendDeviceID)
        defer { Self.draining.remove(backendDeviceID) }
        let owner = ownerID, device = backendDeviceID
        // Older clients could stop between the acknowledged save and removal.
        let acknowledged = try context.fetch(FetchDescriptor<OutgoingMessageQueueItem>(predicate: #Predicate {
            $0.ownerID == owner && $0.backendDeviceID == device && $0.state == "sent"
        }))
        if !acknowledged.isEmpty {
            for item in acknowledged { context.delete(item) }
            try context.save()
        }
        var head = FetchDescriptor<OutgoingMessageQueueItem>(predicate: #Predicate {
            $0.ownerID == owner && $0.backendDeviceID == device && ($0.state == "pending" || $0.state == "sending" || $0.state == "failed")
        }, sortBy: [SortDescriptor(\.createdAt), SortDescriptor(\.id)])
        head.fetchLimit = 1
        // Never hold a list of SwiftData objects over a suspension: account or
        // device cleanup may remove later rows while this request is in flight.
        while let item = try context.fetch(head).first {
            try Task.checkCancellation()
            // Do not let a later message overtake one waiting for its retry window.
            guard item.state == "pending" || item.state == "sending",
                  item.attempts < maxAttempts, item.nextAttemptAt <= .now else { return }
            let itemID = item.id, messageID = item.messageID
            func requireCurrentItem(onFailure: Error? = nil) throws {
                guard let current = try context.fetch(FetchDescriptor<OutgoingMessageQueueItem>(
                    predicate: #Predicate { $0.id == itemID && $0.ownerID == owner && $0.backendDeviceID == device }
                )).first, try context.message(id: messageID) != nil else { throw OutgoingQueueError.missing }
                guard current.state != "identityChanged" else { throw OutgoingQueueError.identityChanged }
                guard current.state == "pending" || current.state == "sending", current.attempts < maxAttempts else {
                    throw onFailure ?? OutgoingQueueError.missing
                }
            }
            guard let message = try context.message(id: messageID) else {
                // A crypto journal may still refer to this exact request. Cleanup
                // must resolve it; a retry must not silently discard the only outbox.
                throw OutgoingQueueError.missing
            }
            do {
                var body: Data
                do {
                    body = try requestBytes(item)
                } catch {
                    // A damaged request cannot become valid through network retries.
                    item.attempts = maxAttempts
                    item.state = "failed"
                    message.deliveryStatus = .failed
                    try context.save()
                    throw error
                }
                try await validate?(item)
                try requireCurrentItem()
                try checkAccess?(item)
                item.state = "sending"
                try context.save()
                if !item.prepared {
                    body = try await prepare(item, body)
                    try requireCurrentItem()
                    try checkAccess?(item)
                    item.encryptedRequest = try encryption.encrypt(body, authenticatedData: binding(item)).bytes
                    item.prepared = true
                    try context.save()
                }
                // A v4 ratchet advance is finalized only after the exact encrypted request
                // is durable in the outbox, and before any network transmission.
                try afterPrepared?(item, body)
                if let send { try await send(body, item.messageID) }
                else {
                    _ = try await client.request("POST", path: "/messages", body: body,
                        extraHeaders: ["Idempotency-Key": item.messageID.uuidString.lowercased()])
                }
                try requireCurrentItem()
                try checkAccess?(item)
                guard item.state == "sending" else { throw OutgoingQueueError.missing }
                // Sync can deliver a receipt before the original HTTP response.
                if message.deliveryStatus == .sending || message.deliveryStatus == .failed {
                    message.deliveryStatus = .sent
                }
                context.delete(item)
                do { try context.save() }
                catch { context.rollback(); throw error }
            } catch {
                // Cleanup, identity changes or logout may have occurred during I/O.
                // Do not resurrect deleted models or mark old requests successful.
                try requireCurrentItem(onFailure: error)
                try checkAccess?(item)
                if case OutgoingQueueError.recipientRevoked = error {
                    item.state = "failed"
                    message.deliveryStatus = .failed
                    try context.save()
                    throw error
                }
                if (error as? V4VaultError) == .pendingOperation {
                    // A receiving transaction must finish first; this is not a failed
                    // delivery attempt and must not exhaust the network retry budget.
                    item.state = "pending"
                    item.nextAttemptAt = Date().addingTimeInterval(3)
                    try context.save()
                    throw error
                }
                if case DeviceSessionError.identityKeyChanged = error {
                    item.attempts = maxAttempts
                    item.state = "identityChanged"
                    message.deliveryStatus = .failed
                    try context.save()
                    throw error
                }
                if error is CancellationError || (error as? URLError)?.code == .cancelled {
                    item.state = "pending"
                    item.nextAttemptAt = .now
                    try context.save()
                    throw error
                }
                item.attempts += 1
                item.state = item.attempts >= maxAttempts ? "failed" : "pending"
                if item.state == "failed" { message.deliveryStatus = .failed }
                item.nextAttemptAt = Date().addingTimeInterval(min(300, pow(2, Double(item.attempts)) * 3))
                try context.save()
                throw error
            }
        }
    }

    func retryFailed(messageID: UUID) throws {
        let owner = ownerID, device = backendDeviceID
        let items = try context.fetch(FetchDescriptor<OutgoingMessageQueueItem>(predicate: #Predicate {
            $0.ownerID == owner && $0.backendDeviceID == device && $0.messageID == messageID
        }))
        if items.contains(where: { $0.state == "recipientRevoked" }) { throw OutgoingQueueError.recipientRevoked }
        if items.contains(where: { $0.state == "identityChanged" }) { throw OutgoingQueueError.identityChanged }
        guard let item = items.first(where: { $0.state == "failed" }) else { throw OutgoingQueueError.missing }
        item.attempts = 0; item.state = "pending"; item.nextAttemptAt = .now
        if let message = try context.message(id: messageID) {
            message.deliveryStatus = .sending
        }
        try context.save()
    }

    private func binding(_ item: OutgoingMessageQueueItem) -> Data {
        Data("luma-outbox-v1|\(ownerID.uuidString)|\(item.id.uuidString)|\(item.messageID.uuidString)".utf8)
    }
}
