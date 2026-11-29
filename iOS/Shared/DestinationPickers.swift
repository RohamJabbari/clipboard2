import SwiftUI

// Searchable pickers for Save (personal and group folders) and Send to (contacts and groups),
// shared by the app and the share extension. The lists come from `Destinations`.

/// Save → Location: the personal Saved, each group, and every folder in them, by path.
struct SaveDestinationPicker: View {
    let destinations: [SaveDestination]
    @Binding var selection: SaveDestination
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    private var sections: [(id: String, title: String, items: [SaveDestination])] {
        let shown = Destinations.filter(destinations, query: search)
        var order: [String] = []
        var bySpace: [String: [SaveDestination]] = [:]
        for destination in shown {
            if bySpace[destination.spaceId] == nil { order.append(destination.spaceId) }
            bySpace[destination.spaceId, default: []].append(destination)
        }
        return order.map { id in
            let items = bySpace[id] ?? []
            let title = items.first.map { $0.isGroup ? ($0.path.first ?? "Group") : "Personal" } ?? ""
            return (id, title, items)
        }
    }

    var body: some View {
        let sections = sections
        List {
            ForEach(sections, id: \.id) { section in
                Section(section.title) {
                    ForEach(section.items) { destination in
                        Button {
                            selection = destination
                            dismiss()
                        } label: {
                            PickerRow(title: destination.title, subtitle: subtitle(of: destination),
                                      symbol: destination.symbol, isSelected: selection.id == destination.id)
                        }
                    }
                }
            }
        }
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search folders and groups")
        .overlay {
            if sections.isEmpty { ContentUnavailableView.search(text: search) }
        }
        .navigationTitle("Save To")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func subtitle(of destination: SaveDestination) -> String? {
        if destination.folderId == nil { return destination.isGroup ? "Group's Saved" : "Top of Saved" }
        return nil
    }
}

/// Send to: contacts and groups, several at once.
struct SendTargetPicker: View {
    let targets: [SendTarget]
    @Binding var selection: Set<String>
    @State private var search = ""

    var body: some View {
        let shown = Destinations.filter(targets, query: search)
        let contacts = shown.filter(\.space.isContact)
        let groups = shown.filter { !$0.space.isContact }
        List {
            if !contacts.isEmpty { section("Contacts", contacts) }
            if !groups.isEmpty { section("Groups", groups) }
        }
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search contacts and groups")
        .overlay {
            if targets.isEmpty {
                ContentUnavailableView("No contacts or groups", systemImage: "person.2",
                                       description: Text("Add contacts and groups in Clipboard2 on your Mac."))
            } else if shown.isEmpty {
                ContentUnavailableView.search(text: search)
            }
        }
        .navigationTitle("Send To")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func section(_ title: String, _ items: [SendTarget]) -> some View {
        Section(title) {
            ForEach(items) { target in
                Button {
                    if selection.remove(target.id) == nil { selection.insert(target.id) }
                } label: {
                    PickerRow(title: target.name, subtitle: nil, symbol: target.symbol,
                              isSelected: selection.contains(target.id))
                }
            }
        }
    }

    /// "Sam", "Sam and Family", "Sam and 2 more"; nil for none.
    static func summary(of selection: Set<String>, in targets: [SendTarget]) -> String? {
        let names = targets.filter { selection.contains($0.id) }.map(\.name)
        switch names.count {
        case 0: return nil
        case 1: return names[0]
        case 2: return "\(names[0]) and \(names[1])"
        default: return "\(names[0]) and \(names.count - 1) more"
        }
    }
}

/// One row of a picker: symbol, title (and subtitle), and a checkmark when chosen.
struct PickerRow: View {
    let title: String
    let subtitle: String?
    let symbol: String
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .foregroundStyle(.tint)
                .frame(minWidth: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(.primary)
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if isSelected {
                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}
