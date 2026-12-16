import Foundation
import Testing
@testable import Clipboard2iOS

// Quiet retries for transient sync problems, "Me" and groups as sections, and the model side of
// editing: vault edits and their sync rules, notes on a site, the editors' drafts, folders.

struct SyncRetryTests {
    static func server(_ status: Int, _ code: String, retryAfter: Int? = nil) -> SyncAPIError {
        .server(status: status, code: code, message: "", retryAfter: retryAfter)
    }

    @Test func aRateLimitWaitsWhatTheServerSaysWithoutABanner() {
        #expect(SyncRetry.outcome(for: Self.server(429, "rate_limited", retryAfter: 1), failures: 1) == .retry(after: .seconds(1)))
        #expect(SyncRetry.outcome(for: Self.server(429, "rate_limited", retryAfter: 0), failures: 1) == .retry(after: .seconds(1)))
        #expect(SyncRetry.outcome(for: Self.server(429, "rate_limited", retryAfter: 9_999), failures: 1) == .retry(after: SyncRetry.maxDelay))
        #expect(SyncRetry.outcome(for: Self.server(429, "rate_limited"), failures: 3) == .retry(after: .seconds(8)))
    }

    @Test func blipsAndTimeoutsBackOffQuietly() {
        #expect(SyncRetry.outcome(for: URLError(.timedOut), failures: 1) == .retry(after: .seconds(2)))
        #expect(SyncRetry.outcome(for: SyncAPIError.network("offline"), failures: 2) == .retry(after: .seconds(4)))
        #expect(SyncRetry.outcome(for: Self.server(503, "unavailable"), failures: 9) == .retry(after: .seconds(30)))
        #expect(SyncRetry.outcome(for: SyncAPIError.invalidResponse, failures: 1) == .retry(after: .seconds(2)))
    }

    @Test func onlyWhatTheUserMustFixIsReported() {
        #expect(SyncRetry.outcome(for: Self.server(413, "quota_exceeded"), failures: 1)
                == .report(Self.server(413, "quota_exceeded").localizedDescription))
        #expect(SyncRetry.outcome(for: Self.server(401, "unauthenticated"), failures: 1) == .ignore)
        #expect(SyncRetry.outcome(for: CancellationError(), failures: 1) == .ignore)
        #expect(SyncRetry.outcome(for: URLError(.cancelled), failures: 1) == .ignore)
    }

    @Test func waitsReadAsWords() {
        #expect(SyncAPIError.waitText(seconds: 1) == "1 second")
        #expect(SyncAPIError.waitText(seconds: 0) == "1 second")
        #expect(SyncAPIError.waitText(seconds: 45) == "45 seconds")
        #expect(SyncAPIError.waitText(seconds: 60) == "1 minute")
        #expect(SyncAPIError.waitText(seconds: 61) == "2 minutes")
        #expect(Self.server(429, "rate_limited", retryAfter: 1).localizedDescription == "Too many requests. Try again in 1 second.")
    }
}

struct SpaceSectionsTests {
    let personal = "me-space"
    let spaces = [MobileSpace(id: "g2", kind: .group, name: "Work", canSend: true),
                  MobileSpace(id: "g1", kind: .group, name: "Family", canSend: true),
                  MobileSpace(id: "c1", kind: .direct, name: "Sam", canSend: true)]

    @Test func meFirstThenGroupsByName() {
        let items = [("a", "g2"), ("b", personal), ("c", "g1"), ("d", personal), ("e", "c1"), ("f", "gone")]
        let sections = SpaceSections.group(items, spaceId: \.1, personalSpaceId: personal, spaces: spaces)
        #expect(sections.map(\.title) == ["Me", "Family", "Work"])
        #expect(sections.map { $0.items.map(\.0) } == [["b", "d"], ["c"], ["a"]])
        #expect(sections[0].isMe && sections[1].group?.id == "g1")
    }

    @Test func authenticatorsAndCodesAreMine() {
        let items = [("otp", "auth-space"), ("secret", "g1")]
        let sections = SpaceSections.group(items, spaceId: \.1, personalSpaceId: personal, spaces: spaces, isMine: { $0.0 == "otp" })
        #expect(sections.map(\.title) == ["Me", "Family"])
    }

    @Test func emptyGroupsAreLeftOutUnlessAsked() {
        let items = [("a", personal)]
        #expect(SpaceSections.group(items, spaceId: \.1, personalSpaceId: personal, spaces: spaces).count == 1)
        #expect(SpaceSections.group(items, spaceId: \.1, personalSpaceId: personal, spaces: spaces, keepingEmptyGroups: true)
            .map(\.title) == ["Me", "Family", "Work"])
        #expect(SpaceSections.group([(String, String)](), spaceId: \.1, personalSpaceId: personal, spaces: spaces).isEmpty)
    }
}

struct VaultEditTests {
    func secret(_ id: String = "s1", value: String = "pw", space: String = "me") -> MobileSecret {
        MobileSecret(id: id, spaceId: space, payload: SecretPayload(name: "Site", value: value, createdAt: 1, username: "alex"))
    }

    @Test func anEditIsStampedNewerAndWaitsForThePush() {
        var vault = VaultState()
        vault.receive(MobileSecret(id: "s1", spaceId: "me", payload: secret().payload, syncRecord: SyncRecord(updatedAt: 5_000)),
                      in: \.secrets)
        vault.save(secret(value: "new"), in: \.secrets, now: Date(syncMillis: 1_000))
        let saved = vault.secrets[0]
        #expect(saved.payload.value == "new")
        #expect(saved.record.needsPush && saved.record.synced)
        #expect(saved.record.updatedAt == 5_001)
        // An older version from the server doesn't undo it; a newer one wins.
        vault.receive(MobileSecret(id: "s1", spaceId: "me", payload: secret(value: "old").payload,
                                   syncRecord: SyncRecord(updatedAt: 5_000)), in: \.secrets)
        #expect(vault.secrets[0].payload.value == "new")
        vault.receive(MobileSecret(id: "s1", spaceId: "me", payload: secret(value: "theirs").payload,
                                   syncRecord: SyncRecord(updatedAt: 9_000)), in: \.secrets)
        #expect(vault.secrets[0].payload.value == "theirs" && !vault.secrets[0].record.needsPush)
    }

    @Test func aPushThatRacedAnEditKeepsTheEditWaiting() {
        var vault = VaultState()
        vault.save(secret(value: "first"), in: \.secrets)
        let sent = vault.secrets[0]
        vault.save(secret(value: "second"), in: \.secrets)
        vault.pushed(sent, in: \.secrets, updatedAt: 10, author: "me-uid")
        #expect(vault.secrets[0].record.needsPush)
        vault.pushed(vault.secrets[0], in: \.secrets, updatedAt: 20, author: "me-uid")
        #expect(!vault.secrets[0].record.needsPush && vault.secrets[0].record.authorUid == "me-uid")
    }

    @Test func deletingQueuesATombstoneOnlyForSyncedItems() {
        var vault = VaultState()
        vault.save(secret("local"), in: \.secrets)
        vault.delete("local", in: \.secrets)
        #expect(vault.deletes.isEmpty && vault.secrets.isEmpty)
        vault.receive(MobileOTP(id: "o1", spaceId: "auth-1", payload: OTPPayload(issuer: "X", account: "a", secret: "JBSWY3DPEHPK3PXP",
                                                                                   algorithm: "SHA1", digits: 6, period: 30,
                                                                                   createdAt: 1, updatedAt: 1),
                                syncRecord: SyncRecord(updatedAt: 1)), in: \.otps)
        vault.delete("o1", in: \.otps, wholeSpace: true)
        #expect(vault.deletes == [PendingDelete(id: "o1", spaceId: "auth-1", at: vault.deletes[0].at, wholeSpace: true)])
    }

    @Test func aRefusalStopsTryingAndIsReportedOnce() {
        var vault = VaultState()
        vault.save(secret(), in: \.secrets)
        vault.yield("s1", in: \.secrets, reason: "Only the person who shared an item can change it.")
        #expect(!vault.secrets[0].record.needsPush && vault.secrets[0].record.updatedAt == 0)
        #expect(vault.takeRefusals() == ["Only the person who shared an item can change it."])
        #expect(vault.takeRefusals().isEmpty)
    }

    @Test func aVaultFromAnEarlierBuildStillOpens() throws {
        let old = #"{"secrets":[{"id":"s1","spaceId":"me","payload":{"type":"secret","name":"A","value":"b","createdAt":1}}],"otps":[],"shared":[]}"#
        let vault = try JSONDecoder().decode(VaultState.self, from: Data(old.utf8))
        #expect(vault.secrets.first?.record == SyncRecord())
        #expect(vault.origins.isEmpty && vault.deletes.isEmpty)
    }

    @Test func notesGoIntoTheSitesOrigin() {
        var vault = VaultState()
        let site = AuthSource.domain("acmelogistik.at")
        vault.saveNote("Gate code 1234", for: site, personalSpaceId: "me")
        #expect(vault.origins.count == 1)
        #expect(vault.origins[0].payload.domains == ["acmelogistik.at"])
        #expect(vault.origins[0].record.needsPush)
        vault.saveNote("Ask for Maria", for: site, personalSpaceId: "me")
        #expect(vault.origins.count == 1)
        let notes = vault.origins[0].payload.notes ?? []
        #expect(notes.map(\.text) == ["Gate code 1234", "Ask for Maria"])
        vault.saveNote("Gate code 4321", noteId: notes[0].id, for: site, personalSpaceId: "me")
        #expect(vault.origins[0].payload.notes?.first?.text == "Gate code 4321")
        vault.deleteNote(notes[1].id, of: vault.origins[0].id)
        #expect(vault.origins[0].payload.notes?.count == 1)
        // A site named by issuer finds the origin by name.
        #expect(vault.origin(for: .issuer("ACMELOGISTIK.AT")) != nil)
    }
}

struct DraftTests {
    @Test func aLoginNeedsAUsernameAndPassword() {
        var draft = SecretDraft(isLogin: true, site: "acmelogistik.at")
        #expect(draft.problem == "Enter the password.")
        draft.value = "s3cret"
        #expect(draft.problem == "Enter the username.")
        draft.username = " office@acme.at "
        #expect(draft.problem == nil)
        let payload = draft.payload(updating: nil, now: Date(syncMillis: 42))
        #expect(payload.username == "office@acme.at")
        #expect(payload.urls == ["acmelogistik.at"])
        #expect(payload.createdAt == 42)
    }

    @Test func editingKeepsWhatTheFormDoesntShow() {
        var existing = SecretPayload(name: "Acme", value: "old", createdAt: 7, folder: "f1", username: "a", urls: ["acmelogistik.at"],
                                     notes: "n", origin: "o1")
        existing.rev = 99
        var draft = SecretDraft(existing)
        draft.value = "new"
        draft.notes = ""
        let payload = draft.payload(updating: existing)
        #expect(payload.value == "new" && payload.notes == nil)
        #expect(payload.createdAt == 7 && payload.folder == "f1" && payload.origin == "o1" && payload.rev == nil)
    }

    @Test func aSecretHasNoUsername() {
        var draft = SecretDraft(isLogin: false)
        draft.value = "API key"
        #expect(draft.problem == "Enter a name.")
        draft.name = "Deploy key"
        draft.username = "ignored"
        #expect(draft.payload(updating: nil).username == nil)
    }

    @Test func anAuthenticatorNeedsAValidKey() throws {
        var draft = AuthenticatorDraft(site: "acmelogistik.at")
        draft.issuer = "Acme Logistik"
        draft.key = "not base32!"
        #expect(throws: DraftError.self) { try draft.payload(updating: nil).get() }
        draft.key = "jbsw y3dp ehpk 3pxp"
        let payload = try draft.payload(updating: nil, now: Date(syncMillis: 5)).get()
        #expect(payload.secret == "JBSWY3DPEHPK3PXP")
        #expect(payload.urls == ["acmelogistik.at"] && payload.digits == 6 && payload.period == 30 && payload.createdAt == 5)
    }

    @Test func aPastedLinkFillsTheForm() throws {
        var draft = AuthenticatorDraft()
        #expect(draft.useLink("otpauth://totp/GitHub:alex?secret=JBSWY3DPEHPK3PXP&issuer=GitHub&digits=8&period=60") == nil)
        #expect(draft.issuer == "GitHub" && draft.account == "alex" && draft.digits == 8 && draft.period == 60)
        #expect(try draft.payload(updating: nil).get().secret == "JBSWY3DPEHPK3PXP")
        #expect(draft.useLink("otpauth://hotp/X?secret=JBSWY3DPEHPK3PXP") != nil)
    }
}

@MainActor
struct FolderEditTests {
    let store = MobileStore(url: FileManager.default.temporaryDirectory.appending(path: "store-\(UUID().uuidString).json"))

    func folder(_ id: String, parent: String? = nil) -> MobileFolder {
        MobileFolder(id: id, spaceId: "me", payload: FolderPayload(name: id, parent: parent, createdAt: 1, updatedAt: 1), updatedAt: 1)
    }

    @Test func deletingAFolderMovesItsContentsUpALevel() throws {
        var clip = try ClipImporter.makeClip(.text("in it"), spaceId: "me", options: SaveOptions(save: true, folderId: "inner"))
        clip.fingerprint = "synced"
        store.update { state in
            state.folders = [folder("outer"), folder("inner", parent: "outer"), folder("deep", parent: "inner")]
            state.clips = [clip]
        }
        #expect(store.deleteFolder("inner") == 1)
        #expect(store.state.clip(clip.id)?.payload.folder == "outer")
        #expect(store.state.clip(clip.id)?.needsPush == true)
        #expect(store.state.folders.first { $0.id == "deep" }?.payload.parent == "outer")
        #expect(store.state.folders.first { $0.id == "deep" }?.needsPush == true)
        #expect(store.state.deletes.map(\.id) == ["inner"])
    }

    @Test func renamingMarksTheFolderForThePush() {
        store.update { $0.folders = [folder("f")] }
        store.renameFolder("f", to: "  Recipes ")
        #expect(store.state.folders[0].name == "Recipes" && store.state.folders[0].needsPush == true)
        store.renameFolder("f", to: "   ")
        #expect(store.state.folders[0].name == "Recipes")
    }
}
