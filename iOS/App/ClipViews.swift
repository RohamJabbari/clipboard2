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


/// Copies: history, newest first, as cards. Tap opens the preview; swipe saves, shares or deletes.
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
        NavigationStack {
            TabScreen(title: "Copies", search: $search, prompt: "Search copies", selection: selection,
                      selectionActions: {
                          ClipCommand.selectionActions(canSend: model.canSend, selected: selection.count, command: $selectionCommand)
                      }) {
                ChipBar(values: CopiesFilter.allCases, selection: $filter, title: \.title, symbol: \.symbol)
            } actions: {
                PasteButton(supportedContentTypes: [.image, .url, .plainText, .data]) { providers in
                    Task { await addPasted(providers) }
                }
                .labelStyle(.iconOnly)
                .buttonBorderShape(.circle)
            } content: {
                List {
                    StatusCards(showSignIn: $showSignIn)
                    ForEach(DaySection.group(clips)) { section in
                        Section {
                            ForEach(section.clips) { clip in
                                ClipRow(clip: clip, query: search) {
                                    previewing = PreviewRequest(clips: clips, startId: clip.id)
                                }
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
                .motion(Motion.morph, value: filter)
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
            EmptyState(symbol: "magnifyingglass", tint: .secondary, title: "No results",
                       message: "Nothing in \(filter == .all ? "Copies" : filter.title) matches “\(search)”.")
        } else if isEmpty && filter != .all {
            EmptyState(symbol: filter.symbol ?? "doc.on.clipboard", title: "No \(filter.title.lowercased()) yet",
                       message: "Copies of this kind show up here.") {
                Button("Show all") { withMotion(Motion.morph) { filter = .all } }
                    .buttonStyle(.bordered)
            }
        } else if isEmpty {
            EmptyState(symbol: "doc.on.clipboard", title: "No copies yet",
                       message: "What you copy on your Mac shows up here. Share something to Clipboard2, or paste it with the button above.")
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
private struct StatusCards: View {
    @Environment(AppModel.self) private var model
    @Binding var showSignIn: Bool

    var body: some View {
        if !model.isSignedIn || model.needsSignIn {
            Button {
                showSignIn = true
            } label: {
                StatusCard(symbol: "arrow.triangle.2.circlepath", tint: Theme.accent,
                           title: model.needsSignIn ? "Sign in again to keep syncing" : "Sign in to sync with your Mac",
                           detail: "Your copies, saved items and passwords, end-to-end encrypted.", chevron: true)
            }
            .buttonStyle(CardPressStyle())
            .cardRow()
        }
        if let error = model.errorMessage {
            StatusCard(symbol: "exclamationmark.icloud.fill", tint: Theme.Tint.warning, title: "Sync needs your attention", detail: error)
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

/// A clip in a list: a card (Copies) or a slim row (Saved). Tap opens the preview; swipes and
/// long-press carry the clip's commands (ClipActions). While the tab is selecting, a tap selects.
struct ClipRow: View {
    enum Style { case card, slim }

    @Environment(AppModel.self) private var model
    @Environment(SelectionModel.self) private var selection: SelectionModel?
    let clip: MobileClip
    var query = ""
    var style = Style.card
    let onOpen: () -> Void
    @State private var command: ClipCommand?

    /// The app this item belongs in, on its card ("Add to Wallet").
    private var action: AppAction? {
        style == .card && selection?.isActive != true ? AppActions.main(of: clip) : nil
    }

    var body: some View {
        Button(action: onOpen) {
            switch style {
            case .card: ClipCard(clip: clip, query: query, action: action)
            case .slim: SlimClipRow(clip: clip, query: query)
            }
        }
        .buttonStyle(CardPressStyle(scales: style == .card))
        // Over the card, not in it: a button inside a button doesn't get its taps.
        .overlay(alignment: .bottomLeading) {
            if let action { AppActionButton(action: action) { command = .app(action) }.padding(Theme.Space.m) }
        }
        .selectable(clip.id, in: selection)
        .modifier(RowPlacement(style: style))
        .clipRowActions(clip, canSend: model.canSend, selecting: selection?.isActive == true, command: $command)
        .clipCommands([clip], command: $command)
    }
}

/// The other app an item belongs in, as a small button on its card.
struct AppActionButton: View {
    let action: AppAction
    let perform: () -> Void

    var body: some View {
        Button(action.title, systemImage: action.symbol, action: perform)
            .font(.subheadline.weight(.medium))
            .lineLimit(1)
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
    }
}

/// Cards sit on the canvas; slim rows are the list's own rows.
private struct RowPlacement: ViewModifier {
    let style: ClipRow.Style

    func body(content: Content) -> some View {
        switch style {
        case .card: content.cardRow()
        case .slim: content
        }
    }
}

/// A card that gives a little when pressed (a slim row only dims).
struct CardPressStyle: ButtonStyle {
    var scales = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && scales ? 0.98 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .motion(Motion.quick, value: configuration.isPressed)
    }
}

/// Send to…: pick contacts and groups (searchable), then send a copy to each. For a clip, or a
/// secret (groups only).
struct SendSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let badge: ContentBadge.Kind
    let targets: [SendTarget]
    let send: ([SendTarget]) async -> Void
    @State private var selection: Set<String> = []
    @State private var working = false

    var body: some View {
        NavigationStack {
            SendTargetPicker(targets: targets, selection: $selection)
                .safeAreaInset(edge: .top, spacing: 0) {
                    HStack(spacing: Theme.Space.m) {
                        ContentBadge(kind: badge, size: 32)
                        Text(title)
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
                                    await send(targets.filter { selection.contains($0.id) })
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
