import Foundation

// Notifications (docs/features/notifications-contacts.md): everything is found by comparing what
// each sync brings with what was known before. This file is the pure part: snapshots, the diff
// that turns two of them into events, and the rules that decide how an event is delivered.

/// The switches in Settings → General → Notifications. Most are a `NotificationSource` shared
/// with iOS; group members and authenticators are the Mac's own.
nonisolated enum NotificationKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case otherDevices, groupActivity, groupMembers, contacts, messages, email, authenticators
    var id: String { rawValue }

    /// The shared source: its category and thread, and its title in Settings.
    var source: NotificationSource? {
        switch self {
        case .otherDevices: .devices
        case .groupActivity, .groupMembers: .groups
        case .contacts: .contacts
        case .messages: .messages
        case .email: .email
        case .authenticators: nil
        }
    }

    /// Needs a Clipboard2 Sync account (codes are found on this Mac).
    var needsSync: Bool { self != .messages && self != .email }

    var title: String {
        switch self {
        case .groupMembers: "Group members"
        case .authenticators: "Authenticators"
        default: source?.title ?? rawValue
        }
    }

    var summary: String {
        switch self {
        case .groupMembers: "People joining or leaving your groups, and changes to what you can do in them."
        case .authenticators: "Authenticators shared with you or handed over to you."
        default: source?.summary ?? ""
        }
    }
}

/// Where clicking a notification takes you (always the quick panel).
nonisolated enum NotificationTarget: Codable, Equatable, Hashable, Sendable {
    /// A group's list.
    case group(String)
    /// A group item, selected: in Copies, or in Saved for secrets and snippets.
    case groupItem(spaceId: String, entryID: String, saved: Bool)
    /// Contacts → People, with this request (if any) on top and selected.
    case people(requestSpaceId: String?)
    /// Contacts → Inbox, with this entry (if any) selected.
    case inbox(entryID: String?)
    /// Auth, with this authenticator selected.
    case authenticator(spaceId: String)
    /// Auth, with this email code selected (phase 4).
    case emailCode(id: String)
    /// Copies, with this entry selected (a copy from your other devices).
    case copy(entryID: String)
    /// The prompt for an Origin sign-in on another device (not the panel).
    case originRequest
    /// The window to let a new device in (not the panel).
    case deviceRequest
    /// Settings → Sync, where recoveries are answered (not the panel).
    case syncSettings

    /// The panel entry it selects, if any.
    var entryID: String? {
        switch self {
        case .groupItem(_, let entryID, _), .copy(let entryID): entryID
        case .inbox(let entryID): entryID
        case .group, .people, .authenticator, .emailCode, .originRequest, .deviceRequest, .syncSettings: nil
        }
    }

    /// Round trip through a notification's `userInfo`.
    var encoded: String {
        (try? JSONEncoder().encode(self)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }

    init?(encoded: String) {
        guard let value = try? JSONDecoder().decode(NotificationTarget.self, from: Data(encoded.utf8)) else { return nil }
        self = value
    }
}

/// Where new items arrived, for "the panel is already showing it".
nonisolated enum ArrivalPlace: Equatable, Hashable, Sendable {
    case group(String)
    case inbox
    case copies
}

/// One notification, before it's posted.
nonisolated struct AppNotification: Equatable, Sendable {
    var kind: NotificationKind
    var title: String
    var body: String
    var target: NotificationTarget?
    /// The group it's about (for per-group mute).
    var groupId: String? = nil
    /// New items there: no notification while the panel shows that place.
    var arrivalIn: ArrivalPlace? = nil
    /// The bubble shown instead when notifications are off or not allowed. Contacts only, as before.
    var hudText: String? = nil
    var hudSymbol = "tray.and.arrow.down.fill"
    /// The items it's about (panel entry ids, or a code's id): told once (`NotificationLedger`).
    var itemIDs: [String] = []
    var urgency: NotificationUrgency = .active
    /// Offers Copy: one clip or one code.
    var copyable = false
    /// Its own thread instead of its source's (security alerts).
    var threadID: String? = nil

    init(kind: NotificationKind, text: NotificationText, target: NotificationTarget?, groupId: String? = nil,
         arrivalIn: ArrivalPlace? = nil, hudText: String? = nil, hudSymbol: String = "tray.and.arrow.down.fill",
         itemIDs: [String] = [], urgency: NotificationUrgency = .active, copyable: Bool = false, threadID: String? = nil) {
        self.kind = kind
        title = text.title
        body = text.body
        self.target = target
        self.groupId = groupId
        self.arrivalIn = arrivalIn
        self.hudText = hudText
        self.hudSymbol = hudSymbol
        self.itemIDs = itemIDs
        self.urgency = urgency
        self.copyable = copyable
        self.threadID = threadID
    }

    init(kind: NotificationKind, title: String, body: String, target: NotificationTarget?, groupId: String? = nil,
         arrivalIn: ArrivalPlace? = nil, hudText: String? = nil, hudSymbol: String = "tray.and.arrow.down.fill",
         threadID: String? = nil) {
        self.init(kind: kind, text: NotificationText(title: title, body: body), target: target, groupId: groupId,
                  arrivalIn: arrivalIn, hudText: hudText, hudSymbol: hudSymbol, threadID: threadID)
    }

    /// Notifications of one thread are grouped by the system: one per source, and one per group.
    var thread: String {
        threadID ?? kind.source?.thread(group: groupId) ?? kind.rawValue
    }

    /// The category, which decides the buttons.
    var category: String? { kind.source?.category(copyable: copyable) }
}

/// What notifications compare between syncs. Persisted, so changes while the Mac was off are noticed.
nonisolated struct NotificationSnapshot: Codable, Equatable, Sendable {
    nonisolated struct Group: Codable, Equatable, Sendable {
        var name: String
        var isOwner: Bool
        /// uid → name; empty when the server doesn't list members.
        var members: [String: String]
        /// Your own access; nil in snapshots from before member access (read as allowed).
        var canSend: Bool? = nil
        var canSeeSecrets: Bool? = nil
    }
    nonisolated struct Contact: Codable, Equatable, Sendable {
        var name: String
        /// You made the request or the code (they accepted or used it).
        var ownedByMe: Bool
    }
    nonisolated struct SharedCodes: Codable, Equatable, Sendable {
        var ownerName: String
        /// "" until the first batch could be opened.
        var issuer: String
    }

    var groups: [String: Group] = [:]
    var contacts: [String: Contact] = [:]
    /// Authenticators shared with you, by space id.
    var shared: [String: SharedCodes] = [:]
    /// Authenticator spaces you own, with their issuer.
    var owned: [String: String] = [:]
}

/// An item someone else put in a group or a contact's space, found by a pull.
nonisolated struct NotificationArrival: Equatable, Sendable {
    nonisolated enum What: Equatable, Sendable {
        case text(String)
        case labelled(String)
        case image
        case files([String])
        case secret
        case snippet(String)
    }
    /// The panel entry id ("c-…", "k-…", "s-…").
    var entryID: String
    var spaceId: String
    var authorUid: String
    var what: What
    /// Personal space: a copy from one of your other devices, which named itself (or didn't).
    var isPersonal = false
    var fromDevice: String? = nil
    /// A clip (history or saved), which a notification can copy.
    var isClip: Bool { entryID.hasPrefix("c-") }
    /// Secrets and snippets live in a group's Saved, not its Copies.
    var isSaved: Bool { if case .secret = what { true } else if case .snippet = what { true } else { false } }
}

/// Changes this Mac made itself, so they're never announced back (other devices' are recognised
/// from who could have made them).
nonisolated struct OwnActions: Equatable, Sendable {
    /// Groups left or deleted here.
    var leftGroups: Set<String> = []
    /// "spaceId uid" of members removed here.
    var removedMembers: Set<String> = []
    /// Groups renamed here, with the new name.
    var renamedGroups: [String: String] = [:]

    static func member(_ uid: String, in spaceId: String) -> String { spaceId + " " + uid }

    /// What's still waiting for a sync to show it; the rest is done with.
    func pruned(by snapshot: NotificationSnapshot) -> OwnActions {
        var result = OwnActions()
        result.leftGroups = leftGroups.filter { snapshot.groups[$0] != nil }
        result.removedMembers = removedMembers.filter { key in
            let parts = key.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return false }
            return snapshot.groups[parts[0]]?.members[parts[1]] != nil
        }
        result.renamedGroups = renamedGroups.filter { id, name in
            snapshot.groups[id].map { $0.name != name } ?? false
        }
        return result
    }
}

nonisolated enum NotificationDiff {
    /// Every event between two syncs. Nothing about your own actions: items you wrote (on any
    /// device), changes made here (`own`), and what only you could have done elsewhere (renaming
    /// or deleting a group you own).
    static func events(from old: NotificationSnapshot, to new: NotificationSnapshot, arrivals: [NotificationArrival],
                       me: String, own: OwnActions = OwnActions()) -> [AppNotification] {
        var events: [AppNotification] = []

        // Groups gone: you were removed, or it was deleted. Leaving here, or deleting one you own
        // (only the owner can), was you.
        for (id, group) in old.groups.sorted(by: { $0.key < $1.key }) where new.groups[id] == nil {
            guard !group.isOwner, !own.leftGroups.contains(id) else { continue }
            events.append(AppNotification(kind: .groupMembers, title: group.name, body: "You're no longer in this group",
                                          target: nil, groupId: id))
        }

        for (id, group) in new.groups.sorted(by: { $0.key < $1.key }) {
            guard let before = old.groups[id] else { continue }   // joined just now: that was you
            // Only the owner can rename.
            if before.name != group.name, !group.isOwner, own.renamedGroups[id] != group.name {
                events.append(AppNotification(kind: .groupActivity, title: group.name, body: "\(before.name) was renamed",
                                              target: .group(id), groupId: id))
            }
            // Your own access, changed by the owner (only the owner can).
            if !group.isOwner {
                if let body = accessChange(before.canSend, group.canSend, on: "You can send again", off: "You can no longer send") {
                    events.append(AppNotification(kind: .groupMembers, title: group.name, body: body, target: .group(id), groupId: id))
                }
                if let body = accessChange(before.canSeeSecrets, group.canSeeSecrets,
                                           on: "You can see secrets again", off: "You can no longer see secrets") {
                    events.append(AppNotification(kind: .groupMembers, title: group.name, body: body, target: .group(id), groupId: id))
                }
            }
            // Servers that don't list members say nothing about who came or went.
            guard !before.members.isEmpty, !group.members.isEmpty else { continue }
            for (uid, name) in group.members.sorted(by: { $0.value < $1.value }) where before.members[uid] == nil && uid != me {
                events.append(AppNotification(kind: .groupMembers, title: group.name, body: "\(name) joined",
                                              target: .group(id), groupId: id))
            }
            for (uid, name) in before.members.sorted(by: { $0.value < $1.value }) where group.members[uid] == nil && uid != me {
                guard !own.removedMembers.contains(OwnActions.member(uid, in: id)) else { continue }
                events.append(AppNotification(kind: .groupMembers, title: group.name, body: "\(name) left",
                                              target: .group(id), groupId: id))
            }
        }

        // Your other devices: one notification per sync, "“Meeting at 3” copied on Roham's iPhone".
        let mine = arrivals.filter(\.isPersonal)
        if let last = mine.last {
            let devices = Set(mine.map { $0.fromDevice ?? "" })
            let text = mine.count == 1 ? NotificationText.copied(phrase(last.what), device: last.fromDevice)
                                       : NotificationText.copies(mine.count, device: devices.count == 1 ? last.fromDevice : nil)
            events.append(AppNotification(kind: .otherDevices, text: text, target: .copy(entryID: last.entryID),
                                          arrivalIn: .copies, itemIDs: mine.map(\.entryID),
                                          urgency: NotificationSource.devices.urgency(count: mine.count),
                                          copyable: mine.count == 1 && last.isClip))
        }

        // Items, batched per group and author, and per contact.
        let others = arrivals.filter { $0.authorUid != me && !$0.isPersonal }
        var groupBatches: [(key: String, items: [NotificationArrival])] = []
        var contactBatches: [(key: String, items: [NotificationArrival])] = []
        for arrival in others {
            if new.groups[arrival.spaceId] != nil {
                // Joining downloads what's already there: none of it is news.
                guard old.groups[arrival.spaceId] != nil else { continue }
                let key = arrival.spaceId + " " + arrival.authorUid
                if let index = groupBatches.firstIndex(where: { $0.key == key }) {
                    groupBatches[index].items.append(arrival)
                } else {
                    groupBatches.append((key, [arrival]))
                }
            } else if new.contacts[arrival.spaceId] != nil {
                if let index = contactBatches.firstIndex(where: { $0.key == arrival.spaceId }) {
                    contactBatches[index].items.append(arrival)
                } else {
                    contactBatches.append((arrival.spaceId, [arrival]))
                }
            }
        }
        for batch in groupBatches {
            let first = batch.items[0]
            guard let group = new.groups[first.spaceId] else { continue }
            let name = group.members[first.authorUid] ?? old.groups[first.spaceId]?.members[first.authorUid] ?? "Someone"
            let text = batch.items.count == 1 ? NotificationText.group(group.name, member: name, phrase: phrase(first.what))
                                              : NotificationText.group(group.name, member: name, count: batch.items.count)
            events.append(AppNotification(kind: .groupActivity, text: text,
                                          target: .groupItem(spaceId: first.spaceId, entryID: first.entryID, saved: first.isSaved),
                                          groupId: first.spaceId, arrivalIn: .group(first.spaceId), itemIDs: batch.items.map(\.entryID),
                                          urgency: NotificationSource.groups.urgency(count: batch.items.count),
                                          copyable: batch.items.count == 1 && first.isClip))
        }

        // New contacts: a request you made was accepted, or someone used your code.
        for (id, contact) in new.contacts.sorted(by: { $0.value.name < $1.value.name })
        where old.contacts[id] == nil && contact.ownedByMe {
            events.append(AppNotification(kind: .contacts, title: contact.name, body: "is now your contact",
                                          target: .people(requestSpaceId: nil),
                                          hudText: "\(contact.name) is now your contact", hudSymbol: "person.crop.circle.badge.checkmark"))
        }
        for batch in contactBatches {
            let first = batch.items[0]
            guard let contact = new.contacts[first.spaceId] else { continue }
            let count = batch.items.count
            let what = count == 1 ? phrase(first.what) : "\(count) items"
            let text = count == 1 ? NotificationText.contact(contact.name, phrase: what)
                                  : NotificationText.contact(contact.name, count: count)
            events.append(AppNotification(kind: .contacts, text: text, target: .inbox(entryID: first.entryID), arrivalIn: .inbox,
                                          hudText: "\(contact.name) sent you \(what)", itemIDs: batch.items.map(\.entryID),
                                          urgency: NotificationSource.contacts.urgency(count: count),
                                          copyable: count == 1 && first.isClip))
        }

        // Authenticators: handed over to you, or shared with you (once its name is known).
        for (id, issuer) in new.owned.sorted(by: { $0.key < $1.key }) where old.owned[id] == nil {
            guard let before = old.shared[id] else { continue }   // made here or on your other devices
            let name = before.issuer.isEmpty ? (issuer.isEmpty ? "an authenticator" : issuer) : before.issuer
            events.append(AppNotification(kind: .authenticators, title: before.ownerName, body: "made you the owner of \(name)",
                                          target: .authenticator(spaceId: id)))
        }
        for (id, codes) in new.shared.sorted(by: { $0.key < $1.key }) where !codes.issuer.isEmpty {
            guard old.owned[id] == nil, old.shared[id]?.issuer.isEmpty ?? true else { continue }
            events.append(AppNotification(kind: .authenticators, title: codes.ownerName, body: "shared \(codes.issuer) codes with you",
                                          target: .authenticator(spaceId: id)))
        }
        return events
    }

    /// The body for an access switch that changed (missing reads as on), nil when it didn't.
    private static func accessChange(_ before: Bool?, _ now: Bool?, on: String, off: String) -> String? {
        let was = before ?? true, isOn = now ?? true
        guard was != isOn else { return nil }
        return isOn ? on : off
    }

    /// A sign-in code found on this Mac: "Code 482913 from paypal.com", with Copy. `detail` is the
    /// mail account or the text's sender.
    static func codeEvent(_ code: EmailCode, detail: String?, showingCode: Bool) -> AppNotification {
        let channel = code.channel ?? .email
        return AppNotification(kind: channel == .messages ? .messages : .email,
                               text: .code(code.code, from: code.source, channel: channel, detail: detail, showingCode: showingCode),
                               target: .emailCode(id: code.id), itemIDs: ["e-" + code.id], urgency: channel.source.urgency(),
                               copyable: true)
    }

    /// New incoming contact requests (already filtered to ones not seen before).
    static func requestEvents(_ requests: [ContactRequest]) -> [AppNotification] {
        requests.map {
            AppNotification(kind: .contacts, title: "Contact request", body: "\($0.name) wants to add you",
                            target: .people(requestSpaceId: $0.spaceId),
                            hudText: "\($0.name) wants to add you as a contact", hudSymbol: "person.crop.circle.badge.plus")
        }
    }

    /// The short preview in a body: never the content of a secret, and nothing that looks like a
    /// password or key.
    static func phrase(_ what: NotificationArrival.What) -> String {
        switch what {
        case .image: return "an image"
        case .secret: return CopyPreview.sensitive
        case .files(let names): return names.count == 1 ? "“\(names[0])”" : "\(names.count) files"
        case .labelled(let label): return CopyPreview.quoted(label)
        case .snippet(let name): return CopyPreview.quoted(name)
        case .text(let text): return CopyPreview.text(text)
        }
    }

    /// What an item is, for the preview. Concealed items are only ever "an image".
    @MainActor static func what(of item: ClipItem) -> NotificationArrival.What {
        if item.isConcealed { return .image }
        if let label = item.label, !label.isEmpty { return .labelled(label) }
        switch item.kind {
        case .image: return .image
        case .file: return .files(item.fileURLs.map(\.lastPathComponent))
        case .text, .richText: return .text(item.preview.isEmpty ? item.text : item.preview)
        }
    }
}

/// How one event reaches the user.
nonisolated enum NotificationDelivery: Equatable, Sendable {
    case post
    case hud
    case drop
}

/// The user's choices (Settings → General → Notifications).
nonisolated struct NotificationSettings: Equatable, Sendable {
    var enabled = true
    var kinds: Set<NotificationKind> = Set(NotificationKind.allCases)
    var mutedGroups: Set<String> = []
}

nonisolated enum NotificationRules {
    /// `allowed`: the system permission (nil while not asked yet; asking happens on the first post).
    /// `showing`: what the open panel shows (nil when it's closed).
    static func delivery(of event: AppNotification, settings: NotificationSettings, allowed: Bool?,
                         showing: ArrivalPlace?) -> NotificationDelivery {
        if let place = event.arrivalIn, place == showing { return .drop }   // already in view
        if let group = event.groupId, settings.mutedGroups.contains(group) { return .drop }
        let fallback: NotificationDelivery = event.hudText != nil ? .hud : .drop
        guard settings.enabled else { return fallback }
        guard settings.kinds.contains(event.kind) else { return .drop }
        if allowed == false { return fallback }
        return .post
    }
}
