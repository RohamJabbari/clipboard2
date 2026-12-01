import Foundation
import SwiftUI
import Testing
@testable import Clipboard2iOS

// Sync speed (docs/features/ios.md → Sync): a change made here goes up at once, never behind a
// long pull, a re-read of every space or thumbnails; and what isn't uploaded yet is shown.

/// A server in memory behind `SyncAPI`'s transport: one personal space, writes accepted, and
/// `changes` (a long pull) or writes (a slow upload) that can be held open.
nonisolated final class FakeServer: @unchecked Sendable {
    enum Hold { case changes, writes }

    private let lock = NSLock()
    private var requests: [String] = []
    private var held: [CheckedContinuation<Void, Never>] = []
    private var holding: Set<Hold> = []
    let spaces: [RemoteSpace]

    init(spaces: [RemoteSpace]) { self.spaces = spaces }

    /// "GET /v1/spaces", "PUT /v1/spaces/…/items/…", in order.
    var log: [String] { lock.withLock { requests } }

    func count(_ prefix: String) -> Int { log.filter { $0.hasPrefix(prefix) }.count }

    /// From now on, `changes` waits until `release`.
    func holdChanges() { lock.withLock { _ = holding.insert(.changes) } }

    /// From now on, writes wait until `release`, or until the request is cancelled.
    func holdWrites() { lock.withLock { _ = holding.insert(.writes) } }

    func release() {
        let waiting = lock.withLock {
            holding = []
            defer { held = [] }
            return held
        }
        waiting.forEach { $0.resume() }
    }

    /// A cancelled request lets everything go, like a dropped connection.
    private func wait(_ hold: Hold) async {
        guard lock.withLock({ holding.contains(hold) }) else { return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let wait = lock.withLock { () -> Bool in
                    guard holding.contains(hold) else { return false }
                    held.append(continuation)
                    return true
                }
                if !wait { continuation.resume() }
            }
        } onCancel: {
            release()
        }
    }

    func respond(to request: URLRequest) async -> (Data, HTTPURLResponse) {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        lock.withLock { requests.append("\(method) \(path)") }
        if path.hasSuffix("/changes") {
            await wait(.changes)
            return Self.json(ChangesPage(items: [], nextSince: 0, hasMore: false, resetRequired: false), request)
        }
        if method == "PUT" { await wait(.writes) }
        switch (method, path) {
        case ("GET", "/v1/spaces"): return Self.json(["spaces": spaces], request)
        case ("GET", "/v1/shared-codes"): return Self.json(["shared": [SharedCodesEntry]()], request)
        case ("PUT", _), ("DELETE", _): return Self.json(["seq": 1], request)
        default: return (Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!)
        }
    }

    private static func json(_ value: some Encodable, _ request: URLRequest) -> (Data, HTTPURLResponse) {
        ((try? JSONEncoder().encode(value)) ?? Data(),
         HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!)
    }
}

nonisolated struct FakeTransport: HTTPTransport {
    let server: FakeServer

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let response = await server.respond(to: request)
        // As URLSession does: a cancelled request fails.
        try Task.checkCancellation()
        return response
    }
}

@MainActor
struct PushLaneTests {
    let session: MobileSession
    let store: MobileStore
    let server: FakeServer
    let sync: MobileSync

    init() throws {
        let session = MobileSession(uid: SyncCrypto.newID(), email: "me@example.com", token: "t",
                                    accountKey: SyncCrypto.randomBytes(32), privateKey: SyncCrypto.newPrivateKey(),
                                    personalSpaceId: SyncCrypto.newID())
        let key = SyncCrypto.randomBytes(32)
        let personal = RemoteSpace(id: session.personalSpaceId, kind: "personal", role: "owner", ownerUid: session.uid,
                                   wrappedKey: try SyncCrypto.wrapSpaceKey(key, spaceId: session.personalSpaceId, memberUid: session.uid,
                                                                           memberPublicKey: try SyncCrypto.publicKey(of: session.privateKey)),
                                   encryptedName: nil, memberCount: 1, createdAt: 0)
        let server = FakeServer(spaces: [personal])
        self.session = session
        self.server = server
        store = MobileStore(url: FileManager.default.temporaryDirectory.appending(path: "store-\(UUID().uuidString).json"))
        store.update { $0.contentVersion = MobileSync.contentVersion }
        sync = MobileSync(session: session, store: store, vault: MobileVault(keychain: nil),
                          makeAPI: { _ in SyncAPI(base: URL(string: "https://sync.test/")!, transport: FakeTransport(server: server),
                                                  token: { "t" }) },
                          saveSession: { _ in })
    }

    func addClip(_ text: String) throws -> MobileClip {
        store.add(try ClipImporter.makeClip(.text(text), spaceId: session.personalSpaceId, options: SaveOptions()))
    }

    @Test func aChangeIsPushedWithoutAPull() async throws {
        let clip = try addClip("hello")
        try await sync.pushPending()
        #expect(server.count("PUT /v1/spaces/\(session.personalSpaceId)/items/\(clip.id)") == 1)
        #expect(server.count("GET /v1/spaces/\(session.personalSpaceId)/changes") == 0)
        #expect(store.state.clip(clip.id)?.needsPush == false)
        // Nothing waiting: no request at all.
        let before = server.log.count
        try await sync.pushPending()
        #expect(server.log.count == before)
    }

    @Test func aSyncPushesBeforeItPulls() async throws {
        let clip = try addClip("first")
        try await sync.sync()
        let log = server.log
        let put = try #require(log.firstIndex { $0.hasPrefix("PUT") && $0.hasSuffix(clip.id) })
        let pull = try #require(log.firstIndex { $0.hasSuffix("/changes") })
        #expect(put < pull)
    }

    @Test func aPushDoesntWaitForALongPull() async throws {
        _ = try sync.unlockSpaces(server.spaces)
        server.holdChanges()
        let pulling = Task { try await sync.pull() }
        while server.count("GET /v1/spaces/\(session.personalSpaceId)/changes") == 0 { try await Task.sleep(for: .milliseconds(5)) }
        let clip = try addClip("made during the pull")
        try await sync.pushPending()
        #expect(server.count("PUT /v1/spaces/\(session.personalSpaceId)/items/\(clip.id)") == 1)
        server.release()
        try await pulling.value
    }

    @Test func aReReadOfEverySpaceDoesntHoldBackNewItems() async throws {
        store.update { $0.contentVersion = 0 }
        server.holdChanges()
        let clip = try addClip("new while re-reading")
        let syncing = Task { try await sync.sync() }
        while server.count("GET /v1/spaces/\(session.personalSpaceId)/changes") == 0 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(server.count("PUT /v1/spaces/\(session.personalSpaceId)/items/\(clip.id)") == 1)
        server.release()
        try await syncing.value
        #expect(store.state.contentVersion == MobileSync.contentVersion)
    }

    @Test func twoPushesAtOnceSendAnItemOnce() async throws {
        let clip = try addClip("once")
        async let a: Void = sync.pushPending()
        async let b: Void = sync.pushPending()
        _ = try await (a, b)
        #expect(server.count("PUT /v1/spaces/\(session.personalSpaceId)/items/\(clip.id)") == 1)
    }

    @Test func pendingCoversEveryKindOfChange() throws {
        #expect(!sync.hasPending)
        store.update { $0.folders = [MobileFolder(id: "f", spaceId: "g1", payload: FolderPayload(name: "F", createdAt: 1, updatedAt: 1),
                                                  updatedAt: 1, needsPush: true)] }
        sync.vault?.update { vault in
            vault.save(MobileSecret(id: "s", spaceId: "g2", payload: SecretPayload(name: "S", value: "v", createdAt: 1)), in: \.secrets)
            vault.save(MobileOTP(id: "o", spaceId: MobileOTP.newSpace,
                                 payload: OTPPayload(issuer: "X", account: "a", secret: "JBSWY3DPEHPK3PXP", algorithm: "SHA1",
                                                     digits: 6, period: 30, createdAt: 1, updatedAt: 1)), in: \.otps)
        }
        #expect(sync.hasPending)
        #expect(sync.pendingSpaces == ["g1", "g2"])
    }
}

struct UploadStateTests {
    @Test func waitingThenFailingAfterRepeatedProblems() {
        #expect(UploadState.of(waiting: false, failures: 9, problem: "offline") == .uploaded)
        #expect(UploadState.of(waiting: true, failures: 0, problem: nil) == .waiting)
        #expect(UploadState.of(waiting: true, failures: UploadState.failingAfter - 1, problem: "offline") == .waiting)
        #expect(UploadState.of(waiting: true, failures: UploadState.failingAfter, problem: "offline") == .failed("offline"))
    }

    @Test func aRefusalIsNotUploadedWithItsReason() {
        let state = UploadState.of(waiting: false, refusal: "This item is too large to sync.", failures: 0, problem: nil)
        #expect(state.isFailed && state.reason == "This item is too large to sync.")
        #expect(state.spoken == ", not uploaded")
        #expect(UploadState.waiting.spoken == ", waiting to upload")
    }

    @Test func pendingUploadsCountEveryChange() {
        var state = MobileState()
        state.deletes = [PendingDelete(id: "d", spaceId: "s", at: 1)]
        state.folders = [MobileFolder(id: "f", spaceId: "s", payload: FolderPayload(name: "F", createdAt: 1, updatedAt: 1), updatedAt: 1,
                                      needsPush: true)]
        #expect(state.pendingUploads == 2)
        var vault = VaultState()
        vault.save(MobileSecret(id: "s", spaceId: "me", payload: SecretPayload(name: "S", value: "v", createdAt: 1)), in: \.secrets)
        vault.deletes = [PendingDelete(id: "x", spaceId: "me", at: 1)]
        #expect(vault.pendingUploads == 2)
    }
}

@MainActor
struct SelectionTests {
    @Test func selectingTogglesAndSelectsAll() {
        let selection = SelectionModel()
        selection.available = ["a", "b", "c"]
        #expect(!selection.isActive)
        selection.start(with: "b")
        #expect(selection.isActive && selection.ids == ["b"] && selection.title == "1 selected")
        selection.toggle("c")
        selection.toggle("b")
        #expect(selection.ids == ["c"])
        selection.toggleAll()
        #expect(selection.allSelected && selection.count == 3)
        selection.toggleAll()
        #expect(selection.ids.isEmpty && selection.title == "Select items")
        selection.end()
        #expect(!selection.isActive)
    }

    @Test func whatLeavesTheListLeavesTheSelection() {
        let selection = SelectionModel()
        selection.available = ["a", "b"]
        selection.start(with: "a")
        selection.toggle("b")
        selection.available = ["b"]
        #expect(selection.ids == ["b"])
    }

    @Test func theSelectionBarActsOnSeveralClips() {
        #expect(ClipCommand.forSelection(canSend: true) == [.share, .send, .save, .delete])
        #expect(ClipCommand.forSelection(canSend: false) == [.share, .save, .delete])
        var command: ClipCommand?
        let binding = Binding(get: { command }, set: { command = $0 })
        let actions = ClipCommand.selectionActions(canSend: true, selected: 0, command: binding)
        #expect(actions.allSatisfy { !$0.isEnabled })
        ClipCommand.selectionActions(canSend: true, selected: 2, command: binding).last?.perform()
        #expect(command == .delete)
    }

    @Test func aRowsMenuOffersSelectAndRetry() throws {
        let clip = try ClipImporter.makeClip(.text("x"), spaceId: "me", options: SaveOptions())
        let commands = ClipCommand.all(for: clip, canSend: true, canSelect: true, failed: true)
        #expect(commands.first == .retry && commands.contains(.select) && commands.last == .delete)
        #expect(!ClipCommand.all(for: clip, canSend: false, canSelect: false, failed: false).contains(.select))
        // Share as QR: text and images, with a session.
        #expect(commands.contains(.shareLink))
        #expect(!ClipCommand.all(for: clip, canSend: false, canSelect: false, failed: false).contains(.shareLink))
    }
}
