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
    /// The server ended a session from before Origin (401): Continue with Origin before syncing.
    var expired = false
    /// This device's own P-256 key; nil only on a password session from before Origin.
    var deviceKey: Data? = nil
    /// When a passwordless sign-in ends (its window); nil for indefinitely and password sessions.
    var expiresAt: Date? = nil

    /// Signed in with Origin (or approved, or recovered): it ends at its window, and a 401 wipes it.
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
    case acknowledgementNeeded
    case invalidWindow
    case invalidInvite

    var errorDescription: String? {
        switch self {
        case .acknowledgementNeeded: "To stay signed in indefinitely, type the sentence exactly as shown."
        case .invalidWindow: "Pick how long this iPhone stays signed in."
        case .invalidInvite: "Enter the invite code you were sent: a sign-up code or a group's invite code."
        }
    }
}
