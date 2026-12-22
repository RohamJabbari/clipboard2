import Foundation

// Sign in with Origin (docs/features/origin-identity.md, PROTOCOL.md → Sign in with Origin): Origin
// says who someone is; the account key still comes from one of their devices (or is made here for a
// new account). Both apps share these types and steps; the web sign-in itself lives in each app.

/// `POST /v1/auth/origin`: an Origin access token and this device, asking to be let in.
/// `holdsAccountKey`: this device kept the account key (its session ended); it gets a session sealed
/// to the account's identity key instead of asking another device.
nonisolated struct OriginSignInRequest: Encodable, Sendable {
    var accessToken: String
    var device: DeviceInfo
    var window: SessionWindow
    var holdsAccountKey = false

    enum CodingKeys: String, CodingKey { case accessToken, device, windowMs, acknowledgement, holdsAccountKey }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(accessToken, forKey: .accessToken)
        if holdsAccountKey { try c.encode(true, forKey: .holdsAccountKey) }
        try c.encode(device, forKey: .device)
        // Present even for indefinitely (null), with the acknowledgement the user already typed.
        if let ms = window.milliseconds { try c.encode(ms, forKey: .windowMs) } else { try c.encodeNil(forKey: .windowMs) }
        if window == .indefinitely { try c.encode(SessionWindow.acknowledgement, forKey: .acknowledgement) }
    }
}

/// The server's answer: `pending` (a device request), `no_account`, or `signed_in` (the token sealed to
/// the account's identity key, for a device that kept the account key).
nonisolated struct OriginSignInReply: Codable, Sendable, Equatable {
    var status: String
    var username: String?
    var requestId: String?
    var secret: String?
    var expiresAt: Int64?
    var sessionId: String?
    var sealedToken: Data?
    var account: RemoteAccount?
}

/// What signing in with Origin led to.
nonisolated enum OriginSignInOutcome: Sendable, Equatable {
    /// The account's devices must approve this one: wait as for any device request.
    case pending(DeviceLoginTicket)
    /// No Clipboard2 account belongs to this Origin account yet; `username` is Origin's, as a suggestion.
    case noAccount(username: String)
    /// This device kept the account key; the new session is its own.
    case signedIn(RemoteSession)

    /// Reads a reply; a `signed_in` token is opened with the account's identity key (`identityPrivateKey`,
    /// which only a device holding the account key has).
    static func from(_ reply: OriginSignInReply, identityPrivateKey: Data?) throws -> Self {
        switch reply.status {
        case "pending":
            guard let id = reply.requestId, let secret = reply.secret, let expiresAt = reply.expiresAt else { throw SyncAPIError.invalidResponse }
            return .pending(DeviceLoginTicket(requestId: id, secret: secret, expiresAt: expiresAt))
        case "no_account":
            return .noAccount(username: reply.username ?? "")
        case "signed_in":
            guard let sessionId = reply.sessionId, let sealed = reply.sealedToken, let account = reply.account,
                  let identityPrivateKey else { throw SyncAPIError.invalidResponse }
            let token = try PasswordlessCrypto.unwrap(sealed, privateKey: identityPrivateKey,
                                                      info: PasswordlessCrypto.originSessionInfo(sessionId: sessionId),
                                                      aad: PasswordlessCrypto.originSessionAAD(uid: account.uid, sessionId: sessionId))
            guard let text = String(data: token, encoding: .utf8) else { throw SyncCryptoError.badEnvelope }
            return .signedIn(RemoteSession(token: text, expiresAt: reply.expiresAt, account: account))
        default:
            throw SyncAPIError.invalidResponse
        }
    }
}

nonisolated extension PasswordlessCrypto {
    static func originSessionInfo(sessionId: String) -> String { "c2/origin-session/v1/\(sessionId)" }
    static func originSessionAAD(uid: String, sessionId: String) -> String { "c2/origin-session/v1/\(uid)/\(sessionId)" }
}

/// One Origin sign-in for one Clipboard2 step. Once the step succeeds, `keep` stores it on this
/// device, which then approves the person's Origin sign-ins elsewhere (OriginApprovals); when the
/// step fails or is cancelled, `end` signs it out.
nonisolated struct OriginGrant: Sendable {
    var accessToken: String
    var end: @Sendable () async -> Void = {}
    var keep: @Sendable () async -> Void = {}
}

/// An Origin sign-in waiting for the person to create their Clipboard2 account.
nonisolated struct OriginSignup: Sendable {
    var grant: OriginGrant
    var username: String
    var accessToken: String { grant.accessToken }
}

/// A new passwordless account, every key made on this device (docs/features/passwordless.md → Sign up).
nonisolated struct NewPasswordlessAccount: Sendable {
    var accountKey: Data
    var devicePrivateKey: Data
    var personalSpaceKey: Data
    var request: PasswordlessSignupRequest

    /// What an invite code typed at sign-up is: a sign-up code or a group's invite code. nil: neither.
    static func invite(_ typed: String) -> (signupCode: String?, groupCode: Data?)? {
        if let code = SyncCrypto.Invite.parse(typed) { return (nil, code) }
        if let code = SyncCrypto.Invite.normalizeSignupCode(typed) { return (code, nil) }
        return nil
    }

    /// The account belongs to the Origin account of `originAccessToken`.
    static func make(username: String, signupCode: String?, groupCode: Data?, originAccessToken: String,
                     deviceName: String?, platform: String = SyncConfig.platform) throws -> Self {
        let uid = SyncCrypto.newID()
        let ak = SyncCrypto.randomBytes(32)
        let priv = SyncCrypto.newPrivateKey()
        let pub = try SyncCrypto.publicKey(of: priv)
        let devicePriv = SyncCrypto.newPrivateKey()
        let personalId = SyncCrypto.newID()
        let spaceKey = SyncCrypto.randomBytes(32)
        let request = PasswordlessSignupRequest(
            originAccessToken: originAccessToken,
            username: username,
            signupCode: signupCode,
            groupInviteId: groupCode.map(SyncCrypto.Invite.id),
            uid: uid,
            publicKey: pub,
            wrappedPrivateKey: try SyncCrypto.seal(priv, key: ak, aad: SyncCrypto.AAD.privateKey(uid: uid)),
            personalSpace: .init(id: personalId, wrappedKey: try SyncCrypto.wrapSpaceKey(
                spaceKey, spaceId: personalId, memberUid: uid, memberPublicKey: pub)),
            device: DeviceInfo(publicKey: try SyncCrypto.publicKey(of: devicePriv), name: deviceName, platform: platform))
        return NewPasswordlessAccount(accountKey: ak, devicePrivateKey: devicePriv, personalSpaceKey: spaceKey, request: request)
    }
}

// MARK: - Service

/// `POST /v1/account/origin`: the account, and this device's session (a device session now).
nonisolated struct OriginLink: Codable, Sendable, Equatable {
    var account: RemoteAccount
    var session: RemoteDevice
}

/// The other Clipboard2 account an Origin account already opens, as the server describes it.
nonisolated struct OriginOtherAccount: Codable, Sendable, Equatable {
    var uid: String
    var username: String?
    var items: Int
    var groups: Int
    var lastUsedAt: Int64?

    /// "“roham2”, 12 items, 1 group".
    var summary: String {
        var parts = ["“\(username ?? "unnamed")”", items == 1 ? "1 item" : "\(items) items"]
        if groups > 0 { parts.append(groups == 1 ? "1 group" : "\(groups) groups") }
        return parts.joined(separator: ", ")
    }
}

nonisolated struct OriginOtherAccountError: LocalizedError, Equatable {
    var other: OriginOtherAccount
    var errorDescription: String? { "That Origin account already has another Clipboard2 account: \(other.summary)." }
}

/// Linking waits for the person to say which of their two Clipboard2 accounts to keep.
nonisolated struct OriginLinkConflict: Sendable {
    var grant: OriginGrant
    var other: OriginOtherAccount
}

/// The Origin calls. Defaults answer like a server without them (`404`).
nonisolated protocol OriginService: Sendable {
    func originSignIn(_ body: OriginSignInRequest) async throws -> OriginSignInReply
    /// Links the signed-in account to the Origin account of `accessToken`. A password session (from
    /// before Origin) sends this device's new key and becomes a device session; the password is retired
    /// once no other device is signed in with it. Throws `OriginOtherAccountError` when the Origin
    /// account already opens another Clipboard2 account; `replaceUid` (from it) takes that one's place.
    func linkOrigin(accessToken: String, devicePublicKey: Data?, replaceUid: String?) async throws -> OriginLink
}

private func unsupported() -> SyncAPIError { .server(status: 404, code: "not_found", message: "", retryAfter: nil) }

extension SyncService {
    func originSignIn(_ body: OriginSignInRequest) async throws -> OriginSignInReply { throw unsupported() }
    func linkOrigin(accessToken: String, devicePublicKey: Data?, replaceUid: String?) async throws -> OriginLink { throw unsupported() }
}

extension SyncAPI {
    nonisolated private struct LinkBody: Codable { var accessToken: String; var devicePublicKey: Data?; var platform = SyncConfig.platform; var replaceUid: String? }

    func originSignIn(_ body: OriginSignInRequest) async throws -> OriginSignInReply {
        try await send("POST", "v1/auth/origin", body: body, as: OriginSignInReply.self, authenticated: false)
    }

    func linkOrigin(accessToken: String, devicePublicKey: Data?, replaceUid: String?) async throws -> OriginLink {
        try await send("POST", "v1/account/origin", body: LinkBody(accessToken: accessToken, devicePublicKey: devicePublicKey, replaceUid: replaceUid), as: OriginLink.self)
    }

}

/// Words the Origin UI shares.
nonisolated enum OriginText {
    /// What a failed Origin step means for the person.
    static func message(_ error: any Error) -> String {
        guard let api = error as? SyncAPIError else { return error.localizedDescription }
        switch api.code {
        case "invalid_token": return "Origin didn't confirm the sign-in. Try again."
        case "feature_disabled": return "This sync server doesn't offer Sign in with Origin yet."
        case "unavailable": return "Origin can't be reached right now. Try again in a moment."
        case "origin_conflict": return "This Clipboard2 account is already linked to another Origin account."
        case "origin_account_exists": return "Your Origin account already has a Clipboard2 account. Sign in instead."
        case "no_account": return "No Clipboard2 account belongs to this Origin account."
        case "origin_required": return "This needs Sign in with Origin."
        default: return error.localizedDescription
        }
    }
}
