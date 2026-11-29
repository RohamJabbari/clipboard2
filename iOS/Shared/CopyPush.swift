import Foundation

/// A push about a new copy (PROTOCOL.md → Push). The server can't read items, so the alert it sends
/// only names the device or person; the item's ciphertext rides along in `c2.x` when it fits, and
/// the notification service extension opens it here to show a preview and store the clip.
nonisolated struct CopyPush: Equatable, Sendable {
    var spaceId: String
    var itemId: String
    var category: String
    var updatedAt: Int64
    var authorUid: String?
    /// The writing session's device name.
    var device: String?
    /// The writer's username (in groups and contacts).
    var name: String?
    var ciphertext: Data?

    init?(userInfo: [AnyHashable: Any]) {
        guard let c2 = userInfo["c2"] as? [String: Any], let spaceId = c2["s"] as? String, let itemId = c2["i"] as? String,
              let category = c2["c"] as? String else { return nil }
        self.spaceId = spaceId
        self.itemId = itemId
        self.category = category
        updatedAt = (c2["u"] as? NSNumber)?.int64Value ?? 0
        authorUid = c2["a"] as? String
        device = c2["d"] as? String
        name = c2["n"] as? String
        ciphertext = (c2["x"] as? String).flatMap { Data(base64Encoded: $0) }
    }

    /// The server's item, as a pull would bring it (seq 0: the next pull brings the real one).
    var remoteItem: RemoteItem? {
        ciphertext.map { RemoteItem(id: itemId, category: category, seq: 0, sortAt: 0, updatedAt: updatedAt, deleted: nil,
                                    ciphertext: $0, blobIds: [], authorUid: authorUid) }
    }
}

nonisolated enum CopyAlert {
    /// What the notification says once the clip is open: "“Meeting at 3” copied on Roham's Mac", or
    /// for someone else's copy, their name and the space ("sam shared “Meeting at 3”").
    static func body(for clip: ClipPayload, push: CopyPush, me: String, space: MobileSpace?) -> (title: String, body: String) {
        let phrase = CopyPreview.phrase(of: clip)
        if push.authorUid == nil || push.authorUid == me {
            return ("", CopyPreview.copiedOn(phrase, device: push.device))
        }
        let person = push.name ?? "Someone"
        if space?.isContact == true { return (person, "sent you \(phrase)") }
        return (space?.name ?? "", "\(person) shared \(phrase)")
    }
}

extension MobileSync {
    /// Opens the clip a push carries (fetching the space for its key), and stores it if it's
    /// personal. See `open(_:in:)`.
    func open(_ push: CopyPush) async throws -> ClipPayload? {
        guard push.remoteItem != nil, session.spaceKeyPins[push.spaceId] != nil else { return nil }
        guard let space = try await api.spaces().first(where: { $0.id == push.spaceId }) else { return nil }
        return try open(push, in: space)
    }

    /// Only with the space key this device pinned for the space (one that doesn't match its pin,
    /// or a space never synced here, is refused). A clip in the personal space is stored too, so
    /// it's there before the app next syncs; the cursor stays, so that sync applies it again.
    func open(_ push: CopyPush, in space: RemoteSpace) throws -> ClipPayload? {
        guard let remote = push.remoteItem, let ciphertext = remote.ciphertext, space.id == push.spaceId,
              session.spaceKeyPins[push.spaceId] != nil, let category = SyncCategory(rawValue: push.category) else { return nil }
        let itemKey = SyncCrypto.itemKey(spaceKey: try spaceKey(for: space))
        let plaintext = try SyncCrypto.open(ciphertext, key: itemKey,
                                            aad: SyncCrypto.AAD.item(spaceId: push.spaceId, itemId: push.itemId, category: category.rawValue))
        guard case .clip(let clip) = try SyncPayload.decode(plaintext), clip.rev == nil || clip.rev == push.updatedAt else { return nil }
        if push.spaceId == session.personalSpaceId { apply(remote, spaceId: push.spaceId, itemKey: itemKey) }
        return clip
    }
}

extension CopyAlert {
    /// The notification text for a push, opened with this device's session; nil when it can't be
    /// (signed out, no ciphertext, a key that doesn't match its pin).
    @MainActor static func open(_ push: CopyPush) async -> (title: String, body: String)? {
        guard let session = SessionKeychain.load(), !session.expired else { return nil }
        let store = MobileStore()
        let sync = MobileSync(session: session, store: store, vault: nil, saveSession: { _ in })
        guard let clip = try? await sync.open(push) else { return nil }
        return body(for: clip, push: push, me: session.uid, space: store.state.space(push.spaceId))
    }
}
