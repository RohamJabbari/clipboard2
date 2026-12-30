import Testing
import Foundation
import CoreGraphics
import SwiftData
@testable import Clipboard2

// MARK: - Crypto vectors (docs/sync/test-vectors.json)

private enum Vectors {
    static let json: [String: Any] = {
        let url = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "docs/sync/test-vectors.json")
        let data = (try? Data(contentsOf: url)) ?? Data()
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }()

    static func section(_ name: String) -> [String: Any] { json[name] as? [String: Any] ?? [:] }
    static func list(_ name: String) -> [[String: Any]] { json[name] as? [[String: Any]] ?? [] }
}

private extension Dictionary where Key == String, Value == Any {
    func bytes(_ key: String) -> Data { Data(base64Encoded: self[key] as? String ?? "") ?? Data([0xFF]) }
    func string(_ key: String) -> String { self[key] as? String ?? "" }
    func int(_ key: String) -> Int { self[key] as? Int ?? 0 }
}

struct SyncCryptoVectorTests {
    @Test func vectorFileLoads() {
        #expect(!Vectors.list("pbkdf2").isEmpty)
        #expect(!Vectors.list("aead").isEmpty)
    }

    @Test func pbkdf2() throws {
        for v in Vectors.list("pbkdf2") {
            let kek = try SyncCrypto.kek(password: v.string("password"), salt: v.bytes("salt"), iterations: v.int("iterations"))
            #expect(kek == v.bytes("kek"), "password \(v.string("password"))")
        }
    }

    @Test func aeadSealAndOpen() throws {
        for v in Vectors.list("aead") {
            let sealed = try SyncCrypto.seal(v.bytes("plaintext"), key: v.bytes("key"), aad: v.string("aad"), nonce: v.bytes("nonce"))
            #expect(sealed == v.bytes("sealed"))
            #expect(try SyncCrypto.open(v.bytes("sealed"), key: v.bytes("key"), aad: v.string("aad")) == v.bytes("plaintext"))
        }
    }

    @Test func aeadRejectsTamperingWrongAADAndVersion() throws {
        let v = try #require(Vectors.list("aead").first)
        var tampered = v.bytes("sealed")
        tampered[tampered.count - 1] ^= 0x01
        #expect(throws: (any Error).self) { try SyncCrypto.open(tampered, key: v.bytes("key"), aad: v.string("aad")) }
        #expect(throws: (any Error).self) { try SyncCrypto.open(v.bytes("sealed"), key: v.bytes("key"), aad: "other") }
        var version = v.bytes("sealed")
        version[0] = 0x02
        #expect(throws: SyncCryptoError.badEnvelope) { try SyncCrypto.open(version, key: v.bytes("key"), aad: v.string("aad")) }
    }

    @Test func hkdf() {
        for v in Vectors.list("hkdf") {
            #expect(SyncCrypto.hkdf(v.bytes("ikm"), salt: v.bytes("salt"), info: v.string("info")) == v.bytes("okm"))
        }
    }

    @Test func ecdh() throws {
        let v = Vectors.section("ecdh")
        #expect(try SyncCrypto.publicKey(of: v.bytes("privA")) == v.bytes("pubA"))
        #expect(try SyncCrypto.publicKey(of: v.bytes("privB")) == v.bytes("pubB"))
        #expect(try SyncCrypto.ecdh(privateKey: v.bytes("privA"), publicKey: v.bytes("pubB")) == v.bytes("shared"))
        #expect(try SyncCrypto.ecdh(privateKey: v.bytes("privB"), publicKey: v.bytes("pubA")) == v.bytes("shared"))
    }

    @Test func passwordKeysAndAccountKeys() throws {
        let v = Vectors.section("account")
        let uid = v.string("uid")
        let keys = try SyncCrypto.passwordKeys(password: v.string("password"), salt: v.bytes("salt"), iterations: v.int("iterations"))
        #expect(keys.master == v.bytes("master"))
        #expect(keys.authKey == v.bytes("authKey"))
        #expect(keys.wrapKey == v.bytes("wrapKey"))
        let wrapKey = keys.wrapKey
        let wrappedAK = try SyncCrypto.seal(v.bytes("accountKey"), key: wrapKey, aad: SyncCrypto.AAD.accountKey(uid: uid), nonce: v.bytes("akNonce"))
        #expect(wrappedAK == v.bytes("wrappedAccountKey"))
        #expect(try SyncCrypto.open(v.bytes("wrappedAccountKey"), key: wrapKey, aad: SyncCrypto.AAD.accountKey(uid: uid)) == v.bytes("accountKey"))
        #expect(try SyncCrypto.publicKey(of: v.bytes("idPriv")) == v.bytes("idPub"))
        let wrappedPriv = try SyncCrypto.seal(v.bytes("idPriv"), key: v.bytes("accountKey"), aad: SyncCrypto.AAD.privateKey(uid: uid),
                                              nonce: v.bytes("privNonce"))
        #expect(wrappedPriv == v.bytes("wrappedPrivateKey"))
        #expect(try SyncCrypto.open(v.bytes("wrappedPrivateKey"), key: v.bytes("accountKey"), aad: SyncCrypto.AAD.privateKey(uid: uid))
                == v.bytes("idPriv"))
    }

    @Test func spaceKeyWrap() throws {
        let v = Vectors.section("spaceWrap")
        #expect(try SyncCrypto.publicKey(of: v.bytes("ephPriv")) == v.bytes("ephPub"))
        let wrapped = try SyncCrypto.wrapSpaceKey(v.bytes("spaceKey"), spaceId: v.string("spaceId"), memberUid: v.string("memberUid"),
                                                  memberPublicKey: v.bytes("memberPub"), ephemeralPrivateKey: v.bytes("ephPriv"),
                                                  nonce: v.bytes("nonce"))
        #expect(wrapped == v.bytes("wrappedKey"))
        let unwrapped = try SyncCrypto.unwrapSpaceKey(v.bytes("wrappedKey"), spaceId: v.string("spaceId"), uid: v.string("memberUid"),
                                                      privateKey: v.bytes("memberPriv"))
        #expect(unwrapped == v.bytes("spaceKey"))
        // A fresh ephemeral key still unwraps.
        let fresh = try SyncCrypto.wrapSpaceKey(v.bytes("spaceKey"), spaceId: v.string("spaceId"), memberUid: v.string("memberUid"),
                                                memberPublicKey: v.bytes("memberPub"))
        #expect(try SyncCrypto.unwrapSpaceKey(fresh, spaceId: v.string("spaceId"), uid: v.string("memberUid"),
                                              privateKey: v.bytes("memberPriv")) == v.bytes("spaceKey"))
    }

    @Test func itemEncryption() throws {
        let v = Vectors.section("item")
        let itemKey = SyncCrypto.itemKey(spaceKey: v.bytes("spaceKey"))
        #expect(itemKey == v.bytes("itemKey"))
        let aad = SyncCrypto.AAD.item(spaceId: v.string("spaceId"), itemId: v.string("itemId"), category: v.string("category"))
        let payload = Data(v.string("payload").utf8)
        #expect(try SyncCrypto.seal(payload, key: itemKey, aad: aad, nonce: v.bytes("nonce")) == v.bytes("ciphertext"))
        #expect(try SyncCrypto.open(v.bytes("ciphertext"), key: itemKey, aad: aad) == payload)
    }

    @Test func blobEncryption() throws {
        let v = Vectors.section("blob")
        let itemKey = Vectors.section("item").bytes("itemKey")
        let aad = SyncCrypto.AAD.blob(spaceId: v.string("spaceId"), blobId: v.string("blobId"))
        #expect(try SyncCrypto.seal(v.bytes("plaintext"), key: itemKey, aad: aad, nonce: v.bytes("nonce")) == v.bytes("ciphertext"))
        #expect(try SyncCrypto.open(v.bytes("ciphertext"), key: itemKey, aad: aad) == v.bytes("plaintext"))
    }

    @Test func groupName() throws {
        let v = Vectors.section("groupName")
        let spaceKey = Vectors.section("spaceWrap").bytes("spaceKey")
        #expect(SyncCrypto.nameKey(spaceKey: spaceKey) == v.bytes("nameKey"))
        #expect(try SyncCrypto.encryptGroupName(v.string("name"), spaceKey: spaceKey, spaceId: v.string("spaceId"), nonce: v.bytes("nonce"))
                == v.bytes("encryptedName"))
        #expect(try SyncCrypto.decryptGroupName(v.bytes("encryptedName"), spaceKey: spaceKey, spaceId: v.string("spaceId")) == v.string("name"))
    }
}

struct InviteCodeVectorTests {
    let v = Vectors.section("invite")

    @Test func codeFormat() {
        #expect(SyncCrypto.Invite.format(v.bytes("codeBytes")) == v.string("code"))
    }

    @Test func lenientParsing() throws {
        #expect(SyncCrypto.Invite.parse(v.string("code")) == v.bytes("codeBytes"))
        for typed in v["typedVariants"] as? [String] ?? [] {
            #expect(SyncCrypto.Invite.parse(typed) == v.bytes("codeBytes"), "\(typed)")
        }
    }

    @Test func invalidCodesAreRejected() {
        let invalid = v["invalidCodes"] as? [String] ?? []
        #expect(!invalid.isEmpty)
        for typed in invalid {
            #expect(SyncCrypto.Invite.parse(typed) == nil, "\(typed)")
        }
        // Non-zero spare bits: the last character must encode two trailing zero bits.
        #expect(SyncCrypto.Invite.parse(String(v.string("code").dropLast()) + "B") == nil)
    }

    @Test func confusablesMapToLetters() throws {
        let code = Data(repeating: 0, count: 16)
        // Typed 0 and 1 are read as O and I.
        let formatted = SyncCrypto.Invite.format(Data([0x73, 0x10, 0x40] + Array(repeating: 0, count: 13)))
        #expect(formatted.hasPrefix("OMIE"))
        let typed = formatted.replacingOccurrences(of: "O", with: "0").replacingOccurrences(of: "I", with: "1")
        #expect(SyncCrypto.Invite.parse(typed) == Data([0x73, 0x10, 0x40] + Array(repeating: 0, count: 13)))
        #expect(SyncCrypto.Invite.parse(SyncCrypto.Invite.format(code)) == code)
        let random = SyncCrypto.Invite.newCode()
        #expect(SyncCrypto.Invite.parse(SyncCrypto.Invite.format(random)) == random)
    }

    @Test func inviteIdKeyAndSealedKey() throws {
        let code = v.bytes("codeBytes")
        #expect(SyncCrypto.Invite.id(code) == v.string("inviteId"))
        #expect(SyncCrypto.Invite.key(code) == v.bytes("inviteKey"))
        let sealed = try SyncCrypto.Invite.sealSpaceKey(v.bytes("spaceKey"), code: code, spaceId: v.string("spaceId"), nonce: v.bytes("nonce"))
        #expect(sealed == v.bytes("sealedKey"))
        #expect(try SyncCrypto.Invite.openSpaceKey(v.bytes("sealedKey"), code: code, spaceId: v.string("spaceId")) == v.bytes("spaceKey"))
    }
}

// MARK: - Payloads

@MainActor
struct SyncPayloadTests {
    let container: ModelContainer
    let store: ClipStore

    init() throws {
        container = try ModelContainer(for: AppEnvironment.schema,
                                       configurations: ModelConfiguration(schema: AppEnvironment.schema, isStoredInMemoryOnly: true))
        store = ClipStore(context: container.mainContext,
                          blobs: BlobStore(directory: FileManager.default.temporaryDirectory.appending(path: "SyncPayload-\(UUID())")))
    }

    @Test func vectorPayloadDecodesIntoAClip() throws {
        let json = Data(Vectors.section("item").string("payload").utf8)
        guard case .clip(let clip) = try SyncPayload.decode(json) else {
            Issue.record("not a clip")
            return
        }
        #expect(clip.text == "Grüße aus Wien 👋")
        #expect(clip.copyCount == 2)
        #expect(clip.category == .history)
        let item = ClipItem(syncID: UUID(), spaceID: nil)
        clip.apply(to: item)
        #expect(item.kind == .text)
        #expect(item.sourceAppName == "Safari")
        #expect(item.lastCopiedAt.syncMillis == 1_792_400_400_000)
        #expect(item.contentHash == clip.contentHash)
    }

    @Test func clipRoundTripKeepsEveryField() throws {
        let item = store.ingest(.text("Round trip", rtf: Data("{\\rtf1 x}".utf8), source: AppRef(bundleID: "com.apple.Notes", name: "Notes")),
                                now: Date(timeIntervalSince1970: 1_700_000_000.123))
        store.setLabel("A label", for: item)
        item.copyCount = 7
        let payload = SyncPayload.clip(ClipPayload(item: item))
        let decoded = try SyncPayload.decode(payload.canonicalJSON())
        #expect(decoded == payload)

        guard case .clip(let clip) = decoded else { return }
        let copy = ClipItem(syncID: item.id, spaceID: nil)
        clip.apply(to: copy)
        #expect(SyncPayload.clip(ClipPayload(item: copy)) == payload)
        #expect(copy.kind == .richText && copy.rtfData == item.rtfData && copy.isPinned && copy.label == "A label")
        #expect(try SyncPayload.clip(ClipPayload(item: copy)).fingerprint() == payload.fingerprint())
    }

    @Test func snippetAndSecretRoundTrip() throws {
        let snippet = SyncPayload.snippet(SnippetPayload(name: "Sig", keyword: ";sig", body: "Best,\n{name}", createdAt: 1, updatedAt: 2))
        #expect(try SyncPayload.decode(snippet.canonicalJSON()) == snippet)
        let secret = SyncPayload.secret(SecretPayload(name: "DB", value: "hunter2/ü", createdAt: 3))
        #expect(try SyncPayload.decode(secret.canonicalJSON()) == secret)
        #expect(secret.category == .secret)
    }

    @Test func canonicalJSONIsStableSortedAndOmitsNulls() throws {
        let payload = SyncPayload.clip(ClipPayload(kind: "text", text: "a/b", preview: "a/b", createdAt: 1, lastCopiedAt: 2, contentHash: "text:x"))
        let first = try payload.canonicalJSON()
        #expect(first == (try payload.canonicalJSON()))
        let string = String(decoding: first, as: UTF8.self)
        #expect(string.hasPrefix("{\"contentHash\""))
        #expect(string.contains("a/b"))           // slashes aren't escaped
        #expect(!string.contains("null") && !string.contains("label"))
        #expect(try payload.fingerprint() == SyncCrypto.sha256Hex(first))
    }

    @Test func readersIgnoreUnknownFieldsAndToleratemissingOnes() throws {
        let json = Data(#"{"v":1,"type":"clip","kind":"file","files":["file:///tmp/a.txt"],"future":true,"createdAt":5}"#.utf8)
        guard case .clip(let clip) = try SyncPayload.decode(json) else { return }
        let item = ClipItem(syncID: UUID(), spaceID: "g")
        clip.apply(to: item)
        // Paths sync as metadata only: they arrive as text.
        #expect(item.kind == .text)
        #expect(item.text == "/tmp/a.txt")
        #expect(item.copyCount == 1)
        #expect(throws: SyncPayloadError.unknownType("note")) { try SyncPayload.decode(Data(#"{"type":"note"}"#.utf8)) }
    }

    @Test func oversizedRichTextIsDroppedForPush() {
        var payload = ClipPayload(kind: "richText", text: "x", createdAt: 0, lastCopiedAt: 0, contentHash: "text:x")
        payload.rtf = Data(count: 10)
        let plain = payload.withoutRichText
        #expect(plain.kind == "text" && plain.rtf == nil)
    }
}

// MARK: - HTTP clients

nonisolated final class StubTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [URLRequest] = []
    let status: Int
    let body: String

    init(status: Int = 200, body: String = "{}") {
        self.status = status
        self.body = body
    }

    var requests: [URLRequest] { lock.withLock { _requests } }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { _requests.append(request) }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Retry-After": "7"])!
        return (Data(body.utf8), response)
    }
}

struct SyncAPITests {
    let api = SyncAPI(base: URL(string: "https://api.example")!, transport: StubTransport()) { "TOKEN" }

    @Test func requestsCarryBearerTokenAndEncodedQuery() {
        let request = api.makeRequest("GET", "v1/things", query: ["q": "a+b@c.at"], token: "T")
        #expect(request.url?.absoluteString == "https://api.example/v1/things?q=a%2Bb@c.at")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer T")
        let changes = api.makeRequest("GET", "v1/spaces/s1/changes", query: ["since": "3", "limit": "500"], token: "T")
        #expect(changes.url?.absoluteString == "https://api.example/v1/spaces/s1/changes?limit=500&since=3")
    }

    @Test func conflictReturnsCurrentItem() async throws {
        let body = #"{"error":"conflict","message":"A newer version exists","current":{"id":"i","category":"snippet","seq":9,"sortAt":1,"updatedAt":5,"deleted":null,"ciphertext":"AQ==","blobIds":[],"authorUid":"u"}}"#
        let api = SyncAPI(base: URL(string: "https://api.example")!, transport: StubTransport(status: 409, body: body)) { "T" }
        let outcome = try await api.putItem(spaceId: "s", itemId: "i", ItemUpload(category: "snippet", sortAt: 1, updatedAt: 1, ciphertext: Data([1]), blobIds: []))
        guard case .conflict(let current) = outcome else {
            Issue.record("expected a conflict")
            return
        }
        #expect(current.seq == 9 && current.updatedAt == 5)
    }

    @Test func errorsCarryCodeAndRetryAfter() async {
        let api = SyncAPI(base: URL(string: "https://api.example")!,
                          transport: StubTransport(status: 429, body: #"{"error":"rate_limited","message":"slow down"}"#)) { "T" }
        do {
            _ = try await api.spaces()
            Issue.record("expected an error")
        } catch let error as SyncAPIError {
            #expect(error == .server(status: 429, code: "rate_limited", message: "slow down", retryAfter: 7))
        } catch {
            Issue.record("unexpected \(error)")
        }
    }

    @Test func originSignInSendsNoTokenAndOnlyTheOriginAccessToken() async throws {
        let transport = StubTransport(body: #"{"status":"no_account","username":"roham"}"#)
        let api = SyncAPI(base: URL(string: "https://api.example")!, transport: transport) {
            Issue.record("sign-in routes must not ask for a session token")
            return "T"
        }
        let device = DeviceInfo(publicKey: Data(repeating: 4, count: 65), name: "Mac")
        let reply = try await api.originSignIn(OriginSignInRequest(accessToken: "origin-token", device: device, window: .hour))
        #expect(reply.status == "no_account" && reply.username == "roham")
        let request = try #require(transport.requests.first)
        #expect(request.url?.absoluteString == "https://api.example/v1/auth/origin")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        let sent = try #require(request.httpBody)
        let body = try #require(try JSONSerialization.jsonObject(with: sent) as? [String: Any])
        #expect(body["accessToken"] as? String == "origin-token")
        #expect(body["windowMs"] as? Int == 3_600_000)
        #expect(body["holdsAccountKey"] == nil)
    }

    @Test func unknownInviteIsNil() async throws {
        let api = SyncAPI(base: URL(string: "https://api.example")!,
                          transport: StubTransport(status: 404, body: #"{"error":"not_found","message":"Not found"}"#)) { "T" }
        #expect(try await api.invite(id: "abc") == nil)
    }

    @Test func emailsAreTrimmedAndLowercased() {
        #expect(SyncAccount.normalize(email: "  Alice@Example.COM \n") == "alice@example.com")
    }
}

// MARK: - In-memory server

/// Mirrors the server's rules: global seq, last-write-wins on `updatedAt` (tombstones included),
/// registered blobs, and trimming history to the newest `historyLimit` after each history upsert.
actor FakeSyncServer {
    struct Space {
        var id: String
        var kind: String
        var owner: String
        var encryptedName: Data?
        var members: [String: (role: String, wrappedKey: Data)]
        var createdAt: Int64
    }

    struct Account {
        var uid: String
        var email: String
        /// Set on accounts from before Origin until the password is retired.
        var wrappedAccountKey: Data?
        /// The password verifier and its parameters, on accounts made with one (`legacyAccount(password:)`).
        var authKey: Data?
        var kdf: KDFParams?
        var publicKey: Data
        var wrappedPrivateKey: Data
        var personalSpaceId: String
        var username: String?
        /// The Origin account (the fake's Origin accounts are emails); nil until linked.
        var originSub: String?

        var passwordless: Bool { wrappedAccountKey == nil }

        var remote: RemoteAccount {
            RemoteAccount(uid: uid, email: email, wrappedAccountKey: wrappedAccountKey,
                          publicKey: publicKey, wrappedPrivateKey: wrappedPrivateKey, personalSpaceId: personalSpaceId, username: username,
                          hasPassword: !passwordless, originLinked: originSub != nil)
        }

        var displayName: String { username ?? String(email.prefix { $0 != "@" }) }
    }

    struct Invite {
        var space: String
        var sealedKey: Data
        var createdAt: Int64
        var used = false
    }

    struct Session {
        var id: String
        var uid: String
        var deviceName: String?
        var createdAt: Int64
        var windowMs: Int64? = nil
        var isDevice = false
    }

    /// A new device's sign-in request (PROTOCOL.md → New devices).
    struct DeviceRequest {
        var uid: String?
        var secret: String
        var devicePublicKey: Data
        var deviceName: String?
        var windowMs: Int64?
        var status = "pending"
        var wrappedAccountKey: Data?
        var createdAt: Int64
    }
    private(set) var deviceRequests: [String: DeviceRequest] = [:]

    struct SignupCodeRecord {
        var id: String
        var owner: String
        var createdAt: Int64
        var used = false
    }

    private(set) var accounts: [String: Account] = [:]      // by email
    private var tokens: [String: Session] = [:]              // token → session
    private var invites: [String: Invite] = [:]
    private(set) var spaces: [String: Space] = [:]
    private var items: [String: [String: RemoteItem]] = [:]
    private var blobs: [String: Data] = [:]
    private var registered: Set<String> = []
    private(set) var seq: Int64 = 0
    let historyLimit = 200
    private(set) var putCount = 0
    /// false behaves like a server from before usernames: no `members` in the space list.
    var listsMembers = true

    // The October 2026 contract (docs/sync/HARDENING-2026-10.md).
    private var signupCodes: [String: SignupCodeRecord] = [:]   // by normalised code
    /// Item writes more than 10 minutes in the future get `400 clock_skew`.
    private var checksClock = false
    /// Item id → the error every PUT of it gets.
    private var refusals: [String: SyncAPIError] = [:]
    /// Every item upload (PUT) gets `429` while set.
    private var rateLimited = false
    /// The next `/changes` request gets `resetRequired` (if its `since` > 0) and the one after it this error.
    private var resetNext: Set<String> = []
    private var failChangesAfterReset: (space: String, error: SyncAPIError)?
    private(set) var putAttempts: [String: Int] = [:]
    private(set) var deleteRequests: [String] = []
    private(set) var registrations = 0

    func setListsMembers(_ value: Bool) { listsMembers = value }

    // Member access (PROTOCOL.md → Member access).
    /// "space uid" → the member's (Send, Secrets); absent: both on.
    private var access: [String: (send: Bool, secrets: Bool)] = [:]
    /// false behaves like a server from before member access: no `canSend` / `canSeeSecrets` anywhere.
    private(set) var reportsAccess = true
    private(set) var accessChanges = 0

    func setReportsAccess(_ value: Bool) { reportsAccess = value }

    private func accessKey(_ space: String, _ uid: String) -> String { space + " " + uid }

    /// A member's access; the owner (and anyone outside groups) always has both.
    func access(space: String, uid: String) -> (send: Bool, secrets: Bool) {
        guard let group = spaces[space], group.kind == "group", group.owner != uid else { return (true, true) }
        return access[accessKey(space, uid)] ?? (true, true)
    }

    /// `PATCH /v1/groups/:id/members/:uid`: owner only, never the owner's own row.
    func setAccess(caller: String, space: String, uid: String, canSend: Bool?, canSeeSecrets: Bool?) throws -> RemoteMember {
        guard let group = spaces[space], group.kind == "group", group.members[caller] != nil else { throw Self.error(404, "not_found") }
        guard group.owner == caller else { throw Self.forbidden }
        guard group.members[uid] != nil else { throw Self.error(404, "not_found") }
        guard uid != group.owner else { throw Self.error(400, "invalid", "The owner's access can't be changed") }
        var current = access(space: space, uid: uid)
        if let canSend { current.send = canSend }
        if let canSeeSecrets { current.secrets = canSeeSecrets }
        access[accessKey(space, uid)] = current
        accessChanges += 1
        guard let member = try members(caller: caller, space: space).first(where: { $0.uid == uid }) else {
            throw Self.error(404, "not_found")
        }
        return member
    }

    /// `GET /v1/groups/:id/members`.
    func members(caller: String, space: String) throws -> [RemoteMember] {
        guard let group = spaces[space], group.members[caller] != nil else { throw Self.error(404, "not_found") }
        return group.members.keys.sorted().map { uid in
            let rights = access(space: space, uid: uid)
            return RemoteMember(uid: uid, email: nil, role: group.members[uid]?.role ?? "member", username: accountByUID(uid)?.username,
                                name: accountByUID(uid)?.displayName ?? uid,
                                canSend: reportsAccess ? rights.send : nil, canSeeSecrets: reportsAccess ? rights.secrets : nil)
        }
    }

    private static let sendNotAllowed = SyncAPIError.server(status: 403, code: "send_not_allowed", message: "", retryAfter: nil)
    func setChecksClock(_ value: Bool) { checksClock = value }
    func refuse(_ id: String, with error: SyncAPIError) { refusals[id] = error }
    func clearRefusal(_ id: String) { refusals[id] = nil }
    func setRateLimited(_ value: Bool) { rateLimited = value }

    /// Forgets an item entirely, as if its tombstone had passed the purge horizon.
    func purge(space: String, id: String) { items[space]?[id] = nil }

    /// The space's next `/changes` answers `resetRequired`; optionally the one after that fails.
    func requireReset(space: String, thenFail error: SyncAPIError? = nil) {
        resetNext.insert(space)
        failChangesAfterReset = error.map { (space, $0) }
    }

    /// Serves an older version again with a new seq, as a server rolling an item back would.
    func replay(_ old: RemoteItem, space: String) {
        seq += 1
        var item = old
        item.seq = seq
        items[space, default: [:]][old.id] = item
    }

    /// Changes an item's `updatedAt` without touching its ciphertext.
    func tamperUpdatedAt(space: String, id: String, to updatedAt: Int64) {
        guard var item = items[space]?[id] else { return }
        seq += 1
        item.seq = seq
        item.updatedAt = updatedAt
        items[space]?[id] = item
    }

    /// Replaces the key a member's wrap opens to (a server swapping in its own key).
    func rewrap(space: String, uid: String, wrappedKey: Data) {
        spaces[space]?.members[uid]?.wrappedKey = wrappedKey
    }

    func endSessions(uid: String) { tokens = tokens.filter { $0.value.uid != uid } }

    private static let forbidden = SyncAPIError.server(status: 403, code: "forbidden", message: "", retryAfter: nil)
    private static let clockSkew = SyncAPIError.server(status: 400, code: "clock_skew", message: "", retryAfter: nil)
    private static let rateLimit = SyncAPIError.server(status: 429, code: "rate_limited", message: "", retryAfter: 1)

    private func checkClock(_ updatedAt: Int64, sortAt: Int64 = 0) throws {
        let limit = Date.now.addingTimeInterval(600).syncMillis
        if checksClock && (updatedAt > limit || sortAt > limit) { throw Self.clockSkew }
    }

    /// In a group, only the author or the owner may overwrite or delete an existing item.
    private func checkMayOverwrite(space: String, id: String, uid: String) throws {
        guard let group = spaces[space], group.kind == "group", let existing = items[space]?[id],
              existing.deleted == nil, let author = existing.authorUid else { return }
        if author != uid && group.owner != uid { throw Self.forbidden }
    }

    static func usernameTaken() -> SyncAPIError {
        .server(status: 409, code: "username_taken", message: "", retryAfter: nil)
    }

    private func isTaken(_ username: String, except uid: String? = nil) -> Bool {
        accounts.values.contains { $0.uid != uid && $0.username?.lowercased() == username.lowercased() }
    }

    func setUsername(uid: String, _ username: String) throws -> String {
        guard !isTaken(username, except: uid) else { throw Self.usernameTaken() }
        guard let email = accounts.first(where: { $0.value.uid == uid })?.key else { throw Self.unauthenticated() }
        accounts[email]?.username = username
        return username
    }

    // MARK: Auth

    static func unauthenticated() -> SyncAPIError {
        .server(status: 401, code: "unauthenticated", message: "", retryAfter: nil)
    }

    func issueToken(for uid: String, deviceName: String? = nil) -> String {
        let token = "token-\(uid)-\(UUID().uuidString)"
        tokens[token] = Session(id: SyncCrypto.newID(), uid: uid, deviceName: deviceName, createdAt: Date.now.syncMillis)
        return token
    }

    func uid(forToken token: String) throws -> String {
        guard let session = tokens[token] else { throw Self.unauthenticated() }
        return session.uid
    }

    // MARK: Sign-up codes and sessions

    func createSignupCode(uid: String) -> SignupCode {
        let code = SyncCrypto.Invite.format(SyncCrypto.randomBytes(10))
        let record = SignupCodeRecord(id: SyncCrypto.newID(), owner: uid, createdAt: Date.now.syncMillis)
        signupCodes[SyncCrypto.Invite.normalizeSignupCode(code)!] = record
        return SignupCode(id: record.id, code: code, expiresAt: Date.now.addingTimeInterval(14 * 86_400).syncMillis)
    }

    func signupCodes(uid: String) -> [OpenSignupCode] {
        signupCodes.values.filter { $0.owner == uid && !$0.used }
            .map { OpenSignupCode(id: $0.id, createdAt: $0.createdAt, expiresAt: $0.createdAt + 14 * 86_400_000) }
    }

    func revokeSignupCode(uid: String, id: String) {
        signupCodes = signupCodes.filter { !($0.value.id == id && $0.value.owner == uid) }
    }

    func sessions(token: String) throws -> [RemoteDevice] {
        let uid = try uid(forToken: token)
        return tokens.filter { $0.value.uid == uid }.map { key, session in
            RemoteDevice(id: session.id, deviceName: session.deviceName, createdAt: session.createdAt,
                         lastUsedAt: session.createdAt, current: key == token)
        }
    }

    func revokeSession(token: String, id: String) throws {
        let uid = try uid(forToken: token)
        tokens = tokens.filter { !($0.value.uid == uid && $0.value.id == id) }
    }

    /// The fake's Origin: an access token is `origin:<email>`, and that email is the Origin account.
    static func originToken(_ email: String) -> String { "origin:" + email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    private func originAccount(_ token: String) throws -> String {
        guard token.hasPrefix("origin:"), token.count > 7 else {
            throw SyncAPIError.server(status: 401, code: "invalid_token", message: "", retryAfter: nil)
        }
        return String(token.dropFirst(7))
    }

    /// An account from before Origin, signed in with its password on one device (which holds AK).
    func legacyAccount(email: String, username: String, accountKey: Data, privateKey priv: Data, linked: Bool = false,
                       password: String? = nil, deviceName: String = "Old Mac") throws -> RemoteSession {
        let uid = SyncCrypto.newID()
        let kdf = KDFParams(salt: SyncCrypto.randomBytes(16), iterations: SyncConfig.kdfIterations)
        let keys = try password.map { try SyncCrypto.passwordKeys(password: $0, salt: kdf.salt, iterations: kdf.iterations) }
        let wrapped = try keys.map { try SyncCrypto.seal(accountKey, key: $0.wrapKey, aad: SyncCrypto.AAD.accountKey(uid: uid)) }
        let pub = try SyncCrypto.publicKey(of: priv)
        let personalId = SyncCrypto.newID()
        let account = Account(uid: uid, email: email, wrappedAccountKey: wrapped ?? Data(repeating: 7, count: 60),
                              authKey: keys?.authKey, kdf: keys == nil ? nil : kdf, publicKey: pub,
                              wrappedPrivateKey: try SyncCrypto.seal(priv, key: accountKey, aad: SyncCrypto.AAD.privateKey(uid: uid)),
                              personalSpaceId: personalId, username: username, originSub: linked ? email : nil)
        accounts[email] = account
        createSpace(id: personalId, kind: "personal", owner: uid,
                    wrappedKey: try SyncCrypto.wrapSpaceKey(SyncCrypto.randomBytes(32), spaceId: personalId, memberUid: uid, memberPublicKey: pub))
        return RemoteSession(token: issueToken(for: uid, deviceName: deviceName), expiresAt: nil, account: account.remote)
    }

    func logout(token: String) { tokens[token] = nil }

    // MARK: Passwordless

    func passwordlessSignup(_ body: PasswordlessSignupRequest) throws -> RemoteSession {
        let email = try originAccount(body.originAccessToken)
        guard !accounts.values.contains(where: { $0.originSub == email }) else {
            throw SyncAPIError.server(status: 409, code: "origin_account_exists", message: "", retryAfter: nil)
        }
        if isTaken(body.username) { throw Self.usernameTaken() }
        let account = Account(uid: body.uid, email: email, wrappedAccountKey: nil, publicKey: body.publicKey,
                              wrappedPrivateKey: body.wrappedPrivateKey, personalSpaceId: body.personalSpace.id,
                              username: body.username, originSub: email)
        accounts[email] = account
        createSpace(id: body.personalSpace.id, kind: "personal", owner: body.uid, wrappedKey: body.personalSpace.wrappedKey)
        let token = issueToken(for: body.uid, deviceName: body.device.name)
        tokens[token]?.isDevice = true
        return RemoteSession(token: token, expiresAt: nil, account: account.remote)
    }

    /// Usernames at Origin, by account; linking takes them.
    var originNames: [String: String] = [:]
    func setOriginName(_ sub: String, _ name: String) { originNames[sub] = name }

    func originSignIn(_ body: OriginSignInRequest) throws -> OriginSignInReply {
        let sub = try originAccount(body.accessToken)
        guard let account = accounts.values.first(where: { $0.originSub == sub }) else {
            return OriginSignInReply(status: "no_account", username: String(sub.prefix { $0 != "@" }))
        }
        if body.holdsAccountKey {
            let token = issueToken(for: account.uid, deviceName: body.device.name)
            tokens[token]?.isDevice = true
            tokens[token]?.windowMs = body.window.milliseconds
            let sessionId = tokens[token]!.id
            let sealed = try PasswordlessCrypto.wrap(Data(token.utf8), to: account.publicKey,
                                                     info: PasswordlessCrypto.originSessionInfo(sessionId: sessionId),
                                                     aad: PasswordlessCrypto.originSessionAAD(uid: account.uid, sessionId: sessionId))
            return OriginSignInReply(status: "signed_in", expiresAt: body.window.milliseconds.map { Date.now.syncMillis + $0 },
                                     sessionId: sessionId, sealedToken: sealed, account: account.remote)
        }
        let id = SyncCrypto.newID()
        let secret = SyncCrypto.newID()
        deviceRequests[id] = DeviceRequest(uid: account.uid, secret: secret, devicePublicKey: body.device.publicKey, deviceName: body.device.name,
                                           windowMs: body.window.milliseconds, createdAt: Date.now.syncMillis)
        return OriginSignInReply(status: "pending", requestId: id, secret: secret, expiresAt: Date.now.addingTimeInterval(300).syncMillis)
    }

    /// Only for an account with a password; anyone else gets parameters that lead nowhere.
    func prelogin(email: String) -> KDFParams {
        accounts[email]?.kdf ?? KDFParams(salt: Data(repeating: 1, count: 16), iterations: SyncConfig.kdfIterations)
    }

    func login(email: String, authKey: Data, deviceName: String?) throws -> RemoteSession {
        guard let account = accounts[email], account.wrappedAccountKey != nil, account.authKey == authKey else {
            throw SyncAPIError.server(status: 401, code: "invalid_credentials", message: "", retryAfter: nil)
        }
        return RemoteSession(token: issueToken(for: account.uid, deviceName: deviceName), expiresAt: nil, account: account.remote)
    }

    func linkOrigin(uid: String, token: String, accessToken: String, devicePublicKey: Data?, replaceUid: String?) throws -> OriginLink {
        let sub = try originAccount(accessToken)
        var account = try account(uid: uid)
        guard account.originSub == nil || account.originSub == sub else {
            throw SyncAPIError.server(status: 409, code: "origin_conflict", message: "", retryAfter: nil)
        }
        if let other = accounts.values.first(where: { $0.uid != uid && $0.originSub == sub }) {
            guard other.uid == replaceUid else {
                throw OriginOtherAccountError(other: OriginOtherAccount(uid: other.uid, username: other.username, items: 0, groups: 0))
            }
            accounts[other.email]?.originSub = nil
        }
        if tokens[token]?.isDevice != true {
            guard devicePublicKey != nil else { throw SyncAPIError.server(status: 400, code: "invalid", message: "", retryAfter: nil) }
            tokens[token]?.isDevice = true
        }
        // The password is retired once nobody is signed in with it.
        if !tokens.values.contains(where: { $0.uid == uid && $0.isDevice != true }) { account.wrappedAccountKey = nil }
        if let name = originNames[sub] { account.username = name }
        account.originSub = sub
        accounts[account.email] = account
        let session = try sessions(token: token).first { $0.current }!
        return OriginLink(account: account.remote, session: session)
    }

    func pendingDeviceRequests(uid: String) -> [PendingDeviceRequest] {
        deviceRequests.filter { $0.value.uid == uid && $0.value.status == "pending" }.map { id, r in
            PendingDeviceRequest(id: id, deviceName: r.deviceName, platform: "macos", country: nil, city: nil, newCountry: false,
                                 windowMs: r.windowMs, devicePublicKey: r.devicePublicKey, createdAt: r.createdAt,
                                 expiresAt: r.createdAt + 300_000)
        }
    }

    func approveDeviceRequest(uid: String, id: String, number: Int, wrappedAccountKey: Data?) throws {
        guard var request = deviceRequests[id], request.uid == uid else { throw SyncAPIError.server(status: 404, code: "not_found", message: "", retryAfter: nil) }
        guard request.status == "pending" else { throw SyncAPIError.server(status: 409, code: "request_closed", message: "", retryAfter: nil) }
        guard number == PasswordlessCrypto.matchNumber(requestId: id, devicePublicKey: request.devicePublicKey) else {
            request.status = "mismatch"
            deviceRequests[id] = request
            throw SyncAPIError.server(status: 409, code: "number_mismatch", message: "", retryAfter: nil)
        }
        request.status = "approved"
        request.wrappedAccountKey = wrappedAccountKey
        deviceRequests[id] = request
    }

    func denyDeviceRequest(uid: String, id: String) {
        if deviceRequests[id]?.uid == uid { deviceRequests[id]?.status = "denied" }
    }

    func cancelDeviceLogin(id: String, secret: String) {
        if let request = deviceRequests[id], request.secret == secret, request.status == "pending" { deviceRequests[id]?.status = "cancelled" }
    }

    func pollDeviceLogin(id: String, secret: String) throws -> DeviceLoginPoll {
        guard let request = deviceRequests[id], request.secret == secret else {
            throw SyncAPIError.server(status: 404, code: "not_found", message: "", retryAfter: nil)
        }
        guard request.status == "approved", let uid = request.uid else { return DeviceLoginPoll(status: request.status) }
        deviceRequests[id]?.status = "completed"
        let token = issueToken(for: uid, deviceName: request.deviceName)
        tokens[token]?.isDevice = true
        tokens[token]?.windowMs = request.windowMs
        return DeviceLoginPoll(status: "approved", token: token,
                               expiresAt: request.windowMs.map { Date.now.syncMillis + $0 },
                               account: try account(uid: uid).remote, wrappedAccountKey: request.wrappedAccountKey)
    }

    private func account(uid: String) throws -> Account {
        guard let account = accounts.values.first(where: { $0.uid == uid }) else {
            throw SyncAPIError.server(status: 404, code: "no_account", message: "", retryAfter: nil)
        }
        return account
    }

    func remoteAccount(uid: String) throws -> RemoteAccount { try account(uid: uid).remote }

    /// From a device session, with the username typed.
    func deleteAccount(uid: String, token: String, confirm: String) throws {
        let account = try account(uid: uid)
        guard tokens[token]?.isDevice == true, confirm.lowercased() == account.username?.lowercased() else {
            throw SyncAPIError.server(status: 400, code: "invalid", message: "", retryAfter: nil)
        }
        accounts[account.email] = nil
        tokens = tokens.filter { $0.value.uid != uid }
        for (id, space) in spaces where space.owner == uid { spaces[id] = nil }
        for id in spaces.keys { spaces[id]?.members[uid] = nil }
    }

    // MARK: Invites

    func createInvite(uid: String, group: String, inviteId: String, sealedKey: Data) throws {
        guard spaces[group]?.owner == uid else { throw SyncAPIError.server(status: 403, code: "forbidden", message: "", retryAfter: nil) }
        invites[inviteId] = Invite(space: group, sealedKey: sealedKey, createdAt: Int64(invites.count))
    }

    func pendingInvites(group: String) -> [PendingInvite] {
        invites.filter { $0.value.space == group && !$0.value.used }
            .map { PendingInvite(inviteId: $0.key, createdAt: $0.value.createdAt, expiresAt: Date.now.addingTimeInterval(7 * 86_400).syncMillis) }
    }

    func revokeInvite(group: String, inviteId: String) {
        if invites[inviteId]?.space == group { invites[inviteId] = nil }
    }

    func invite(id: String) -> InviteDetails? {
        guard let invite = invites[id], !invite.used, let space = spaces[invite.space] else { return nil }
        let direct = space.kind == "direct"
        return InviteDetails(spaceId: space.id, sealedKey: invite.sealedKey, encryptedName: direct ? nil : space.encryptedName,
                             memberCount: space.members.count, expiresAt: Date.now.addingTimeInterval(86_400).syncMillis,
                             kind: space.kind, ownerName: direct ? accountByUID(space.owner)?.displayName : nil)
    }

    func accept(uid: String, inviteId: String, wrappedKey: Data) throws -> RemoteSpace {
        guard var invite = invites[inviteId], !invite.used, let target = spaces[invite.space] else {
            throw SyncAPIError.server(status: 404, code: "not_found", message: "", retryAfter: nil)
        }
        if target.kind == "direct" {
            if target.owner == uid { throw Self.error(400, "invalid") }
            if pairTaken(uid, target.owner) { throw Self.error(409, "conflict") }
        }
        guard spaces[invite.space]?.members[uid] == nil else {
            throw SyncAPIError.server(status: 409, code: "conflict", message: "", retryAfter: nil)
        }
        invite.used = true
        invites[inviteId] = invite
        spaces[invite.space]?.members[uid] = ("member", wrappedKey)
        guard let space = spaces(for: uid).first(where: { $0.id == invite.space }) else { throw Self.unauthenticated() }
        return space
    }

    // MARK: Spaces

    func createSpace(id: String, kind: String, owner: String, wrappedKey: Data, encryptedName: Data? = nil) {
        spaces[id] = Space(id: id, kind: kind, owner: owner, encryptedName: encryptedName,
                           members: [owner: ("owner", wrappedKey)], createdAt: Int64(spaces.count))
    }

    func addMember(space: String, uid: String, wrappedKey: Data) {
        spaces[space]?.members[uid] = ("member", wrappedKey)
    }

    func removeMember(space: String, uid: String) {
        spaces[space]?.members[uid] = nil
    }

    func rename(space: String, encryptedName: Data) {
        spaces[space]?.encryptedName = encryptedName
    }

    // MARK: Contacts

    struct PendingContact {
        var requester: String
        var recipient: String
        var recipientWrappedKey: Data
        var createdAt: Int64
    }

    /// Pending contact requests by space id.
    private(set) var contactRequests: [String: PendingContact] = [:]

    static func error(_ status: Int, _ code: String, _ message: String = "") -> SyncAPIError {
        .server(status: status, code: code, message: message, retryAfter: nil)
    }

    private func accountByUID(_ uid: String) -> Account? { accounts.values.first { $0.uid == uid } }

    /// Two people have at most one direct space: a contact or a pending request, either way.
    private func pairTaken(_ a: String, _ b: String) -> Bool {
        spaces.values.contains { $0.kind == "direct" && $0.members[a] != nil && $0.members[b] != nil }
            || contactRequests.values.contains { Set([$0.requester, $0.recipient]) == Set([a, b]) }
    }

    func user(named name: String, caller: String) throws -> RemoteUser {
        guard let account = accounts.values.first(where: { $0.username?.lowercased() == name.lowercased() }) else {
            throw Self.error(404, "not_found", "Nobody has that username")
        }
        if account.uid == caller { throw Self.error(400, "invalid", "That's your own username") }
        return RemoteUser(uid: account.uid, username: account.username ?? "", name: account.displayName, publicKey: account.publicKey)
    }

    private func contactRequest(_ spaceId: String, _ pending: PendingContact, other: String) -> ContactRequest {
        let account = accountByUID(other)
        return ContactRequest(spaceId: spaceId, uid: other, username: account?.username, name: account?.displayName ?? "",
                              createdAt: pending.createdAt)
    }

    func requestContact(uid: String, username: String, spaceId: String, wrappedKey: Data, recipientWrappedKey: Data) throws -> ContactRequest {
        let them = try user(named: username, caller: uid).uid
        if pairTaken(uid, them) || spaces[spaceId] != nil { throw Self.error(409, "conflict") }
        createSpace(id: spaceId, kind: "direct", owner: uid, wrappedKey: wrappedKey)
        let pending = PendingContact(requester: uid, recipient: them, recipientWrappedKey: recipientWrappedKey,
                                     createdAt: Int64(contactRequests.count))
        contactRequests[spaceId] = pending
        return contactRequest(spaceId, pending, other: them)
    }

    func contactRequests(uid: String) -> ContactRequests {
        let newestFirst = contactRequests.sorted { $0.value.createdAt > $1.value.createdAt }
        return ContactRequests(
            incoming: newestFirst.filter { $0.value.recipient == uid }.map { contactRequest($0.key, $0.value, other: $0.value.requester) },
            outgoing: newestFirst.filter { $0.value.requester == uid }.map { contactRequest($0.key, $0.value, other: $0.value.recipient) })
    }

    func acceptContactRequest(uid: String, spaceId: String) throws -> RemoteSpace {
        guard let pending = contactRequests[spaceId], pending.recipient == uid else { throw Self.error(404, "not_found") }
        spaces[spaceId]?.members[uid] = ("member", pending.recipientWrappedKey)
        contactRequests[spaceId] = nil
        guard let space = spaces(for: uid).first(where: { $0.id == spaceId }) else { throw Self.error(404, "not_found") }
        return space
    }

    func deleteContactRequest(uid: String, spaceId: String) throws {
        guard let pending = contactRequests[spaceId], pending.requester == uid || pending.recipient == uid else {
            throw Self.error(404, "not_found")
        }
        contactRequests[spaceId] = nil
        dropSpace(spaceId)
    }

    func createContactCode(uid: String, spaceId: String, wrappedKey: Data, inviteId: String, sealedKey: Data) throws {
        if spaces[spaceId] != nil { throw Self.error(409, "conflict") }
        createSpace(id: spaceId, kind: "direct", owner: uid, wrappedKey: wrappedKey)
        invites[inviteId] = Invite(space: spaceId, sealedKey: sealedKey, createdAt: Int64(invites.count))
    }

    func contactCodes(uid: String) -> [ContactCode] {
        invites.filter { !$0.value.used && spaces[$0.value.space]?.kind == "direct" && spaces[$0.value.space]?.owner == uid }
            .map { ContactCode(spaceId: $0.value.space, inviteId: $0.key, createdAt: $0.value.createdAt,
                               expiresAt: Date.now.addingTimeInterval(7 * 86_400).syncMillis) }
            .sorted { $0.createdAt < $1.createdAt }
    }

    func revokeContactCode(uid: String, inviteId: String) throws {
        guard let invite = invites[inviteId], spaces[invite.space]?.kind == "direct", spaces[invite.space]?.owner == uid else {
            throw Self.error(404, "not_found")
        }
        invites[inviteId] = nil
        if spaces[invite.space]?.members.count == 1 { dropSpace(invite.space) }
    }

    func deleteContact(uid: String, spaceId: String) throws {
        guard let space = spaces[spaceId], space.kind == "direct", space.members[uid] != nil else { throw Self.error(404, "not_found") }
        dropSpace(spaceId)
    }

    /// The space with its items and blobs, gone for everyone.
    private func dropSpace(_ id: String) {
        spaces[id] = nil
        items[id] = nil
        blobs = blobs.filter { !$0.key.hasPrefix(id + "/") }
        shares[id] = nil
    }

    // MARK: Authenticators (PROTOCOL.md → Authenticators)

    struct ShareRecord {
        /// nil (with `sealedCodes`) for an empty share, as the server lists it.
        var codesUntil: Int64?
        var sealedCodes: Data?
        var createdAt: Int64
        var updatedAt: Int64
    }

    /// Authenticator space id → recipient uid → their batch.
    private(set) var shares: [String: [String: ShareRecord]] = [:]
    /// Identity keys of `FakeUser`s (they have no account record).
    private var identityKeys: [String: Data] = [:]
    private(set) var userLookups = 0

    func registerIdentity(uid: String, publicKey: Data) { identityKeys[uid] = publicKey }

    private func displayName(_ uid: String) -> String { accountByUID(uid)?.displayName ?? uid }

    /// A contact or someone in a group with them.
    func related(_ a: String, _ b: String) -> Bool {
        spaces.values.contains { space in
            (space.kind == "direct" || space.kind == "group") && space.members.count >= 2
                && space.members[a] != nil && space.members[b] != nil
        }
    }

    func userByID(_ uid: String, caller: String) throws -> RemoteUser {
        userLookups += 1
        guard uid != caller, related(uid, caller),
              let key = identityKeys[uid] ?? accountByUID(uid)?.publicKey else { throw Self.error(404, "not_found") }
        return RemoteUser(uid: uid, username: accountByUID(uid)?.username, name: displayName(uid), publicKey: key)
    }

    private func ownedAuthenticator(_ id: String, by uid: String) throws -> Space {
        guard let space = spaces[id], space.kind == "authenticator" else { throw Self.error(404, "not_found") }
        guard space.owner == uid else { throw Self.forbidden }
        return space
    }

    func createAuthenticator(uid: String, id: String, wrappedKey: Data) throws -> RemoteSpace {
        guard spaces[id] == nil else { throw Self.error(409, "conflict") }
        createSpace(id: id, kind: "authenticator", owner: uid, wrappedKey: wrappedKey)
        guard let space = spaces(for: uid).first(where: { $0.id == id }) else { throw Self.error(404, "not_found") }
        return space
    }

    func deleteAuthenticator(uid: String, id: String) throws {
        _ = try ownedAuthenticator(id, by: uid)
        dropSpace(id)
    }

    func authenticatorShares(uid: String, id: String) throws -> [AuthenticatorShare] {
        _ = try ownedAuthenticator(id, by: uid)
        return (shares[id] ?? [:]).sorted { $0.key < $1.key }.map { recipient, record in
            AuthenticatorShare(uid: recipient, username: accountByUID(recipient)?.username, name: displayName(recipient),
                               codesUntil: record.codesUntil, createdAt: record.createdAt)
        }
    }

    func putShare(uid: String, id: String, recipient: String, codesUntil: Int64, sealedCodes: Data) throws {
        _ = try ownedAuthenticator(id, by: uid)
        guard recipient != uid else { throw Self.error(400, "invalid") }
        if shares[id]?[recipient] == nil {
            guard related(uid, recipient) else { throw Self.forbidden }
        }
        guard sealedCodes.count <= 64 * 1024 else { throw Self.error(413, "too_large") }
        seq += 1
        let created = shares[id]?[recipient]?.createdAt ?? seq
        shares[id, default: [:]][recipient] = ShareRecord(codesUntil: codesUntil, sealedCodes: sealedCodes,
                                                          createdAt: created, updatedAt: seq)
    }

    func deleteShare(uid: String, id: String, recipient: String) throws {
        guard let space = spaces[id], space.kind == "authenticator" else { throw Self.error(404, "not_found") }
        guard space.owner == uid || recipient == uid else { throw Self.forbidden }
        guard shares[id]?[recipient] != nil else { throw Self.error(404, "not_found") }
        shares[id]?[recipient] = nil
    }

    func sharedCodes(uid: String) -> [SharedCodesEntry] {
        shares.compactMap { id, records -> SharedCodesEntry? in
            guard let record = records[uid], let space = spaces[id] else { return nil }
            return SharedCodesEntry(spaceId: id, ownerUid: space.owner, ownerName: displayName(space.owner),
                                    codesUntil: record.codesUntil, sealedCodes: record.sealedCodes, updatedAt: record.updatedAt)
        }
        .sorted { $0.spaceId < $1.spaceId }
    }

    func transfer(uid: String, id: String, to recipient: String, wrappedKey: Data) throws {
        var space = try ownedAuthenticator(id, by: uid)
        guard shares[id]?[recipient] != nil else { throw Self.error(400, "invalid") }
        space.owner = recipient
        space.members = [recipient: ("owner", wrappedKey)]
        spaces[id] = space
        shares[id]?[recipient] = nil
        seq += 1
        shares[id, default: [:]][uid] = ShareRecord(codesUntil: nil, sealedCodes: nil, createdAt: seq, updatedAt: seq)
    }

    /// `includeDirect` is `?include=direct`: contacts with both people in them.
    func spaces(for uid: String, includeDirect: Bool = true) -> [RemoteSpace] {
        spaces.values.compactMap { space in
            guard let member = space.members[uid] else { return nil }
            if space.kind == "direct" && (!includeDirect || space.members.count < 2) { return nil }
            let names = space.members.keys.sorted().compactMap { uid in
                accounts.values.first { $0.uid == uid }.map { MemberName(uid: uid, name: $0.displayName) }
            }
            let rights = access(space: space.id, uid: uid)
            let reports = reportsAccess && space.kind == "group"
            return RemoteSpace(id: space.id, kind: space.kind, role: member.role, ownerUid: space.owner,
                               wrappedKey: member.wrappedKey, encryptedName: space.encryptedName,
                               memberCount: space.members.count, createdAt: space.createdAt,
                               members: listsMembers ? names : nil,
                               canSend: reports ? rights.send : nil, canSeeSecrets: reports ? rights.secrets : nil)
        }
        .sorted { $0.createdAt < $1.createdAt }
    }

    /// false behaves like a server from before heads: `GET /v1/heads` is `404`.
    private(set) var supportsHeads = true
    private(set) var headsRequests = 0

    func setSupportsHeads(_ value: Bool) { supportsHeads = value }

    /// true: heads carry `rev` and polls may wait (this fake answers at once, like a write landed).
    private(set) var waits = false
    /// The `rev` of each waiting poll, in order.
    private(set) var waitedOn: [String] = []
    func setWaits(_ value: Bool) { waits = value }

    func heads(uid: String, after rev: String) throws -> RemoteHeads {
        waitedOn.append(rev)
        return try heads(uid: uid)
    }

    /// `GET /v1/heads`: newest visible seq per membership, and revisions of what else a tick reads.
    func heads(uid: String) throws -> RemoteHeads {
        headsRequests += 1
        guard supportsHeads else { throw Self.error(404, "not_found") }
        var heads: [String: Int64] = [:]
        for space in spaces.values where space.members[uid] != nil {
            let hidesSecrets = !access(space: space.id, uid: uid).secrets
            heads[space.id] = (items[space.id] ?? [:]).values.filter { !(hidesSecrets && $0.category == "secret") }.map(\.seq).max() ?? 0
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let digest = { (data: Data?) in SyncCrypto.sha256Hex(data ?? Data()) }
        let listed = spaces.values.filter { $0.members[uid] != nil }.map(\.id).sorted()
        let shareState = shares.sorted { $0.key < $1.key }.flatMap { id, byRecipient in
            byRecipient.sorted { $0.key < $1.key }.filter { $0.key == uid || spaces[id]?.owner == uid }
                .map { "\(id)|\($0.key)|\($0.value.codesUntil ?? -1)|\($0.value.updatedAt)" }
        }
        var result = RemoteHeads(
            heads: heads,
            spaces: digest(try? encoder.encode(spaces(for: uid).sorted { $0.id < $1.id })) + listed.joined(),
            codes: digest(Data(shareState.joined(separator: ";").utf8)),
            contacts: digest(try? encoder.encode([contactRequests(uid: uid)])) + digest(try? encoder.encode(contactCodes(uid: uid))))
        if waits { result.rev = digest(try? encoder.encode(result)) }
        return result
    }

    func changes(space: String, since: Int64, limit: Int, full: Bool = false, uid: String? = nil) throws -> ChangesPage {
        if resetNext.contains(space) && since > 0 && !full {
            resetNext.remove(space)
            return ChangesPage(items: [], nextSince: since, hasMore: false, resetRequired: true)
        }
        if let (failing, error) = failChangesAfterReset, failing == space, !resetNext.contains(space) {
            failChangesAfterReset = nil
            throw error
        }
        // Without Secrets, a group's secrets are left out entirely (not even tombstones).
        let hidesSecrets = uid.map { !access(space: space, uid: $0).secrets } ?? false
        let all = (items[space] ?? [:]).values.filter { $0.seq > since && !(hidesSecrets && $0.category == "secret") }
            .sorted { $0.seq < $1.seq }
        let page = Array(all.prefix(limit))
        return ChangesPage(items: page, nextSince: page.last?.seq ?? since, hasMore: all.count > limit, resetRequired: false)
    }

    func put(space: String, id: String, body: ItemUpload, uid: String) throws -> WriteOutcome {
        guard spaces[space]?.members[uid] != nil else { throw SyncAPIError.server(status: 404, code: "not_found", message: "", retryAfter: nil) }
        // Nothing goes into a contact's space before they're in it.
        if spaces[space]?.kind == "direct" && spaces[space]?.members.count != 2 { throw Self.forbidden }
        putAttempts[id, default: 0] += 1
        if rateLimited { throw Self.rateLimit }
        if let refusal = refusals[id] { throw refusal }
        let rights = access(space: space, uid: uid)
        if !rights.send { throw Self.sendNotAllowed }
        if !rights.secrets && (body.category == "secret" || items[space]?[id]?.category == "secret") { throw Self.forbidden }
        try checkClock(body.updatedAt, sortAt: body.sortAt)
        try checkMayOverwrite(space: space, id: id, uid: uid)
        if let existing = items[space]?[id], existing.updatedAt > body.updatedAt { return .conflict(existing) }
        for blob in body.blobIds where !registered.contains("\(space)/\(blob)") {
            throw SyncAPIError.server(status: 400, code: "invalid", message: "Upload the item's blobs first", retryAfter: nil)
        }
        putCount += 1
        seq += 1
        items[space, default: [:]][id] = RemoteItem(id: id, category: body.category, seq: seq, sortAt: body.sortAt,
                                                    updatedAt: body.updatedAt, deleted: nil, ciphertext: body.ciphertext,
                                                    blobIds: body.blobIds, authorUid: uid)
        var trimmed: [String] = []
        if body.category == "history" {
            let live = (items[space] ?? [:]).values.filter { $0.category == "history" && $0.deleted == nil }
                .sorted { $0.sortAt != $1.sortAt ? $0.sortAt > $1.sortAt : $0.id > $1.id }
            for doomed in live.dropFirst(historyLimit) {
                markDeleted(space: space, id: doomed.id, kind: "trimmed")
                trimmed.append(doomed.id)
            }
        }
        return .saved(seq: seq, trimmed: trimmed)
    }

    func delete(space: String, id: String, updatedAt: Int64, uid: String) throws -> WriteOutcome {
        deleteRequests.append(id)
        if !access(space: space, uid: uid).secrets && items[space]?[id]?.category == "secret" { throw Self.forbidden }
        try checkClock(updatedAt)
        try checkMayOverwrite(space: space, id: id, uid: uid)
        guard let existing = items[space]?[id] else { return .saved(seq: 0, trimmed: []) }
        if existing.deleted == "user" { return .saved(seq: existing.seq, trimmed: []) }
        if existing.deleted == nil && existing.updatedAt > updatedAt { return .conflict(existing) }
        markDeleted(space: space, id: id, kind: "user", updatedAt: max(existing.updatedAt, updatedAt))
        return .saved(seq: seq, trimmed: [])
    }

    private func markDeleted(space: String, id: String, kind: String, updatedAt: Int64? = nil) {
        guard var item = items[space]?[id] else { return }
        seq += 1
        item.seq = seq
        item.deleted = kind
        item.ciphertext = nil
        for blob in item.blobIds { blobs["\(space)/\(blob)"] = nil }
        item.blobIds = []
        if let updatedAt { item.updatedAt = updatedAt }
        items[space]?[id] = item
    }

    func register(space: String, blob: String, uid: String? = nil) throws -> BlobUploadTicket {
        if let uid, !access(space: space, uid: uid).send { throw Self.sendNotAllowed }
        registrations += 1
        registered.insert("\(space)/\(blob)")
        return BlobUploadTicket(url: URL(string: "fake://\(space)/\(blob)")!, method: "PUT", headers: [:], expiresAt: nil)
    }

    func upload(_ ticket: BlobUploadTicket, data: Data) {
        blobs[(ticket.url.host() ?? "") + ticket.url.path()] = data
    }

    // Download instrumentation: a delay per download, and how many ran at once.
    private(set) var downloads: [String] = []
    private(set) var maxConcurrentDownloads = 0
    private var concurrentDownloads = 0
    private var downloadDelay: Duration = .zero

    func setDownloadDelay(_ delay: Duration) { downloadDelay = delay }
    /// Every stored blob goes missing (404 on download).
    func loseBlobs() { blobs = [:] }

    func beginDownload(_ blob: String) -> Duration {
        downloads.append(blob)
        concurrentDownloads += 1
        maxConcurrentDownloads = max(maxConcurrentDownloads, concurrentDownloads)
        return downloadDelay
    }

    func endDownload() { concurrentDownloads -= 1 }

    func download(space: String, blob: String) throws -> Data {
        guard let data = blobs["\(space)/\(blob)"] else {
            throw SyncAPIError.server(status: 404, code: "not_found", message: "", retryAfter: nil)
        }
        return data
    }

    // MARK: Inspection

    func live(space: String) -> [RemoteItem] {
        (items[space] ?? [:]).values.filter { $0.deleted == nil }
    }

    func item(space: String, id: String) -> RemoteItem? { items[space]?[id] }

    /// Forgets an item entirely (no tombstone), as if it had never been uploaded.
    func dropItem(space: String, id: String) { items[space]?[id] = nil }
}

/// One signed-in client of the fake server; the token decides who the caller is.
nonisolated struct FakeClient: SyncService {
    let server: FakeSyncServer
    let token: @Sendable () async throws -> String

    /// Like URLSession, every call throws once its task is cancelled.
    private func caller() async throws -> String {
        try Task.checkCancellation()
        return try await server.uid(forToken: try await token())
    }

    func logout() async throws { await server.logout(token: try await token()) }
    func passwordlessSignup(_ body: PasswordlessSignupRequest) async throws -> RemoteSession { try await server.passwordlessSignup(body) }
    func originSignIn(_ body: OriginSignInRequest) async throws -> OriginSignInReply { try await server.originSignIn(body) }
    func linkOrigin(accessToken: String, devicePublicKey: Data?, replaceUid: String?) async throws -> OriginLink {
        try await server.linkOrigin(uid: try await caller(), token: try await token(), accessToken: accessToken,
                                    devicePublicKey: devicePublicKey, replaceUid: replaceUid)
    }
    func prelogin(email: String) async throws -> KDFParams { await server.prelogin(email: email) }
    func login(email: String, authKey: Data, deviceName: String?) async throws -> RemoteSession {
        try await server.login(email: email, authKey: authKey, deviceName: deviceName)
    }
    func pollDeviceLogin(id: String, secret: String) async throws -> DeviceLoginPoll { try await server.pollDeviceLogin(id: id, secret: secret) }
    func cancelDeviceLogin(id: String, secret: String) async throws { await server.cancelDeviceLogin(id: id, secret: secret) }
    func deviceRequests() async throws -> [PendingDeviceRequest] { await server.pendingDeviceRequests(uid: try await caller()) }
    func approveDeviceRequest(id: String, number: Int, wrappedAccountKey: Data?) async throws {
        try await server.approveDeviceRequest(uid: try await caller(), id: id, number: number, wrappedAccountKey: wrappedAccountKey)
    }
    func denyDeviceRequest(id: String, block: Bool) async throws { await server.denyDeviceRequest(uid: try await caller(), id: id) }
    func account() async throws -> RemoteAccount { try await server.remoteAccount(uid: try await caller()) }
    func setUsername(_ username: String) async throws -> String { try await server.setUsername(uid: try await caller(), username) }
    func deletePasswordlessAccount(confirm: String) async throws {
        try await server.deleteAccount(uid: try await caller(), token: try await token(), confirm: confirm)
    }

    func createSignupCode() async throws -> SignupCode { await server.createSignupCode(uid: try await caller()) }
    func signupCodes() async throws -> [OpenSignupCode] { await server.signupCodes(uid: try await caller()) }
    func revokeSignupCode(id: String) async throws { await server.revokeSignupCode(uid: try await caller(), id: id) }
    func sessions() async throws -> [RemoteDevice] {
        _ = try await caller()
        return try await server.sessions(token: try await token())
    }
    func revokeSession(id: String) async throws {
        _ = try await caller()
        try await server.revokeSession(token: try await token(), id: id)
    }

    func spaces() async throws -> [RemoteSpace] { await server.spaces(for: try await caller()) }
    func heads() async throws -> RemoteHeads { try await server.heads(uid: try await caller()) }
    func heads(after rev: String) async throws -> RemoteHeads { try await server.heads(uid: try await caller(), after: rev) }
    func createGroup(id: String, encryptedName: Data, wrappedKey: Data) async throws -> RemoteSpace {
        let uid = try await caller()
        await server.createSpace(id: id, kind: "group", owner: uid, wrappedKey: wrappedKey, encryptedName: encryptedName)
        return try #require(await server.spaces(for: uid).first { $0.id == id })
    }
    func renameGroup(id: String, encryptedName: Data) async throws { await server.rename(space: id, encryptedName: encryptedName) }
    func deleteGroup(id: String) async throws {}
    func members(groupId: String) async throws -> [RemoteMember] {
        try await server.members(caller: try await caller(), space: groupId)
    }
    func setMemberAccess(groupId: String, uid: String, canSend: Bool?, canSeeSecrets: Bool?) async throws -> RemoteMember {
        try await server.setAccess(caller: try await caller(), space: groupId, uid: uid, canSend: canSend, canSeeSecrets: canSeeSecrets)
    }
    func removeMember(groupId: String, uid: String) async throws { await server.removeMember(space: groupId, uid: uid) }

    func createInvite(groupId: String, inviteId: String, sealedKey: Data) async throws {
        try await server.createInvite(uid: try await caller(), group: groupId, inviteId: inviteId, sealedKey: sealedKey)
    }
    func invites(groupId: String) async throws -> [PendingInvite] { await server.pendingInvites(group: groupId) }
    func revokeInvite(groupId: String, inviteId: String) async throws { await server.revokeInvite(group: groupId, inviteId: inviteId) }
    func invite(id: String) async throws -> InviteDetails? {
        _ = try await caller()
        return await server.invite(id: id)
    }
    func acceptInvite(id: String, wrappedKey: Data) async throws -> RemoteSpace {
        try await server.accept(uid: try await caller(), inviteId: id, wrappedKey: wrappedKey)
    }

    func user(named username: String) async throws -> RemoteUser {
        try await server.user(named: username, caller: try await caller())
    }
    func requestContact(username: String, spaceId: String, wrappedKey: Data, recipientWrappedKey: Data) async throws -> ContactRequest {
        try await server.requestContact(uid: try await caller(), username: username, spaceId: spaceId, wrappedKey: wrappedKey,
                                        recipientWrappedKey: recipientWrappedKey)
    }
    func contactRequests() async throws -> ContactRequests { await server.contactRequests(uid: try await caller()) }
    func acceptContactRequest(spaceId: String) async throws -> RemoteSpace {
        try await server.acceptContactRequest(uid: try await caller(), spaceId: spaceId)
    }
    func deleteContactRequest(spaceId: String) async throws {
        try await server.deleteContactRequest(uid: try await caller(), spaceId: spaceId)
    }
    func createContactCode(spaceId: String, wrappedKey: Data, inviteId: String, sealedKey: Data) async throws {
        try await server.createContactCode(uid: try await caller(), spaceId: spaceId, wrappedKey: wrappedKey, inviteId: inviteId,
                                           sealedKey: sealedKey)
    }
    func contactCodes() async throws -> [ContactCode] { await server.contactCodes(uid: try await caller()) }
    func revokeContactCode(inviteId: String) async throws {
        try await server.revokeContactCode(uid: try await caller(), inviteId: inviteId)
    }
    func deleteContact(spaceId: String) async throws { try await server.deleteContact(uid: try await caller(), spaceId: spaceId) }

    func user(id uid: String) async throws -> RemoteUser { try await server.userByID(uid, caller: try await caller()) }
    func createAuthenticator(id: String, wrappedKey: Data) async throws -> RemoteSpace {
        try await server.createAuthenticator(uid: try await caller(), id: id, wrappedKey: wrappedKey)
    }
    func deleteAuthenticator(id: String) async throws { try await server.deleteAuthenticator(uid: try await caller(), id: id) }
    func authenticatorShares(id: String) async throws -> [AuthenticatorShare] {
        try await server.authenticatorShares(uid: try await caller(), id: id)
    }
    func putAuthenticatorShare(id: String, uid: String, codesUntil: Int64, sealedCodes: Data) async throws {
        try await server.putShare(uid: try await caller(), id: id, recipient: uid, codesUntil: codesUntil, sealedCodes: sealedCodes)
    }
    func deleteAuthenticatorShare(id: String, uid: String) async throws {
        try await server.deleteShare(uid: try await caller(), id: id, recipient: uid)
    }
    func sharedCodes() async throws -> [SharedCodesEntry] { await server.sharedCodes(uid: try await caller()) }
    func transferAuthenticator(id: String, uid: String, wrappedKey: Data) async throws {
        try await server.transfer(uid: try await caller(), id: id, to: uid, wrappedKey: wrappedKey)
    }

    func changes(spaceId: String, since: Int64, limit: Int, full: Bool) async throws -> ChangesPage {
        let uid = try await caller()
        return try await server.changes(space: spaceId, since: since, limit: limit, full: full, uid: uid)
    }
    func putItem(spaceId: String, itemId: String, _ body: ItemUpload) async throws -> WriteOutcome {
        try await server.put(space: spaceId, id: itemId, body: body, uid: try await caller())
    }
    func deleteItem(spaceId: String, itemId: String, updatedAt: Int64) async throws -> WriteOutcome {
        try await server.delete(space: spaceId, id: itemId, updatedAt: updatedAt, uid: try await caller())
    }
    func registerBlob(spaceId: String, blobId: String, size: Int) async throws -> BlobUploadTicket {
        let uid = try await caller()
        return try await server.register(space: spaceId, blob: blobId, uid: uid)
    }
    func uploadBlob(_ ticket: BlobUploadTicket, data: Data) async throws {
        try Task.checkCancellation()
        await server.upload(ticket, data: data)
    }
    func downloadBlob(spaceId: String, blobId: String) async throws -> Data {
        _ = try await caller()
        let delay = await server.beginDownload(blobId)
        if delay > .zero { try? await Task.sleep(for: delay) }
        await server.endDownload()
        return try await server.download(space: spaceId, blob: blobId)
    }
}

/// Stand-in for the server's salt for unknown emails.
nonisolated enum SHA256Fake {
    static func bytes(_ text: String) -> Data { Data(SyncCrypto.sha256Hex(Data(text.utf8)).utf8) }
}

final class FakeSecrets: SyncSecretSource {
    /// Local edits (like SecretStore.onChange in the app); set by FakeDevice.
    var onChange: (() -> Void)?
    var refs: [String: SecretRef] = [:] { didSet { onChange?() } }
    var values: [String: String] = [:] { didSet { onChange?() } }

    var syncSecrets: [SecretRef] { Array(refs.values) }
    var notes: [String: String] = [:] { didSet { onChange?() } }

    func syncValue(id: String) -> String? { values[id] }
    func syncNotes(id: String) -> String? { notes[id] }
    func syncUpsert(id: String, name: String, value: String, spaceID: String?, folderID: UUID?,
                    username: String?, urls: [String], notes: String?, origin: String?, wifi: WiFiInfo?) {
        let created = refs[id]?.createdAt ?? Date(timeIntervalSince1970: 1_000)
        refs[id] = SecretRef(id: id, name: name, createdAt: created, spaceID: refs[id]?.spaceID ?? spaceID, updatedAt: .now,
                             folderID: folderID, username: username, urls: urls, notesStamp: SecretExtras.notesStamp(notes),
                             originID: origin, wifi: wifi)
        values[id] = value
        self.notes[id] = notes
    }
    func syncDelete(id: String) {
        refs[id] = nil
        values[id] = nil
        notes[id] = nil
    }
    func syncDidChange() {}

    @discardableResult
    func add(name: String, value: String, spaceID: String? = nil, folderID: UUID? = nil,
             username: String? = nil, urls: [String] = [], notes: String? = nil) -> String {
        let id = UUID().uuidString
        refs[id] = SecretRef(id: id, name: name, createdAt: Date(timeIntervalSince1970: 1_000), spaceID: spaceID, updatedAt: .now,
                             folderID: folderID, username: username, urls: urls, notesStamp: SecretExtras.notesStamp(notes))
        values[id] = value
        if let notes { self.notes[id] = notes }
        return id
    }

    /// Moves a secret into a folder (or out), as the panel does.
    func setFolder(_ folderID: UUID?, id: String) {
        refs[id]?.folderID = folderID
        refs[id]?.updatedAt = .now.addingTimeInterval(1)
    }
}

/// A user with an identity key and a personal space on the fake server.
struct FakeUser {
    let identity: SyncIdentity
    let server: FakeSyncServer
    let token: String

    static func make(_ uid: String, on server: FakeSyncServer) async throws -> FakeUser {
        let priv = SyncCrypto.newPrivateKey()
        let pub = try SyncCrypto.publicKey(of: priv)
        let personal = SyncCrypto.newID()
        let key = SyncCrypto.randomBytes(32)
        let wrapped = try SyncCrypto.wrapSpaceKey(key, spaceId: personal, memberUid: uid, memberPublicKey: pub)
        await server.createSpace(id: personal, kind: "personal", owner: uid, wrappedKey: wrapped)
        await server.registerIdentity(uid: uid, publicKey: pub)
        let token = await server.issueToken(for: uid)
        return FakeUser(identity: SyncIdentity(uid: uid, privateKey: priv, publicKey: pub, personalSpaceId: personal),
                        server: server, token: token)
    }

    var personal: String { identity.personalSpaceId }
}

/// One Mac: its own database, blob folder, secrets and engine.
@MainActor
final class FakeDevice {
    let container: ModelContainer
    let store: ClipStore
    let snippets: SnippetStore
    let secrets = FakeSecrets()
    let authenticators = AuthenticatorStore(backing: MemoryAuthenticatorBacking())
    let origins = OriginStore(backing: MemoryOriginBacking(), documents: MemoryDocumentVault())
    let engine: SyncEngine

    init(_ user: FakeUser) throws {
        container = try ModelContainer(for: AppEnvironment.schema,
                                       configurations: ModelConfiguration(schema: AppEnvironment.schema, isStoredInMemoryOnly: true))
        store = ClipStore(context: container.mainContext,
                          blobs: BlobStore(directory: FileManager.default.temporaryDirectory.appending(path: "SyncDevice-\(UUID())")))
        snippets = SnippetStore(context: container.mainContext)
        let token = user.token
        engine = SyncEngine(api: FakeClient(server: user.server, token: { token }), identity: user.identity,
                            context: container.mainContext, store: store, snippets: snippets, secrets: secrets,
                            authenticators: authenticators, origins: origins)
        // Like the app (SyncAccount.localChange): local commits ask the next tick to upload.
        let engine = self.engine
        let noteChange = { [weak engine] in
            guard let engine, !engine.isApplyingRemote else { return }
            engine.noteLocalChange()
        }
        store.onCommit = noteChange
        snippets.onCommit = noteChange
        secrets.onChange = noteChange
        authenticators.onChange = noteChange
        origins.onChange = noteChange
    }

    func texts(inSpace space: String? = nil) -> Set<String> { Set(store.items(inSpace: space).map(\.text)) }
}

/// Creates a group owned by `owner` with `members`; returns its id.
@MainActor
func makeGroup(_ name: String, owner: FakeUser, members: [FakeUser] = []) async throws -> String {
    try await makeGroup(name, owner: owner, members: members, key: SyncCrypto.randomBytes(32))
}

@MainActor
func makeGroup(_ name: String, owner: FakeUser, members: [FakeUser] = [], key: Data) async throws -> String {
    let id = SyncCrypto.newID()
    await owner.server.createSpace(id: id, kind: "group", owner: owner.identity.uid,
                                   wrappedKey: try SyncCrypto.wrapSpaceKey(key, spaceId: id, memberUid: owner.identity.uid,
                                                                          memberPublicKey: owner.identity.publicKey),
                                   encryptedName: try SyncCrypto.encryptGroupName(name, spaceKey: key, spaceId: id))
    for member in members {
        await owner.server.addMember(space: id, uid: member.identity.uid,
                                     wrappedKey: try SyncCrypto.wrapSpaceKey(key, spaceId: id, memberUid: member.identity.uid,
                                                                            memberPublicKey: member.identity.publicKey))
    }
    return id
}

// MARK: - Engine

@MainActor
struct SyncEngineTests {
    @Test func pushThenPullOnAnotherDevice() async throws {
        let server = FakeSyncServer()
        let user = try await FakeUser.make("alice", on: server)
        let mac1 = try FakeDevice(user), mac2 = try FakeDevice(user)

        mac1.store.ingest(.text("hello"), now: Date(timeIntervalSince1970: 1_000))
        let pinned = mac1.store.ingest(.text("pinned one"), now: Date(timeIntervalSince1970: 2_000))
        mac1.store.setLabel("Server", for: pinned)
        let snippet = mac1.snippets.create(name: "Sig", keyword: ";sig", body: "Best, Alice")
        mac1.secrets.add(name: "DB password", value: "hunter2")
        try await mac1.engine.tick()

        #expect(await server.live(space: user.personal).count == 4)
        try await mac2.engine.tick()
        #expect(mac2.texts() == ["hello", "pinned one"])
        let received = try #require(mac2.store.item(withID: pinned.id))
        #expect(received.isPinned && received.label == "Server")
        #expect(mac2.snippets.snippet(withID: snippet.id)?.body == "Best, Alice")
        #expect(mac2.secrets.syncSecrets.first?.name == "DB password")
        #expect(mac2.secrets.values.values.first == "hunter2")

        // Nothing changed: a second tick pushes nothing.
        let puts = await server.putCount
        try await mac1.engine.tick()
        try await mac2.engine.tick()
        #expect(await server.putCount == puts)
    }

    @Test func editsAndPinChangesPropagate() async throws {
        let server = FakeSyncServer()
        let user = try await FakeUser.make("alice", on: server)
        let mac1 = try FakeDevice(user), mac2 = try FakeDevice(user)
        let item = mac1.store.ingest(.text("note"))
        try await mac1.engine.tick()
        try await mac2.engine.tick()

        mac1.store.togglePin(item)
        try await mac1.engine.tick()
        #expect(await server.item(space: user.personal, id: item.id.uuidString.lowercased())?.category == "pinned")
        try await mac2.engine.tick()
        #expect(mac2.store.item(withID: item.id)?.isPinned == true)
    }

    @Test func idleTicksOnlyPullAndChangesStillGoOut() async throws {
        let server = FakeSyncServer()
        let user = try await FakeUser.make("alice", on: server)
        let mac = try FakeDevice(user)
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        mac.engine.now = { clock }
        mac.store.ingest(.text("first"))
        try await mac.engine.tick()
        let afterFirst = await server.seq

        // Nothing changed: no upload, no commit.
        var commits = 0
        let signal = mac.store.onCommit
        mac.store.onCommit = { commits += 1; signal?() }
        try await mac.engine.tick()
        #expect(await server.seq == afterFirst)
        #expect(commits == 0)

        // A local change (signalled by the store's commit) goes out on the next tick.
        mac.store.ingest(.text("second"))
        try await mac.engine.tick()
        #expect(await server.live(space: user.personal).count == 2)

        // Safety net: even a change nothing signalled is sent by the periodic full pass.
        let item = try #require(mac.store.allItems().first { $0.text == "first" })
        item.isPinned = true
        try await mac.engine.tick()
        #expect(await server.live(space: user.personal).first { $0.id == lower(item.id) }?.category == "history")
        clock = clock.addingTimeInterval(SyncEngine.fullPushInterval + 1)
        try await mac.engine.tick()
        #expect(await server.live(space: user.personal).first { $0.id == lower(item.id) }?.category == "pinned")
    }

    @Test func aPulledPageIsCommittedOnce() async throws {
        let server = FakeSyncServer()
        let user = try await FakeUser.make("alice", on: server)
        let mac1 = try FakeDevice(user), mac2 = try FakeDevice(user)
        for i in 0..<300 { mac1.snippets.create(name: "s\(i)", body: "body \(i)") }
        try await mac1.engine.tick()
        var commits = 0
        let signal = mac2.snippets.onCommit
        mac2.snippets.onCommit = { commits += 1; signal?() }
        try await mac2.engine.tick()
        #expect(mac2.snippets.all().count == 300)
        #expect(commits == 1)
    }

    @Test func imagesFromAnotherMacDownloadInParallelWithLocalThumbnails() async throws {
        let server = FakeSyncServer()
        let user = try await FakeUser.make("alice", on: server)
        let mac1 = try FakeDevice(user), mac2 = try FakeDevice(user)
        let context = CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        let image = try #require(context.makeImage())
        let png = try #require(ImageProcessor.encodePNG(image))
        for i in 0..<12 {
            try mac1.store.blobs.write(png, name: "pic\(i).png")
            try mac1.store.blobs.write(png, name: "pic\(i)-thumb.png")
            mac1.store.ingest(ProcessedCapture(kind: .image, text: "", preview: "Image", fileURLs: [], hash: "image:px:64x48:\(i)",
                                               imageFile: "pic\(i).png", thumbnailFile: "pic\(i)-thumb.png", imageWidth: 64, imageHeight: 48))
        }
        try await mac1.engine.tick()

        await server.setDownloadDelay(.milliseconds(40))
        try await mac2.engine.tick()
        let images = mac2.store.allItems().filter { $0.kind == .image }
        #expect(images.count == 12)
        #expect(images.allSatisfy { $0.imageFile != nil && $0.thumbnailFile != nil })
        // One download per image (thumbnails are made locally), several at a time.
        #expect(await server.downloads.count == 12)
        #expect(await server.maxConcurrentDownloads > 1)
        #expect(await server.maxConcurrentDownloads <= SyncEngine.parallelDownloads)
    }

    @Test func imagesTravelAsEncryptedBlobs() async throws {
        let server = FakeSyncServer()
        let user = try await FakeUser.make("alice", on: server)
        let mac1 = try FakeDevice(user), mac2 = try FakeDevice(user)
        let png = Data((0..<500).map { UInt8($0 % 251) })
        try mac1.store.blobs.write(png, name: "pic.png")
        try mac1.store.blobs.write(Data([9, 9]), name: "pic-thumb.png")
        mac1.store.ingest(ProcessedCapture(kind: .image, text: "", preview: "Image", fileURLs: [], hash: "image:px:2x2:abc",
                                           imageFile: "pic.png", thumbnailFile: "pic-thumb.png", imageWidth: 2, imageHeight: 2))
        try await mac1.engine.tick()
        let remote = try #require(await server.live(space: user.personal).first)
        #expect(remote.blobIds.count == 2)

        try await mac2.engine.tick()
        let item = try #require(mac2.store.allItems().first)
        #expect(item.kind == .image && item.imageWidth == 2)
        let file = try #require(item.imageFile)
        #expect(try Data(contentsOf: mac2.store.blobs.url(for: file)) == png)
        #expect(item.thumbnailFile != nil)

        // Pinning re-encrypts the item but reuses the uploaded blobs.
        mac1.store.togglePin(try #require(mac1.store.allItems().first))
        try await mac1.engine.tick()
        #expect(await server.live(space: user.personal).first?.blobIds == remote.blobIds)
    }

    @Test func filesTravelAsEncryptedBlobsAndArriveAsFiles() async throws {
        let server = FakeSyncServer()
        let user = try await FakeUser.make("alice", on: server)
        let mac1 = try FakeDevice(user), mac2 = try FakeDevice(user)
        let dir = FileManager.default.temporaryDirectory.appending(path: "SyncFiles-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir.appending(path: "Folder"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let report = Data((0..<3000).map { UInt8($0 % 241) })
        try report.write(to: dir.appending(path: "Report.pdf"))
        try Data("hello".utf8).write(to: dir.appending(path: "notes.txt"))
        let urls = [dir.appending(path: "Report.pdf"), dir.appending(path: "notes.txt"), dir.appending(path: "Folder")]
        mac1.store.ingest(ProcessedCapture(kind: .file, text: urls.map(\.path).joined(separator: "\n"), preview: "3 files",
                                           fileURLs: urls, hash: ContentHasher.hash(fileURLs: urls)))
        try await mac1.engine.tick()
        let remote = try #require(await server.live(space: user.personal).first)
        #expect(remote.blobIds.count == 3)   // the empty folder travels as a zip too

        try await mac2.engine.tick()
        let item = try #require(mac2.store.allItems().first)
        defer { mac2.store.delete(item) }
        #expect(item.kind == .file)
        #expect(item.fileURLs.map(\.lastPathComponent) == ["Report.pdf", "notes.txt", "Folder"])
        #expect(item.fileURLs.allSatisfy { $0.path.hasPrefix(AppPaths.syncedFilesDirectory.path) })
        #expect(try Data(contentsOf: item.fileURLs[0]) == report)

        // Nothing changes on the next round trip: no re-upload, no re-download.
        try await mac2.engine.tick()
        try await mac1.engine.tick()
        #expect(await server.live(space: user.personal).first?.blobIds == remote.blobIds)
        #expect(await server.live(space: user.personal).first?.seq == remote.seq)

        let folder = AppPaths.syncedFilesFolder(for: item.id)
        mac2.store.delete(item)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func aFileShowsAsDownloadingUntilItArrives() async throws {
        let server = FakeSyncServer()
        let user = try await FakeUser.make("alice", on: server)
        let mac1 = try FakeDevice(user), mac2 = try FakeDevice(user)
        let dir = FileManager.default.temporaryDirectory.appending(path: "SyncFiles-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let urls = [dir.appending(path: "Big.mov"), dir.appending(path: "notes.txt")]
        try Data(count: 5000).write(to: urls[0])
        try Data("hello".utf8).write(to: urls[1])
        mac1.store.ingest(ProcessedCapture(kind: .file, text: urls.map(\.path).joined(separator: "\n"), preview: "2 files",
                                           fileURLs: urls, hash: ContentHasher.hash(fileURLs: urls)))
        try await mac1.engine.tick()

        await server.setDownloadDelay(.milliseconds(200))
        var seen: [[IncomingDownload]] = []
        mac2.engine.onDownloadsChanged = { seen.append($0) }
        let tick = Task { try await mac2.engine.tick() }
        let deadline = ContinuousClock.now + .seconds(5)
        while mac2.engine.downloads.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let download = try #require(mac2.engine.downloads.first)
        #expect(download.name == "Big.mov and 1 more")
        #expect(download.spaceId == user.personal)
        #expect(download.total == Int64(5000 + 5 + 2 * SyncCrypto.sealOverhead))
        #expect(mac2.store.item(withID: download.id) == nil)

        try await tick.value
        #expect(mac2.engine.downloads.isEmpty)
        #expect(seen.last == [])
        let item = try #require(mac2.store.item(withID: download.id))
        defer { mac2.store.delete(item) }
        #expect(item.fileURLs.count == 2)
    }

    @Test func aDownloadThatFailsStopsShowing() async throws {
        let server = FakeSyncServer()
        let user = try await FakeUser.make("alice", on: server)
        let mac1 = try FakeDevice(user), mac2 = try FakeDevice(user)
        let dir = FileManager.default.temporaryDirectory.appending(path: "SyncFiles-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "Gone.zip")
        try Data(count: 100).write(to: url)
        mac1.store.ingest(ProcessedCapture(kind: .file, text: url.path, preview: "Gone.zip",
                                           fileURLs: [url], hash: ContentHasher.hash(fileURLs: [url])))
        try await mac1.engine.tick()
        await server.loseBlobs()

        var seen: [[IncomingDownload]] = []
        mac2.engine.onDownloadsChanged = { seen.append($0) }
        try await mac2.engine.tick()
        #expect(seen.contains { $0.first?.name == "Gone.zip" })
        #expect(mac2.engine.downloads.isEmpty)
        for item in mac2.store.allItems() { mac2.store.delete(item) }
    }

    @Test func filesTooBigOrTooManyAreRefusedForGroups() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "GroupShare-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func file(_ name: String, size: Int) throws -> URL {
            let url = dir.appending(path: name)
            FileManager.default.createFile(atPath: url.path, contents: nil)
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(size))      // sparse: instant, no real 100 MB
            try handle.close()
            return url
        }
        let limit = SyncConfig.maxBlobCiphertext - SyncCrypto.sealOverhead
        let fits = try file("fits.mov", size: 30 * 1024 * 1024)
        let edge = try file("edge.mov", size: limit)
        let big = try file("big.mov", size: limit + 1)
        #expect(SyncEngine.groupShareProblem(fileURLs: [fits, edge]) == nil)
        let problem = try #require(SyncEngine.groupShareProblem(fileURLs: [fits, big]))
        #expect(problem.contains("big.mov"))
        #expect(problem.contains("100 MB"))
        let many = try (0...SyncConfig.maxFilesPerItem).map { try file("f\($0).txt", size: 1) }
        #expect(SyncEngine.groupShareProblem(fileURLs: many)?.contains("at most") == true)
        #expect(SyncEngine.groupShareProblem(fileURLs: Array(many.prefix(SyncConfig.maxFilesPerItem))) == nil)
        #expect(SyncEngine.groupShareProblem(fileURLs: [dir])?.contains("“\(dir.lastPathComponent)” is over 100 MB") == true)
        let small = dir.appending(path: "Small", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: small, withIntermediateDirectories: true)
        try Data("hi".utf8).write(to: small.appending(path: "a.txt"))
        #expect(SyncEngine.groupShareProblem(fileURLs: [small, fits]) == nil)
    }

    @Test func foldersTravelAsZipsAndArriveAsFolders() async throws {
        let server = FakeSyncServer()
        let user = try await FakeUser.make("alice", on: server)
        let mac1 = try FakeDevice(user), mac2 = try FakeDevice(user)
        let dir = FileManager.default.temporaryDirectory.appending(path: "SyncFolders-\(UUID())", directoryHint: .isDirectory)
        let project = dir.appending(path: "Project", directoryHint: .isDirectory)
        let nested = project.appending(path: "Sub/Deeper", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let big = Data((0..<200_000).map { UInt8($0 % 251) })
        try big.write(to: project.appending(path: "data.bin"))
        try Data("grüß dich".utf8).write(to: nested.appending(path: "Ünï ☃.txt"))
        try FileManager.default.createSymbolicLink(at: project.appending(path: "link"), withDestinationURL: URL(filePath: "/etc"))
        let urls = [project]
        mac1.store.ingest(ProcessedCapture(kind: .file, text: project.path, preview: "Project",
                                           fileURLs: urls, hash: ContentHasher.hash(fileURLs: urls)))
        try await mac1.engine.tick()
        let remote = try #require(await server.live(space: user.personal).first)
        #expect(remote.blobIds.count == 1)

        try await mac2.engine.tick()
        let item = try #require(mac2.store.allItems().first)
        defer { mac2.store.delete(item) }
        let received = try #require(item.fileURLs.first)
        #expect(item.fileURLs.count == 1)
        #expect(received.lastPathComponent == "Project")
        #expect(try Data(contentsOf: received.appending(path: "data.bin")) == big)
        let text = received.appending(path: "Sub/Deeper/Ünï ☃.txt")
        #expect(try String(contentsOf: text, encoding: .utf8) == "grüß dich")
        #expect(!FileManager.default.fileExists(atPath: received.appending(path: "link").path))   // symlinks stay home

        // Neither side sends it again.
        try await mac2.engine.tick()
        try await mac1.engine.tick()
        try await mac2.engine.tick()
        #expect(await server.live(space: user.personal).first?.blobIds == remote.blobIds)
        #expect(await server.live(space: user.personal).first?.seq == remote.seq)
    }

    @Test func receivedZipsCantEscapeTheirFolder() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "Unpack-\(UUID())", directoryHint: .isDirectory)
        let source = dir.appending(path: "src/aa", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("x".utf8).write(to: source.appending(path: "evil.txt"))
        let zip = dir.appending(path: "a.zip")
        try FolderArchive.write(dir.appending(path: "src"), to: zip)
        // Rename "aa/…" to "../…" in both headers: same length, so the zip stays valid.
        var bytes = [UInt8](try Data(contentsOf: zip))
        let from = Array("aa/".utf8), to = Array("../".utf8)
        for i in 0...(bytes.count - from.count) where Array(bytes[i..<i + from.count]) == from {
            bytes.replaceSubrange(i..<i + from.count, with: to)
        }
        try Data(bytes).write(to: zip)
        let target = dir.appending(path: "out/target", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(!FolderArchive.unpack(zip, into: target))
        #expect(!FileManager.default.fileExists(atPath: dir.appending(path: "out/evil.txt").path))
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }

    @Test func downloadProgressAddsUpBlobsAndWaitsForUnknownSizes() {
        let meter = DownloadMeter(expected: ["a": 100, "b": 0])
        meter.update("a", received: 40, expected: -1)
        #expect(meter.bytes.received == 40)
        #expect(meter.bytes.total == 0)        // b's size isn't known yet
        meter.update("b", received: 10, expected: 300)
        #expect(meter.bytes.received == 50)
        #expect(meter.bytes.total == 400)
        let download = IncomingDownload(id: UUID(), spaceId: "s", name: "x", startedAt: .now,
                                        received: 200, total: 400)
        #expect(download.fraction == 0.5)
        #expect(IncomingDownload(id: UUID(), spaceId: "s", name: "x", startedAt: .now, received: 5, total: 0).fraction == nil)
    }

    @Test func fileNamesFromOtherDevicesCantEscapeTheirFolder() {
        var taken = Set<String>()
        #expect(SyncEngine.safeFileName("../../.ssh/id_rsa", taken: &taken) == "id_rsa")
        #expect(SyncEngine.safeFileName("..", taken: &taken) == "File")
        #expect(SyncEngine.safeFileName("a:b", taken: &taken) == "a-b")
        #expect(SyncEngine.safeFileName("ID_RSA", taken: &taken) == "ID_RSA 2")
    }

    @Test func filesFromOlderClientsStillArriveAsText() throws {
        let json = Data(#"{"v":1,"type":"clip","kind":"file","files":["file:///tmp/a.txt"],"createdAt":5}"#.utf8)
        guard case .clip(let clip) = try SyncPayload.decode(json) else { return }
        let item = ClipItem(syncID: UUID(), spaceID: "g")
        clip.apply(to: item, localFiles: [])
        #expect(item.kind == .text && item.text == "/tmp/a.txt")
    }

    @Test func deletesBecomeTombstones() async throws {
        let server = FakeSyncServer()
        let user = try await FakeUser.make("alice", on: server)
        let mac1 = try FakeDevice(user), mac2 = try FakeDevice(user)
        let doomed = mac1.store.ingest(.text("delete me"))
        mac1.store.ingest(.text("keep me"))
        let snippet = mac1.snippets.create(name: "Gone")
        try await mac1.engine.tick()
        try await mac2.engine.tick()
        #expect(mac2.store.count() == 2)

        mac1.store.delete(doomed)
        mac1.snippets.delete(snippet)
        try await mac1.engine.tick()
        #expect(await server.item(space: user.personal, id: doomed.id.uuidString.lowercased())?.deleted == "user")
        try await mac2.engine.tick()
        #expect(mac2.texts() == ["keep me"])
        #expect(mac2.snippets.all().isEmpty)
    }

    @Test func firstSyncUploadsNewest200HistoryPlusAllPinnedSnippetsAndSecrets() async throws {
        let server = FakeSyncServer()
        let user = try await FakeUser.make("alice", on: server)
        let mac = try FakeDevice(user)
        let base = Date(timeIntervalSince1970: 100_000)
        for i in 0..<250 { mac.store.ingest(.text("item \(i)"), now: base.addingTimeInterval(Double(i))) }
        for i in 0..<3 {
            let old = mac.store.ingest(.text("pinned \(i)"), now: base.addingTimeInterval(Double(-1_000 - i)))
            mac.store.togglePin(old)
        }
        mac.snippets.create(name: "S1")
        mac.secrets.add(name: "K", value: "v")

        try await mac.engine.tick()
        let live = await server.live(space: user.personal)
        let history = live.filter { $0.category == "history" }
        #expect(history.count == 200)
        #expect(history.map(\.sortAt).min() == base.addingTimeInterval(50).syncMillis)
        #expect(live.filter { $0.category == "pinned" }.count == 3)
        #expect(live.filter { $0.category == "snippet" }.count == 1)
        #expect(live.filter { $0.category == "secret" }.count == 1)
        #expect(mac.store.count() == 253)   // nothing local was dropped
    }

    @Test func trimmedHistoryStaysLocalInThePersonalSpace() async throws {
        let server = FakeSyncServer()
        let user = try await FakeUser.make("alice", on: server)
        let mac1 = try FakeDevice(user), mac2 = try FakeDevice(user)
        let base = Date(timeIntervalSince1970: 100_000)
        for i in 0..<200 { mac1.store.ingest(.text("old \(i)"), now: base.addingTimeInterval(Double(i))) }
        try await mac1.engine.tick()
        let oldest = try #require(mac1.store.items(inSpace: nil).last)

        try await mac2.engine.tick()
        mac2.store.ingest(.text("brand new"), now: base.addingTimeInterval(10_000))
        try await mac2.engine.tick()   // the server trims `oldest`
        #expect(await server.item(space: user.personal, id: oldest.id.uuidString.lowercased())?.deleted == "trimmed")
        #expect(mac2.store.count() == 201)

        try await mac1.engine.tick()
        #expect(mac1.store.count() == 201)
        #expect(mac1.store.item(withID: oldest.id) != nil)
        #expect(mac1.engine.meta(for: oldest.id.uuidString.lowercased())?.detached == true)
        #expect(await server.live(space: user.personal).count == 200)
    }

    // The server's newest 200 aren't always this Mac's: items it lacks push older ones of its own
    // out. Those went up, were trimmed and went up again on every full pass, images included.
    @Test func trimmedHistoryIsNotSentAgainUntilCopiedAgain() async throws {
        let server = FakeSyncServer()
        let user = try await FakeUser.make("alice", on: server)
        let mac1 = try FakeDevice(user), mac2 = try FakeDevice(user)
        let base = Date(timeIntervalSince1970: 100_000)
        for i in 0..<200 { mac1.store.ingest(.text("newer \(i)"), now: base.addingTimeInterval(Double(i))) }
        try await mac1.engine.tick()

        // Lets go of the newer ones without deleting them elsewhere, as retention does.
        try await mac2.engine.tick()
        let received = mac2.store.items(inSpace: nil)
        mac2.engine.forget(received.map(\.id))
        for item in received { mac2.store.removeSynced(item) }
        mac2.store.commitSynced()
        let old = try ingestImage(mac2.store, seed: 21, now: base.addingTimeInterval(-500))
        try await mac2.engine.tick()
        #expect(await server.item(space: user.personal, id: lower(old.id))?.deleted == "trimmed")
        let registrations = await server.registrations
        for _ in 0..<3 {
            mac2.engine.noteLocalChange()
            try await mac2.engine.tick()
        }
        #expect(await server.putAttempts[lower(old.id)] == 1)
        #expect(await server.registrations == registrations)
        #expect(mac2.store.item(withID: old.id) != nil)

        mac2.store.touch(old, now: base.addingTimeInterval(5_000))
        mac2.engine.noteLocalChange()
        try await mac2.engine.tick()
        #expect(await server.putAttempts[lower(old.id)] == 2)
        let again = await server.item(space: user.personal, id: lower(old.id))
        #expect(again?.deleted == nil && again?.blobIds.count == 2)
    }

    @Test func trimmedHistoryIsDeletedInAGroup() async throws {
        let server = FakeSyncServer()
        let alice = try await FakeUser.make("alice", on: server)
        let bob = try await FakeUser.make("bob", on: server)
        let group = try await makeGroup("Team", owner: alice, members: [bob])
        let aliceMac = try FakeDevice(alice), bobMac = try FakeDevice(bob)
        let base = Date(timeIntervalSince1970: 100_000)
        for i in 0..<200 { aliceMac.store.ingest(.text("g \(i)"), spaceID: group, now: base.addingTimeInterval(Double(i))) }
        try await aliceMac.engine.tick()
        let oldest = try #require(aliceMac.store.items(inSpace: group).last)

        try await bobMac.engine.tick()
        #expect(bobMac.store.items(inSpace: group).count == 200)
        #expect(bobMac.engine.allSpaces().first { $0.id == group }?.name == "Team")
        bobMac.store.ingest(.text("from bob"), spaceID: group, now: base.addingTimeInterval(10_000))
        try await bobMac.engine.tick()
        #expect(bobMac.store.item(withID: oldest.id) == nil)

        try await aliceMac.engine.tick()
        #expect(aliceMac.store.items(inSpace: group).count == 200)
        #expect(aliceMac.store.item(withID: oldest.id) == nil)
        #expect(aliceMac.texts(inSpace: group).contains("from bob"))
    }

    @Test func conflictAppliesTheServersNewerVersion() async throws {
        let server = FakeSyncServer()
        let user = try await FakeUser.make("alice", on: server)
        let mac1 = try FakeDevice(user), mac2 = try FakeDevice(user)
        let snippet = mac1.snippets.create(name: "Shared", body: "v1")
        snippet.updatedAt = Date(timeIntervalSince1970: 1_000)
        try await mac1.engine.tick()
        try await mac2.engine.tick()

        let remoteCopy = try #require(mac2.snippets.snippet(withID: snippet.id))
        remoteCopy.body = "v2 from mac2"
        remoteCopy.updatedAt = Date(timeIntervalSince1970: 3_000)
        mac2.engine.noteLocalChange()   // what SnippetStore.didEdit signals, without its timestamp
        try await mac2.engine.tick()

        // mac1 edited earlier and never saw mac2's version before pushing (its cursor skips it).
        snippet.body = "older edit on mac1"
        snippet.updatedAt = Date(timeIntervalSince1970: 2_000)
        mac1.engine.noteLocalChange()
        let latest = await server.seq
        for space in mac1.engine.allSpaces() { space.since = latest }
        try await mac1.engine.tick()

        #expect(mac1.snippets.snippet(withID: snippet.id)?.body == "v2 from mac2")
        let stored = try #require(await server.item(space: user.personal, id: snippet.id.uuidString.lowercased()))
        #expect(stored.updatedAt == Date(timeIntervalSince1970: 3_000).syncMillis)
    }

    @Test func duplicatesAcrossDevicesConvergeOnTheSmallestID() async throws {
        let server = FakeSyncServer()
        let user = try await FakeUser.make("alice", on: server)
        let mac1 = try FakeDevice(user), mac2 = try FakeDevice(user)
        let a = mac1.store.ingest(.text("same text"), now: Date(timeIntervalSince1970: 1_000))
        let b = mac2.store.ingest(.text("same text"), now: Date(timeIntervalSince1970: 2_000))
        let winner = min(a.id.uuidString.lowercased(), b.id.uuidString.lowercased())

        try await mac1.engine.tick()
        try await mac2.engine.tick()
        try await mac1.engine.tick()

        for mac in [mac1, mac2] {
            let items = mac.store.allItems()
            #expect(items.count == 1)
            #expect(items.first?.id.uuidString.lowercased() == winner)
            #expect(items.first?.copyCount == 2)
            #expect(items.first?.lastCopiedAt == Date(timeIntervalSince1970: 2_000))
        }
        #expect(await server.live(space: user.personal).map(\.id) == [winner])
    }

    @Test func sharedItemsReachGroupMembersAndLeavingRemovesThem() async throws {
        let server = FakeSyncServer()
        let alice = try await FakeUser.make("alice", on: server)
        let bob = try await FakeUser.make("bob", on: server)
        let group = try await makeGroup("Team", owner: alice, members: [bob])
        let aliceMac = try FakeDevice(alice), bobMac = try FakeDevice(bob)
        let original = aliceMac.store.ingest(.text("for the team"))
        try await aliceMac.engine.tick()
        let shared = aliceMac.store.shareCopy(of: original, toSpace: group)
        #expect(shared.id != original.id)
        try await aliceMac.engine.tick()

        try await bobMac.engine.tick()
        #expect(bobMac.texts(inSpace: group) == ["for the team"])
        #expect(bobMac.texts(inSpace: nil).isEmpty)          // alice's personal items stay hers

        await server.removeMember(space: group, uid: bob.identity.uid)
        try await bobMac.engine.tick()
        #expect(bobMac.store.allItems().isEmpty)
        #expect(bobMac.engine.allSpaces().allSatisfy { $0.id != group })
    }

    @Test func retentionStopsTrackingInsteadOfDeletingRemotely() async throws {
        let server = FakeSyncServer()
        let user = try await FakeUser.make("alice", on: server)
        let mac = try FakeDevice(user)
        let now = Date(timeIntervalSince1970: 1_000_000)
        mac.store.ingest(.text("old"), now: now.addingTimeInterval(-40 * 86_400))
        try await mac.engine.tick()
        mac.store.enforceRetention(maxItems: 0, maxAge: 30 * 86_400, now: now)
        #expect(mac.store.count() == 0)
        try await mac.engine.tick()
        #expect(await server.live(space: user.personal).count == 1)
    }

    @Test func groupHistoryKeepsNewest200LocallyAndPersonalLimitsDontTouchGroups() {
        let container = try! ModelContainer(for: AppEnvironment.schema,
                                            configurations: ModelConfiguration(schema: AppEnvironment.schema, isStoredInMemoryOnly: true))
        let store = ClipStore(context: container.mainContext,
                              blobs: BlobStore(directory: FileManager.default.temporaryDirectory.appending(path: "Ret-\(UUID())")))
        let base = Date(timeIntervalSince1970: 10_000)
        for i in 0..<205 { store.ingest(.text("g\(i)"), spaceID: "group-1", now: base.addingTimeInterval(Double(i))) }
        for i in 0..<5 { store.ingest(.text("p\(i)"), now: base.addingTimeInterval(Double(i))) }
        store.enforceRetention(maxItems: 2, maxAge: nil, now: base.addingTimeInterval(1_000))
        #expect(store.items(inSpace: "group-1").count == 200)
        #expect(store.items(inSpace: nil).count == 2)
        // Dedupe is per space: the same text can live in personal and a group.
        store.ingest(.text("p4"), spaceID: "group-1")
        #expect(store.items(inSpace: "group-1").contains { $0.text == "p4" })
    }
}

// MARK: - Account flows against the fake server

final class MemoryCredentials: SyncSessionStore {
    var saved: StoredSyncSession?
    func load() -> StoredSyncSession? { saved }
    func save(_ session: StoredSyncSession) { saved = session }
    func clear() { saved = nil }
}

/// One Mac's SyncAccount wired to the fake server.
@MainActor
final class AccountHarness {
    let container: ModelContainer
    let store: ClipStore
    let snippets: SnippetStore
    let credentials: MemoryCredentials
    let prefs: Preferences
    let account: SyncAccount
    /// Background ticks can outlive a test; freeing the container would reset the context under
    /// them (the app's container lives as long as the process), so keep every one alive.
    private static var keepAlive: [ModelContainer] = []

    convenience init(_ server: FakeSyncServer, credentials: MemoryCredentials = MemoryCredentials()) throws {
        try self.init(credentials: credentials) { token in FakeClient(server: server, token: token) }
    }

    /// Any API client (the live-server tests pass the real one).
    init(credentials: MemoryCredentials = MemoryCredentials(),
         makeService: @escaping (@escaping @Sendable () async throws -> String) -> any SyncService) throws {
        self.credentials = credentials
        container = try ModelContainer(for: AppEnvironment.schema,
                                       configurations: ModelConfiguration(schema: AppEnvironment.schema, isStoredInMemoryOnly: true))
        Self.keepAlive.append(container)
        store = ClipStore(context: container.mainContext,
                          blobs: BlobStore(directory: FileManager.default.temporaryDirectory.appending(path: "SyncAccount-\(UUID())")))
        snippets = SnippetStore(context: container.mainContext)
        prefs = Preferences(defaults: try #require(UserDefaults(suiteName: "SyncAccountTests-\(UUID())")))
        account = SyncAccount(prefs: prefs, context: container.mainContext, store: store, snippets: snippets,
                              secrets: FakeSecrets(), credentials: credentials, makeService: makeService)
        // As AppEnvironment wires them: every commit is a possible local change.
        store.onCommit = { [account] in account.localChange() }
        snippets.onCommit = { [account] in account.localChange() }
    }

    /// Waits for background ticks, then runs one more to completion.
    func settle() async {
        for _ in 0..<500 where account.isSyncing { try? await Task.sleep(for: .milliseconds(5)) }
        await account.runTick()
        for _ in 0..<500 where account.isSyncing { try? await Task.sleep(for: .milliseconds(5)) }
    }
}

@MainActor
struct SyncAccountTests {
    @Test func signUpThenAnotherMacSignsInWithOriginAndApproval() async throws {
        let server = FakeSyncServer()
        let mac1 = try AccountHarness(server)
        await mac1.account.signUp(email: "  Alice@Example.com ", username: "useralice")
        #expect(mac1.account.state == .signedIn(email: "alice@example.com"))
        let stored = try #require(mac1.credentials.saved)
        #expect(stored.token != nil && stored.accountKey.count == 32 && stored.isDeviceSession == true)
        #expect(await server.accounts["alice@example.com"]?.originSub == "alice@example.com")
        #expect(mac1.account.originLinked == true)

        let mac2 = try AccountHarness(server)
        try await mac2.account.signIn(email: "ALICE@example.com", approvedBy: mac1.account)
        #expect(mac2.account.state == .signedIn(email: "alice@example.com"))
        #expect(mac2.credentials.saved?.uid == stored.uid)
        #expect(mac2.credentials.saved?.accountKey == stored.accountKey)

        // Signing up again with the same Origin account asks the account's devices instead.
        let mac3 = try AccountHarness(server)
        await mac3.account.signUp(email: "alice@example.com", username: "useralice")
        #expect(mac3.account.originSignup == nil)
        #expect(mac3.account.deviceLogin?.isWaiting == true)
        mac3.account.cancelDeviceLogin()
    }

    @Test func aPasswordMacMovesToOriginWithoutThePassword() async throws {
        let server = FakeSyncServer()
        let old = try await legacyMac(server, email: "a@b.at", username: "usera")
        #expect(old.account.isSignedIn && !old.account.isPasswordlessDevice)
        old.store.ingest(.text("before Origin"))
        await old.settle()

        #expect(await old.account.linkOrigin(OriginGrant(accessToken: FakeSyncServer.originToken("a@b.at"))))
        #expect(old.account.isPasswordlessDevice)
        #expect(old.credentials.saved?.devicePrivateKey?.count == 32)
        let account = try #require(await server.accounts["a@b.at"])
        #expect(account.passwordless && account.originSub == "a@b.at")

        // Another Mac signs in with Origin; the moved Mac approves it.
        let mac2 = try AccountHarness(server)
        try await mac2.account.signIn(email: "a@b.at", approvedBy: old.account)
        await mac2.settle()
        #expect(mac2.store.allItems().map(\.text) == ["before Origin"])
    }

    @Test func aSignedOutMacLinksWithTheOldPassword() async throws {
        let server = FakeSyncServer()
        let ak = SyncCrypto.randomBytes(32)
        _ = try await server.legacyAccount(email: "a@b.at", username: "usera", accountKey: ak, privateKey: SyncCrypto.newPrivateKey(), password: "old pass")
        await server.setOriginName("me@origin.at", "roham")
        let mac = try AccountHarness(server)

        // Origin finds no Clipboard2 account; the old one's password proves it and brings its key.
        await mac.account.signInWithOrigin(OriginGrant(accessToken: FakeSyncServer.originToken("me@origin.at")), window: .day)
        #expect(mac.account.originSignup != nil)
        await mac.account.signInToLink(email: "a@b.at", password: "wrong")
        #expect(mac.account.errorMessage == PasswordSignInError.wrongPassword.errorDescription)
        #expect(mac.account.state == .signedOut && mac.account.originSignup != nil)

        await mac.account.signInToLink(email: " A@b.at ", password: "old pass")
        #expect(mac.account.isSignedIn && mac.account.isPasswordlessDevice)
        #expect(mac.account.originSignup == nil && mac.account.originLinked == true)
        #expect(mac.credentials.saved?.accountKey == ak)
        // Origin's name wins; the first Mac still uses the password, so it isn't retired yet.
        #expect(mac.account.username == "roham" && mac.credentials.saved?.username == "roham")
        #expect(await server.accounts["a@b.at"]?.originSub == "me@origin.at")
        #expect(mac.account.accountHasPassword == true)
    }

    @Test func linkingAsksWhichAccountToKeep() async throws {
        let server = FakeSyncServer()
        let fresh = try AccountHarness(server)
        await fresh.account.signUp(email: "me@origin.at", username: "freshone")
        let old = try await legacyMac(server, email: "a@b.at", username: "usera")
        let ended = Flag()
        let grant = OriginGrant(accessToken: FakeSyncServer.originToken("me@origin.at"), end: { await ended.set() })

        #expect(await old.account.linkOrigin(grant) == false)
        #expect(old.account.originConflict?.other.username == "freshone")
        #expect(await !ended.isSet && old.account.originLinked != true)
        await old.account.resolveOriginConflict(keepThis: false)
        #expect(await ended.isSet && old.account.originConflict == nil && old.account.originLinked != true)

        #expect(await old.account.linkOrigin(grant) == false)
        await old.account.resolveOriginConflict(keepThis: true)
        #expect(old.account.originLinked == true && old.account.isPasswordlessDevice)
        #expect(await server.accounts["me@origin.at"]?.originSub == nil)
        #expect(await server.accounts["a@b.at"]?.originSub == "me@origin.at")
    }

    @Test func theOtherAccountComesWithTheConflict() async throws {
        let body = #"{"error":"origin_other_account","message":"x","other":{"uid":"u2","username":"two","items":3,"groups":1,"lastUsedAt":5}}"#
        let api = SyncAPI(base: URL(string: "https://api.example")!, transport: StubTransport(status: 409, body: body)) { "T" }
        await #expect(throws: OriginOtherAccountError(other: .init(uid: "u2", username: "two", items: 3, groups: 1, lastUsedAt: 5))) {
            _ = try await api.linkOrigin(accessToken: "t", devicePublicKey: nil, replaceUid: nil)
        }
    }

    @Test func anEndedPasswordSessionComesBackWithOriginAndNoOtherDevice() async throws {
        let server = FakeSyncServer()
        let old = try await legacyMac(server, email: "a@b.at", username: "usera", linked: true)
        let ak = try #require(old.credentials.saved?.accountKey)
        await old.settle()
        await server.endSessions(uid: try #require(old.credentials.saved?.uid))
        await old.account.runTick()
        #expect(old.account.state == .needsSignIn(email: "a@b.at"))

        await old.account.signInWithOrigin(OriginGrant(accessToken: FakeSyncServer.originToken("a@b.at")), window: .day)
        #expect(old.account.isSignedIn)
        #expect(old.account.deviceLogin == nil)
        #expect(old.credentials.saved?.accountKey == ak)
        #expect(old.account.isPasswordlessDevice)
    }

    @Test func inviteCodeJoinsAGroupOnce() async throws {
        let server = FakeSyncServer()
        let alice = try AccountHarness(server), bob = try AccountHarness(server), carol = try AccountHarness(server)
        await alice.account.signUp(email: "alice@x.at", username: "useralice")
        await bob.account.signUp(email: "bob@x.at", username: "userbob")
        await carol.account.signUp(email: "carol@x.at", username: "usercarol")

        let group = try await alice.account.createGroup(named: "Team Wien")
        #expect(alice.prefs.syncDefaultGroupID == group.id)
        let code = try await alice.account.createInviteCode(for: group)
        #expect(code.count == 32 && SyncCrypto.Invite.parse(code) != nil)
        #expect(try await alice.account.pendingInvites(for: group).count == 1)

        let typed = code.lowercased().replacingOccurrences(of: "-", with: " ")
        let preview = try await bob.account.previewInvite(code: typed)
        #expect(preview.name == "Team Wien" && preview.spaceId == group.id)
        try await bob.account.join(preview)
        #expect(bob.account.groups.map(\.name) == ["Team Wien"])
        #expect(bob.prefs.syncDefaultGroupID == group.id)

        // Single use, and nonsense is caught before any request.
        await #expect(throws: SyncAccountError.inviteNotFound) { try await carol.account.previewInvite(code: code) }
        await #expect(throws: SyncAccountError.invalidInviteCode) { try await carol.account.previewInvite(code: "not-a-code") }

        alice.store.ingest(.text("hi team"), spaceID: group.id)
        await alice.settle()
        await bob.settle()
        #expect(bob.store.items(inSpace: group.id).map(\.text) == ["hi team"])
        #expect(bob.account.groupName(for: group.id) == "Team Wien")
    }

    @Test func groupItemsShowWhoCopiedThem() async throws {
        let server = FakeSyncServer()
        let alice = try AccountHarness(server), bob = try AccountHarness(server)
        await alice.account.signUp(email: "alice@x.at", username: "Alice")
        await bob.account.signUp(email: "bob@x.at", username: "bobby")
        #expect(alice.account.username == "Alice")
        let group = try await alice.account.createGroup(named: "Team")
        try await bob.account.join(try await bob.account.previewInvite(code: try await alice.account.createInviteCode(for: group)))

        let mine = alice.store.ingest(.text("from alice"), spaceID: group.id)
        #expect(alice.account.copiedBy(mine) == "Alice")              // not synced yet: still yours
        #expect(alice.account.copiedBy(alice.store.ingest(.text("personal"))) == nil)
        await alice.settle()
        await bob.settle()
        let received = try #require(bob.store.items(inSpace: group.id).first)
        #expect(bob.account.copiedBy(received) == "Alice")

        // A new name reaches the other member with the next sync.
        #expect(await alice.account.setUsername("  Ali  "))
        await alice.settle()
        await bob.settle()
        #expect(bob.account.copiedBy(received) == "Ali")

        // Taken (any case) and invalid names are refused.
        #expect(await bob.account.setUsername("ALI") == false)
        #expect(bob.account.errorMessage == SyncAccountError.usernameTaken.localizedDescription)
        #expect(await bob.account.setUsername("x") == false)
        #expect(bob.account.username == "bobby")

        // A server without member names: fall back to the group's name.
        await server.setListsMembers(false)
        let other = try AccountHarness(server)
        await other.account.signUp(email: "carol@x.at", username: "carol")
        try await other.account.join(try await other.account.previewInvite(code: try await alice.account.createInviteCode(for: group)))
        await other.settle()
        let seen = try #require(other.store.items(inSpace: group.id).first)
        #expect(other.account.copiedBy(seen) == "Team")
    }

    @Test func itemsSyncedBeforeUsernamesLearnTheirAuthor() async throws {
        let server = FakeSyncServer()
        let alice = try AccountHarness(server), bob = try AccountHarness(server)
        await alice.account.signUp(email: "alice@x.at", username: "Alice")
        await bob.account.signUp(email: "bob@x.at", username: "bobby")
        let group = try await alice.account.createGroup(named: "Team")
        try await bob.account.join(try await bob.account.previewInvite(code: try await alice.account.createInviteCode(for: group)))
        alice.store.ingest(.text("old item"), spaceID: group.id)
        await alice.settle()
        await bob.settle()
        let received = try #require(bob.store.items(inSpace: group.id).first)

        // As on a Mac updated from a version without authors: nothing recorded, no backfill yet.
        let context = bob.container.mainContext
        for meta in try context.fetch(FetchDescriptor<SyncMeta>()) { meta.authorUid = nil }
        for space in try context.fetch(FetchDescriptor<SyncSpace>()) { space.authorsBackfilled = false }
        try context.save()
        bob.account.loadGroups()
        #expect(bob.account.copiedBy(received) == "Team")   // unknown, never shown as bob's own

        await bob.settle()
        #expect(bob.account.copiedBy(received) == "Alice")
    }

    @Test func signUpRefusesATakenOrInvalidUsername() async throws {
        let server = FakeSyncServer()
        let a = try AccountHarness(server), b = try AccountHarness(server)
        await a.account.signUp(email: "a@x.at", username: "sam")
        await b.account.signUp(email: "b@x.at", username: "SAM")
        #expect(!b.account.isSignedIn)
        #expect(b.account.errorMessage == SyncAccountError.usernameTaken.localizedDescription)
        await b.account.signUp(email: "b@x.at", username: "-sam")
        #expect(!b.account.isSignedIn)
        #expect(SyncAccount.usernameProblem("ab") != nil)
        #expect(SyncAccount.usernameProblem("Größe_2.0") == nil)
        #expect(SyncAccount.usernameProblem("has space") != nil)
        #expect(SyncAccount.usernameProblem(String(repeating: "a", count: 25)) != nil)
    }

    @Test func revokedInvitesStopWorking() async throws {
        let server = FakeSyncServer()
        let alice = try AccountHarness(server), bob = try AccountHarness(server)
        await alice.account.signUp(email: "alice@x.at", username: "useralice")
        await bob.account.signUp(email: "bob@x.at", username: "userbob")
        let group = try await alice.account.createGroup(named: "Ops")
        let code = try await alice.account.createInviteCode(for: group)
        let pending = try #require(try await alice.account.pendingInvites(for: group).first)
        try await alice.account.revoke(pending, in: group)
        await #expect(throws: SyncAccountError.inviteNotFound) { try await bob.account.previewInvite(code: code) }
    }

    @Test func signOutAndDeleteAccount() async throws {
        let server = FakeSyncServer()
        let mac = try AccountHarness(server)
        await mac.account.signUp(email: "a@b.at", username: "usera")
        let group = try await mac.account.createGroup(named: "G")
        mac.store.ingest(.text("mine"))
        mac.store.ingest(.text("group item"), spaceID: group.id)
        await mac.settle()

        mac.account.signOut()
        #expect(mac.account.state == .signedOut)
        #expect(mac.credentials.saved == nil)
        #expect(mac.store.allItems().map(\.text) == ["mine"])     // personal history stays

        let other = try AccountHarness(server)
        await other.account.signUp(email: "b@b.at", username: "userb")
        #expect(await other.account.deletePasswordlessAccount(confirm: "someone") == false)
        #expect(await other.account.deletePasswordlessAccount(confirm: "userb"))
        #expect(other.account.state == .signedOut)
        #expect(await server.accounts["b@b.at"] == nil)
    }
}

// MARK: - October 2026 hardening (docs/sync/HARDENING-2026-10.md)

/// An image clip with its own (fake) PNG and thumbnail.
@MainActor
@discardableResult
func ingestImage(_ store: ClipStore, seed: Int, spaceID: String? = nil, now: Date = .now) throws -> ClipItem {
    let name = "img-\(UUID().uuidString)"
    try store.blobs.write(Data((0..<2_000).map { UInt8(($0 * (seed + 3)) % 251) }), name: name + ".png")
    try store.blobs.write(Data([UInt8(seed % 256), 1, 2]), name: name + "-thumb.png")
    return store.ingest(ProcessedCapture(kind: .image, text: "", preview: "Image", fileURLs: [], hash: "image:px:2x2:\(seed)",
                                         imageFile: name + ".png", thumbnailFile: name + "-thumb.png", imageWidth: 2, imageHeight: 2),
                        spaceID: spaceID, now: now)
}

private func lower(_ id: UUID) -> String { id.uuidString.lowercased() }

private func quarantine(of url: URL) -> String? {
    let size = getxattr(url.path, "com.apple.quarantine", nil, 0, 0, 0)
    guard size > 0 else { return nil }
    var buffer = [UInt8](repeating: 0, count: size)
    guard getxattr(url.path, "com.apple.quarantine", &buffer, size, 0, 0) == size else { return nil }
    return String(decoding: buffer, as: UTF8.self)
}

@MainActor
struct SyncHardeningTests {
    // Bug 1: a tick's own commits (and the user's) used to cancel the running tick.
    @Test func aTickWithThreeImagesWhileLocalChangesFireLandsThemAll() async throws {
        let server = FakeSyncServer()
        let mac1 = try AccountHarness(server), mac2 = try AccountHarness(server)
        await mac1.account.signUp(email: "a@x.at", username: "usera")
        try await mac2.account.signIn(email: "a@x.at", approvedBy: mac1.account)
        await mac2.settle()
        for seed in 0..<3 { try ingestImage(mac1.store, seed: seed) }
        await mac1.settle()
        let personal = try #require(mac1.credentials.saved?.personalSpaceId)
        #expect(await server.live(space: personal).count == 3)

        // One sync on mac2 while local changes keep firing: every image lands in that one tick.
        let spam = Task { @MainActor in
            for _ in 0..<400 {
                mac2.account.localChange()
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        await mac2.account.syncAndWait(timeout: .seconds(10))
        spam.cancel()
        let images = mac2.store.items(inSpace: nil)
        #expect(images.count == 3)
        #expect(images.allSatisfy { $0.kind == .image && $0.imageFile != nil })
        #expect(mac2.account.lastSyncError == nil)
        #expect(mac2.account.status != .offline)
    }

    // Bug 2 and 3: refused items are sent once, and deletions go out first.
    @Test func refusedItemsUploadOnceAndDeletionsStillGoOut() async throws {
        let server = FakeSyncServer()
        let user = try await FakeUser.make("alice", on: server)
        let mac = try FakeDevice(user)
        let doomed = mac.store.ingest(.text("delete me later"))
        let other = mac.store.ingest(.text("also deleted later"))
        try await mac.engine.tick()

        let refusedText = mac.store.ingest(.text("the server refuses this"))
        let refusedImage = try ingestImage(mac.store, seed: 7)
        await server.refuse(lower(refusedText.id), with: .server(status: 400, code: "invalid", message: "", retryAfter: nil))
        await server.refuse(lower(refusedImage.id), with: .server(status: 413, code: "too_large", message: "", retryAfter: nil))
        let registrationsBefore = await server.registrations
        for _ in 0..<3 { try await mac.engine.tick() }
        #expect(await server.putAttempts[lower(refusedText.id)] == 1)
        #expect(await server.putAttempts[lower(refusedImage.id)] == 1)
        #expect(await server.registrations - registrationsBefore == 2)   // image and thumbnail, once

        // A rate limit on uploads doesn't hold back deletions: they go first.
        mac.store.delete(doomed)
        mac.store.ingest(.text("new while rate limited"))
        await server.setRateLimited(true)
        await #expect(throws: SyncAPIError.self) { try await mac.engine.tick() }
        #expect(await server.item(space: user.personal, id: lower(doomed.id))?.deleted == "user")
        await server.setRateLimited(false)

        // Over quota: refused once, retried after a deletion frees space.
        let overQuota = mac.store.ingest(.text("over quota"))
        await server.refuse(lower(overQuota.id), with: .server(status: 413, code: "quota_exceeded", message: "", retryAfter: nil, scope: "group"))
        try await mac.engine.tick()
        try await mac.engine.tick()
        #expect(await server.putAttempts[lower(overQuota.id)] == 1)
        #expect(mac.engine.problem?.contains("group's sync storage is full") == true)
        await server.clearRefusal(lower(overQuota.id))
        mac.store.delete(other)
        try await mac.engine.tick()
        #expect(await server.item(space: user.personal, id: lower(overQuota.id))?.deleted == nil)
        #expect(await server.putAttempts[lower(overQuota.id)] == 2)
    }

    // A write refused by the rate limit after its image went up: the retry doesn't upload it again.
    @Test func aRateLimitedImageIsUploadedOnce() async throws {
        let server = FakeSyncServer()
        let user = try await FakeUser.make("alice", on: server)
        let mac = try FakeDevice(user)
        try await mac.engine.tick()
        let image = try ingestImage(mac.store, seed: 11)
        await server.setRateLimited(true)
        let before = await server.registrations
        for _ in 0..<3 {
            await #expect(throws: SyncAPIError.self) { try await mac.engine.tick() }
        }
        await server.setRateLimited(false)
        try await mac.engine.tick()
        #expect(await server.registrations - before == 2)   // image and thumbnail, once
        #expect(await server.item(space: user.personal, id: lower(image.id))?.blobIds.count == 2)
    }

    // A sync the rate limit keeps cutting short isn't "Synced", and waits longer each time.
    @Test func aRateLimitedSyncShowsAndBacksOff() async throws {
        let server = FakeSyncServer()
        let mac = try await legacyMac(server, email: "a@x.at", username: "usera", linked: true)
        await mac.settle()
        #expect(mac.account.status == .idle)
        await server.setRateLimited(true)
        mac.store.ingest(.text("stuck here"))
        var now = Date.now
        mac.account.clock = { now }
        var waits: [TimeInterval] = []
        for _ in 0..<4 {
            await mac.account.runTick()
            #expect(mac.account.status == .waiting)
            let until = try #require(mac.account.backoffUntil)
            waits.append(until.timeIntervalSince(now).rounded())
            now = until
        }
        #expect(waits == [1, 2, 4, 8])
        await server.setRateLimited(false)
        await mac.account.runTick()
        #expect(mac.account.status == .idle && mac.account.rateLimits == 0)
    }

    // Bug 4: retention while the session has ended must not become DELETEs later.
    @Test func retentionWhileTheSessionIsPausedSendsNoDelete() async throws {
        let server = FakeSyncServer()
        let mac = try await legacyMac(server, email: "a@x.at", username: "usera", linked: true)
        mac.store.ingest(.text("old"), now: .now.addingTimeInterval(-40 * 86_400))
        await mac.settle()
        let personal = try #require(mac.credentials.saved?.personalSpaceId)
        #expect(await server.live(space: personal).count == 1)

        let uid = try #require(mac.credentials.saved?.uid)
        await server.endSessions(uid: uid)
        await mac.account.runTick()
        #expect(mac.account.state == .needsSignIn(email: "a@x.at"))
        #expect(mac.account.engine == nil)
        mac.store.enforceRetention(maxItems: 0, maxAge: 30 * 86_400)
        #expect(mac.store.count() == 0)

        await mac.account.signInWithOrigin(OriginGrant(accessToken: FakeSyncServer.originToken("a@x.at")), window: .day)
        await mac.settle()
        #expect(await server.deleteRequests.isEmpty)
        #expect(await server.live(space: personal).count == 1)
    }

    // Bug 6: files map to blobs by path and size, never by position.
    @Test func fileClipKeepsEachFilesOwnBytesAfterOneIsDeleted() async throws {
        let server = FakeSyncServer()
        let user = try await FakeUser.make("alice", on: server)
        let mac1 = try FakeDevice(user)
        let dir = FileManager.default.temporaryDirectory.appending(path: "SyncIntegrity-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appending(path: "A.bin"), b = dir.appending(path: "B.txt")
        try Data((0..<4_000).map { UInt8($0 % 199) }).write(to: a)
        let bBytes = Data("bytes of B".utf8)
        try bBytes.write(to: b)
        let item = mac1.store.ingest(ProcessedCapture(kind: .file, text: [a, b].map(\.path).joined(separator: "\n"), preview: "2 files",
                                                      fileURLs: [a, b], hash: ContentHasher.hash(fileURLs: [a, b])))
        try await mac1.engine.tick()
        #expect(await server.live(space: user.personal).first?.blobIds.count == 2)

        try FileManager.default.removeItem(at: a)
        mac1.store.togglePin(item)
        try await mac1.engine.tick()
        let remote = try #require(await server.item(space: user.personal, id: lower(item.id)))
        #expect(remote.category == "pinned" && remote.blobIds.count == 1)

        let fresh = try FakeDevice(user)
        try await fresh.engine.tick()
        let received = try #require(fresh.store.item(withID: item.id))
        defer { fresh.store.delete(received) }
        #expect(received.kind == .file)
        #expect(received.fileURLs.map(\.lastPathComponent) == ["B.txt"])
        #expect(try Data(contentsOf: received.fileURLs[0]) == bBytes)
        // Received files are marked as downloaded, naming Clipboard2.
        #expect(quarantine(of: received.fileURLs[0])?.contains("Clipboard2") == true)

        // The receiver re-pushes without uploading the file again.
        let registrations = await server.registrations
        fresh.store.setLabel("Kept", for: received)
        try await fresh.engine.tick()
        #expect(await server.registrations == registrations)
        #expect(await server.item(space: user.personal, id: lower(item.id))?.blobIds == remote.blobIds)
    }

    // Bug 7: a full resync resumes after an interruption and never resurrects deleted items.
    @Test func interruptedResyncResumesAndKeepsDeletionsDeleted() async throws {
        let server = FakeSyncServer()
        let user = try await FakeUser.make("alice", on: server)
        let group = try await makeGroup("Team", owner: user)
        let mac1 = try FakeDevice(user), mac2 = try FakeDevice(user)
        let history = mac1.store.ingest(.text("history deleted long ago"))
        let kept = mac1.store.ingest(.text("still on the server"))
        let pinned = mac1.store.ingest(.text("pinned deleted long ago"))
        mac1.store.togglePin(pinned)
        let groupItem = mac1.store.ingest(.text("group item deleted long ago"), spaceID: group)
        try await mac1.engine.tick()
        try await mac2.engine.tick()
        #expect(mac2.store.count() == 4)

        // Deleted elsewhere more than 90 days ago: even the tombstones are gone.
        for id in [history.id, pinned.id] { await server.purge(space: user.personal, id: lower(id)) }
        await server.purge(space: group, id: lower(groupItem.id))
        await server.requireReset(space: user.personal, thenFail: .network("offline"))
        await #expect(throws: SyncAPIError.self) { try await mac2.engine.tick() }
        #expect(mac2.engine.allSpaces().first { $0.id == user.personal }?.resyncing == true)

        try await mac2.engine.tick()
        #expect(mac2.engine.allSpaces().first { $0.id == user.personal }?.resyncing == false)
        #expect(mac2.store.item(withID: pinned.id) == nil)
        #expect(mac2.store.item(withID: kept.id) != nil)
        #expect(mac2.store.item(withID: history.id) != nil)              // personal history stays here…
        #expect(mac2.engine.meta(for: lower(history.id))?.detached == true)
        try await mac2.engine.tick()
        #expect(await server.item(space: user.personal, id: lower(history.id)) == nil)   // …but isn't pushed back

        await server.requireReset(space: group)
        try await mac2.engine.tick()
        #expect(mac2.store.item(withID: groupItem.id) == nil)            // group history goes
    }

    // Bug 9: Synced Files folders don't outlive their file clip.
    @Test func syncedFilesFoldersAreRemovedAndSwept() throws {
        let container = try ModelContainer(for: AppEnvironment.schema,
                                           configurations: ModelConfiguration(schema: AppEnvironment.schema, isStoredInMemoryOnly: true))
        let store = ClipStore(context: container.mainContext,
                              blobs: BlobStore(directory: FileManager.default.temporaryDirectory.appending(path: "Leak-\(UUID())")))
        let fm = FileManager.default
        let item = ClipItem(syncID: UUID(), spaceID: nil)
        let folder = AppPaths.syncedFilesFolder(for: item.id)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Report.pdf")
        try Data("pdf".utf8).write(to: file)
        item.kind = .file
        item.fileURLStrings = [file.absoluteString]
        item.text = file.path
        store.insertSynced(item)
        store.commitSynced()

        // A copy shared to a group gets its own folder.
        let copy = store.shareCopy(of: item, toSpace: "group-1")
        #expect(copy.fileURLs.first?.deletingLastPathComponent().standardizedFileURL.path
                == AppPaths.syncedFilesFolder(for: copy.id).standardizedFileURL.path)
        #expect(try Data(contentsOf: try #require(copy.fileURLs.first)) == Data("pdf".utf8))

        store.replaceText(of: item, with: "now text")
        #expect(!fm.fileExists(atPath: folder.path))
        #expect(fm.fileExists(atPath: try #require(copy.fileURLs.first).path))   // the copy keeps its files
        store.delete(copy)

        // The sweep: old orphans go, young ones and live file clips' folders stay.
        let root = fm.temporaryDirectory.appending(path: "Sweep-\(UUID())", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: root) }
        let live = ClipItem(syncID: UUID(), spaceID: nil)
        live.kind = .file
        store.insertSynced(live)
        store.commitSynced()
        let names = ["old-orphan": true, "young-orphan": false, lower(live.id): true]
        for (name, old) in names {
            let dir = root.appending(path: name)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            if old { try fm.setAttributes([.modificationDate: Date.now.addingTimeInterval(-7_200)], ofItemAtPath: dir.path) }
        }
        store.removeOrphanedSyncedFiles(in: root)
        #expect(!fm.fileExists(atPath: root.appending(path: "old-orphan").path))
        #expect(fm.fileExists(atPath: root.appending(path: "young-orphan").path))
        #expect(fm.fileExists(atPath: root.appending(path: lower(live.id)).path))
    }

    // Bug 5: the store opens through the versioned schema and keeps its items; a failure is reported.
    @Test func storeFromTheLastReleaseMigratesAndAFailureIsReported() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "Store-\(UUID())").appending(path: "Clipboard2.store")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        do {
            let v1 = Schema(versionedSchema: StoreSchemaV1.self)
            let old = try ModelContainer(for: v1, configurations: ModelConfiguration(schema: v1, url: url))
            let item = StoreSchemaV1.ClipItem()
            item.text = "kept across the update"
            old.mainContext.insert(item)
            let meta = StoreSchemaV1.SyncMeta()
            meta.localId = "m1"
            old.mainContext.insert(meta)
            try old.mainContext.save()
        }
        let opened = AppEnvironment.openContainer(url: url)
        #expect(opened.error == nil)
        let context = opened.container.mainContext
        #expect(try context.fetch(FetchDescriptor<ClipItem>()).map(\.text) == ["kept across the update"])
        let meta = try #require(try context.fetch(FetchDescriptor<SyncMeta>()).first)
        #expect(meta.localId == "m1" && meta.fileBlobs.isEmpty && !meta.detached)

        // A store file that isn't a database: reported, never replaced.
        let broken = url.deletingLastPathComponent().appending(path: "Broken.store")
        let garbage = Data(repeating: 0x5A, count: 8_192)
        try garbage.write(to: broken)
        let failed = AppEnvironment.openContainer(url: broken)
        #expect(failed.error != nil)
        #expect(try Data(contentsOf: broken) == garbage)
        #expect(try failed.container.mainContext.fetch(FetchDescriptor<ClipItem>()).isEmpty)
    }

    // Main-thread work: unchanged items aren't rebuilt and hashed every tick.
    @Test func unchangedItemsAreSkippedByTheirStamp() async throws {
        let server = FakeSyncServer()
        let user = try await FakeUser.make("alice", on: server)
        let mac = try FakeDevice(user)
        let item = mac.store.ingest(.text("stamp me"))
        try await mac.engine.tick()
        let meta = try #require(mac.engine.meta(for: lower(item.id)))
        #expect(meta.localStamp == SyncEngine.stamp(item))
        mac.store.touch(item)
        #expect(SyncEngine.stamp(item) != meta.localStamp)
        try await mac.engine.tick()
        #expect(mac.engine.meta(for: lower(item.id))?.localStamp == SyncEngine.stamp(item))
    }

    // MARK: Security


    @Test func aSpaceKeyThatChangesIsNotAdoptedUntilLeftAndRejoined() async throws {
        let server = FakeSyncServer()
        let alice = try await FakeUser.make("alice", on: server)
        let bob = try await FakeUser.make("bob", on: server)
        let key = SyncCrypto.randomBytes(32)
        let group = try await makeGroup("Team", owner: alice, members: [bob], key: key)
        let aliceMac = try FakeDevice(alice), bobMac = try FakeDevice(bob)
        var pins: [String: String] = [:]
        bobMac.engine.onPinsChanged = { pins = $0 }
        aliceMac.store.ingest(.text("before"), spaceID: group)
        try await aliceMac.engine.tick()
        try await bobMac.engine.tick()
        #expect(bobMac.texts(inSpace: group) == ["before"])
        #expect(pins[group] == SyncCrypto.sha256Hex(key))

        // The server hands bob a wrap of a different key.
        let other = SyncCrypto.randomBytes(32)
        await server.rewrap(space: group, uid: bob.identity.uid,
                            wrappedKey: try SyncCrypto.wrapSpaceKey(other, spaceId: group, memberUid: bob.identity.uid,
                                                                   memberPublicKey: bob.identity.publicKey))
        aliceMac.store.ingest(.text("after"), spaceID: group)
        try await aliceMac.engine.tick()
        try await bobMac.engine.tick()
        #expect(bobMac.engine.keyMismatches == [group])
        #expect(bobMac.engine.problem?.contains("This group's key changed unexpectedly") == true)
        #expect(bobMac.texts(inSpace: group) == ["before"])    // not wiped, nothing new taken in
        #expect(bobMac.engine.allSpaces().contains { $0.id == group })

        // Leaving clears the pin; joining again starts over.
        await server.removeMember(space: group, uid: bob.identity.uid)
        try await bobMac.engine.tick()
        #expect(pins[group] == nil && bobMac.engine.keyMismatches.isEmpty)
        await server.addMember(space: group, uid: bob.identity.uid,
                               wrappedKey: try SyncCrypto.wrapSpaceKey(key, spaceId: group, memberUid: bob.identity.uid,
                                                                      memberPublicKey: bob.identity.publicKey))
        try await bobMac.engine.tick()
        #expect(bobMac.texts(inSpace: group) == ["before", "after"])
    }

    @Test func revMustMatchAndNeverGoesBack() async throws {
        let server = FakeSyncServer()
        let user = try await FakeUser.make("alice", on: server)
        let mac1 = try FakeDevice(user), mac2 = try FakeDevice(user)
        let snippet = mac1.snippets.create(name: "Sig", body: "v1")
        snippet.updatedAt = Date(timeIntervalSince1970: 1_000)
        try await mac1.engine.tick()
        let id = lower(snippet.id)
        let v1 = try #require(await server.item(space: user.personal, id: id))

        // Every payload carries `rev`, the updatedAt it was written with.
        let key = SyncCrypto.itemKey(spaceKey: try #require(mac1.engine.spaceKey(for: user.personal)))
        let plaintext = try SyncCrypto.open(try #require(v1.ciphertext), key: key,
                                            aad: SyncCrypto.AAD.item(spaceId: user.personal, itemId: id, category: "snippet"))
        #expect(try SyncPayload.decode(plaintext).rev == v1.updatedAt)

        snippet.body = "v2"
        snippet.updatedAt = Date(timeIntervalSince1970: 2_000)
        mac1.engine.noteLocalChange()   // what SnippetStore.didEdit signals, without its timestamp
        try await mac1.engine.tick()
        try await mac2.engine.tick()
        #expect(mac2.snippets.snippet(withID: snippet.id)?.body == "v2")

        // A server serving the older version again (with a new seq) is ignored.
        await server.replay(v1, space: user.personal)
        try await mac2.engine.tick()
        #expect(mac2.snippets.snippet(withID: snippet.id)?.body == "v2")

        // So is an updatedAt that doesn't match the rev inside.
        await server.tamperUpdatedAt(space: user.personal, id: id, to: 9_000_000)
        try await mac2.engine.tick()
        #expect(mac2.engine.meta(for: id)?.updatedAt == Date(timeIntervalSince1970: 2_000).syncMillis)

        // Payloads without rev (older apps) are still accepted.
        let legacy = try SyncCrypto.seal(try SyncPayload.snippet(SnippetPayload(name: "Sig", keyword: "", body: "from an old app",
                                                                                createdAt: 1, updatedAt: 3_000_000)).canonicalJSON(),
                                         key: key, aad: SyncCrypto.AAD.item(spaceId: user.personal, itemId: id, category: "snippet"))
        await server.replay(RemoteItem(id: id, category: "snippet", seq: 0, sortAt: 3_000_000, updatedAt: 3_000_000, deleted: nil,
                                       ciphertext: legacy, blobIds: [], authorUid: user.identity.uid), space: user.personal)
        try await mac2.engine.tick()
        #expect(mac2.snippets.snippet(withID: snippet.id)?.body == "from an old app")
    }

    @Test func receivedTimesAreClampedAndNotPushedBack() async throws {
        let server = FakeSyncServer()
        let user = try await FakeUser.make("alice", on: server)
        let mac1 = try FakeDevice(user), mac2 = try FakeDevice(user)
        let future = Date.now.addingTimeInterval(365 * 86_400)
        let item = mac1.store.ingest(.text("from the future"), now: future)
        try await mac1.engine.tick()
        try await mac2.engine.tick()
        let received = try #require(mac2.store.item(withID: item.id))
        #expect(received.lastCopiedAt <= .now && received.createdAt <= .now)
        let puts = await server.putCount
        try await mac2.engine.tick()
        try await mac2.engine.tick()
        #expect(await server.putCount == puts)
    }

    @Test func clockSkewAndForbiddenAreItemPermanent() async throws {
        let server = FakeSyncServer()
        let alice = try await FakeUser.make("alice", on: server)
        let bob = try await FakeUser.make("bob", on: server)
        let group = try await makeGroup("Team", owner: alice, members: [bob])
        let aliceMac = try FakeDevice(alice), bobMac = try FakeDevice(bob)

        await server.setChecksClock(true)
        let skewed = aliceMac.store.ingest(.text("clock is off"), now: .now.addingTimeInterval(86_400))
        try await aliceMac.engine.tick()
        try await aliceMac.engine.tick()
        #expect(await server.putAttempts[lower(skewed.id)] == 1)
        #expect(aliceMac.engine.problem?.contains("Your clock is off") == true)
        aliceMac.store.delete(skewed)

        let shared = aliceMac.store.ingest(.text("alice's"), spaceID: group)
        try await aliceMac.engine.tick()
        #expect(aliceMac.engine.problem == nil)
        try await bobMac.engine.tick()
        let mine = try #require(bobMac.store.item(withID: shared.id))
        bobMac.store.togglePin(mine)                                    // not bob's to change
        try await bobMac.engine.tick()
        try await bobMac.engine.tick()
        #expect(await server.putAttempts[lower(shared.id)] == 2)        // alice's one, bob's one
        #expect(bobMac.store.item(withID: shared.id)?.isPinned == true)  // the edit stays here
        bobMac.store.delete(try #require(bobMac.store.item(withID: shared.id)))
        try await bobMac.engine.tick()
        try await bobMac.engine.tick()
        #expect(await server.deleteRequests.filter { $0 == lower(shared.id) }.count == 1)
        #expect(await server.item(space: group, id: lower(shared.id))?.deleted == nil)
    }

    // MARK: Features

    @Test func signUpNeedsOnlyAnOriginAccount() async throws {
        let server = FakeSyncServer()
        let alice = try AccountHarness(server)
        await alice.account.signUp(email: "alice@x.at", username: "alice")
        #expect(alice.account.isSignedIn)
        #expect(alice.credentials.saved?.spaceKeyPins?.keys.contains(try #require(alice.credentials.saved?.personalSpaceId)) == true)
    }

    /// Codes for people who sign up without Origin (Windows).
    @Test func signupCodesAreListedUntilRevoked() async throws {
        let server = FakeSyncServer()
        let alice = try AccountHarness(server)
        await alice.account.signUp(email: "alice@x.at", username: "alice")
        let code = try await alice.account.createSignupCode()
        #expect(code.code.count == 19)
        let open = try #require(try await alice.account.openSignupCodes().first { $0.id == code.id })
        try await alice.account.revoke(open)
        #expect(try await alice.account.openSignupCodes().isEmpty)
    }

    @Test func devicesListSignOutAndSendToDevice() async throws {
        let server = FakeSyncServer()
        let mac1 = try AccountHarness(server), mac2 = try AccountHarness(server)
        await mac1.account.signUp(email: "a@x.at", username: "usera")
        try await mac2.account.signIn(email: "a@x.at", approvedBy: mac1.account)
        await mac1.account.refreshDevices()
        await mac2.account.refreshDevices()
        #expect(mac1.account.devices.count == 2)
        #expect(mac1.account.devices.first?.isCurrent == true)
        let mac2Device = try #require(mac2.account.devices.first { $0.isCurrent })
        #expect(mac2.credentials.saved?.deviceId == mac2Device.id)

        var sentFrom: String?
        mac2.account.onItemSentHere = { sentFrom = $0 }
        let item = mac1.store.ingest(.text("for the other Mac"), now: .now.addingTimeInterval(-3_600))
        await mac1.settle()
        await mac2.settle()
        #expect(sentFrom == nil)                       // arrived normally: no notice
        mac2.store.ingest(.text("newer on mac2"))

        await #expect(throws: SyncAccountError.cantSendToThisDevice) {
            try await mac1.account.send(item, toDevice: try #require(mac1.account.devices.first?.id))
        }
        #expect(try await mac1.account.send(item, toDevice: mac2Device.id))
        await mac2.settle()
        #expect(sentFrom != nil)
        #expect(mac2.store.items(inSpace: nil).first?.id == item.id)

        // Signing out another device ends its session, and that device wipes what it synced.
        try await mac1.account.signOut(try #require(mac1.account.devices.first { !$0.isCurrent }))
        #expect(mac1.account.devices.count == 1)
        await mac2.settle()
        #expect(mac2.account.state == .signedOut)
    }

    @Test func pollingFollowsThePanelAndActivityAndStatusIsSimple() async throws {
        let server = FakeSyncServer()
        let mac = try AccountHarness(server)
        #expect(mac.account.status == .signedOut)
        await mac.account.signUp(email: "a@x.at", username: "usera")
        await mac.settle()
        #expect(mac.account.status == .idle)
        #expect(mac.account.lastSyncAt != nil)

        var now = Date.now.addingTimeInterval(86_400)
        mac.account.clock = { now }
        #expect(mac.account.pollInterval == .seconds(10))
        mac.account.reportActivity()
        #expect(mac.account.pollInterval == .seconds(2))
        now = now.addingTimeInterval(4 * 60)
        #expect(mac.account.pollInterval == .seconds(2))
        now = now.addingTimeInterval(2 * 60)
        #expect(mac.account.pollInterval == .seconds(10))
        mac.account.setPanelOpen(true)
        #expect(mac.account.pollInterval == .seconds(2))
        mac.account.setPanelOpen(false)
        #expect(mac.account.pollInterval == .seconds(2))   // opening the panel was activity
        await mac.settle()

        // A server without heads: full syncs at the old cadence.
        await server.setSupportsHeads(false)
        #expect(await mac.account.poll())
        #expect(!mac.account.usesHeads)
        #expect(mac.account.pollInterval == .seconds(15))
        now = now.addingTimeInterval(6 * 60)
        #expect(mac.account.pollInterval == .seconds(60))
        mac.account.setPanelOpen(true)
        #expect(mac.account.pollInterval == .seconds(3))
        mac.account.setPanelOpen(false)
        await mac.settle()
    }

    /// Waits until no tick is running or about to (a poll's tick starts on its own task).
    private func idle(_ mac: AccountHarness) async {
        for _ in 0..<50 { await Task.yield() }
        for _ in 0..<1000 where mac.account.isSyncing { try? await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func headsPollsSyncOnlyWhenSomethingChanged() async throws {
        let server = FakeSyncServer()
        let mac1 = try AccountHarness(server), mac2 = try AccountHarness(server)
        await mac1.account.signUp(email: "a@x.at", username: "usera")
        try await mac2.account.signIn(email: "a@x.at", approvedBy: mac1.account)
        await mac1.settle()
        await mac2.settle()

        // Nothing changed: heads only, no tick.
        let ticks = mac2.account.ticksStarted
        let headsBefore = await server.headsRequests
        #expect(await mac2.account.poll() == false)
        #expect(await mac2.account.poll() == false)
        #expect(mac2.account.ticksStarted == ticks)
        #expect(await server.headsRequests == headsBefore + 2)

        // Another device copies something: the next poll syncs and it arrives.
        mac1.store.ingest(.text("from mac1"))
        await mac1.settle()
        #expect(await mac2.account.poll())
        await idle(mac2)
        #expect(mac2.account.ticksStarted > ticks)
        #expect(mac2.store.allItems().map(\.text) == ["from mac1"])
        // …and once it has, polls are quiet again.
        let after = mac2.account.ticksStarted
        #expect(await mac2.account.poll() == false)
        #expect(mac2.account.ticksStarted == after)

        // A group rename (no item) is a change too.
        let group = try await mac1.account.createGroup(named: "Team")
        await mac1.settle()
        #expect(await mac2.account.poll())
        await idle(mac2)
        #expect(mac2.account.groups.map(\.name) == ["Team"])
        try await mac1.account.renameGroup(group, to: "Crew")
        #expect(await mac2.account.poll())
        await idle(mac2)
        #expect(mac2.account.groups.map(\.name) == ["Crew"])

        // At least every 5 minutes it syncs regardless.
        var now = Date.now.addingTimeInterval(6 * 60)
        mac2.account.clock = { now }
        #expect(await mac2.account.poll())
        await idle(mac2)
        now = now.addingTimeInterval(1)
        #expect(await mac2.account.poll() == false)
    }

    @Test func aServerThatWaitsIsPolledBackToBackWithWhatWasHandled() async throws {
        let server = FakeSyncServer()
        await server.setWaits(true)
        let mac1 = try AccountHarness(server), mac2 = try AccountHarness(server)
        await mac1.account.signUp(email: "a@x.at", username: "usera")
        try await mac2.account.signIn(email: "a@x.at", approvedBy: mac1.account)
        await mac1.settle()
        await mac2.settle()

        // The first poll learns the server waits; from then on polls don't sleep in between.
        #expect(await mac2.account.poll() == false)
        #expect(mac2.account.serverWaits)
        #expect(mac2.account.pollInterval == .zero)
        let handled = try #require(mac2.account.handledRev)

        // Each poll waits on what this device has handled.
        #expect(await mac2.account.poll() == false)
        #expect(await server.waitedOn.last == handled)

        // Another device copies something: the waiting poll answers with it and a tick syncs it.
        mac1.store.ingest(.text("right away"))
        await mac1.settle()
        #expect(await mac2.account.poll())
        await idle(mac2)
        #expect(mac2.store.allItems().map(\.text) == ["right away"])
        #expect(mac2.account.handledRev != handled)
        #expect(await mac2.account.poll() == false)
        #expect(await server.waitedOn.last == mac2.account.handledRev)

        // A server that stops waiting (an older one) is polled at the heads cadence again.
        await server.setWaits(false)
        _ = await mac2.account.poll()
        #expect(!mac2.account.serverWaits)
        #expect(mac2.account.pollInterval != .zero)
    }

    @Test func aCaptureIsPushedRightAwayAndLaterEditsDoNotHoldItBack() async throws {
        let server = FakeSyncServer()
        let mac = try AccountHarness(server)
        await mac.account.signUp(email: "a@x.at", username: "usera")
        await mac.settle()
        let personal = try #require(mac.credentials.saved?.personalSpaceId)
        let before = await server.live(space: personal).count
        let started = ContinuousClock.now
        // As the monitor does it: the store commits (the 3 s edit debounce), then the capture.
        mac.store.ingest(.text("pushed at once"))
        mac.account.capturedLocally()
        // Another commit (image text, retention) right after must not push it back to 3 s.
        mac.account.localChange()
        while await server.live(space: personal).count == before, ContinuousClock.now - started < .seconds(5) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await server.live(space: personal).count == before + 1)
        #expect(ContinuousClock.now - started < .milliseconds(1500))
    }

    @Test func wakingOrANewNetworkPollsAtOnceWithoutBackOff() async throws {
        let server = FakeSyncServer()
        await server.setWaits(true)
        let mac = try AccountHarness(server)
        await mac.account.signUp(email: "a@x.at", username: "usera")
        await mac.settle()
        _ = await mac.account.poll()
        #expect(mac.account.pollInterval == .zero)
        let ticks = mac.account.ticksStarted
        mac.account.connectivityChanged()
        await mac.settle()
        #expect(mac.account.ticksStarted > ticks)
        #expect(mac.account.pollInterval == .zero)
    }

    @Test func headsFallBackToFullSyncsOnAnOlderServer() async throws {
        let server = FakeSyncServer()
        await server.setSupportsHeads(false)
        let mac1 = try AccountHarness(server), mac2 = try AccountHarness(server)
        await mac1.account.signUp(email: "a@x.at", username: "usera")
        try await mac2.account.signIn(email: "a@x.at", approvedBy: mac1.account)
        await mac2.settle()
        #expect(!mac2.account.usesHeads)
        #expect(mac2.account.lastHeads == nil)

        // Every poll is a full sync, as before heads.
        let ticks = mac2.account.ticksStarted
        #expect(await mac2.account.poll())
        await idle(mac2)
        #expect(mac2.account.ticksStarted == ticks + 1)
        mac1.store.ingest(.text("still syncs"))
        await mac1.settle()
        #expect(await mac2.account.poll())
        await idle(mac2)
        #expect(mac2.store.allItems().map(\.text) == ["still syncs"])

        // An hour later it asks again and picks up a server that has heads by now.
        await server.setSupportsHeads(true)
        var now = Date.now.addingTimeInterval(3601)
        mac2.account.clock = { now }
        #expect(mac2.account.usesHeads)
        await mac2.settle()
        #expect(mac2.account.lastHeads != nil)
        now = now.addingTimeInterval(1)
        #expect(await mac2.account.poll() == false)
    }
}

struct SyncAPIHardeningTests {
    @Test func blobUploadsNeverOverwriteAndAnExistingBlobIsFine() async throws {
        let transport = StubTransport(status: 412, body: "")
        let api = SyncAPI(base: URL(string: "https://api.example")!, transport: transport) { "T" }
        try await api.uploadBlob(BlobUploadTicket(url: URL(string: "https://storage.example/b")!, method: "PUT",
                                                  headers: ["x-goog-content-length-range": "0,10"], expiresAt: nil),
                                 data: Data([1]))
        let request = try #require(transport.requests.first)
        #expect(request.value(forHTTPHeaderField: "x-goog-if-generation-match") == "0")
    }

    @Test func quotaScopeAndNewCodesAreUnderstood() async {
        let api = SyncAPI(base: URL(string: "https://api.example")!,
                          transport: StubTransport(status: 413, body: #"{"error":"quota_exceeded","message":"","scope":"group"}"#)) { "T" }
        do {
            _ = try await api.putItem(spaceId: "s", itemId: "i", ItemUpload(category: "history", sortAt: 1, updatedAt: 1,
                                                                            ciphertext: Data([1]), blobIds: []))
            Issue.record("expected an error")
        } catch let error as SyncAPIError {
            #expect(error.scope == "group" && error.isPermanentForItem)
            #expect(error.errorDescription?.contains("group") == true)
        } catch {
            Issue.record("unexpected \(error)")
        }
        for code in ["clock_skew", "forbidden"] {
            #expect(SyncAPIError.server(status: 400, code: code, message: "", retryAfter: nil).isPermanentForItem)
        }
        #expect(SyncAPIError.server(status: 429, code: "rate_limited", message: "", retryAfter: 5).isRateLimited)
    }

    @Test func signupCodesNormaliseLikeInviteCodes() {
        #expect(SyncCrypto.Invite.normalizeSignupCode("abcd-efgh-ijkl-mn01") == "ABCDEFGHIJKLMNOI")
        #expect(SyncCrypto.Invite.normalizeSignupCode("ABCD-EFGH") == nil)
        #expect(SyncCrypto.Invite.normalizeSignupCode("ABCD-EFGH-IJKL-MN9!") == nil)
    }

    @Test func membersWithoutEmailShowTheirName() throws {
        let json = Data(#"{"uid":"u","username":null,"name":"sam","role":"member"}"#.utf8)
        let member = try JSONDecoder().decode(RemoteMember.self, from: json)
        #expect(member.email == nil && member.displayName == "sam")
    }
}

// MARK: - Push loop

/// An item the server accepted is never sent again unless it changed here (the 1.12.3 loop: a
/// Mac re-sent the same items on every pass, each answered 200).
@MainActor
struct SyncPushLoopTests {
    /// Writes an older second sync record for `item`, as a real store kept for 105 items.
    private func addStaleRecord(for item: ClipItem, on mac: FakeDevice) throws {
        let id = item.id.uuidString.lowercased()
        let real = try #require(mac.engine.meta(for: id))
        let stale = SyncMeta(localId: id, spaceId: real.spaceId, category: real.category)
        stale.fingerprint = "stale"
        stale.localStamp = "stale"
        stale.remoteSeq = 1
        stale.updatedAt = 1
        stale.authorUid = real.authorUid
        mac.container.mainContext.insert(stale)
        try mac.container.mainContext.save()
    }

    /// The push compared the item against the stale record while every accepted write updated
    /// the other one, so the item never settled.
    @Test func aDuplicateSyncRecordDoesNotResendTheItemEveryPass() async throws {
        let server = FakeSyncServer()
        let user = try await FakeUser.make("alice", on: server)
        let group = try await makeGroup("Team", owner: user)
        let mac = try FakeDevice(user)
        let shared = mac.store.ingest(.text("shared note"), spaceID: group, now: Date(timeIntervalSince1970: 1_000))
        mac.store.togglePin(shared)
        let mine = mac.store.ingest(.text("my note"), now: Date(timeIntervalSince1970: 1_100))
        try await mac.engine.tick()
        #expect(await server.live(space: group).count == 1)
        #expect(await server.live(space: user.personal).count == 1)
        try addStaleRecord(for: shared, on: mac)
        try addStaleRecord(for: mine, on: mac)
        // And a second, older row of the clip itself, with other content.
        let twin = ClipItem(syncID: mine.id, spaceID: nil)
        twin.text = "an older my note"
        twin.preview = twin.text
        twin.contentHash = "twin"
        twin.lastCopiedAt = Date(timeIntervalSince1970: 500)
        mac.container.mainContext.insert(twin)
        try mac.container.mainContext.save()

        let puts = await server.putCount
        for _ in 0..<3 {
            mac.engine.noteLocalChange()
            try await mac.engine.tick()
        }
        #expect(await server.putCount == puts)
        let metas = try mac.container.mainContext.fetch(FetchDescriptor<SyncMeta>())
        #expect(metas.count == Set(metas.map(\.localId)).count)
        #expect(mac.engine.meta(for: shared.id.uuidString.lowercased())?.fingerprint != "stale")

        // A real change still goes out, once.
        mac.store.setLabel("Edited", for: shared)
        try await mac.engine.tick()
        #expect(await server.putCount == puts + 1)
        mac.engine.noteLocalChange()
        try await mac.engine.tick()
        #expect(await server.putCount == puts + 1)
    }

    /// The guard: whatever lets an accepted, unchanged item through again, it isn't sent, and its
    /// record is repaired so the next pass skips it without the guard.
    @Test func anAcceptedUnchangedItemIsNeverSentAgain() async throws {
        let server = FakeSyncServer()
        let user = try await FakeUser.make("alice", on: server)
        let mac = try FakeDevice(user)
        let item = mac.store.ingest(.text("note"))
        let snippet = mac.snippets.create(name: "Sig", keyword: ";sig", body: "Best")
        try await mac.engine.tick()
        let puts = await server.putCount
        #expect(puts == 2)

        // Records that no longer say what was sent (as if the write landed on another record).
        for id in [item.id, snippet.id].map({ $0.uuidString.lowercased() }) {
            let meta = try #require(mac.engine.meta(for: id))
            meta.fingerprint = "lost"
            meta.localStamp = "lost"
        }
        mac.engine.noteLocalChange()
        try await mac.engine.tick()
        #expect(await server.putCount == puts)
        let meta = try #require(mac.engine.meta(for: item.id.uuidString.lowercased()))
        #expect(meta.localStamp == SyncEngine.stamp(item))

        // Real changes still go out, also back to an earlier version.
        mac.store.setLabel("Work", for: item)
        try await mac.engine.tick()
        mac.store.setLabel(nil, for: item)
        try await mac.engine.tick()
        #expect(await server.putCount == puts + 2)
    }

    /// Another device changed the item and this Mac then changed it back: that's a change, sent.
    @Test func aVersionAcceptedEarlierGoesOutAgainAfterSomeoneElseChangedIt() async throws {
        let server = FakeSyncServer()
        let user = try await FakeUser.make("alice", on: server)
        let mac1 = try FakeDevice(user), mac2 = try FakeDevice(user)
        let item = mac1.store.ingest(.text("note"))
        try await mac1.engine.tick()
        try await mac2.engine.tick()
        let there = try #require(mac2.store.item(withID: item.id))
        mac2.store.setLabel("Theirs", for: there)
        try await mac2.engine.tick()
        try await mac1.engine.tick()
        #expect(mac1.store.item(withID: item.id)?.label == "Theirs")

        let puts = await server.putCount
        mac1.store.setLabel(nil, for: item)
        try await mac1.engine.tick()
        #expect(await server.putCount == puts + 1)
        try await mac2.engine.tick()
        #expect(mac2.store.item(withID: item.id)?.label == nil)
    }
}
