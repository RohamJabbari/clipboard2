import Foundation
import Testing
@testable import Clipboard2iOS

// Copies for groups and contacts (Save into a group, Send to): one clip per placement with its
// own files, sent copies that fail, and groups contributing only their folders.

@MainActor
struct SendingTests {
    let session: MobileSession
    let store: MobileStore
    let sync: MobileSync
    let personalKey = SyncCrypto.randomBytes(32)
    let groupKey = SyncCrypto.randomBytes(32)
    let groupId = SyncCrypto.newID()
    let contactId = SyncCrypto.newID()

    init() {
        session = MobileSession(uid: SyncCrypto.newID(), email: "me@example.com", token: "t",
                                accountKey: SyncCrypto.randomBytes(32), privateKey: SyncCrypto.newPrivateKey(),
                                personalSpaceId: SyncCrypto.newID())
        store = MobileStore(url: FileManager.default.temporaryDirectory.appending(path: "store-\(UUID().uuidString).json"))
        sync = MobileSync(session: session, store: store, vault: MobileVault(keychain: nil), saveSession: { _ in })
    }

    func remoteSpace(_ id: String, kind: String, key: Data, name: String? = nil, members: [MemberName]? = nil) throws -> RemoteSpace {
        let pub = try SyncCrypto.publicKey(of: session.privateKey)
        return RemoteSpace(id: id, kind: kind, role: "member", ownerUid: "someone",
                           wrappedKey: try SyncCrypto.wrapSpaceKey(key, spaceId: id, memberUid: session.uid, memberPublicKey: pub),
                           encryptedName: try name.map { try SyncCrypto.encryptGroupName($0, spaceKey: key, spaceId: id) },
                           memberCount: 2, createdAt: 0, members: members)
    }

    func sealed(_ payload: SyncPayload, id: String, spaceId: String, key: Data, at ms: Int64) throws -> RemoteItem {
        let plaintext = try payload.withRev(ms).canonicalJSON()
        let ciphertext = try SyncCrypto.seal(plaintext, key: SyncCrypto.itemKey(spaceKey: key),
                                             aad: SyncCrypto.AAD.item(spaceId: spaceId, itemId: id, category: payload.category.rawValue))
        return RemoteItem(id: id, category: payload.category.rawValue, seq: 1, sortAt: ms, updatedAt: ms, deleted: nil,
                          ciphertext: ciphertext, blobIds: [], authorUid: "someone")
    }

    @Test func eachPlacementGetsItsOwnClip() async throws {
        let placements = [ClipPlacement(spaceId: session.personalSpaceId, options: SaveOptions()),
                          ClipPlacement(spaceId: groupId, options: SaveOptions(save: true, label: "Torte", folderId: "f1")),
                          ClipPlacement(spaceId: contactId, options: SaveOptions())]
        let clips = try await store.add(.text("Apfelstrudel"), placements: placements)
        #expect(clips.map(\.spaceId) == [session.personalSpaceId, groupId, contactId])
        #expect(Set(clips.map(\.id)).count == 3)
        #expect(clips.allSatisfy { $0.needsPush })
        #expect(clips.allSatisfy { $0.payload.contentHash == clips[0].payload.contentHash })
        #expect(clips[0].isSaved == false)
        #expect(clips[1].isSaved && clips[1].payload.folder == "f1" && clips[1].payload.label == "Torte")
        #expect(clips[2].isSaved == false && clips[2].payload.label == nil)
        #expect(store.state.clips.count == 3)
    }

    @Test func copiesOfFilesHaveTheirOwnFiles() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Report.pdf")
        try Data("%PDF-1.4 test".utf8).write(to: file)
        let clips = try await store.add(.files([file]), placements: [ClipPlacement(spaceId: session.personalSpaceId, options: SaveOptions()),
                                                                    ClipPlacement(spaceId: contactId, options: SaveOptions())])
        let paths = clips.compactMap { $0.localFiles?.first?.path }
        #expect(paths.count == 2)
        #expect(Set(paths).count == 2)
        for path in paths {
            #expect(FileManager.default.fileExists(atPath: SharedContainer.filesDirectory.appending(path: path).path))
        }
        #expect(clips[1].localFiles?.first?.name == "Report.pdf")
        #expect(clips[1].payload.fileBlobs == nil)
    }

    @Test func aCopyDropsBlobsAndPerWriteFields() throws {
        var original = try ClipImporter.makeClip(.text("hello"), spaceId: session.personalSpaceId,
                                                 options: SaveOptions(save: true, label: "Mine", folderId: "p1"))
        original.payload.toDevice = "device"
        original.payload.rev = 5
        let copy = try ClipImporter.copy(original, toSpace: contactId, options: SaveOptions(), sources: ClipSources())
        #expect(copy.id != original.id)
        #expect(copy.spaceId == contactId)
        #expect(copy.payload.text == "hello")
        #expect(copy.payload.label == nil && copy.payload.folder == nil && !copy.isSaved)
        #expect(copy.payload.toDevice == nil && copy.payload.rev == nil)
        #expect(copy.fingerprint == nil && copy.needsPush)
    }

    @Test func anImageCopyNeedsItsImage() throws {
        let image = try ClipImporter.makeClip(.text("x"), spaceId: session.personalSpaceId, options: SaveOptions())
        var asImage = image
        asImage.payload.kind = ClipKind.image.rawValue
        #expect(throws: ClipImporterError.self) {
            try ClipImporter.copy(asImage, toSpace: groupId, options: SaveOptions(), sources: ClipSources())
        }
    }

    @Test func refusedCopiesAreReportedAndDropped() async throws {
        store.update { $0.spaces = [MobileSpace(id: groupId, kind: .group, name: "Family", canSend: true)] }
        let clips = try await store.add(.text("hi"), placements: [ClipPlacement(spaceId: session.personalSpaceId, options: SaveOptions()),
                                                                 ClipPlacement(spaceId: groupId, options: SaveOptions())])
        store.update { state in
            let index = state.clips.firstIndex { $0.id == clips[1].id }!
            state.clips[index].needsPush = false
            state.clips[index].pushError = "You can't send to this group."
        }
        let failures = store.takeSendFailures(personalSpaceId: session.personalSpaceId)
        #expect(failures == ["Couldn't send to Family: You can't send to this group."])
        #expect(store.state.clips.map(\.id) == [clips[0].id])
        #expect(store.takeSendFailures(personalSpaceId: session.personalSpaceId).isEmpty)
    }

    @Test func groupsAndContactsAreStoredAndGroupsGiveTheirSavedItems() throws {
        let contactKey = SyncCrypto.randomBytes(32)
        let spaces = try sync.unlockSpaces([
            remoteSpace(session.personalSpaceId, kind: "personal", key: personalKey),
            remoteSpace(groupId, kind: "group", key: groupKey, name: "Family"),
            remoteSpace(contactId, kind: "direct", key: contactKey,
                        members: [MemberName(uid: session.uid, name: "me"), MemberName(uid: "u2", name: "sam")]),
        ])
        #expect(spaces.count == 3)
        #expect(store.state.spaces == [MobileSpace(id: groupId, kind: .group, name: "Family", canSend: true, isOwner: false,
                                                   canSeeSecrets: true, memberCount: 2),
                                       MobileSpace(id: contactId, kind: .direct, name: "sam", canSend: true)])
        #expect(sync.groupSpaces == [groupId])

        let folderId = SyncCrypto.newID(), clipId = SyncCrypto.newID(), savedId = SyncCrypto.newID()
        let folder = try sealed(.folder(FolderPayload(name: "Recipes", createdAt: 1, updatedAt: 1)), id: folderId,
                                spaceId: groupId, key: groupKey, at: 1_000)
        func text(_ value: String, saved: Bool) -> SyncPayload {
            .clip(ClipPayload(kind: "text", text: value, isPinned: saved, createdAt: 1, lastCopiedAt: 1,
                              contentHash: ContentHasher.hash(text: value)))
        }
        let clip = try sealed(text("group text", saved: false), id: clipId, spaceId: groupId, key: groupKey, at: 1_000)
        let saved = try sealed(text("group recipe", saved: true), id: savedId, spaceId: groupId, key: groupKey, at: 1_000)
        sync.apply([folder, clip, saved], spaceId: groupId, itemKey: SyncCrypto.itemKey(spaceKey: groupKey), cursor: 7)
        #expect(store.state.folders.map(\.name) == ["Recipes"])
        #expect(store.state.folders.first?.spaceId == groupId)
        // Only a group's Saved is kept here; history stays on the server.
        #expect(store.state.clip(clipId) == nil)
        #expect(store.state.clip(savedId)?.spaceId == groupId)
        #expect(store.state.cursors[groupId] == 7)
        // Taken out of the group's Saved: it leaves this device.
        let unsaved = try sealed(text("group recipe", saved: false), id: savedId, spaceId: groupId, key: groupKey, at: 2_000)
        sync.apply(unsaved, spaceId: groupId, itemKey: SyncCrypto.itemKey(spaceKey: groupKey))
        #expect(store.state.clip(savedId) == nil)
    }

    @Test func aGroupsSecretsArriveOnlyForMembersWhoMaySeeThem() throws {
        func secret(_ id: String) throws -> RemoteItem {
            try sealed(.secret(SecretPayload(name: "Wi-Fi", value: "pw", createdAt: 1)), id: id, spaceId: groupId, key: groupKey, at: 1_000)
        }
        var space = try remoteSpace(groupId, kind: "group", key: groupKey, name: "Family")
        _ = try sync.unlockSpaces([remoteSpace(session.personalSpaceId, kind: "personal", key: personalKey), space])
        sync.apply(try secret("a"), spaceId: groupId, itemKey: SyncCrypto.itemKey(spaceKey: groupKey))
        #expect(sync.vault?.state.secrets.map(\.id) == ["a"])
        #expect(sync.vault?.state.secrets.first?.record.authorUid == "someone")

        space.canSeeSecrets = false
        _ = try sync.unlockSpaces([remoteSpace(session.personalSpaceId, kind: "personal", key: personalKey), space])
        #expect(store.state.space(groupId)?.seesSecrets == false)
        sync.apply(try secret("b"), spaceId: groupId, itemKey: SyncCrypto.itemKey(spaceKey: groupKey))
        #expect(sync.vault?.state.secrets.isEmpty == true)
    }

    @Test func aGroupThatWentAwayTakesItsDataAlong() throws {
        _ = try sync.unlockSpaces([remoteSpace(session.personalSpaceId, kind: "personal", key: personalKey),
                                   remoteSpace(groupId, kind: "group", key: groupKey, name: "Family")])
        store.update { state in
            state.upsert(MobileFolder(id: "f", spaceId: groupId, payload: FolderPayload(name: "Old", createdAt: 1, updatedAt: 1), updatedAt: 1))
            state.cursors[groupId] = 9
        }
        _ = try sync.unlockSpaces([remoteSpace(session.personalSpaceId, kind: "personal", key: personalKey)])
        #expect(store.state.spaces.isEmpty)
        #expect(store.state.folders.isEmpty)
        #expect(store.state.cursors[groupId] == nil)
    }

    @Test func aGroupWithAChangedKeyIsSkippedNotFatal() throws {
        _ = try sync.unlockSpaces([remoteSpace(session.personalSpaceId, kind: "personal", key: personalKey),
                                   remoteSpace(groupId, kind: "group", key: groupKey, name: "Family")])
        let fresh = MobileSync(session: sync.session, store: store, vault: nil, saveSession: { _ in })
        let spaces = try fresh.unlockSpaces([remoteSpace(session.personalSpaceId, kind: "personal", key: personalKey),
                                             remoteSpace(groupId, kind: "group", key: SyncCrypto.randomBytes(32), name: "Evil")])
        #expect(spaces.map(\.id) == [session.personalSpaceId])
    }
}
