import Foundation
import Observation

// The iOS item store (docs/features/ios.md → Storage): one JSON file in the App Group container,
// shared by the app and the share extension through file coordination. Clips and folders only;
// secret and authenticator payloads live in the Keychain (MobileVault).

/// A file of a clip that isn't uploaded yet, inside `SharedContainer.filesDirectory`.
nonisolated struct LocalFile: Codable, Equatable, Sendable {
    var name: String
    /// Relative to `SharedContainer.filesDirectory`.
    var path: String
    var size: Int
}

nonisolated struct MobileClip: Codable, Identifiable, Equatable, Sendable {
    /// Lowercase UUID, also the server item id.
    var id: String
    var spaceId: String
    var payload: ClipPayload
    /// The server's `updatedAt` of the version we have, or the time of a local change.
    var updatedAt: Int64
    /// Fingerprint of the payload last sent or received; nil: never synced.
    var fingerprint: String?
    var needsPush = false
    var authorUid: String?
    /// The server trimmed it from history (personal space): kept here, no longer synced.
    var trimmed = false
    /// Why the last push was refused for good (too large, quota); cleared by the next change.
    var pushError: String?
    /// Not uploaded yet: the image and thumbnail (names in `blobsDirectory`) and files.
    var localImage: String?
    var localThumb: String?
    var localFiles: [LocalFile]?

    var kind: ClipKind { ClipKind(rawValue: payload.kind) ?? .text }
    var isSaved: Bool { payload.isPinned }
    /// In Copies: history, and saved clips copied again since they were saved (on any device), so
    /// copying something that's also in Saved still shows up at the top of Copies.
    var isInCopies: Bool { !isSaved || payload.pinnedAt.map { $0 < payload.lastCopiedAt } ?? false }
    var lastCopiedAt: Date { Date(syncMillis: payload.lastCopiedAt) }
    var title: String {
        if let label = payload.label, !label.isEmpty { return label }
        let preview = payload.preview ?? TextPreview.make(payload.text ?? "")
        return preview.isEmpty ? kind.displayName : preview
    }

    /// The thumbnail file, downloaded or local.
    var thumbnailFile: URL? {
        let name = payload.thumbBlob ?? localThumb
        guard let name else { return nil }
        let url = SharedContainer.blobsDirectory.appending(path: name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
}

nonisolated struct MobileFolder: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var spaceId: String
    var payload: FolderPayload
    var updatedAt: Int64
    /// Renamed or deleted here and not pushed yet (nil: in step).
    var needsPush: Bool?

    var name: String { payload.name.isEmpty ? "Folder" : payload.name }
}

nonisolated struct PendingDelete: Codable, Equatable, Sendable {
    var id: String
    var spaceId: String
    var at: Int64
    /// An authenticator: its whole space goes (PROTOCOL.md → Authenticators), not just the item.
    var wholeSpace: Bool?
}

nonisolated struct MobileState: Codable, Equatable, Sendable {
    var clips: [MobileClip] = []
    var folders: [MobileFolder] = []
    /// Space id → `since` cursor.
    var cursors: [String: Int64] = [:]
    var deletes: [PendingDelete] = []
    var lastSync: Date?
    /// Groups and contacts, for Save and Send to (names decrypted by sync).
    var spaces: [MobileSpace] = []
    /// What sync keeps here; when it grows (groups' saved items and secrets, origins), the spaces
    /// are walked once more from the start so items skipped before arrive.
    var contentVersion = 0

    init() {}

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        clips = try c.decodeIfPresent([MobileClip].self, forKey: .clips) ?? []
        folders = try c.decodeIfPresent([MobileFolder].self, forKey: .folders) ?? []
        cursors = try c.decodeIfPresent([String: Int64].self, forKey: .cursors) ?? [:]
        deletes = try c.decodeIfPresent([PendingDelete].self, forKey: .deletes) ?? []
        lastSync = try c.decodeIfPresent(Date.self, forKey: .lastSync)
        spaces = try c.decodeIfPresent([MobileSpace].self, forKey: .spaces) ?? []
        contentVersion = try c.decodeIfPresent(Int.self, forKey: .contentVersion) ?? 0
    }

    /// Saved folders of one space.
    func folders(inSpace spaceId: String) -> [MobileFolder] { folders.filter { $0.spaceId == spaceId } }

    func space(_ id: String) -> MobileSpace? { spaces.first { $0.id == id } }

    func clip(_ id: String) -> MobileClip? { clips.first { $0.id == id } }

    mutating func upsert(_ clip: MobileClip) {
        if let index = clips.firstIndex(where: { $0.id == clip.id }) { clips[index] = clip } else { clips.append(clip) }
    }

    mutating func upsert(_ folder: MobileFolder) {
        if let index = folders.firstIndex(where: { $0.id == folder.id }) { folders[index] = folder } else { folders.append(folder) }
    }

    /// Removes an item locally, and its files.
    mutating func remove(_ id: String) {
        if let clip = clip(id) { MobileStore.deleteFiles(of: clip) }
        clips.removeAll { $0.id == id }
        folders.removeAll { $0.id == id }
    }

    /// Everything of one space (sign-out, or a space that went away).
    mutating func removeSpace(_ spaceId: String) {
        spaces.removeAll { $0.id == spaceId }
        for clip in clips where clip.spaceId == spaceId { MobileStore.deleteFiles(of: clip) }
        clips.removeAll { $0.spaceId == spaceId }
        folders.removeAll { $0.spaceId == spaceId }
        deletes.removeAll { $0.spaceId == spaceId }
        cursors[spaceId] = nil
    }

    /// Where clips made while signed out wait; they move into the personal space at sign-in.
    static let localSpaceId = "local"

    /// Local history beyond this is dropped, oldest first (saved clips are kept).
    static let localHistoryLimit = 1000

    mutating func trimHistory() {
        let history = clips.filter { !$0.isSaved && !$0.needsPush }.sorted { $0.payload.lastCopiedAt > $1.payload.lastCopiedAt }
        guard history.count > Self.localHistoryLimit else { return }
        for clip in history.dropFirst(Self.localHistoryLimit) { remove(clip.id) }
    }
}

/// Reads and writes `MobileState` with `NSFileCoordinator`, so the app and the share extension
/// never overwrite each other's changes.
@Observable
final class MobileStore {
    private(set) var state = MobileState()
    let url: URL

    init(url: URL = SharedContainer.storeURL) {
        self.url = url
        reload()
    }

    /// Picks up changes another process (the share extension) made.
    func reload() {
        state = Self.read(url) ?? MobileState()
    }

    /// Read-modify-write under a coordinated write: `change` sees the latest state on disk.
    @discardableResult
    func update<T>(_ change: (inout MobileState) -> T) -> T {
        var result: T?
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forMerging, error: &coordinationError) { url in
            var current = Self.read(url) ?? MobileState()
            result = change(&current)
            Self.write(current, to: url)
            state = current
        }
        if let result { return result }
        // Coordination failed (should not happen): apply to what we have and write directly.
        var current = state
        let value = change(&current)
        Self.write(current, to: url)
        state = current
        return value
    }

    private static func read(_ url: URL) -> MobileState? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(MobileState.self, from: data)
    }

    private static func write(_ state: MobileState, to url: URL) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    nonisolated static func deleteFiles(of clip: MobileClip) {
        let fm = FileManager.default
        for name in [clip.localImage, clip.localThumb, clip.payload.imageBlob, clip.payload.thumbBlob].compactMap({ $0 }) {
            try? fm.removeItem(at: SharedContainer.blobsDirectory.appending(path: name))
        }
        try? fm.removeItem(at: SharedContainer.filesDirectory.appending(path: clip.id, directoryHint: .isDirectory))
    }
}

// MARK: - Secrets and authenticators

/// How a vault item stands with the server. Optional on the items, so vaults written by earlier
/// builds still decode (as synced, version 0).
nonisolated struct SyncRecord: Codable, Equatable, Sendable {
    /// The server's `updatedAt` of the version here, or the time of a local change.
    var updatedAt: Int64 = 0
    /// Changed here and not pushed yet.
    var needsPush = false
    /// On the server already: deleting it needs a tombstone.
    var synced = true
    var authorUid: String?
    /// Why the last push was refused for good; reported once, then cleared.
    var pushError: String?
}

/// A secret, authenticator or origin kept in the vault and synced (last write wins).
nonisolated protocol VaultItem: Identifiable, Equatable, Sendable where ID == String {
    var id: String { get }
    var spaceId: String { get set }
    var syncRecord: SyncRecord? { get set }
    /// The plaintext pushed for it.
    var syncPayload: SyncPayload { get }
    /// `sortAt` on the server: when it was made.
    var sortAt: Int64 { get }
}

nonisolated extension VaultItem {
    var record: SyncRecord {
        get { syncRecord ?? SyncRecord() }
        set { syncRecord = newValue }
    }
}

nonisolated struct MobileSecret: VaultItem, Codable {
    var id: String
    var spaceId: String
    var payload: SecretPayload
    var syncRecord: SyncRecord?

    var syncPayload: SyncPayload { .secret(payload) }
    var sortAt: Int64 { payload.createdAt }
    /// A login: a password for an account (it has a username); else a plain secret.
    var isLogin: Bool { payload.username != nil }
}

nonisolated struct MobileOTP: VaultItem, Codable {
    var id: String
    var spaceId: String
    var payload: OTPPayload
    var syncRecord: SyncRecord?

    var syncPayload: SyncPayload { .otp(payload) }
    var sortAt: Int64 { payload.createdAt }
    /// Added here and its authenticator space isn't on the server yet (the next push makes it).
    static let newSpace = "new"
}

/// A site in Auth edited by hand (the Mac's origins): here for its notes.
nonisolated struct MobileOrigin: VaultItem, Codable {
    var id: String
    var spaceId: String
    var payload: OriginPayload
    var syncRecord: SyncRecord?

    var syncPayload: SyncPayload { .origin(payload) }
    var sortAt: Int64 { payload.createdAt }
}

/// A code batch someone shared with you (PROTOCOL.md → Authenticators).
nonisolated struct MobileSharedCodes: Codable, Identifiable, Equatable, Sendable {
    var spaceId: String
    var ownerName: String
    var batch: CodeBatch
    var id: String { spaceId }
}

nonisolated struct VaultState: Codable, Equatable, Sendable {
    var secrets: [MobileSecret] = []
    var otps: [MobileOTP] = []
    var shared: [MobileSharedCodes] = []
    var origins: [MobileOrigin] = []
    /// Secrets, authenticators and origins deleted here, for the next push.
    var deletes: [PendingDelete] = []

    init() {}

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        secrets = try c.decodeIfPresent([MobileSecret].self, forKey: .secrets) ?? []
        otps = try c.decodeIfPresent([MobileOTP].self, forKey: .otps) ?? []
        shared = try c.decodeIfPresent([MobileSharedCodes].self, forKey: .shared) ?? []
        origins = try c.decodeIfPresent([MobileOrigin].self, forKey: .origins) ?? []
        deletes = try c.decodeIfPresent([PendingDelete].self, forKey: .deletes) ?? []
    }

    /// Anything waiting to be pushed.
    var hasChanges: Bool {
        !deletes.isEmpty || secrets.contains { $0.record.needsPush } || otps.contains { $0.record.needsPush }
            || origins.contains { $0.record.needsPush }
    }
}

/// Passwords, secrets and authenticator seeds, in this app's own Keychain (not shared with the
/// share extension, which never needs them).
@Observable
final class MobileVault {
    private(set) var state: VaultState
    private let keychain: KeychainJSON<VaultState>?

    init(keychain: KeychainJSON<VaultState>? = KeychainJSON(service: "at.softmaze.Clippy.ios.vault", account: "vault", shared: false)) {
        self.keychain = keychain
        state = keychain?.read() ?? VaultState()
    }

    @discardableResult
    func update<T>(_ change: (inout VaultState) -> T) -> T {
        var copy = state
        let result = change(&copy)
        guard copy != state else { return result }
        state = copy
        keychain?.write(copy)
        return result
    }

    func clear() {
        state = VaultState()
        keychain?.delete()
    }
}
