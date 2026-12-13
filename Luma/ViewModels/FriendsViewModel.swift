import Foundation
import SwiftData

@MainActor
struct FriendsViewModel {
    let context: ModelContext

    func searchableUser(for rawID: String, among users: [User], excluding owner: User) -> User? {
        guard let id = try? LocalRepository.normalizedUserID(rawID) else { return nil }
        guard let hash = try? LocalRepository.userIDHMAC(id) else { return nil }
        return users.first { $0.userIDHMAC == hash && $0.searchable && $0.id != owner.id }
    }

    func addLocalContact(owner: User, userID: String, nickname: String, security: SecurityManager) throws {
        _ = try LocalRepository(context: context).addFriend(owner: owner, userID: userID, nickname: nickname,
                                                            encryption: try security.encryptionService())
    }

    func setMockOnline(_ online: Bool, for friend: Friend) throws {
        try PresenceService(context: context).setMockOnline(online, for: friend.id)
    }

    func removeRemoteFriendIfNeeded(_ friend: Friend, security: SecurityManager) async throws {
        let userID = try security.currentUserID()
        guard let owner = try LocalRepository(context: context).user(userID),
              owner.id == friend.ownerID else { throw MessageStoreError.locked }
        guard let remoteUserID = friend.remoteUserID else { return }
        guard let registration = try RemoteSessionStore().registration(for: userID) else { throw RemoteError.unregistered }
        let client = try RemoteAPIClient(baseURL: registration.baseURL, userID: userID)
        let repository = RemoteMessageRepository(context: context, user: owner, security: security,
                                                 client: client, registration: registration)
        let generation = security.authorizationGeneration
        func checkRemoval() throws {
            guard generation == security.authorizationGeneration else { throw MessageStoreError.locked }
            try repository.requireSettledPeer(friend, remoteID: remoteUserID)
        }
        do {
            try await RemoteAccountRepository(client: client).removeFriend(
                backendUserID: remoteUserID, beforeTransmission: checkRemoval)
        } catch RemoteError.server(404, "not_found") { /* Already removed remotely. */ }
        try checkRemoval()
    }
}
