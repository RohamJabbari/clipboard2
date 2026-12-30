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


/// Copies: history, newest first. The newest stands large on top. Tap opens an item; swipe saves,
/// shares or deletes; pull down syncs.
struct CopiesView: View {
    @Environment(AppModel.self) private var model
    @Binding var showSignIn: Bool
    @State private var search = ""
    @State private var filter = CopiesFilter.all
    @State private var previewing: PreviewRequest?
    @State private var selection = SelectionModel()
    @State private var selectionCommand: ClipCommand?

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
        // The one most likely wanted: the last copy.
        let newest = filter == .all && search.isEmpty ? clips.first?.id : nil
        NavigationStack {
            TabScreen(title: "Copies", search: $search, prompt: "Search", selection: selection,
                      selectionActions: {
                          ClipCommand.selectionActions(canSend: model.canSend, selected: selection.count, command: $selectionCommand)
                      }) {
                Choices(values: CopiesFilter.allCases, selection: $filter, title: \.title)
            } actions: {
                EmptyView()
            } sign: {
                PasteSign { providers in Task { await addPasted(providers) } }
            } content: {
                List {
                    Group {
                        StatusNotes(showSignIn: $showSignIn)
                        ForEach(DaySection.group(clips)) { section in
                            Section {
                                ForEach(section.clips) { clip in
                                    ClipRow(clip: clip, query: search, style: clip.id == newest ? .newest : .copy) {
                                        previewing = PreviewRequest(clips: clips, startId: clip.id)
                                    }
                                }
                            } header: {
                                SectionHeading(section.title)
                            }
                        }
                    }
                    .paperRow()
                }
                .paper()
                .pullToSync { await model.syncNow() }
                .scrollDismissesKeyboard(.immediately)
                .overlay { overlay(isEmpty: clips.isEmpty) }
                .motion(Motion.morph, value: clips.map(\.id))
                .selectionAvailable(clips.map(\.id))
            }
            .clipSelection(selection, command: $selectionCommand)
            .itemPreview($previewing)
        }
    }

    @ViewBuilder private func overlay(isEmpty: Bool) -> some View {
        if isLoading && isEmpty {
            SkeletonList().padding(.top, Theme.Space.l).frame(maxHeight: .infinity, alignment: .top)
        } else if isEmpty && !search.isEmpty {
            EmptyState(title: "No results",
                       message: "Nothing in \(filter == .all ? "Copies" : filter.title) matches “\(search)”.")
        } else if isEmpty && filter != .all {
            EmptyState(title: "No \(filter.title.lowercased()) yet",
                       message: "Copies of this kind show up here.") {
                Button("Show all") { withMotion(Motion.morph) { filter = .all } }
                    .buttonStyle(.word)
            }
        } else if isEmpty {
            EmptyState(title: "No copies yet",
                       message: "What you copy on your Mac shows up here. Share something to Clipboard2, or copy something on this iPhone and paste it here.")
        }
    }

    private func addPasted(_ providers: [NSItemProvider]) async {
        for provider in providers {
            if let content = await IncomingContentLoader.load(provider) { model.add(content) }
        }
    }
}

/// Above the list: sign in (again), and a sync problem the user has to act on. Transient ones
/// (rate limits, the network) are retried quietly and never show here.
private struct StatusNotes: View {
    @Environment(AppModel.self) private var model
    @Binding var showSignIn: Bool

    var body: some View {
        if !model.isSignedIn || model.needsSignIn {
            Button {
                showSignIn = true
            } label: {
                StatusNote(title: model.needsSignIn ? "Sign in again to keep syncing" : "Sign in to sync with your Mac",
                           detail: "Your copies, saved items and passwords, end-to-end encrypted.", color: Theme.accent)
            }
            .buttonStyle(.dim)
        }
        if let error = model.errorMessage {
            StatusNote(title: "Sync needs your attention", detail: error, color: Theme.Tint.warning)
        }
    }
}

/// A notice as words in its colour.
struct StatusNote: View {
    let title: String
    let detail: String
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(Theme.Font.rowTitle).foregroundStyle(color)
            Text(detail).font(Theme.Font.rowSubtitle).foregroundStyle(Theme.soft)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}

/// A clip in a list: the newest copy large, others as a row (Copies), or on one line (Saved). Tap
/// opens it; swipes and long-press carry the clip's commands (ClipActions). While the tab is
/// selecting, a tap selects.
struct ClipRow: View {
    enum Style { case newest, copy, slim }

    @Environment(AppModel.self) private var model
    @Environment(SelectionModel.self) private var selection: SelectionModel?
    let clip: MobileClip
    var query = ""
    var style = Style.copy
    let onOpen: () -> Void
    @State private var command: ClipCommand?

    /// The app this item belongs in, as a word under it ("Add to Wallet").
    private var action: AppAction? {
        style != .slim && selection?.isActive != true ? AppActions.main(of: clip) : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onOpen) {
                switch style {
                case .newest, .copy: ClipCard(clip: clip, query: query, isNewest: style == .newest)
                case .slim: SlimClipRow(clip: clip, query: query)
                }
            }
            .buttonStyle(.dim)
            .previewSource(clip.id)
            if let action {
                Button(action.title) { command = .app(action) }.buttonStyle(.word)
            }
        }
        .selectable(clip.id, in: selection)
        .clipRowActions(clip, canSend: model.canSend, selecting: selection?.isActive == true, command: $command)
        .clipCommands([clip], command: $command)
    }
}

/// Send to…: pick contacts and groups (searchable), then send a copy to each. For a clip, or a
/// secret (groups only).
struct SendSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let targets: [SendTarget]
    let send: ([SendTarget]) async -> Void
    @State private var selection: Set<String> = []
    @State private var working = false

    var body: some View {
        let names = SendTargetPicker.summary(of: selection, in: targets)
        NavigationStack {
            SendTargetPicker(targets: targets, selection: $selection)
                .safeAreaInset(edge: .top, spacing: 0) {
                    Text(title)
                        .font(.subheadline)
                        .foregroundStyle(Theme.soft)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, Theme.Space.edge)
                        .padding(.vertical, Theme.Space.s)
                        .background(Theme.page)
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if let names {
                        SheetSign(title: "Send to \(names)", working: working) {
                            working = true
                            Task {
                                await send(targets.filter { selection.contains($0.id) })
                                working = false
                                dismiss()
                            }
                        }
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .motion(Motion.morph, value: names == nil)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.font(Theme.Font.word) }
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
