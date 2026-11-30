import Foundation

/// The iPhone's notification switches (Settings → Notifications), kept where the notification
/// extension reads them too. The server is told which sources are off, so it doesn't send them.
nonisolated struct NotificationPrefs: Equatable, Sendable {
    var off: Set<NotificationSource> = []

    static let key = "notificationSourcesOff"
    /// Before sources there was one switch for all of it.
    static let legacyKey = "notifiesCopies"

    func notifies(_ source: NotificationSource) -> Bool { !off.contains(source) }

    /// Nothing at all: the device needn't be registered for pushes.
    var anyOn: Bool { NotificationSource.phone.contains(where: notifies) }

    /// What the server is asked to leave out (`PUT /v1/push-token` → `off`).
    var pushOff: [String] { NotificationSource.phone.filter { off.contains($0) }.compactMap(\.pushName) }

    static func load(_ defaults: UserDefaults = SharedContainer.defaults) -> NotificationPrefs {
        if let names = defaults.stringArray(forKey: key) {
            return NotificationPrefs(off: Set(names.compactMap(NotificationSource.init(rawValue:))))
        }
        if defaults.object(forKey: legacyKey) as? Bool == false { return NotificationPrefs(off: Set(NotificationSource.phone)) }
        return NotificationPrefs()
    }

    func save(_ defaults: UserDefaults = SharedContainer.defaults) {
        defaults.set(off.map(\.rawValue).sorted(), forKey: Self.key)
        defaults.removeObject(forKey: Self.legacyKey)
    }
}

/// How a push about a copy shows on this iPhone (PROTOCOL.md → Push). The extension opens the item
/// on the device for its text; the app decides what shows while it's in front.
nonisolated enum PushNotice {
    /// Items a sync brought while the app was in front (`NotificationLedger`): seen, so a push
    /// about one says nothing new.
    static let seenKey = "notificationSeen"

    /// Whose copy it is: your other device's, a contact's or a group member's. The space as this
    /// device knows it, else the server's category.
    static func source(of push: CopyPush, me: String?, space: MobileSpace?, category: String) -> NotificationSource {
        if push.authorUid == nil || push.authorUid == me { return .devices }
        if let space { return space.isContact ? .contacts : .groups }
        return NotificationSource(category: category) ?? .groups
    }

    /// The text for a clip opened on the device.
    static func text(for clip: ClipPayload, push: CopyPush, source: NotificationSource, space: MobileSpace?) -> NotificationText {
        let phrase = CopyPreview.phrase(of: clip)
        let person = push.name ?? "Someone"
        switch source {
        case .devices: return .copied(phrase, device: push.device)
        case .contacts: return .contact(person, phrase: phrase)
        case .groups, .messages, .email: return .group(space?.name ?? "", member: person, phrase: phrase)
        }
    }

    /// Delivered while the app is away: quiet (no sound, no banner) when the item was seen already,
    /// or its source is off on a server that doesn't know about switches yet.
    static func isQuiet(source: NotificationSource, itemId: String, prefs: NotificationPrefs, seen: NotificationLedger) -> Bool {
        !prefs.notifies(source) || seen.contains(itemId)
    }

    /// With the app in front: nothing for your own copies (Copies shows them as they arrive), for
    /// summaries (the app is syncing anyway), for what was seen already, or for a source that's off.
    static func showsInFront(source: NotificationSource?, itemId: String?, prefs: NotificationPrefs,
                             seen: NotificationLedger) -> Bool {
        guard let source, source != .devices, let itemId else { return false }
        return !isQuiet(source: source, itemId: itemId, prefs: prefs, seen: seen)
    }
}

extension PushNotice {
    /// For the extension: whose the push is, and its text once opened with this device's session
    /// (nil when it can't be: signed out, no ciphertext, a key that doesn't match its pin).
    @MainActor static func open(_ push: CopyPush, category: String) async -> (source: NotificationSource, text: NotificationText?) {
        let session = SessionKeychain.load().flatMap { $0.expired ? nil : $0 }
        let store = MobileStore()
        let space = store.state.space(push.spaceId)
        let source = source(of: push, me: session?.uid, space: space, category: category)
        guard let session else { return (source, nil) }
        let sync = MobileSync(session: session, store: store, vault: nil, saveSession: { _ in })
        guard let clip = try? await sync.open(push) else { return (source, nil) }
        return (source, text(for: clip, push: push, source: source, space: store.state.space(push.spaceId)))
    }
}
