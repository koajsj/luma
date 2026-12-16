import Foundation
import Observation
import SwiftData

extension Notification.Name {
    static let remoteLoginChanged = Notification.Name("Luma.remoteLoginChanged")
}

/// One foreground consumer for manual refresh, socket hints and queue retry deadlines.
/// A notification during a pass needs at most one follow-up cursor fetch.
@MainActor @Observable
final class RemoteSyncScheduler {
    private(set) var isSyncing = false
    private(set) var errorMessage: String?
    @ObservationIgnored private var wake: AsyncStream<Void>.Continuation?
    @ObservationIgnored private var generation = UUID()

    func requestSync() {
        if let wake { wake.yield(()) }
        else { errorMessage = RemoteError.authenticationExpired.localizedDescription }
    }

    func run(user: User, context: ModelContext, security: SecurityManager) async {
        guard !Task.isCancelled else { return }
        let id = UUID()
        generation = id
        isSyncing = false
        errorMessage = nil
        wake?.finish()
        wake = nil
        let store = RemoteSessionStore()
        let repository: RemoteMessageRepository
        do {
            guard try security.currentUserID() == user.userID else { return }
            if let cleanup = try store.deviceCleanup(for: user.userID) {
                let client = try RemoteAPIClient(baseURL: cleanup.registration.baseURL, userID: user.userID)
                let repository = RemoteMessageRepository(context: context, user: user, security: security,
                    client: client, registration: cleanup.registration)
                try repository.clearRevokedAccess()
                errorMessage = RemoteError.deviceRevoked.localizedDescription
                return
            }
            guard let registration = try store.registration(for: user.userID) else { return }
            guard try store.tokens(for: user.userID) != nil else {
                errorMessage = RemoteError.authenticationExpired.localizedDescription
                return
            }
            let client = try RemoteAPIClient(baseURL: registration.baseURL, userID: user.userID)
            repository = RemoteMessageRepository(context: context, user: user, security: security,
                client: client, registration: registration)
        } catch {
            errorMessage = LumaError.message(for: error)
            return
        }

        let (signals, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        wake = continuation
        let socket = WebSocketTransport(client: repository.client)
        async let _: Void = socket.listen { continuation.yield(()) }
        func schedule(after delay: Duration) -> Task<Void, Never> {
            Task {
                do { try await Task.sleep(for: delay) }
                catch { return }
                continuation.yield(())
            }
        }
        // A successful ping or connection failure wakes us immediately. Don't
        // issue another startup fetch unless the handshake is slow or stalled.
        var fallback = schedule(after: .milliseconds(500))
        defer {
            fallback.cancel()
            continuation.finish()
            if generation == id {
                wake = nil
                isSyncing = false
            }
        }
        let pageSize = 32
        var retryDelay = 5
        for await _ in signals {
            fallback.cancel()
            guard !Task.isCancelled, generation == id,
                  (try? security.currentUserID()) == user.userID else { return }
            isSyncing = true
            var failure: Error?
            var more = false
            // A pending send may hold a journal needed for receipt. Conversely an
            // outbound failure must not block authenticated inbound revocations.
            do { try await repository.retryOutgoing() }
            catch RemoteError.deviceRevoked { return }
            catch { failure = error }
            guard !Task.isCancelled, generation == id,
                  (try? security.currentUserID()) == user.userID else { return }
            do { more = try await repository.sync(limit: pageSize) == pageSize }
            catch { failure = error }
            guard !Task.isCancelled, generation == id else { return }
            isSyncing = false
            errorMessage = failure.map(LumaError.message(for:))
            let delay = more ? 1 : (failure == nil ? 60 : retryDelay)
            retryDelay = failure == nil ? 5 : min(120, retryDelay * 2)
            fallback = schedule(after: .seconds(delay))
            // Bound bursts independently of server-controlled hint frequency.
            do { try await Task.sleep(for: .seconds(1)) }
            catch { return }
        }
    }
}
