import Foundation
import SwiftData

/// Persists each authenticated remote event before advancing this device's cursor.
@MainActor
struct RemoteSyncCoordinator {
    let repository: RemoteMessageRepository
    private static var inFlightDevices = Set<UUID>()

    @discardableResult
    func sync(limit: Int = 100) async throws -> Int {
        guard try repository.security.currentUserID() == repository.user.userID else {
            throw MessageStoreError.locked
        }
        let deviceID = repository.registration.backendDeviceID
        guard !Self.inFlightDevices.contains(deviceID) else { return 0 }
        Self.inFlightDevices.insert(deviceID)
        defer { Self.inFlightDevices.remove(deviceID) }
        let context = repository.context
        let prekeys = PreKeyManager(context: context, keychain: KeychainManager())
        try prekeys.purgeUsedKeyMaterial(for: repository.user.id)
        let checkpoint: RemoteSyncCheckpoint
        let owner = repository.user.id
        if let existing = try context.fetch(FetchDescriptor<RemoteSyncCheckpoint>(predicate: #Predicate {
            $0.ownerID == owner && $0.backendDeviceID == deviceID
        })).first { checkpoint = existing }
        else {
            checkpoint = RemoteSyncCheckpoint(ownerID: repository.user.id,
                backendDeviceID: repository.registration.backendDeviceID)
            context.insert(checkpoint)
            try context.save()
        }
        try V4MessageSessionService(userID: repository.user.userID,
            localDeviceID: deviceID).recoverReceived(committedCursor: checkpoint.cursor)
        let provider = RemoteMessageSyncProvider(client: repository.client)
        // Never let a failed control upload block inbound revocation/confirmation events.
        if checkpoint.cursor > 0 { try await provider.acknowledge(checkpoint.cursor) }
        let page = try await provider.fetch(after: checkpoint.cursor, limit: limit)
        var applied = 0
        for event in page.events {
            try Task.checkCancellation()
            guard try repository.security.currentUserID() == repository.user.userID else {
                throw MessageStoreError.locked
            }
            guard checkpoint.cursor < Int64.max, event.deviceSeq == checkpoint.cursor + 1 else { throw DeviceSessionError.invalidEnvelope }
            do {
                if event.type == "device.revoked" {
                    guard let revoked = event.routing.revokedDeviceID else { throw DeviceSessionError.invalidEnvelope }
                    try repository.applyDeviceRevocation(revoked)
                } else if event.routing.encryptionVersion == 4 {
                    try await repository.applyV4(event)
                } else {
                    try repository.apply(event)
                }
                try context.save()
            } catch {
                context.rollback()
                throw error
            }
            if event.type == "message.created", event.routing.encryptionVersion == 4,
               let messageID = event.routing.messageID,
               try context.message(id: messageID)?.isMine == false {
                // A failed receipt leaves the event unacked; replay is safe after local persistence.
                _ = try await repository.client.request("POST", path: "/messages/delivered",
                    body: JSONEncoder().encode(["messageID": messageID.uuidString.lowercased()]))
            }
            try Task.checkCancellation()
            guard try repository.security.currentUserID() == repository.user.userID else {
                throw MessageStoreError.locked
            }
            checkpoint.cursor = event.deviceSeq
            do { try context.save() }
            catch { context.rollback(); throw error }
            if event.routing.encryptionVersion == 4 {
                try V4MessageSessionService(userID: repository.user.userID,
                    localDeviceID: deviceID).finishReceived(eventID: event.eventID)
            }
            // The one-time key can be removed only after both the message and cursor persist.
            try repository.finalizeOneTimePreKey(for: event)
            try prekeys.purgeUsedKeyMaterial(for: repository.user.id)
            try await provider.acknowledge(checkpoint.cursor)
            applied += 1
        }
        try await repository.drainSessionControls()
        return applied
    }
}
