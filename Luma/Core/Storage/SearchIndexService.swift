import Foundation
import SwiftData

struct LocalSearchResult: Identifiable {
    let id: UUID
    let sourceID: UUID
    let kind: String
    let preview: String
    let conversationID: UUID?
    var expiresAt: Date?
    var messageID: UUID?
}

/// Interactive searches read authorized encrypted sources directly. Rebuilding a
/// persistent index is an explicit maintenance operation, never a query side effect.
@MainActor
struct SearchIndexService {
    let context: ModelContext
    let encryption: EncryptionService
    var sessions: SessionManager? = nil

    static let resultLimit = 100
    private static let batchSize = 48

    private struct Scope {
        let ownerID: UUID
        let chats: [UUID]
        let hiddenFriends: Set<UUID>
        let includeFriends: Bool
    }

    private func scope(for ownerID: UUID, conversationID: UUID?, locked: Bool) throws -> Scope {
        let chats = try context.fetch(FetchDescriptor<Conversation>(
            predicate: #Predicate { $0.ownerID == ownerID }))
        let hidden = chats.filter { $0.requiresPrivacyShield == true || $0.requiresUnlock == true }
        let visible = chats.filter {
            !locked && $0.requiresPrivacyShield != true && $0.requiresUnlock != true &&
                (conversationID == nil || $0.id == conversationID)
        }
        return Scope(ownerID: ownerID, chats: visible.map(\.id), hiddenFriends: Set(hidden.map(\.friendID)),
                     includeFriends: !locked && conversationID == nil)
    }

    private struct Cursor {
        var friends: Bool
        var offset = 0
        var finished = false
    }

    /// Neither loaded models nor full decrypted bodies are retained between pages.
    private func readPage(_ scope: Scope, cursor: inout Cursor,
                          visit: (String, UUID, String, Message?) throws -> Void) throws {
        let metadata = PrivateMetadataStore(context: context, encryption: encryption)
        if cursor.friends {
            let ownerID = scope.ownerID
            var fetch = FetchDescriptor<Friend>(predicate: #Predicate { $0.ownerID == ownerID },
                                                sortBy: [SortDescriptor(\.id)])
            fetch.fetchLimit = Self.batchSize
            fetch.fetchOffset = cursor.offset
            let friends = try context.fetch(fetch)
            for friend in friends where !scope.hiddenFriends.contains(friend.id) {
                let profile = try metadata.profile(for: friend)
                try visit("\(friend.userID) \(profile.nickname) \(profile.remark)", friend.id, "friend", nil)
            }
            cursor.friends = friends.count == Self.batchSize
            cursor.offset = cursor.friends ? cursor.offset + friends.count : 0
            return
        }

        let chats = scope.chats
        guard !chats.isEmpty else { cursor.finished = true; return }
        var fetch = FetchDescriptor<Message>(predicate: #Predicate {
            chats.contains($0.conversationID) && !$0.deletedLocally
        }, sortBy: [SortDescriptor(\.timestamp, order: .reverse), SortDescriptor(\.id)])
        fetch.fetchLimit = Self.batchSize
        fetch.fetchOffset = cursor.offset
        let page = try context.fetch(fetch)
        cursor.offset += page.count
        cursor.finished = page.count < Self.batchSize
        let messages = page.filter(\.isContentAvailable)
        let attachmentMessageIDs = messages.filter { $0.type != .text }.map(\.id)
        var names: [UUID: [Attachment]] = [:]
        if !attachmentMessageIDs.isEmpty {
            let items = try context.fetch(FetchDescriptor<Attachment>(predicate: #Predicate {
                attachmentMessageIDs.contains($0.messageID)
            }))
            names = Dictionary(grouping: items, by: \.messageID)
        }
        let store = MessageStore(context: context, encryption: encryption, sessions: sessions)
        for message in messages {
            if message.type == .text || (message.type == .file && names[message.id] == nil) {
                try visit(try store.displayContent(for: message), message.id, "message", message)
            }
            for attachment in names[message.id] ?? [] {
                try visit(try metadata.attachmentMetadata(for: attachment).name, attachment.id, "file", message)
            }
        }
    }

    func searchCurrent(_ rawQuery: String, for user: User, conversationID: UUID?,
                       checkAccess: () throws -> Void) async throws -> [LocalSearchResult] {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        try checkAccess()
        let scope = try scope(for: user.id, conversationID: conversationID, locked: false)
        var cursor = Cursor(friends: scope.includeFriends)
        var results: [LocalSearchResult] = []
        while !cursor.finished && results.count < Self.resultLimit {
            await Task.yield()
            try Task.checkCancellation()
            try checkAccess()
            try readPage(scope, cursor: &cursor) { text, sourceID, kind, message in
                guard results.count < Self.resultLimit,
                      let match = text.range(of: query, options: [.caseInsensitive], locale: .current) else { return }
                let start = text.index(match.lowerBound, offsetBy: -40, limitedBy: text.startIndex) ?? text.startIndex
                let preview = (start == text.startIndex ? "" : "…") + String(text[start...].prefix(160))
                results.append(LocalSearchResult(id: UUID(), sourceID: sourceID, kind: kind, preview: preview,
                                                 conversationID: message?.conversationID, expiresAt: message?.expiresAt,
                                                 messageID: message?.id))
            }
        }
        return results
    }

    func rebuild(for user: User, lockAllChats: Bool = false) throws {
        let ownerID = user.id
        let scope = try scope(for: ownerID, conversationID: nil, locked: lockAllChats)
        var cursor = Cursor(friends: scope.includeFriends)
        var entries: [SearchIndexEntry] = []
        while !cursor.finished {
            try readPage(scope, cursor: &cursor) { text, sourceID, kind, _ in
                guard !text.isEmpty else { return }
                let binding = Data("luma-index-v1|\(ownerID.uuidString)|\(sourceID.uuidString)|\(kind)".utf8)
                let bytes = try encryption.encrypt(Data(text.utf8), authenticatedData: binding).bytes
                entries.append(SearchIndexEntry(ownerID: ownerID, sourceID: sourceID, kind: kind, encryptedText: bytes))
            }
        }
        for item in try context.fetch(FetchDescriptor<SearchIndexEntry>(predicate: #Predicate { $0.ownerID == ownerID })) {
            context.delete(item)
        }
        for item in entries { context.insert(item) }
        try context.save()
    }

    func search(_ rawQuery: String, for user: User) throws -> [LocalSearchResult] {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).localizedLowercase
        guard !query.isEmpty else { return [] }
        let ownerID = user.id
        let scope = try scope(for: ownerID, conversationID: nil, locked: false)
        let entries = try context.fetch(FetchDescriptor<SearchIndexEntry>(predicate: #Predicate { $0.ownerID == ownerID }))
        let chats = scope.chats
        let messages = try context.fetch(FetchDescriptor<Message>(predicate: #Predicate {
            chats.contains($0.conversationID) && !$0.deletedLocally
        })).filter(\.isContentAvailable).reduce(into: [UUID: Message]()) { $0[$1.id] = $1 }
        let files = messages.values.filter { $0.type != .text }.map(\.id)
        let attachments = try context.fetch(FetchDescriptor<Attachment>(predicate: #Predicate {
            files.contains($0.messageID)
        })).reduce(into: [UUID: Attachment]()) { $0[$1.id] = $1 }
        let friendIDs = Set(try context.fetch(FetchDescriptor<Friend>(
            predicate: #Predicate { $0.ownerID == ownerID })).map(\.id))
        return try entries.compactMap { entry in
            let conversationID: UUID?
            switch entry.kind {
            case "friend":
                guard friendIDs.contains(entry.sourceID), !scope.hiddenFriends.contains(entry.sourceID) else { return nil }
                conversationID = nil
            case "message":
                guard let message = messages[entry.sourceID] else { return nil }
                conversationID = message.conversationID
            case "file":
                guard let attachment = attachments[entry.sourceID],
                      let message = messages[attachment.messageID] else { return nil }
                conversationID = message.conversationID
            default: return nil
            }
            let binding = Data("luma-index-v1|\(user.id.uuidString)|\(entry.sourceID.uuidString)|\(entry.kind)".utf8)
            let data = try encryption.decrypt(EncryptedData(bytes: entry.encryptedText), authenticatedData: binding)
            guard let text = String(data: data, encoding: .utf8) else { throw EncryptionError.invalidText }
            guard text.localizedLowercase.contains(query) else { return nil }
            return LocalSearchResult(id: entry.id, sourceID: entry.sourceID, kind: entry.kind, preview: text, conversationID: conversationID)
        }
    }
}
