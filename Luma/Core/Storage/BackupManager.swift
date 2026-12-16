import CommonCrypto
import CryptoKit
import Foundation
import Security
import SwiftData

enum BackupError: LocalizedError {
    case tooLarge, conflictingRecords, cleanupRequired
    case invalidFile, wrongAccount, invalidPassword, incompleteData, onlineHistoryCannotRestore, onlineHistoryCannotExport
    var errorDescription: String? {
        switch self {
        case .tooLarge: "加密备份超出 100 MB，无法安全导出或恢复"
        case .conflictingRecords: "备份与本机账号或已绑定的好友信息冲突，已停止恢复"
        case .cleanupRequired: "本机数据已替换，旧数据清理尚未完成。请重新解锁或选择“继续完成恢复清理”，不要重复导入。"
        case .invalidFile: "备份文件格式无效或已损坏"
        case .wrongAccount: "此备份属于另一个 UserID"
        case .invalidPassword: "备份密码错误或文件已损坏"
        case .incompleteData: "备份引用不完整，未恢复任何数据"
        case .onlineHistoryCannotRestore: "当前备份包含在线消息或仍有在线同步进度，无法安全恢复。请保留备份，并先在原设备完成在线数据核对。"
        case .onlineHistoryCannotExport: "当前账号包含在线消息或同步进度，暂不能导出可恢复备份。请保留原设备上的数据。"
        }
    }
}

/// Persisted in CleanupState.state without a new SwiftData schema dependency.
enum RecoveryState: String {
    case preparing, restoring, verifying, completed, failed
}

/// Portable, password-encrypted export. Keychain keys and password verifiers never enter the archive.
@MainActor
struct BackupManager {
    let context: ModelContext
    let encryption: EncryptionService
    var sessions: SessionManager? = nil

    private static var exportRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("LumaBackups", isDirectory: true)
    }

    private static func exportDirectory(for userID: String) throws -> URL {
        exportRoot.appendingPathComponent(try LocalRepository.normalizedUserID(userID), isDirectory: true)
    }

    static func temporaryExports(for userID: String) throws -> [URL] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: exportRoot.path) else { return [] }
        let directory = try exportDirectory(for: userID)
        var files = try fm.contentsOfDirectory(at: exportRoot, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("Luma-\(userID)-") && $0.pathExtension == "lumabackup" }
        if fm.fileExists(atPath: directory.path) {
            files += try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "lumabackup" }
        }
        return files
    }

    static func deleteTemporaryExports(for userID: String) throws {
        for file in try temporaryExports(for: userID) {
            try FileManager.default.removeItem(at: file)
        }
    }

    private struct Archive: Codable {
        var version: Int
        var userID: String
        var nickname: String
        var bio: String?
        var avatar: Data?
        var preferences: PrivacyPreferences
        var friends: [FriendRecord]
        var conversations: [ConversationRecord]
        var messages: [MessageRecord]
        var attachments: [AttachmentRecord]
        var reactions: [ReactionRecord]
    }
    private struct FriendRecord: Codable {
        var id: UUID; var userID: String; var nickname: String; var remark: String
        var avatar: Data?; var privacyRestricted: Bool
        var remoteUserID: UUID?; var identityFingerprint: String?
        var privateNote: String?
    }
    private struct ConversationRecord: Codable {
        var id: UUID; var friendID: UUID; var draft: String; var requiresUnlock: Bool
        var isPinned: Bool; var unreadCount: Int
        var remoteID: UUID?
        var requiresPrivacyShield: Bool?
    }
    private struct MessageRecord: Codable {
        var id: UUID; var conversationID: UUID; var type: MessageType; var text: String
        var senderID: String?; var timestamp: Date; var deleted: Bool; var deletedForEveryone: Bool
        var isMine: Bool; var replyToID: UUID?; var editedAt: Date?; var readAt: Date?
        var status: String?; var deliveredAt: Date?; var expiresAt: Date?
        var isFavorite: Bool; var forwardedFrom: String?
        var deletedAt: Date?; var deviceID: UUID?; var lastEventID: UUID?
        var transportEncryptionVersion: Int?; var remoteRevision: Int?
    }
    private struct AttachmentRecord: Codable { var id: UUID; var messageID: UUID; var type: MessageType; var metadata: AttachmentMetadata }
    private struct ReactionRecord: Codable { var id: UUID; var messageID: UUID; var emoji: String; var reactorID: String }
    private struct Envelope: Codable { var format: String; var rounds: UInt32; var salt: Data; var ciphertext: Data }

    // Never encode this intermediate value. Capture models synchronously so edits
    // cannot split a snapshot, then decrypt local v1 bodies on the export executor.
    private struct ExportSnapshot {
        let archive: Archive
        let bodies: [MessageTextSnapshot]
        let encryption: EncryptionService
    }

    func export(user: User, password: String) throws -> Data {
        try Self.seal(snapshot(user: user, password: password), password: password)
    }

    func exportFile(user: User, password: String, security: SecurityManager) async throws -> URL {
        let generation = security.authorizationGeneration
        let snapshot = try self.snapshot(user: user, password: password)
        let data = try await Self.encryptSnapshot(snapshot, password: password)
        try Task.checkCancellation()
        guard generation == security.authorizationGeneration, try security.currentUserID() == user.userID else { throw MessageStoreError.locked }
        let directory = try Self.exportDirectory(for: user.userID)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("Luma-\(UUID().uuidString).lumabackup")
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        return url
    }

    private nonisolated static func encryptSnapshot(_ archive: ExportSnapshot, password: String) async throws -> Data {
        try Task.checkCancellation()
        return try seal(archive, password: password)
    }

    private func snapshot(user: User, password: String) throws -> ExportSnapshot {
        guard password.count >= 8 else { throw BackupError.invalidPassword }
        let metadata = PrivateMetadataStore(context: context, encryption: encryption)
        let messageStore = MessageStore(context: context, encryption: encryption, sessions: sessions)
        let owner = user.id
        guard try context.fetchCount(FetchDescriptor<RemoteSyncCheckpoint>(predicate: #Predicate {
            $0.ownerID == owner && $0.cursor > 0
        })) == 0,
        try context.fetchCount(FetchDescriptor<OutgoingMessageQueueItem>(predicate: #Predicate { $0.ownerID == owner })) == 0,
        try context.fetchCount(FetchDescriptor<V4PendingEvent>(predicate: #Predicate { $0.ownerID == owner })) == 0,
        try !hasRetainedV4History(ownerID: owner) else { throw BackupError.onlineHistoryCannotExport }
        let friends = try context.fetch(FetchDescriptor<Friend>(predicate: #Predicate { $0.ownerID == owner }))
        let friendIDs = Set(friends.map(\.id))
        let conversations = try context.fetch(FetchDescriptor<Conversation>(predicate: #Predicate { $0.ownerID == owner }))
        guard conversations.allSatisfy({ friendIDs.contains($0.friendID) }) else { throw BackupError.incompleteData }
        let conversationIDs = conversations.map(\.id)
        let history = try context.fetch(FetchDescriptor<Message>(predicate: #Predicate {
            conversationIDs.contains($0.conversationID)
        }), batchSize: 128)
        var records: [MessageRecord] = []
        var bodies: [MessageTextSnapshot] = []
        var messageIDs = Set<UUID>()
        var remaining = Self.maximumBytes / 4 * 3
        for m in history {
            try Task.checkCancellation()
            // Include deleted/expired records in the online history gate.
            guard ![3, 4].contains(m.transportEncryptionVersion ?? 0) else { throw BackupError.onlineHistoryCannotExport }
            guard !m.hasExpired, !m.deleted || m.deletedForEveryone else { continue }
            if !m.deleted {
                // A lower bound before JSON encoding: remove v1 envelope overhead.
                remaining -= max(0, (m.ciphertext?.count ?? 0) - 29)
                guard remaining >= 0 else { throw BackupError.tooLarge }
                messageIDs.insert(m.id)
            }
            bodies.append(m.deleted ? .resolved("") : try messageStore.textSnapshot(for: m))
            records.append(MessageRecord(id: m.id, conversationID: m.conversationID, type: m.type, text: "",
                senderID: m.senderID, timestamp: m.timestamp, deleted: m.deleted, deletedForEveryone: m.deletedForEveryone,
                isMine: m.isMine, replyToID: m.replyToID, editedAt: m.editedAt, readAt: m.readAt, status: m.status,
                deliveredAt: m.deliveredAt, expiresAt: m.expiresAt, isFavorite: !m.deleted && m.isFavorite == true,
                forwardedFrom: m.deleted ? nil : m.forwardedFrom, deletedAt: m.deletedAt, deviceID: m.deviceID,
                lastEventID: m.lastEventID, transportEncryptionVersion: m.transportEncryptionVersion,
                remoteRevision: m.remoteRevision))
        }
        let attachments = try context.fetch(FetchDescriptor<Attachment>(), batchSize: 128).filter { messageIDs.contains($0.messageID) }
        let reactions = try context.fetch(FetchDescriptor<Reaction>(), batchSize: 128).filter { messageIDs.contains($0.messageID) }
        let userProfile = try metadata.profile(for: user)
        var preferences = try metadata.preferences(for: user)
        preferences.faceIDEnabled = false
        let archive = Archive(version: 1, userID: user.userID, nickname: userProfile.nickname, bio: userProfile.bio, avatar: userProfile.avatar,
                              preferences: preferences,
                              friends: try friends.map { friend in
                                  let profile = try metadata.profile(for: friend)
                                  return FriendRecord(id: friend.id, userID: friend.userID, nickname: profile.nickname,
                                                                      remark: profile.remark, avatar: profile.avatar,
                                                                      privacyRestricted: profile.privacyRestricted,
                                                                      remoteUserID: nil,
                                                                      identityFingerprint: nil,
                                                                      privateNote: profile.privateNote)
                              },
                              conversations: try conversations.map { ConversationRecord(id: $0.id, friendID: $0.friendID,
                                                                                         draft: try messageStore.draft(in: $0), requiresUnlock: $0.requiresUnlock ?? false,
                                                                                         isPinned: $0.isPinned ?? false, unreadCount: $0.unreadCount ?? 0,
                                                                                         remoteID: nil, requiresPrivacyShield: $0.requiresPrivacyShield) },
                              messages: records,
                              attachments: try attachments.map { AttachmentRecord(id: $0.id, messageID: $0.messageID, type: $0.type,
                                                                                   metadata: try metadata.attachmentMetadata(for: $0)) },
                              reactions: reactions.map { ReactionRecord(id: $0.id, messageID: $0.messageID, emoji: $0.emoji, reactorID: $0.reactorID) })
        return ExportSnapshot(archive: archive, bodies: bodies, encryption: encryption)
    }

    private nonisolated static func seal(_ snapshot: ExportSnapshot, password: String) throws -> Data {
        var archive = snapshot.archive
        for index in archive.messages.indices {
            try Task.checkCancellation()
            archive.messages[index].text = try snapshot.bodies[index].text(using: snapshot.encryption)
        }
        let plaintext = try JSONEncoder().encode(archive)
        // AES-GCM combined data adds a 12-byte nonce and 16-byte tag; JSON
        // encodes that data as base64. Reject before allocating both copies.
        let emptyEnvelope = try JSONEncoder().encode(Envelope(format: "luma-backup-v1", rounds: 310_000,
                                                               salt: Data(count: 16), ciphertext: Data()))
        let encodedCiphertextBytes = ((plaintext.count + 28 + 2) / 3) * 4
        guard emptyEnvelope.count + encodedCiphertextBytes <= maximumBytes else { throw BackupError.tooLarge }
        let salt = try randomSalt()
        let rounds: UInt32 = 310_000
        let key = try Self.backupKey(password: password, salt: salt, rounds: rounds)
        let sealed = try AES.GCM.seal(plaintext, using: key, authenticating: Data("luma-backup-v1".utf8))
        guard let combined = sealed.combined else { throw BackupError.invalidFile }
        let data = try JSONEncoder().encode(Envelope(format: "luma-backup-v1", rounds: rounds, salt: salt, ciphertext: combined))
        guard data.count <= Self.maximumBytes else { throw BackupError.tooLarge }
        return data
    }

    private nonisolated static let maximumBytes = 100_000_000

    struct Preview {
        let encryptedFile: Data
        let friends: Int
        let conversations: Int
        let messages: Int
    }

    // Only the authenticated ciphertext and counts survive the confirmation dialog.
    nonisolated static func preview(url: URL, password: String, userID: String) async throws -> Preview {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw BackupError.invalidFile
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var data = Data()
        while let chunk = try file.read(upToCount: 256 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            guard data.count + chunk.count <= maximumBytes else { throw BackupError.tooLarge }
            data.append(chunk)
        }
        let archive = try decode(data, password: password, userID: userID)
        let now = Date.now
        let visible = archive.messages.lazy.filter { !$0.deleted && ($0.expiresAt.map { $0 > now } ?? true) }
        return Preview(encryptedFile: data, friends: archive.friends.count,
                       conversations: archive.conversations.count, messages: visible.count)
    }

    private nonisolated static func decode(_ file: Data, password: String, userID: String) throws -> Archive {
        guard file.count <= maximumBytes,
              let envelope = try? JSONDecoder().decode(Envelope.self, from: file),
              envelope.format == "luma-backup-v1", envelope.rounds == 310_000,
              envelope.salt.count == 16 else { throw BackupError.invalidFile }
        let key = try Self.backupKey(password: password, salt: envelope.salt, rounds: envelope.rounds)
        let plain: Data
        do {
            let box = try AES.GCM.SealedBox(combined: envelope.ciphertext)
            plain = try AES.GCM.open(box, using: key, authenticating: Data("luma-backup-v1".utf8))
        } catch { throw BackupError.invalidPassword }
        guard let archive = try? JSONDecoder().decode(Archive.self, from: plain), archive.version == 1 else { throw BackupError.invalidFile }
        guard archive.userID == userID else { throw BackupError.wrongAccount }
        let friendIDs = Set(archive.friends.map(\.id)), conversationIDs = Set(archive.conversations.map(\.id))
        let messageIDs = Set(archive.messages.map(\.id))
        guard friendIDs.count == archive.friends.count, conversationIDs.count == archive.conversations.count,
              messageIDs.count == archive.messages.count,
              Set(archive.friends.map(\.userID)).count == archive.friends.count,
              Set(archive.attachments.map(\.id)).count == archive.attachments.count,
              Set(archive.reactions.map(\.id)).count == archive.reactions.count,
              archive.conversations.allSatisfy({ friendIDs.contains($0.friendID) }),
              archive.messages.allSatisfy({ conversationIDs.contains($0.conversationID) }),
              archive.attachments.allSatisfy({ messageIDs.contains($0.messageID) }),
              archive.reactions.allSatisfy({ messageIDs.contains($0.messageID) }) else { throw BackupError.incompleteData }

        guard archive.messages.allSatisfy({ ($0.transportEncryptionVersion ?? 0) < 3 }) else {
            throw BackupError.onlineHistoryCannotRestore
        }
        return archive
    }

    /// Re-authenticate on confirmation, then check current device state before any replacement.
    func restore(_ file: Data, password: String, into user: User, security: SecurityManager) async throws {
        let generation = security.authorizationGeneration
        let archive = try await Self.decodeForRestore(file, password: password, userID: user.userID)
        try Task.checkCancellation()
        guard generation == security.authorizationGeneration, try security.currentUserID() == user.userID else {
            throw MessageStoreError.locked
        }
        try applyRestore(archive, into: user)
    }

    func restore(_ file: Data, password: String, into user: User) throws {
        try applyRestore(Self.decode(file, password: password, userID: user.userID), into: user)
    }

    private func applyRestore(_ archive: Archive, into user: User) throws {
        try Self.resumeRestoreCleanup(for: user, context: context, encryption: encryption,
                                      keychain: sessions?.keychain ?? KeychainManager())
        // The archive contains no server cursor or consumed one-time private keys.
        // Replacing an online snapshot would silently skip events or make replay undecryptable.
        let allConversations = try context.fetch(FetchDescriptor<Conversation>())
        let currentConversations = allConversations.filter { $0.ownerID == user.id }
        let currentConversationIDs = Set(currentConversations.map(\.id))
        let allMessages = try context.fetch(FetchDescriptor<Message>())
        let hasOnlineMessages = allMessages.contains {
            currentConversationIDs.contains($0.conversationID) &&
            [3, 4].contains($0.transportEncryptionVersion ?? 0)
        }
        let hasSyncProgress = try context.fetch(FetchDescriptor<RemoteSyncCheckpoint>()).contains {
            $0.ownerID == user.id && $0.cursor > 0
        }
        let hasOutgoing = try context.fetch(FetchDescriptor<OutgoingMessageQueueItem>()).contains { $0.ownerID == user.id }
        let hasV4Events = try context.fetch(FetchDescriptor<V4PendingEvent>()).contains { $0.ownerID == user.id }
        let hasV4History = try hasRetainedV4History(ownerID: user.id)
        guard !hasOnlineMessages, !hasSyncProgress, !hasOutgoing, !hasV4Events, !hasV4History else {
            throw BackupError.onlineHistoryCannotRestore
        }

        try Self.validateKeyState(for: user, context: context,
                                  keychain: sessions?.keychain ?? KeychainManager())

        // SwiftData unique IDs can upsert existing rows. Never accept collisions across owners.
        let allFriends = try context.fetch(FetchDescriptor<Friend>())
        let oldFriends = allFriends.filter { $0.ownerID == user.id }
        let oldMessages = allMessages.filter { currentConversationIDs.contains($0.conversationID) }
        let oldMessageIDs = Set(oldMessages.map(\.id))
        let attachments = try context.fetch(FetchDescriptor<Attachment>())
        let reactions = try context.fetch(FetchDescriptor<Reaction>())
        let importedFriends = Dictionary(uniqueKeysWithValues: archive.friends.map { ($0.id, $0.userID) })
        let importedChats = Dictionary(uniqueKeysWithValues: archive.conversations.map { ($0.id, $0.friendID) })
        let importedMessages = Set(archive.messages.map(\.id))
        let importedAttachments = Set(archive.attachments.map(\.id))
        let importedReactions = Set(archive.reactions.map(\.id))
        guard archive.friends.allSatisfy({
            $0.userID != user.userID && (try? LocalRepository.normalizedUserID($0.userID)) == $0.userID
        }), allFriends.allSatisfy({ item in
            guard let id = importedFriends[item.id] else {
                return item.ownerID != user.id || (item.remoteUserID == nil && item.identityFingerprint == nil)
            }
            return item.ownerID == user.id && id == item.userID
        }), allConversations.allSatisfy({ item in
            guard let friend = importedChats[item.id] else { return item.ownerID != user.id || item.remoteID == nil }
            return item.ownerID == user.id && item.friendID == friend
        }), !allMessages.contains(where: { importedMessages.contains($0.id) && !oldMessageIDs.contains($0.id) }),
           !attachments.contains(where: { importedAttachments.contains($0.id) && !oldMessageIDs.contains($0.messageID) }),
           !reactions.contains(where: { importedReactions.contains($0.id) && !oldMessageIDs.contains($0.messageID) }),
           try !context.fetch(FetchDescriptor<MessageTombstone>()).contains(where: { importedMessages.contains($0.messageID) })
        else { throw BackupError.conflictingRecords }

        // A password-valid backup is not independent evidence of a peer's identity.
        let bindings = Dictionary(uniqueKeysWithValues: oldFriends.map {
            ($0.id, (remote: $0.remoteUserID, pin: $0.identityFingerprint,
                      pending: $0.pendingIdentityFingerprint, status: $0.sessionStatus))
        })
        let chats = Dictionary(uniqueKeysWithValues: currentConversations.map {
            ($0.id, (remote: $0.remoteID, locked: $0.requiresUnlock, shield: $0.requiresPrivacyShield))
        })
        var preferences = archive.preferences
        preferences.faceIDEnabled = try PrivateMetadataStore(context: context, encryption: encryption)
            .preferences(for: user).faceIDEnabled

        let marker = CleanupState(ownerID: user.id, userID: user.userID, operation: "backupRestore")
        marker.state = RecoveryState.preparing.rawValue
        let oldSessions = try context.fetch(FetchDescriptor<SessionKey>()).filter { $0.ownerID == user.id }
        let oldSessionIDs = Set(oldSessions.map(\.id))
        let oldChains = try context.fetch(FetchDescriptor<ChainState>()).filter { oldSessionIDs.contains($0.sessionID) }
        var obsoleteAccounts = oldChains.map { "chain.\($0.sessionID.uuidString).\($0.id.uuidString)" }
        for session in oldSessions {
            guard (1...1000).contains(session.keyVersion) else { throw SessionError.unsupportedVersion }
            for version in 1...session.keyVersion {
                obsoleteAccounts.append("session-key.\(session.ownerID?.uuidString ?? "legacy").\(session.id.uuidString).\(version)")
            }
        }
        marker.encryptedPayload = try encryption.encrypt(JSONEncoder().encode(obsoleteAccounts),
            authenticatedData: Self.cleanupBinding(marker)).bytes
        context.insert(marker)
        try context.save()
        marker.state = RecoveryState.restoring.rawValue
        try context.save()
        do {
            try context.transaction {
                let oldFriendIDs = Set(oldFriends.map(\.id))
                for item in attachments where oldMessageIDs.contains(item.messageID) { context.delete(item) }
                for item in reactions where oldMessageIDs.contains(item.messageID) { context.delete(item) }
                for item in try context.fetch(FetchDescriptor<UserPresence>()).filter({ oldFriendIDs.contains($0.friendID) }) { context.delete(item) }
                for item in try context.fetch(FetchDescriptor<SearchIndexEntry>()).filter({ $0.ownerID == user.id }) { context.delete(item) }
                for item in oldSessions { context.delete(item) }
                for item in oldChains { context.delete(item) }
                for item in try context.fetch(FetchDescriptor<OutgoingMessageQueueItem>()).filter({ $0.ownerID == user.id }) { context.delete(item) }
                for item in try context.fetch(FetchDescriptor<V4PendingEvent>()).filter({ $0.ownerID == user.id }) { context.delete(item) }
                for item in oldMessages { context.delete(item) }
                for item in currentConversations { context.delete(item) }
                for item in oldFriends { context.delete(item) }

                let metadata = PrivateMetadataStore(context: context, encryption: encryption)
                let messageStore = MessageStore(context: context, encryption: encryption)
                try metadata.saveProfile(UserPrivateProfile(nickname: archive.nickname, avatar: archive.avatar,
                                                            bio: archive.bio), for: user, persist: false)
                try metadata.save(preferences, for: user, persist: false)
                for record in archive.friends {
                    let friend = Friend(ownerID: user.id, userID: record.userID, nickname: record.nickname)
                    friend.id = record.id
                    if let binding = bindings[record.id] {
                        friend.remoteUserID = binding.remote
                        friend.identityFingerprint = binding.pin
                        friend.pendingIdentityFingerprint = binding.pending
                        friend.sessionStatus = binding.status
                    }
                    context.insert(friend)
                    try metadata.saveProfile(FriendPrivateProfile(nickname: record.nickname, avatar: record.avatar,
                                                                 remark: record.remark, privateNote: record.privateNote,
                                                                 privacyRestricted: record.privacyRestricted),
                                             for: friend, persist: false)
                    context.insert(UserPresence(friendID: friend.id))
                }
                for record in archive.conversations {
                    let conversation = Conversation(ownerID: user.id, friendID: record.friendID)
                    conversation.id = record.id
                    conversation.requiresUnlock = record.requiresUnlock || chats[record.id]?.locked == true
                    conversation.isPinned = record.isPinned; conversation.unreadCount = record.unreadCount
                    conversation.remoteID = chats[record.id]?.remote
                    conversation.requiresPrivacyShield = record.requiresPrivacyShield == true || chats[record.id]?.shield == true
                    context.insert(conversation)
                    try messageStore.saveDraft(record.draft, in: conversation, persist: false)
                }
                let restoreTime = Date.now
                var restoredContent = Set<UUID>()
                for record in archive.messages {
                    if let expiry = record.expiresAt, expiry <= restoreTime { continue }
                    if record.deleted && !record.deletedForEveryone { continue }
                    if !record.deleted { restoredContent.insert(record.id) }
                    let message = Message(conversationID: record.conversationID, type: record.type, isMine: record.isMine,
                                          senderID: record.senderID, timestamp: record.timestamp, replyToID: record.replyToID)
                    message.id = record.id; message.deleted = record.deleted; message.deletedForEveryone = record.deletedForEveryone
                    message.editedAt = record.editedAt; message.readAt = record.readAt
                    message.status = record.status
                    message.deliveredAt = record.deliveredAt; message.expiresAt = record.expiresAt
                    message.deletedAt = record.deletedAt; message.deviceID = record.deviceID; message.lastEventID = record.lastEventID
                    message.transportEncryptionVersion = record.transportEncryptionVersion
                    message.remoteRevision = record.remoteRevision
                    message.isFavorite = !record.deleted && record.isFavorite
                    message.forwardedFrom = record.deleted ? nil : record.forwardedFrom
                    message.ciphertext = try encryption.encrypt(record.deleted ? Data() : Data(record.text.utf8), authenticatedData: Data("luma-message-v1|\(message.id.uuidString)|\(message.conversationID.uuidString)".utf8)).bytes
                    context.insert(message)
                }
                for record in archive.attachments where restoredContent.contains(record.messageID) {
                    let item = Attachment(messageID: record.messageID, type: record.type, path: "")
                    item.id = record.id
                    // Backup contains metadata, not attachment bytes. Never restore a stale local path.
                    let metadata = AttachmentMetadata(name: record.metadata.name, encryptedPath: nil,
                                                      metadata: record.metadata.metadata)
                    item.encryptedMetadata = try encryption.encrypt(JSONEncoder().encode(metadata),
                                                                    authenticatedData: Data("luma-attachment-v1|\(item.id.uuidString)".utf8)).bytes
                    context.insert(item)
                }
                for record in archive.reactions where restoredContent.contains(record.messageID) {
                    let item = Reaction(messageID: record.messageID, emoji: record.emoji, reactorID: record.reactorID)
                    item.id = record.id; context.insert(item)
                }
                marker.dataCommitted = true
                marker.state = RecoveryState.verifying.rawValue
                try context.save()
            }
        } catch {
            context.rollback()
            marker.state = RecoveryState.failed.rawValue
            try? context.save()
            throw error
        }
        do { try Self.finishRestoreCleanup(marker, user: user, context: context, encryption: encryption,
                                           keychain: sessions?.keychain ?? KeychainManager()) }
        catch { marker.state = RecoveryState.failed.rawValue; try? context.save(); throw BackupError.cleanupRequired }
    }

    private nonisolated static func decodeForRestore(_ file: Data, password: String, userID: String) async throws -> Archive {
        try Task.checkCancellation()
        return try decode(file, password: password, userID: userID)
    }

    private func hasRetainedV4History(ownerID: UUID) throws -> Bool {
        try context.fetch(FetchDescriptor<MessageTombstone>()).contains { $0.ownerID == ownerID } ||
            context.fetch(FetchDescriptor<V4SessionMetadata>()).contains { $0.ownerID == ownerID }
    }

    static func resumeRestoreCleanup(for user: User, context: ModelContext, encryption: EncryptionService,
                                     keychain: KeychainManager = KeychainManager()) throws {
        for marker in try context.fetch(FetchDescriptor<CleanupState>()).filter({
            $0.ownerID == user.id && $0.operation == "backupRestore" && $0.state != "completed"
        }) {
            if marker.dataCommitted {
                do { try finishRestoreCleanup(marker, user: user, context: context, encryption: encryption, keychain: keychain) }
                catch { marker.state = RecoveryState.failed.rawValue; try? context.save(); throw BackupError.cleanupRequired }
            }
            else {
                // The data transaction never committed; the old account remains intact.
                context.delete(marker)
                try context.save()
            }
        }
    }

    private static func finishRestoreCleanup(_ marker: CleanupState, user: User, context: ModelContext,
                                             encryption: EncryptionService, keychain: KeychainManager) throws {
        guard marker.dataCommitted else { throw BackupError.incompleteData }
        marker.state = RecoveryState.verifying.rawValue
        try context.save()
        try validateKeyState(for: user, context: context, keychain: keychain)
        let conversationIDs = Set(try context.fetch(FetchDescriptor<Conversation>()).filter({
            $0.ownerID == user.id
        }).map(\.id))
        // Newly queued online attachments can exist after an interrupted cleanup.
        let messageIDs = Set(try context.fetch(FetchDescriptor<Message>()).filter({
            conversationIDs.contains($0.conversationID) && $0.transportEncryptionVersion == nil
        }).map(\.id))
        let metadata = PrivateMetadataStore(context: context, encryption: encryption)
        for item in try context.fetch(FetchDescriptor<Attachment>()).filter({ messageIDs.contains($0.messageID) }) {
            guard try metadata.attachmentMetadata(for: item).encryptedPath == nil else { throw BackupError.incompleteData }
        }
        guard let payload = marker.encryptedPayload else { throw BackupError.incompleteData }
        let plain = try encryption.decrypt(EncryptedData(bytes: payload), authenticatedData: cleanupBinding(marker))
        let accounts = try JSONDecoder().decode([String].self, from: plain)
        for account in accounts { try keychain.delete(account) }
        try FileTransferService(ownerID: marker.ownerID, encryption: encryption).removeOrphans(in: context)
        marker.state = RecoveryState.completed.rawValue
        marker.encryptedPayload = nil
        try context.save()
        context.delete(marker)
        try context.save()
    }

    private static func validateKeyState(for user: User, context: ModelContext,
                                         keychain: KeychainManager) throws {
        _ = try KeyManager(keychain: keychain).read(for: user.userID)
        guard let identity = user.identityPublicKey,
              try IdentityKeyManager(keychain: keychain).readPublicKey(for: user.userID) == identity,
              let device = try context.fetch(FetchDescriptor<Device>()).first(where: { $0.ownerID == user.id }),
              try DeviceKeyManager(keychain: keychain).readPublicKey(for: device.id) == device.publicKey else {
            throw BackupError.incompleteData
        }
    }

    private static func cleanupBinding(_ marker: CleanupState) -> Data {
        Data("luma-restore-cleanup-v1|\(marker.ownerID.uuidString)|\(marker.id.uuidString)".utf8)
    }

    private nonisolated static func randomSalt() throws -> Data {
        var salt = Data(count: 16)
        let status = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        guard status == errSecSuccess else { throw PasswordHashError.randomFailure }
        return salt
    }

    private nonisolated static func backupKey(password: String, salt: Data, rounds: UInt32) throws -> SymmetricKey {
        var bytes = Data(count: 32)
        let secret = Array(password.utf8CString)
        let status = bytes.withUnsafeMutableBytes { output in
            salt.withUnsafeBytes { input in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), secret, secret.count - 1,
                                     input.bindMemory(to: UInt8.self).baseAddress!, salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), rounds,
                                     output.bindMemory(to: UInt8.self).baseAddress!, 32)
            }
        }
        guard status == kCCSuccess else { throw PasswordHashError.derivationFailure }
        return SymmetricKey(data: bytes)
    }
}
