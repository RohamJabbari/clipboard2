import Foundation

/// Items of one space under its heading: "Me" for your own, a group under its name (the Mac
/// shows each group on its own, apart from yours).
nonisolated struct SpaceSection<Item>: Identifiable {
    var spaceId: String
    var title: String
    /// Nil is "Me".
    var group: MobileSpace?
    var items: [Item]

    var id: String { spaceId }
    var isMe: Bool { group == nil }
}

nonisolated enum SpaceSections {
    static let meTitle = "Me"

    /// "Me" first (the personal space, and whatever `isMine` claims, such as authenticators),
    /// then each group by name. Contacts and unknown spaces aren't shown; empty sections are left
    /// out unless `keepingEmptyGroups`. Items keep their order.
    static func group<Item>(_ items: [Item], spaceId: (Item) -> String, personalSpaceId: String, spaces: [MobileSpace],
                            isMine: (Item) -> Bool = { _ in false }, keepingEmptyGroups: Bool = false) -> [SpaceSection<Item>] {
        let groups = spaces.filter { $0.kind == .group }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let groupIds = Set(groups.map(\.id))
        var mine: [Item] = []
        var byGroup: [String: [Item]] = [:]
        for item in items {
            let space = spaceId(item)
            if space == personalSpaceId || isMine(item) {
                mine.append(item)
            } else if groupIds.contains(space) {
                byGroup[space, default: []].append(item)
            }
        }
        var sections: [SpaceSection<Item>] = []
        if !mine.isEmpty { sections.append(SpaceSection(spaceId: personalSpaceId, title: meTitle, group: nil, items: mine)) }
        for group in groups {
            let items = byGroup[group.id] ?? []
            if items.isEmpty && !keepingEmptyGroups { continue }
            sections.append(SpaceSection(spaceId: group.id, title: group.name, group: group, items: items))
        }
        return sections
    }
}
