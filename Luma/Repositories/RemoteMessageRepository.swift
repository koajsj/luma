import CryptoKit
import Foundation
import SwiftData

private struct V3TextPayload: Codable {
    let kind: String
    let senderUserID: String
    let targetUserID: String
    let text: String
    let revision: Int?

    init(kind: String, senderUserID: String, targetUserID: String, text: String, revision: Int? = nil) {
        self.kind = kind
        self.senderUserID = senderUserID
        self.targetUserID = targetUserID
        self.text = text
        self.revision = revision
    }
}

@MainActor
private enum V4EventDrain {
    static var inFlight = Set<UUID>()
}

@MainActor
private extension RemoteMessageRepository {
    func eventBinding(_ item: V4PendingEvent) -> Data {
        Data("luma-v4-event-outbox|\(user.id.uuidString)|\(item.backendDeviceID.uuidString)|\(item.eventID.uuidString)".utf8)
    }

    func submitV4Event(_ event: V4EventEnvelope, friend: Friend) async throws {
        try stageV4Event(event, friend: friend)
        do { try context.save() } catch { context.rollback(); throw error }
        try await retryV4Events()
    }

    func stageV4Event(_ event: V4EventEnvelope, friend: Friend) throws {
        try client.requireCurrentSession()
        guard try security.currentUserID() == user.userID,
              friend.ownerID == user.id, friend.sessionStatus != "identityKeyChanged",
              friend.identityFingerprint != nil else { throw V4ProtocolError.untrustedIdentity }
        let item = V4PendingEvent(eventID: event.eventID, ownerID: user.id,
            backendDeviceID: registration.backendDeviceID, messageID: event.messageID,
            encryptedRequest: Data())
        item.encryptedRequest = try security.encryptionService().encrypt(
            JSONEncoder().encode(event), authenticatedData: eventBinding(item)).bytes
        item.encryptedPayload = item.encryptedRequest
        context.insert(item)
    }

    func retryV4Events() async throws {
        try client.requireCurrentSession()
        guard !V4EventDrain.inFlight.contains(registration.backendDeviceID) else { return }
        V4EventDrain.inFlight.insert(registration.backendDeviceID)
        defer { V4EventDrain.inFlight.remove(registration.backendDeviceID) }
        let owner = user.id, device = registration.backendDeviceID, generation = security.authorizationGeneration
        let paused = Date.distantFuture
        var head = FetchDescriptor<V4PendingEvent>(predicate: #Predicate {
            $0.ownerID == owner && $0.backendDeviceID == device && $0.nextAttemptAt < paused
        }, sortBy: [SortDescriptor(\.createdAt), SortDescriptor(\.eventID)])
        head.fetchLimit = 1
        while let item = try context.fetch(head).first {
            func checkEvent() throws {
                try client.requireCurrentSession()
                guard security.authorizationGeneration == generation, item.modelContext === context,
                      !item.isDeleted, item.nextAttemptAt < paused else { throw CancellationError() }
            }
            guard try security.currentUserID() == user.userID else { throw MessageStoreError.locked }
            guard let queuedMessage = try context.message(id: item.messageID),
                  queuedMessage.transportEncryptionVersion == 4 else { throw V4ProtocolError.invalidMessage }
            let chatID = queuedMessage.conversationID
            guard let queuedConversation = try context.fetch(FetchDescriptor<Conversation>(predicate: #Predicate {
                $0.id == chatID && $0.ownerID == owner
            })).first else { throw V4ProtocolError.invalidMessage }
            let friendID = queuedConversation.friendID
            guard let queuedFriend = try context.fetch(FetchDescriptor<Friend>(predicate: #Predicate {
                $0.id == friendID && $0.ownerID == owner
            })).first else { throw V4ProtocolError.untrustedIdentity }
            // Skip the entire blocked peer, not a single revision. Its durable
            // trust flag survives restart; no extra queue state is needed.
            guard let parked = try parkedAttachmentChats() else { return }
            if queuedFriend.sessionStatus == "identityKeyChanged" || parked.contains(chatID) {
                head.fetchOffset = (head.fetchOffset ?? 0) + 1
                continue
            }
            // Re-scan from the head after any suspension or queue mutation.
            head.fetchOffset = 0
            guard item.nextAttemptAt <= .now else { return }
            do {
                let original = try localEvent(from: item)
                // Check persisted routing against the authenticated intent even
                // after a restart when the sealed wire request already exists.
                guard original.eventID == item.eventID, original.messageID == item.messageID,
                      original.actorDeviceID == device, original.actorUserID == registration.backendUserID,
                      original.conversationID == queuedConversation.remoteID else {
                    throw V4ProtocolError.invalidMessage
                }
                if original.kind == .read && !security.preferences.readReceipts {
                    // A sealed read can carry another device's only handshake. If it
                    // may already have advanced the chain, retain it without sending.
                    if item.prepared, try containsInitialEnvelope(item) {
                        throw OutgoingQueueError.readPaused
                    }
                    guard try v4Sessions.recovery.cancelUnsubmitted(item.eventID) else { return }
                    try v4Vault.cancelOutgoing(userID: user.userID,
                        deviceID: registration.backendDeviceID, messageID: item.eventID)
                    context.delete(item)
                    try context.save()
                    continue
                }
                guard let pinned = queuedFriend.identityFingerprint,
                    pinned == (try await identityFingerprint(for: queuedFriend)) else {
                    throw V4ProtocolError.untrustedIdentity
                }
                guard let remoteUserID = queuedFriend.remoteUserID else { throw V4ProtocolError.untrustedIdentity }
                try verifyV4PeerAccess(remoteUserID: remoteUserID, fingerprint: pinned)
                try checkEvent()
                let bytes: Data
                if item.prepared {
                    bytes = try security.encryptionService().decrypt(EncryptedData(bytes: item.encryptedRequest),
                        authenticatedData: eventBinding(item))
                } else {
                    let targets: [V4SendTarget]
                    if let pending = try v4Vault.outgoingPending(userID: user.userID,
                        deviceID: registration.backendDeviceID), pending.messageID == original.eventID {
                        targets = []
                    } else {
                        try await v4Prekeys.ensurePublished()
                        func checkClaim() throws {
                            try checkEvent()
                            try verifyV4PeerAccess(remoteUserID: remoteUserID, fingerprint: pinned)
                            guard original.kind != .read || security.preferences.readReceipts else { throw CancellationError() }
                        }
                        let peer = try await v4Bundles(for: remoteUserID, fingerprint: pinned, checkAccess: checkClaim)
                        let own = try await v4Bundles(for: registration.backendUserID,
                            fingerprint: requiredOwnFingerprint(), checkAccess: checkClaim)
                        try verifyV4PeerAccess(remoteUserID: remoteUserID, fingerprint: pinned)
                        targets = peer.map { .init(remoteUserID: remoteUserID, bundle: $0) } +
                            own.filter { $0.deviceID != registration.backendDeviceID }
                                .map { .init(remoteUserID: registration.backendUserID, bundle: $0) }
                    }
                    try checkEvent()
                    guard original.kind != .read || security.preferences.readReceipts else {
                        throw CancellationError()
                    }
                    if !targets.isEmpty {
                        try checkPausedRecipients(Set(targets.map(\.bundle.deviceID)), preparing: true)
                    }
                    bytes = try v4Sessions.prepareEvent(original, targets: targets)
                    item.encryptedRequest = try security.encryptionService().encrypt(bytes,
                        authenticatedData: eventBinding(item)).bytes
                    item.prepared = true
                    try context.save()
                }
                try checkPausedRecipients(in: bytes)
                try v4Sessions.commitPreparedSend(messageID: item.eventID)
                try v4Sessions.recovery.markSubmitted(item.eventID)
                let receipt = try await client.request("POST", path: "/messages/v4/events", body: bytes,
                    extraHeaders: ["Idempotency-Key": item.eventID.uuidString.lowercased()], beforeTransmission: {
                        try verifyV4PeerAccess(remoteUserID: remoteUserID, fingerprint: pinned)
                        guard original.kind != .read || security.preferences.readReceipts else {
                            throw V4ProtocolError.invalidMessage
                        }
                        try checkEvent()
                    })
                try checkEvent()
                try StorageReceipt.validate(receipt, id: item.eventID, field: \.eventID)
                try verifyV4PeerAccess(remoteUserID: remoteUserID, fingerprint: pinned)
                try v4Sessions.recovery.acknowledgeApplication(item.eventID)
                try applyOwnV4Event(original, acknowledging: item)
            } catch {
                if error is CancellationError { throw error }
                if case RemoteError.deviceRevoked = error { throw error }
                if error is OutgoingQueueError { throw error }
                try checkEvent()
                guard try security.currentUserID() == user.userID else { throw MessageStoreError.locked }
                if (error as? V4ProtocolError) == .untrustedIdentity { throw error }
                if (error as? V4VaultError) == .pendingOperation { throw error }
                // A long outage must not permanently block this event and every later
                // revision. Keep a bounded delay while preserving the exact request.
                item.attempts = min(5, item.attempts + 1)
                item.nextAttemptAt = Date().addingTimeInterval(min(300, pow(2, Double(item.attempts)) * 3))
                try context.save()
                throw error
            }
            // The acknowledged event is already removed. Cleanup failure must
            // not re-enter the network retry path for that deleted outbox row.
            if queuedMessage.deleted && queuedMessage.type != .text {
                try FileTransferService(ownerID: owner, encryption: security.encryptionService()).removeOrphans(in: context)
            }
        }
    }

    func localEvent(from item: V4PendingEvent) throws -> V4EventEnvelope {
        let bytes = try security.encryptionService().decrypt(
            EncryptedData(bytes: item.encryptedPayload), authenticatedData: eventBinding(item))
        return try JSONDecoder().decode(V4EventEnvelope.self, from: bytes)
    }

    func reactionStateBinding(_ message: Message) -> Data {
        Data("luma-v4-reaction-state-v1|\(user.id.uuidString)|\(message.conversationID.uuidString)|\(message.id.uuidString)".utf8)
    }

    func reactionLedger(_ message: Message) throws -> V4ReactionLedger {
        guard let bytes = message.encryptedReactionState else { return V4ReactionLedger() }
        let plaintext = try security.encryptionService().decrypt(EncryptedData(bytes: bytes),
            authenticatedData: reactionStateBinding(message))
        let ledger = try JSONDecoder().decode(V4ReactionLedger.self, from: plaintext)
        guard ledger.version == 1 else { throw V4ProtocolError.invalidMessage }
        return ledger
    }

    func applyV4Reaction(_ event: V4EventEnvelope, to message: Message) throws {
        guard let emoji = event.text, ["👍", "❤️", "😂", "‼️"].contains(emoji),
              ["add", "remove"].contains(event.reactionAction ?? "") else { throw V4ProtocolError.invalidMessage }
        // Legacy payloads have no causal order. Authenticate and commit them, but
        // do not let an unorderable remote operation change even a legacy snapshot.
        guard event.reactionOrder != nil else { return }
        var ledger = try reactionLedger(message)
        let replaces = try ledger.accept(event)
        let bytes = try security.encryptionService().encrypt(JSONEncoder().encode(ledger),
            authenticatedData: reactionStateBinding(message)).bytes
        let reactorID = event.actorUserID == registration.backendUserID ? user.userID :
            try context.fetch(FetchDescriptor<Friend>()).first(where: {
                $0.ownerID == user.id && $0.remoteUserID == event.actorUserID
            })?.userID
        guard let reactorID else { throw V4ProtocolError.untrustedIdentity }
        message.encryptedReactionState = bytes
        // Expiration is checked here too: cleanup might not have run before sync.
        if !message.isContentAvailable {
            let target = message.id
            for row in try context.fetch(FetchDescriptor<Reaction>(predicate: #Predicate { $0.messageID == target })) {
                context.delete(row)
            }
            if message.deleted {
                try MessageStore(context: context, encryption: security.encryptionService()).retainV4Tombstone(for: message)
            }
            return
        }
        guard replaces else { return }
        let target = event.messageID
        let rows = try context.fetch(FetchDescriptor<Reaction>(predicate: #Predicate {
            $0.messageID == target && $0.reactorID == reactorID
        }))
        if event.reactionAction == "remove" {
            for row in rows { context.delete(row) }
        } else if let existing = rows.first {
            existing.emoji = emoji
            for row in rows.dropFirst() { context.delete(row) }
        } else { context.insert(Reaction(messageID: event.messageID, emoji: emoji, reactorID: reactorID)) }
    }

    func applyV4Control(_ event: RemoteSyncEvent) async throws {
        guard let messageID = event.routing.messageID,
              let mutationID = event.routing.mutationEventID,
              let sourceUser = event.routing.senderUserID,
              let sourceDevice = event.routing.senderDeviceID,
              let wire = Data(base64URL: event.payloadCiphertext),
              let envelope = try? JSONDecoder().decode(V4RatchetMessage.self, from: wire) else {
            throw V4ProtocolError.invalidMessage
        }
        let verifier = V4EventVerifier()
        let kind = try verifier.verifyRouting(event, envelope: envelope,
            localDeviceID: registration.backendDeviceID)
        let store = MessageStore(context: context, encryption: try security.encryptionService())
        guard let message = try context.message(id: messageID) ??
                store.restoreV4Tombstone(messageID: messageID, remoteConversationID: envelope.conversationID, owner: user) else {
            throw MessageStoreError.historyEvidenceMissing
        }
        guard message.transportEncryptionVersion == 4,
              let conversation = try context.fetch(FetchDescriptor<Conversation>()).first(where: {
                  $0.id == message.conversationID && $0.ownerID == user.id &&
                  $0.remoteID == envelope.conversationID
              }), let friend = try context.fetch(FetchDescriptor<Friend>()).first(where: {
                  $0.id == conversation.friendID && $0.ownerID == user.id &&
                  $0.sessionStatus != "identityKeyChanged"
              }) else { throw V4ProtocolError.invalidMessage }
        let isMine = sourceUser == registration.backendUserID
        let expectedUser = isMine ? registration.backendUserID : friend.remoteUserID
        guard sourceUser == expectedUser else { throw V4ProtocolError.untrustedIdentity }
        let fingerprint = try isMine ? requiredOwnFingerprint() :
            (friend.identityFingerprint ?? { throw V4ProtocolError.untrustedIdentity }())
        let sender = try await verifiedSender(for: sourceUser,
            deviceID: sourceDevice, expectedAccountFingerprint: fingerprint)
        guard try context.message(id: messageID)?.conversationID == conversation.id, try context.fetch(FetchDescriptor<Friend>()).contains(where: {
            $0.id == friend.id && $0.ownerID == user.id && $0.sessionStatus != "identityKeyChanged"
        }) else { throw V4ProtocolError.invalidMessage }
        let plaintext = try v4Sessions.decrypt(envelope, wire: wire, eventID: event.eventID,
            deviceSeq: event.deviceSeq, senderUserID: sourceUser, senderBundle: sender)
        let body = try JSONDecoder().decode(V4EventEnvelope.self, from: plaintext)
        try verifier.verifyAuthenticated(body, routing: event.routing, kind: kind, envelope: envelope)
        if let pending = try v4Vault.incomingPending(userID: user.userID,
            deviceID: registration.backendDeviceID) {
            try ensureV4Metadata(pending.session, friendID: isMine ? nil : friend.id)
        } else if let pending = try v4Sessions.recovery.vault.pendingForOperation(event.eventID).first?.1 {
            try ensureRecoveryMetadata(pending.next, remote: sourceDevice, friendID: isMine ? nil : friend.id)
        }
        switch kind {
        case .edit:
            guard sourceUser == (message.isMine ? registration.backendUserID : friend.remoteUserID),
                  let text = body.text, !text.isEmpty, text.utf8.count <= 16_384,
                  let revision = body.revision else { throw V4ProtocolError.invalidMessage }
            guard !message.deletedForEveryone || revision <= (message.remoteRevision ?? 1) else {
                throw V4ProtocolError.invalidMessage
            }
            try MessageStore(context: context, encryption: security.encryptionService())
                .applyVerifiedRemoteEdit(messageID: messageID, plaintext: Data(text.utf8),
                    revision: revision, at: body.occurredAt, eventID: mutationID)
        case .delete:
            guard sourceUser == (message.isMine ? registration.backendUserID : friend.remoteUserID),
                  let revision = body.revision else { throw V4ProtocolError.invalidMessage }
            if revision == (message.remoteRevision ?? 1) + 1 {
                message.deleted = true; message.deletedForEveryone = true
                message.deletedAt = body.occurredAt; message.remoteRevision = revision
                message.lastEventID = mutationID
                try store.retainV4Tombstone(for: message)
            } else if revision != message.remoteRevision { throw V4ProtocolError.replay }
        case .read:
            guard sourceUser != (message.isMine ? registration.backendUserID : friend.remoteUserID),
                  body.text == nil, let eventRevision = body.revision,
                  eventRevision >= 1,
                  eventRevision <= (message.remoteRevision ?? 1) else { throw V4ProtocolError.invalidMessage }
            if message.deleted { break }
            if message.isMine {
                guard security.preferences.readReceipts else { break }
                message.advanceDelivery(to: .read, at: body.occurredAt)
            } else {
                if message.readAt == nil {
                    conversation.unreadCount = max(0, (conversation.unreadCount ?? 0) - 1)
                }
                message.readAt = message.readAt ?? body.occurredAt
                message.deliveryStatus = .read
            }
        case .reaction:
            guard let eventRevision = body.revision,
                  eventRevision >= 1,
                  eventRevision <= (message.remoteRevision ?? 1) else { throw V4ProtocolError.invalidMessage }
            try applyV4Reaction(body, to: message)
        }
        try context.save()
    }
}

extension RemoteMessageRepository {
    func applyOwnV4Event(_ event: V4EventEnvelope, acknowledging item: V4PendingEvent? = nil) throws {
        // Retry bookkeeping must never save a partially applied mutation. The
        // business change and removal of its exact outbox row commit together.
        do {
            try applyLocalMutation(event)
            if let item { context.delete(item) }
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
    }

    private func applyLocalMutation(_ event: V4EventEnvelope) throws {
        guard try security.currentUserID() == user.userID else { throw MessageStoreError.locked }
        guard let message = try context.message(id: event.messageID),
              message.transportEncryptionVersion == 4 else { throw V4ProtocolError.invalidMessage }
        switch event.kind {
        case .edit:
            guard let text = event.text, let revision = event.revision else { throw V4ProtocolError.invalidMessage }
            try MessageStore(context: context, encryption: security.encryptionService())
                .applyVerifiedRemoteEdit(messageID: message.id, plaintext: Data(text.utf8),
                    revision: revision, at: event.occurredAt, eventID: event.eventID)
        case .delete:
            guard let revision = event.revision else { throw V4ProtocolError.invalidMessage }
            if revision == (message.remoteRevision ?? 1) + 1 {
                message.deleted = true; message.deletedForEveryone = true
                message.deletedAt = event.occurredAt; message.remoteRevision = revision
                try MessageStore(context: context, encryption: security.encryptionService()).retainV4Tombstone(for: message)
            } else if revision != message.remoteRevision { throw V4ProtocolError.invalidMessage }
        case .read:
            // The local reader's state is handled by markConversationRead.
            break
        case .reaction:
            try applyV4Reaction(event, to: message)
        }
    }

    /// Includes locally queued operations so offline clicks never reuse a counter.
    /// Called synchronously with enqueue; no network suspension separates them.
    func makeV4ReactionEvent(_ emoji: String, message: Message,
                                     conversation: Conversation) throws -> V4EventEnvelope {
        let ledger = try reactionLedger(message)
        var latest = ledger.winners[registration.backendUserID]
        let target = message.id, owner = user.id, reactor = user.userID
        var currentEmoji = try context.fetch(FetchDescriptor<Reaction>(predicate: #Predicate {
            $0.messageID == target && $0.reactorID == reactor
        })).first?.emoji
        for item in try context.fetch(FetchDescriptor<V4PendingEvent>(predicate: #Predicate {
            $0.ownerID == owner && $0.messageID == target
        })) {
            let event = try localEvent(from: item)
            guard event.kind == .reaction, event.actorUserID == registration.backendUserID,
                  let order = event.reactionOrder else { continue }
            try order.validate()
            let stamp = V4ReactionLedger.Stamp(counter: order.counter,
                deviceID: event.actorDeviceID, eventID: event.eventID)
            if latest.map({ $0.precedes(stamp) }) ?? true {
                latest = stamp
                currentEmoji = event.reactionAction == "add" ? event.text : nil
            }
        }
        let counter = latest?.counter ?? 0
        guard counter < UInt64.max - 1, let remote = conversation.remoteID else {
            throw V4ProtocolError.invalidMessage
        }
        return V4EventEnvelope(eventID: UUID(), messageID: message.id, conversationID: remote,
            actorUserID: registration.backendUserID, actorDeviceID: registration.backendDeviceID,
            kind: .reaction, revision: message.remoteRevision ?? 1, text: emoji,
            reactionAction: currentEmoji == emoji ? "remove" : "add", occurredAt: .now,
            reactionOrder: .init(counter: counter + 1))
    }

}

private struct V3ConversationResponse: Decodable { let id: UUID }

/// Online message boundary. Transport envelopes never become SwiftData ciphertext;
/// verified plaintext is re-encrypted by MessageStore with the local Master Key.
@MainActor
struct RemoteMessageRepository {
    let context: ModelContext
    let user: User
    let security: SecurityManager
    let client: RemoteAPIClient
    let registration: RemoteRegistration
    let recoveryConfiguration: V4RecoveryConfiguration = .current
    private let keychain = KeychainManager()
    private var v4Vault: V4SessionVault { V4SessionVault(keychain: keychain) }
    private var v4Sessions: V4MessageSessionService {
        V4MessageSessionService(vault: v4Vault, userID: user.userID,
            localDeviceID: registration.backendDeviceID,
            recoveryConfiguration: recoveryConfiguration, recoveryParticipant: try? localRecoveryParticipant())
    }
    private var v4Prekeys: V4PreKeyService {
        V4PreKeyService(context: context, user: user, registration: registration,
            client: client, vault: v4Vault, recoveryConfiguration: recoveryConfiguration)
    }

    func enqueueText(_ text: String, to friend: Friend, in conversation: Conversation) throws {
        try client.requireCurrentSession()
        guard try security.currentUserID() == user.userID, friend.ownerID == user.id,
              conversation.ownerID == user.id, conversation.friendID == friend.id else { throw MessageStoreError.locked }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 16_384 else { throw DeviceSessionError.invalidEnvelope }
        guard friend.identityFingerprint?.isEmpty == false else { throw DeviceSessionError.untrustedIdentity }
        guard friend.sessionStatus != "identityKeyChanged" else { throw DeviceSessionError.identityKeyChanged }
        let message = Message(conversationID: conversation.id, type: .text, isMine: true, senderID: user.userID)
        message.deliveryStatus = .sending
        message.transportEncryptionVersion = 4
        message.remoteRevision = 1
        message.deviceID = registration.backendDeviceID
        message.ciphertext = try security.encryptionService().encrypt(Data(value.utf8),
            authenticatedData: Data("luma-message-v1|\(message.id.uuidString)|\(conversation.id.uuidString)".utf8)).bytes
        _ = try outgoingQueue().enqueue(messageID: message.id, request: Data(value.utf8))
        context.insert(message)
        // Persist the cleared composer and its outbox entry in one local transaction.
        conversation.draft = nil
        do { try context.save() } catch { context.rollback(); throw error }
    }

    func enqueueAttachment(_ data: Data, name: String, type: MessageType,
                           to friend: Friend, in conversation: Conversation,
                           checkAccess: () throws -> Void = {}) async throws {
        try client.requireCurrentSession()
        let generation = security.authorizationGeneration
        let pinned = friend.identityFingerprint
        guard try security.currentUserID() == user.userID, friend.ownerID == user.id,
              conversation.ownerID == user.id, conversation.friendID == friend.id,
              friend.identityFingerprint?.isEmpty == false,
              friend.sessionStatus != "identityKeyChanged", type != .text,
              !name.isEmpty, name != ".", name != "..", !name.utf8.contains(0), name.utf8.count <= 255,
              !name.contains("/"), !name.contains("\\") else {
            throw V4AttachmentError.invalidDescriptor
        }
        guard data.count <= V4AttachmentCrypto.maxPlaintextSize else { throw V4AttachmentError.tooLarge }
        let message = Message(conversationID: conversation.id, type: type, isMine: true,
                              senderID: user.userID)
        message.deliveryStatus = .sending
        message.transportEncryptionVersion = 4
        message.remoteRevision = 1
        message.deviceID = registration.backendDeviceID
        let attachment = Attachment(messageID: message.id, type: type, path: "")
        let descriptor = V4AttachmentCrypto.makeDescriptor(attachmentID: attachment.id,
            messageID: message.id, conversationID: conversation.id, type: type,
            name: URL(fileURLWithPath: name).lastPathComponent)
        let metadata = AttachmentMetadata(name: descriptor.name, encryptedPath: nil,
                                          metadata: try JSONEncoder().encode(descriptor))
        attachment.encryptedMetadata = try security.encryptionService().encrypt(
            JSONEncoder().encode(metadata),
            authenticatedData: Data("luma-attachment-v1|\(attachment.id.uuidString)".utf8)).bytes
        message.ciphertext = try security.encryptionService().encrypt(Data("[\(type.rawValue)]".utf8),
            authenticatedData: Data("luma-message-v1|\(message.id.uuidString)|\(conversation.id.uuidString)".utf8)).bytes
        let files = FileTransferService(ownerID: user.id, encryption: try security.encryptionService())
        let attachmentID = attachment.id
        try await files.store(data, attachmentID: attachmentID, checkAccess: {
            try checkAccess()
            try client.requireCurrentSession()
            guard generation == security.authorizationGeneration, try security.currentUserID() == user.userID,
                  conversation.modelContext === context, !conversation.isDeleted,
                  friend.modelContext === context, !friend.isDeleted, conversation.friendID == friend.id,
                  friend.identityFingerprint == pinned, friend.sessionStatus != "identityKeyChanged" else {
                throw MessageStoreError.locked
            }
        }, commitReference: {
            do {
                _ = try outgoingQueue().enqueue(messageID: message.id,
                    request: JSONEncoder().encode(V4AttachmentIntent(kind: "attachment", attachmentID: attachment.id)))
                context.insert(message)
                context.insert(attachment)
                try context.save()
            } catch {
                context.rollback()
                try files.delete(attachmentID: attachmentID)
                throw error
            }
        })
    }

    // Resolve again after suspension without loading every account's contacts and chats.
    private func outgoingRoute(for item: OutgoingMessageQueueItem) throws -> (Message, Conversation, Friend) {
        let owner = user.id
        guard let message = try context.message(id: item.messageID) else { throw OutgoingQueueError.missing }
        let chatID = message.conversationID
        guard let conversation = try context.fetch(FetchDescriptor<Conversation>(predicate: #Predicate {
            $0.id == chatID && $0.ownerID == owner
        })).first else { throw DeviceSessionError.untrustedIdentity }
        let friendID = conversation.friendID
        guard let friend = try context.fetch(FetchDescriptor<Friend>(predicate: #Predicate {
            $0.id == friendID && $0.ownerID == owner
        })).first else { throw DeviceSessionError.untrustedIdentity }
        return (message, conversation, friend)
    }

    private func prepareOutgoing(_ item: OutgoingMessageQueueItem, text: Data) async throws -> Data {
        if let pending = try v4Vault.outgoingPending(userID: user.userID,
            deviceID: registration.backendDeviceID) {
            guard pending.messageID == item.messageID else { throw V4VaultError.pendingOperation }
            return pending.request
        }
        let (message, conversation, friend) = try outgoingRoute(for: item)
        guard let pinned = friend.identityFingerprint, !pinned.isEmpty else { throw DeviceSessionError.untrustedIdentity }
        guard friend.sessionStatus != "identityKeyChanged" else { throw DeviceSessionError.identityKeyChanged }
        guard let remoteUserID = friend.remoteUserID else { throw DeviceSessionError.untrustedIdentity }
        let generation = security.authorizationGeneration
        func requireAccess() throws {
            try client.requireCurrentSession()
            guard generation == security.authorizationGeneration, try security.currentUserID() == user.userID,
                  item.modelContext === context, !item.isDeleted, item.state == "sending",
                  message.modelContext === context, !message.isDeleted, message.isContentAvailable,
                  conversation.modelContext === context, !conversation.isDeleted,
                  friend.modelContext === context, !friend.isDeleted, conversation.friendID == friend.id,
                  friend.remoteUserID == remoteUserID,
                  friend.identityFingerprint == pinned, friend.sessionStatus != "identityKeyChanged" else {
                throw V4ProtocolError.untrustedIdentity
            }
        }
        try requireAccess()
        let remoteConversationID: UUID
        if let existing = conversation.remoteID { remoteConversationID = existing }
        else {
            let body = try JSONEncoder().encode(["friendID": remoteUserID.uuidString.lowercased()])
            let created = try await client.json(V3ConversationResponse.self, method: "POST", path: "/conversations", body: body,
                                                beforeTransmission: requireAccess)
            try requireAccess()
            conversation.remoteID = created.id
            try context.save()
            remoteConversationID = created.id
        }
        var attachmentIDs: [UUID]?
        let payload: Data
        if message.type == .text {
            guard let value = String(data: text, encoding: .utf8) else { throw V4ProtocolError.invalidMessage }
            payload = try JSONEncoder().encode(V3TextPayload(kind: "text", senderUserID: user.userID,
                targetUserID: friend.userID, text: value))
        } else {
            let intent = try JSONDecoder().decode(V4AttachmentIntent.self, from: text)
            let fileID = intent.attachmentID, messageID = message.id
            guard intent.kind == "attachment",
                  let attachment = try context.fetch(FetchDescriptor<Attachment>(predicate: #Predicate {
                      $0.id == fileID && $0.messageID == messageID
                  })).first, attachment.type == message.type else { throw V4AttachmentError.invalidDescriptor }
            let privateStore = PrivateMetadataStore(context: context, encryption: try security.encryptionService())
            let metadata = try privateStore.attachmentMetadata(for: attachment)
            guard let bytes = metadata.metadata else { throw V4AttachmentError.invalidDescriptor }
            var descriptor = try JSONDecoder().decode(V4AttachmentDescriptor.self, from: bytes)
            guard descriptor.messageID == messageID, descriptor.type == message.type,
                  [conversation.id, remoteConversationID].contains(descriptor.conversationID),
                  descriptor.attachmentID == fileID else { throw V4AttachmentError.invalidDescriptor }
            let localFiles = FileTransferService(ownerID: user.id, encryption: try security.encryptionService())
            var expectedMetadata = attachment.encryptedMetadata
            func checkUpload() throws {
                try requireAccess()
                guard attachment.modelContext === context, !attachment.isDeleted,
                      attachment.messageID == messageID, attachment.encryptedMetadata == expectedMetadata,
                      conversation.remoteID == remoteConversationID else { throw V4AttachmentError.invalidDescriptor }
            }
            let remoteFiles = RemoteFileTransferService(client: client, beforeTransmission: checkUpload)
            descriptor = descriptor.withConversation(remoteConversationID)
            var needsUpload = true
            if let existing = descriptor.remoteObjectID, metadata.encryptedPath != "v4.upload.pending" {
                // The app may have stopped after Complete, before creating the outbox envelope.
                // Revalidate the object instead of trusting an old local success marker.
                try V4AttachmentCrypto.validate(descriptor, messageID: messageID, conversationID: remoteConversationID)
                do {
                    try await remoteFiles.complete(existing)
                    needsUpload = false
                } catch RemoteError.server(404, "not_found") {
                    // The unlinked ticket was reclaimed. Only an unsealed intent can change IDs.
                } catch RemoteError.server(503, let reason) where ["object_missing", "ciphertext_mismatch"].contains(reason) {
                    // Re-send the original authenticated bytes to repair this ticket.
                }
                try checkUpload()
            }
            if needsUpload {
                func requireUnsealedIntent() throws {
                    try checkUpload()
                    let vault = v4Sessions.recovery.vault
                    guard try v4Vault.outgoingPending(userID: user.userID, deviceID: registration.backendDeviceID) == nil,
                          try vault.pendingForOperation(messageID).isEmpty else { throw V4VaultError.pendingOperation }
                    for pair in try vault.pairs() {
                        if try vault.load(pair)?.applicationOutbox.contains(where: { $0.id == messageID }) == true {
                            throw V4VaultError.pendingOperation
                        }
                    }
                }
                let encrypted: EncryptedData, digest: Data
                if let expected = descriptor.ciphertextHash,
                   let bytes = try await localFiles.pendingIfPresent(fileID) {
                    try checkUpload()
                    (encrypted, digest) = try await RemoteFileTransferService.prepare(bytes, descriptor: nil, expectedHash: expected)
                } else {
                    try requireUnsealedIntent()
                    let original = try await localFiles.load(fileID)
                    try requireUnsealedIntent()
                    // Invalidate an obsolete hash before replacing the local bytes. If
                    // reservation fails, the next attempt must not verify against that hash.
                    if descriptor.remoteObjectID != nil || descriptor.ciphertextHash != nil {
                        descriptor = descriptor.withoutUpload()
                        try privateStore.saveAttachmentMetadata(.init(name: descriptor.name,
                            encryptedPath: nil, metadata: try JSONEncoder().encode(descriptor)), for: attachment)
                        expectedMetadata = attachment.encryptedMetadata
                    }
                    (encrypted, digest) = try await RemoteFileTransferService.prepare(original, descriptor: descriptor)
                    try await localFiles.store(encrypted.bytes, attachmentID: fileID, pending: true, checkAccess: requireUnsealedIntent)
                }
                func reserveUpload() async throws -> UUID {
                    try requireUnsealedIntent()
                    let remoteID = try await remoteFiles.beginUpload(encrypted, digest: digest)
                    try requireUnsealedIntent()
                    descriptor = descriptor.withUpload(id: remoteID, hash: digest)
                    try privateStore.saveAttachmentMetadata(.init(name: descriptor.name,
                        encryptedPath: "v4.upload.pending", metadata: try JSONEncoder().encode(descriptor)),
                        for: attachment)
                    expectedMetadata = attachment.encryptedMetadata
                    return remoteID
                }
                try checkUpload()
                let remoteID: UUID
                if let existing = descriptor.remoteObjectID { remoteID = existing }
                else { remoteID = try await reserveUpload() }
                do { try await remoteFiles.finishUpload(encrypted, attachmentID: remoteID) }
                catch RemoteError.server(404, "upload_expired"), RemoteError.server(404, "not_found"),
                      RemoteError.server(409, "upload_expired") {
                    // At most one replacement per attempt. Never delete an ambiguous prior object.
                    let replacement = try await reserveUpload()
                    try await remoteFiles.finishUpload(encrypted, attachmentID: replacement)
                }
                try checkUpload()
                try privateStore.saveAttachmentMetadata(.init(name: descriptor.name,
                    encryptedPath: nil, metadata: try JSONEncoder().encode(descriptor)), for: attachment)
            }
            guard let remoteID = descriptor.remoteObjectID else { throw V4AttachmentError.invalidDescriptor }
            attachmentIDs = [remoteID]
            payload = try JSONEncoder().encode(V4AttachmentPayload(kind: "attachment",
                senderUserID: user.userID, targetUserID: friend.userID, attachment: descriptor))
        }
        // Do not claim one-time keys while an attachment may still fail to upload.
        try requireAccess()
        try await v4Prekeys.ensurePublished()
        try requireAccess()
        let peerBundles = try await v4Bundles(for: remoteUserID, fingerprint: pinned, checkAccess: requireAccess)
        try requireAccess()
        let ownBundles = try await v4Bundles(for: registration.backendUserID,
            fingerprint: requiredOwnFingerprint(), checkAccess: requireAccess)
        try requireAccess()
        let recipients = peerBundles.map { V4SendTarget(remoteUserID: remoteUserID, bundle: $0) } +
            ownBundles.filter { $0.deviceID != registration.backendDeviceID }
                .map { V4SendTarget(remoteUserID: registration.backendUserID, bundle: $0) }
        guard !recipients.isEmpty, recipients.count <= 32 else { throw DeviceSessionError.invalidEnvelope }
        try checkPausedRecipients(Set(recipients.map(\.bundle.deviceID)), preparing: true)
        return try v4Sessions.prepare(payload, messageID: item.messageID,
            conversationID: remoteConversationID, targets: recipients, attachmentIDs: attachmentIDs)
    }

    func downloadAttachment(for message: Message) async throws -> (Data, String, MessageType) {
        let owner = user.id, chatID = message.conversationID, messageID = message.id
        guard try security.currentUserID() == user.userID,
              message.transportEncryptionVersion == 4, message.isContentAvailable,
              let conversation = try context.fetch(FetchDescriptor<Conversation>(predicate: #Predicate {
                  $0.id == chatID && $0.ownerID == owner
              })).first, let attachment = try context.fetch(FetchDescriptor<Attachment>(predicate: #Predicate {
                  $0.messageID == messageID
              })).first, attachment.type == message.type else { throw V4AttachmentError.invalidDescriptor }
        let metadata = try PrivateMetadataStore(context: context,
            encryption: security.encryptionService()).attachmentMetadata(for: attachment)
        guard let bytes = metadata.metadata else { throw V4AttachmentError.invalidDescriptor }
        let descriptor = try JSONDecoder().decode(V4AttachmentDescriptor.self, from: bytes)
        guard descriptor.attachmentID == attachment.id,
              descriptor.messageID == message.id,
              descriptor.type == message.type,
              [conversation.id, conversation.remoteID].compactMap({ $0 }).contains(descriptor.conversationID) else {
            throw V4AttachmentError.invalidDescriptor
        }
        let local = FileTransferService(ownerID: user.id, encryption: try security.encryptionService())
        // A cached sender copy must not bypass descriptor validation.
        if descriptor.remoteObjectID != nil {
            try V4AttachmentCrypto.validate(descriptor, messageID: message.id,
                conversationID: descriptor.conversationID)
        }
        if !message.isMine {
            try V4AttachmentCrypto.validate(descriptor, messageID: message.id,
                conversationID: conversation.remoteID ?? conversation.id)
        }
        let generation = security.authorizationGeneration
        let attachmentID = attachment.id
        let storedMetadata = attachment.encryptedMetadata
        func requireAccess() throws {
            try client.requireCurrentSession()
            guard generation == security.authorizationGeneration, try security.currentUserID() == user.userID else {
                throw MessageStoreError.locked
            }
            guard conversation.modelContext === context, !conversation.isDeleted,
                  message.modelContext === context, !message.isDeleted, !attachment.isDeleted,
                  message.id == messageID, message.conversationID == conversation.id, message.isContentAvailable,
                  attachment.modelContext === context, attachment.id == attachmentID, attachment.messageID == messageID,
                  attachment.encryptedMetadata == storedMetadata else { throw V4AttachmentError.invalidDescriptor }
        }
        do {
            let cached = try await local.load(attachmentID)
            try requireAccess()
            return (cached, descriptor.name, descriptor.type)
        } catch FileTransferError.missing, EncryptionError.authenticationFailed, EncryptionError.invalidEnvelope {
            // A corrupt cache may be repaired only from a complete authenticated descriptor.
        }
        try requireAccess()
        guard descriptor.remoteObjectID != nil else { throw V4AttachmentError.missingLocalFile }
        let data = try await RemoteFileTransferService(client: client, beforeTransmission: requireAccess)
            .download(descriptor)
        try requireAccess()
        try await local.store(data, attachmentID: attachmentID, checkAccess: requireAccess)
        return (data, descriptor.name, descriptor.type)
    }

    private func v4Bundles(for remoteID: UUID, fingerprint: String,
                           checkAccess: @escaping @MainActor () throws -> Void) async throws -> [V4PreKeyBundle] {
        let publicBundles = try await v4Prekeys.bundles(for: remoteID,
            expectedAccountFingerprint: fingerprint, claim: false, beforeTransmission: checkAccess)
        try checkAccess()
        // An existing prepared request may own the only initial envelope.
        // Check before consuming any one-time keys, and again after I/O.
        let local = registration.backendDeviceID
        let candidates = Set(publicBundles.map(\.deviceID)).subtracting([local])
        if !candidates.isEmpty { try checkPausedRecipients(candidates, preparing: true) }
        let missing = try publicBundles.filter { bundle in
            guard bundle.deviceID != local else { return false }
            return try v4Vault.loadSession(userID: user.userID,
                local: local, remote: bundle.deviceID) == nil &&
                v4Sessions.recovery.vault.find(remoteDevice: bundle.deviceID) == nil
        }
        if !missing.isEmpty {
            let claimed = try await v4Prekeys.bundles(for: remoteID,
                expectedAccountFingerprint: fingerprint, claim: true, beforeTransmission: checkAccess)
            try checkAccess()
            // Preserve already-prepared peers even if the server skips their depleted OTP pool.
            return try publicBundles.map { bundle in
                guard missing.contains(where: { $0.deviceID == bundle.deviceID }) else { return bundle }
                guard let available = claimed.first(where: { $0.deviceID == bundle.deviceID }) else {
                    throw V4ProtocolError.invalidPreKey
                }
                return available
            }
        }
        return publicBundles
    }

    func editText(_ text: String, message: Message, friend: Friend, conversation: Conversation) async throws {
        guard message.isMine, message.transportEncryptionVersion == 4,
              message.conversationID == conversation.id,
              message.isContentAvailable, let remoteID = conversation.remoteID else { throw MessageStoreError.editNotAllowed }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 16_384 else { throw MessageStoreError.editNotAllowed }
        try await submitV4Event(.init(eventID: UUID(), messageID: message.id,
            conversationID: remoteID, actorUserID: registration.backendUserID,
            actorDeviceID: registration.backendDeviceID, kind: .edit,
            revision: (message.remoteRevision ?? 1) + 1, text: value,
            reactionAction: nil, occurredAt: .now), friend: friend)
    }

    func deleteForEveryone(_ message: Message) async throws {
        guard message.isMine, message.transportEncryptionVersion == 4 else {
            throw MessageRepositoryError.invalidEvent
        }
        guard let conversation = try context.fetch(FetchDescriptor<Conversation>()).first(where: {
            $0.id == message.conversationID && $0.ownerID == user.id
        }), let friend = try context.fetch(FetchDescriptor<Friend>()).first(where: {
            $0.id == conversation.friendID && $0.ownerID == user.id
        }), let remote = conversation.remoteID, !message.deleted else { throw MessageRepositoryError.invalidEvent }
        try await submitV4Event(.init(eventID: UUID(), messageID: message.id,
            conversationID: remote, actorUserID: registration.backendUserID,
            actorDeviceID: registration.backendDeviceID, kind: .delete,
            revision: (message.remoteRevision ?? 1) + 1, text: nil,
            reactionAction: nil, occurredAt: .now), friend: friend)
    }

    func react(_ emoji: String, to message: Message, friend: Friend, conversation: Conversation) async throws {
        guard message.transportEncryptionVersion == 4,
              message.conversationID == conversation.id, conversation.remoteID != nil,
              message.isContentAvailable, ["👍", "❤️", "😂", "‼️"].contains(emoji) else { throw MessageRepositoryError.invalidEvent }
        let event = try makeV4ReactionEvent(emoji, message: message, conversation: conversation)
        try await submitV4Event(event, friend: friend)
    }

    func markRead(_ conversation: Conversation) async throws {
        guard try security.currentUserID() == user.userID, conversation.ownerID == user.id,
              conversation.modelContext === context else { throw MessageStoreError.locked }
        let preferences = security.preferences
        let unread = try context.unreadMessages(in: conversation.id)
        guard !unread.isEmpty || conversation.unreadCount != 0 else { return }
        let online = unread.filter { $0.transportEncryptionVersion == 4 && $0.isContentAvailable }
        do {
            // Save each receipt intent with its read transition, without a network
            // suspension or a separate save between them. Never emit v3 receipts.
            if preferences.readReceipts && !online.isEmpty {
                let friendID = conversation.friendID, owner = user.id
                guard let remote = conversation.remoteID,
                      let friend = try context.fetch(FetchDescriptor<Friend>(predicate: #Predicate {
                          $0.id == friendID && $0.ownerID == owner
                      })).first else { throw V4ProtocolError.invalidMessage }
                for message in online {
                    try stageV4Event(.init(eventID: UUID(), messageID: message.id,
                        conversationID: remote, actorUserID: registration.backendUserID,
                        actorDeviceID: registration.backendDeviceID, kind: .read,
                        revision: message.remoteRevision ?? 1, text: nil,
                        reactionAction: nil, occurredAt: .now), friend: friend)
                }
            }
            try MessageStore(context: context, encryption: security.encryptionService())
                .markConversationRead(conversation, preferences: preferences)
        } catch {
            context.rollback()
            throw error
        }
        if preferences.readReceipts && !online.isEmpty { try await retryV4Events() }
    }

    /// Identity pinning is an explicit user action. A server-supplied first key is not silently trusted.
    func identityFingerprint(for friend: Friend) async throws -> String {
        try verifyIdentityLookup(for: friend)
        let generation = security.authorizationGeneration, peerID = friend.userID
        guard let contact = try await RemoteAccountRepository(client: client)
            .confirmedFriends(excluding: registration.backendUserID)
            .first(where: { $0.userID == peerID }) else { throw RemoteError.server(403, "friendship_required") }
        func checkBinding() throws {
            guard generation == security.authorizationGeneration else { throw MessageStoreError.locked }
            try verifyIdentityLookup(for: friend)
            guard friend.userID == peerID,
                  friend.remoteUserID == nil || friend.remoteUserID == contact.id else {
                throw DeviceSessionError.identityKeyChanged
            }
        }
        try checkBinding()
        let (fingerprint, _) = try await verifiedIdentityDirectory(for: contact.id)
        try checkBinding()
        if friend.remoteUserID == nil {
            let owner = user.id, remote = contact.id
            guard try context.fetchCount(FetchDescriptor<Friend>(predicate: #Predicate {
                $0.ownerID == owner && $0.remoteUserID == remote
            })) == 0 else { throw DeviceSessionError.identityKeyChanged }
            friend.remoteUserID = contact.id
            try context.save()
        }
        if let saved = friend.identityFingerprint, saved != fingerprint {
            try markIdentityChanged(friend, candidate: fingerprint)
        } else if friend.identityFingerprint == nil || friend.sessionStatus == "identityKeyChanged" {
            // Even if the original key returns, require a fresh safety-code check.
            friend.pendingIdentityFingerprint = fingerprint
            try context.save()
        }
        return fingerprint
    }

    func identityVerification(for friend: Friend) async throws -> (String, String) {
        let fingerprint = try await identityFingerprint(for: friend)
        guard let remoteID = friend.remoteUserID,
              let own = user.identityPublicKey else { throw V4ProtocolError.untrustedIdentity }
        let (current, peer) = try await verifiedIdentityDirectory(for: remoteID)
        try verifyIdentityLookup(for: friend)
        guard current == fingerprint else {
            throw V4ProtocolError.untrustedIdentity
        }
        return (fingerprint, IdentitySafetyCode.make(own, peer))
    }

    private func verifiedIdentityDirectory(for remoteID: UUID) async throws -> (String, Data) {
        let raw: [V4RemoteBundle] = try await client.json([V4RemoteBundle].self,
            path: "/users/\(remoteID.uuidString.lowercased())/v4-prekey-bundle?claim=false")
        guard let first = raw.first, raw.count <= 32,
              Set(raw.map(\.deviceID)).count == raw.count,
              let identity = Data(base64URL: first.accountIdentityPublicKey) else {
            throw V4ProtocolError.untrustedIdentity
        }
        let fingerprint = IdentityFingerprint.make(publicKey: identity)
        for item in raw { _ = try item.verified(expectedAccountFingerprint: fingerprint) }
        return (fingerprint, identity)
    }

    private func verifyIdentityLookup(for friend: Friend) throws {
        try Task.checkCancellation()
        guard try security.currentUserID() == user.userID,
              friend.modelContext === context, !friend.isDeleted, friend.ownerID == user.id else {
            throw DeviceSessionError.untrustedIdentity
        }
    }

    func trustIdentity(_ fingerprint: String, for friend: Friend) throws {
        try verifyIdentityLookup(for: friend)
        guard friend.pendingIdentityFingerprint == fingerprint ||
              friend.identityFingerprint == fingerprint else { throw DeviceSessionError.untrustedIdentity }
        if friend.sessionStatus == "identityKeyChanged" {
            guard friend.pendingIdentityFingerprint == fingerprint else { throw DeviceSessionError.identityKeyChanged }
        } else if friend.identityFingerprint != nil && friend.identityFingerprint != fingerprint {
            throw DeviceSessionError.untrustedIdentity
        }
        let changed = friend.identityFingerprint != nil && friend.identityFingerprint != fingerprint
        let wasBlocked = friend.sessionStatus == "identityKeyChanged"
        do {
            if wasBlocked && !changed {
                // Only explicit out-of-band confirmation of the original pin
                // can resume these exact requests. Revoked recipients stay held.
                for item in try peerOutbox(friend).messages where item.state == "identityChanged" &&
                        item.backendDeviceID == registration.backendDeviceID {
                    item.state = "pending"
                    item.attempts = 0
                    item.nextAttemptAt = .now
                    if let message = try context.message(id: item.messageID), message.deliveryStatus == .failed {
                        message.advanceDelivery(to: .sending)
                    }
                }
                friend.sessionStatus = "none"
            } else if changed {
                guard let peer = friend.remoteUserID else { throw V4ProtocolError.untrustedIdentity }
                let pending = try requireSettledPeer(friend, remoteID: peer)
                // Only unsent intents from the old identity can be discarded here.
                // Never readdress them to a newly verified identity.
                for item in pending.messages { context.delete(item) }
                for event in pending.events { context.delete(event) }
                friend.sessionStatus = "identityReverified"
            }
            friend.identityFingerprint = fingerprint
            friend.pendingIdentityFingerprint = nil
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
    }

    private func peerOutbox(_ friend: Friend) throws -> (messages: [OutgoingMessageQueueItem], events: [V4PendingEvent]) {
        let owner = friend.ownerID, friendID = friend.id
        let chatIDs = Set(try context.fetch(FetchDescriptor<Conversation>(predicate: #Predicate {
            $0.ownerID == owner && $0.friendID == friendID
        })).map(\.id))
        func belongs(_ messageID: UUID) throws -> Bool {
            guard let message = try context.message(id: messageID) else { throw OutgoingQueueError.missing }
            return chatIDs.contains(message.conversationID)
        }
        let messages = try context.fetch(FetchDescriptor<OutgoingMessageQueueItem>(predicate: #Predicate {
            $0.ownerID == owner && $0.state != "sent"
        })).filter { try belongs($0.messageID) }
        let events = try context.fetch(FetchDescriptor<V4PendingEvent>(predicate: #Predicate {
            $0.ownerID == owner
        })).filter { try belongs($0.messageID) }
        return (messages, events)
    }

    /// A directory response cannot authorize destroying an uncertain transaction.
    /// Check before an explicit change of trust or removal of the friendship.
    @discardableResult
    func requireSettledPeer(_ friend: Friend, remoteID: UUID) throws
        -> (messages: [OutgoingMessageQueueItem], events: [V4PendingEvent]) {
        try verifyIdentityLookup(for: friend)
        guard friend.remoteUserID == remoteID else { throw DeviceSessionError.untrustedIdentity }
        let local = registration.backendDeviceID
        if try v4Vault.incomingPending(userID: user.userID, deviceID: local)?.session.remoteUserID == remoteID ||
            v4Vault.outgoingPending(userID: user.userID, deviceID: local)?.sessions.contains(where: {
                $0.remoteUserID == remoteID
            }) == true { throw OutgoingQueueError.unconfirmed }
        let recovery = v4Sessions.recovery.vault
        for pair in try recovery.pairs() {
            if let journal = try recovery.pending(pair),
               journal.next.coordinator.pair.participants.contains(where: { $0.accountID == remoteID }) {
                throw OutgoingQueueError.unconfirmed
            }
        }
        let pending = try peerOutbox(friend)
        if pending.messages.contains(where: \.prepared) || pending.events.contains(where: \.prepared) {
            throw OutgoingQueueError.unconfirmed
        }
        return pending
    }

    @discardableResult
    func sync(limit: Int = 100) async throws -> Int {
        do { return try await RemoteSyncCoordinator(repository: self).sync(limit: limit) }
        catch RemoteError.deviceRevoked { try clearRevokedAccess(); throw RemoteError.deviceRevoked }
    }

    func retryOutgoing() async throws {
        do {
            try client.requireCurrentSession()
            // A control event can own the pending journal. Don't starve its
            // retry when the message queue waits for the same chain.
            var waiting = false
            do { try await retryMessages() }
            catch V4VaultError.pendingOperation { waiting = true }
            try await retryV4Events()
            if waiting { throw V4VaultError.pendingOperation }
        } catch RemoteError.deviceRevoked {
            try clearRevokedAccess(); throw RemoteError.deviceRevoked
        }
    }

    /// Projection of an authenticated local outbox body. Never use server
    /// receipt metadata to construct the list of intended recipients.
    private struct PreparedRoute: Decodable {
        struct Recipient: Decodable { let recipientDeviceID: UUID }
        let messageID: UUID
        let conversationID: UUID
        let encryptionVersion: Int
        let attachmentIDs: [UUID]?
        let recipientEnvelopes: [Recipient]
    }

    private func stageDeliveryRoute(_ item: OutgoingMessageQueueItem, body: Data,
                                    peer: UUID, fingerprint: String) throws {
        let (message, conversation, _) = try outgoingRoute(for: item)
        let request = try JSONDecoder().decode(PreparedRoute.self, from: body)
        let devices = Set(request.recipientEnvelopes.map(\.recipientDeviceID))
        guard request.messageID == message.id, request.conversationID == conversation.remoteID,
              request.encryptionVersion == 4, message.transportEncryptionVersion == 4,
              message.isMine, message.deviceID == registration.backendDeviceID,
              !devices.isEmpty, devices.count == request.recipientEnvelopes.count,
              !devices.contains(registration.backendDeviceID) else { throw V4VaultError.damaged }
        let route = V4ReactionLedger.DeliveryRoute(localDevice: registration.backendDeviceID,
            peer: peer, fingerprint: fingerprint, conversation: request.conversationID, recipients: devices)
        var ledger = try reactionLedger(message)
        if let existing = ledger.deliveryRoute {
            guard existing == route else { throw V4VaultError.damaged }
            return
        }
        ledger.deliveryRoute = route
        message.encryptedReactionState = try security.encryptionService().encrypt(
            JSONEncoder().encode(ledger), authenticatedData: reactionStateBinding(message)).bytes
    }

    private func originalAttachment(_ route: PreparedRoute, message: Message) throws
        -> (attachment: Attachment, objectID: UUID, hash: Data) {
        let id = message.id
        guard message.isContentAvailable, let ids = route.attachmentIDs, ids.count == 1,
              let attachment = try context.fetch(FetchDescriptor<Attachment>(
                predicate: #Predicate { $0.messageID == id })).first,
              attachment.encryptedMetadata != nil, attachment.type == message.type else {
            throw OutgoingQueueError.attachmentLost
        }
        let metadata = try PrivateMetadataStore(context: context, encryption: security.encryptionService())
            .attachmentMetadata(for: attachment)
        guard let bytes = metadata.metadata,
              let descriptor = try? JSONDecoder().decode(V4AttachmentDescriptor.self, from: bytes),
              descriptor.attachmentID == attachment.id, descriptor.remoteObjectID == ids[0],
              descriptor.type == message.type, let hash = descriptor.ciphertextHash else {
            throw OutgoingQueueError.attachmentLost
        }
        do { try V4AttachmentCrypto.validate(descriptor, messageID: id, conversationID: route.conversationID) }
        catch V4AttachmentError.invalidDescriptor { throw OutgoingQueueError.attachmentLost }
        return (attachment, ids[0], hash)
    }

    /// Only a live, unlinked ticket may be repaired by PUT. The backend checks
    /// the original owner, length and digest again under the attachment lock.
    private func repairUpload(body: Data, messageID: UUID, recheckTicket: Bool,
                              authorize: @escaping @MainActor () throws -> Void) async throws {
        try authorize()
        let route = try JSONDecoder().decode(PreparedRoute.self, from: body)
        guard let message = try context.message(id: messageID) else { throw OutgoingQueueError.attachmentLost }
        let (attachment, objectID, hash) = try originalAttachment(route, message: message)
        let local = FileTransferService(ownerID: user.id, encryption: try security.encryptionService())
        let snapshot = attachment.encryptedMetadata
        func checkUpload() throws {
            try authorize()
            guard message.modelContext === context, !message.isDeleted, message.isContentAvailable,
                  attachment.modelContext === context, !attachment.isDeleted,
                  attachment.messageID == messageID, attachment.encryptedMetadata == snapshot else {
                throw OutgoingQueueError.attachmentLost
            }
        }
        let remote = RemoteFileTransferService(client: client, beforeTransmission: checkUpload)
        var ticketGone = false
        if recheckTicket {
            // A published object may need only Complete, even after local
            // staging was lost. Recheck it before requiring a local copy.
            do {
                try await remote.complete(objectID)
                try checkUpload()
                return
            } catch RemoteError.server(404, "not_found"), RemoteError.server(404, "upload_expired"),
                    RemoteError.server(409, "upload_expired") {
                ticketGone = true
            } catch RemoteError.server(503, let reason) where ["object_missing", "ciphertext_mismatch"].contains(reason) {
                // The original row exists but needs its exact bytes again.
            }
            try checkUpload()
        }
        let encrypted: EncryptedData
        do {
            let original = try await local.load(attachment.id, pending: true)
            try checkUpload()
            encrypted = try await RemoteFileTransferService.prepare(original, descriptor: nil, expectedHash: hash).0
        } catch FileTransferError.missing, EncryptionError.authenticationFailed, EncryptionError.invalidEnvelope,
                V4AttachmentError.invalidDescriptor, V4AttachmentError.tooLarge {
            throw OutgoingQueueError.attachmentLost
        }
        try checkUpload()
        guard !ticketGone else { throw OutgoingQueueError.attachmentUnavailable }
        do {
            try await remote.finishUpload(encrypted, attachmentID: objectID)
        } catch RemoteError.server(404, "upload_expired"), RemoteError.server(404, "not_found"),
                RemoteError.server(409, "upload_expired") {
            throw OutgoingQueueError.attachmentUnavailable
        }
        try checkUpload()
    }

    private func retryMessages() async throws {
        let generation = security.authorizationGeneration
        @MainActor func requireQueueAccess() throws {
            try client.requireCurrentSession()
            guard generation == security.authorizationGeneration else { throw CancellationError() }
            guard try security.currentUserID() == user.userID else { throw MessageStoreError.locked }
        }
        var sendTrust: [UUID: (userID: UUID, fingerprint: String)] = [:]
        try await outgoingQueue().drain(parkedChats: parkedAttachmentChats, validate: { item in
            try client.requireCurrentSession()
            let (_, _, friend) = try outgoingRoute(for: item)
            guard let saved = friend.identityFingerprint else { throw DeviceSessionError.untrustedIdentity }
            let current = try await identityFingerprint(for: friend)
            guard saved == current, friend.sessionStatus != "identityKeyChanged" else {
                throw DeviceSessionError.identityKeyChanged
            }
            guard try security.currentUserID() == user.userID else { throw MessageStoreError.locked }
            guard let remote = friend.remoteUserID else { throw V4ProtocolError.untrustedIdentity }
            try verifyV4PeerAccess(remoteUserID: remote, fingerprint: saved)
            sendTrust[item.messageID] = (remote, saved)
        }, checkAccess: { item in
            try requireQueueAccess()
            // A failed directory lookup has not established sendTrust yet;
            // preserve its normal network backoff without authorizing a send.
            if let trust = sendTrust[item.messageID] {
                try verifyV4PeerAccess(remoteUserID: trust.userID, fingerprint: trust.fingerprint)
            }
        }, prepare: { item, plaintext in
            try await prepareOutgoing(item, text: plaintext)
        }, stagePrepared: { item, body in
            guard let trust = sendTrust[item.messageID] else { throw V4ProtocolError.untrustedIdentity }
            try verifyV4PeerAccess(remoteUserID: trust.userID, fingerprint: trust.fingerprint)
            // Save the pin and recipients with the sealed outbox. An older
            // prepared request must never acquire a pin from a later retry.
            try stageDeliveryRoute(item, body: body, peer: trust.userID, fingerprint: trust.fingerprint)
        }, afterPrepared: { item, body in
            do {
                if let hidden = try context.message(id: item.messageID), hidden.deleted {
                    // A local delete may predate creation of the remote route.
                    try MessageStore(context: context, encryption: security.encryptionService()).retainV4Tombstone(for: hidden)
                }
                if let pending = try v4Vault.outgoingPending(userID: user.userID,
                    deviceID: registration.backendDeviceID), pending.messageID == item.messageID {
                    guard pending.request == body else { throw V4VaultError.damaged }
                    for session in pending.sessions {
                        let friendID = try context.fetch(FetchDescriptor<Friend>()).first(where: {
                            $0.ownerID == user.id && $0.remoteUserID == session.remoteUserID
                        })?.id
                        try ensureV4Metadata(session, friendID: friendID)
                    }
                    for (_, operation) in try v4Sessions.recovery.vault.pendingForOperation(item.messageID) {
                        if let remote = operation.next.coordinator.pair.participants.first(where: {
                            $0.deviceID != registration.backendDeviceID
                        }) {
                            let friendID = try context.fetch(FetchDescriptor<Friend>()).first(where: {
                                $0.ownerID == user.id && $0.remoteUserID == remote.accountID
                            })?.id
                            try ensureRecoveryMetadata(operation.next, remote: remote.deviceID, friendID: friendID)
                        }
                    }
                }
                if context.hasChanges { try context.save() }
            } catch {
                context.rollback()
                throw error
            }
            try v4Sessions.commitPreparedSend(messageID: item.messageID)
        }, acceptance: (lookup: { body, id in
            let route = try JSONDecoder().decode(PreparedRoute.self, from: body)
            guard route.messageID == id, route.encryptionVersion == 4,
                  route.attachmentIDs?.isEmpty == false else { throw V4VaultError.damaged }
            let receipt: Data
            do {
                receipt = try await client.request("POST", path: "/messages/acceptance", body: body,
                    extraHeaders: ["Idempotency-Key": id.uuidString.lowercased()], beforeTransmission: requireQueueAccess)
            } catch RemoteError.server(404, _) {
                // A miss or an older server is not evidence that Send failed.
                return false
            }
            try StorageReceipt.validate(receipt, id: id, field: \.messageID, statuses: ["already_stored"])
            return true
        }, acknowledge: { id in
            // Send always commits before transport. If this exact request still
            // has an unfinished journal, keep both copies for reconciliation.
            guard try v4Vault.outgoingPending(userID: user.userID,
                    deviceID: registration.backendDeviceID)?.messageID != id,
                  try v4Sessions.recovery.vault.pendingForOperation(id).isEmpty else {
                throw V4VaultError.pendingOperation
            }
            try v4Sessions.recovery.acknowledgeApplication(id)
        }), send: { body, id in
            guard let trust = sendTrust[id] else { throw V4ProtocolError.untrustedIdentity }
            try checkPausedRecipients(in: body)
            let route = try JSONDecoder().decode(PreparedRoute.self, from: body)
            let hasAttachment = route.attachmentIDs?.isEmpty == false
            @MainActor func authorize() throws {
                try client.requireCurrentSession()
                guard generation == security.authorizationGeneration else { throw CancellationError() }
                try verifyV4PeerAccess(remoteUserID: trust.userID, fingerprint: trust.fingerprint)
                let owner = user.id, device = registration.backendDeviceID
                guard try context.fetchCount(FetchDescriptor<OutgoingMessageQueueItem>(predicate: #Predicate {
                    $0.messageID == id && $0.ownerID == owner && $0.backendDeviceID == device && $0.state == "sending"
                })) == 1 else { throw V4ProtocolError.untrustedIdentity }
            }
            @MainActor func authorizeSubmission() throws {
                try authorize()
                // If the message became hidden after the lookup pass, park it
                // for read-only confirmation on the next pass.
                if hasAttachment, try context.message(id: id)?.isContentAvailable != true {
                    throw OutgoingQueueError.awaitingAcceptance
                }
            }
            try authorizeSubmission()
            try v4Sessions.recovery.markSubmitted(id)
            @MainActor func submit() async throws -> Data {
                try await client.request("POST", path: "/messages", body: body,
                    extraHeaders: ["Idempotency-Key": id.uuidString.lowercased()], beforeTransmission: authorizeSubmission)
            }
            let receipt: Data
            do {
                // The server checks the exact original request before the object.
                // Only repair locally after this attempt reports an object error.
                receipt = try await submit()
            } catch RemoteError.server(let status, let code) where
                hasAttachment && ((status == 503 && ["object_missing", "ciphertext_mismatch"].contains(code)) ||
                (status == 400 && code == "invalid_attachment")) {
                try await repairUpload(body: body, messageID: id, recheckTicket: status == 400, authorize: authorizeSubmission)
                // One repair per queue attempt. Never allocate another ticket
                // or derive another ratchet message key for this operation.
                do { receipt = try await submit() }
                catch RemoteError.server(400, "invalid_attachment") { throw OutgoingQueueError.attachmentUnavailable }
            }
            try authorize()
            try StorageReceipt.validate(receipt, id: id, field: \.messageID)
            try v4Sessions.recovery.acknowledgeApplication(id)
        })
    }

    func retryFailed(_ messageID: UUID) async throws {
        try client.requireCurrentSession()
        try outgoingQueue().retryFailed(messageID: messageID)
        try await retryOutgoing()
    }

    private func containsInitialEnvelope(_ item: V4PendingEvent) throws -> Bool {
        struct Request: Decodable {
            struct Recipient: Decodable { let ciphertext: String }
            let recipientEnvelopes: [Recipient]
        }
        let bytes = try security.encryptionService().decrypt(EncryptedData(bytes: item.encryptedRequest),
                                                              authenticatedData: eventBinding(item))
        let recipients = try JSONDecoder().decode(Request.self, from: bytes).recipientEnvelopes
        guard !recipients.isEmpty else { throw V4VaultError.damaged }
        return try recipients.contains { recipient in
            guard let wire = Data(base64URL: recipient.ciphertext) else { throw V4VaultError.damaged }
            let sealed = try JSONDecoder().decode(V4RatchetMessage.self, from: wire)
            return sealed.initialHeader != nil || sealed.recoveryProposal != nil
        }
    }

    // Read only the routing projection of an authenticated local outbox body.
    private static func recipientIDs(in request: Data) throws -> Set<UUID> {
        struct Targets: Decodable {
            struct Recipient: Decodable { let recipientDeviceID: UUID }
            let recipientEnvelopes: [Recipient]
        }
        let targets = try JSONDecoder().decode(Targets.self, from: request).recipientEnvelopes
        guard !targets.isEmpty else { throw V4VaultError.damaged }
        return Set(targets.map(\.recipientDeviceID))
    }

    // All new sends target our other devices too. If a parked request owns
    // one of those chains, stop before network I/O or claiming any more OTPs.
    // The exact target check below still runs after directory lookups.
    private func parkedAttachmentChats() throws -> Set<UUID>? {
        let owner = user.id, local = registration.backendDeviceID
        let parked = try context.fetch(FetchDescriptor<OutgoingMessageQueueItem>(predicate: #Predicate {
            $0.ownerID == owner && $0.backendDeviceID == local &&
                ($0.state == "attachmentLost" || $0.state == "attachmentUnavailable" || $0.state == "awaitingAcceptance")
        }))
        var chats = Set<UUID>()
        for item in parked {
            guard item.prepared, let message = try context.message(id: item.messageID) else {
                throw V4VaultError.damaged
            }
            // The protected body fences exact recipients even when a legacy
            // request lacks the original account pin used by delivery hints.
            for device in try Self.recipientIDs(in: outgoingQueue().requestBytes(item)) {
                let session = try v4Vault.loadSession(userID: user.userID, local: local, remote: device)
                if session?.remoteUserID == registration.backendUserID { return nil }
            }
            chats.insert(message.conversationID)
        }
        return chats
    }

    private func checkPausedRecipients(in request: Data) throws {
        try checkPausedRecipients(try Self.recipientIDs(in: request))
    }

    // A paused multi-recipient body may contain another device's only initial
    // header. Never send a later chain step past that unresolved request.
    // Before deriving a new key, serialize overlapping sends across the message
    // and event outboxes. Exact retries must be able to complete either outbox.
    private func checkPausedRecipients(_ targets: @autoclosure () throws -> Set<UUID>,
                                       preparing: Bool = false) throws {
        let owner = user.id, local = registration.backendDeviceID, paused = Date.distantFuture
        let messages = try context.fetch(FetchDescriptor<OutgoingMessageQueueItem>(predicate: #Predicate {
            $0.ownerID == owner && $0.backendDeviceID == local && $0.prepared && $0.state != "sent" &&
                (preparing || $0.state == "recipientRevoked" || $0.state == "identityChanged" ||
                 $0.state == "attachmentLost" || $0.state == "attachmentUnavailable" || $0.state == "awaitingAcceptance")
        }))
        let events = try context.fetch(FetchDescriptor<V4PendingEvent>(predicate: #Predicate {
            $0.ownerID == owner && $0.backendDeviceID == local && $0.prepared &&
                (preparing || $0.nextAttemptAt >= paused)
        }))
        guard !messages.isEmpty || !events.isEmpty else { return }
        let recipients = try targets()
        for item in messages {
            let blocked = try Self.recipientIDs(in: outgoingQueue().requestBytes(item))
            if !recipients.isDisjoint(with: blocked) {
                if item.state == "recipientRevoked" { throw OutgoingQueueError.recipientRevoked }
                throw V4VaultError.pendingOperation
            }
        }
        for item in events {
            let bytes = try security.encryptionService().decrypt(EncryptedData(bytes: item.encryptedRequest),
                                                                   authenticatedData: eventBinding(item))
            guard try recipients.isDisjoint(with: Self.recipientIDs(in: bytes)) else {
                if item.nextAttemptAt >= paused { throw OutgoingQueueError.recipientRevoked }
                throw V4VaultError.pendingOperation
            }
        }
    }

    /// Only the device owner's other devices receive this event. Never discard
    /// unrelated edits or re-encrypt an already prepared multi-device request.
    func applyDeviceRevocation(_ revoked: UUID) throws {
        let owner = user.id, local = registration.backendDeviceID
        guard revoked != local, try security.currentUserID() == user.userID else {
            throw DeviceSessionError.invalidEnvelope
        }
        let sessions = try context.fetch(FetchDescriptor<V4SessionMetadata>(predicate: #Predicate {
            $0.ownerID == owner && $0.remoteDeviceID == revoked && $0.localDeviceID == local
        }))
        let trust = try context.fetch(FetchDescriptor<RemoteDeviceTrust>(predicate: #Predicate {
            $0.ownerID == owner && $0.backendDeviceID == revoked
        }))
        let session = try v4Vault.loadSession(userID: user.userID, local: local, remote: revoked)
        guard session?.remoteUserID == registration.backendUserID || sessions.allSatisfy({ $0.friendID == nil }),
              trust.allSatisfy({ $0.peerUserID == registration.backendUserID }),
              session == nil || session?.remoteUserID == registration.backendUserID else {
            throw V4ProtocolError.untrustedIdentity
        }
        security.invalidateDeviceAuthorization()
        if let pending = try v4Vault.outgoingPending(userID: user.userID, deviceID: local),
           pending.sessions.contains(where: { $0.remoteDeviceID == revoked }) {
            // Let the exact outbox and its journal finish before removing a chain.
            throw V4VaultError.pendingOperation
        }
        func includesRevoked(_ request: Data) throws -> Bool {
            try Self.recipientIDs(in: request).contains(revoked)
        }
        let queue = try outgoingQueue()
        let affected = try context.fetch(FetchDescriptor<OutgoingMessageQueueItem>(predicate: #Predicate {
            $0.ownerID == owner && $0.backendDeviceID == local && $0.prepared && $0.state != "sent"
        })).filter { try includesRevoked(queue.requestBytes($0)) }
        let encryption = try security.encryptionService()
        let events = try context.fetch(FetchDescriptor<V4PendingEvent>(predicate: #Predicate {
            $0.ownerID == owner && $0.backendDeviceID == local && $0.prepared
        })).filter { item in
            try includesRevoked(encryption.decrypt(EncryptedData(bytes: item.encryptedRequest),
                                                    authenticatedData: eventBinding(item)))
        }
        // Block retries durably before Keychain cleanup. A crash here leaves the
        // original request intact and revocation replayable from the same cursor.
        // Older same-account rows may have the first conversation's friendID.
        // Persist the proven correction before deleting its Keychain evidence.
        for metadata in sessions { metadata.friendID = nil }
        // Retiring a recipient still permits the active origin to check its
        // original server commit. These rows already forbid retransmission.
        for item in affected where item.state != "awaitingAcceptance" {
            item.state = "recipientRevoked"
            if let message = try context.message(id: item.messageID), message.deliveryStatus == .sending {
                message.advanceDelivery(to: .failed)
            }
        }
        for event in events { event.nextAttemptAt = .distantFuture }
        try context.save()
        try v4Vault.deletePeer(userID: user.userID, localDeviceID: local, remoteDeviceID: revoked)
        for item in trust { context.delete(item) }
        for item in sessions { context.delete(item) }
        try context.save()
    }

    func clearRevokedAccess() throws {
        let store = RemoteSessionStore()
        let account = user.userID, owner = user.id, local = registration.backendDeviceID
        guard try security.currentUserID() == account, user.modelContext === context, !user.isDeleted,
              var cleanup = try store.deviceCleanup(for: account), cleanup.registration == registration else {
            throw RemoteError.authenticationExpired
        }
        let current = try store.registration(for: account)
        guard current == nil || current == registration else { throw RemoteError.authenticationExpired }
        if cleanup.phase == .completed {
            try store.clearDeviceCleanup(for: account)
            return
        }
        let generation = try store.authenticationGeneration(for: account)
        guard generation == cleanup.authenticationGeneration || generation == cleanup.invalidatedGeneration else {
            throw RemoteError.authenticationExpired
        }
        // Each checkpoint follows the durable side effect. A crash before the
        // checkpoint repeats only idempotent work; no network request is needed.
        func checkpoint(_ phase: RemoteDeviceCleanup.Phase) throws {
            cleanup.phase = phase
            try store.markDeviceCleanup(cleanup, for: account)
        }
        security.invalidateDeviceAuthorization()
        if cleanup.phase == .recorded {
            try store.clearTokens(for: account)
            try checkpoint(.tokensCleared)
        }
        let messages = FetchDescriptor<OutgoingMessageQueueItem>(predicate: #Predicate {
            $0.ownerID == owner && $0.backendDeviceID == local
        })
        let events = FetchDescriptor<V4PendingEvent>(predicate: #Predicate {
            $0.ownerID == owner && $0.backendDeviceID == local
        })
        if cleanup.phase == .tokensCleared {
            for item in try context.fetch(messages) {
                item.state = "recipientRevoked"
                if let message = try context.message(id: item.messageID) {
                    message.advanceDelivery(to: .failed)
                }
            }
            for item in try context.fetch(events) { item.nextAttemptAt = .distantFuture }
            do { try context.save() } catch { context.rollback(); throw error }
            try checkpoint(.queueBlocked)
        }
        if cleanup.phase == .queueBlocked {
            try v4Vault.purgeRevokedDevice(userID: account, deviceID: local)
            try checkpoint(.keysCleared)
        }
        if cleanup.phase == .keysCleared {
            do {
                for session in try context.fetch(FetchDescriptor<V4SessionMetadata>(predicate: #Predicate {
                    $0.ownerID == owner && $0.localDeviceID == local
                })) { context.delete(session) }
                for device in try context.fetch(FetchDescriptor<V4DeviceMetadata>(predicate: #Predicate {
                    $0.ownerID == owner && $0.backendDeviceID == local
                })) { context.delete(device) }
                for trust in try context.fetch(FetchDescriptor<RemoteDeviceTrust>(predicate: #Predicate {
                    $0.ownerID == owner
                })) { context.delete(trust) }
                for item in try context.fetch(messages) { context.delete(item) }
                for event in try context.fetch(events) { context.delete(event) }
                try context.save()
            } catch { context.rollback(); throw error }
            try checkpoint(.recordsCleared)
        }
        if cleanup.phase == .recordsCleared {
            try FileTransferService(ownerID: owner, encryption: security.encryptionService()).removeOrphans(in: context)
            try checkpoint(.filesCleared)
        }
        if cleanup.phase == .filesCleared {
            // Remove the server registration and request signer, never the
            // local account identity or Master Key used by chat history.
            try store.clearAll(for: account)
            try checkpoint(.completed)
        }
        try store.clearDeviceCleanup(for: account)
    }

    private func outgoingQueue() throws -> OutgoingMessageQueue {
        OutgoingMessageQueue(context: context, ownerID: user.id,
            backendDeviceID: registration.backendDeviceID, encryption: try security.encryptionService(), client: client)
    }

    func apply(_ event: RemoteSyncEvent) throws {
        guard let messageID = event.routing.messageID else { throw DeviceSessionError.invalidEnvelope }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let time = parser.date(from: event.createdAt) ?? ISO8601DateFormatter().date(from: event.createdAt)
        guard let time else { throw DeviceSessionError.invalidEnvelope }
        switch event.type {
        case "message.created", "message.edited", "reaction.added":
            guard let wire = Data(base64URL: event.payloadCiphertext),
                  let envelope = try? JSONDecoder().decode(DeviceMessageEnvelope.self, from: wire),
                  envelope.messageID == messageID,
                  envelope.receiverDeviceID == registration.backendDeviceID,
                  envelope.encryptionVersion == 3,
                  event.routing.encryptionVersion == nil || event.routing.encryptionVersion == 3,
                  event.routing.senderDeviceID == nil || event.routing.senderDeviceID == envelope.senderDeviceID,
                  event.routing.conversationID == nil || event.routing.conversationID == envelope.conversationID,
                  event.routing.keyVersion == nil || event.routing.keyVersion == envelope.keyVersion,
                  event.routing.messageKeyIndex == nil || event.routing.messageKeyIndex == envelope.messageKeyIndex else {
                throw DeviceSessionError.invalidEnvelope
            }
            if event.type == "message.created",
               let existing = try context.message(id: messageID) {
                guard existing.transportEncryptionVersion == 3,
                      existing.lastEventID == event.eventID,
                      existing.deviceID == envelope.senderDeviceID,
                      let conversation = try context.fetch(FetchDescriptor<Conversation>()).first(where: {
                          $0.id == existing.conversationID && $0.ownerID == user.id &&
                          $0.remoteID == envelope.conversationID
                      }),
                      let expectedFingerprint = existing.isMine ? try? requiredOwnFingerprint() :
                          try context.fetch(FetchDescriptor<Friend>()).first(where: {
                              $0.id == conversation.friendID && $0.ownerID == user.id &&
                              $0.sessionStatus != "identityKeyChanged"
                          })?.identityFingerprint,
                      IdentityFingerprint.make(publicKey: envelope.senderIdentityPublicKey) == expectedFingerprint,
                      let signer = try? P256.Signing.PublicKey(x963Representation: envelope.senderIdentityPublicKey),
                      let signature = try? P256.Signing.ECDSASignature(derRepresentation: envelope.signature),
                      signer.isValidSignature(signature, for: envelope.signedBytes()) else {
                    throw DeviceSessionError.invalidEnvelope
                }
                return
            }
            let senderFingerprint = IdentityFingerprint.make(publicKey: envelope.senderIdentityPublicKey)
            let isMine = senderFingerprint == (try requiredOwnFingerprint())
            let friend: Friend?
            if isMine { friend = nil }
            else {
                let matches = try context.fetch(FetchDescriptor<Friend>()).filter {
                    $0.ownerID == user.id && $0.identityFingerprint == senderFingerprint
                }
                guard matches.count == 1 else { throw DeviceSessionError.untrustedIdentity }
                guard matches[0].sessionStatus != "identityKeyChanged" else { throw DeviceSessionError.identityKeyChanged }
                friend = matches[0]
            }
            guard let localDevice = try context.fetch(FetchDescriptor<Device>()).first(where: { $0.ownerID == user.id }) else {
                throw AsymmetricKeyError.missing
            }
            let device = try P256.KeyAgreement.PrivateKey(rawRepresentation:
                keychain.readRequired("device-private.\(localDevice.id.uuidString)"))
            let prekeys = PreKeyManager(context: context, keychain: keychain)
            guard let signedRecord = try prekeys.records(for: user.id).first(where: {
                $0.type == "signed" && $0.publicKey == envelope.recipientSignedPreKey
            }) else { throw DeviceSessionError.missingPreKey }
            let oneTimeRecord: PreKeyMetadata?
            if let oneTime = envelope.recipientOneTimePreKey {
                oneTimeRecord = try prekeys.records(for: user.id).first(where: {
                    $0.type == "oneTime" && $0.publicKey == oneTime && $0.usedAt == nil
                })
                guard oneTimeRecord != nil else { throw DeviceSessionError.missingPreKey }
            } else { oneTimeRecord = nil }
            let plaintext = try MessageEncryptor.decryptV3(envelope,
                expectedDeviceID: registration.backendDeviceID, expectedFingerprint: senderFingerprint,
                device: device, signedPreKey: try prekeys.privateKey(for: signedRecord),
                oneTimePreKey: try oneTimeRecord.map { try prekeys.privateKey(for: $0) })
            let signedTime = Date(timeIntervalSince1970: TimeInterval(envelope.createdAtMilliseconds) / 1_000)
            let body = try JSONDecoder().decode(V3TextPayload.self, from: plaintext)
            // Legacy edits carry a signed revision; server routing cannot turn one into a creation.
            guard body.kind == (event.type == "reaction.added" ? "reaction" : "text"),
                  event.type != "message.created" || body.revision == nil,
                  body.senderUserID == (isMine ? user.userID : friend?.userID),
                  !body.targetUserID.isEmpty, body.text.utf8.count <= 16_384 else {
                throw DeviceSessionError.invalidEnvelope
            }
            if !isMine, body.targetUserID != user.userID { throw DeviceSessionError.invalidEnvelope }
            let localFriend: Friend
            if isMine {
                guard let match = try context.fetch(FetchDescriptor<Friend>()).first(where: {
                    $0.ownerID == user.id && $0.userID == body.targetUserID
                }) else { throw DeviceSessionError.untrustedIdentity }
                localFriend = match
            } else {
                guard let friend else { throw DeviceSessionError.untrustedIdentity }
                localFriend = friend
            }
            if event.type == "reaction.added" {
                guard ["👍", "❤️", "😂", "‼️"].contains(body.text) else {
                    throw DeviceSessionError.invalidEnvelope
                }
                if let target = try context.message(id: messageID) {
                    guard target.transportEncryptionVersion == 3,
                          try context.fetch(FetchDescriptor<Conversation>()).contains(where: {
                              $0.id == target.conversationID && $0.ownerID == user.id &&
                              $0.remoteID == envelope.conversationID && $0.friendID == localFriend.id
                          }) else { throw DeviceSessionError.invalidEnvelope }
                }
                // Signed v3 reactions have neither a durable operation ID nor an
                // authenticated causal order. Consume valid late events without
                // replacing a newer snapshot or recreating a removed message.
                return
            }
            let remoteConversationID = envelope.conversationID
            let conversation = try localConversation(remoteID: remoteConversationID, friend: localFriend)
            let store = MessageStore(context: context, encryption: try security.encryptionService())
            if event.type == "message.created" {
                try store.receiveVerifiedRemote(messageID: messageID, plaintext: Data(body.text.utf8),
                    from: body.senderUserID, in: conversation, at: signedTime,
                    senderDeviceID: envelope.senderDeviceID, eventID: event.eventID, isMine: isMine)
            } else if event.type == "message.edited" {
                guard let revision = event.routing.revision, body.revision == revision else {
                    throw DeviceSessionError.invalidEnvelope
                }
                guard try context.fetch(FetchDescriptor<Message>()).contains(where: {
                    $0.id == messageID && $0.conversationID == conversation.id &&
                    $0.senderID == body.senderUserID && $0.transportEncryptionVersion == 3
                }) else { throw DeviceSessionError.invalidEnvelope }
                // A retained local deletion may receive a signed late revision.
                // MessageStore advances its revision without restoring plaintext.
                try store.applyVerifiedRemoteEdit(messageID: messageID, plaintext: Data(body.text.utf8),
                    revision: revision, at: time, eventID: event.eventID)
                try context.save()
            }
        case "message.delivered", "message.read":
            if event.type == "message.read" {
                if let message = try context.message(id: messageID),
                   message.transportEncryptionVersion == 4 {
                    throw DeviceSessionError.invalidEnvelope
                }
                // These legacy events carry no end-device authentication. Consume the
                // transport notification without treating it as evidence of reading.
                return
            }
            guard let receiptDevice = event.routing.recipientDeviceID,
                  receiptDevice != registration.backendDeviceID, event.payloadCiphertext.isEmpty,
                  event.routing.encryptionVersion == nil, event.routing.mutationEventID == nil else {
                throw DeviceSessionError.invalidEnvelope
            }
            guard let message = try context.message(id: messageID) else {
                // A message may have expired locally before its receipt arrives.
                return
            }
            guard message.isMine,
                  let conversation = try context.fetch(FetchDescriptor<Conversation>()).first(where: {
                      $0.id == message.conversationID && $0.ownerID == user.id && $0.remoteID != nil
                  }),
                  let friend = try context.fetch(FetchDescriptor<Friend>()).first(where: {
                      $0.id == conversation.friendID && $0.ownerID == user.id
                  }), let peerID = friend.remoteUserID else { throw DeviceSessionError.invalidEnvelope }
            if message.transportEncryptionVersion == 4 {
                guard message.senderID == user.userID, let origin = message.deviceID,
                      let sender = event.routing.senderUserID, sender != registration.backendUserID,
                      event.routing.senderDeviceID == receiptDevice,
                      event.routing.conversationID.map({ $0 == conversation.remoteID }) ?? true else {
                    throw DeviceSessionError.invalidEnvelope
                }
                let owner = user.id, local = registration.backendDeviceID
                let sessions = try context.fetch(FetchDescriptor<V4SessionMetadata>(predicate: #Predicate {
                    $0.ownerID == owner && $0.localDeviceID == local && $0.remoteDeviceID == receiptDevice
                }))
                guard !sessions.contains(where: { $0.friendID == nil }) else { throw DeviceSessionError.invalidEnvelope }
                // Old servers fanned this empty transport hint out to siblings.
                // A verified own-device copy is not an original sending route.
                if origin != local {
                    guard message.lastEventID != nil, sender == peerID else { throw DeviceSessionError.invalidEnvelope }
                    return
                }
                // Historical sends without an authenticated recipient list cannot
                // establish delivery. Never infer one from a later active session.
                guard let route = try reactionLedger(message).deliveryRoute else {
                    guard sender == peerID else { throw DeviceSessionError.invalidEnvelope }
                    // A legacy outbox can disprove a target, even though it
                    // cannot supply the account pin from the original send.
                    if let item = try context.fetch(FetchDescriptor<OutgoingMessageQueueItem>(predicate: #Predicate {
                        $0.ownerID == owner && $0.backendDeviceID == local && $0.messageID == messageID && $0.prepared
                    })).first {
                        let prepared = try JSONDecoder().decode(PreparedRoute.self, from: outgoingQueue().requestBytes(item))
                        guard prepared.messageID == messageID, prepared.encryptionVersion == 4,
                              prepared.conversationID == conversation.remoteID,
                              prepared.recipientEnvelopes.contains(where: { $0.recipientDeviceID == receiptDevice }) else {
                            throw DeviceSessionError.invalidEnvelope
                        }
                    }
                    return
                }
                guard route.localDevice == origin, route.peer == sender,
                      route.conversation == conversation.remoteID,
                      route.recipients.contains(receiptDevice) else { throw DeviceSessionError.invalidEnvelope }
                // A historically matching hint is no longer eligible to
                // promote delivery after a trust or session change.
                guard peerID == route.peer, friend.sessionStatus != "identityKeyChanged",
                      route.fingerprint == friend.identityFingerprint,
                      sessions.contains(where: { $0.friendID == friend.id && $0.status == "active" }) else { return }
            } else {
                guard message.transportEncryptionVersion == 3, friend.sessionStatus != "identityKeyChanged",
                      try context.fetch(FetchDescriptor<RemoteDeviceTrust>()).contains(where: {
                    $0.ownerID == user.id && $0.peerUserID == peerID && $0.backendDeviceID == receiptDevice
                }) else { throw DeviceSessionError.invalidEnvelope }
            }
            message.advanceDelivery(to: .delivered, at: time)
            try context.save()
        case "message.deleted":
            guard let message = try context.message(id: messageID) else {
                return
            }
            guard message.transportEncryptionVersion == 3 else { throw DeviceSessionError.invalidEnvelope }
            // A server may forge/replay any legacy deletion routing fields. No-op;
            // never delete local content or advance its revision without a v4 payload.
            return
        default: throw DeviceSessionError.unsupportedVersion
        }
    }

    /// v4 events are authenticated against the pinned account identity and the
    /// authenticated device bundle before any plaintext reaches MessageStore.
    func applyV4(_ event: RemoteSyncEvent) async throws {
        guard try security.currentUserID() == user.userID else { throw MessageStoreError.locked }
        if event.type == "session.control" {
            try await applySessionControl(event)
            return
        }
        if event.type != "message.created" {
            try await applyV4Control(event)
            return
        }
        guard let messageID = event.routing.messageID,
              let senderUserID = event.routing.senderUserID,
              let senderDeviceID = event.routing.senderDeviceID,
              let wire = Data(base64URL: event.payloadCiphertext),
              let envelope = try? JSONDecoder().decode(V4RatchetMessage.self, from: wire),
              envelope.messageID == messageID,
              envelope.senderDeviceID == senderDeviceID,
              envelope.receiverDeviceID == registration.backendDeviceID,
              event.routing.conversationID == nil || event.routing.conversationID == envelope.conversationID,
              event.routing.encryptionVersion == nil || event.routing.encryptionVersion == 4,
              event.routing.messageKeyIndex.map({ $0 == envelope.messageIndex }) ?? true else {
            throw V4ProtocolError.invalidMessage
        }
        let store = MessageStore(context: context, encryption: try security.encryptionService())
        let existing = try context.message(id: messageID) ??
            store.restoreV4Tombstone(messageID: messageID, remoteConversationID: envelope.conversationID, owner: user)
        if let existing {
            let digest = Data(SHA256.hash(data: wire))
            let pending = try v4Vault.incomingPending(userID: user.userID,
                deviceID: registration.backendDeviceID)
            let recoveryPending = try v4Sessions.recovery.vault.pendingForOperation(event.eventID)
            guard existing.transportEncryptionVersion == 4,
                  (existing.lastEventID == event.eventID || existing.deleted),
                  (pending.map { $0.eventID == event.eventID && $0.deviceSeq == event.deviceSeq &&
                      $0.envelopeDigest == digest } == true ||
                      recoveryPending.contains { $0.1.incomingSequence == event.deviceSeq &&
                          $0.1.envelopeDigest == digest }) else {
                throw V4ProtocolError.replay
            }
            guard let conversation = try context.fetch(FetchDescriptor<Conversation>()).first(where: {
                $0.id == existing.conversationID && $0.ownerID == user.id && $0.remoteID == envelope.conversationID
            }), let friend = try context.fetch(FetchDescriptor<Friend>()).first(where: {
                $0.id == conversation.friendID && $0.ownerID == user.id
            }), senderUserID == (existing.isMine ? registration.backendUserID : friend.remoteUserID) else {
                throw V4ProtocolError.untrustedIdentity
            }
            let fingerprint = try existing.isMine ? requiredOwnFingerprint() :
                (friend.identityFingerprint ?? { throw V4ProtocolError.untrustedIdentity }())
            try verifyV4PeerAccess(remoteUserID: senderUserID, fingerprint: fingerprint)
            // A deleted row may have a newer local lastEventID. Only an exact
            // authenticated creation journal can complete that earlier receive.
            struct CreationIdentity: Decodable {
                let kind: String; let senderUserID: String; let targetUserID: String; let revision: Int?
            }
            guard let cached = pending?.plaintext ?? recoveryPending.first?.1.output,
                  let original = try? JSONDecoder().decode(CreationIdentity.self, from: cached),
                  ["text", "attachment"].contains(original.kind), original.revision == nil,
                  original.senderUserID == existing.senderID,
                  original.targetUserID == (existing.isMine ? friend.userID : user.userID) else {
                throw V4ProtocolError.invalidMessage
            }
            return
        }
        if let pending = try v4Vault.incomingPending(userID: user.userID,
            deviceID: registration.backendDeviceID), pending.localPersistenceVersion != 1 {
            // Older journals cannot distinguish a failed first save from a row
            // physically removed after saving. Do not resurrect their plaintext.
            throw MessageStoreError.historyEvidenceMissing
        }
        let isMine = senderUserID == registration.backendUserID
        let senderFriend: Friend?
        let fingerprint: String
        if isMine {
            senderFriend = nil
            fingerprint = try requiredOwnFingerprint()
        } else {
            guard let friend = try context.fetch(FetchDescriptor<Friend>()).first(where: {
                $0.ownerID == user.id && $0.remoteUserID == senderUserID
            }), let pinned = friend.identityFingerprint,
                  friend.sessionStatus != "identityKeyChanged" else { throw V4ProtocolError.untrustedIdentity }
            senderFriend = friend
            fingerprint = pinned
        }
        let senderBundle = try await verifiedSender(for: senderUserID,
            deviceID: senderDeviceID, expectedAccountFingerprint: fingerprint)
        let plaintext = try v4Sessions.decrypt(envelope, wire: wire, eventID: event.eventID,
            deviceSeq: event.deviceSeq, senderUserID: senderUserID, senderBundle: senderBundle)
        struct PayloadKind: Decodable { let kind: String }
        let kind = try JSONDecoder().decode(PayloadKind.self, from: plaintext).kind
        let body: V3TextPayload?
        let attachmentBody: V4AttachmentPayload?
        if kind == "attachment" {
            attachmentBody = try JSONDecoder().decode(V4AttachmentPayload.self, from: plaintext)
            body = nil
        } else {
            body = try JSONDecoder().decode(V3TextPayload.self, from: plaintext)
            attachmentBody = nil
        }
        let payloadSender = body?.senderUserID ?? attachmentBody?.senderUserID
        let payloadTarget = body?.targetUserID ?? attachmentBody?.targetUserID
        guard ["text", "attachment"].contains(kind),
              body?.revision == nil,
              payloadSender == (isMine ? user.userID : senderFriend?.userID),
              body.map({ $0.text.utf8.count <= 16_384 }) ?? true,
              isMine || payloadTarget == user.userID else { throw V4ProtocolError.invalidMessage }
        let friend: Friend
        if let senderFriend { friend = senderFriend }
        else {
            guard let ownTarget = try context.fetch(FetchDescriptor<Friend>()).first(where: {
                $0.ownerID == user.id && $0.userID == payloadTarget
            }) else { throw V4ProtocolError.untrustedIdentity }
            friend = ownTarget
        }
        if let pending = try v4Vault.incomingPending(userID: user.userID,
            deviceID: registration.backendDeviceID) {
            try ensureV4Metadata(pending.session, friendID: isMine ? nil : friend.id)
        } else if let pending = try v4Sessions.recovery.vault.pendingForOperation(event.eventID).first?.1 {
            try ensureRecoveryMetadata(pending.next, remote: senderDeviceID, friendID: isMine ? nil : friend.id)
        }
        let conversation = try localConversation(remoteID: envelope.conversationID, friend: friend)
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let time = parser.date(from: event.createdAt) ?? ISO8601DateFormatter().date(from: event.createdAt) else {
            throw V4ProtocolError.invalidMessage
        }
        if let descriptor = attachmentBody?.attachment {
            try V4AttachmentCrypto.validate(descriptor, messageID: messageID,
                conversationID: envelope.conversationID)
        }
        let display = body.map { Data($0.text.utf8) } ??
            Data("[\(attachmentBody?.attachment.type.rawValue ?? "file")]".utf8)
        try store.receiveVerifiedRemote(messageID: messageID, plaintext: display,
            from: payloadSender ?? "", in: conversation, at: time,
            senderDeviceID: senderDeviceID, eventID: event.eventID,
            isMine: isMine, transportVersion: 4,
            attachmentDescriptor: attachmentBody?.attachment)
    }

    private func ensureRecoveryMetadata(_ state: V4RecoverySnapshot, remote: UUID, friendID: UUID?) throws {
        guard state.coordinator.pair.participants.contains(where: { $0.deviceID == remote }) else {
            throw V4ProtocolError.untrustedIdentity
        }
        if let metadata = try context.fetch(FetchDescriptor<V4SessionMetadata>()).first(where: {
            $0.ownerID == user.id && $0.localDeviceID == registration.backendDeviceID && $0.remoteDeviceID == remote
        }) {
            guard metadata.friendID == friendID else { throw V4ProtocolError.untrustedIdentity }
            metadata.updatedAt = .now
        } else {
            context.insert(V4SessionMetadata(ownerID: user.id, friendID: friendID,
                localDeviceID: registration.backendDeviceID, remoteDeviceID: remote, sessionVersion: 1))
        }
    }

    private func localRecoveryParticipant() throws -> V4RecoveryParticipant {
        guard let fingerprint = user.identityFingerprint,
              let own = try v4Vault.loadDevice(userID: user.userID, deviceID: registration.backendDeviceID) else {
            throw V4VaultError.missing
        }
        let identity = try own.identity()
        return .init(accountID: registration.backendUserID, deviceID: registration.backendDeviceID,
            accountFingerprint: fingerprint, agreementPublicKey: identity.agreement.publicKey.rawRepresentation,
            signingPublicKey: identity.signing.publicKey.rawRepresentation)
    }

    func drainSessionControls() async throws {
        let generation = security.authorizationGeneration
        let provider = RemoteSessionControlProvider(client: client)
        var failure: Error?
        for item in try v4Sessions.recovery.controls() {
            guard try security.currentUserID() == user.userID else { throw MessageStoreError.locked }
            do {
                guard let wire = try? JSONDecoder().decode(V4RatchetMessage.self, from: item.wire),
                      let proposal = wire.recoveryProposal,
                      let state = try v4Sessions.recovery.vault.load(proposal.pairID),
                      let remote = state.coordinator.pair.participants.first(where: {
                          $0.deviceID == item.receiverDeviceID && $0.deviceID != registration.backendDeviceID
                      }) else { throw V4ProtocolError.invalidMessage }
                let verifyAccess = {
                    guard generation == security.authorizationGeneration else { throw CancellationError() }
                    try verifyV4PeerAccess(remoteUserID: remote.accountID, fingerprint: remote.accountFingerprint)
                    guard try v4Sessions.recovery.vault.load(proposal.pairID)?.outbox.contains(where: {
                        $0.id == item.id && $0.wire == item.wire
                    }) == true else { throw V4ProtocolError.untrustedIdentity }
                }
                try verifyAccess()
                try await provider.send(item, beforeTransmission: verifyAccess)
                try verifyAccess()
                // HTTP success removes transport work; only authenticated peer controls establish a session.
                try v4Sessions.recovery.acknowledgeControl(item.id, pairID: proposal.pairID)
            } catch RemoteError.deviceRevoked { throw RemoteError.deviceRevoked }
            catch {
                if error is CancellationError { throw error }
                // One denied/offline peer must not starve the other independent device pairs.
                failure = error
            }
        }
        if let failure { throw failure }
    }

    private func applySessionControl(_ event: RemoteSyncEvent) async throws {
        guard event.routing.encryptionVersion == 4, event.routing.controlID == event.eventID,
              event.routing.recipientDeviceID == registration.backendDeviceID,
              let senderID = event.routing.senderUserID, let deviceID = event.routing.senderDeviceID,
              let conversationID = event.routing.conversationID,
              let wire = Data(base64URL: event.payloadCiphertext),
              let envelope = try? JSONDecoder().decode(V4RatchetMessage.self, from: wire),
              envelope.conversationID == conversationID, envelope.senderDeviceID == deviceID,
              envelope.receiverDeviceID == registration.backendDeviceID, envelope.messageID == event.eventID else {
            throw V4ProtocolError.invalidMessage
        }
        let fingerprint: String
        if senderID == registration.backendUserID { fingerprint = try requiredOwnFingerprint() }
        else {
            guard let friend = try context.fetch(FetchDescriptor<Friend>()).first(where: {
                $0.ownerID == user.id && $0.remoteUserID == senderID && $0.sessionStatus != "identityKeyChanged"
            }), let pinned = friend.identityFingerprint else { throw V4ProtocolError.untrustedIdentity }
            fingerprint = pinned
        }
        let bundle = try await verifiedSender(for: senderID, deviceID: deviceID,
            expectedAccountFingerprint: fingerprint)
        try v4Vault.observePeerBundle(bundle, remoteUserID: senderID,
            userID: user.userID, local: registration.backendDeviceID)
        guard bundle.recoveryProtocolVersion == 2, let remote = bundle.recoveryParticipant else {
            throw V4ProtocolError.untrustedIdentity
        }
        let pair = try V4RecoveryPair(localRecoveryParticipant(), remote)
        guard try recoveryConfiguration.enabled || v4Sessions.recovery.vault.load(pair.id) != nil else {
            throw V4ProtocolError.untrustedIdentity
        }
        _ = try v4Sessions.recovery.receive(wire, eventID: event.eventID, deviceSeq: event.deviceSeq,
            pair: pair, control: true)
    }

    private func ensureV4Metadata(_ session: V4SessionVault.Session, friendID: UUID?) throws {
        if let existing = try context.fetch(FetchDescriptor<V4SessionMetadata>()).first(where: {
            $0.ownerID == user.id && $0.localDeviceID == session.localDeviceID &&
            $0.remoteDeviceID == session.remoteDeviceID
        }) {
            if existing.friendID != friendID {
                // Older receivers associated own-device sessions with the first chat's
                // friend. Only an authenticated same-account session can repair this
                // routing metadata; peer bindings and the ratchet remain untouched.
                guard session.remoteUserID == registration.backendUserID, friendID == nil else {
                    throw V4ProtocolError.untrustedIdentity
                }
                existing.friendID = nil
            }
            existing.updatedAt = .now
            return
        }
        context.insert(V4SessionMetadata(ownerID: user.id, friendID: friendID,
            localDeviceID: session.localDeviceID, remoteDeviceID: session.remoteDeviceID,
            sessionVersion: session.sessionVersion))
    }

    /// Called only after the corresponding event and local cursor have been saved.
    func finalizeOneTimePreKey(for event: RemoteSyncEvent) throws {
        guard ["message.created", "message.edited", "reaction.added"].contains(event.type),
              let wire = Data(base64URL: event.payloadCiphertext),
              let envelope = try? JSONDecoder().decode(DeviceMessageEnvelope.self, from: wire),
              let oneTime = envelope.recipientOneTimePreKey else { return }
        let manager = PreKeyManager(context: context, keychain: keychain)
        guard let record = try manager.records(for: user.id).first(where: {
            $0.type == "oneTime" && $0.publicKey == oneTime
        }) else { return }
        try manager.consumeOneTime(record)
    }

    private func localConversation(remoteID: UUID, friend: Friend) throws -> Conversation {
        if let existing = try context.fetch(FetchDescriptor<Conversation>()).first(where: {
            $0.ownerID == user.id && $0.remoteID == remoteID
        }) {
            guard existing.friendID == friend.id else { throw DeviceSessionError.invalidEnvelope }
            return existing
        }
        if let existing = try context.fetch(FetchDescriptor<Conversation>()).first(where: {
            $0.ownerID == user.id && $0.friendID == friend.id
        }) {
            guard existing.remoteID == nil else { throw DeviceSessionError.invalidEnvelope }
            existing.remoteID = remoteID
            try context.save()
            return existing
        }
        let conversation = Conversation(ownerID: user.id, friendID: friend.id)
        conversation.remoteID = remoteID
        context.insert(conversation)
        try context.save()
        return conversation
    }

    func markIdentityChanged(_ friend: Friend, candidate: String) throws {
        try verifyIdentityLookup(for: friend)
        security.invalidateDeviceAuthorization()
        friend.pendingIdentityFingerprint = candidate
        friend.sessionStatus = "identityKeyChanged"
        // Persist the block first. Directory observations must not reset pinned
        // v4 keys, ratchets, journals or pending multi-recipient envelopes.
        try context.save()
        let owner = user.id
        if let remoteID = friend.remoteUserID {
            for trust in try context.fetch(FetchDescriptor<RemoteDeviceTrust>(predicate: #Predicate {
                $0.ownerID == owner && $0.peerUserID == remoteID
            })) { context.delete(trust) }
        }
        let pending = try peerOutbox(friend)
        for item in pending.messages where item.state != "recipientRevoked" &&
                item.state != "attachmentLost" && item.state != "attachmentUnavailable" &&
                item.state != "awaitingAcceptance" {
            item.state = "identityChanged"
            if let message = try context.message(id: item.messageID), message.deliveryStatus == .sending {
                message.advanceDelivery(to: .failed)
            }
        }
        try context.save()
    }

    private func verifiedSender(for remoteID: UUID, deviceID: UUID,
                                expectedAccountFingerprint: String) async throws -> V4PreKeyBundle {
        let generation = security.authorizationGeneration
        let bundle = try await v4Prekeys.senderBundle(for: remoteID, deviceID: deviceID,
            expectedAccountFingerprint: expectedAccountFingerprint)
        guard generation == security.authorizationGeneration else { throw MessageStoreError.locked }
        try client.requireCurrentSession()
        try verifyV4PeerAccess(remoteUserID: remoteID, fingerprint: expectedAccountFingerprint)
        return bundle
    }

    /// Revalidate after directory I/O, before touching ratchet state or plaintext.
    /// Lock, account switch and identity changes can all occur while awaiting a bundle.
    private func verifyV4PeerAccess(remoteUserID: UUID, fingerprint: String) throws {
        try Task.checkCancellation()
        guard try security.currentUserID() == user.userID else { throw MessageStoreError.locked }
        if remoteUserID == registration.backendUserID {
            guard try requiredOwnFingerprint() == fingerprint else { throw V4ProtocolError.untrustedIdentity }
        } else {
            let owner = user.id
            guard try context.fetchCount(FetchDescriptor<Friend>(predicate: #Predicate {
                $0.ownerID == owner && $0.remoteUserID == remoteUserID &&
                $0.identityFingerprint == fingerprint && ($0.sessionStatus ?? "") != "identityKeyChanged"
            })) == 1 else { throw V4ProtocolError.untrustedIdentity }
        }
    }

    private func requiredOwnFingerprint() throws -> String {
        guard let identity = user.identityPublicKey,
              let fingerprint = user.identityFingerprint,
              IdentityFingerprint.make(publicKey: identity) == fingerprint else {
            throw AsymmetricKeyError.publicKeyMismatch
        }
        return fingerprint
    }
}
