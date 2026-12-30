import Foundation
import ImageIO
import os
import SwiftData


/// Secrets as sync sees them: the Keychain in the app, a dictionary in tests.
protocol SyncSecretSource: AnyObject {
    /// Fresh from the store (not a cached list), with `spaceID` and `updatedAt`.
    var syncSecrets: [SecretRef] { get }
    func syncValue(id: String) -> String?
    /// A password's notes (nil when it has none).
    func syncNotes(id: String) -> String?
    /// Creates the secret with this id, or replaces its name, value, Saved folder, username, sites,
    /// notes, origin and Wi-Fi network.
    func syncUpsert(id: String, name: String, value: String, spaceID: String?, folderID: UUID?,
                    username: String?, urls: [String], notes: String?, origin: String?, wifi: WiFiInfo?)
    func syncDelete(id: String)
    /// Called once after a batch of upserts and deletes.
    func syncDidChange()
}

/// Who this device syncs as: the uid, its unwrapped identity key and the personal space.
nonisolated struct SyncIdentity: Sendable, Equatable {
    var uid: String
    var privateKey: Data
    var publicKey: Data
    var personalSpaceId: String
}

/// One sync pass over every space (PROTOCOL.md → Client sync rules): refresh the space list and
/// keys, then for each space pull, converge duplicates, and push (deletions first).
@MainActor
final class SyncEngine {
    let api: any SyncService
    let identity: SyncIdentity
    let context: ModelContext
    let store: ClipStore
    let snippets: SnippetStore
    let secrets: any SyncSecretSource
    /// Authenticators you own (their `otp` items) and the code batches shared with you.
    let authenticators: AuthenticatorStore?
    /// Auth's origins (`origin` items, personal space only) and their documents.
    let origins: OriginStore?
    private var originsChanged = false
    var now: () -> Date = { .now }
    /// Public keys of people authenticators are shared with, by uid (they don't change).
    private var publicKeys: [String: Data] = [:]
    /// When each owned authenticator's shares were last listed, by space id.
    private var lastShareCheck: [String: Date] = [:]
    /// Shares are listed (and topped up) at most this often per authenticator.
    static let shareCheckInterval: TimeInterval = 10 * 60
    private var authenticatorsChanged = false

    /// This Mac's session id (from `/v1/sessions`), to recognise items sent to it.
    var deviceId: String?
    /// This Mac's name, sent with items it sends to another device.
    var deviceName: String?
    /// An item sent to this Mac arrived: its id and the sending device's name.
    var onSentToThisDevice: ((UUID, String?) -> Void)?
    /// The space-key pins changed; they're kept with the session keys.
    var onPinsChanged: (([String: String]) -> Void)?
    /// The space list was refreshed (start of every tick), so groups show before items arrive.
    var onSpacesUpdated: (() -> Void)?
    /// Every space has been pulled; authenticator codes and uploads come after. Notifications go
    /// out here, so they don't wait seconds behind the items they're about.
    var onPulled: (() -> Void)?
    /// Clips whose image or files are downloading, newest first. Called when one starts or ends,
    /// and every 150 ms while any is running.
    var onDownloadsChanged: (([IncomingDownload]) -> Void)?
    private(set) var downloads: [IncomingDownload] = []
    /// New items someone else put in a group or a contact's space, after each pull that brought some.
    var onArrivals: (([SyncArrival]) -> Void)?
    /// Off while a fresh sign-in downloads what's already there, so that isn't announced as new.
    var announcesArrivals = true
    /// The space being pulled whose new items count as arrivals (a group's or a contact's, not resyncing).
    private var announcingSpace: String?
    private var arrivals: [SyncArrival] = []
    private var activeDownloads: [UUID: ActiveDownload] = [:]
    private var downloadsTicker: Task<Void, Never>?

    /// Whether this Mac changed anything since the last upload pass. Idle ticks (polling while
    /// the panel is open) then only pull, instead of re-reading and re-hashing every item. A full
    /// pass still runs every `fullPushInterval` as a safety net.
    private var localChangesPending = true
    private var lastFullPush: Date?
    static let fullPushInterval: TimeInterval = 5 * 60

    /// Something changed here (history, snippets, secrets, a send): the next tick uploads.
    func noteLocalChange() { localChangesPending = true }

    /// Sync records by local id, loaded once per tick instead of one fetch per lookup.
    private var metaIndex: [String: SyncMeta]?
    private var indexesMetas = false
    /// While a page is being applied, store and snippet commits are collected into one (each
    /// commit refreshes every open list).
    private var commitsDeferred = 0
    private var pendingStoreCommit = false
    private var pendingSnippetCommit = false

    /// Images downloaded ahead of `apply` (see `prefetchImages`), by image blob id: the decrypted
    /// image and a thumbnail made from it.
    private var prefetched: [String: (image: Data, thumbnail: Data?)] = [:]
    /// How many images download at once while pulling, and how many items one prefetch covers
    /// (bounds the memory held to that many images).
    static let parallelDownloads = 6
    static let prefetchWindow = 8

    private var spaceKeys: [String: Data] = [:]
    /// SHA-256 (hex) of each space's key as first unwrapped or adopted, by space id.
    private(set) var keyPins: [String: String]
    /// The wrapped key last checked against the pin, so it's unwrapped again only when it changes.
    private var checkedWraps: [String: Data] = [:]
    /// Spaces whose key no longer matches its pin. They don't sync until left and joined again.
    private(set) var keyMismatches: Set<String> = []

    private struct Rejection {
        /// The clip's change stamp, or a snippet's or secret's fingerprint, when it was refused.
        var key: String
        var quota: Bool
        /// Shown while the refusal stands (quota: the storage is full).
        var message: String? = nil
    }
    /// Items the server refused for good (too large, over quota, clock off, someone else's), so
    /// they're retried only after they change. Quota refusals also after a deletion.
    private var rejected: [String: Rejection] = [:]
    /// Deletions the server refused for good; tried again after the next launch.
    private var rejectedDeletes: Set<String> = []
    /// Item id → session id it goes to with its next push (`toDevice`).
    private var pendingToDevice: [String: String] = [:]
    /// Item id → fingerprint of the version the server last accepted from this Mac, until the
    /// server's copy changes. A push of that same version again is a bug: it's stopped and logged.
    private var accepted: [String: String] = [:]
    /// Items already logged as re-pushed unchanged (logged once each).
    private var repushLogged: Set<String> = []
    /// Files and images already uploaded for an item whose own write hasn't gone through yet (a rate
    /// limit, the network): the retry uses these blobs instead of uploading everything again.
    private var uploadedBlobs: [String: (id: String, at: Date)] = [:]
    /// The server drops blobs no item uses after a day; older ones than this are uploaded again.
    static let uploadedBlobAge: TimeInterval = 60 * 60
    /// The server said this Mac's clock is off; cleared by the next accepted write.
    private(set) var clockSkew = false
    /// Refusals from the current tick worth showing.
    private(set) var warnings: [String] = []
    private var secretsChanged = false
    /// Groups whose secrets this account may not see (PROTOCOL.md → Member access): none are
    /// kept here, and any the server still sends are ignored.
    private var secretsHidden: Set<String> = []
    private var applyingDepth = 0
    /// Set on sign-out: a tick still in flight stops at its next await instead of touching
    /// models that were just deleted.
    private(set) var isStopped = false

    func stop() {
        isStopped = true
        activeDownloads = [:]
        publishDownloads()
    }

    private func checkActive() throws {
        if isStopped { throw CancellationError() }
    }

    init(api: any SyncService, identity: SyncIdentity, context: ModelContext, store: ClipStore,
         snippets: SnippetStore, secrets: any SyncSecretSource, authenticators: AuthenticatorStore? = nil,
         origins: OriginStore? = nil, keyPins: [String: String] = [:]) {
        self.api = api
        self.identity = identity
        self.context = context
        self.store = store
        self.snippets = snippets
        self.secrets = secrets
        self.authenticators = authenticators
        self.origins = origins
        self.keyPins = keyPins
    }

    /// True while the engine writes what it received: those commits aren't local changes, so they
    /// must not schedule another tick.
    var isApplyingRemote: Bool { applyingDepth > 0 }

    private func quietly<T>(_ work: () throws -> T) rethrows -> T {
        applyingDepth += 1
        defer { applyingDepth -= 1 }
        return try work()
    }

    /// What to show after a tick: a key that changed, a clock that's off, or a refused item.
    var problem: String? {
        if let id = keyMismatches.sorted().first {
            if id == identity.personalSpaceId {
                return "Your personal sync key changed unexpectedly, so your own items aren't syncing. Sign out of Sync and in again."
            }
            let space = allSpaces().first { $0.id == id }
            if space?.isDirect == true {
                let name = space?.name ?? "a contact"
                return "The key you share with \(name) changed unexpectedly, so what you send each other isn't syncing. Remove the contact and add them again."
            }
            let name = space?.name ?? "A group"
            return "This group's key changed unexpectedly, so “\(name)” isn't syncing. Leave the group and join it again."
        }
        if clockSkew {
            return SyncAPIError.server(status: 400, code: "clock_skew", message: "", retryAfter: nil).errorDescription
        }
        if let full = rejected.values.lazy.compactMap(\.message).sorted().first { return full }
        return warnings.first
    }

    // MARK: Keys

    func spaceKey(for spaceId: String) -> Data? { spaceKeys[spaceId] }

    /// Remembers a key this device created or joined with, and pins it.
    func adoptSpaceKey(_ key: Data, for spaceId: String) {
        spaceKeys[spaceId] = key
        keyMismatches.remove(spaceId)
        keyPins[spaceId] = SyncCrypto.sha256Hex(key)
        onPinsChanged?(keyPins)
    }

    /// Local `spaceID` for a server space: nil for the personal space.
    func localSpaceID(_ spaceId: String) -> String? {
        spaceId == identity.personalSpaceId ? nil : spaceId
    }

    // MARK: Send to device

    /// The item's next push carries `toDevice`.
    func send(itemID: UUID, toDevice deviceId: String) {
        pendingToDevice[itemID.uuidString.lowercased()] = deviceId
    }

    func isSendPending(itemID: UUID) -> Bool {
        pendingToDevice[itemID.uuidString.lowercased()] != nil
    }

    // MARK: Tick

    func tick() async throws {
        try checkActive()
        warnings = []
        let remote = try await api.spaces()
        try checkActive()
        // Groups first, and every download before any upload: a long first upload (or a rate limit
        // while sending it) must never keep new group items from arriving.
        var spaces = updateSpaces(remote).sorted { !$0.isPersonal && $1.isPersonal }
        onSpacesUpdated?()
        indexesMetas = true
        // Built now, so duplicate records are gone before anything is compared or pushed.
        metaIndex = loadMetaIndex()
        defer {
            prefetched = [:]
            indexesMetas = false
            metaIndex = nil
            save()
        }
        for space in spaces {
            // Duplicates can only appear where something arrived.
            try await inSpace(space, merging: .quietly) { try await self.pull(space, itemKey: $0) }
            announceArrivals()
        }
        if !isStopped { onPulled?() }
        if authenticators != nil {
            try await pullSharedCodes()
            await topUpShares(spaces)
            quietly { flushSecrets() }
        }
        let fullPassDue = lastFullPush.map { now().timeIntervalSince($0) > Self.fullPushInterval } ?? true
        guard localChangesPending || fullPassDue || !pendingToDevice.isEmpty else { return }
        // Cleared first, so a change made while uploading is picked up by the next tick.
        localChangesPending = false
        do {
            spaces += try await createAuthenticatorSpaces()
            for space in spaces {
                // Duplicates found after the push need one more tick to send their tombstones.
                try await inSpace(space, merging: .asLocalChange) { try await self.push(space, itemKey: $0); return true }
            }
            lastFullPush = now()
        } catch {
            localChangesPending = true
            throw error
        }
    }

    private enum MergeMode { case quietly, asLocalChange }

    /// `work` returns whether duplicates may have appeared (something was received or sent).
    private func inSpace(_ space: SyncSpace, merging: MergeMode, _ work: (Data) async throws -> Bool) async throws {
        try checkActive()
        let spaceId = space.id
        guard let key = spaceKeys[spaceId], !keyMismatches.contains(spaceId) else { return }
        do {
            let changed = try await work(SyncCrypto.itemKey(spaceKey: key))
            try checkActive()
            guard changed else {
                quietly { flushSecrets() }
                return
            }
            let local = localSpaceID(spaceId)
            let merged = merging == .quietly ? quietly { store.convergeDuplicates(inSpace: local) }
                                             : store.convergeDuplicates(inSpace: local)
            if merged > 0 { Log.sync.info("Merged duplicates in a space") }
        } catch let error as SyncAPIError where error.status == 404 || error.code == "forbidden" {
            // Removed from the group mid-tick; the next space list drops it.
            try checkActive()
            Log.sync.notice("Space \(spaceId, privacy: .public) is gone: \(error.localizedDescription, privacy: .public)")
        }
        quietly { flushSecrets() }
    }

    /// Stop tracking items removed locally without deleting them elsewhere.
    func forget(_ ids: [UUID]) {
        for id in ids {
            if let meta = meta(for: id.uuidString.lowercased()), SyncCategory(rawValue: meta.category)?.isClip == true {
                context.delete(meta)
            }
        }
        save()
    }

    // MARK: Spaces

    /// Updates the cached space rows (names, roles), unwraps new keys and drops local data of
    /// spaces this account no longer belongs to. Returns the usable spaces, personal first.
    private func updateSpaces(_ remote: [RemoteSpace]) -> [SyncSpace] {
        // One row per space: a second one (left by an older bug) is never read, only kept.
        var rows: [String: SyncSpace] = [:]
        for row in allSpaces() {
            if rows[row.id] == nil {
                rows[row.id] = row
            } else {
                Log.sync.error("Dropped a duplicate record of space \(row.id, privacy: .public)")
                context.delete(row)
            }
        }
        var result: [SyncSpace] = []
        for space in remote {
            let existing = rows.removeValue(forKey: space.id)
            // Only the owner is ever in an authenticator space; anything else is dropped here.
            if space.kind == "authenticator" && (authenticators == nil || space.role != "owner") { continue }
            guard checkKey(of: space) else { continue }
            let row = existing ?? {
                let row = SyncSpace(id: space.id, kind: space.kind)
                context.insert(row)
                return row
            }()
            row.kind = space.kind
            row.role = space.role
            row.ownerUid = space.ownerUid
            row.memberCount = space.memberCount
            row.createdAt = space.createdAt
            if !row.authorsBackfilled {
                // Once per group after the update that added "copied by": download everything again
                // so items synced earlier learn who wrote them. New groups start from 0 anyway.
                if !space.isPersonal { row.since = 0 }
                row.authorsBackfilled = true
            }
            applyAccess(of: space, to: row, isNew: existing == nil)
            if let members = space.members {
                row.memberNames = Dictionary(members.map { ($0.uid, $0.name) }, uniquingKeysWith: { first, _ in first })
            }
            if space.isPersonal {
                row.name = "Personal"
            } else if space.kind == "authenticator" {
                row.name = "Authenticator"
            } else if space.isDirect {
                // No name of its own: it's called after the other person.
                row.name = space.members?.first { $0.uid != identity.uid }?.name ?? (row.name.isEmpty ? "Contact" : row.name)
            } else if let sealed = space.encryptedName, let key = spaceKeys[space.id] {
                row.name = (try? SyncCrypto.decryptGroupName(sealed, spaceKey: key, spaceId: space.id)) ?? "Group"
            } else if row.name.isEmpty {
                row.name = "Group"
            }
            result.append(row)
        }
        quietly {
            for gone in rows.values { removeSpaceLocally(gone) }
        }
        save()
        return result.sorted { $0.isPersonal && !$1.isPersonal }
    }

    /// Your own Send and Secrets access in a group (missing on older servers: allowed). Losing
    /// Secrets drops the group's secrets from this Mac; getting it back pulls the group again
    /// from the start, since the server left its secrets out until now.
    private func applyAccess(of space: RemoteSpace, to row: SyncSpace, isNew: Bool) {
        let isGroup = space.kind == "group"
        let canSend = !isGroup || (space.canSend ?? true)
        let canSeeSecrets = !isGroup || (space.canSeeSecrets ?? true)
        if row.canSend != canSend {
            row.canSend = canSend
            // What waited while Send was off goes out now.
            if canSend { localChangesPending = true }
        }
        if canSeeSecrets {
            if !row.canSeeSecrets {
                row.canSeeSecrets = true
                if !isNew {
                    Log.sync.info("Secrets of space \(space.id, privacy: .public) are visible again; pulling it anew")
                    row.since = 0
                }
            }
            secretsHidden.remove(space.id)
        } else {
            if row.canSeeSecrets { row.canSeeSecrets = false }
            // Once per session (and right when it's taken away): reading the Keychain every tick isn't needed.
            if secretsHidden.insert(space.id).inserted { quietly { dropSecrets(inSpace: space.id) } }
        }
    }

    /// Removes a group's secrets, and what sync knew about them, from this Mac (never from the
    /// server: without their records nothing is pushed as deleted).
    private func dropSecrets(inSpace spaceId: String) {
        for meta in metas(inSpace: spaceId) where meta.category == SyncCategory.secret.rawValue {
            context.delete(meta)
            metaIndex?[meta.localId] = nil
        }
        for ref in secrets.syncSecrets where ref.spaceID == spaceId {
            secrets.syncDelete(id: ref.id)
            secretsChanged = true
        }
    }

    /// Unwraps a space's key the first time and whenever its wrap changes, and holds it to the
    /// pin. A key that differs from the pin is never adopted: the space stops syncing.
    private func checkKey(of space: RemoteSpace) -> Bool {
        if spaceKeys[space.id] != nil, checkedWraps[space.id] == space.wrappedKey, !keyMismatches.contains(space.id) {
            return true
        }
        let key: Data
        do {
            key = try SyncCrypto.unwrapSpaceKey(space.wrappedKey, spaceId: space.id, uid: identity.uid,
                                                privateKey: identity.privateKey)
        } catch {
            Log.sync.error("Can't unwrap the key of space \(space.id, privacy: .public)")
            // A key this device made or joined with keeps working; don't retry the same wrap.
            checkedWraps[space.id] = space.wrappedKey
            return spaceKeys[space.id] != nil && !keyMismatches.contains(space.id)
        }
        let digest = SyncCrypto.sha256Hex(key)
        if let pin = keyPins[space.id], pin != digest {
            if !keyMismatches.contains(space.id) {
                Log.sync.error("The key of space \(space.id, privacy: .public) changed unexpectedly; not syncing it")
            }
            keyMismatches.insert(space.id)
            spaceKeys[space.id] = nil
            return false
        }
        keyMismatches.remove(space.id)
        spaceKeys[space.id] = key
        checkedWraps[space.id] = space.wrappedKey
        if keyPins[space.id] == nil {
            keyPins[space.id] = digest
            onPinsChanged?(keyPins)
        }
        return true
    }

    private func removeSpaceLocally(_ space: SyncSpace) {
        Log.sync.info("Leaving space \(space.id, privacy: .public)")
        for meta in metas(inSpace: space.id) { context.delete(meta) }
        if !space.isPersonal && space.id != identity.personalSpaceId {
            store.removeAll(inSpace: space.id)
            snippets.removeAll(inSpace: space.id)
            for ref in secrets.syncSecrets where ref.spaceID == space.id {
                secrets.syncDelete(id: ref.id)
                secretsChanged = true
            }
            if space.isAuthenticator, let authenticators {
                // Deleted on another device, or transferred: the seed goes from this Mac.
                authenticators.removeAll(inSpace: space.id)
                authenticatorsChanged = true
            }
        }
        lastShareCheck[space.id] = nil
        secretsHidden.remove(space.id)
        spaceKeys[space.id] = nil
        checkedWraps[space.id] = nil
        keyMismatches.remove(space.id)
        // Leaving and joining again starts a new pin.
        if keyPins.removeValue(forKey: space.id) != nil { onPinsChanged?(keyPins) }
        context.delete(space)
    }

    // MARK: Pull

    /// Returns whether any item came in.
    private func pull(_ space: SyncSpace, itemKey: Data) async throws -> Bool {
        let spaceId = space.id
        var received = false
        commitsDeferred += 1
        // Personal too: copies made on your other devices ("… copied on Roham's iPhone").
        announcingSpace = announcesArrivals && !space.isAuthenticator && !space.resyncing ? spaceId : nil
        defer {
            commitsDeferred -= 1
            announcingSpace = nil
            flushCommits()
            endDownloads(inSpace: spaceId)
        }
        while true {
            let since = space.since
            let page = try await api.changes(spaceId: spaceId, since: since, limit: SyncConfig.changesPageSize, full: space.resyncing)
            try checkActive()
            if page.resetRequired {
                guard since > 0 else { break }
                Log.sync.notice("Full resync of space \(spaceId, privacy: .public)")
                announcingSpace = nil   // everything comes again; none of it is new
                space.since = 0
                space.resyncing = true
                space.resyncSeen = []
                save()
                continue
            }
            if space.resyncing { space.resyncSeen.append(contentsOf: page.items.map(\.id)) }
            for (index, item) in page.items.enumerated() {
                if index % Self.prefetchWindow == 0 {
                    await prefetchImages(page.items[index..<min(index + Self.prefetchWindow, page.items.count)],
                                         spaceId: spaceId, itemKey: itemKey)
                    try checkActive()
                }
                try await apply(item, spaceId: spaceId, itemKey: itemKey, force: false)
                try checkActive()
            }
            prefetched = [:]
            received = received || !page.items.isEmpty
            flushCommits()
            space.since = max(since, page.nextSince)
            save()
            if !page.hasMore || page.items.isEmpty { break }
        }
        if space.resyncing { finishResync(space) }
        return received
    }

    /// After a full resync: the tombstones older than the purge horizon are gone, so whatever we
    /// track but the full state lacks was deleted. Group items go; personal pinned items, snippets
    /// and secrets go; personal history stays here (it may just have been trimmed) but is
    /// detached, so it's never pushed back as if it were new.
    private func finishResync(_ space: SyncSpace) {
        let seen = Set(space.resyncSeen)
        quietly {
            for meta in metas(inSpace: space.id) where !seen.contains(meta.localId) {
                if space.isPersonal && meta.category == SyncCategory.history.rawValue {
                    meta.localStamp = ""
                    detach(meta)
                } else {
                    deleteLocal(meta.localId)
                    context.delete(meta)
                }
            }
            space.resyncing = false
            space.resyncSeen = []
            commitLocal()
        }
    }

    /// The server let go of a personal history item (it keeps the newest 200) that stays on this
    /// Mac: the record stays too, so the item isn't sent, trimmed and sent again on every pass. It
    /// goes up again once it changes from what the server had (copied again, pinned, labelled).
    private func detach(_ meta: SyncMeta) {
        guard let uuid = UUID(uuidString: meta.localId), let item = store.item(withID: uuid) else {
            context.delete(meta)
            return
        }
        meta.detached = true
        if meta.localStamp.isEmpty { meta.localStamp = Self.stamp(item) }
        meta.fingerprint = ""
        meta.blobIds = []
        meta.fileBlobs = [:]
    }

    /// Applies one server item: a newer upsert, a `user` tombstone or a `trimmed` one. `force`
    /// (after a 409) applies it even over unpushed local changes.
    private func apply(_ remote: RemoteItem, spaceId: String, itemKey: Data, force: Bool) async throws {
        let meta = self.meta(for: remote.id)
        if !force, let meta, meta.spaceId == spaceId, remote.seq > 0, meta.remoteSeq >= remote.seq {
            // Items synced before authors were tracked learn theirs on the one-time re-download.
            if meta.authorUid == nil, let author = remote.authorUid { meta.authorUid = author }
            return
        }
        // The server's copy moved on (another writer, a deletion, a conflict): the next push of
        // this item is judged against what's applied now.
        accepted[remote.id] = nil
        let isPersonal = spaceId == identity.personalSpaceId

        if let deleted = remote.deleted {
            quietly {
                if deleted == "trimmed" && isPersonal {
                    // The server only keeps the newest 200; this device keeps its longer history.
                    if let meta {
                        meta.remoteSeq = max(meta.remoteSeq, remote.seq)
                        detach(meta)
                    }
                } else {
                    deleteLocal(remote.id)
                    if let meta { context.delete(meta) }
                    commitLocal()
                }
            }
            return
        }

        guard let ciphertext = remote.ciphertext, let category = SyncCategory(rawValue: remote.category) else { return }
        // Not for this account (a server that still sends them): never stored here.
        if category == .secret && secretsHidden.contains(spaceId) { return }
        let payload: SyncPayload
        do {
            let plaintext = try await Self.open(ciphertext, key: itemKey,
                                                aad: SyncCrypto.AAD.item(spaceId: spaceId, itemId: remote.id, category: category.rawValue))
            payload = try SyncPayload.decode(plaintext)
        } catch {
            Log.sync.error("Can't open item \(remote.id, privacy: .public): \(String(describing: error), privacy: .public)")
            return
        }
        try checkActive()
        // The writer's `rev` must match the server's `updatedAt`, and never goes back in time:
        // a server replaying an older version of an item is ignored.
        if let rev = payload.rev {
            guard rev == remote.updatedAt else {
                Log.sync.error("Item \(remote.id, privacy: .public) has rev \(rev) but updatedAt \(remote.updatedAt); ignoring it")
                return
            }
            let known = self.meta(for: remote.id)
            if let known, known.spaceId == spaceId, rev < known.updatedAt {
                Log.sync.error("Item \(remote.id, privacy: .public) went back to an older version; ignoring it")
                return
            }
        }
        // Deleted here but not yet pushed: the push sends the delete.
        if !force, let meta = self.meta(for: remote.id), !localExists(meta) { return }

        switch payload {
        case .clip(let clip):
            try await applyClip(clip, remote: remote, spaceId: spaceId, itemKey: itemKey, force: force)
        case .snippet(let snippet):
            applySnippet(snippet, remote: remote, spaceId: spaceId, force: force)
        case .secret(let secret):
            applySecret(secret, remote: remote, spaceId: spaceId, force: force)
        case .folder(let folder):
            applyFolder(folder, remote: remote, spaceId: spaceId, force: force)
        case .otp(let otp):
            applyOTP(otp, remote: remote, spaceId: spaceId, force: force)
        case .origin(let origin):
            try await applyOrigin(origin, remote: remote, spaceId: spaceId, itemKey: itemKey, force: force)
        }
    }

    /// An origin from another of your devices. Its documents are downloaded first (like a clip's
    /// files), so the origin never lists one this Mac could have but doesn't.
    private func applyOrigin(_ payload: OriginPayload, remote: RemoteItem, spaceId: String, itemKey: Data, force: Bool) async throws {
        guard let origins, spaceId == identity.personalSpaceId else { return }
        let existing = origins.origin(withID: remote.id)
        if !force, let existing, let known = meta(for: remote.id),
           originFingerprint(existing) != known.fingerprint,
           existing.updatedAt.syncMillis > remote.updatedAt {
            // Edited here after the server's version: keep ours, the push sends it.
            known.fingerprint = (try? SyncPayload.origin(payload).fingerprint()) ?? ""
            known.remoteSeq = remote.seq
            known.updatedAt = remote.updatedAt
            known.blobIds = remote.blobIds
            return
        }
        var received = payload
        var missing: Set<String> = []
        for document in payload.documents ?? [] where !origins.documents.contains(id: document.id) {
            do {
                let data = try await downloadBlob(spaceId: spaceId, blobId: document.id, itemKey: itemKey)
                try checkActive()
                origins.syncStoreDocument(data, id: document.id)
            } catch let error as SyncAPIError where error.status == 404 {
                Log.sync.notice("A document of \(remote.id, privacy: .public) is gone; skipping it")
                missing.insert(document.id)
            }
            try checkActive()
        }
        if !missing.isEmpty { received.documents = received.documents?.filter { !missing.contains($0.id) } }
        let arrived = now().syncMillis
        received.createdAt = min(received.createdAt, arrived)
        received.updatedAt = min(received.updatedAt, arrived)
        quietly { origins.syncUpsert(id: remote.id, payload: received) }
        originsChanged = true
        let stored = AuthOrigin(id: remote.id, payload: received)
        recordMeta(id: remote.id, spaceId: spaceId, category: .origin,
                   fingerprint: missing.isEmpty ? originFingerprint(stored) : "",
                   seq: remote.seq, updatedAt: remote.updatedAt, blobIds: remote.blobIds.filter { !missing.contains($0) },
                   authorUid: remote.authorUid)
    }

    private func originFingerprint(_ origin: AuthOrigin) -> String {
        (try? SyncPayload.origin(origin.payload).fingerprint()) ?? ""
    }

    /// Your own authenticator, from another of your devices. Only ever in its authenticator space.
    private func applyOTP(_ payload: OTPPayload, remote: RemoteItem, spaceId: String, force: Bool) {
        guard let authenticators, allSpaces().first(where: { $0.id == spaceId })?.isAuthenticator == true else { return }
        let existing = authenticators.authenticator(withID: remote.id)
        if !force, let existing, let known = meta(for: remote.id),
           otpFingerprint(existing) != known.fingerprint,
           existing.updatedAt.syncMillis > remote.updatedAt {
            // Renamed here after the server's version: keep ours, the push sends it.
            known.fingerprint = (try? SyncPayload.otp(payload).fingerprint()) ?? ""
            known.remoteSeq = remote.seq
            known.updatedAt = remote.updatedAt
            return
        }
        quietly { authenticators.syncUpsert(id: remote.id, payload: payload, spaceID: spaceId) }
        authenticatorsChanged = true
        let fingerprint = Authenticator(id: remote.id, payload: payload, spaceID: spaceId).map(otpFingerprint) ?? ""
        recordMeta(id: remote.id, spaceId: spaceId, category: .otp, fingerprint: fingerprint,
                   seq: remote.seq, updatedAt: remote.updatedAt, authorUid: remote.authorUid)
    }

    private func otpFingerprint(_ authenticator: Authenticator) -> String {
        var payload = authenticator.payload
        payload.updatedAt = 0   // the stored time isn't content (writers stamp it)
        return (try? SyncPayload.otp(payload).fingerprint()) ?? ""
    }

    // MARK: Authenticators

    /// Creates the space of each authenticator that isn't on the server yet (made here, imported,
    /// or added while signed out) and returns the new rows, so this tick pushes their items.
    private func createAuthenticatorSpaces() async throws -> [SyncSpace] {
        guard let authenticators else { return [] }
        var created: [SyncSpace] = []
        for authenticator in authenticators.owned where authenticator.spaceID == nil {
            try checkActive()
            do {
                created.append(try await createSpace(for: authenticator))
            } catch let error as SyncAPIError where error.isPermanentForItem {
                Log.sync.notice("Server refused an authenticator: \(error.localizedDescription, privacy: .public)")
                warn(error)
                break
            }
        }
        return created
    }

    private func createSpace(for authenticator: Authenticator) async throws -> SyncSpace {
        let id = SyncCrypto.newID()
        let key = SyncCrypto.randomBytes(32)
        let wrapped = try SyncCrypto.wrapSpaceKey(key, spaceId: id, memberUid: identity.uid, memberPublicKey: identity.publicKey)
        let remote = try await api.createAuthenticator(id: id, wrappedKey: wrapped)
        try checkActive()
        adoptSpaceKey(key, for: id)
        checkedWraps[id] = remote.wrappedKey
        quietly {
            authenticators?.syncSetSpace(id: authenticator.id, spaceID: id)
            authenticators?.syncDidChange()
        }
        let row = SyncSpace(id: id, kind: "authenticator")
        row.role = "owner"
        row.ownerUid = identity.uid
        row.name = "Authenticator"
        row.memberCount = 1
        row.createdAt = remote.createdAt
        row.authorsBackfilled = true
        context.insert(row)
        save()
        return row
    }

    /// The `otp` item of an authenticator you own; once it's deleted here, the whole authenticator
    /// (and every share) on the server.
    private func pushAuthenticator(_ space: SyncSpace, itemKey: Data) async throws {
        guard space.isOwner, let authenticators else { return }
        let spaceId = space.id
        let local = authenticators.owned.filter { $0.spaceID == spaceId }
        if local.isEmpty {
            let tracked = metas(inSpace: spaceId)
            guard !tracked.isEmpty else { return }   // its item hasn't arrived yet
            do {
                try await api.deleteAuthenticator(id: spaceId)
            } catch let error as SyncAPIError where error.status == 404 {
                // Already gone.
            }
            try checkActive()
            for meta in tracked { context.delete(meta) }
            save()
            return
        }
        for authenticator in local {
            let id = authenticator.id
            let meta = self.meta(for: id)
            var payload = authenticator.payload
            let updatedAt = max(authenticator.updatedAt.syncMillis, (meta?.updatedAt ?? 0) + 1)
            payload.updatedAt = 0
            guard let fingerprint = try? SyncPayload.otp(payload).fingerprint() else { continue }
            if let meta, meta.fingerprint == fingerprint { continue }
            payload.updatedAt = authenticator.updatedAt.syncMillis
            guard let plaintext = try? SyncPayload.otp(payload).withRev(updatedAt).canonicalJSON() else { continue }
            let job = PushJob(id: id, category: .otp, sortAt: authenticator.createdAt.syncMillis, updatedAt: updatedAt,
                              plaintext: plaintext, fingerprint: fingerprint, blobIds: [], rejectKey: fingerprint)
            guard rejected[id]?.key != fingerprint else { continue }
            try checkActive()
            try await send(job, spaceId: spaceId, itemKey: itemKey)
        }
    }

    /// `GET /v1/shared-codes`: every authenticator shared with you, its batch opened with your key.
    /// Ones no longer listed (you left, were removed, or it was deleted) go.
    private func pullSharedCodes() async throws {
        guard let authenticators else { return }
        let entries = try await api.sharedCodes()
        try checkActive()
        let known = Dictionary(authenticators.shared.map { ($0.spaceId, $0) }, uniquingKeysWith: { first, _ in first })
        var result: [SharedAuthenticator] = []
        for entry in entries {
            var shared = known[entry.spaceId] ?? SharedAuthenticator(
                spaceId: entry.spaceId, ownerUid: entry.ownerUid, ownerName: entry.ownerName, codesUntil: entry.codesUntil ?? 0,
                updatedAt: 0, batch: nil, issuer: "", account: "", addedAt: now().syncMillis)
            shared.ownerUid = entry.ownerUid
            shared.ownerName = entry.ownerName
            shared.codesUntil = entry.codesUntil ?? 0
            if entry.updatedAt != shared.updatedAt || shared.batch == nil {
                if let sealed = entry.sealedCodes, !sealed.isEmpty {
                    if let batch = Self.openBatch(sealed, spaceId: entry.spaceId, identity: identity) {
                        shared.batch = batch
                        shared.issuer = batch.issuer
                        shared.account = batch.account
                    } else {
                        Log.sync.error("Can't open the codes shared in \(entry.spaceId, privacy: .public)")
                    }
                } else {
                    shared.batch = nil   // e.g. right after a transfer: nothing sent yet
                }
                shared.updatedAt = entry.updatedAt
            }
            result.append(shared)
        }
        if authenticators.syncReplaceShared(result) { authenticatorsChanged = true }
    }

    nonisolated static func openBatch(_ sealed: Data, spaceId: String, identity: SyncIdentity) -> CodeBatch? {
        guard let json = try? SyncCrypto.openCodes(sealed, spaceId: spaceId, uid: identity.uid, privateKey: identity.privateKey)
        else { return nil }
        return try? JSONDecoder().decode(CodeBatch.self, from: json)
    }

    /// Lists the shares of each authenticator you own (at most every `shareCheckInterval`) and
    /// sends a fresh 24 h batch to anyone with fewer than 12 h of codes left. Problems with one
    /// share don't stop the rest of the tick.
    private func topUpShares(_ spaces: [SyncSpace]) async {
        guard let authenticators else { return }
        var counts = authenticators.shareCounts
        for space in spaces where space.isAuthenticator && space.isOwner {
            let spaceId = space.id
            guard let authenticator = authenticators.owned.first(where: { $0.spaceID == spaceId }) else { continue }
            if let last = lastShareCheck[spaceId], now().timeIntervalSince(last) < Self.shareCheckInterval { continue }
            do {
                let shares = try await api.authenticatorShares(id: spaceId)
                try checkActive()
                lastShareCheck[spaceId] = now()
                counts[spaceId] = shares.count
                for share in shares where Self.needsTopUp(codesUntil: share.codesUntil, now: now()) {
                    try await sendCodes(of: authenticator, spaceId: spaceId, to: share.uid)
                }
            } catch {
                Log.sync.notice("Topping up codes failed: \(String(describing: error), privacy: .public)")
            }
        }
        authenticators.setShareCounts(counts)
    }

    /// nil: an empty share (no batch yet, e.g. after a transfer).
    nonisolated static func needsTopUp(codesUntil: Int64?, now: Date) -> Bool {
        guard let codesUntil else { return true }
        return Date(syncMillis: codesUntil).timeIntervalSince(now) < CodeBatch.topUpThreshold
    }

    /// Seals the next 24 h of codes to one person and replaces their batch.
    func sendCodes(of authenticator: Authenticator, spaceId: String, to uid: String) async throws {
        let publicKey = try await publicKey(of: uid)
        guard let batch = CodeBatch.make(for: authenticator, now: now()) else { return }
        let sealed = try SyncCrypto.sealCodes(try batch.encoded(), spaceId: spaceId, recipientUid: uid,
                                              recipientPublicKey: publicKey)
        try await api.putAuthenticatorShare(id: spaceId, uid: uid, codesUntil: batch.until.syncMillis, sealedCodes: sealed)
    }

    func publicKey(of uid: String) async throws -> Data {
        if let key = publicKeys[uid] { return key }
        let key = try await api.user(id: uid).publicKey
        publicKeys[uid] = key
        return key
    }

    /// The authenticator's space, created now if it isn't on the server yet.
    func ensureSpace(for authenticator: Authenticator) async throws -> String {
        if let id = authenticator.spaceID { return id }
        return try await createSpace(for: authenticator).id
    }

    /// Shares an authenticator: its codes, never its secret.
    func share(_ authenticator: Authenticator, with uid: String) async throws {
        let spaceId = try await ensureSpace(for: authenticator)
        try await sendCodes(of: authenticator, spaceId: spaceId, to: uid)
        lastShareCheck[spaceId] = nil
        if let authenticators {
            var counts = authenticators.shareCounts
            counts[spaceId, default: 0] += 1
            authenticators.setShareCounts(counts)
        }
    }

    func removeShare(spaceId: String, uid: String) async throws {
        try await api.deleteAuthenticatorShare(id: spaceId, uid: uid)
        lastShareCheck[spaceId] = nil
        if let authenticators, let count = authenticators.shareCounts[spaceId] {
            var counts = authenticators.shareCounts
            counts[spaceId] = max(0, count - 1)
            authenticators.setShareCounts(counts)
        }
    }

    /// Stops getting codes for one shared with you.
    func leave(sharedIn spaceId: String) async throws {
        do {
            try await api.deleteAuthenticatorShare(id: spaceId, uid: identity.uid)
        } catch let error as SyncAPIError where error.status == 404 {
            // Already gone.
        }
        authenticators?.removeShared(spaceId: spaceId)
    }

    /// Hands the authenticator (with its seed) to someone it's shared with. This Mac drops the
    /// seed at once; your other devices do when its space disappears. You get codes like everyone else.
    func transfer(_ authenticator: Authenticator, to uid: String) async throws {
        guard let spaceId = authenticator.spaceID, let key = spaceKeys[spaceId] else { throw SyncAccountError.missingGroupKey }
        let publicKey = try await publicKey(of: uid)
        let wrapped = try SyncCrypto.wrapSpaceKey(key, spaceId: spaceId, memberUid: uid, memberPublicKey: publicKey)
        try await api.transferAuthenticator(id: spaceId, uid: uid, wrappedKey: wrapped)
        try checkActive()
        quietly {
            if let row = allSpaces().first(where: { $0.id == spaceId }) {
                removeSpaceLocally(row)
            } else {
                authenticators?.removeAll(inSpace: spaceId)
            }
            authenticators?.syncDidChange()
        }
        authenticatorsChanged = false
        save()
    }

    private func applyClip(_ payload: ClipPayload, remote: RemoteItem, spaceId: String, itemKey: Data, force: Bool) async throws {
        guard let uuid = UUID(uuidString: remote.id) else { return }
        defer { endDownload(uuid) }
        let isFile = payload.kind == ClipKind.file.rawValue
        let blobIds = payload.kind == ClipKind.image.rawValue || isFile ? payload.blobIds : []
        let known = meta(for: remote.id)
        let before = store.item(withID: uuid)
        let dirty = !force && before != nil && known != nil && isChangedLocally(before!, meta: known!)
        let hasImages = before?.imageFile != nil && known?.blobIds == blobIds
        let keptFiles = before.map(\.fileURLs) ?? []
        let hasFiles = isFile && known?.blobIds == blobIds && !keptFiles.isEmpty
            && keptFiles.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
        let needsImage = !blobIds.isEmpty && !hasImages && payload.imageBlob.map { prefetched[$0] == nil } == true
        let meter = (isFile && !hasFiles) || needsImage
            ? beginDownload(uuid, spaceId: spaceId, payload: payload) : nil

        var received: [ReceivedFile] = []
        if isFile && !hasFiles {
            for file in payload.fileBlobs ?? [] {
                do {
                    received.append(ReceivedFile(name: file.name, blob: file.blob, folder: file.folder == true,
                                                 data: try await downloadBlob(spaceId: spaceId, blobId: file.blob, itemKey: itemKey, meter: meter)))
                } catch let error as SyncAPIError where error.status == 404 {
                    Log.sync.notice("A file of \(remote.id, privacy: .public) is gone; skipping it")
                }
                try checkActive()
            }
        }

        var imageData: Data?
        var thumbData: Data?
        if !blobIds.isEmpty && !hasImages, let imageBlob = payload.imageBlob {
            do {
                if let ready = prefetched.removeValue(forKey: imageBlob) {
                    (imageData, thumbData) = (ready.image, ready.thumbnail)
                } else {
                    let image = try await downloadBlob(spaceId: spaceId, blobId: imageBlob, itemKey: itemKey, meter: meter)
                    // The thumbnail is made here rather than downloaded: half the requests.
                    (imageData, thumbData) = (image, await Self.thumbnail(of: image))
                }
                // An image this Mac can't decode: use the sender's thumbnail.
                if thumbData == nil, let thumb = payload.thumbBlob {
                    thumbData = try? await downloadBlob(spaceId: spaceId, blobId: thumb, itemKey: itemKey)
                }
            } catch let error as SyncAPIError where error.status == 404 {
                Log.sync.notice("Image of \(remote.id, privacy: .public) is gone; skipping it")
                return
            }
            try checkActive()
        }

        var written: [WrittenFile] = []
        if !received.isEmpty {
            written = await Self.writeReceivedFiles(received, to: AppPaths.syncedFilesFolder(for: uuid))
            try checkActive()
        }

        // No awaits from here on: blobs are written before the item that references them is
        // inserted, so `removeOrphanedBlobs` can never see one without the other.
        let arrived = now()
        let forThisDevice = payload.toDevice != nil && payload.toDevice == deviceId
        let existing = store.item(withID: uuid)
        let item = existing ?? ClipItem(syncID: uuid, spaceID: localSpaceID(spaceId))
        let localCopy = item.lastCopy
        let localCount = item.copyCount
        let oldImage = item.imageFile
        let oldThumb = item.thumbnailFile
        payload.apply(to: item, localFiles: hasFiles ? keptFiles : written.map(\.url), arrivedAt: arrived)
        item.spaceID = localSpaceID(spaceId)
        if dirty && existing != nil {
            // Unpushed local copy activity survives (with the device it was on); content and pin
            // state come from the server.
            if localCopy.at > item.lastCopiedAt { item.lastCopy = localCopy }
            item.copyCount = max(localCount, item.copyCount)
        }
        // Sent to this Mac: it goes to the top.
        if forThisDevice { item.lastCopiedAt = arrived }
        if let imageData {
            let base = UUID().uuidString
            do {
                try store.blobs.write(imageData, name: base + ".png")
                item.imageFile = base + ".png"
                if let thumbData {
                    try store.blobs.write(thumbData, name: base + "-thumb.png")
                    item.thumbnailFile = base + "-thumb.png"
                } else {
                    item.thumbnailFile = nil
                }
            } catch {
                Log.sync.error("Can't write an image blob: \(error.localizedDescription, privacy: .public)")
                if existing == nil { return }
            }
            if oldImage != item.imageFile { store.blobs.delete(oldImage) }
            if oldThumb != item.thumbnailFile { store.blobs.delete(oldThumb) }
        } else if item.kind != .image {
            store.blobs.delete(oldImage)
            store.blobs.delete(oldThumb)
            item.imageFile = nil
            item.thumbnailFile = nil
        }
        // No longer (or never) a file clip with contents: no folder may stay behind.
        if item.kind != .file { store.removeSyncedFiles(of: uuid) }
        quietly {
            if existing == nil { store.insertSynced(item) }
            commitStore()
        }

        let fileBlobs = hasFiles
            ? (known?.fileBlobs ?? [:])
            : Dictionary(written.map { (Self.fileKey($0.url.path, $0.size), $0.blob) }, uniquingKeysWith: { first, _ in first })
        let fingerprint = dirty ? ((try? SyncPayload.clip(payload).fingerprint()) ?? "")
                                : clipFingerprint(item, blobIds: blobIds, fileBlobs: fileBlobs)
        // Dirty: no stamp, so the merged local activity is fingerprinted and pushed.
        recordMeta(id: remote.id, spaceId: spaceId, category: payload.category, fingerprint: fingerprint,
                   seq: remote.seq, updatedAt: remote.updatedAt, blobIds: blobIds, fileBlobs: fileBlobs,
                   localStamp: dirty ? "" : Self.stamp(item), authorUid: remote.authorUid)
        if forThisDevice { onSentToThisDevice?(uuid, payload.fromDevice) }
        // Sent to this Mac: the HUD says so already.
        if existing == nil && !forThisDevice { noteArrival(remote, spaceId: spaceId, category: payload.category, fromDevice: payload.fromDevice) }
    }

    /// A new item in the space being announced: from someone else, or (personal space) a clip
    /// from one of your other devices. A personal item new to this Mac can only come from elsewhere.
    private func noteArrival(_ remote: RemoteItem, spaceId: String, category: SyncCategory, fromDevice: String? = nil) {
        guard announcingSpace == spaceId, let author = remote.authorUid else { return }
        let personal = spaceId == identity.personalSpaceId
        guard personal ? category.isClip : author != identity.uid else { return }
        arrivals.append(SyncArrival(itemID: remote.id, spaceId: spaceId, authorUid: author, category: category,
                                    fromDevice: fromDevice, isPersonal: personal))
    }

    private func announceArrivals() {
        guard !arrivals.isEmpty else { return }
        let batch = arrivals
        arrivals = []
        if !isStopped { onArrivals?(batch) }
    }

    nonisolated struct ReceivedFile: Sendable {
        var name: String
        var blob: String
        var folder = false
        var data: Data
    }

    nonisolated struct WrittenFile: Sendable {
        var url: URL
        var blob: String
        var size: Int
    }

    /// Saves downloaded files as `Synced Files/<item id>/<name>`, replacing an earlier version,
    /// and marks them as downloaded. Off the main actor: this is disk IO of up to 250 MB.
    @concurrent
    nonisolated static func writeReceivedFiles(_ files: [ReceivedFile], to folder: URL) async -> [WrittenFile] {
        let fm = FileManager.default
        try? fm.removeItem(at: folder)
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            Log.sync.error("Can't create a folder for synced files: \(error.localizedDescription, privacy: .public)")
            return []
        }
        var taken = Set<String>()
        var written: [WrittenFile] = []
        for file in files {
            if file.folder, let unpacked = writeReceivedFolder(file, in: folder, taken: &taken) {
                written.append(unpacked)
                continue
            }
            let url = folder.appending(path: safeFileName(file.name, taken: &taken))
            do {
                try file.data.write(to: url)
                markDownloaded(url)
                written.append(WrittenFile(url: url, blob: file.blob, size: file.data.count))
            } catch {
                Log.sync.error("Can't write a synced file: \(error.localizedDescription, privacy: .public)")
            }
        }
        return written
    }

    /// Unpacks a received folder next to the item's files. Nil when the archive is refused,
    /// and it's then saved as the zip it is.
    nonisolated static func writeReceivedFolder(_ file: ReceivedFile, in folder: URL, taken: inout Set<String>) -> WrittenFile? {
        let archive = folder.appending(path: ".\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: archive) }
        var claimed = taken
        let target = folder.appending(path: safeFileName(FileBlob(name: file.name, blob: file.blob, size: 0, folder: true).localName,
                                                         taken: &claimed), directoryHint: .isDirectory)
        guard (try? file.data.write(to: archive)) != nil, FolderArchive.unpack(archive, into: target) else { return nil }
        taken = claimed
        markDownloaded(target)
        if let walker = FileManager.default.enumerator(at: target, includingPropertiesForKeys: nil) {
            for case let url as URL in walker { markDownloaded(url) }
        }
        FolderArchive.adopt(file.data, for: target)
        return WrittenFile(url: target, blob: file.blob, size: file.data.count)
    }

    /// Quarantines a received file like a browser download, naming Clipboard2 as the agent, so
    /// Gatekeeper checks it before it's opened. Written as the attribute itself (flags 0x0081:
    /// quarantined, downloaded; not yet approved) because LaunchServices names the calling
    /// process instead of the agent we pass.
    nonisolated static func markDownloaded(_ url: URL) {
        let value = String(format: "0081;%08x;Clipboard2;%@", UInt32(Date.now.timeIntervalSince1970), UUID().uuidString)
        let status = value.withCString { bytes in
            setxattr(url.path, "com.apple.quarantine", bytes, strlen(bytes), 0, 0)
        }
        if status != 0 {
            Log.sync.error("Can't quarantine a synced file: errno \(errno)")
        }
    }

    /// A sender-chosen name made safe to use inside our folder: no path parts, never empty, unique.
    nonisolated static func safeFileName(_ name: String, taken: inout Set<String>) -> String {
        var base = (name as NSString).lastPathComponent
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty || base == "." || base == ".." { base = "File" }
        var candidate = base
        var n = 2
        while taken.contains(candidate.lowercased()) {
            let ext = (base as NSString).pathExtension
            let stem = (base as NSString).deletingPathExtension
            candidate = ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)"
            n += 1
        }
        taken.insert(candidate.lowercased())
        return candidate
    }

    private func applySnippet(_ payload: SnippetPayload, remote: RemoteItem, spaceId: String, force: Bool) {
        guard let uuid = UUID(uuidString: remote.id) else { return }
        let existing = snippets.snippet(withID: uuid)
        if !force, let existing, let known = meta(for: remote.id),
           snippetFingerprint(existing) != known.fingerprint,
           existing.updatedAt.syncMillis > remote.updatedAt {
            // Edited here after the server's version: keep ours, the push sends it.
            known.fingerprint = (try? SyncPayload.snippet(payload).fingerprint()) ?? ""
            known.remoteSeq = remote.seq
            known.updatedAt = remote.updatedAt
            return
        }
        let snippet = existing ?? Snippet(syncID: uuid, spaceID: localSpaceID(spaceId))
        payload.apply(to: snippet, arrivedAt: now())
        snippet.spaceID = localSpaceID(spaceId)
        quietly {
            if existing == nil { snippets.insertSynced(snippet) }
            commitSnippets()
        }
        recordMeta(id: remote.id, spaceId: spaceId, category: .snippet, fingerprint: snippetFingerprint(snippet),
                   seq: remote.seq, updatedAt: remote.updatedAt, authorUid: remote.authorUid)
        if existing == nil { noteArrival(remote, spaceId: spaceId, category: .snippet) }
    }

    /// Like a snippet. Clips that point at a folder before it arrives show at the root until now.
    private func applyFolder(_ payload: FolderPayload, remote: RemoteItem, spaceId: String, force: Bool) {
        guard let uuid = UUID(uuidString: remote.id) else { return }
        let existing = store.folder(withID: uuid)
        if !force, let existing, let known = meta(for: remote.id),
           folderFingerprint(existing) != known.fingerprint,
           existing.updatedAt.syncMillis > remote.updatedAt {
            // Renamed or labelled here after the server's version: keep ours, the push sends it.
            known.fingerprint = (try? SyncPayload.folder(payload).fingerprint()) ?? ""
            known.remoteSeq = remote.seq
            known.updatedAt = remote.updatedAt
            return
        }
        let folder = existing ?? ClipFolder(syncID: uuid, spaceID: localSpaceID(spaceId))
        payload.apply(to: folder, arrivedAt: now())
        folder.spaceID = localSpaceID(spaceId)
        quietly {
            if existing == nil { store.insertSynced(folder) }
            commitStore()
        }
        recordMeta(id: remote.id, spaceId: spaceId, category: .folder, fingerprint: folderFingerprint(folder),
                   seq: remote.seq, updatedAt: remote.updatedAt, authorUid: remote.authorUid)
    }

    private func applySecret(_ payload: SecretPayload, remote: RemoteItem, spaceId: String, force: Bool) {
        let existing = secret(withID: remote.id)
        if !force, let existing, let known = meta(for: remote.id),
           secretFingerprint(existing) != known.fingerprint,
           (existing.updatedAt?.syncMillis ?? 0) > remote.updatedAt {
            known.fingerprint = (try? SyncPayload.secret(payload).fingerprint()) ?? ""
            known.localStamp = ""
            known.remoteSeq = remote.seq
            known.updatedAt = remote.updatedAt
            return
        }
        var received = payload
        received.createdAt = min(received.createdAt, now().syncMillis)
        quietly {
            // Kept even when that folder isn't here (yet): the secret shows at the root until it is.
            secrets.syncUpsert(id: existing?.id ?? remote.id, name: received.name, value: received.value,
                               spaceID: localSpaceID(spaceId), folderID: received.folder.flatMap(UUID.init(uuidString:)),
                               username: received.username, urls: received.urls ?? [], notes: received.notes,
                               origin: received.origin, wifi: received.wifi)
        }
        secretsChanged = true
        let ref = secret(withID: remote.id)
        recordMeta(id: remote.id, spaceId: spaceId, category: .secret, fingerprint: ref.flatMap(secretFingerprint) ?? "",
                   seq: remote.seq, updatedAt: remote.updatedAt, localStamp: ref.flatMap(Self.secretStamp) ?? "",
                   authorUid: remote.authorUid)
        if existing == nil { noteArrival(remote, spaceId: spaceId, category: .secret) }
    }

    // MARK: Parallel image downloads

    /// Downloads, decrypts and thumbnails the images `apply` is about to need for `items`, a few at
    /// once. Best effort: anything that fails here is fetched again by `applyClip`, one at a time,
    /// with the usual error and rate-limit handling.
    private func prefetchImages(_ items: ArraySlice<RemoteItem>, spaceId: String, itemKey: Data) async {
        var wanted: [(blob: String, meter: DownloadMeter)] = []
        for remote in items {
            guard remote.deleted == nil, let ciphertext = remote.ciphertext, SyncCategory(rawValue: remote.category)?.isClip == true,
                  !isApplied(remote, spaceId: spaceId),
                  let plaintext = try? await Self.open(ciphertext, key: itemKey,
                                                       aad: SyncCrypto.AAD.item(spaceId: spaceId, itemId: remote.id, category: remote.category)),
                  case .clip(let clip) = try? SyncPayload.decode(plaintext),
                  let blob = clip.imageBlob, prefetched[blob] == nil,
                  needsImage(clip, itemId: remote.id), let uuid = UUID(uuidString: remote.id)
            else { continue }
            wanted.append((blob, beginDownload(uuid, spaceId: spaceId, payload: clip)))
        }
        guard !wanted.isEmpty, !isStopped else { return }
        let api = self.api
        await withTaskGroup(of: (String, Data, Data?)?.self) { group in
            var next = wanted.makeIterator()
            func add() -> Bool {
                guard let (blob, meter) = next.next() else { return false }
                group.addTask {
                    guard let sealed = try? await api.downloadBlob(spaceId: spaceId, blobId: blob, progress: { received, expected in
                              meter.update(blob, received: received, expected: expected)
                          }),
                          let image = try? await Self.open(sealed, key: itemKey, aad: SyncCrypto.AAD.blob(spaceId: spaceId, blobId: blob))
                    else { return nil }
                    return (blob, image, await Self.thumbnail(of: image))
                }
                return true
            }
            for _ in 0..<Self.parallelDownloads where add() {}
            for await result in group {
                if let (blob, image, thumbnail) = result { prefetched[blob] = (image, thumbnail) }
                _ = add()
            }
        }
    }

    /// `apply` would skip this item: this device already has the server's version.
    private func isApplied(_ remote: RemoteItem, spaceId: String) -> Bool {
        guard let meta = meta(for: remote.id) else { return false }
        return meta.spaceId == spaceId && remote.seq > 0 && meta.remoteSeq >= remote.seq
    }

    /// Mirrors `applyClip`: the image is downloaded unless this exact version is already here.
    private func needsImage(_ payload: ClipPayload, itemId: String) -> Bool {
        guard payload.kind == ClipKind.image.rawValue, let uuid = UUID(uuidString: itemId) else { return false }
        let hasImages = store.item(withID: uuid)?.imageFile != nil && meta(for: itemId)?.blobIds == payload.blobIds
        return !hasImages
    }

    @concurrent
    nonisolated static func thumbnail(of image: Data, maxPixels: Int = 480) async -> Data? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let source = CGImageSourceCreateWithData(image as CFData, nil),
              let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        return ImageProcessor.encodePNG(thumb)
    }

    private func downloadBlob(spaceId: String, blobId: String, itemKey: Data, meter: DownloadMeter? = nil) async throws -> Data {
        let sealed = try await api.downloadBlob(spaceId: spaceId, blobId: blobId) { received, expected in
            meter?.update(blobId, received: received, expected: expected)
        }
        return try await Self.open(sealed, key: itemKey, aad: SyncCrypto.AAD.blob(spaceId: spaceId, blobId: blobId))
    }

    // MARK: Download progress

    nonisolated struct ActiveDownload: Sendable {
        var spaceId: String
        var name: String
        var startedAt: Date
        var meter: DownloadMeter
    }

    /// Starts showing a clip as downloading (or returns the meter it already has, from a prefetch).
    private func beginDownload(_ id: UUID, spaceId: String, payload: ClipPayload) -> DownloadMeter {
        if let active = activeDownloads[id] { return active.meter }
        var expected: [String: Int64] = [:]
        var name = "Image"
        if payload.kind == ClipKind.file.rawValue, let files = payload.fileBlobs, let first = files.first {
            for file in files { expected[file.blob] = Int64(file.size + SyncCrypto.sealOverhead) }
            name = files.count > 1 ? "\(first.localName) and \(files.count - 1) more" : first.localName
        } else if let image = payload.imageBlob {
            expected[image] = Int64(max(payload.byteCount ?? 0, 0))
        }
        let meter = DownloadMeter(expected: expected)
        activeDownloads[id] = ActiveDownload(spaceId: spaceId, name: name, startedAt: now(), meter: meter)
        downloadsChanged()
        return meter
    }

    private func endDownload(_ id: UUID) {
        guard activeDownloads.removeValue(forKey: id) != nil else { return }
        publishDownloads()
    }

    private func endDownloads(inSpace spaceId: String) {
        let before = activeDownloads.count
        activeDownloads = activeDownloads.filter { $0.value.spaceId != spaceId }
        if activeDownloads.count != before { publishDownloads() }
    }

    /// Publishes now, and keeps publishing progress while anything downloads.
    private func downloadsChanged() {
        publishDownloads()
        guard downloadsTicker == nil else { return }
        downloadsTicker = Task { [weak self] in
            while true {
                try? await Task.sleep(for: .milliseconds(150))
                guard let self, !self.activeDownloads.isEmpty else { break }
                self.publishDownloads()
            }
            self?.downloadsTicker = nil
        }
    }

    private func publishDownloads() {
        let current = activeDownloads.map { id, active in
            let bytes = active.meter.bytes
            return IncomingDownload(id: id, spaceId: active.spaceId, name: active.name, startedAt: active.startedAt,
                                    received: bytes.received, total: bytes.total)
        }.sorted { $0.startedAt > $1.startedAt }
        guard current != downloads else { return }
        downloads = current
        onDownloadsChanged?(current)
    }

    // MARK: Crypto and file reads, off the main actor

    @concurrent
    nonisolated static func open(_ sealed: Data, key: Data, aad: String) async throws -> Data {
        try SyncCrypto.open(sealed, key: key, aad: aad)
    }

    @concurrent
    nonisolated static func seal(_ plaintext: Data, key: Data, aad: String) async throws -> Data {
        try SyncCrypto.seal(plaintext, key: key, aad: aad)
    }

    /// Reads and seals a file, or nil when it can't be read.
    @concurrent
    nonisolated static func sealFile(at url: URL, key: Data, aad: String) async throws -> Data? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return try SyncCrypto.seal(data, key: key, aad: aad)
    }

    // MARK: Push

    /// Everything a PUT needs, captured before any await so a local delete mid-push can't
    /// leave us holding an invalidated model object.
    private struct PushJob {
        var id: String
        var category: SyncCategory
        var sortAt: Int64
        var updatedAt: Int64
        var plaintext: Data
        var fingerprint: String
        var blobIds: [String]
        var fileBlobs: [String: String] = [:]
        /// What a refusal is remembered by (see `Rejection.key`).
        var rejectKey: String
        /// Recorded on success, so an unchanged item is skipped cheaply.
        var localStamp: String = ""
        var toDevice: String?
        /// Read from disk only when sent, so a tick with many files never holds them all in memory.
        var uploads: [(id: String, file: URL)] = []
        /// An origin's documents to upload first, by id (also their blob ids); read from the vault when sent.
        var documentUploads: [String] = []
    }

    private func push(_ space: SyncSpace, itemKey: Data) async throws {
        if space.isAuthenticator {
            try await pushAuthenticator(space, itemKey: itemKey)
            return
        }
        let spaceId = space.id
        // Deletions first: a full quota or a rate limit while uploading must never hold them back.
        try await pushDeletions(spaceId: spaceId, itemKey: itemKey)
        // Without Send, a member may still delete their own items but add or change nothing;
        // local changes wait here until Send is back.
        guard space.canSend else { return }
        let hidesSecrets = !space.canSeeSecrets

        let localSpace = localSpaceID(spaceId)
        // The very record `recordMeta` updates after an accepted write, so the two never disagree.
        var metaByID: [String: SyncMeta] = [:]
        for meta in metas(inSpace: spaceId) { metaByID[meta.localId] = self.meta(for: meta.localId) ?? meta }
        let nowMs = now().syncMillis
        // A contact's item stays theirs: the server would make an edit (a label, a copy) ours, and
        // it would show up in their Inbox as sent by us. The edit stays on this Mac.
        let isDirect = space.isDirect
        func theirs(_ meta: SyncMeta?) -> Bool {
            guard isDirect, let author = meta?.authorUid else { return false }
            return author != identity.uid
        }

        var jobs: [PushJob] = []
        // Folders before their clips, so a member who pulls mid-push finds the folder first.
        // Never in a contact's space (not in v1).
        if !isDirect {
            // Parents before their subfolders, so a member never sees one at the top level for long.
            let folders = store.folders(inSpace: localSpace)
            let byID = Dictionary(folders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let ordered = FolderTree(folders).flattened().compactMap { byID[$0.node.id] }
            for folder in ordered {
                let id = folder.id.uuidString.lowercased()
                let meta = metaByID[id]
                let payload = SyncPayload.folder(FolderPayload(folder: folder))
                let updatedAt = max(folder.updatedAt.syncMillis, (meta?.updatedAt ?? 0) + 1)
                if let job = makeJob(id: id, payload: payload, meta: meta, sortAt: folder.createdAt.syncMillis,
                                     updatedAt: updatedAt) { jobs.append(job) }
            }
        }
        var history = 0
        var seen: Set<UUID> = []
        for item in store.items(inSpace: localSpace) {
            // Two rows of one clip (an older bug) would each be sent, every pass: the newest goes.
            guard seen.insert(item.id).inserted else { continue }
            if !item.isPinned {
                // Only the newest 200 history items, so the server doesn't trim right away.
                history += 1
                if history > SyncConfig.historyLimit { continue }
            }
            let meta = metaByID[item.id.uuidString.lowercased()]
            if theirs(meta) { continue }
            await prepareFolders(item, meta: meta)
            if let job = clipJob(item, meta: meta, nowMs: nowMs) { jobs.append(job) }
        }
        for snippet in snippets.snippets(inSpace: localSpace) {
            let id = snippet.id.uuidString.lowercased()
            if theirs(metaByID[id]) { continue }
            let payload = SyncPayload.snippet(SnippetPayload(snippet: snippet))
            if let job = makeJob(id: id, payload: payload, meta: metaByID[id], sortAt: snippet.updatedAt.syncMillis,
                                 updatedAt: snippet.updatedAt.syncMillis) { jobs.append(job) }
        }
        // Origins: personal only. Each lists its documents' blobs; new ones are uploaded first.
        if space.isPersonal, let origins {
            for origin in origins.syncOrigins {
                let id = origin.id
                let meta = metaByID[id]
                let payload = SyncPayload.origin(origin.payload)
                let updatedAt = max(origin.updatedAt.syncMillis, (meta?.updatedAt ?? 0) + 1)
                guard var job = makeJob(id: id, payload: payload, meta: meta, sortAt: origin.createdAt.syncMillis,
                                        updatedAt: updatedAt) else { continue }
                let uploaded = Set(meta?.blobIds ?? [])
                job.blobIds = origin.documents.map(\.id)
                job.documentUploads = job.blobIds.filter { !uploaded.contains($0) }
                jobs.append(job)
            }
        }
        for ref in secrets.syncSecrets where ref.spaceID == localSpace && !hidesSecrets {
            let id = ref.id.lowercased()
            let meta = metaByID[id]
            if theirs(meta) { continue }
            let stamp = Self.secretStamp(ref)
            // Unchanged since it was last synced: don't read the Keychain to find out.
            if let meta, let stamp, !meta.localStamp.isEmpty, meta.localStamp == stamp { continue }
            guard let value = secrets.syncValue(id: ref.id) else { continue }
            let payload = SyncPayload.secret(SecretPayload(ref: ref, value: value, notes: secrets.syncNotes(id: ref.id)))
            let updatedAt = max(ref.updatedAt?.syncMillis ?? nowMs, (meta?.updatedAt ?? 0) + 1)
            if let job = makeJob(id: id, payload: payload, meta: meta, sortAt: (ref.createdAt ?? .now).syncMillis,
                                 updatedAt: updatedAt, localStamp: stamp) { jobs.append(job) }
        }

        for job in jobs {
            try checkActive()
            if isRepush(job, meta: metaByID[job.id]) { continue }
            try await send(job, spaceId: spaceId, itemKey: itemKey)
        }
        try checkActive()
    }

    /// The server already accepted exactly this version from this Mac and nothing has changed it
    /// since: sending it again could only loop. The record that let it through is repaired so the
    /// item settles, and the bug is logged once per item.
    private func isRepush(_ job: PushJob, meta: SyncMeta?) -> Bool {
        guard job.toDevice == nil, let fingerprint = accepted[job.id], fingerprint == job.fingerprint else { return false }
        if repushLogged.insert(job.id).inserted {
            Log.sync.fault("Item \(job.id, privacy: .public) was about to be sent again unchanged; not sending it")
        }
        if let meta {
            meta.fingerprint = job.fingerprint
            if !job.localStamp.isEmpty { meta.localStamp = job.localStamp }
            if !job.fileBlobs.isEmpty { meta.fileBlobs = job.fileBlobs }
        }
        return true
    }

    /// Tracked items that no longer exist here were deleted by the user.
    private func pushDeletions(spaceId: String, itemKey: Data) async throws {
        let existing = localIDs(inSpace: localSpaceID(spaceId))
        var doomed: [(id: String, updatedAt: Int64)] = []
        for meta in metas(inSpace: spaceId) where !existing.contains(meta.localId) {
            if meta.detached {
                context.delete(meta)   // never on the server since the resync: nothing to delete there
            } else if !rejectedDeletes.contains(meta.localId) {
                doomed.append((meta.localId, meta.updatedAt))
            }
        }
        for (id, updatedAt) in doomed {
            try checkActive()
            do {
                let outcome = try await api.deleteItem(spaceId: spaceId, itemId: id, updatedAt: max(now().syncMillis, updatedAt + 1))
                try checkActive()
                switch outcome {
                case .saved:
                    if let meta = meta(for: id) { context.delete(meta) }
                    accepted[id] = nil
                    clockSkew = false
                    // Space was freed: items refused for quota may fit now.
                    rejected = rejected.filter { !$0.value.quota }
                case .conflict(let current):
                    try await apply(current, spaceId: spaceId, itemKey: itemKey, force: true)
                }
            } catch let error as SyncAPIError where error.code == "forbidden" {
                // Someone else's item in a group: the deletion stays on this Mac.
                Log.sync.notice("Server refused deleting \(id, privacy: .public): \(error.localizedDescription, privacy: .public)")
                if let meta = meta(for: id) { context.delete(meta) }
                warn(error)
            } catch let error as SyncAPIError where error.isPermanentForItem {
                Log.sync.notice("Server refused deleting \(id, privacy: .public): \(error.localizedDescription, privacy: .public)")
                rejectedDeletes.insert(id)
                if error.code == "clock_skew" { clockSkew = true }
            }
            save()
        }
    }

    private func clipJob(_ item: ClipItem, meta: SyncMeta?, nowMs: Int64) -> PushJob? {
        let id = item.id.uuidString.lowercased()
        let stamp = Self.stamp(item)
        let toDevice = pendingToDevice[id]
        if toDevice == nil, let meta, !meta.localStamp.isEmpty, meta.localStamp == stamp {
            return nil   // unchanged since it was last pushed or received (or a detached straggler)
        }
        guard rejected[id]?.key != stamp else { return nil }
        let tracked = meta.flatMap { $0.detached ? nil : $0 }

        var blobIds = item.kind == .image ? (tracked?.blobIds ?? []) : []
        var fileBlobs = item.kind == .file ? (tracked.map { fileBlobMap(for: item, meta: $0) } ?? [:]) : [:]
        if let tracked, toDevice == nil, clipFingerprint(item, blobIds: blobIds, fileBlobs: fileBlobs) == tracked.fingerprint {
            // Same content after all: remember the stamp so it isn't built and hashed again.
            tracked.localStamp = stamp
            tracked.fileBlobs = fileBlobs
            return nil
        }

        var uploads: [(id: String, file: URL)] = []
        if item.kind == .image && blobIds.isEmpty {
            let fm = FileManager.default
            guard let file = item.imageFile.map(store.blobs.url(for:)), fm.fileExists(atPath: file.path) else {
                rejected[id] = Rejection(key: stamp, quota: false)   // image file missing: nothing to sync
                return nil
            }
            uploads.append((uploadID(item: id, stamp: stamp, file: file), file))
            if let thumb = item.thumbnailFile.map(store.blobs.url(for:)), fm.fileExists(atPath: thumb.path) {
                uploads.append((uploadID(item: id, stamp: stamp, file: thumb), thumb))
            }
            blobIds = uploads.map(\.id)
        } else if item.kind == .file {
            // Each file by path and size: a known one reuses its blob, a new or changed one is
            // uploaded, and one that's gone drops out (never shifting the others' blobs).
            var current: [String: String] = [:]
            for file in Self.uploadableFiles(item) {
                let key = Self.fileKey(file.url.path, file.size)
                if let blob = fileBlobs[key] {
                    current[key] = blob
                } else if current[key] == nil {
                    let blob = uploadID(item: id, stamp: stamp, file: file.upload)
                    uploads.append((blob, file.upload))
                    current[key] = blob
                }
            }
            fileBlobs = current
        }
        var clip = pushPayload(item, blobIds: blobIds, fileBlobs: fileBlobs)
        let fingerprint = (try? SyncPayload.clip(clip).fingerprint()) ?? ""
        if item.kind == .file { blobIds = clip.blobIds }
        // Every write names this Mac, so other devices can say where a copy came from.
        clip.fromDevice = deviceName
        if let toDevice { clip.toDevice = toDevice }
        let updatedAt = max(nowMs, (meta?.updatedAt ?? 0) + 1)
        clip.rev = updatedAt
        let payload = SyncPayload.clip(clip)
        guard let plaintext = try? payload.canonicalJSON() else { return nil }
        guard plaintext.count + SyncCrypto.sealOverhead <= SyncConfig.maxItemCiphertext else {
            Log.sync.notice("Item \(id, privacy: .public) is too large to sync")
            rejected[id] = Rejection(key: stamp, quota: false)
            return nil
        }
        return PushJob(id: id, category: payload.category, sortAt: item.lastCopiedAt.syncMillis, updatedAt: updatedAt,
                       plaintext: plaintext, fingerprint: fingerprint, blobIds: blobIds, fileBlobs: fileBlobs,
                       rejectKey: stamp, localStamp: stamp, toDevice: toDevice, uploads: uploads)
    }

    private func makeJob(id: String, payload: SyncPayload, meta: SyncMeta?, sortAt: Int64, updatedAt: Int64,
                         localStamp: String? = nil) -> PushJob? {
        guard let fingerprint = try? payload.fingerprint() else { return nil }
        if let meta, fingerprint == meta.fingerprint {
            if let localStamp, meta.localStamp != localStamp { meta.localStamp = localStamp }
            return nil
        }
        guard rejected[id]?.key != fingerprint else { return nil }
        guard let plaintext = try? payload.withRev(updatedAt).canonicalJSON() else { return nil }
        guard plaintext.count + SyncCrypto.sealOverhead <= SyncConfig.maxItemCiphertext else {
            rejected[id] = Rejection(key: fingerprint, quota: false)
            return nil
        }
        return PushJob(id: id, category: payload.category, sortAt: sortAt, updatedAt: updatedAt, plaintext: plaintext,
                       fingerprint: fingerprint, blobIds: [], rejectKey: fingerprint, localStamp: localStamp ?? "")
    }

    private static func uploadKey(item: String, stamp: String, file: URL) -> String { "\(item)|\(stamp)|\(file.path)" }

    /// The blob this file was already uploaded as for this version of the item, or a new id.
    private func uploadID(item: String, stamp: String, file: URL) -> String {
        guard let done = uploadedBlobs[Self.uploadKey(item: item, stamp: stamp, file: file)],
              now().timeIntervalSince(done.at) < Self.uploadedBlobAge else { return SyncCrypto.newID() }
        return done.id
    }

    private func send(_ job: PushJob, spaceId: String, itemKey: Data) async throws {
        do {
            for upload in job.uploads {
                let uploadKey = Self.uploadKey(item: job.id, stamp: job.rejectKey, file: upload.file)
                if uploadedBlobs[uploadKey]?.id == upload.id { continue }
                guard let sealed = try await Self.sealFile(at: upload.file, key: itemKey,
                                                           aad: SyncCrypto.AAD.blob(spaceId: spaceId, blobId: upload.id)) else {
                    Log.sync.notice("\(upload.file.lastPathComponent, privacy: .private) is gone; not syncing \(job.id, privacy: .public)")
                    rejected[job.id] = Rejection(key: job.rejectKey, quota: false)
                    return
                }
                try checkActive()
                guard sealed.count <= SyncConfig.maxBlobCiphertext else {
                    rejected[job.id] = Rejection(key: job.rejectKey, quota: false)
                    return
                }
                do {
                    let ticket = try await api.registerBlob(spaceId: spaceId, blobId: upload.id, size: sealed.count)
                    try await api.uploadBlob(ticket, data: sealed)
                } catch let error as SyncAPIError where error.status == 409 {
                    // An item already references this blob id: it's uploaded.
                    Log.sync.notice("Blob \(upload.id, privacy: .public) is already on the server")
                }
                try checkActive()
                uploadedBlobs[uploadKey] = (upload.id, now())
            }
            for documentID in job.documentUploads {
                guard let data = origins?.documentData(documentID) else {
                    Log.sync.notice("A document of \(job.id, privacy: .public) isn't on this Mac; not syncing it yet")
                    rejected[job.id] = Rejection(key: job.rejectKey, quota: false)
                    return
                }
                let sealed = try await Self.seal(data, key: itemKey, aad: SyncCrypto.AAD.blob(spaceId: spaceId, blobId: documentID))
                try checkActive()
                guard sealed.count <= SyncConfig.maxBlobCiphertext else {
                    rejected[job.id] = Rejection(key: job.rejectKey, quota: false)
                    return
                }
                do {
                    let ticket = try await api.registerBlob(spaceId: spaceId, blobId: documentID, size: sealed.count)
                    try await api.uploadBlob(ticket, data: sealed)
                } catch let error as SyncAPIError where error.status == 409 {
                    Log.sync.notice("Blob \(documentID, privacy: .public) is already on the server")
                }
                try checkActive()
            }
            let ciphertext = try await Self.seal(job.plaintext, key: itemKey,
                                                 aad: SyncCrypto.AAD.item(spaceId: spaceId, itemId: job.id, category: job.category.rawValue))
            try checkActive()
            let body = ItemUpload(category: job.category.rawValue, sortAt: job.sortAt, updatedAt: job.updatedAt,
                                  ciphertext: ciphertext, blobIds: job.blobIds)
            let outcome = try await api.putItem(spaceId: spaceId, itemId: job.id, body)
            try checkActive()
            forgetUploads(of: job)
            switch outcome {
            case .saved(let seq, let trimmed):
                clockSkew = false
                if let target = job.toDevice, pendingToDevice[job.id] == target { pendingToDevice[job.id] = nil }
                recordMeta(id: job.id, spaceId: spaceId, category: job.category, fingerprint: job.fingerprint,
                           seq: seq, updatedAt: job.updatedAt, blobIds: job.blobIds, fileBlobs: job.fileBlobs,
                           localStamp: job.localStamp, authorUid: meta(for: job.id)?.authorUid ?? identity.uid)
                accepted[job.id] = job.fingerprint
                for id in trimmed { handleTrimmed(id, spaceId: spaceId) }
            case .conflict(let current):
                try await apply(current, spaceId: spaceId, itemKey: itemKey, force: true)
            }
            save()
        } catch let error as SyncAPIError where error.isPermanentForItem {
            // Kept locally, retried once it changes (quota: also after a deletion or relaunch).
            forgetUploads(of: job)
            Log.sync.notice("Server refused \(job.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            let quota = error.code == "quota_exceeded"
            rejected[job.id] = Rejection(key: job.rejectKey, quota: quota, message: quota ? error.errorDescription : nil)
            switch error.code {
            case "clock_skew": clockSkew = true
            case "forbidden", "send_not_allowed": warn(error)
            default: break
            }
        }
    }

    /// The item's write was answered for good: its uploads are used, or won't be.
    private func forgetUploads(of job: PushJob) {
        for upload in job.uploads {
            uploadedBlobs[Self.uploadKey(item: job.id, stamp: job.rejectKey, file: upload.file)] = nil
        }
    }

    private func warn(_ error: SyncAPIError) {
        guard let message = error.errorDescription, !warnings.contains(message) else { return }
        warnings.append(message)
    }

    /// Why these files can't be shared to a group (nil: they can). Sync would leave a file that's
    /// too big out, and the others would get the item without it, so sharing is refused instead.
    nonisolated static func groupShareProblem(fileURLs: [URL]) -> String? {
        let limit = SyncConfig.maxBlobCiphertext - SyncCrypto.sealOverhead
        var files = 0
        for url in fileURLs where url.isFileURL {
            let size: Int
            if FolderArchive.isFolder(url) {
                size = Int(FolderArchive.estimatedArchiveSize(of: url, stoppingAbove: Int64(limit)))
            } else {
                guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      values.isRegularFile == true, let fileSize = values.fileSize
                else { continue }
                size = fileSize
            }
            if size > limit {
                // Binary megabytes, so the limit reads as the round "100 MB" it is.
                let maximum = "\(SyncConfig.maxBlobCiphertext / 1_048_576) MB"
                let shown = FolderArchive.isFolder(url) ? "over \(maximum)" : Int64(size).formatted(.byteCount(style: .memory))
                return "“\(url.lastPathComponent)” is \(shown). Groups take files up to \(maximum)."
            }
            files += 1
        }
        if files > SyncConfig.maxFilesPerItem {
            return "Groups take at most \(SyncConfig.maxFilesPerItem) files at a time."
        }
        return nil
    }

    static func groupShareProblem(_ item: ClipItem) -> String? {
        if item.isConcealed { return concealedShareProblem }
        return item.kind == .file ? groupShareProblem(fileURLs: item.fileURLs) : nil
    }

    static let concealedShareProblem = "This image holds an authenticator QR code, so it isn't shared. Add it to Authenticator and share codes instead."

    /// A file of a file clip whose contents sync. A folder is uploaded as its archive.
    struct UploadableFile {
        var url: URL
        /// The bytes uploaded: the file, or the folder's archive.
        var size: Int
        var upload: URL
        var isFolder: Bool
    }

    /// Files of a file clip whose contents sync: regular files, and folders already archived
    /// (`prepareFolders`), that fit in one blob, at most 10.
    static func uploadableFiles(_ item: ClipItem) -> [UploadableFile] {
        let limit = SyncConfig.maxBlobCiphertext - SyncCrypto.sealOverhead
        var files: [UploadableFile] = []
        for url in item.fileURLs where url.isFileURL {
            if FolderArchive.isFolder(url) {
                guard let archive = FolderArchive.cached(for: url),
                      let size = try? archive.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= limit
                else { continue }
                files.append(UploadableFile(url: url, size: size, upload: archive, isFolder: true))
            } else {
                guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      values.isRegularFile == true, let size = values.fileSize, size <= limit
                else { continue }
                files.append(UploadableFile(url: url, size: size, upload: url, isFolder: false))
            }
            if files.count == SyncConfig.maxFilesPerItem { break }
        }
        return files
    }

    /// Archives the folders of a file clip about to be pushed, off the main actor, so building
    /// its job (which only reads the cache) finds them.
    private func prepareFolders(_ item: ClipItem, meta: SyncMeta?) async {
        guard item.kind == .file else { return }
        let id = item.id.uuidString.lowercased()
        if pendingToDevice[id] == nil, let meta, !meta.localStamp.isEmpty, meta.localStamp == Self.stamp(item) { return }
        let limit = SyncConfig.maxBlobCiphertext - SyncCrypto.sealOverhead
        for url in item.fileURLs where url.isFileURL && FolderArchive.isFolder(url) {
            _ = await FolderArchive.prepare(url, limit: limit)
        }
    }

    /// The key of a file in `SyncMeta.fileBlobs`.
    nonisolated static func fileKey(_ path: String, _ size: Int) -> String { "\(path)|\(size)" }

    /// The file → blob map of a tracked file clip. Clips synced before the map existed listed
    /// their blobs in the order of the files on disk; that order is trusted only while the
    /// payload is exactly what was sent (names, sizes and paths are all in its fingerprint).
    private func fileBlobMap(for item: ClipItem, meta: SyncMeta) -> [String: String] {
        guard meta.fileBlobs.isEmpty, !meta.blobIds.isEmpty else { return meta.fileBlobs }
        let positional = Dictionary(zip(Self.uploadableFiles(item), meta.blobIds).map { (Self.fileKey($0.url.path, $0.size), $1) },
                                    uniquingKeysWith: { first, _ in first })
        return clipFingerprint(item, blobIds: [], fileBlobs: positional) == meta.fingerprint ? positional : [:]
    }

    private func handleTrimmed(_ id: String, spaceId: String) {
        accepted[id] = nil
        quietly {
            if spaceId == identity.personalSpaceId {
                if let meta = meta(for: id) { detach(meta) }
            } else {
                deleteLocal(id)
                if let meta = meta(for: id) { context.delete(meta) }
            }
            commitLocal()
        }
    }

    // MARK: Fingerprints

    /// The clip payload as pushed: images by `blobIds` (image, thumbnail), files by the map;
    /// rich text is dropped when it would exceed the item limit.
    func pushPayload(_ item: ClipItem, blobIds: [String], fileBlobs: [String: String] = [:]) -> ClipPayload {
        let payload: ClipPayload
        if item.kind == .file {
            let files = Self.uploadableFiles(item).compactMap { file -> FileBlob? in
                guard let blob = fileBlobs[Self.fileKey(file.url.path, file.size)] else { return nil }
                let name = file.url.lastPathComponent
                return file.isFolder ? FileBlob(name: name + ".zip", blob: blob, size: file.size, folder: true)
                                     : FileBlob(name: name, blob: blob, size: file.size)
            }
            payload = ClipPayload(item: item, fileBlobs: files)
        } else {
            payload = ClipPayload(item: item, imageBlob: blobIds.first, thumbBlob: blobIds.dropFirst().first)
        }
        guard payload.rtf != nil || payload.html != nil,
              let size = try? SyncPayload.clip(payload).canonicalJSON().count,
              size + SyncCrypto.sealOverhead > SyncConfig.maxItemCiphertext
        else { return payload }
        return payload.withoutRichText
    }

    func clipFingerprint(_ item: ClipItem, blobIds: [String], fileBlobs: [String: String] = [:]) -> String {
        (try? SyncPayload.clip(pushPayload(item, blobIds: blobIds, fileBlobs: fileBlobs)).fingerprint()) ?? ""
    }

    /// Whether a tracked item changed here since it was last pushed or received.
    private func isChangedLocally(_ item: ClipItem, meta: SyncMeta) -> Bool {
        if !meta.localStamp.isEmpty { return Self.stamp(item) != meta.localStamp }
        let blobIds = item.kind == .image ? meta.blobIds : []
        let files = item.kind == .file ? fileBlobMap(for: item, meta: meta) : [:]
        return clipFingerprint(item, blobIds: blobIds, fileBlobs: files) != meta.fingerprint
    }

    /// A digest of every field the payload is built from, without loading rich text or reading
    /// files: cheap enough to check each item on every tick.
    static func stamp(_ item: ClipItem) -> String {
        var fields: [String] = [
            item.kindRaw, item.contentHash, item.preview, item.fileURLStrings.joined(separator: "\n"),
            item.imageFile ?? "", item.thumbnailFile ?? "", "\(item.imageWidth)x\(item.imageHeight)", "\(item.byteCount)",
            item.sourceBundleID ?? "", item.sourceAppName ?? "", item.isPinned ? "pinned" : "",
            "\(item.pinnedAt?.syncMillis ?? 0)", item.label ?? "", "\(item.copyCount)",
            "\(item.createdAt.syncMillis)", "\(item.lastCopiedAt.syncMillis)", item.spaceID ?? "",
            item.folderID?.uuidString ?? "",
        ]
        // The device joins only when set, so items copied before it was recorded keep their stamps.
        if let device = item.copiedOnId { fields += [device, item.copiedOn ?? ""] }
        return SyncCrypto.sha256Hex(Data(fields.joined(separator: "\u{1F}").utf8))
    }

    /// For secrets with an `updatedAt`: changes whenever the name or value does.
    private static func secretStamp(_ ref: SecretRef) -> String? {
        guard let updated = ref.updatedAt else { return nil }
        // The folder joins only when set, so secrets outside folders keep the stamps they had.
        var fields: [String] = [ref.name, "\(updated.syncMillis)", "\(ref.createdAt?.syncMillis ?? 0)", ref.spaceID ?? ""]
        if let folder = ref.folderID { fields.append(folder.uuidString.lowercased()) }
        // A password's fields join only when set, likewise.
        if ref.isPassword || ref.notesStamp != nil {
            fields += [ref.username ?? "", ref.urls.joined(separator: "\u{1E}"), ref.notesStamp ?? ""]
        }
        // Its origin likewise.
        if let origin = ref.originID { fields.append("origin:" + origin) }
        // And a Wi-Fi network's details.
        if let wifi = ref.wifi { fields.append("wifi:\(wifi.ssid)\u{1E}\(wifi.security.rawValue)\u{1E}\(wifi.isHidden)") }
        return SyncCrypto.sha256Hex(Data(fields.joined(separator: "\u{1F}").utf8))
    }

    private func snippetFingerprint(_ snippet: Snippet) -> String {
        (try? SyncPayload.snippet(SnippetPayload(snippet: snippet)).fingerprint()) ?? ""
    }

    private func folderFingerprint(_ folder: ClipFolder) -> String {
        (try? SyncPayload.folder(FolderPayload(folder: folder)).fingerprint()) ?? ""
    }

    private func secretFingerprint(_ ref: SecretRef) -> String? {
        guard let value = secrets.syncValue(id: ref.id) else { return nil }
        return try? SyncPayload.secret(SecretPayload(ref: ref, value: value, notes: secrets.syncNotes(id: ref.id))).fingerprint()
    }

    // MARK: Local state

    private func secret(withID id: String) -> SecretRef? {
        secrets.syncSecrets.first { $0.id.lowercased() == id.lowercased() }
    }

    private func localExists(_ meta: SyncMeta) -> Bool {
        let space = localSpaceID(meta.spaceId)
        switch SyncCategory(rawValue: meta.category) {
        case .history, .pinned:
            guard let uuid = UUID(uuidString: meta.localId), let item = store.item(withID: uuid) else { return false }
            return item.spaceID == space
        case .snippet:
            guard let uuid = UUID(uuidString: meta.localId) else { return false }
            return snippets.snippet(withID: uuid) != nil
        case .secret:
            return secret(withID: meta.localId) != nil
        case .folder:
            guard let uuid = UUID(uuidString: meta.localId) else { return false }
            return store.folder(withID: uuid) != nil
        case .otp:
            return authenticators?.authenticator(withID: meta.localId) != nil
        case .origin:
            return origins?.origin(withID: meta.localId) != nil
        case nil:
            return false
        }
    }

    /// Ids of everything that could be tracked in a space: its clips, and every snippet and
    /// secret (as `localExists`, in one fetch each instead of one per item).
    private func localIDs(inSpace space: String?) -> Set<String> {
        var ids = Set(store.items(inSpace: space).map { $0.id.uuidString.lowercased() })
        let allSnippets = (try? context.fetch(FetchDescriptor<Snippet>())) ?? []
        ids.formUnion(allSnippets.map { $0.id.uuidString.lowercased() })
        ids.formUnion(store.allFolders().map { $0.id.uuidString.lowercased() })
        ids.formUnion(secrets.syncSecrets.map { $0.id.lowercased() })
        ids.formUnion((authenticators?.owned ?? []).map(\.id))
        ids.formUnion((origins?.syncOrigins ?? []).map(\.id))
        return ids
    }

    /// Deletes the local clip, snippet or secret with this id (without committing).
    private func deleteLocal(_ id: String) {
        if let uuid = UUID(uuidString: id) {
            if let item = store.item(withID: uuid) { store.removeSynced(item) }
            if let snippet = snippets.snippet(withID: uuid) { snippets.removeSynced(snippet) }
            // Its clips keep pointing at it and read as the root of Saved (PROTOCOL.md → Folders).
            if let folder = store.folder(withID: uuid) { store.removeSynced(folder) }
        }
        if let ref = secret(withID: id) {
            secrets.syncDelete(id: ref.id)
            secretsChanged = true
        }
        if let authenticators, authenticators.authenticator(withID: id) != nil {
            authenticators.syncDelete(id: id)
            authenticatorsChanged = true
        }
        if let origins, origins.origin(withID: id) != nil {
            origins.syncDelete(id: id)
            originsChanged = true
        }
    }

    private func commitLocal() {
        commitStore()
        commitSnippets()
    }

    private func commitStore() {
        if commitsDeferred > 0 { pendingStoreCommit = true } else { store.commitSynced() }
    }

    private func commitSnippets() {
        if commitsDeferred > 0 { pendingSnippetCommit = true } else { snippets.commitSynced() }
    }

    /// Commits what a page applied, once.
    private func flushCommits() {
        quietly {
            if pendingStoreCommit { store.commitSynced() }
            if pendingSnippetCommit { snippets.commitSynced() }
        }
        pendingStoreCommit = false
        pendingSnippetCommit = false
    }

    private func flushSecrets() {
        if authenticatorsChanged {
            authenticatorsChanged = false
            authenticators?.syncDidChange()
        }
        if originsChanged {
            originsChanged = false
            origins?.syncDidChange()
        }
        guard secretsChanged else { return }
        secretsChanged = false
        secrets.syncDidChange()
    }

    private func recordMeta(id: String, spaceId: String, category: SyncCategory, fingerprint: String,
                            seq: Int64, updatedAt: Int64, blobIds: [String] = [], fileBlobs: [String: String] = [:],
                            localStamp: String = "", authorUid: String?) {
        let meta = self.meta(for: id) ?? {
            let meta = SyncMeta(localId: id, spaceId: spaceId, category: category.rawValue)
            context.insert(meta)
            metaIndex?[id] = meta
            return meta
        }()
        meta.spaceId = spaceId
        meta.category = category.rawValue
        meta.fingerprint = fingerprint
        meta.remoteSeq = max(meta.remoteSeq, seq)
        meta.updatedAt = updatedAt
        meta.blobIds = blobIds
        meta.fileBlobs = fileBlobs
        meta.localStamp = localStamp
        meta.detached = false
        if let authorUid { meta.authorUid = authorUid }
    }

    func meta(for id: String) -> SyncMeta? {
        guard indexesMetas else {
            var descriptor = FetchDescriptor<SyncMeta>(predicate: #Predicate { $0.localId == id })
            descriptor.fetchLimit = 1
            return (try? context.fetch(descriptor))?.first
        }
        if metaIndex == nil { metaIndex = loadMetaIndex() }
        // Deleted since the index was built (sign-out, tombstones, resync): gone.
        guard let meta = metaIndex?[id], !meta.isDeleted, meta.modelContext != nil else { return nil }
        return meta
    }

    /// Every sync record by local id, one per item. A second record of an item (stores kept them
    /// from an older bug) is deleted: the push compared the item against one while accepted
    /// writes updated the other, so the item was sent again on every pass. The one kept is the
    /// one that heard from the server last.
    private func loadMetaIndex() -> [String: SyncMeta] {
        var index: [String: SyncMeta] = [:]
        var dropped = 0
        for meta in (try? context.fetch(FetchDescriptor<SyncMeta>())) ?? [] {
            guard let kept = index[meta.localId] else {
                index[meta.localId] = meta
                continue
            }
            let newer = (meta.remoteSeq, meta.updatedAt) > (kept.remoteSeq, kept.updatedAt)
            context.delete(newer ? kept : meta)
            if newer { index[meta.localId] = meta }
            dropped += 1
        }
        if dropped > 0 {
            Log.sync.error("Dropped \(dropped) duplicate sync records")
            save()
        }
        return index
    }

    func metas(inSpace spaceId: String) -> [SyncMeta] {
        (try? context.fetch(FetchDescriptor<SyncMeta>(predicate: #Predicate { $0.spaceId == spaceId }))) ?? []
    }

    func allSpaces() -> [SyncSpace] {
        (try? context.fetch(FetchDescriptor<SyncSpace>(sortBy: [SortDescriptor(\.createdAt)]))) ?? []
    }

    private func save() {
        do {
            try context.save()
        } catch {
            Log.sync.error("Sync state save failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: Sign-out

    /// Deletes group data, sync metadata and cursors. Personal history stays.
    /// `includingPersonal`: also deletes what the personal space synced here (a passwordless
    /// device whose window ended, or that was signed out elsewhere: nothing of the account stays).
    static func wipeLocalState(context: ModelContext, store: ClipStore, snippets: SnippetStore,
                               secrets: any SyncSecretSource, authenticators: AuthenticatorStore? = nil,
                               includingPersonal: Bool = false) {
        let spaces = (try? context.fetch(FetchDescriptor<SyncSpace>())) ?? []
        if includingPersonal {
            let personal = Set(spaces.filter(\.isPersonal).map(\.id))
            let synced = ((try? context.fetch(FetchDescriptor<SyncMeta>())) ?? []).filter { personal.contains($0.spaceId) }
            var removedSecret = false
            for meta in synced {
                let id = meta.localId
                if let uuid = UUID(uuidString: id) {
                    if let item = store.item(withID: uuid) { store.removeSynced(item) }
                    if let snippet = snippets.snippet(withID: uuid) { snippets.removeSynced(snippet) }
                    if let folder = store.folder(withID: uuid) { store.removeSynced(folder) }
                }
                if secrets.syncSecrets.contains(where: { $0.id == id }) {
                    secrets.syncDelete(id: id)
                    removedSecret = true
                }
                if let authenticators, authenticators.authenticator(withID: id) != nil { authenticators.syncDelete(id: id) }
            }
            if removedSecret { secrets.syncDidChange() }
            store.commitSynced()
            snippets.commitSynced()
        }
        authenticators?.detachForSignOut()
        var groupIDs = Set(spaces.filter { !$0.isPersonal }.map(\.id))
        groupIDs.formUnion(store.allItems().compactMap(\.spaceID))
        groupIDs.formUnion(((try? context.fetch(FetchDescriptor<Snippet>())) ?? []).compactMap(\.spaceID))
        groupIDs.formUnion(store.allFolders().compactMap(\.spaceID))
        for id in groupIDs {
            store.removeAll(inSpace: id)
            snippets.removeAll(inSpace: id)
        }
        var removedSecret = false
        for ref in secrets.syncSecrets where ref.spaceID != nil {
            secrets.syncDelete(id: ref.id)
            removedSecret = true
        }
        if removedSecret { secrets.syncDidChange() }
        // One by one: a batch delete resets the context under objects other code still holds.
        for meta in (try? context.fetch(FetchDescriptor<SyncMeta>())) ?? [] { context.delete(meta) }
        for space in spaces { context.delete(space) }
        try? context.save()
    }
}

/// A new item someone else put in a group or sent as a contact (it's stored here by now).
nonisolated struct SyncArrival: Sendable, Equatable {
    /// The server's item id (lowercase).
    var itemID: String
    var spaceId: String
    var authorUid: String
    var category: SyncCategory
    /// The writer's device (`fromDevice`), when it said.
    var fromDevice: String? = nil
    /// In the personal space: one of your other devices copied it.
    var isPersonal = false
}

/// A synced clip whose image or files are still downloading ("Receiving report.pdf, 12 of 80 MB").
nonisolated struct IncomingDownload: Identifiable, Equatable, Sendable {
    /// The clip's id; it's in the store once the download ends, unless it failed.
    var id: UUID
    var spaceId: String
    var name: String
    var startedAt: Date
    var received: Int64
    /// 0 while unknown.
    var total: Int64

    var fraction: Double? { total > 0 ? min(1, Double(received) / Double(total)) : nil }

    /// "12.4 MB of 80 MB", or "12.4 MB" while the total is unknown.
    var progressText: String {
        let received = self.received.formatted(.byteCount(style: .file))
        guard total > 0 else { return received }
        return "\(received) of \(total.formatted(.byteCount(style: .file)))"
    }
}

/// Bytes per blob of one downloading clip, written from URLSession's threads and read by the engine.
nonisolated final class DownloadMeter: Sendable {
    private let blobs: OSAllocatedUnfairLock<[String: Bytes]>

    struct Bytes: Sendable {
        var received: Int64 = 0
        var expected: Int64
    }

    init(expected: [String: Int64]) {
        blobs = OSAllocatedUnfairLock(initialState: expected.mapValues { Bytes(expected: $0) })
    }

    func update(_ blob: String, received: Int64, expected: Int64) {
        blobs.withLock { state in
            let known = state[blob]?.expected ?? 0
            state[blob] = Bytes(received: received, expected: expected > 0 ? expected : known)
        }
    }

    /// `total` is 0 while any blob's size is still unknown.
    var bytes: (received: Int64, total: Int64) {
        blobs.withLock { state in
            let received = state.values.reduce(Int64(0)) { $0 + $1.received }
            guard state.values.allSatisfy({ $0.expected > 0 }) else { return (received, 0) }
            return (received, state.values.reduce(Int64(0)) { $0 + max($1.expected, $1.received) })
        }
    }
}
