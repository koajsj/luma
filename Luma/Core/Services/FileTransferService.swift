import Foundation
import SwiftData

enum FileTransferError: LocalizedError {
    case missing, cleanupPendingChanges
    var errorDescription: String? {
        switch self {
        case .missing: "本机加密附件不存在或已被清理"
        case .cleanupPendingChanges: "存在尚未保存的数据，附件清理将在稍后重试"
        }
    }
}

/// Local encrypted object store. The file name is an opaque attachment ID; metadata stays in SwiftData.
@MainActor
struct FileTransferService: FileProvider {
    let ownerID: UUID
    let encryption: EncryptionService
    var root: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("LumaAttachments", isDirectory: true)

    func upload(_ data: Data, attachmentID: UUID) throws {
        let directory = accountDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.complete])
        let sealed = try encryption.encrypt(data, authenticatedData: associatedData(attachmentID)).bytes
        try sealed.write(to: url(for: attachmentID), options: [.atomic, .completeFileProtection])
    }

    func download(attachmentID: UUID) throws -> Data {
        let url = url(for: attachmentID)
        guard FileManager.default.fileExists(atPath: url.path) else { throw FileTransferError.missing }
        return try encryption.decrypt(EncryptedData(bytes: Data(contentsOf: url)),
                                      authenticatedData: associatedData(attachmentID))
    }

    /// Only immutable values leave MainActor. Check the live model and authorization
    /// after encryption, immediately before the atomic local publication.
    func store(_ data: Data, attachmentID: UUID, pending: Bool = false,
               checkAccess: () throws -> Void, commitReference: () throws -> Void = {}) async throws {
        let aad = pending ? uploadBinding(attachmentID) : associatedData(attachmentID)
        let sealed = try await Self.seal(data, encryption: encryption, binding: aad)
        try Task.checkCancellation()
        try checkAccess()
        try FileManager.default.createDirectory(at: accountDirectory, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.complete])
        try sealed.write(to: pending ? uploadURL(for: attachmentID) : url(for: attachmentID),
                         options: [.atomic, .completeFileProtection])
        // A new reference must reach SwiftData before another MainActor task
        // can treat the just-published file as an orphan.
        try commitReference()
    }

    private nonisolated static func seal(_ data: Data, encryption: EncryptionService, binding: Data) async throws -> Data {
        try Task.checkCancellation()
        return try encryption.encrypt(data, authenticatedData: binding).bytes
    }

    func load(_ id: UUID, pending: Bool = false) async throws -> Data {
        let file = pending ? uploadURL(for: id) : url(for: id)
        let aad = pending ? uploadBinding(id) : associatedData(id)
        let limit = pending ? V4AttachmentCrypto.maxCiphertextSize : V4AttachmentCrypto.maxPlaintextSize
        return try await Self.open(file, limit: limit, encryption: encryption, binding: aad)
    }

    func pendingIfPresent(_ id: UUID) async throws -> Data? {
        do { return try await load(id, pending: true) }
        catch FileTransferError.missing { return nil }
    }

    private nonisolated static func open(_ url: URL, limit: Int, encryption: EncryptionService,
                                         binding: Data) async throws -> Data {
        // Local v1 wrapper: one format byte, a 12-byte nonce and a 16-byte tag.
        let bytes: Data
        do { bytes = try await AttachmentReader.read(url, limit: limit + 29) }
        catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile, POSIXError.ENOENT {
            throw FileTransferError.missing
        }
        try Task.checkCancellation()
        return try encryption.decrypt(EncryptedData(bytes: bytes), authenticatedData: binding)
    }

    func clearPendingUpload(attachmentID: UUID) throws {
        try Self.removeIfPresent(uploadURL(for: attachmentID))
    }

    /// Re-read current ownership on every cleanup, including resumed restores.
    func removeOrphans(in context: ModelContext) throws {
        // Pending model deletions are not evidence that the durable reference is gone.
        guard !context.hasChanges else { throw FileTransferError.cleanupPendingChanges }
        do { _ = try accountDirectory.resourceValues(forKeys: [.isDirectoryKey]) }
        catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile, POSIXError.ENOENT { return }
        let owner = ownerID
        let conversations = Set(try context.fetch(FetchDescriptor<Conversation>(
            predicate: #Predicate { $0.ownerID == owner })).map(\.id))
        let queued = Set(try context.fetch(FetchDescriptor<OutgoingMessageQueueItem>(
            predicate: #Predicate { $0.ownerID == owner })).map(\.messageID))
        var files = Set<UUID>(), uploads = Set<UUID>()
        var page = FetchDescriptor<Attachment>(sortBy: [SortDescriptor(\.id)])
        page.fetchLimit = 128
        var offset = 0
        while true {
            page.fetchOffset = offset
            let batch = try context.fetch(page)
            if batch.isEmpty { break }
            let ids = batch.map(\.messageID)
            let messages = try context.fetch(FetchDescriptor<Message>(predicate: #Predicate { ids.contains($0.id) }))
            let owned = Set(messages.filter { conversations.contains($0.conversationID) }.map(\.id))
            for file in batch where owned.contains(file.messageID) {
                files.insert(file.id)
                if queued.contains(file.messageID) { uploads.insert(file.id) }
            }
            offset += batch.count
        }
        try removeOrphans(validAttachmentIDs: files, pendingUploadIDs: uploads)
    }

    func removeOrphans(validAttachmentIDs: Set<UUID>, pendingUploadIDs: Set<UUID>) throws {
        let contents: [URL]
        do { contents = try FileManager.default.contentsOfDirectory(at: accountDirectory, includingPropertiesForKeys: nil) }
        catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile, POSIXError.ENOENT { return }
        for file in contents {
            let suffix = file.pathExtension
            guard suffix == "luma" || suffix == "upload",
                  let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { continue }
            if (suffix == "luma" && !validAttachmentIDs.contains(id)) ||
               (suffix == "upload" && !pendingUploadIDs.contains(id)) {
                try Self.removeIfPresent(file)
            }
        }
    }

    func delete(attachmentID: UUID) throws {
        try Self.removeIfPresent(url(for: attachmentID))
        try clearPendingUpload(attachmentID: attachmentID)
    }

    func purgeAccount() throws {
        try Self.purgeAccount(ownerID: ownerID, root: root)
    }

    static func purgeAccount(ownerID: UUID, root: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("LumaAttachments", isDirectory: true)) throws {
        let accountDirectory = root.appendingPathComponent(ownerID.uuidString, isDirectory: true)
        try removeIfPresent(accountDirectory)
    }

    private static func removeIfPresent(_ url: URL) throws {
        do { try FileManager.default.removeItem(at: url) }
        catch CocoaError.fileNoSuchFile, POSIXError.ENOENT { return }
    }

    private var accountDirectory: URL { root.appendingPathComponent(ownerID.uuidString, isDirectory: true) }
    private func url(for id: UUID) -> URL { accountDirectory.appendingPathComponent(id.uuidString + ".luma") }
    private func uploadURL(for id: UUID) -> URL { accountDirectory.appendingPathComponent(id.uuidString + ".upload") }
    private func associatedData(_ id: UUID) -> Data { Data("luma-attachment-file-v1|\(ownerID.uuidString)|\(id.uuidString)".utf8) }
    private func uploadBinding(_ id: UUID) -> Data { Data("luma-attachment-upload-v1|\(ownerID.uuidString)|\(id.uuidString)".utf8) }
}
