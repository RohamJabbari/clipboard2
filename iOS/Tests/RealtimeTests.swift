import Foundation
import Testing
@testable import Clipboard2iOS

// Real-time sync on iOS (docs/features/ios.md → Sync, PROTOCOL.md → Push): the live loop, syncs that
// are never skipped, copies that show in Copies, and pushes opened on the device.

@MainActor
struct CoalescingRunnerTests {
    final class Counter {
        var started = 0
        var release: CheckedContinuation<Void, Never>?
    }

    @Test func aRequestDuringARunGetsOneMoreRunNotNone() async {
        let runner = CoalescingRunner()
        let count = Counter()
        let first = Task {
            await runner.run {
                count.started += 1
                if count.started == 1 { await withCheckedContinuation { count.release = $0 } }
            }
        }
        while count.release == nil { await Task.yield() }
        // A clip pasted while the first sync runs: before, this sync was skipped and the clip waited.
        let second = Task { await runner.run { count.started += 100 } }
        let third = Task { await runner.run { count.started += 100 } }
        await Task.yield()
        #expect(count.started == 1)
        count.release?.resume()
        await first.value
        await second.value
        await third.value
        // One more pass (with the first job), however many asked meanwhile.
        #expect(runner.runs == 2)
        #expect(count.started == 2)
        #expect(!runner.isRunning)
        await runner.run { count.started += 1 }
        #expect(runner.runs == 3)
    }
}

@MainActor
struct LiveSyncTests {
    /// Scripted heads answers; records what each request waited on.
    final class Script {
        var answers: [Result<RemoteHeads, any Error>]
        var waitedOn: [String?] = []
        var syncs = 0
        var sleeps: [Duration] = []
        init(_ answers: [Result<RemoteHeads, any Error>]) { self.answers = answers }

        func heads(_ rev: String?) throws -> RemoteHeads {
            waitedOn.append(rev)
            guard !answers.isEmpty else { throw CancellationError() }
            return try answers.removeFirst().get()
        }
    }

    static func heads(_ rev: String?) -> RemoteHeads {
        RemoteHeads(heads: [:], spaces: "s", codes: "c", contacts: "k", rev: rev)
    }

    @Test func syncsAtOnceThenWaitsOnWhatItHandled() async {
        let script = Script([.success(Self.heads("r1")), .success(Self.heads("r1")), .success(Self.heads("r2"))])
        await LiveSync.run(heads: { try script.heads($0) }, sync: { script.syncs += 1 }, sleep: { script.sleeps.append($0) })
        // Launch: a sync right away. A wait that timed out (same rev): none. A change: one.
        #expect(script.waitedOn == [nil, "r1", "r1", "r2"])
        #expect(script.syncs == 2)
        #expect(!script.sleeps.contains { $0 >= .seconds(1) })
    }

    @Test func anOlderServerIsPolledAndErrorsBackOff() async {
        let offline = URLError(.notConnectedToInternet)
        let script = Script([.success(Self.heads(nil)), .failure(offline), .failure(offline), .success(Self.heads("r1"))])
        await LiveSync.run(heads: { try script.heads($0) }, sync: { script.syncs += 1 }, sleep: { script.sleeps.append($0) })
        #expect(script.sleeps.prefix(3) == [LiveSync.fallbackInterval, .seconds(2), .seconds(4)])
        #expect(script.syncs == 2)
    }

    @Test func stopsWhenTheSessionEnds() async {
        let ended = SyncAPIError.server(status: 401, code: "unauthenticated", message: "", retryAfter: nil)
        let script = Script([.success(Self.heads("r1")), .failure(ended), .success(Self.heads("r2"))])
        await LiveSync.run(heads: { try script.heads($0) }, sync: { script.syncs += 1 }, sleep: { _ in })
        #expect(script.waitedOn.count == 2)
        #expect(script.syncs == 1)
    }

    @Test func backoffIsCapped() {
        #expect(LiveSync.backoff(1) == .seconds(2))
        #expect(LiveSync.backoff(4) == .seconds(16))
        #expect(LiveSync.backoff(9) == .seconds(30))
    }
}

@MainActor
struct CopiesListTests {
    let store = MobileStore(url: FileManager.default.temporaryDirectory.appending(path: "store-\(UUID().uuidString).json"))

    @Test func copyingSomethingThatIsSavedShowsItInCopies() throws {
        let space = "personal"
        let saved = store.add(try ClipImporter.makeClip(.text("door code 4711"), spaceId: space,
                                                        options: SaveOptions(save: true), now: Date(timeIntervalSince1970: 100)),
                              options: SaveOptions(save: true), now: Date(timeIntervalSince1970: 100))
        #expect(!saved.isInCopies)
        // The same text copied again (pasted here, or pulled from the Mac): it merges into the saved
        // clip, which used to stay in Saved only, so the copy seemed lost.
        let again = store.add(try ClipImporter.makeClip(.text("door code 4711"), spaceId: space, options: SaveOptions(), now: Date(timeIntervalSince1970: 200)),
                              now: Date(timeIntervalSince1970: 200))
        #expect(again.id == saved.id)
        #expect(again.isSaved && again.isInCopies)
        var history = try ClipImporter.makeClip(.text("plain"), spaceId: space, options: SaveOptions())
        history.payload.isPinned = false
        #expect(history.isInCopies)
    }
}

@MainActor
struct CopyPushTests {
    let session: MobileSession
    let store: MobileStore
    let sync: MobileSync
    let key = SyncCrypto.randomBytes(32)

    init() throws {
        var session = MobileSession(uid: SyncCrypto.newID(), email: "me@example.com", token: "t",
                                    accountKey: SyncCrypto.randomBytes(32), privateKey: SyncCrypto.newPrivateKey(),
                                    personalSpaceId: SyncCrypto.newID())
        session.spaceKeyPins[session.personalSpaceId] = SyncCrypto.sha256Hex(key)
        self.session = session
        store = MobileStore(url: FileManager.default.temporaryDirectory.appending(path: "store-\(UUID().uuidString).json"))
        sync = MobileSync(session: session, store: store, vault: nil, saveSession: { _ in })
    }

    func space(key: Data) throws -> RemoteSpace {
        let pub = try SyncCrypto.publicKey(of: session.privateKey)
        return RemoteSpace(id: session.personalSpaceId, kind: "personal", role: "owner", ownerUid: session.uid,
                           wrappedKey: try SyncCrypto.wrapSpaceKey(key, spaceId: session.personalSpaceId, memberUid: session.uid,
                                                                    memberPublicKey: pub),
                           encryptedName: nil, memberCount: 1, createdAt: 0)
    }

    /// What the server sends: ids, the writer's device, and the item's ciphertext.
    func userInfo(text: String, id: String, at ms: Int64, device: String = "Roham's Mac") throws -> [AnyHashable: Any] {
        let payload = SyncPayload.clip(ClipPayload(kind: "text", text: text, preview: text, createdAt: ms, lastCopiedAt: ms,
                                                   contentHash: ContentHasher.hash(text: text)))
        let sealed = try SyncCrypto.seal(try payload.withRev(ms).canonicalJSON(), key: SyncCrypto.itemKey(spaceKey: key),
                                         aad: SyncCrypto.AAD.item(spaceId: session.personalSpaceId, itemId: id, category: "history"))
        return ["aps": ["alert": ["body": "New copy from \(device)"]],
                "c2": ["s": session.personalSpaceId, "i": id, "c": "history", "u": NSNumber(value: ms), "a": session.uid,
                       "d": device, "x": sealed.base64EncodedString()]]
    }

    @Test func opensThePushOnTheDeviceAndStoresTheClip() throws {
        let id = SyncCrypto.newID()
        let push = try #require(CopyPush(userInfo: try userInfo(text: "Meeting at 3\nRoom 2", id: id, at: 1_000)))
        let clip = try #require(try sync.open(push, in: space(key: key)))
        let source = PushNotice.source(of: push, me: session.uid, space: nil, category: "")
        #expect(source == .devices)
        #expect(PushNotice.text(for: clip, push: push, source: source, space: nil)
                == NotificationText(title: "", body: "“Meeting at 3” copied on Roham's Mac"))
        // In Copies before the app syncs; the cursor stays where it was.
        #expect(store.state.clip(id)?.payload.text == "Meeting at 3\nRoom 2")
        #expect(store.state.cursors.isEmpty)
    }

    @Test func neverShowsWhatLooksLikeAPassword() throws {
        let push = try #require(CopyPush(userInfo: try userInfo(text: "hT7#kq9!Lm2$xZ", id: SyncCrypto.newID(), at: 1_000)))
        let clip = try #require(try sync.open(push, in: space(key: key)))
        #expect(PushNotice.text(for: clip, push: push, source: .devices, space: nil).body == "Sensitive text copied on Roham's Mac")
    }

    @Test func refusesAKeyThatDoesNotMatchItsPin() throws {
        let push = try #require(CopyPush(userInfo: try userInfo(text: "x", id: SyncCrypto.newID(), at: 1_000)))
        #expect(throws: (any Error).self) { try sync.open(push, in: space(key: SyncCrypto.randomBytes(32))) }
        #expect(store.state.clips.isEmpty)
    }

    @Test func someoneElsesCopyNamesThem() throws {
        var info = try userInfo(text: "Hi", id: SyncCrypto.newID(), at: 1_000)
        var c2 = info["c2"] as! [String: Any]
        c2["a"] = "someone"
        c2["n"] = "sam"
        info["c2"] = c2
        let push = try #require(CopyPush(userInfo: info))
        let clip = ClipPayload(kind: "text", text: "Hi", preview: "Hi", createdAt: 1, lastCopiedAt: 1, contentHash: "h")
        let contact = MobileSpace(id: "d", kind: .direct, name: "sam", canSend: true)
        let fromContact = PushNotice.source(of: push, me: session.uid, space: contact, category: "c2.groups")
        #expect(fromContact == .contacts)
        #expect(PushNotice.text(for: clip, push: push, source: fromContact, space: contact)
                == NotificationText(title: "sam", body: "Sent you “Hi”"))
        let group = MobileSpace(id: "g", kind: .group, name: "Family", canSend: true)
        let fromGroup = PushNotice.source(of: push, me: session.uid, space: group, category: "")
        #expect(fromGroup == .groups)
        #expect(PushNotice.text(for: clip, push: push, source: fromGroup, space: group)
                == NotificationText(title: "sam in Family", body: "“Hi”"))
        // A space this iPhone hasn't synced yet: the server's category says whose it is.
        #expect(PushNotice.source(of: push, me: session.uid, space: nil, category: "c2.contacts") == .contacts)
        #expect(PushNotice.source(of: push, me: session.uid, space: nil, category: "") == .groups)
    }
}
