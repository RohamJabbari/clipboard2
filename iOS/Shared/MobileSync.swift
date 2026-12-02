import Foundation

/// The iOS sync client (PROTOCOL.md → Client sync rules), on the shared `SyncAPI`, `SyncCrypto`
/// and payloads. Smaller than the Mac engine on purpose: it pulls the personal and authenticator
/// spaces, the folders, saved items and secrets of groups, and shared codes; it pushes clips,
/// folders, secrets, authenticators and origins changed on this device, including copies sent to
/// groups and contacts. A copy sent to a contact, or a group's unsaved item, leaves this device
/// once it's uploaded (docs/features/ios.md → Next).
final class MobileSync {
    let store: MobileStore
    let vault: MobileVault?
    private(set) var session: MobileSession
    private let makeAPI: (String) -> any SyncService
    private let saveSession: (MobileSession) -> Void
    /// Sent with each write as `fromDevice`.
    let deviceName: String?
    /// Space keys unwrapped this run, by space id.
    private var spaceKeys: [String: Data] = [:]
    /// Groups: their folders, saved items and (when you may see them) secrets are kept here.
    private(set) var groupSpaces: Set<String> = []
    /// Groups whose secrets you may not see (PROTOCOL.md → Member access).
    private var secretlessGroups: Set<String> = []
    /// Bumped when sync keeps more than before: every space is then walked from the start once.
    static let contentVersion = 1
    /// The push running now, if any (`push` runs one at a time).
    private var pushing: Task<Void, any Error>?
    var onSessionChange: ((MobileSession) -> Void)?
    /// Set for the first sync after sign-in: heads are fetched to estimate it, and every step reports.
    var onProgress: ((SyncProgress) -> Void)?
    private var progress = SyncProgress()

    static let thumbnailsPerSync = 60
    /// Thumbnails downloaded at the same time.
    static let parallelDownloads = 6

    init(session: MobileSession, store: MobileStore, vault: MobileVault?,
         makeAPI: @escaping (String) -> any SyncService = MobileSync.liveAPI,
         saveSession: @escaping (MobileSession) -> Void = SessionKeychain.save, deviceName: String? = nil) {
        self.session = session
        self.deviceName = deviceName
        self.saveSession = saveSession
        self.store = store
        self.vault = vault
        self.makeAPI = makeAPI
    }

    nonisolated static func liveAPI(token: String) -> any SyncService {
        SyncAPI(base: SyncConfig.apiBase, transport: URLSessionTransport(), token: { token })
    }

    var api: any SyncService { makeAPI(session.token) }

    private func report(_ change: (inout SyncProgress) -> Void) {
        guard let onProgress else { return }
        change(&progress)
        onProgress(progress)
    }

    // MARK: Runs

    /// Pull, then push. The app's "Sync now", launch and foreground.
    func sync() async throws {
        progress = SyncProgress()
        // What's waiting goes up first: a long pull (a first sync, a re-read) never holds it back.
        try await pushPending()
        try await pull()
        if onProgress != nil { await fetchThumbnails() }
        report { $0.beginFinishing() }
        try await pushPending()
        report { $0.finish() }
    }

    /// Everything new on the server: spaces, their changes, shared codes. Pushes don't wait for it
    /// (the app runs them on their own, `pushPending`), and thumbnails come after (`fetchThumbnails`).
    func pull() async throws {
        try await authenticated {
            if store.state.contentVersion < Self.contentVersion {
                store.update { state in
                    state.cursors = [:]
                    state.contentVersion = Self.contentVersion
                }
            }
            let spaces = try unlockSpaces(try await api.spaces())
            let pulled = spaces.filter { !$0.isDirect }
            if onProgress != nil {
                let heads = try? await api.heads().heads
                let cursors = Dictionary(pulled.map { ($0.id, store.state.cursors[$0.id] ?? 0) }, uniquingKeysWith: { a, _ in a })
                report { $0.begin(cursors: cursors, heads: heads) }
            }
            for space in pulled {
                guard let key = itemKey(space.id) else { continue }
                try await pull(spaceId: space.id, itemKey: key)
            }
            removeGoneSpaces(keeping: Set(pulled.map(\.id)))
            try await pullSharedCodes()
            store.update { $0.lastSync = .now }
        }
    }

    /// A 401 ends the session here too.
    private func authenticated<T>(_ work: () async throws -> T) async throws -> T {
        do {
            return try await work()
        } catch let error as SyncAPIError where error.code == "unauthenticated" {
            expire()
            throw error
        }
    }

    /// Heads, held open by a server that waits until they differ from `rev` (PROTOCOL.md → Heads).
    func heads(after rev: String?) async throws -> RemoteHeads {
        try await authenticated {
            if let rev { return try await api.heads(after: rev) }
            return try await api.heads()
        }
    }

    /// This device's APNs token for pushes about new copies, and the sources switched off; true
    /// when the server sends them.
    func registerPushToken(_ token: String, environment: String, off: [String]) async throws -> Bool {
        try await api.registerPushToken(token, environment: environment, off: off)
    }

    func removePushToken() async throws {
        try await api.removePushToken()
    }

    /// Only what waits to be pushed, right away: a change made here (the app), or what the share
    /// extension made. Asks for the spaces list only when a key it needs isn't open yet.
    func pushPending() async throws {
        guard hasPending else { return }
        let needed = pendingSpaces.filter { spaceKeys[$0] == nil }
        try await authenticated {
            if !needed.isEmpty { _ = try unlockSpaces(try await api.spaces()) }
            try await push()
        }
    }

    /// `pushPending`, stopped after `limit`: an extension or intent only has a little time. What
    /// isn't uploaded by then stays waiting, and the app pushes it next time.
    func pushPending(within limit: Duration) async {
        let push = Task { try await pushPending() }
        let timer = Task {
            try? await Task.sleep(for: limit)
            push.cancel()
        }
        _ = try? await push.value
        timer.cancel()
    }

    /// Something is waiting to be pushed.
    var hasPending: Bool {
        let state = store.state
        return !state.deletes.isEmpty || state.clips.contains(where: \.needsPush) || state.folders.contains { $0.needsPush == true }
            || vault?.state.hasChanges == true
    }

    /// The spaces what's waiting goes to (an authenticator added here has none yet).
    var pendingSpaces: Set<String> {
        let state = store.state
        var spaces = Set(state.clips.filter(\.needsPush).map(\.spaceId) + state.deletes.map(\.spaceId)
                         + state.folders.filter { $0.needsPush == true }.map(\.spaceId))
        if let vault = vault?.state {
            spaces.formUnion(vault.secrets.filter(\.record.needsPush).map(\.spaceId))
            spaces.formUnion(vault.otps.filter(\.record.needsPush).map(\.spaceId))
            spaces.formUnion(vault.origins.filter(\.record.needsPush).map(\.spaceId))
            spaces.formUnion(vault.deletes.filter { $0.wholeSpace != true }.map(\.spaceId))
        }
        spaces.remove(MobileOTP.newSpace)
        spaces.remove(MobileState.localSpaceId)
        return spaces
    }

    private func expire() {
        session.expired = true
        saveSession(session)
        onSessionChange?(session)
    }

    // MARK: Spaces and keys

    /// The spaces this client uses, with their keys unwrapped and pinned. A group or contact whose
    /// key doesn't open (or changed) is left out rather than stopping the whole sync. Groups and
    /// contacts are stored for Save and Send to; ones that went away take their local data along.
    func unlockSpaces(_ spaces: [RemoteSpace]) throws -> [RemoteSpace] {
        var unlocked: [RemoteSpace] = []
        for space in spaces where ["personal", "authenticator", "group", "direct"].contains(space.kind) {
            do {
                _ = try spaceKey(for: space)
                unlocked.append(space)
            } catch where !space.isPersonal {
                Log.sync.error("Skipping space \(space.id, privacy: .public): its key doesn't open")
            }
        }
        groupSpaces = Set(unlocked.filter { $0.kind == "group" }.map(\.id))
        secretlessGroups = Set(unlocked.filter { $0.kind == "group" && $0.role != "owner" && $0.canSeeSecrets == false }.map(\.id))
        let reachable = unlocked.compactMap { MobileSpace.make($0, uid: session.uid, spaceKey: spaceKeys[$0.id]) }
        if store.state.spaces != reachable {
            let ids = Set(reachable.map(\.id))
            store.update { state in
                for gone in state.spaces where !ids.contains(gone.id) { state.removeSpace(gone.id) }
                state.spaces = reachable
            }
        }
        return unlocked
    }

    /// Unwraps a space key and pins it: the same space must always come with the same key.
    func spaceKey(for space: RemoteSpace) throws -> Data {
        if let key = spaceKeys[space.id] { return key }
        let key = try SyncCrypto.unwrapSpaceKey(space.wrappedKey, spaceId: space.id, uid: session.uid,
                                                privateKey: session.privateKey)
        let pin = SyncCrypto.sha256Hex(key)
        if let known = session.spaceKeyPins[space.id] {
            guard known == pin else {
                Log.sync.error("Space \(space.id, privacy: .public) came with a different key; ignoring it")
                throw SyncCryptoError.badKey
            }
        } else {
            session.spaceKeyPins[space.id] = pin
            saveSession(session)
            onSessionChange?(session)
        }
        spaceKeys[space.id] = key
        return key
    }

    /// A space key made here (a new group or authenticator): used and pinned from now on.
    func adopt(_ key: Data, for spaceId: String) {
        spaceKeys[spaceId] = key
        session.spaceKeyPins[spaceId] = SyncCrypto.sha256Hex(key)
        saveSession(session)
        onSessionChange?(session)
    }

    /// A space's key, unlocked from the spaces list when this run hasn't needed it yet.
    func key(for spaceId: String) async throws -> Data {
        if let key = spaceKeys[spaceId] { return key }
        guard let space = try await api.spaces().first(where: { $0.id == spaceId }) else { throw SyncCryptoError.badKey }
        return try spaceKey(for: space)
    }

    /// A group, from this run's spaces or the ones stored (a push can run before the first pull).
    private func isGroupSpace(_ spaceId: String) -> Bool {
        groupSpaces.contains(spaceId) || store.state.space(spaceId)?.kind == .group
    }

    private func itemKey(_ spaceId: String) -> Data? {
        spaceKeys[spaceId].map { SyncCrypto.itemKey(spaceKey: $0) }
    }

    // MARK: Pull

    private func pull(spaceId: String, itemKey: Data) async throws {
        var since = store.state.cursors[spaceId] ?? 0
        var full = false
        while true {
            let page = try await api.changes(spaceId: spaceId, since: since, limit: SyncConfig.changesPageSize, full: full)
            if page.resetRequired {
                // Past the purge horizon: walk the space from the start again.
                since = 0
                full = true
                report { $0.restart(spaceId: spaceId) }
                continue
            }
            since = max(since, page.nextSince)
            apply(page.items, spaceId: spaceId, itemKey: itemKey, cursor: since)
            let cursor = since
            report { $0.page(spaceId: spaceId, items: page.items.count, nextSince: cursor, hasMore: page.hasMore) }
            if !page.hasMore { break }
        }
    }

    /// One remote item into the store or the vault.
    func apply(_ remote: RemoteItem, spaceId: String, itemKey: Data, now: Date = .now) {
        apply([remote], spaceId: spaceId, itemKey: itemKey, now: now)
    }

    /// A page of remote items into the store and the vault, one write each (with the space's new
    /// cursor, if given): newer upserts replace, `user` tombstones delete, `trimmed` ones stop
    /// tracking a personal history item. Groups contribute their folders, saved items and (when
    /// you may see them) secrets; an item that leaves a group's Saved leaves this device.
    func apply(_ remotes: [RemoteItem], spaceId: String, itemKey: Data, cursor: Int64? = nil, now: Date = .now) {
        let isPersonal = spaceId == session.personalSpaceId
        let isGroup = isGroupSpace(spaceId)
        let opened: [(remote: RemoteItem, payload: SyncPayload?)] = remotes.map { remote in
            (remote, remote.deleted == nil ? open(remote, spaceId: spaceId, itemKey: itemKey) : nil)
        }
        let arrived = now.syncMillis
        store.update { state in
            for (remote, payload) in opened {
                if let deleted = remote.deleted {
                    if deleted == "trimmed", isPersonal, let index = state.clips.firstIndex(where: { $0.id == remote.id }) {
                        state.clips[index].trimmed = true
                        state.clips[index].fingerprint = nil
                    } else {
                        state.remove(remote.id)
                    }
                    continue
                }
                switch payload {
                case .clip(var clip)?:
                    let previous = state.clip(remote.id)
                    // Last write wins: a newer local version (pushed or not) stays.
                    if let previous, previous.updatedAt > remote.updatedAt { continue }
                    guard !isGroup || clip.isPinned else {
                        state.remove(remote.id)
                        continue
                    }
                    clip.createdAt = min(clip.createdAt, arrived)
                    clip.lastCopiedAt = min(clip.lastCopiedAt, arrived)
                    state.upsert(MobileClip(id: remote.id, spaceId: spaceId, payload: clip, updatedAt: remote.updatedAt,
                                            fingerprint: try? payload?.fingerprint(), needsPush: false,
                                            authorUid: remote.authorUid,
                                            localImage: previous?.localImage, localThumb: previous?.localThumb))
                case .folder(let folder)?:
                    if let local = state.folders.first(where: { $0.id == remote.id }), local.updatedAt > remote.updatedAt { continue }
                    state.upsert(MobileFolder(id: remote.id, spaceId: spaceId, payload: folder, updatedAt: remote.updatedAt))
                default:
                    break
                }
            }
            if let cursor { state.cursors[spaceId] = cursor }
        }
        guard let vault else { return }
        let hidesSecrets = secretlessGroups.contains(spaceId)
        vault.update { vault in
            for (remote, payload) in opened {
                let record = SyncRecord(updatedAt: remote.updatedAt, authorUid: remote.authorUid)
                switch payload {
                case nil where remote.deleted != nil:
                    vault.forget(remote.id)
                case .secret(let secret)? where !hidesSecrets:
                    vault.receive(MobileSecret(id: remote.id, spaceId: spaceId, payload: secret, syncRecord: record), in: \.secrets)
                case .otp(let otp)?:
                    vault.receive(MobileOTP(id: remote.id, spaceId: spaceId, payload: otp, syncRecord: record), in: \.otps)
                case .origin(let origin)? where isPersonal:
                    vault.receive(MobileOrigin(id: remote.id, spaceId: spaceId, payload: origin, syncRecord: record), in: \.origins)
                default:
                    // Snippets expand as you type on the Mac; nothing to show on iOS yet.
                    break
                }
            }
            if hidesSecrets { vault.secrets.removeAll { $0.spaceId == spaceId } }
        }
    }

    /// Decrypts an item; nil when it doesn't open or its `rev` doesn't match the server's
    /// `updatedAt` (rollback protection).
    private func open(_ remote: RemoteItem, spaceId: String, itemKey: Data) -> SyncPayload? {
        guard let ciphertext = remote.ciphertext, let category = SyncCategory(rawValue: remote.category) else { return nil }
        do {
            let plaintext = try SyncCrypto.open(ciphertext, key: itemKey,
                                                aad: SyncCrypto.AAD.item(spaceId: spaceId, itemId: remote.id, category: category.rawValue))
            let payload = try SyncPayload.decode(plaintext)
            if let rev = payload.rev, rev != remote.updatedAt { return nil }
            return payload
        } catch {
            Log.sync.error("Can't open item \(remote.id, privacy: .public): \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// Authenticator spaces that are gone (deleted, transferred) take their seed with them; groups
    /// that are gone, their secrets. One added here whose space isn't made yet stays.
    private func removeGoneSpaces(keeping spaces: Set<String>) {
        vault?.update { vault in
            vault.otps.removeAll { !spaces.contains($0.spaceId) && $0.spaceId != MobileOTP.newSpace }
            vault.secrets.removeAll { !spaces.contains($0.spaceId) }
            vault.origins.removeAll { !spaces.contains($0.spaceId) }
        }
    }

    private func pullSharedCodes() async throws {
        guard let vault else { return }
        let entries = try await api.sharedCodes()
        var shared: [MobileSharedCodes] = []
        for entry in entries {
            guard let sealed = entry.sealedCodes, !sealed.isEmpty,
                  let json = try? SyncCrypto.openCodes(sealed, spaceId: entry.spaceId, uid: session.uid,
                                                       privateKey: session.privateKey),
                  let batch = try? JSONDecoder().decode(CodeBatch.self, from: json)
            else { continue }
            shared.append(MobileSharedCodes(spaceId: entry.spaceId, ownerName: entry.ownerName, batch: batch))
        }
        vault.update { $0.shared = shared }
    }

    // MARK: Push

    /// One push at a time: a push asked for while one runs waits for it, then sends what's still
    /// waiting (never the same item twice at once).
    private func push() async throws {
        while let running = pushing { _ = try? await running.value }
        // Cleared inside the task, before anyone waiting on it resumes, so they never see a
        // finished push as still running.
        let task = Task {
            defer { pushing = nil }
            try await pushOnce()
        }
        pushing = task
        // The caller giving up (a time limit) stops its own upload; one it waited for is left alone.
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private func pushOnce() async throws {
        for delete in store.state.deletes {
            guard itemKey(delete.spaceId) != nil else { continue }
            let updatedAt = max(Date.now.syncMillis, delete.at)
            do {
                if case .conflict(let current) = try await api.deleteItem(spaceId: delete.spaceId, itemId: delete.id,
                                                                          updatedAt: updatedAt),
                   let key = itemKey(delete.spaceId) {
                    apply(current, spaceId: delete.spaceId, itemKey: key)
                }
            } catch let error as SyncAPIError where error.isPermanentForItem || error.status == 404 {
                Log.sync.notice("Delete of \(delete.id, privacy: .public) refused: \(error.code ?? "", privacy: .public)")
            }
            store.update { $0.deletes.removeAll { $0.id == delete.id } }
        }

        for folder in store.state.folders where folder.needsPush == true {
            guard let key = itemKey(folder.spaceId) else { continue }
            try await push(folder, itemKey: key)
        }

        for clip in store.state.clips where clip.needsPush {
            guard let key = itemKey(clip.spaceId) else { continue }
            do {
                try await push(clip, itemKey: key)
            } catch let error as SyncAPIError where error.isPermanentForItem {
                store.update { state in
                    guard let index = state.clips.firstIndex(where: { $0.id == clip.id }) else { return }
                    state.clips[index].needsPush = false
                    state.clips[index].pushError = error.localizedDescription
                }
            }
        }

        try await pushVault()
    }

    /// Seals a payload as written at `updatedAt` and puts it (PROTOCOL.md → Items).
    private func put(_ payload: SyncPayload, id: String, spaceId: String, itemKey: Data, sortAt: Int64,
                     updatedAt: Int64, blobIds: [String] = []) async throws -> WriteOutcome {
        let plaintext = try payload.withRev(updatedAt).canonicalJSON()
        guard plaintext.count + SyncCrypto.sealOverhead <= SyncConfig.maxItemCiphertext else {
            throw SyncAPIError.server(status: 413, code: "too_large", message: "This item is too large to sync.", retryAfter: nil)
        }
        let category = payload.category.rawValue
        let ciphertext = try SyncCrypto.seal(plaintext, key: itemKey,
                                             aad: SyncCrypto.AAD.item(spaceId: spaceId, itemId: id, category: category))
        var blobs = blobIds
        if case .clip(let clip) = payload { blobs = clip.blobIds }
        if case .origin(let origin) = payload { blobs = origin.blobIds }
        return try await api.putItem(spaceId: spaceId, itemId: id,
                                     ItemUpload(category: category, sortAt: sortAt, updatedAt: updatedAt,
                                                ciphertext: ciphertext, blobIds: blobs))
    }

    /// A folder renamed here. A conflict, or a refusal for good (someone else's, in a group): it
    /// takes the server's version.
    private func push(_ folder: MobileFolder, itemKey: Data) async throws {
        let updatedAt = max(Date.now.syncMillis, folder.updatedAt + 1)
        var accepted = false
        var current: RemoteItem?
        do {
            switch try await put(.folder(folder.payload), id: folder.id, spaceId: folder.spaceId, itemKey: itemKey,
                                 sortAt: folder.payload.createdAt, updatedAt: updatedAt) {
            case .saved: accepted = true
            case .conflict(let item): current = item
            }
        } catch let error as SyncAPIError where error.isPermanentForItem {
            Log.sync.notice("Folder \(folder.id, privacy: .public) refused: \(error.code ?? "", privacy: .public)")
        }
        store.update { state in
            guard let index = state.folders.firstIndex(where: { $0.id == folder.id }) else { return }
            let changedMeanwhile = state.folders[index].payload != folder.payload
            state.folders[index].needsPush = changedMeanwhile ? true : nil
            state.folders[index].updatedAt = accepted ? updatedAt : 0
        }
        if let current { apply(current, spaceId: folder.spaceId, itemKey: itemKey) }
    }

    // MARK: Push: secrets, authenticators, origins

    /// What was deleted, then authenticators added here (their space first), then every changed
    /// secret, authenticator and origin.
    private func pushVault() async throws {
        guard let vault else { return }
        for delete in vault.state.deletes {
            do {
                if delete.wholeSpace == true {
                    try await api.deleteAuthenticator(id: delete.spaceId)
                } else if let key = itemKey(delete.spaceId),
                          case .conflict(let current) = try await api.deleteItem(spaceId: delete.spaceId, itemId: delete.id,
                                                                                 updatedAt: max(Date.now.syncMillis, delete.at)) {
                    apply(current, spaceId: delete.spaceId, itemKey: key)
                }
            } catch let error as SyncAPIError where error.isPermanentForItem || error.status == 404 {
                Log.sync.notice("Delete of \(delete.id, privacy: .public) refused: \(error.code ?? "", privacy: .public)")
            }
            vault.update { $0.deletes.removeAll { $0.id == delete.id } }
        }
        for otp in vault.state.otps where otp.spaceId == MobileOTP.newSpace {
            let spaceId = try await createAuthenticatorSpace()
            vault.update { state in
                if let index = state.otps.firstIndex(where: { $0.id == otp.id }) { state.otps[index].spaceId = spaceId }
            }
        }
        try await pushChanged(\.otps)
        try await pushChanged(\.secrets)
        try await pushChanged(\.origins)
    }

    private func pushChanged<Item: VaultItem>(_ list: WritableKeyPath<VaultState, [Item]>) async throws {
        guard let vault else { return }
        for item in vault.state[keyPath: list] where item.record.needsPush {
            guard let key = itemKey(item.spaceId) else { continue }
            let updatedAt = max(Date.now.syncMillis, item.record.updatedAt + 1)
            do {
                switch try await put(item.syncPayload, id: item.id, spaceId: item.spaceId, itemKey: key, sortAt: item.sortAt,
                                     updatedAt: updatedAt) {
                case .saved:
                    vault.update { $0.pushed(item, in: list, updatedAt: updatedAt, author: session.uid) }
                case .conflict(let current):
                    vault.update { $0.yield(item.id, in: list) }
                    apply(current, spaceId: item.spaceId, itemKey: key)
                }
            } catch let error as SyncAPIError where error.isPermanentForItem {
                vault.update { $0.yield(item.id, in: list, reason: error.localizedDescription) }
            }
        }
    }

    /// An authenticator added here gets its own space, like on the Mac (PROTOCOL.md → Authenticators).
    private func createAuthenticatorSpace() async throws -> String {
        let id = SyncCrypto.newID()
        let key = SyncCrypto.randomBytes(32)
        let wrapped = try SyncCrypto.wrapSpaceKey(key, spaceId: id, memberUid: session.uid,
                                                 memberPublicKey: try SyncCrypto.publicKey(of: session.privateKey))
        _ = try await api.createAuthenticator(id: id, wrappedKey: wrapped)
        adopt(key, for: id)
        return id
    }

    private func push(_ clip: MobileClip, itemKey: Data) async throws {
        var payload = clip.payload
        var uploaded: [String: String] = [:]   // local name → blob id
        // Upload the image, thumbnail and files first (PROTOCOL.md → Images, Files).
        if let image = clip.localImage, let thumb = clip.localThumb {
            let imageId = try await upload(SharedContainer.blobsDirectory.appending(path: image), spaceId: clip.spaceId, itemKey: itemKey)
            let thumbId = try await upload(SharedContainer.blobsDirectory.appending(path: thumb), spaceId: clip.spaceId, itemKey: itemKey)
            payload.imageBlob = imageId
            payload.thumbBlob = thumbId
            uploaded[image] = imageId
            uploaded[thumb] = thumbId
        }
        if let files = clip.localFiles, !files.isEmpty {
            var blobs: [FileBlob] = []
            for file in files.prefix(SyncConfig.maxFilesPerItem) {
                let url = SharedContainer.filesDirectory.appending(path: file.path)
                let id = try await upload(url, spaceId: clip.spaceId, itemKey: itemKey)
                blobs.append(FileBlob(name: file.name, blob: id, size: file.size))
            }
            payload.fileBlobs = blobs
        }

        let updatedAt = max(Date.now.syncMillis, clip.updatedAt + 1)
        let fingerprint = try SyncPayload.clip(payload).fingerprint()
        // Other devices say where it was copied ("… copied on Roham's iPhone"); not part of the fingerprint.
        var sent = payload
        sent.fromDevice = deviceName
        let outcome = try await put(.clip(sent), id: clip.id, spaceId: clip.spaceId, itemKey: itemKey,
                                    sortAt: payload.lastCopiedAt, updatedAt: updatedAt)
        // A copy sent to a contact, or an unsaved one in a group, lives there now; this device
        // shows a group's Saved only.
        let staysHere = clip.spaceId == session.personalSpaceId || (isGroupSpace(clip.spaceId) && payload.isPinned)
        if !staysHere {
            store.update { $0.remove(clip.id) }
            return
        }
        switch outcome {
        case .saved(_, let trimmed):
            // Uploaded files keep their bytes here, renamed to their blob ids.
            for (local, blob) in uploaded {
                let fm = FileManager.default
                let from = SharedContainer.blobsDirectory.appending(path: local)
                let to = SharedContainer.blobsDirectory.appending(path: blob)
                try? fm.removeItem(at: to)
                try? fm.moveItem(at: from, to: to)
            }
            store.update { state in
                guard let index = state.clips.firstIndex(where: { $0.id == clip.id }) else { return }
                var current = state.clips[index]
                // Changed again while pushing: keep the change, push it next time.
                let changedMeanwhile = current.payload != clip.payload
                current.payload.imageBlob = payload.imageBlob
                current.payload.thumbBlob = payload.thumbBlob
                current.payload.fileBlobs = payload.fileBlobs
                current.localImage = nil
                current.localThumb = nil
                current.localFiles = nil
                current.updatedAt = updatedAt
                current.fingerprint = fingerprint
                current.needsPush = changedMeanwhile
                current.pushError = nil
                current.authorUid = session.uid
                state.clips[index] = current
                for id in trimmed where id != clip.id {
                    if let i = state.clips.firstIndex(where: { $0.id == id }) { state.clips[i].trimmed = true }
                }
            }
        case .conflict(let current):
            store.update { state in
                if let index = state.clips.firstIndex(where: { $0.id == clip.id }) { state.clips[index].needsPush = false }
            }
            apply(current, spaceId: clip.spaceId, itemKey: itemKey)
        }
    }

    /// Seals a file and uploads it as a new blob; returns its id.
    private func upload(_ url: URL, spaceId: String, itemKey: Data) async throws -> String {
        let id = SyncCrypto.newID()
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let sealed = try SyncCrypto.seal(data, key: itemKey, aad: SyncCrypto.AAD.blob(spaceId: spaceId, blobId: id))
        guard sealed.count <= SyncConfig.maxBlobCiphertext else {
            throw SyncAPIError.server(status: 413, code: "too_large", message: "A file is larger than 100 MB.", retryAfter: nil)
        }
        let ticket = try await api.registerBlob(spaceId: spaceId, blobId: id, size: sealed.count)
        try await api.uploadBlob(ticket, data: sealed)
        return id
    }

    // MARK: Blobs

    /// Thumbnails of the newest image clips that don't have one here yet, a few at a time.
    func fetchThumbnails() async {
        let missing = store.state.clips
            .filter { $0.kind == .image && $0.payload.thumbBlob != nil && $0.thumbnailFile == nil && itemKey($0.spaceId) != nil }
            .sorted { $0.payload.lastCopiedAt > $1.payload.lastCopiedAt }
            .prefix(Self.thumbnailsPerSync)
            .compactMap { clip in clip.payload.thumbBlob.map { (blob: $0, spaceId: clip.spaceId) } }
        report { $0.beginPreviews(total: missing.count) }
        guard !missing.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            var queue = missing.makeIterator()
            func next() {
                guard let thumb = queue.next() else { return }
                group.addTask { _ = try? await self.downloadBlob(thumb.blob, spaceId: thumb.spaceId) }
            }
            for _ in 0..<Self.parallelDownloads { next() }
            for await _ in group {
                report { $0.previewDone() }
                next()
            }
        }
        store.reload()
    }

    /// A blob's plaintext, cached in `blobsDirectory` under its id.
    func downloadBlob(_ blobId: String, spaceId: String) async throws -> URL {
        let url = SharedContainer.blobsDirectory.appending(path: blobId)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        if itemKey(spaceId) == nil, let space = try await api.spaces().first(where: { $0.id == spaceId }) {
            _ = try spaceKey(for: space)
        }
        guard let key = itemKey(spaceId) else { throw SyncCryptoError.badKey }
        let sealed = try await api.downloadBlob(spaceId: spaceId, blobId: blobId)
        let plain = try SyncCrypto.open(sealed, key: key, aad: SyncCrypto.AAD.blob(spaceId: spaceId, blobId: blobId))
        try plain.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return url
    }

    /// Signs out on the server; the caller wipes local state.
    func signOut() async {
        try? await api.logout()
    }
}
