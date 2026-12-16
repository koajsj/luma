import CryptoKit
import Foundation
import SwiftData

/// Enrolment is explicit. Local password and PIN never leave the device.
@MainActor
struct RemoteAuthProvider {
    let context: ModelContext
    let store: RemoteSessionStore
    let signer: RemoteDeviceSigner
    let session: URLSession?
    private static var pendingRevocations: [String: Task<Void, Error>] = [:]

    init(context: ModelContext, store: RemoteSessionStore = RemoteSessionStore(),
         signer: RemoteDeviceSigner = RemoteDeviceSigner(), session: URLSession? = nil) {
        self.context = context
        self.store = store
        self.signer = signer
        self.session = session
    }

    func register(user: User, baseURL: URL, nickname: String) async throws -> RemoteRegistration {
        guard try store.deviceCleanup(for: user.userID) == nil else { throw RemoteError.deviceRevoked }
        guard try store.registration(for: user.userID) == nil else { throw RemoteError.server(409, "device_already_registered") }
        let userID = user.userID, ownerID = user.id
        let generation = try store.authenticationGeneration(for: userID)
        func checkEnrollment() throws {
            try Task.checkCancellation()
            guard try store.deviceCleanup(for: userID) == nil,
                  try store.authenticationGeneration(for: userID) == generation,
                  try store.registration(for: userID) == nil,
                  try context.fetch(FetchDescriptor<User>(predicate: #Predicate { $0.id == ownerID })).first === user else {
                throw RemoteError.authenticationExpired
            }
        }
        guard let device = try localDevice(for: user),
              let identity = user.identityPublicKey,
              let devicePublic = device.publicKey else { throw AsymmetricKeyError.missing }
        let client = try RemoteAPIClient(baseURL: baseURL, userID: user.userID,
                                         store: store, signer: signer, session: session)
        let challengeBody = try JSONEncoder().encode(["userID": user.userID])
        let challenge: RemoteChallenge = try await client.json(RemoteChallenge.self, method: "POST",
                                                               path: "/auth/register/challenge", body: challengeBody,
                                                               authenticated: false)
        try checkEnrollment()
        let prekeys = PreKeyManager(context: context, keychain: KeychainManager())
        let signed = try prekeys.signedKey(for: user)
        let authPublic = try signer.publicKey(for: user.userID)
        // The backend signs SHA-256(raw prekey bytes), while the existing local prekey
        // signature has a domain prefix. Publish a separate signature over raw bytes.
        let identityBytes = try KeychainManager().readRequired("identity-private.\(user.userID)")
        let identitySigner = try P256.Signing.PrivateKey(rawRepresentation: identityBytes)
        guard identitySigner.publicKey.x963Representation == identity else { throw AsymmetricKeyError.publicKeyMismatch }
        let signedPrekeySignature = try identitySigner.signature(for: signed.publicKey).derRepresentation
        let identityText = identity.base64URLEncodedString()
        let deviceText = devicePublic.base64URLEncodedString()
        let authText = authPublic.base64URLEncodedString()
        let prekeyText = signed.publicKey.base64URLEncodedString()
        let canonical = "luma.register.v1\n\(challenge.nonce)\n\(user.userID)\n\(identityText)\n\(deviceText)\n\(authText)\n\(prekeyText)"
        let body = try JSONEncoder().encode(RegisterRequest(challengeID: challenge.challengeID,
            nonce: challenge.nonce, userID: user.userID, nickname: nickname,
            identityPublicKey: identityText, devicePublicKey: deviceText, authPublicKey: authText,
            deviceName: device.deviceName ?? device.name, signedPreKey: prekeyText,
            signedPreKeySignature: signedPrekeySignature.base64URLEncodedString(),
            signedPreKeyVersion: 1, signature: try signer.sign(canonical, userID: user.userID)))
        let result: RegisterResponse = try await client.json(RegisterResponse.self, method: "POST",
                                                              path: "/auth/register", body: body, authenticated: false)
        let registration = RemoteRegistration(backendUserID: result.userID,
                                              backendDeviceID: result.deviceID, baseURL: baseURL)
        try checkEnrollment()
        try store.save(registration, for: user.userID)
        try await login(userID: user.userID)
        return registration
    }

    func login(userID: String) async throws {
        guard try store.deviceCleanup(for: userID) == nil else { throw RemoteError.deviceRevoked }
        let generation = try store.authenticationGeneration(for: userID)
        try await revokePending(userID: userID)
        try Task.checkCancellation()
        guard try store.authenticationGeneration(for: userID) == generation else { throw RemoteError.authenticationExpired }
        guard let registration = try store.registration(for: userID) else { throw RemoteError.unregistered }
        let client = try RemoteAPIClient(baseURL: registration.baseURL, userID: userID,
                                         store: store, signer: signer, session: session)
        let response = try await deviceToken(userID: userID, registration: registration, client: client)
        try Task.checkCancellation()
        guard try store.authenticationGeneration(for: userID) == generation,
              let current = try store.registration(for: userID),
              current.backendDeviceID == registration.backendDeviceID,
              current.backendUserID == registration.backendUserID, current.baseURL == registration.baseURL else {
            throw RemoteError.authenticationExpired
        }
        try store.save(response, for: userID)
        defer { NotificationCenter.default.post(name: .remoteLoginChanged, object: userID) }
        if let user = try context.fetch(FetchDescriptor<User>()).first(where: { $0.userID == userID }) {
            try await V4PreKeyService(context: context, user: user, registration: registration,
                client: client).ensurePublished()
        }
    }

    func signOut(userID: String) async throws {
        if try store.registration(for: userID) != nil {
            try store.markRevocationPending(for: userID)
        }
        try store.clearTokens(for: userID)
        try await revokePending(userID: userID)
    }

    func revokePending(userID: String) async throws {
        if let existing = Self.pendingRevocations[userID] {
            try await existing.value
            return
        }
        guard try store.revocationPending(for: userID) else { return }
        let task = Task { try await performPendingRevocation(userID: userID) }
        Self.pendingRevocations[userID] = task
        defer { Self.pendingRevocations.removeValue(forKey: userID) }
        try await task.value
    }

    private func performPendingRevocation(userID: String) async throws {
        guard let registration = try store.registration(for: userID) else { throw RemoteError.unregistered }
        let client = try RemoteAPIClient(baseURL: registration.baseURL, userID: userID,
                                         store: store, signer: signer, session: session)
        let generation = try store.authenticationGeneration(for: userID)
        let temporary = try await deviceToken(userID: userID, registration: registration, client: client)
        try await client.revoke(using: temporary.accessToken)
        guard try store.authenticationGeneration(for: userID) == generation else { throw RemoteError.authenticationExpired }
        try store.clearRevocationPending(for: userID)
    }

    private func deviceToken(userID: String, registration: RemoteRegistration,
                             client: RemoteAPIClient) async throws -> RemoteTokenResponse {
        let deviceID = registration.backendDeviceID.uuidString.lowercased()
        let challenge: RemoteChallenge = try await client.json(RemoteChallenge.self, method: "POST",
            path: "/auth/challenge", body: JSONEncoder().encode(["deviceID": deviceID]), authenticated: false)
        let signature = try signer.sign("luma.login.v1\n\(challenge.nonce)\n\(deviceID)", userID: userID)
        let body = try JSONEncoder().encode(LoginRequest(challengeID: challenge.challengeID,
                                                          nonce: challenge.nonce, deviceID: deviceID, signature: signature))
        return try await client.json(RemoteTokenResponse.self, method: "POST",
                                     path: "/auth/token", body: body, authenticated: false)
    }

    private func localDevice(for user: User) throws -> Device? {
        try context.fetch(FetchDescriptor<Device>()).first { $0.ownerID == user.id }
    }
}

private struct RegisterRequest: Encodable {
    let challengeID: UUID
    let nonce: String
    let userID: String
    let nickname: String
    let identityPublicKey: String
    let devicePublicKey: String
    let authPublicKey: String
    let deviceName: String
    let signedPreKey: String
    let signedPreKeySignature: String
    let signedPreKeyVersion: Int
    let signature: String
}

private struct RegisterResponse: Decodable {
    let userID: UUID
    let deviceID: UUID
}

private struct LoginRequest: Encodable {
    let challengeID: UUID
    let nonce: String
    let deviceID: String
    let signature: String
}
