import Foundation
import SwiftData

struct RemoteDeviceInfo: Decodable, Identifiable {
    let id: UUID
    let deviceName: String
    let createdAt: String
    let lastActiveAt: String?
    let revokedAt: String?
}

@MainActor
struct OnlineConnectionViewModel {
    let user: User
    let context: ModelContext
    let security: SecurityManager
    private var store: RemoteSessionStore { RemoteSessionStore() }

    func localState() throws -> (RemoteRegistration?, Bool) {
        (try store.registration(for: user.userID), try store.tokens(for: user.userID) != nil)
    }

    func pendingRevocation() throws -> Bool { try store.revocationPending(for: user.userID) }

    func register(address: String) async throws -> RemoteRegistration {
        guard let url = URL(string: address) else { throw RemoteError.invalidURL }
        return try await RemoteAuthProvider(context: context).register(user: user, baseURL: url,
            nickname: security.userProfile(user, context: context).nickname)
    }

    func login() async throws {
        try await RemoteAuthProvider(context: context).login(userID: user.userID)
    }

    func signOut() async throws {
        try await RemoteAuthProvider(context: context).signOut(userID: user.userID)
    }

    func retryPendingRevocation() async throws {
        try await RemoteAuthProvider(context: context).revokePending(userID: user.userID)
    }

    func devices() async throws -> [RemoteDeviceInfo] {
        let generation = security.authorizationGeneration
        let data = try await client().request("GET", path: "/devices")
        try requireCurrentAccount()
        guard generation == security.authorizationGeneration else { throw MessageStoreError.locked }
        return try JSONDecoder().decode([RemoteDeviceInfo].self, from: data)
    }

    func revoke(deviceID: UUID) async throws {
        guard let registration = try store.registration(for: user.userID) else { throw RemoteError.unregistered }
        guard deviceID != registration.backendDeviceID else {
            throw RemoteError.server(409, "cannot_revoke_current_device")
        }
        let generation = security.authorizationGeneration
        let api = try client()
        _ = try await api.request("DELETE", path: "/devices/\(deviceID.uuidString.lowercased())",
            beforeTransmission: {
                try requireCurrentAccount()
                guard generation == security.authorizationGeneration else { throw MessageStoreError.locked }
            })
        try requireCurrentAccount()
        guard generation == security.authorizationGeneration else { throw MessageStoreError.locked }
        let repository = RemoteMessageRepository(context: context, user: user, security: security,
            client: api, registration: registration)
        try repository.applyDeviceRevocation(deviceID)
    }

    func profile() async throws -> RemoteProfile {
        try await RemoteAccountRepository(client: client()).profile()
    }

    func pushNickname() async throws -> RemoteProfile {
        try await RemoteAccountRepository(client: client()).updateProfile(nickname: security.userProfile(user, context: context).nickname)
    }

    func search(_ userID: String) async throws -> RemoteUserResult {
        try await RemoteAccountRepository(client: client()).search(userID: userID)
    }

    func requestFriend(_ userID: String) async throws {
        try await RemoteAccountRepository(client: client()).requestFriend(userID: userID)
        try requireCurrentAccount()
        let normalized = try LocalRepository.normalizedUserID(userID)
        if try context.fetch(FetchDescriptor<Friend>()).contains(where: {
            $0.ownerID == user.id && $0.userID == normalized
        }) == false {
            _ = try LocalRepository(context: context).addFriend(owner: user, userID: normalized,
                                                                nickname: normalized, encryption: try security.encryptionService())
        }
    }

    func pendingRequests() async throws -> [RemoteFriendRequest] {
        try await RemoteAccountRepository(client: client()).pendingRequests()
    }

    func decide(_ item: RemoteFriendRequest, accept: Bool) async throws {
        let repository = RemoteAccountRepository(client: try client())
        if accept {
            try await repository.accept(item.requestID)
            _ = try await syncConfirmedContacts()
        } else {
            try await repository.reject(item.requestID)
        }
    }

    func inspectSync() async throws -> Int {
        let registration = try store.registration(for: user.userID)
        let cursor = try context.fetch(FetchDescriptor<RemoteSyncCheckpoint>()).first(where: {
            $0.ownerID == user.id && $0.backendDeviceID == registration?.backendDeviceID
        })?.cursor ?? 0
        let page = try await RemoteMessageSyncProvider(client: client()).fetch(after: cursor, limit: 200)
        return page.events.count
    }

    func syncConfirmedContacts() async throws -> Int {
        let generation = security.authorizationGeneration
        guard let registration = try store.registration(for: user.userID) else { throw RemoteError.unregistered }
        let contacts = try await RemoteAccountRepository(client: client())
            .confirmedFriends(excluding: registration.backendUserID)
        try requireCurrentAccount()
        guard generation == security.authorizationGeneration else { throw MessageStoreError.locked }
        let ownerID = user.id
        let current = try context.fetch(FetchDescriptor<Friend>(predicate: #Predicate { $0.ownerID == ownerID }))
        let byID = Dictionary(grouping: current, by: \.userID)
        let byRemote = Dictionary(grouping: current, by: \.remoteUserID)
        guard contacts.allSatisfy({ contact in
            let matches = byID[contact.userID] ?? []
            return matches.count <= 1 && matches.first?.remoteUserID.map { $0 == contact.id } != false &&
                byRemote[contact.id]?.allSatisfy { $0.userID == contact.userID } != false
        }) else { throw RemoteError.invalidResponse }
        var added = 0
        do {
            let local = LocalRepository(context: context)
            for contact in contacts {
                if let existing = byID[contact.userID]?.first {
                    if existing.remoteUserID == nil { existing.remoteUserID = contact.id }
                } else {
                    let friend = try local.addFriend(owner: user, userID: contact.userID,
                        nickname: contact.nickname, encryption: security.encryptionService(), persist: false)
                    friend.remoteUserID = contact.id
                    added += 1
                }
            }
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
        return added
    }

    func presence(for userID: String) async throws -> PresenceSnapshot {
        try await RemotePresenceProvider(client: client()).snapshot(for: userID)
    }

    private func requireCurrentAccount() throws {
        try Task.checkCancellation()
        guard try security.currentUserID() == user.userID else { throw MessageStoreError.locked }
    }

    private func client() throws -> RemoteAPIClient {
        try requireCurrentAccount()
        guard let registration = try store.registration(for: user.userID) else { throw RemoteError.unregistered }
        return try RemoteAPIClient(baseURL: registration.baseURL, userID: user.userID)
    }
}
