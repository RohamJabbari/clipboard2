import Foundation
import os

/// Bytes received so far and bytes expected (-1 while unknown), as a download comes in.
typealias DownloadProgress = @Sendable (_ received: Int64, _ expected: Int64) -> Void

/// The one seam between sync and the network, so requests can be checked in tests.
nonisolated protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
    func send(_ request: URLRequest, progress: @escaping DownloadProgress) async throws -> (Data, HTTPURLResponse)
}

extension HTTPTransport {
    /// Transports without byte-level progress report once, at the end.
    func send(_ request: URLRequest, progress: @escaping DownloadProgress) async throws -> (Data, HTTPURLResponse) {
        let result = try await send(request)
        progress(Int64(result.0.count), Int64(result.0.count))
        return result
    }
}

nonisolated struct URLSessionTransport: HTTPTransport {
    var session: URLSession = .shared

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }

    func send(_ request: URLRequest, progress: @escaping DownloadProgress) async throws -> (Data, HTTPURLResponse) {
        let delegate = ProgressDelegate(progress: progress)
        defer { delegate.finish() }
        let (data, response) = try await session.data(for: request, delegate: delegate)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }

    /// Watches the task's byte counts; async `data(for:)` doesn't forward data callbacks.
    nonisolated private final class ProgressDelegate: NSObject, URLSessionTaskDelegate, Sendable {
        let progress: DownloadProgress
        private let observation = OSAllocatedUnfairLock<NSKeyValueObservation?>(initialState: nil)

        init(progress: @escaping DownloadProgress) { self.progress = progress }

        func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
            let progress = self.progress
            let watch = task.observe(\.countOfBytesReceived) { task, _ in
                progress(task.countOfBytesReceived, task.countOfBytesExpectedToReceive)
            }
            observation.withLock { $0 = watch }
        }

        func finish() {
            observation.withLock {
                $0?.invalidate()
                $0 = nil
            }
        }
    }
}

// MARK: - Wire types (docs/sync/PROTOCOL.md → API). Bytes are base64, times Unix milliseconds.

nonisolated struct KDFParams: Codable, Sendable, Equatable {
    var alg: String? = "pbkdf2-sha256"
    var salt: Data
    var iterations: Int
}

nonisolated struct RemoteAccount: Codable, Sendable, Equatable {
    var uid: String
    var email: String
    /// nil for passwordless accounts (PROTOCOL.md → Passwordless).
    var kdf: KDFParams?
    /// nil for passwordless accounts: devices get the account key from another device instead.
    var wrappedAccountKey: Data?
    var publicKey: Data
    var wrappedPrivateKey: Data
    var personalSpaceId: String
    /// nil for accounts made before usernames, and from servers that don't have them yet.
    var username: String?
    /// nil from servers before passwordless accounts.
    var emailVerified: Bool? = nil
    /// A verified account took this (unverified) address: the user should change it.
    var emailReleased: Bool? = nil
    var hasPassword: Bool? = nil
}

/// `POST /v1/auth/signup`: the verifier plus everything the account's keys need, all wrapped.
nonisolated struct SignupRequest: Codable, Sendable {
    nonisolated struct PersonalSpace: Codable, Sendable {
        var id: String
        var wrappedKey: Data
    }
    var email: String
    var authKey: Data
    var kdf: KDFParams
    var uid: String
    var wrappedAccountKey: Data
    var publicKey: Data
    var wrappedPrivateKey: Data
    var personalSpace: PersonalSpace
    var deviceName: String?
    var username: String?
    /// Sign-up is invite-only: a sign-up code, or the `inviteId` of an open group invite.
    var signupCode: String?
    var groupInviteId: String?
}

/// `POST /v1/signup-codes`: a fresh code, shown once.
nonisolated struct SignupCode: Codable, Sendable, Equatable {
    var id: String
    var code: String
    var expiresAt: Int64
}

/// `GET /v1/signup-codes`: an unused code (the code itself is never listed again).
nonisolated struct OpenSignupCode: Codable, Sendable, Equatable, Identifiable {
    var id: String
    var createdAt: Int64
    var expiresAt: Int64
}

/// `GET /v1/sessions`: one signed-in device of the account.
nonisolated struct RemoteDevice: Codable, Sendable, Equatable, Identifiable {
    var id: String
    var deviceName: String?
    var createdAt: Int64
    var lastUsedAt: Int64
    var current: Bool
    /// `password` or `device` (passwordless); nil from older servers.
    var kind: String? = nil
    var platform: String? = nil
    /// Device sessions: the window, nil for indefinitely.
    var windowMs: Int64? = nil
    /// nil for a device kept indefinitely (and from older servers).
    var expiresAt: Int64? = nil
    var country: String? = nil
    var city: String? = nil
}

/// `PUT /v1/account/password`.
nonisolated struct PasswordChange: Codable, Sendable {
    var authKey: Data
    var newAuthKey: Data
    var kdf: KDFParams
    var wrappedAccountKey: Data
}

nonisolated struct RemoteSession: Codable, Sendable, Equatable {
    var token: String
    var expiresAt: Int64?
    var account: RemoteAccount
}

nonisolated struct PendingInvite: Codable, Sendable, Equatable, Identifiable {
    var inviteId: String
    var createdAt: Int64
    var expiresAt: Int64
    var id: String { inviteId }
}

/// `GET /v1/invites/:inviteId`: what an invitee needs to open the group key and show its name.
/// A contact code (`kind` "direct") has no name; `ownerName` says whose code it is.
nonisolated struct InviteDetails: Codable, Sendable, Equatable {
    var spaceId: String
    var sealedKey: Data
    var encryptedName: Data?
    var memberCount: Int
    var expiresAt: Int64
    /// group | direct (absent on servers from before contacts: a group).
    var kind: String? = nil
    var ownerName: String? = nil

    var isContactCode: Bool { kind == "direct" }
}

/// `GET /v1/users/:username`: someone a contact request can be sent to.
nonisolated struct RemoteUser: Codable, Sendable, Equatable {
    var uid: String
    /// nil for someone without a username (only from `GET /v1/users/id/:uid`).
    var username: String?
    var name: String
    var publicKey: Data
}

/// A pending contact request. Incoming: `uid` and `name` are the requester's; outgoing: the recipient's.
nonisolated struct ContactRequest: Codable, Sendable, Equatable, Identifiable {
    var spaceId: String
    var uid: String
    var username: String?
    var name: String
    var createdAt: Int64
    var id: String { spaceId }
}

/// `GET /v1/contacts/requests`: pending only, newest first.
nonisolated struct ContactRequests: Codable, Sendable, Equatable {
    var incoming: [ContactRequest] = []
    var outgoing: [ContactRequest] = []
}

/// `GET /v1/contacts/invites`: an open contact code (the code itself is never listed again).
nonisolated struct ContactCode: Codable, Sendable, Equatable, Identifiable {
    var spaceId: String
    var inviteId: String
    var createdAt: Int64
    var expiresAt: Int64
    var id: String { inviteId }
}

/// `GET /v1/authenticators/:id/shares`: someone an authenticator you own is shared with.
nonisolated struct AuthenticatorShare: Codable, Sendable, Equatable, Identifiable {
    var uid: String
    var username: String?
    var name: String
    /// Unix ms: when the codes they have run out; nil for an empty share (no batch yet).
    var codesUntil: Int64?
    var createdAt: Int64
    var id: String { uid }
}

/// `GET /v1/shared-codes`: an authenticator shared with you, with the batch sealed to you.
nonisolated struct SharedCodesEntry: Codable, Sendable, Equatable {
    var spaceId: String
    var ownerUid: String
    var ownerName: String
    /// nil until the first batch.
    var codesUntil: Int64?
    /// nil (or empty) until the owner's devices send the first batch, e.g. right after a transfer.
    var sealedCodes: Data?
    var updatedAt: Int64
}

/// `GET /v1/heads` (PROTOCOL.md → Heads): a cheap look at whether a full sync would find anything.
nonisolated struct RemoteHeads: Codable, Sendable, Equatable {
    /// Space id → the newest seq the caller can see there.
    var heads: [String: Int64]
    /// Opaque revisions: the spaces list, shared codes and shares, contact requests and codes.
    var spaces: String
    var codes: String
    var contacts: String
    /// Device requests, recoveries and sessions (PROTOCOL.md → Heads); nil from older servers.
    var security: String? = nil
    /// All of the above in one value, for `heads(after:)`; nil from servers that can't wait.
    var rev: String? = nil

    /// Something a full sync fetches moved since `old` (contacts are reloaded on their own).
    func needsSync(since old: RemoteHeads?) -> Bool {
        guard let old else { return true }
        return heads != old.heads || spaces != old.spaces || codes != old.codes
    }
}

nonisolated struct RemoteSpace: Codable, Sendable, Equatable {
    var id: String
    var kind: String          // personal | group | direct | authenticator
    var role: String          // owner | member
    var ownerUid: String
    var wrappedKey: Data
    var encryptedName: Data?
    var memberCount: Int
    var createdAt: Int64
    /// Who is in the space, to show who copied an item (absent on servers without usernames).
    var members: [MemberName]?
    /// Your own access in a group (PROTOCOL.md → Member access). Absent on older servers: allowed.
    var canSend: Bool?
    var canSeeSecrets: Bool?

    var isPersonal: Bool { kind == "personal" }
    /// A contact: two people, no name.
    var isDirect: Bool { kind == "direct" }
}

/// A space member's display name: the username, or the part of the email before the @.
nonisolated struct MemberName: Codable, Sendable, Equatable {
    var uid: String
    var name: String
}

/// A group member as the server lists them. No email (servers from before October 2026 still
/// send one); `name` is the username or the email's part before the @.
nonisolated struct RemoteMember: Codable, Sendable, Equatable, Identifiable {
    var uid: String
    var email: String?
    var role: String
    var username: String?
    var name: String?
    /// The member's access; absent on older servers (allowed).
    var canSend: Bool?
    var canSeeSecrets: Bool?
    var id: String { uid }

    var sendAllowed: Bool { canSend ?? true }
    var secretsAllowed: Bool { canSeeSecrets ?? true }

    var displayName: String { username ?? name ?? email.map { String($0.prefix { $0 != "@" }) } ?? "Member" }
}

nonisolated struct RemoteItem: Codable, Sendable, Equatable {
    var id: String
    var category: String
    var seq: Int64
    var sortAt: Int64
    var updatedAt: Int64
    var deleted: String?      // nil | user | trimmed
    var ciphertext: Data?
    var blobIds: [String]
    var authorUid: String?
}

nonisolated struct ChangesPage: Codable, Sendable {
    var items: [RemoteItem]
    var nextSince: Int64
    var hasMore: Bool
    var resetRequired: Bool
}

nonisolated struct ItemUpload: Codable, Sendable, Equatable {
    var category: String
    var sortAt: Int64
    var updatedAt: Int64
    var ciphertext: Data
    var blobIds: [String]
}

nonisolated enum WriteOutcome: Sendable, Equatable {
    case saved(seq: Int64, trimmed: [String])
    /// 409: the server holds a newer version.
    case conflict(RemoteItem)
}

nonisolated struct BlobUploadTicket: Codable, Sendable, Equatable {
    var url: URL
    var method: String
    var headers: [String: String]
    var expiresAt: Int64?
}

nonisolated struct BlobDownloadTicket: Codable, Sendable, Equatable {
    var url: URL
    var expiresAt: Int64?
}

nonisolated enum SyncAPIError: LocalizedError, Equatable {
    /// `scope` says which quota a `quota_exceeded` hit: `user` (absent), `group` or `server`.
    case server(status: Int, code: String, message: String, retryAfter: Int?, scope: String? = nil)
    case network(String)
    case invalidResponse

    var code: String? {
        if case .server(_, let code, _, _, _) = self { return code }
        return nil
    }

    var status: Int? {
        if case .server(let status, _, _, _, _) = self { return status }
        return nil
    }

    var message: String? {
        if case .server(_, _, let message, _, _) = self { return message }
        return nil
    }

    var retryAfter: Int? {
        if case .server(_, _, _, let retryAfter, _) = self { return retryAfter }
        return nil
    }

    var scope: String? {
        if case .server(_, _, _, _, let scope) = self { return scope }
        return nil
    }

    var isRateLimited: Bool { status == 429 }

    var isNetwork: Bool {
        if case .network = self { return true }
        return false
    }

    /// Retrying the same item write won't help (too big, over quota, rejected, clock off, or
    /// someone else's item in a group). `forbidden` on a read means the space is gone instead.
    var isPermanentForItem: Bool {
        ["too_large", "quota_exceeded", "invalid", "clock_skew", "forbidden", "send_not_allowed"].contains(code ?? "")
    }

    var errorDescription: String? {
        switch self {
        case .network(let message): "Can't reach the sync service (\(message))."
        case .invalidResponse: "The sync service sent an unexpected response."
        case .server(let status, let code, let message, let retryAfter, let scope):
            switch code {
            case "quota_exceeded":
                switch scope {
                case "group": "This group's sync storage is full. Delete some of its items to make room."
                case "server": "The sync service is full right now. Try again later."
                default: message.isEmpty ? "Your sync storage is full." : message
                }
            case "rate_limited":
                retryAfter.map { "Too many requests. Try again in \(Self.waitText(seconds: $0))." }
                    ?? "Too many requests. Try again in a minute."
            case "invalid_credentials": "Wrong email or password."
            case "unauthenticated": "Your sync session ended. Enter your password again."
            case "clock_skew": "Your clock is off, so sync can't save changes. Turn on “Set time and date automatically” in System Settings → General → Date & Time."
            case "send_not_allowed": "You can't send to this group. Ask its owner to let you."
            case "forbidden": "Only the person who shared an item, or the group's owner, can change or delete it."
            case "invite_required": "Sign-up needs an invite code. Ask someone who uses Clipboard2 Sync for one."
            case "invite_invalid": "This invite code is unknown, already used or expired. Ask for a new one."
            case "too_many_codes": "You already have 10 open invite codes. Revoke one or wait until one is used."
            default: message.isEmpty ? "Sync failed (\(status) \(code))." : message
            }
        }
    }

    /// "1 second", "30 seconds", "1 minute", "3 minutes": a server's Retry-After, for people.
    static func waitText(seconds: Int) -> String {
        let seconds = max(1, seconds)
        if seconds < 60 { return seconds == 1 ? "1 second" : "\(seconds) seconds" }
        let minutes = (seconds + 59) / 60
        return minutes == 1 ? "1 minute" : "\(minutes) minutes"
    }
}

// MARK: - Service

/// Every server call sync makes. `SyncAPI` talks HTTP; tests use an in-memory server.
nonisolated protocol SyncService: PasswordlessService {
    // Auth (prelogin, signup and login need no session)
    func prelogin(email: String) async throws -> KDFParams
    func signup(_ body: SignupRequest) async throws -> RemoteSession
    func login(email: String, authKey: Data, deviceName: String?) async throws -> RemoteSession
    func logout() async throws
    func changePassword(_ body: PasswordChange) async throws
    /// Returns the username as stored. `username_taken` (409) when someone has it.
    func setUsername(_ username: String) async throws -> String
    func account() async throws -> RemoteAccount
    func deleteAccount(authKey: Data) async throws

    // Sign-up codes and devices
    func createSignupCode() async throws -> SignupCode
    func signupCodes() async throws -> [OpenSignupCode]
    func revokeSignupCode(id: String) async throws
    func sessions() async throws -> [RemoteDevice]
    /// Signs that device out. It may be this one.
    func revokeSession(id: String) async throws

    func spaces() async throws -> [RemoteSpace]
    /// `404` from a server without it (PROTOCOL.md → Heads).
    func heads() async throws -> RemoteHeads
    /// Heads once they differ from `rev`, held open by the server until something is written or
    /// its wait ends (PROTOCOL.md → Heads, `wait`). Only for a `rev` the server gave.
    func heads(after rev: String) async throws -> RemoteHeads
    /// Registers this session's APNs device token (PROTOCOL.md → Push), `environment` "production"
    /// or "sandbox", and the sources (`NotificationSource.pushName`) it wants no alerts from. True
    /// when the server sends pushes.
    func registerPushToken(_ token: String, environment: String, off: [String]) async throws -> Bool
    /// This session gets no more pushes.
    func removePushToken() async throws
    func createGroup(id: String, encryptedName: Data, wrappedKey: Data) async throws -> RemoteSpace
    func renameGroup(id: String, encryptedName: Data) async throws
    func deleteGroup(id: String) async throws
    func members(groupId: String) async throws -> [RemoteMember]
    func removeMember(groupId: String, uid: String) async throws
    /// Owner only: a member's Send and Secrets access (nil leaves it as it is).
    func setMemberAccess(groupId: String, uid: String, canSend: Bool?, canSeeSecrets: Bool?) async throws -> RemoteMember

    // Invites
    func createInvite(groupId: String, inviteId: String, sealedKey: Data) async throws
    func invites(groupId: String) async throws -> [PendingInvite]
    func revokeInvite(groupId: String, inviteId: String) async throws
    /// nil when the invite is unknown, used or expired.
    func invite(id: String) async throws -> InviteDetails?
    func acceptInvite(id: String, wrappedKey: Data) async throws -> RemoteSpace

    // Contacts (PROTOCOL.md → Contacts)
    /// `not_found` (404) when nobody has that username, `invalid` (400) for your own.
    func user(named username: String) async throws -> RemoteUser
    /// Creates direct space `spaceId` with SK wrapped to the caller and, held until accepted, to the recipient.
    func requestContact(username: String, spaceId: String, wrappedKey: Data, recipientWrappedKey: Data) async throws -> ContactRequest
    func contactRequests() async throws -> ContactRequests
    func acceptContactRequest(spaceId: String) async throws -> RemoteSpace
    /// Declines an incoming request or cancels an outgoing one (the space goes with it).
    func deleteContactRequest(spaceId: String) async throws
    func createContactCode(spaceId: String, wrappedKey: Data, inviteId: String, sealedKey: Data) async throws
    func contactCodes() async throws -> [ContactCode]
    func revokeContactCode(inviteId: String) async throws
    /// Ends the contact for both people: the space, its items and blobs are deleted.
    func deleteContact(spaceId: String) async throws

    // Authenticators (PROTOCOL.md → Authenticators)
    /// A contact's or group member's public key; `not_found` (404) for anyone else.
    func user(id uid: String) async throws -> RemoteUser
    func createAuthenticator(id: String, wrappedKey: Data) async throws -> RemoteSpace
    func deleteAuthenticator(id: String) async throws
    func authenticatorShares(id: String) async throws -> [AuthenticatorShare]
    /// Creates the share if needed and replaces that person's batch.
    func putAuthenticatorShare(id: String, uid: String, codesUntil: Int64, sealedCodes: Data) async throws
    /// The owner removes someone, or the recipient leaves.
    func deleteAuthenticatorShare(id: String, uid: String) async throws
    func sharedCodes() async throws -> [SharedCodesEntry]
    func transferAuthenticator(id: String, uid: String, wrappedKey: Data) async throws

    /// `full` while walking a space from 0 after a reset, so passing the purge horizon doesn't reset again.
    func changes(spaceId: String, since: Int64, limit: Int, full: Bool) async throws -> ChangesPage
    func putItem(spaceId: String, itemId: String, _ body: ItemUpload) async throws -> WriteOutcome
    func deleteItem(spaceId: String, itemId: String, updatedAt: Int64) async throws -> WriteOutcome

    func registerBlob(spaceId: String, blobId: String, size: Int) async throws -> BlobUploadTicket
    func uploadBlob(_ ticket: BlobUploadTicket, data: Data) async throws
    func downloadBlob(spaceId: String, blobId: String) async throws -> Data
    func downloadBlob(spaceId: String, blobId: String, progress: @escaping DownloadProgress) async throws -> Data

    /// Uploads a sealed share (docs/features/sharing.md → API); the key never goes with it.
    func createShare(kind: ShareKind, sealed: Data, expiresIn: Int64, oneTime: Bool) async throws -> CreatedShare
}

/// `POST /v1/shares`: the new share's id and when it stops working.
nonisolated struct CreatedShare: Codable, Sendable, Equatable {
    var id: String
    var expiresAt: Int64
}

extension SyncService {
    /// Services without share links (older servers answer the same).
    func createShare(kind: ShareKind, sealed: Data, expiresIn: Int64, oneTime: Bool) async throws -> CreatedShare {
        throw SyncAPIError.server(status: 404, code: "not_found", message: "", retryAfter: nil)
    }

    /// Services that don't know heads behave like an older server.
    func heads() async throws -> RemoteHeads {
        throw SyncAPIError.server(status: 404, code: "not_found", message: "", retryAfter: nil)
    }

    /// Services that can't wait answer at once.
    func heads(after rev: String) async throws -> RemoteHeads {
        try await heads()
    }

    /// Services without push.
    func registerPushToken(_ token: String, environment: String, off: [String]) async throws -> Bool { false }
    func removePushToken() async throws {}

    func downloadBlob(spaceId: String, blobId: String, progress: @escaping DownloadProgress) async throws -> Data {
        let data = try await downloadBlob(spaceId: spaceId, blobId: blobId)
        progress(Int64(data.count), Int64(data.count))
        return data
    }
}

/// HTTP client for clipboard2-api. `token` returns the session token (auth routes don't use it).
nonisolated struct SyncAPI: SyncService {
    let base: URL
    let transport: any HTTPTransport
    let token: @Sendable () async throws -> String

    private static let encoder = JSONEncoder()
    private static let decoder = JSONDecoder()

    nonisolated struct Empty: Codable {}
    nonisolated private struct SpacesBody: Codable { var spaces: [RemoteSpace] }
    nonisolated private struct MembersBody: Codable { var members: [RemoteMember] }
    nonisolated private struct AccessBody: Codable { var canSend: Bool?; var canSeeSecrets: Bool? }
    nonisolated private struct SavedBody: Codable { var seq: Int64; var trimmed: [String]? }
    nonisolated private struct ConflictBody: Codable { var current: RemoteItem }
    nonisolated private struct ErrorBody: Codable { var error: String?; var message: String?; var scope: String?; var retryAfter: Int? }
    nonisolated private struct GroupBody: Codable { var id: String; var encryptedName: Data; var wrappedKey: Data }
    nonisolated private struct RenameBody: Codable { var encryptedName: Data }
    nonisolated private struct EmailBody: Codable { var email: String }
    nonisolated private struct PreloginBody: Codable { var kdf: KDFParams }
    nonisolated private struct LoginBody: Codable { var email: String; var authKey: Data; var deviceName: String?; var platform: String? = SyncConfig.platform }
    nonisolated private struct AuthKeyBody: Codable { var authKey: Data }
    nonisolated private struct InviteBody: Codable { var inviteId: String; var sealedKey: Data }
    nonisolated private struct InvitesBody: Codable { var invites: [PendingInvite] }
    nonisolated private struct AcceptBody: Codable { var wrappedKey: Data }
    nonisolated private struct BlobBody: Codable { var id: String; var size: Int; var ifGenerationMatch = true }
    nonisolated private struct SignupCodesBody: Codable { var codes: [OpenSignupCode] }
    nonisolated private struct SessionsBody: Codable { var sessions: [RemoteDevice] }
    nonisolated private struct ContactRequestBody: Codable {
        var username: String; var spaceId: String; var wrappedKey: Data; var recipientWrappedKey: Data
    }
    nonisolated private struct ContactCodeBody: Codable { var spaceId: String; var wrappedKey: Data; var inviteId: String; var sealedKey: Data }
    nonisolated private struct ContactCodesBody: Codable { var invites: [ContactCode] }
    nonisolated private struct AuthenticatorBody: Codable { var id: String; var wrappedKey: Data }
    nonisolated private struct SharesBody: Codable { var shares: [AuthenticatorShare] }
    nonisolated private struct ShareBody: Codable { var codesUntil: Int64; var sealedCodes: Data }
    nonisolated private struct SharedCodesBody: Codable { var shared: [SharedCodesEntry] }
    nonisolated private struct TransferBody: Codable { var uid: String; var wrappedKey: Data }
    nonisolated private struct ShareTextBody: Codable { var kind = "text"; var ciphertext: Data; var expiresIn: Int64; var oneTime: Bool }

    // MARK: Auth and account

    func prelogin(email: String) async throws -> KDFParams {
        try await send("POST", "v1/auth/prelogin", body: EmailBody(email: email), as: PreloginBody.self, authenticated: false).kdf
    }

    func signup(_ body: SignupRequest) async throws -> RemoteSession {
        try await send("POST", "v1/auth/signup", body: body, as: RemoteSession.self, authenticated: false)
    }

    func login(email: String, authKey: Data, deviceName: String?) async throws -> RemoteSession {
        try await send("POST", "v1/auth/login", body: LoginBody(email: email, authKey: authKey, deviceName: deviceName),
                       as: RemoteSession.self, authenticated: false)
    }

    func logout() async throws {
        _ = try await send("POST", "v1/auth/logout", as: Empty.self)
    }

    func registerPushToken(_ token: String, environment: String, off: [String]) async throws -> Bool {
        struct Body: Codable { var token: String; var environment: String; var off: [String] }
        struct Answer: Codable { var enabled: Bool }
        return try await send("PUT", "v1/push-token", body: Body(token: token, environment: environment, off: off),
                              as: Answer.self).enabled
    }

    func removePushToken() async throws {
        _ = try await send("DELETE", "v1/push-token", as: Empty.self)
    }

    func changePassword(_ body: PasswordChange) async throws {
        _ = try await send("PUT", "v1/account/password", body: body, as: Empty.self)
    }

    func setUsername(_ username: String) async throws -> String {
        struct Body: Codable { var username: String }
        return try await send("PUT", "v1/account/username", body: Body(username: username), as: Body.self).username
    }

    func account() async throws -> RemoteAccount {
        try await send("GET", "v1/account", as: RemoteAccount.self)
    }

    func deleteAccount(authKey: Data) async throws {
        _ = try await send("DELETE", "v1/account", body: AuthKeyBody(authKey: authKey), as: Empty.self)
    }

    // MARK: Sign-up codes and devices

    func createSignupCode() async throws -> SignupCode {
        try await send("POST", "v1/signup-codes", body: Empty(), as: SignupCode.self)
    }

    func signupCodes() async throws -> [OpenSignupCode] {
        try await send("GET", "v1/signup-codes", as: SignupCodesBody.self).codes
    }

    func revokeSignupCode(id: String) async throws {
        _ = try await send("DELETE", "v1/signup-codes/\(Self.escaped(id))", as: Empty.self)
    }

    func sessions() async throws -> [RemoteDevice] {
        try await send("GET", "v1/sessions", as: SessionsBody.self).sessions
    }

    func revokeSession(id: String) async throws {
        _ = try await send("DELETE", "v1/sessions/\(Self.escaped(id))", as: Empty.self)
    }

    private static func escaped(_ id: String) -> String {
        id.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_"))) ?? id
    }

    // MARK: Spaces and groups

    /// Contacts and authenticators are listed only when asked for; older clients would show them
    /// as unnamed groups.
    func spaces() async throws -> [RemoteSpace] {
        try await send("GET", "v1/spaces", query: ["include": "direct,authenticator"], as: SpacesBody.self).spaces
    }

    func heads() async throws -> RemoteHeads {
        try await send("GET", "v1/heads", as: RemoteHeads.self)
    }

    func heads(after rev: String) async throws -> RemoteHeads {
        try await send("GET", "v1/heads", query: ["wait": String(SyncConfig.headsWaitSeconds), "rev": rev],
                       as: RemoteHeads.self)
    }

    func createGroup(id: String, encryptedName: Data, wrappedKey: Data) async throws -> RemoteSpace {
        try await send("POST", "v1/groups", body: GroupBody(id: id, encryptedName: encryptedName, wrappedKey: wrappedKey),
                       as: RemoteSpace.self)
    }

    func renameGroup(id: String, encryptedName: Data) async throws {
        _ = try await send("PATCH", "v1/groups/\(id)", body: RenameBody(encryptedName: encryptedName), as: Empty.self)
    }

    func deleteGroup(id: String) async throws {
        _ = try await send("DELETE", "v1/groups/\(id)", as: Empty.self)
    }

    func members(groupId: String) async throws -> [RemoteMember] {
        try await send("GET", "v1/groups/\(groupId)/members", as: MembersBody.self).members
    }

    func removeMember(groupId: String, uid: String) async throws {
        let escaped = uid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? uid
        _ = try await send("DELETE", "v1/groups/\(groupId)/members/\(escaped)", as: Empty.self)
    }

    func setMemberAccess(groupId: String, uid: String, canSend: Bool?, canSeeSecrets: Bool?) async throws -> RemoteMember {
        let escaped = uid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? uid
        return try await send("PATCH", "v1/groups/\(groupId)/members/\(escaped)",
                              body: AccessBody(canSend: canSend, canSeeSecrets: canSeeSecrets), as: RemoteMember.self)
    }

    // MARK: Invites

    func createInvite(groupId: String, inviteId: String, sealedKey: Data) async throws {
        _ = try await send("POST", "v1/groups/\(groupId)/invites", body: InviteBody(inviteId: inviteId, sealedKey: sealedKey),
                           as: Empty.self)
    }

    func invites(groupId: String) async throws -> [PendingInvite] {
        try await send("GET", "v1/groups/\(groupId)/invites", as: InvitesBody.self).invites
    }

    func revokeInvite(groupId: String, inviteId: String) async throws {
        _ = try await send("DELETE", "v1/groups/\(groupId)/invites/\(inviteId)", as: Empty.self)
    }

    func invite(id: String) async throws -> InviteDetails? {
        do {
            return try await send("GET", "v1/invites/\(id)", as: InviteDetails.self)
        } catch SyncAPIError.server(404, _, _, _, _) {
            return nil
        }
    }

    func acceptInvite(id: String, wrappedKey: Data) async throws -> RemoteSpace {
        try await send("POST", "v1/invites/\(id)/accept", body: AcceptBody(wrappedKey: wrappedKey), as: RemoteSpace.self)
    }

    // MARK: Contacts

    func user(named username: String) async throws -> RemoteUser {
        // `appending(path:)` percent-encodes whatever a username holds.
        try await send("GET", "v1/users/\(username)", as: RemoteUser.self)
    }

    func requestContact(username: String, spaceId: String, wrappedKey: Data, recipientWrappedKey: Data) async throws -> ContactRequest {
        try await send("POST", "v1/contacts/requests",
                       body: ContactRequestBody(username: username, spaceId: spaceId, wrappedKey: wrappedKey,
                                                recipientWrappedKey: recipientWrappedKey),
                       as: ContactRequest.self)
    }

    func contactRequests() async throws -> ContactRequests {
        try await send("GET", "v1/contacts/requests", as: ContactRequests.self)
    }

    func acceptContactRequest(spaceId: String) async throws -> RemoteSpace {
        try await send("POST", "v1/contacts/requests/\(spaceId)/accept", body: Empty(), as: RemoteSpace.self)
    }

    func deleteContactRequest(spaceId: String) async throws {
        _ = try await send("DELETE", "v1/contacts/requests/\(spaceId)", as: Empty.self)
    }

    func createContactCode(spaceId: String, wrappedKey: Data, inviteId: String, sealedKey: Data) async throws {
        _ = try await send("POST", "v1/contacts/invites",
                           body: ContactCodeBody(spaceId: spaceId, wrappedKey: wrappedKey, inviteId: inviteId, sealedKey: sealedKey),
                           as: Empty.self)
    }

    func contactCodes() async throws -> [ContactCode] {
        try await send("GET", "v1/contacts/invites", as: ContactCodesBody.self).invites
    }

    func revokeContactCode(inviteId: String) async throws {
        _ = try await send("DELETE", "v1/contacts/invites/\(inviteId)", as: Empty.self)
    }

    func deleteContact(spaceId: String) async throws {
        _ = try await send("DELETE", "v1/contacts/\(spaceId)", as: Empty.self)
    }

    // MARK: Authenticators

    func user(id uid: String) async throws -> RemoteUser {
        try await send("GET", "v1/users/id/\(Self.escaped(uid))", as: RemoteUser.self)
    }

    func createAuthenticator(id: String, wrappedKey: Data) async throws -> RemoteSpace {
        try await send("POST", "v1/authenticators", body: AuthenticatorBody(id: id, wrappedKey: wrappedKey), as: RemoteSpace.self)
    }

    func deleteAuthenticator(id: String) async throws {
        _ = try await send("DELETE", "v1/authenticators/\(Self.escaped(id))", as: Empty.self)
    }

    func authenticatorShares(id: String) async throws -> [AuthenticatorShare] {
        try await send("GET", "v1/authenticators/\(Self.escaped(id))/shares", as: SharesBody.self).shares
    }

    func putAuthenticatorShare(id: String, uid: String, codesUntil: Int64, sealedCodes: Data) async throws {
        _ = try await send("PUT", "v1/authenticators/\(Self.escaped(id))/shares/\(Self.escaped(uid))",
                           body: ShareBody(codesUntil: codesUntil, sealedCodes: sealedCodes), as: Empty.self)
    }

    func deleteAuthenticatorShare(id: String, uid: String) async throws {
        _ = try await send("DELETE", "v1/authenticators/\(Self.escaped(id))/shares/\(Self.escaped(uid))", as: Empty.self)
    }

    func sharedCodes() async throws -> [SharedCodesEntry] {
        try await send("GET", "v1/shared-codes", as: SharedCodesBody.self).shared
    }

    func transferAuthenticator(id: String, uid: String, wrappedKey: Data) async throws {
        _ = try await send("POST", "v1/authenticators/\(Self.escaped(id))/transfer",
                           body: TransferBody(uid: uid, wrappedKey: wrappedKey), as: Empty.self)
    }

    // MARK: Items

    func changes(spaceId: String, since: Int64, limit: Int, full: Bool) async throws -> ChangesPage {
        try await send("GET", "v1/spaces/\(spaceId)/changes", query: ["since": "\(since)", "limit": "\(limit)"].merging(full ? ["full": "1"] : [:]) { a, _ in a },
                       as: ChangesPage.self)
    }

    func putItem(spaceId: String, itemId: String, _ body: ItemUpload) async throws -> WriteOutcome {
        do {
            let saved = try await send("PUT", "v1/spaces/\(spaceId)/items/\(itemId)", body: body, as: SavedBody.self)
            return .saved(seq: saved.seq, trimmed: saved.trimmed ?? [])
        } catch let ConflictError.current(item) {
            return .conflict(item)
        }
    }

    func deleteItem(spaceId: String, itemId: String, updatedAt: Int64) async throws -> WriteOutcome {
        do {
            let saved = try await send("DELETE", "v1/spaces/\(spaceId)/items/\(itemId)",
                                       query: ["updatedAt": "\(updatedAt)"], as: SavedBody.self)
            return .saved(seq: saved.seq, trimmed: [])
        } catch let ConflictError.current(item) {
            return .conflict(item)
        }
    }

    // MARK: Blobs

    func registerBlob(spaceId: String, blobId: String, size: Int) async throws -> BlobUploadTicket {
        try await send("POST", "v1/spaces/\(spaceId)/blobs", body: BlobBody(id: blobId, size: size), as: BlobUploadTicket.self)
    }

    /// PUT to the signed GCS URL with exactly the headers the server returned.
    static let generationMatchHeader = "x-goog-if-generation-match"

    func uploadBlob(_ ticket: BlobUploadTicket, data: Data) async throws {
        var request = URLRequest(url: ticket.url)
        request.httpMethod = ticket.method
        for (name, value) in ticket.headers { request.setValue(value, forHTTPHeaderField: name) }
        // Registered with `ifGenerationMatch`: the signed URL requires this, so a blob is never overwritten.
        if request.value(forHTTPHeaderField: Self.generationMatchHeader) == nil {
            request.setValue("0", forHTTPHeaderField: Self.generationMatchHeader)
        }
        request.httpBody = data
        request.timeoutInterval = 120
        let (_, response) = try await perform(request)
        // 412: this blob id is already uploaded, which is all we wanted.
        guard (200..<300).contains(response.statusCode) || response.statusCode == 412 else {
            throw SyncAPIError.server(status: response.statusCode, code: "upload_failed", message: "Blob upload failed", retryAfter: nil)
        }
    }

    func downloadBlob(spaceId: String, blobId: String) async throws -> Data {
        try await downloadBlob(spaceId: spaceId, blobId: blobId) { _, _ in }
    }

    func downloadBlob(spaceId: String, blobId: String, progress: @escaping DownloadProgress) async throws -> Data {
        let ticket = try await send("GET", "v1/spaces/\(spaceId)/blobs/\(blobId)", as: BlobDownloadTicket.self)
        var request = URLRequest(url: ticket.url)
        request.timeoutInterval = 120
        let (data, response) = try await perform(request, progress: progress)
        guard (200..<300).contains(response.statusCode) else {
            throw SyncAPIError.server(status: response.statusCode, code: "download_failed", message: "Blob download failed", retryAfter: nil)
        }
        return data
    }

    // MARK: Share links

    func createShare(kind: ShareKind, sealed: Data, expiresIn: Int64, oneTime: Bool) async throws -> CreatedShare {
        switch kind {
        case .text:
            return try await send("POST", "v1/shares", body: ShareTextBody(ciphertext: sealed, expiresIn: expiresIn, oneTime: oneTime),
                                  as: CreatedShare.self)
        case .file:
            // The bytes as they are: base64 in JSON would add a third to an upload of up to 10 MB.
            var request = makeRequest("POST", "v1/shares/file", query: ["expiresIn": String(expiresIn), "oneTime": oneTime ? "1" : "0"],
                                      token: try await token())
            request.httpBody = sealed
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            request.timeoutInterval = 120
            return try await decoded(CreatedShare.self, from: try await perform(request))
        }
    }

    // MARK: Plumbing

    nonisolated private enum ConflictError: Error {
        case current(RemoteItem)
    }

    /// Builds an API request (public so tests can check paths, queries and bodies).
    func makeRequest(_ method: String, _ path: String, query: [String: String] = [:], body: Data? = nil,
                     token: String?) -> URLRequest {
        var components = URLComponents(url: base.appending(path: path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty {
            components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
            // `+` survives URLComponents unescaped and would read as a space on the server.
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        request.timeoutInterval = 60
        return request
    }

    func send<T: Decodable>(_ method: String, _ path: String, query: [String: String] = [:],
                                    as type: T.Type) async throws -> T {
        try await send(method, path, query: query, bodyData: nil, as: type, authenticated: true)
    }

    func send<B: Encodable, T: Decodable>(_ method: String, _ path: String, query: [String: String] = [:],
                                                  body: B, as type: T.Type, authenticated: Bool = true) async throws -> T {
        try await send(method, path, query: query, bodyData: try Self.encoder.encode(body), as: type,
                       authenticated: authenticated)
    }

    func send<T: Decodable>(_ method: String, _ path: String, query: [String: String],
                                    bodyData: Data?, as type: T.Type, authenticated: Bool) async throws -> T {
        let request = makeRequest(method, path, query: query, body: bodyData,
                                  token: authenticated ? try await token() : nil)
        return try decoded(type, from: try await perform(request))
    }

    /// The body of a response as `T`, or the server's error.
    private func decoded<T: Decodable>(_ type: T.Type, from result: (Data, HTTPURLResponse)) throws -> T {
        let (data, response) = result
        let status = response.statusCode
        if status == 409, let conflict = try? Self.decoder.decode(ConflictBody.self, from: data) {
            throw ConflictError.current(conflict.current)
        }
        guard (200..<300).contains(status) else {
            let body = try? Self.decoder.decode(ErrorBody.self, from: data)
            let retryAfter = response.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init) ?? body?.retryAfter
            throw SyncAPIError.server(status: status, code: body?.error ?? (status == 429 ? "rate_limited" : "http_\(status)"),
                                      message: body?.message ?? "", retryAfter: retryAfter, scope: body?.scope)
        }
        if status == 204 || data.isEmpty, let empty = Empty() as? T { return empty }
        do {
            return try Self.decoder.decode(T.self, from: data)
        } catch {
            throw SyncAPIError.invalidResponse
        }
    }

    private func perform(_ request: URLRequest, progress: DownloadProgress? = nil) async throws -> (Data, HTTPURLResponse) {
        do {
            if let progress { return try await transport.send(request, progress: progress) }
            return try await transport.send(request)
        } catch {
            throw SyncAPIError.network(error.localizedDescription)
        }
    }
}
