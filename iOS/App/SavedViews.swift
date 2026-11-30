import SwiftUI

/// Which spaces a tab shows: everything (in sections), only yours, or one group. Saved's and
/// Auth's chips.
struct SpaceFilter: Hashable, Identifiable {
    var id: String
    var title: String
    var symbol: String

    static let all = SpaceFilter(id: "all", title: "All", symbol: "square.grid.2x2")

    static func me(_ personalSpaceId: String) -> SpaceFilter {
        SpaceFilter(id: personalSpaceId, title: SpaceSections.meTitle, symbol: "person")
    }

    /// All, Me, then each group by name.
    static func chips(personalSpaceId: String, spaces: [MobileSpace]) -> [SpaceFilter] {
        [.all, .me(personalSpaceId)] + spaces.filter { $0.kind == .group }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map { SpaceFilter(id: $0.id, title: $0.name, symbol: "person.2") }
    }

    func includes<Item>(_ section: SpaceSection<Item>) -> Bool { self == .all || section.spaceId == id }
}

/// A space's heading in a list: "Me", or a group with its badge. Above the sites or items in it,
/// so a step stronger than their headings.
struct SpaceHeading<Item>: View {
    let section: SpaceSection<Item>

    var body: some View {
        HStack(spacing: Theme.Space.s) {
            ContentBadge(kind: section.isMe ? .symbol("person.fill", Theme.accent) : .group, size: 24)
            Text(section.title)
                .font(.headline)
                .foregroundStyle(.primary)
                .textCase(nil)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// Saved: one slim row per item, under "Me" and each group (chips pick one). Folders open in
/// place; tap an item for its preview.
struct SavedView: View {
    @Environment(AppModel.self) private var model
    @State private var search = ""
    @State private var filter = SpaceFilter.all
    /// The folders opened, by id.
    @State private var path: [String] = []
    @State private var previewing: PreviewRequest?
    @State private var selection = SelectionModel()
    @State private var selectionCommand: ClipCommand?

    var body: some View {
        let chips = SpaceFilter.chips(personalSpaceId: model.personalSpaceId, spaces: model.store.state.spaces)
        NavigationStack(path: $path) {
            TabScreen(title: "Saved", search: $search, prompt: "Search saved", selection: selection,
                      selectionActions: {
                          ClipCommand.selectionActions(canSend: model.canSend, selected: selection.count, command: $selectionCommand)
                      }) {
                if chips.count > 2 {
                    ChipBar(values: chips, selection: $filter, title: \.title, symbol: \.symbol)
                }
            } actions: {
                EmptyView()
            } content: {
                SavedList(folderId: nil, filter: filter, search: search, previewing: $previewing)
            }
            .clipSelection(selection, command: $selectionCommand)
            .navigationDestination(for: String.self) { id in
                SavedList(folderId: id, filter: .all, search: "", previewing: $previewing)
                    .navigationTitle(model.store.state.folders.first { $0.id == id }?.name ?? "Folder")
                    .toolbar(.visible, for: .navigationBar)
            }
            .itemPreview($previewing)
        }
        .onChange(of: chips) { _, chips in if !chips.contains(filter) { filter = .all } }
    }
}

/// A row of Saved: a folder or an item.
enum SavedEntry: Identifiable {
    case folder(MobileFolder, caption: String)
    case clip(MobileClip)

    var id: String {
        switch self {
        case .folder(let folder, _): "f:" + folder.id
        case .clip(let clip): "c:" + clip.id
        }
    }

    var spaceId: String {
        switch self {
        case .folder(let folder, _): folder.spaceId
        case .clip(let clip): clip.spaceId
        }
    }
}

/// One level of Saved: the top (every space in sections) or a folder's contents. Searching lists
/// every matching item, still by space.
struct SavedList: View {
    @Environment(AppModel.self) private var model
    let folderId: String?
    let filter: SpaceFilter
    let search: String
    @Binding var previewing: PreviewRequest?

    var body: some View {
        let state = model.store.state
        let sections = SpaceSections.group(entries(state), spaceId: \.spaceId, personalSpaceId: model.personalSpaceId,
                                           spaces: state.spaces).filter(filter.includes)
        let clips = sections.flatMap(\.items).compactMap { entry -> MobileClip? in
            if case .clip(let clip) = entry { return clip }
            return nil
        }
        List {
            ForEach(sections) { section in
                Section {
                    ForEach(section.items) { entry in
                        switch entry {
                        case .folder(let folder, let caption):
                            FolderRow(folder: folder, caption: caption)
                        case .clip(let clip):
                            ClipRow(clip: clip, query: search, style: .slim) {
                                previewing = PreviewRequest(clips: clips, startId: clip.id)
                            }
                        }
                    }
                } header: {
                    if folderId == nil { SpaceHeading(section: section) }
                }
            }
        }
        .listStyle(.insetGrouped)
        .canvasBackground()
        .overlay {
            if sections.isEmpty { emptyState }
        }
        .selectionAvailable(clips.map(\.id))
    }

    @ViewBuilder private var emptyState: some View {
        if !search.isEmpty {
            EmptyState(symbol: "magnifyingglass", tint: .secondary, title: "No results",
                       message: "Nothing saved matches “\(search)”.")
        } else {
            EmptyState(symbol: "bookmark", title: folderId == nil ? "Nothing saved yet" : "Empty folder",
                       message: "Swipe right on a copy and tap Save to keep it here.")
        }
    }

    /// Folders first (by name), then items (newest saved first). An unknown parent or folder
    /// reads as the top level (PROTOCOL.md → Folders).
    private func entries(_ state: MobileState) -> [SavedEntry] {
        let ids = Set(state.folders.map(\.id))
        func place(_ id: String?) -> String? { id.flatMap { ids.contains($0) ? $0 : nil } }
        let saved = state.clips.filter(\.isSaved)
        let clips = saved
            .filter { clip in
                guard matches(clip, search) else { return false }
                if !search.isEmpty { return folderId == nil }   // searching: everything, from the top
                return place(clip.payload.folder) == folderId
            }
            .sorted { ($0.payload.pinnedAt ?? 0) > ($1.payload.pinnedAt ?? 0) }
        let folders = search.isEmpty
            ? state.folders.filter { place($0.payload.parent) == folderId }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            : []
        return folders.map { folder in
            .folder(folder, caption: FolderCaption.text(folders: state.folders.filter { $0.payload.parent == folder.id }.count,
                                                        items: saved.filter { $0.payload.folder == folder.id }.count))
        } + clips.map(SavedEntry.clip)
    }
}

/// A folder as a slim row: opens it; long-press or swipe renames or deletes it (its items move
/// up a level, like on the Mac).
struct FolderRow: View {
    @Environment(AppModel.self) private var model
    @Environment(SelectionModel.self) private var selection: SelectionModel?
    let folder: MobileFolder
    let caption: String
    @State private var renaming = false
    @State private var newName = ""
    @State private var confirmingDelete = false

    /// Yours, or a group you own.
    private var canChange: Bool {
        folder.spaceId == model.personalSpaceId || model.store.state.space(folder.spaceId)?.owns == true
    }

    var body: some View {
        let upload = model.uploadState(of: folder)
        NavigationLink(value: folder.id) {
            HStack(spacing: Theme.Space.m) {
                ContentBadge(kind: .folder, size: 28)
                Text(folder.name).font(Theme.Font.rowTitle).lineLimit(1)
                Spacer(minLength: Theme.Space.s)
                Text(caption).font(Theme.Font.rowSubtitle).foregroundStyle(.secondary).lineLimit(1)
                UploadBadge(state: upload).font(.caption)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Folder \(folder.name), \(caption)" + upload.spoken)
        }
        // Folders aren't selected with items: they rest while selecting.
        .disabled(selection?.isActive == true)
        .opacity(selection?.isActive == true ? 0.5 : 1)
        .swipeActions(edge: .trailing) {
            if canChange {
                Button { confirmingDelete = true } label: { Label("Delete", systemImage: "trash") }
                    .tint(Theme.Tint.danger)
                Button { startRename() } label: { Label("Rename", systemImage: "pencil") }
                    .tint(Theme.Tint.link)
            }
        }
        .contextMenu {
            if canChange {
                Button("Rename…", systemImage: "pencil") { startRename() }
                Divider()
                Button("Delete", systemImage: "trash", role: .destructive) { confirmingDelete = true }
            }
        }
        .alert("Rename folder", isPresented: $renaming) {
            TextField("Name", text: $newName)
            Button("Rename") { model.renameFolder(folder, to: newName) }
            Button("Cancel", role: .cancel) {}
        }
        .confirmDelete($confirmingDelete, title: "Delete “\(folder.name)”?", action: "Delete folder",
                       message: "What's in it moves up a level. Nothing in it is deleted.") {
            model.deleteFolder(folder)
        }
    }

    private func startRename() {
        newName = folder.name
        renaming = true
    }
}
