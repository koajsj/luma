import Foundation
import SwiftData

@MainActor
struct ChatViewModel {
    let context: ModelContext
    let security: SecurityManager

    private var repository: any MessageRepository {
        get throws { LocalMessageRepository(context: context, encryption: try security.encryptionService(),
                                            sessions: try security.sessionManager(context: context)) }
    }

    func latestMessage(in chatID: UUID) throws -> Message? {
        let now = Date.now
        var fetch = FetchDescriptor<Message>(predicate: #Predicate {
            $0.conversationID == chatID && !$0.deletedLocally && ($0.expiresAt ?? now) >= now
        }, sortBy: [SortDescriptor(\.timestamp, order: .reverse), SortDescriptor(\.id, order: .reverse)])
        fetch.fetchLimit = 1
        return try context.fetch(fetch).first
    }

    func latestMessages(in chatIDs: Set<UUID>) throws -> [UUID: Message] {
        if chatIDs.count == 1, let id = chatIDs.first {
            guard let latest = try latestMessage(in: id) else { return [:] }
            return [id: latest]
        }
        var result: [UUID: Message] = [:]
        let ids = Array(chatIDs)
        let now = Date.now
        // Limit both predicate size and the amount of history scanned. Sparse
        // conversations fall back to the existing one-row lookup.
        for start in stride(from: 0, to: ids.count, by: 200) {
            let batch = Array(ids[start..<min(start + 200, ids.count)])
            var fetch = FetchDescriptor<Message>(predicate: #Predicate {
                batch.contains($0.conversationID) && !$0.deletedLocally && ($0.expiresAt ?? now) >= now
            }, sortBy: [SortDescriptor(\.timestamp, order: .reverse), SortDescriptor(\.id, order: .reverse)])
            fetch.fetchLimit = 256
            let page = try context.fetch(fetch)
            for message in page where result[message.conversationID] == nil {
                result[message.conversationID] = message
            }
            guard page.count == fetch.fetchLimit else { continue }
            for id in batch where result[id] == nil {
                result[id] = try latestMessage(in: id)
            }
        }
        return result
    }

    func history(in chatID: UUID) throws -> [Message] {
        try context.fetch(FetchDescriptor<Message>(predicate: #Predicate { $0.conversationID == chatID }))
    }

    func hasOnlineHistory(in chatID: UUID) throws -> Bool {
        var fetch = FetchDescriptor<Message>(predicate: #Predicate {
            $0.conversationID == chatID && $0.transportEncryptionVersion != nil
        })
        fetch.fetchLimit = 1
        return try context.fetchCount(fetch) > 0
    }

    func onlineAvailable(for user: User) -> Bool {
        guard (try? security.currentUserID()) == user.userID else { return false }
        let store = RemoteSessionStore()
        return (try? store.registration(for: user.userID)) != nil &&
               (try? store.tokens(for: user.userID)) != nil
    }

    func cleanAttachmentFiles(for user: User) throws {
        guard try security.currentUserID() == user.userID else { throw MessageStoreError.locked }
        let ownerID = user.id
        try FileTransferService(ownerID: ownerID, encryption: security.encryptionService())
            .removeOrphans(in: context)
    }

    private func remoteRepository(for user: User) throws -> RemoteMessageRepository {
        guard try security.currentUserID() == user.userID,
              let registration = try RemoteSessionStore().registration(for: user.userID) else {
            throw RemoteError.unregistered
        }
        return RemoteMessageRepository(context: context, user: user, security: security,
            client: try RemoteAPIClient(baseURL: registration.baseURL, userID: user.userID),
            registration: registration)
    }

    func sendOnlineText(_ text: String, user: User, friend: Friend, conversation: Conversation) throws {
        try remoteRepository(for: user).enqueueText(text, to: friend, in: conversation)
    }

    func retryFailedOnline(_ messageID: UUID, user: User) async throws {
        try await remoteRepository(for: user).retryFailed(messageID)
    }

    func identityVerification(user: User, friend: Friend) async throws -> (fingerprint: String, safetyCode: String) {
        try await remoteRepository(for: user).identityVerification(for: friend)
    }

    func sendOnlineAttachment(_ data: Data, name: String, type: MessageType,
                              user: User, friend: Friend, conversation: Conversation,
                              checkAccess: () throws -> Void) async throws {
        try await remoteRepository(for: user).enqueueAttachment(data, name: name, type: type,
            to: friend, in: conversation, checkAccess: checkAccess)
    }

    func downloadOnlineAttachment(_ message: Message, user: User) async throws -> (Data, String, MessageType) {
        try await remoteRepository(for: user).downloadAttachment(for: message)
    }

    func trustOnlineIdentity(_ fingerprint: String, user: User, friend: Friend) throws {
        try remoteRepository(for: user).trustIdentity(fingerprint, for: friend)
    }

    func editOnlineText(_ text: String, message: Message, user: User,
                        friend: Friend, conversation: Conversation) async throws {
        try await remoteRepository(for: user).editText(text, message: message, friend: friend,
                                                        conversation: conversation)
    }

    func deleteOnline(_ message: Message, user: User) async throws {
        try await remoteRepository(for: user).deleteForEveryone(message)
    }

    func markOnlineRead(_ conversation: Conversation, user: User) async throws {
        guard try security.currentUserID() == user.userID, conversation.ownerID == user.id else {
            throw MessageStoreError.locked
        }
        // Explicit sign-out is local-only. A Keychain read failure must not
        // silently consume the unread state and lose the receipt intent.
        guard try RemoteSessionStore().tokens(for: user.userID) != nil else {
            return try markRead(conversation)
        }
        try await remoteRepository(for: user).markRead(conversation)
    }

    func reactOnline(_ emoji: String, to message: Message, user: User,
                     friend: Friend, conversation: Conversation) async throws {
        try await remoteRepository(for: user).react(emoji, to: message, friend: friend,
                                                    conversation: conversation)
    }

    func sendText(_ rawText: String, in conversation: Conversation?, replyingTo message: Message?) throws -> Bool {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let conversation else { return false }
        _ = try repository.send(conversationID: conversation.id, senderID: try security.currentUserID(), type: .text, content: text, replyToID: message?.id)
        return true
    }

    func sendPlaceholder(_ type: MessageType, in conversation: Conversation?) throws {
        guard let conversation else { return }
        let labels: [MessageType: String] = [.image: "模拟图片", .file: "模拟文件", .voice: "模拟语音"]
        _ = try repository.send(conversationID: conversation.id, senderID: try security.currentUserID(), type: type, content: labels[type] ?? "模拟内容", replyToID: nil)
    }

    func displayContent(for message: Message) throws -> String {
        guard message.isContentAvailable else { throw MessageStoreError.contentUnavailable }
        return try repository.displayContent(for: message)
    }

    func edit(_ message: Message, text: String) throws { _ = try repository.edit(message, content: text) }
    func saveDraft(_ text: String, in conversation: Conversation) throws { try repository.saveDraft(text, in: conversation) }
    func draft(in conversation: Conversation) throws -> String { try repository.draft(in: conversation) }

    func visibleContent(for message: Message) -> String {
        do { return try displayContent(for: message) }
        catch { return LumaError.message(for: error) }
    }

    func delete(_ message: Message, forEveryone: Bool) throws {
        _ = try repository.delete(message, forEveryone: forEveryone)
    }

    func setFavorite(_ value: Bool, for message: Message) throws {
        message.isFavorite = value
        try context.save()
    }

    func react(_ emoji: String, to message: Message) throws {
        _ = try repository.react(emoji, to: message, reactorID: security.currentUserID())
    }

    func forward(_ message: Message, to conversation: Conversation) throws {
        _ = try repository.forward(message, to: conversation, senderID: security.currentUserID())
    }

    func setPinned(_ value: Bool, for conversation: Conversation) throws {
        conversation.isPinned = value
        try context.save()
    }

    func markUnread(_ conversation: Conversation) throws {
        conversation.unreadCount = max(1, conversation.unreadCount ?? 0)
        try context.save()
    }

    func markRead(_ conversation: Conversation) throws {
        _ = try repository.markConversationRead(conversation, preferences: security.preferences)
    }

    func purgeExpired(_ conversation: Conversation) throws {
        try repository.purgeExpired(in: conversation)
    }

    func search(_ query: String, for user: User, conversationID: UUID?) async throws -> [LocalSearchResult] {
        let generation = security.authorizationGeneration
        let account = user.userID
        let service = SearchIndexService(context: context, encryption: try security.encryptionService(),
                                         sessions: try security.sessionManager(context: context))
        return try await service.searchCurrent(query, for: user, conversationID: conversationID) {
            guard generation == security.authorizationGeneration, try security.currentUserID() == account,
                  !(security.preferences.privacyModeEnabled && security.preferences.privacyModeLockChats) else {
                throw MessageStoreError.locked
            }
        }
    }
}
