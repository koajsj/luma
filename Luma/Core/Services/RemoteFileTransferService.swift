import CryptoKit
import Foundation

/// Accepts only an already sealed payload. No plaintext Data entry point is exposed.
struct RemoteFileTransferService {
    let client: RemoteAPIClient
    let beforeTransmission: @MainActor () throws -> Void

    static func prepare(_ data: Data, descriptor: V4AttachmentDescriptor?,
                        expectedHash: Data? = nil) async throws -> (EncryptedData, Data) {
        try Task.checkCancellation()
        let encrypted: EncryptedData
        if let descriptor { encrypted = try V4AttachmentCrypto.encrypt(data, descriptor: descriptor) }
        else {
            guard expectedHash?.count == SHA256.byteCount else { throw V4AttachmentError.invalidDescriptor }
            encrypted = EncryptedData(bytes: data)
        }
        try Task.checkCancellation()
        let digest = Data(SHA256.hash(data: encrypted.bytes))
        if let expectedHash, digest != expectedHash { throw V4AttachmentError.invalidDescriptor }
        return (encrypted, digest)
    }

    func beginUpload(_ encrypted: EncryptedData, digest: Data) async throws -> UUID {
        let bytes = encrypted.bytes
        struct Init: Encodable { let ciphertextSize: Int; let ciphertextHash: String }
        struct Ticket: Decodable { let attachmentID: UUID; let uploadPath: String }
        let ticket: Ticket = try await client.json(Ticket.self, method: "POST", path: "/files/upload/init",
            body: JSONEncoder().encode(Init(ciphertextSize: bytes.count, ciphertextHash: digest.base64URLEncodedString())),
            beforeTransmission: beforeTransmission)
        guard ticket.uploadPath == "/v1/files/\(ticket.attachmentID.uuidString.lowercased())/upload" else {
            throw RemoteError.invalidResponse
        }
        return ticket.attachmentID
    }

    func finishUpload(_ encrypted: EncryptedData, attachmentID: UUID) async throws {
        _ = try await client.request("PUT", path: "/files/\(attachmentID.uuidString.lowercased())/upload",
                                     body: encrypted.bytes, contentType: "application/octet-stream",
                                     beforeTransmission: beforeTransmission)
        try await complete(attachmentID)
    }

    func complete(_ attachmentID: UUID) async throws {
        _ = try await client.request("POST", path: "/files/upload/complete",
                                     body: JSONEncoder().encode(["attachmentID": attachmentID.uuidString.lowercased()]),
                                     beforeTransmission: beforeTransmission)
    }

    func download(_ descriptor: V4AttachmentDescriptor) async throws -> Data {
        guard let attachmentID = descriptor.remoteObjectID else { throw V4AttachmentError.invalidDescriptor }
        let id = attachmentID.uuidString.lowercased()
        struct Ticket: Decodable { let downloadPath: String }
        let ticket: Ticket = try await client.json(Ticket.self, path: "/files/\(id)/download",
                                                    beforeTransmission: beforeTransmission)
        guard ticket.downloadPath == "/v1/files/\(id)/content" else { throw RemoteError.invalidResponse }
        // The authenticated descriptor hash is checked once in V4AttachmentCrypto.decrypt.
        let encrypted = try await client.downloadCiphertext(id: attachmentID, beforeTransmission: beforeTransmission)
        try await beforeTransmission()
        return try V4AttachmentCrypto.decrypt(encrypted, descriptor: descriptor)
    }

}

/// Bound reads even when a file provider reports a stale or unknown size.
enum AttachmentReader {
    static func read(_ url: URL, limit: Int = V4AttachmentCrypto.maxPlaintextSize) async throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var bytes = Data()
        if let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
            guard size >= 0, size <= limit else { throw V4AttachmentError.tooLarge }
            bytes.reserveCapacity(size)
        }
        while true {
            try Task.checkCancellation()
            let remaining = limit - bytes.count
            guard let chunk = try file.read(upToCount: min(256 * 1024, remaining + 1)),
                  !chunk.isEmpty else { return bytes }
            guard chunk.count <= remaining else { throw V4AttachmentError.tooLarge }
            bytes.append(chunk)
        }
    }
}
