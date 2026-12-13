import Foundation

/// Accepts only an already sealed payload. No plaintext Data entry point is exposed.
struct RemoteFileTransferService {
    let client: RemoteAPIClient
    let beforeTransmission: @MainActor () throws -> Void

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
        _ = try await client.request("POST", path: "/files/upload/complete",
                                     body: JSONEncoder().encode(["attachmentID": attachmentID.uuidString.lowercased()]),
                                     beforeTransmission: beforeTransmission)
    }

    func download(attachmentID: UUID) async throws -> EncryptedData {
        let id = attachmentID.uuidString.lowercased()
        struct Ticket: Decodable { let downloadPath: String }
        let ticket: Ticket = try await client.json(Ticket.self, path: "/files/\(id)/download",
                                                    beforeTransmission: beforeTransmission)
        guard ticket.downloadPath == "/v1/files/\(id)/content" else { throw RemoteError.invalidResponse }
        // The authenticated descriptor hash is checked once in V4AttachmentCrypto.decrypt.
        return try await client.downloadCiphertext(id: attachmentID, beforeTransmission: beforeTransmission)
    }

    func delete(attachmentID: UUID) async throws {
        _ = try await client.request("DELETE", path: "/files/\(attachmentID.uuidString.lowercased())",
                                     beforeTransmission: beforeTransmission)
    }
}

/// Bound reads even when a file provider reports a stale or unknown size.
enum AttachmentReader {
    static func read(_ url: URL, limit: Int = V4AttachmentCrypto.maxPlaintextSize) async throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var bytes = Data()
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
