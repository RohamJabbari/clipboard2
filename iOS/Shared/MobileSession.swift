import Foundation

/// The signed-in account on this device: the session token and the unwrapped keys
/// (PROTOCOL.md → On the device). Kept in the shared Keychain group so the share extension can push.
nonisolated struct MobileSession: Codable, Equatable, Sendable {
    var uid: String
    var email: String
    var token: String
    var accountKey: Data
    var privateKey: Data
    var personalSpaceId: String
    var username: String?
    /// Space id → SHA-256 of the space key first seen for it. A server that later hands out a
    /// different key for the same space is refused (docs/sync/HARDENING-2026-10.md).
    var spaceKeyPins: [String: String] = [:]
    /// The server ended the session (401): sign in again before syncing.
    var expired = false
    /// This device's own P-256 key when it signed in without a password (approval or recovery).
    var deviceKey: Data? = nil
    /// When a passwordless sign-in ends (its window); nil for indefinitely and password sessions.
    var expiresAt: Date? = nil

    /// Signed in by approval or recovery: it ends at its window, and a 401 can't be fixed with a password.
    var isDeviceSession: Bool { deviceKey != nil }

    /// A passwordless sign-in whose window has ended: everything of the account leaves the device.
    func isOver(at now: Date) -> Bool { isDeviceSession && SessionExpiry.isExpired(expiresAt, now: now) }

    /// Opens the identity key of a fresh `Account` with its account key.
    static func make(_ remote: RemoteSession, accountKey ak: Data, deviceKey: Data? = nil,
                     previous: MobileSession? = nil) throws -> MobileSession {
        let account = remote.account
        // GCM authenticates: a wrong account key (a bad approval or recovery) fails here.
        let priv = try SyncCrypto.open(account.wrappedPrivateKey, key: ak, aad: SyncCrypto.AAD.privateKey(uid: account.uid))
        return MobileSession(uid: account.uid, email: account.email, token: remote.token, accountKey: ak, privateKey: priv,
                             personalSpaceId: account.personalSpaceId, username: account.username,
                             spaceKeyPins: previous?.uid == account.uid ? previous?.spaceKeyPins ?? [:] : [:],
                             deviceKey: deviceKey,
                             expiresAt: deviceKey == nil ? nil : remote.expiresAt.map(Date.init(syncMillis:)))
    }
}

nonisolated enum SessionKeychain {
    static let item = KeychainJSON<MobileSession>(service: "at.softmaze.Clippy.ios.sync", account: "session")

    static func load() -> MobileSession? { item.read() }
    static func save(_ session: MobileSession) { item.write(session) }
    static func clear() { item.delete() }
}

// MARK: - Signing in

nonisolated enum SignInError: LocalizedError, Equatable {
    case unsafePasswordSettings
    case passwordless
    case acknowledgementNeeded
    case invalidWindow

    var errorDescription: String? {
        switch self {
        case .unsafePasswordSettings: "The sync service asked for unsafe password settings. Sign-in was stopped."
        case .passwordless: "This account signs in without a password. Use “Ask My Other Device”."
        case .acknowledgementNeeded: "To stay signed in indefinitely, type the sentence exactly as shown."
        case .invalidWindow: "Pick how long this iPhone stays signed in."
        }
    }
}

/// Email and password (PROTOCOL.md → Password-derived keys): the password never leaves the device.
nonisolated struct PasswordSignIn: Sendable {
    let api: any SyncService

    static func normalize(email: String) -> String {
        email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    func signIn(email rawEmail: String, password: String, deviceName: String?) async throws -> MobileSession {
        let email = Self.normalize(email: rawEmail)
        let kdf = try await api.prelogin(email: email)
        guard kdf.alg == nil || kdf.alg == "pbkdf2-sha256", SyncConfig.kdfIterationRange.contains(kdf.iterations),
              kdf.salt.count >= 16
        else { throw SignInError.unsafePasswordSettings }
        let keys = try await SyncCrypto.derivePasswordKeys(password: password, salt: kdf.salt, iterations: kdf.iterations)
        let remote = try await api.login(email: email, authKey: keys.authKey, deviceName: deviceName)
        return try Self.unlock(remote, wrapKey: keys.wrapKey)
    }

    /// Opens the account key and identity key of a fresh `Account`.
    static func unlock(_ remote: RemoteSession, wrapKey: Data, previous: MobileSession? = nil) throws -> MobileSession {
        let account = remote.account
        // A passwordless account has no password-wrapped key: it signs in by approval from another device.
        guard let wrappedAccountKey = account.wrappedAccountKey else { throw SignInError.passwordless }
        let ak = try SyncCrypto.open(wrappedAccountKey, key: wrapKey, aad: SyncCrypto.AAD.accountKey(uid: account.uid))
        return try MobileSession.make(remote, accountKey: ak, previous: previous)
    }
}
