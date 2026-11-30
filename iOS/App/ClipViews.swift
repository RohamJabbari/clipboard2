import SwiftUI
import UniformTypeIdentifiers

/// What Copies shows: everything, or one kind (the Mac's filter chips, by kind here).
enum CopiesFilter: String, CaseIterable, Identifiable {
    case all, text, links, images, files, saved

    var id: Self { self }

    var title: String {
        switch self {
        case .all: "All"
        case .text: "Text"
        case .links: "Links"
        case .images: "Images"
        case .files: "Files"
        case .saved: "Saved"
        }
    }

    var symbol: String? {
        switch self {
        case .all: nil
        case .text: "text.alignleft"
        case .links: "link"
        case .images: "photo"
        case .files: "doc"
        case .saved: "bookmark.fill"
        }
    }

    func includes(_ clip: MobileClip) -> Bool {
        switch self {
        case .all: clip.isInCopies
        case .text: clip.isInCopies && clip.kind.isTextual && !Self.isLink(clip)
        case .links: clip.isInCopies && Self.isLink(clip)
        case .images: clip.isInCopies && clip.kind == .image
        case .files: clip.isInCopies && clip.kind == .file
        case .saved: clip.isSaved
        }
    }

    private static func isLink(_ clip: MobileClip) -> Bool {
        if case .link = clip.content { return true }
        return false
    }
}

/// Clips by the day they were last copied: "Today", "Yesterday", then dates (the Mac's headings).
struct DaySection: Identifiable {
    var id: Date
    var title: String
    var clips: [MobileClip]

    static func group(_ clips: [MobileClip], calendar: Calendar = .current) -> [DaySection] {
        var sections: [DaySection] = []
        for clip in clips {
            let day = calendar.startOfDay(for: clip.lastCopiedAt)
            if sections.last?.id == day {
                sections[sections.count - 1].clips.append(clip)
            } else {
                sections.append(DaySection(id: day, title: title(for: day, calendar: calendar), clips: [clip]))
            }
        }
        return sections
    }

    private static func title(for day: Date, calendar: Calendar) -> String {
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        if let days = calendar.dateComponents([.day], from: day, to: calendar.startOfDay(for: .now)).day, days < 7 {
            return day.formatted(.dateTime.weekday(.wide))
        }
        return day.formatted(.dateTime.day().month(.wide).year())
    }
}

/// Copies: history, newest first, as cards. Tap copies; swipe saves, sends or deletes.
struct CopiesView: View {
    @Environment(AppModel.self) private var model
    @Binding var showSignIn: Bool
    @State private var search = ""
    @State private var filter = CopiesFilter.all

    private var clips: [MobileClip] {
        model.store.state.clips
            .filter { $0.spaceId == model.personalSpaceId && filter.includes($0) && matches($0, search) }
            .sorted { $0.payload.lastCopiedAt > $1.payload.lastCopiedAt }
    }

    /// Signed in and nothing has ever arrived: the first sync is still on its way.
    private var isLoading: Bool {
        model.isSignedIn && model.store.state.lastSync == nil && model.isSyncing
    }

    var body: some View {
        let clips = clips
        NavigationStack {
            List {
                StatusCards(showSignIn: $showSignIn)
                ForEach(DaySection.group(clips)) { section in
                    Section {
                        ForEach(section.clips) { clip in
                            ClipRow(clip: clip, query: search)
                        }
                    } header: {
                        SectionHeading(section.title)
                    }
                }
            }
            .listStyle(.plain)
            .listSectionSeparator(.hidden)
            .canvasBackground()
            .overlay { overlay(isEmpty: clips.isEmpty) }
            .safeAreaInset(edge: .top, spacing: 0) {
                ChipBar(values: CopiesFilter.allCases, selection: $filter, title: \.title, symbol: \.symbol)
                    .padding(.bottom, Theme.Space.xs)
                    .background(Theme.canvas)
            }
            .motion(Motion.morph, value: filter)
            .searchable(text: $search, prompt: "Search copies")
            .refreshable { await model.syncNow() }
            .navigationTitle("Copies")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    PasteButton(supportedContentTypes: [.image, .url, .plainText]) { providers in
                        Task { await addPasted(providers) }
                    }
                    .labelStyle(.iconOnly)
                    .buttonBorderShape(.circle)
                }
            }
        }
    }

    @ViewBuilder private func overlay(isEmpty: Bool) -> some View {
        if isLoading && isEmpty {
            SkeletonList().padding(.top, 60).frame(maxHeight: .infinity, alignment: .top)
        } else if isEmpty && !search.isEmpty {
            EmptyState(symbol: "magnifyingglass", tint: .secondary, title: "No Results",
                       message: "Nothing in \(filter == .all ? "Copies" : filter.title) matches “\(search)”.")
        } else if isEmpty && filter != .all {
            EmptyState(symbol: filter.symbol ?? "doc.on.clipboard", title: "No \(filter.title) Yet",
                       message: "Copies of this kind show up here.") {
                Button("Show All") { withMotion(Motion.morph) { filter = .all } }
                    .buttonStyle(.bordered)
            }
        } else if isEmpty {
            EmptyState(symbol: "doc.on.clipboard", title: "No Copies Yet",
                       message: "What you copy on your Mac shows up here. Share something to Clipboard2, or paste it with the button above.")
        }
    }

    private func addPasted(_ providers: [NSItemProvider]) async {
        for provider in providers {
            if let content = await IncomingContentLoader.load(provider) { model.add(content) }
        }
    }
}

/// Above the list: sign in (again), and the last sync error.
private struct StatusCards: View {
    @Environment(AppModel.self) private var model
    @Binding var showSignIn: Bool

    var body: some View {
        if !model.isSignedIn || model.needsPassword {
            Button {
                showSignIn = true
            } label: {
                StatusCard(symbol: "arrow.triangle.2.circlepath", tint: Theme.accent,
                           title: model.needsPassword ? "Sign in again to keep syncing" : "Sign in to sync with your Mac",
                           detail: "Your copies, saved items and passwords, end-to-end encrypted.", chevron: true)
            }
            .buttonStyle(CardPressStyle())
            .cardRow()
        }
        if let error = model.errorMessage {
            StatusCard(symbol: "exclamationmark.icloud.fill", tint: Theme.Tint.warning, title: "Sync stopped", detail: error)
                .cardRow()
        }
    }
}

/// A notice as a card: badge, title, a line, and a chevron when it's tappable.
struct StatusCard: View {
    let symbol: String
    let tint: Color
    let title: String
    var detail: String?
    var chevron = false

    var body: some View {
        HStack(spacing: Theme.Space.m) {
            ContentBadge(kind: .symbol(symbol, tint))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                if let detail {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if chevron {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(Theme.Space.m)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous).strokeBorder(tint.opacity(0.2)))
        .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// Saved: folders as tiles, then the saved items of this level, like the Mac's Saved.
struct SavedView: View {
    @Environment(AppModel.self) private var model
    @State private var search = ""
    /// The folders opened, by id (tiles in a grid can't be list navigation links).
    @State private var path: [String] = []

    var body: some View {
        NavigationStack(path: $path) {
            FolderList(folderId: nil, search: search, path: $path)
                .searchable(text: $search, prompt: "Search saved")
                .refreshable { await model.syncNow() }
                .navigationTitle("Saved")
                .navigationDestination(for: String.self) { id in
                    FolderList(folderId: id, search: "", path: $path)
                        .navigationTitle(model.store.state.folders.first { $0.id == id }?.name ?? "Folder")
                }
        }
    }
}

struct FolderList: View {
    @Environment(AppModel.self) private var model
    let folderId: String?
    let search: String
    @Binding var path: [String]

    private var personalFolders: [MobileFolder] {
        model.store.state.folders.filter { $0.spaceId == model.personalSpaceId }
    }

    private var savedClips: [MobileClip] {
        model.store.state.clips.filter { $0.isSaved && $0.spaceId == model.personalSpaceId }
    }

    var body: some View {
        let all = personalFolders
        let ids = Set(all.map(\.id))
        // An unknown parent or folder reads as top level (PROTOCOL.md → Folders).
        let parent: (MobileFolder) -> String? = { $0.payload.parent.flatMap { ids.contains($0) ? $0 : nil } }
        let folders = search.isEmpty
            ? all.filter { parent($0) == folderId }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            : []
        let saved = savedClips
        let clips = saved
            .filter { clip in
                guard matches(clip, search) else { return false }
                if !search.isEmpty { return folderId == nil }   // searching: everything, from the top
                return clip.payload.folder.flatMap { ids.contains($0) ? $0 : nil } == folderId
            }
            .sorted { ($0.payload.pinnedAt ?? 0) > ($1.payload.pinnedAt ?? 0) }

        List {
            if !folders.isEmpty {
                Section {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: Theme.Space.s)], spacing: Theme.Space.s) {
                        ForEach(folders) { folder in
                            let caption = FolderCaption.text(folders: all.filter { parent($0) == folder.id }.count,
                                                             items: saved.filter { $0.payload.folder == folder.id }.count)
                            Button {
                                path.append(folder.id)
                            } label: {
                                FolderTile(folder: folder, caption: caption)
                            }
                            .buttonStyle(CardPressStyle())
                        }
                    }
                    .cardRow()
                } header: {
                    SectionHeading("Folders")
                }
            }
            if !clips.isEmpty {
                Section {
                    ForEach(clips) { clip in
                        ClipRow(clip: clip, query: search, showsSavedMarker: false)
                    }
                } header: {
                    SectionHeading(search.isEmpty ? (folderId == nil ? "Items" : "In This Folder") : "Results")
                }
            }
        }
        .listStyle(.plain)
        .listSectionSeparator(.hidden)
        .canvasBackground()
        .overlay {
            if folders.isEmpty && clips.isEmpty {
                if search.isEmpty {
                    EmptyState(symbol: "bookmark", title: folderId == nil ? "Nothing Saved Yet" : "Empty Folder",
                               message: "Swipe right on a copy and tap Save to keep it here.")
                } else {
                    EmptyState(symbol: "magnifyingglass", tint: .secondary, title: "No Results",
                               message: "Nothing saved matches “\(search)”.")
                }
            }
        }
    }
}

/// A folder as a tile: the Mac's blue folder badge, its name, label and what's inside.
struct FolderTile: View {
    let folder: MobileFolder
    let caption: String

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            HStack(alignment: .top) {
                ContentBadge(kind: .folder, size: 36)
                Spacer(minLength: 0)
                if let label = folder.payload.label, !label.isEmpty {
                    TagLabel(text: label, symbol: "tag.fill")
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(folder.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .foregroundStyle(.primary)
                Text(caption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(Theme.Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
        .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Folder \(folder.name), \(caption)")
    }
}

/// A clip in a list: its card, tap to copy, swipe and long-press actions.
struct ClipRow: View {
    @Environment(AppModel.self) private var model
    let clip: MobileClip
    var query = ""
    var showsSavedMarker = true
    @State private var sending = false

    private var canSend: Bool { model.isSignedIn && !model.needsPassword }

    var body: some View {
        Button {
            Task { await model.copy(clip) }
        } label: {
            ClipCard(clip: clip, query: query, showsSavedMarker: showsSavedMarker)
        }
        .buttonStyle(CardPressStyle())
        .cardRow()
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button { Task { await model.copy(clip) } } label: { Label("Copy", systemImage: "doc.on.doc") }
                .tint(Theme.accent)
            Button { toggleSaved() } label: {
                Label(clip.isSaved ? "Unsave" : "Save", systemImage: clip.isSaved ? "bookmark.slash" : "bookmark")
            }
            .tint(clip.isSaved ? Theme.Tint.warning : Theme.Tint.code)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) { delete() } label: { Label("Delete", systemImage: "trash") }
            if canSend {
                Button { sending = true } label: { Label("Send", systemImage: "paperplane") }
                    .tint(Theme.Tint.group)
            }
        }
        .contextMenu {
            Button("Copy", systemImage: "doc.on.doc") { Task { await model.copy(clip) } }
            if clip.kind.isTextual, let text = clip.payload.text, clip.hiddenKind == nil {
                ShareLink(item: text)
            }
            if case .link(let url) = clip.content {
                Link(destination: url) { Label("Open Link", systemImage: "safari") }
            }
            if canSend {
                Button("Send To…", systemImage: "paperplane") { sending = true }
            }
            Button(clip.isSaved ? "Unsave" : "Save", systemImage: clip.isSaved ? "bookmark.slash" : "bookmark") { toggleSaved() }
            Divider()
            Button("Delete", systemImage: "trash", role: .destructive) { delete() }
        } preview: {
            ClipPreview(clip: clip)
        }
        .sheet(isPresented: $sending) { SendSheet(clip: clip) }
        .accessibilityAction(named: clip.isSaved ? "Unsave" : "Save") { toggleSaved() }
        .accessibilityAction(named: "Delete") { delete() }
    }

    private func toggleSaved() {
        withMotion { model.store.setSaved(clip.id, !clip.isSaved) }
        Task { await model.syncNow() }
    }

    private func delete() {
        withMotion { model.store.delete(clip.id) }
        Task { await model.syncNow() }
    }
}

/// A card that gives a little when pressed.
struct CardPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .motion(Motion.quick, value: configuration.isPressed)
    }
}

/// Send To… on a clip: pick contacts and groups (searchable), then send a copy to each.
struct SendSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let clip: MobileClip
    @State private var selection: Set<String> = []
    @State private var working = false

    var body: some View {
        let targets = model.sendTargets
        NavigationStack {
            SendTargetPicker(targets: targets, selection: $selection)
                .safeAreaInset(edge: .top, spacing: 0) {
                    HStack(spacing: Theme.Space.m) {
                        ContentBadge(kind: clip.badgeKind, size: 32)
                        Text(clip.listTitle)
                            .font(.subheadline)
                            .lineLimit(2)
                        Spacer(minLength: 0)
                    }
                    .padding(Theme.Space.m)
                    .card()
                    .padding(.horizontal, Theme.Space.l)
                    .padding(.vertical, Theme.Space.s)
                    .background(Theme.canvas)
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        if working {
                            ProgressView()
                        } else {
                            Button("Send") {
                                working = true
                                Task {
                                    await model.send(clip, to: targets.filter { selection.contains($0.id) })
                                    working = false
                                    dismiss()
                                }
                            }
                            .fontWeight(.semibold)
                            .disabled(selection.isEmpty)
                        }
                    }
                }
        }
        .interactiveDismissDisabled(working)
    }
}

/// Search matches label, preview, text and file names; never secret values (there are none in clips).
func matches(_ clip: MobileClip, _ search: String) -> Bool {
    let query = search.trimmingCharacters(in: .whitespaces)
    guard !query.isEmpty else { return true }
    return ([clip.payload.label, clip.payload.preview, clip.payload.text] + clip.fileNames.map(Optional.some))
        .compactMap { $0 }
        .contains { $0.localizedStandardContains(query) }
}
