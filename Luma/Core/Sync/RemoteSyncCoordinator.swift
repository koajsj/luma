import Foundation
import SwiftData

/// Persists each authenticated remote event before advancing this device's cursor.
@MainActor
struct RemoteSyncCoordinator {
    let repository: RemoteMessageRepository
    private static var inFlightDevices = Set<UUID>()
    private static var pendingAttachmentCleanup = Set<UUID>()

    @discardableResult
    func sync(limit: Int = 100) async throws -> Int {
        guard try repository.security.currentUserID() == repository.user.userID else {
            throw MessageStoreError.locked
        }
        var generation = repository.security.authorizationGeneration
        let account = repository.user.userID
        func requireAuthorization() throws {
            try repository.client.requireCurrentSession()
            guard generation == repository.security.authorizationGeneration,
                  try repository.security.currentUserID() == account else { throw MessageStoreError.locked }
        }
        try requireAuthorization()
        let deviceID = repository.registration.backendDeviceID
        guard !Self.inFlightDevices.contains(deviceID) else { return 0 }
        Self.inFlightDevices.insert(deviceID)
        defer { Self.inFlightDevices.remove(deviceID) }
        let context = repository.context
        let prekeys = PreKeyManager(context: context, keychain: KeychainManager())
        try prekeys.purgeUsedKeyMaterial(for: repository.user.id)
        let checkpoint: RemoteSyncCheckpoint
        let owner = repository.user.id
        var cleanupFailure: Error?
        func retryAttachmentCleanup() {
            guard Self.pendingAttachmentCleanup.contains(owner) else { return }
            do {
                try requireAuthorization()
                try FileTransferService(ownerID: owner, encryption: repository.security.encryptionService())
                    .removeOrphans(in: context)
                Self.pendingAttachmentCleanup.remove(owner)
            } catch { cleanupFailure = error }
        }
        // A previous pass may have persisted a deletion even though its ACK
        // failed. Retry cleanup before network I/O. Foreground startup also
        // scans durable references if this process was terminated.
        retryAttachmentCleanup()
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
        try requireAuthorization()
        let page = try await provider.fetch(after: checkpoint.cursor, limit: limit)
        var applied = 0
        for event in page.events {
            try requireAuthorization()
            guard checkpoint.cursor < Int64.max, event.deviceSeq == checkpoint.cursor + 1 else { throw DeviceSessionError.invalidEnvelope }
            do {
                if event.type == "device.revoked" {
                    guard let revoked = event.routing.revokedDeviceID else { throw DeviceSessionError.invalidEnvelope }
                    try repository.applyDeviceRevocation(revoked)
                    // This synchronous operation deliberately invalidates old senders.
                    generation = repository.security.authorizationGeneration
                } else if event.routing.encryptionVersion == 4 {
                    try await repository.applyV4(event)
                    if event.type == "message.deleted" { Self.pendingAttachmentCleanup.insert(owner) }
                } else {
                    try repository.apply(event)
                }
                try requireAuthorization()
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
                    body: JSONEncoder().encode(["messageID": messageID.uuidString.lowercased()]),
                    beforeTransmission: requireAuthorization)
            }
            try requireAuthorization()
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
        try requireAuthorization()
        // Deletion and receive journals are already committed. A filesystem
        // failure must never cause a completed ratchet operation to be retried.
        if cleanupFailure == nil { retryAttachmentCleanup() }
        try await repository.drainSessionControls()
        if let cleanupFailure { throw cleanupFailure }
        return applied
    }
}
