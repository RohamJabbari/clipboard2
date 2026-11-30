import Foundation

// Where a clip can go besides Copies (docs/features/ios.md → Share extension): Saved folders of
// the personal space and of groups, and contacts and groups to send to. Built from what sync
// stored (MobileState.spaces and .folders), so the share extension needs no network for it.

/// A group or contact this account can reach. Contacts are `direct` spaces, named after the other person.
nonisolated struct MobileSpace: Codable, Identifiable, Equatable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable { case group, direct }

    var id: String
    var kind: Kind
    var name: String
    /// Your own Send access (groups; always true for contacts).
    var canSend: Bool
    /// Groups (optional, so spaces stored by earlier builds still decode): whether you own it,
    /// may see its secrets, and how many are in it.
    var isOwner: Bool?
    var canSeeSecrets: Bool?
    var memberCount: Int?

    var isContact: Bool { kind == .direct }
    var owns: Bool { isOwner == true }
    var seesSecrets: Bool { owns || canSeeSecrets != false }

    /// From `GET /v1/spaces`; nil for spaces that aren't groups or contacts.
    static func make(_ space: RemoteSpace, uid: String, spaceKey: Data?) -> MobileSpace? {
        switch space.kind {
        case "group":
            let name = space.encryptedName.flatMap { sealed in
                spaceKey.flatMap { try? SyncCrypto.decryptGroupName(sealed, spaceKey: $0, spaceId: space.id) }
            }
            let owner = space.role == "owner"
            return MobileSpace(id: space.id, kind: .group, name: name?.isEmpty == false ? name! : "Group",
                               canSend: owner || space.canSend != false, isOwner: owner,
                               canSeeSecrets: owner || space.canSeeSecrets != false, memberCount: space.memberCount)
        case "direct":
            let other = space.members?.first { $0.uid != uid }?.name
            return MobileSpace(id: space.id, kind: .direct, name: other ?? "Contact", canSend: true)
        default:
            return nil
        }
    }
}

/// Where Save files a clip: the top of Saved or a folder, in the personal space or a group.
nonisolated struct SaveDestination: Identifiable, Hashable, Sendable {
    var spaceId: String
    var folderId: String?
    /// The group's name (nil: personal), then the folders down to this one.
    var path: [String]
    var isGroup: Bool

    var id: String { spaceId + "/" + (folderId ?? "") }
    /// "Family ▸ Recipes", "Work ▸ Clients", or "Saved" for the personal top level.
    var title: String { path.isEmpty ? "Saved" : path.joined(separator: " ▸ ") }

    static func personalRoot(_ spaceId: String) -> SaveDestination {
        SaveDestination(spaceId: spaceId, folderId: nil, path: [], isGroup: false)
    }
}

/// A contact or group to send a copy to.
nonisolated struct SendTarget: Identifiable, Hashable, Sendable {
    var space: MobileSpace
    var id: String { space.id }
    var name: String { space.name }
    var subtitle: String { space.isContact ? "Contact" : "Group" }
}

/// One clip to store: in which space, and filed how.
nonisolated struct ClipPlacement: Equatable, Sendable {
    var spaceId: String
    var options: SaveOptions
}

nonisolated enum Destinations {
    /// Folders deeper than this read as top level (PROTOCOL.md → Folders).
    static let maxFolderDepth = 8

    /// Folder id → its path from the top ("Work", "Clients"). An unknown parent, a cycle or more
    /// than 8 levels reads as top level.
    static func folderPaths(_ folders: [MobileFolder]) -> [String: [String]] {
        let byId = Dictionary(folders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var paths: [String: [String]] = [:]
        for folder in folders {
            var chain = [folder.name]
            var seen: Set<String> = [folder.id]
            var parent = folder.payload.parent
            while let id = parent, let next = byId[id] {
                guard seen.insert(id).inserted, chain.count < maxFolderDepth else {
                    chain = [folder.name]
                    break
                }
                chain.insert(next.name, at: 0)
                parent = next.payload.parent
            }
            paths[folder.id] = chain
        }
        return paths
    }

    /// Every place Save can file into: the personal Saved and its folders, then each group you
    /// may send to and its folders. Sorted by path within each space.
    static func saveDestinations(personalSpaceId: String, folders: [MobileFolder], spaces: [MobileSpace]) -> [SaveDestination] {
        func inSpace(_ spaceId: String, group: String?) -> [SaveDestination] {
            let own = folders.filter { $0.spaceId == spaceId }
            let paths = folderPaths(own)
            let prefix = group.map { [$0] } ?? []
            let root = SaveDestination(spaceId: spaceId, folderId: nil, path: prefix, isGroup: group != nil)
            let children = own.map { folder in
                SaveDestination(spaceId: spaceId, folderId: folder.id, path: prefix + (paths[folder.id] ?? [folder.name]),
                                isGroup: group != nil)
            }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            return [root] + children
        }
        let groups = spaces.filter { $0.kind == .group && $0.canSend }.sorted(by: byName)
        return inSpace(personalSpaceId, group: nil) + groups.flatMap { inSpace($0.id, group: $0.name) }
    }

    /// Contacts first, then groups you may send to; each sorted by name.
    static func sendTargets(_ spaces: [MobileSpace]) -> [SendTarget] {
        let sendable = spaces.filter(\.canSend)
        return (sendable.filter(\.isContact).sorted(by: byName) + sendable.filter { !$0.isContact }.sorted(by: byName))
            .map(SendTarget.init)
    }

    /// Every word of the query must appear in the path (any folder or the group's name).
    static func filter(_ destinations: [SaveDestination], query: String) -> [SaveDestination] {
        let words = words(of: query)
        guard !words.isEmpty else { return destinations }
        return destinations.filter { destination in
            let haystack = destination.path.isEmpty ? ["Saved"] : destination.path
            return words.allSatisfy { word in haystack.contains { $0.localizedStandardContains(word) } }
        }
    }

    static func filter(_ targets: [SendTarget], query: String) -> [SendTarget] {
        let words = words(of: query)
        guard !words.isEmpty else { return targets }
        return targets.filter { target in
            words.allSatisfy { target.name.localizedStandardContains($0) || target.subtitle.localizedStandardContains($0) }
        }
    }

    /// Where the clips of one share go, like the Mac: the personal space always gets it (in Copies,
    /// or in Saved with the label and folder); Save into a group files a copy in that group instead
    /// of the personal Saved; each send target gets a copy. A group keeps the label and Save (at its
    /// top level), a contact gets a plain copy without your label. One copy per space.
    static func placements(personalSpaceId: String, save: SaveOptions, destination: SaveDestination?,
                           targets: [SendTarget]) -> [ClipPlacement] {
        let destination = destination ?? .personalRoot(personalSpaceId)
        let savesToGroup = save.save && destination.spaceId != personalSpaceId
        let personal = savesToGroup ? SaveOptions() : SaveOptions(save: save.save, label: save.label,
                                                                  folderId: save.save ? destination.folderId : nil)
        var result = [ClipPlacement(spaceId: personalSpaceId, options: personal)]
        if savesToGroup {
            result.append(ClipPlacement(spaceId: destination.spaceId,
                                        options: SaveOptions(save: true, label: save.label, folderId: destination.folderId)))
        }
        for target in targets where target.space.canSend && !result.contains(where: { $0.spaceId == target.id }) {
            result.append(ClipPlacement(spaceId: target.id, options: sendOptions(for: target.space, source: save)))
        }
        return result
    }

    /// How a copy sent to a space is filed (the Mac's Share to Group and Send to Contact).
    static func sendOptions(for space: MobileSpace, source: SaveOptions) -> SaveOptions {
        space.isContact ? SaveOptions() : SaveOptions(save: source.save, label: source.label, folderId: nil)
    }

    /// "Sent to Sam", "Sent to Sam and Family", "Sent to 3 contacts and groups".
    static func sentText(to names: [String]) -> String {
        switch names.count {
        case 0: ""
        case 1: "Sent to \(names[0])"
        case 2: "Sent to \(names[0]) and \(names[1])"
        default: "Sent to \(names.count) contacts and groups"
        }
    }

    private static func words(of query: String) -> [String] {
        query.split(whereSeparator: \.isWhitespace).map(String.init).filter { $0 != "▸" }
    }

    private static func byName(_ a: MobileSpace, _ b: MobileSpace) -> Bool {
        a.name.localizedStandardCompare(b.name) == .orderedAscending
    }
}
