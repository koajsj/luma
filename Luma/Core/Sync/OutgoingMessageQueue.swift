import Foundation
import SwiftData

enum OutgoingQueueError: LocalizedError {
    case missing, identityChanged, recipientRevoked, readPaused, unconfirmed
    case attachmentUnavailable, attachmentLost, awaitingAcceptance
    var errorDescription: String? {
        switch self {
        case .attachmentUnavailable: "原附件已失效或无法关联。已保留加密请求并暂停相关发送，请勿清除本机数据。"
        case .attachmentLost: "缺少可验证的原始附件密文，无法在本机补传。相关发送已暂停。"
        case .awaitingAcceptance: "正在等待原提交确认。加密请求已保留，相关发送已暂停。"
        case .missing: "待发请求已不存在，请复制消息内容后重新发送"
        case .unconfirmed: "与该好友的加密请求尚未确认，暂时无法更改身份或移除好友。请保留本机数据并核对同步状态。"
        case .readPaused: "已读回执已关闭。未确认的回执包含首次握手，相关发送已暂停。重新开启后将重试原回执。"
        case .recipientRevoked: "原请求包含已撤销设备，无法重试。请先核对其他设备的消息状态。"
        case .identityChanged: "好友身份密钥已变化，请重新核对后重新发送消息"
        }
    }
}

// Network attempts belong to the outbox. A delayed callback can never
// downgrade an accepted, delivered or read message to a retry state.
extension Message {
    func advanceDelivery(to next: MessageDeliveryStatus, at time: Date? = nil) {
        switch (deliveryStatus, next) {
        case (.read, _), (.delivered, .sending), (.delivered, .sent), (.delivered, .failed),
             (.sent, .sending), (.sent, .failed):
            return
        default:
            if next == .delivered || next == .read { deliveredAt = deliveredAt ?? time }
            if next == .read { readAt = readAt ?? time }
            if deliveryStatus != next { deliveryStatus = next }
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

    private func recordAcceptance(_ item: OutgoingMessageQueueItem, message: Message) throws -> [UUID] {
        let messageID = message.id
        do {
            let uploads = message.type == .text ? [] : try context.fetch(FetchDescriptor<Attachment>(
                predicate: #Predicate { $0.messageID == messageID }
            )).map(\.id)
            message.advanceDelivery(to: .sent)
            context.delete(item)
            try context.save()
            return uploads
        } catch {
            context.rollback()
            throw error
        }
    }

    private func cleanAcceptedUploads(_ ids: [UUID]) throws {
        // A removal failure after durable acceptance cannot unconfirm the send.
        let files = FileTransferService(ownerID: ownerID, encryption: encryption)
        for id in ids { try files.clearPendingUpload(attachmentID: id) }
    }

    private func parkForAcceptance(_ item: OutgoingMessageQueueItem, message: Message, retryAt: Date) throws {
        item.state = "awaitingAcceptance"
        item.nextAttemptAt = retryAt
        message.advanceDelivery(to: .failed)
        do { try context.save() } catch { context.rollback(); throw error }
    }

    private func confirmHiddenAttachments(checkAccess: ((OutgoingMessageQueueItem) throws -> Void)?,
                                          lookup: (Data, UUID) async throws -> Bool,
                                          acknowledge: (UUID) throws -> Void) async throws {
        let owner = ownerID, device = backendDeviceID, now = Date.now
        let candidates = try context.fetch(FetchDescriptor<OutgoingMessageQueueItem>(predicate: #Predicate {
            $0.ownerID == owner && $0.backendDeviceID == device && $0.prepared && $0.nextAttemptAt <= now &&
                ($0.state == "awaitingAcceptance" || $0.state == "attachmentUnavailable" ||
                 $0.state == "attachmentLost" || $0.state == "pending" || $0.state == "sending" || $0.state == "failed")
        }, sortBy: [SortDescriptor(\.nextAttemptAt), SortDescriptor(\.id)])).map(\.id)
        var remaining = 4
        for id in candidates {
            guard let item = try context.fetch(FetchDescriptor<OutgoingMessageQueueItem>(
                predicate: #Predicate { $0.id == id }
            )).first, item.state != "recipientRevoked", item.state != "identityChanged",
                let message = try context.message(id: item.messageID), message.isMine, message.deviceID == device,
                message.type != .text, item.state == "awaitingAcceptance" || !message.isContentAvailable else { continue }
            try checkAccess?(item)
            // Persist the read-only restriction before I/O. A miss, old server
            // or restart must not send the item through the write path again.
            try parkForAcceptance(item, message: message, retryAt: Date().addingTimeInterval(300))
            let messageID = item.messageID
            let accepted = try await lookup(requestBytes(item), messageID)
            // A delayed miss must also stop an obsolete drain before it can
            // advance to another queued write.
            try checkAccess?(item)
            guard item.modelContext === context, !item.isDeleted, item.state == "awaitingAcceptance",
                  let current = try context.message(id: messageID) else { throw CancellationError() }
            if accepted {
                try acknowledge(messageID)
                try cleanAcceptedUploads(recordAcceptance(item, message: current))
            }
            remaining -= 1
            if remaining == 0 { return }
        }
    }

    func drain(parkedChats: (() throws -> Set<UUID>?)? = nil,
               validate: ((OutgoingMessageQueueItem) async throws -> Void)? = nil,
               checkAccess: ((OutgoingMessageQueueItem) throws -> Void)? = nil,
               prepare: (OutgoingMessageQueueItem, Data) async throws -> Data,
               stagePrepared: ((OutgoingMessageQueueItem, Data) throws -> Void)? = nil,
               afterPrepared: ((OutgoingMessageQueueItem, Data) throws -> Void)? = nil,
               acceptance: (lookup: (Data, UUID) async throws -> Bool,
                            acknowledge: (UUID) throws -> Void)? = nil,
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
        // Inspect parked items before applying write-order fences. Lookup does
        // not advance a chain or wait for the current peer directory.
        if let acceptance {
            try await confirmHiddenAttachments(checkAccess: checkAccess,
                lookup: acceptance.lookup, acknowledge: acceptance.acknowledge)
        }
        var head = FetchDescriptor<OutgoingMessageQueueItem>(predicate: #Predicate {
            $0.ownerID == owner && $0.backendDeviceID == device && ($0.state == "pending" || $0.state == "sending" || $0.state == "failed")
        }, sortBy: [SortDescriptor(\.createdAt), SortDescriptor(\.id)])
        head.fetchLimit = 1
        // A parked attachment is still the head of its own conversation.
        // Other chats must also pass the exact recipient overlap check in the
        // repository before preparing or transmitting (including own devices).
        func nextItem() throws -> OutgoingMessageQueueItem? {
            head.fetchOffset = 0
            guard let parkedChats else {
                // Callers without a routing proof may never bypass a parked request.
                guard try context.fetchCount(FetchDescriptor<OutgoingMessageQueueItem>(predicate: #Predicate {
                    $0.ownerID == owner && $0.backendDeviceID == device &&
                        ($0.state == "attachmentLost" || $0.state == "attachmentUnavailable" || $0.state == "awaitingAcceptance")
                })) == 0 else { return nil }
                return try context.fetch(head).first
            }
            guard let blocked = try parkedChats() else { return nil }
            guard !blocked.isEmpty else { return try context.fetch(head).first }
            while let row = try context.fetch(head).first {
                guard let message = try context.message(id: row.messageID) else { throw OutgoingQueueError.missing }
                if !blocked.contains(message.conversationID) { return row }
                head.fetchOffset = (head.fetchOffset ?? 0) + 1
            }
            return nil
        }
        // Never hold a list of SwiftData objects over a suspension: account or
        // device cleanup may remove later rows while this request is in flight.
        while let item = try nextItem() {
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
            var acknowledgedUploads: [UUID] = []
            do {
                var body: Data
                do {
                    body = try requestBytes(item)
                } catch {
                    // A damaged request cannot become valid through network retries.
                    item.attempts = maxAttempts
                    item.state = "failed"
                    message.advanceDelivery(to: .failed)
                    try context.save()
                    throw error
                }
                if item.prepared, message.type != .text, !message.isContentAvailable {
                    throw OutgoingQueueError.awaitingAcceptance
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
                    do {
                        item.encryptedRequest = try encryption.encrypt(body, authenticatedData: binding(item)).bytes
                        item.prepared = true
                        try stagePrepared?(item, body)
                        try context.save()
                    } catch {
                        context.rollback()
                        throw error
                    }
                }
                if message.type != .text, !message.isContentAvailable {
                    throw OutgoingQueueError.awaitingAcceptance
                }
                // A v4 ratchet advance is finalized only after the exact encrypted request
                // is durable in the outbox, and before any network transmission.
                try afterPrepared?(item, body)
                if let send { try await send(body, item.messageID) }
                else {
                    let receipt = try await client.request("POST", path: "/messages", body: body,
                        extraHeaders: ["Idempotency-Key": messageID.uuidString.lowercased()])
                    try StorageReceipt.validate(receipt, id: messageID, field: \.messageID)
                }
                try requireCurrentItem()
                try checkAccess?(item)
                guard item.state == "sending" else { throw OutgoingQueueError.missing }
                // Sync can deliver a receipt before the original HTTP response.
                acknowledgedUploads = try recordAcceptance(item, message: message)
            } catch {
                // Cleanup, identity changes or logout may have occurred during I/O.
                // Do not resurrect deleted models or mark old requests successful.
                try requireCurrentItem(onFailure: error)
                try checkAccess?(item)
                if item.prepared, case OutgoingQueueError.awaitingAcceptance = error {
                    try parkForAcceptance(item, message: message, retryAt: .now)
                    throw error
                }
                if item.prepared, let failure = error as? OutgoingQueueError,
                   failure == .attachmentLost || failure == .attachmentUnavailable {
                    // Park the exact request. Its recipients stay fenced by
                    // checkPausedRecipients, including the sender's other devices.
                    item.state = failure == .attachmentLost ? "attachmentLost" : "attachmentUnavailable"
                    message.advanceDelivery(to: .failed)
                    try context.save()
                    throw failure
                }
                if case OutgoingQueueError.recipientRevoked = error {
                    item.state = "failed"
                    message.advanceDelivery(to: .failed)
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
                    message.advanceDelivery(to: .failed)
                    try context.save()
                    throw error
                }
                if case RemoteError.deviceRevoked = error { throw error }
                if error is CancellationError || (error as? URLError)?.code == .cancelled {
                    item.state = "pending"
                    item.nextAttemptAt = .now
                    try context.save()
                    throw error
                }
                item.attempts += 1
                item.state = item.attempts >= maxAttempts ? "failed" : "pending"
                if item.state == "failed" { message.advanceDelivery(to: .failed) }
                item.nextAttemptAt = Date().addingTimeInterval(min(300, pow(2, Double(item.attempts)) * 3))
                try context.save()
                throw error
            }
            try cleanAcceptedUploads(acknowledgedUploads)
        }
    }

    func retryFailed(messageID: UUID) throws {
        let owner = ownerID, device = backendDeviceID
        let items = try context.fetch(FetchDescriptor<OutgoingMessageQueueItem>(predicate: #Predicate {
            $0.ownerID == owner && $0.backendDeviceID == device && $0.messageID == messageID
        }))
        if items.contains(where: { $0.state == "recipientRevoked" }) { throw OutgoingQueueError.recipientRevoked }
        if items.contains(where: { $0.state == "identityChanged" }) { throw OutgoingQueueError.identityChanged }
        if let confirmation = items.first(where: { $0.state == "awaitingAcceptance" }) {
            confirmation.nextAttemptAt = .now
            do { try context.save() } catch { context.rollback(); throw error }
            return
        }
        guard let item = items.first(where: {
            $0.state == "failed" || $0.state == "attachmentUnavailable" || $0.state == "attachmentLost"
        }) else { throw OutgoingQueueError.missing }
        let message = try context.message(id: messageID)
        if item.prepared, let message, message.type != .text, !message.isContentAvailable {
            try parkForAcceptance(item, message: message, retryAt: .now)
            return
        }
        if item.state == "attachmentLost", message?.isContentAvailable != true { throw OutgoingQueueError.attachmentLost }
        item.attempts = 0; item.state = "pending"; item.nextAttemptAt = .now
        if let message {
            message.advanceDelivery(to: .sending)
        }
        try context.save()
    }

    private func binding(_ item: OutgoingMessageQueueItem) -> Data {
        Data("luma-outbox-v1|\(ownerID.uuidString)|\(item.id.uuidString)|\(item.messageID.uuidString)".utf8)
    }
}
