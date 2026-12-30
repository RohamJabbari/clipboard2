import SwiftUI

// What can be done with clips, wherever they show (a row's swipes and long-press menu, the
// preview's toolbar, the selection bar): one list of commands, one place that carries them out,
// for one clip or several.

/// One thing to do with clips.
enum ClipCommand: Hashable, Identifiable {
    case copy, share, shareLink, send, save, unsave, delete, select, retry
    /// Into another app (AppActions).
    case app(AppAction)

    var id: Self { self }

    var title: String {
        switch self {
        case .copy: "Copy"
        case .share: "Share…"
        case .shareLink: "Share as QR…"
        case .send: "Send to…"
        case .save: "Save to…"
        case .unsave: "Remove from Saved"
        case .delete: "Delete"
        case .select: "Select"
        case .retry: "Retry upload"
        case .app(let action): action.title
        }
    }

    /// Short, for swipe buttons and the selection bar.
    var shortTitle: String {
        switch self {
        case .share: "Share"
        case .shareLink: "QR"
        case .send: "Send"
        case .save: "Save"
        case .unsave: "Unsave"
        case .retry: "Retry"
        default: title
        }
    }

    var symbol: String {
        switch self {
        case .copy: "doc.on.doc"
        case .share: "square.and.arrow.up"
        case .shareLink: "qrcode"
        case .send: "paperplane"
        case .save: "bookmark"
        case .unsave: "bookmark.slash"
        case .delete: "trash"
        case .select: "checkmark.circle"
        case .retry: "arrow.clockwise"
        case .app(let action): action.symbol
        }
    }

    var tint: Color {
        switch self {
        case .copy, .select, .retry, .app: Theme.accent
        case .share, .shareLink: Theme.Tint.link
        case .send: Theme.Tint.group
        case .save: Theme.Tint.saved
        case .unsave: Theme.Tint.warning
        case .delete: Theme.Tint.danger
        }
    }

    /// The commands for a clip's menu, in order. Sending and share links (text and images) need a
    /// live session.
    static func all(for clip: MobileClip, canSend: Bool, canSelect: Bool, failed: Bool) -> [ClipCommand] {
        var commands: [ClipCommand] = []
        if failed { commands.append(.retry) }
        commands += [.copy, .share]
        if canSend && clip.kind != .file { commands.append(.shareLink) }
        if canSend { commands.append(.send) }
        commands.append(.save)
        if clip.isSaved { commands.append(.unsave) }
        if canSelect { commands.append(.select) }
        commands.append(.delete)
        return commands
    }

    /// The selection bar's commands, for several clips at once.
    static func forSelection(canSend: Bool) -> [ClipCommand] {
        canSend ? [.share, .send, .save, .delete] : [.share, .save, .delete]
    }

    /// The selection bar's buttons: each sets `command` for what's selected (off while nothing is).
    static func selectionActions(canSend: Bool, selected: Int, command: Binding<ClipCommand?>) -> [SelectionAction] {
        forSelection(canSend: canSend).map { item in
            SelectionAction(title: item.shortTitle, symbol: item.symbol, isDestructive: item == .delete, isEnabled: selected > 0) {
                command.wrappedValue = item
            }
        }
    }
}

/// The long-press menu (and the preview's More menu): what other apps can do with it, every
/// command, and Delete set apart.
struct ClipMenu: View {
    @Environment(AppModel.self) private var model
    @Environment(SelectionModel.self) private var selection: SelectionModel?
    let clip: MobileClip
    let perform: (ClipCommand) -> Void

    var body: some View {
        let commands = ClipCommand.all(for: clip, canSend: model.canSend, canSelect: selection != nil,
                                       failed: model.uploadState(of: clip).isFailed)
        ForEach(AppActions.of(clip)) { action in
            Button(action.title, systemImage: action.symbol) { perform(.app(action)) }
        }
        Divider()
        ForEach(commands.filter { $0 != .delete }) { command in
            Button(command.title, systemImage: command.symbol) { perform(command) }
        }
        Divider()
        Button(ClipCommand.delete.title, systemImage: ClipCommand.delete.symbol, role: .destructive) { perform(.delete) }
    }
}

extension View {
    /// Carries out the clip commands set in `command` for `clips`: the share sheet with the real
    /// images and files, Send and Save sheets, and Delete after one confirmation. `onFinished`
    /// runs once they're deleted, sent or saved.
    func clipCommands(_ clips: [MobileClip], command: Binding<ClipCommand?>, onFinished: @escaping () -> Void = {}) -> some View {
        modifier(ClipCommandsModifier(clips: clips, command: command, onFinished: onFinished))
    }

    /// A tab of clips that can be selected (Copies, Saved): `selection` in the environment for its
    /// rows (the list says what's selectable, `selectionAvailable`), and the selection bar's
    /// commands carried out on what's selected, ending the selection once done.
    func clipSelection(_ selection: SelectionModel, command: Binding<ClipCommand?>) -> some View {
        modifier(ClipSelectionHost(selection: selection, command: command))
    }
}

private struct ClipSelectionHost: ViewModifier {
    @Environment(AppModel.self) private var model
    let selection: SelectionModel
    @Binding var command: ClipCommand?

    func body(content: Content) -> some View {
        let selected = selection.isActive ? model.store.state.clips.filter { selection.contains($0.id) } : []
        content
            .clipCommands(selected, command: $command) { selection.end() }
            .environment(selection)
    }
}

extension View {
    /// What a list shows that the tab's selection can choose, in order (Select all).
    func selectionAvailable(_ ids: [String]) -> some View {
        modifier(SelectionAvailable(ids: ids))
    }
}

private struct SelectionAvailable: ViewModifier {
    @Environment(SelectionModel.self) private var selection: SelectionModel?
    let ids: [String]

    func body(content: Content) -> some View {
        content.onChange(of: ids, initial: true) { _, ids in selection?.available = ids }
    }
}

extension View {
    /// A row's gestures: swipe right to save (or unsave) and share or send, swipe left to delete;
    /// long-press for the whole menu with a preview. Off while selecting.
    func clipRowActions(_ clip: MobileClip, canSend: Bool, selecting: Bool, command: Binding<ClipCommand?>) -> some View {
        swipeActions(edge: .leading, allowsFullSwipe: true) {
            if !selecting {
                ForEach([clip.isSaved ? ClipCommand.unsave : .save, canSend ? .send : .share]) { action in
                    Button { command.wrappedValue = action } label: { Label(action.shortTitle, systemImage: action.symbol) }
                        .tint(action.tint)
                }
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            if !selecting {
                Button { command.wrappedValue = .delete } label: { Label(ClipCommand.delete.title, systemImage: ClipCommand.delete.symbol) }
                    .tint(Theme.Tint.danger)
                if canSend {
                    Button { command.wrappedValue = .share } label: { Label(ClipCommand.share.shortTitle, systemImage: ClipCommand.share.symbol) }
                        .tint(ClipCommand.share.tint)
                }
            }
        }
        .contextMenu {
            if !selecting { ClipMenu(clip: clip) { command.wrappedValue = $0 } }
        } preview: {
            ClipPreview(clip: clip)
        }
        .accessibilityAction(named: clip.isSaved ? "Remove from Saved" : "Save") {
            command.wrappedValue = clip.isSaved ? .unsave : .save
        }
        .accessibilityAction(named: "Share") { command.wrappedValue = .share }
        .accessibilityAction(named: "Delete") { command.wrappedValue = .delete }
    }
}

private struct ClipCommandsModifier: ViewModifier {
    @Environment(AppModel.self) private var model
    @Environment(SelectionModel.self) private var selection: SelectionModel?
    let clips: [MobileClip]
    @Binding var command: ClipCommand?
    let onFinished: () -> Void
    @State private var sheet: Sheet?
    @State private var confirmingDelete = false

    private enum Sheet: Identifiable {
        case share([Any]), shareLink(ShareLinkDraft), send, save, app(AppActionSheet)
        var id: String {
            switch self {
            case .share: "share"
            case .shareLink: "shareLink"
            case .send: "send"
            case .save: "save"
            case .app(let sheet): "app-" + sheet.id
            }
        }
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: command) { _, new in
                guard let new else { return }
                command = nil
                run(new)
            }
            .sheet(item: $sheet) { sheet in
                switch sheet {
                case .share(let items): ShareSheet(items: items).presentationDetents([.medium, .large]).ignoresSafeArea()
                case .shareLink(let draft): ShareLinkSheet(draft: draft)
                case .send:
                    SendSheet(title: ClipSummary.title(clips), badge: ClipSummary.badge(clips), targets: model.sendTargets) {
                        await model.send(clips, to: $0)
                        onFinished()
                    }
                case .save: SaveSheet(clips: clips, onSaved: onFinished)
                case .app(let sheet): AppActionSheetView(sheet: sheet)
                }
            }
            .confirmDelete($confirmingDelete, title: clips.count == 1 ? "Delete this item?" : "Delete \(clips.count) items?",
                           message: clips.allSatisfy { $0.spaceId == model.personalSpaceId }
                               ? "They're deleted on your other devices too."
                               : "Group items are deleted from the group for everyone in it.") {
                model.delete(clips)
                onFinished()
            }
    }

    private func run(_ command: ClipCommand) {
        guard !clips.isEmpty else { return }
        switch command {
        case .copy: if let first = clips.first { Task { await model.copy(first) } }
        case .share:
            Task {
                do {
                    sheet = .share(try await model.shareItems(of: clips))
                } catch {
                    model.warn("Couldn't share: \(error.localizedDescription)")
                }
            }
        case .shareLink:
            Task { if let first = clips.first, let draft = await model.shareDraft(for: first) { sheet = .shareLink(draft) } }
        case .send: sheet = .send
        case .save: sheet = .save
        case .unsave: clips.forEach(model.unsave)
        case .delete: confirmingDelete = true
        case .select: withMotion { selection?.start(with: clips.first?.id) }
        case .retry: model.retryUpload(clips)
        case .app(let action):
            Task { if let first = clips.first, let next = await model.perform(action, with: first) { sheet = .app(next) } }
        }
    }
}

/// How several clips read in a sheet's header: the one's title, or "3 items".
enum ClipSummary {
    static func title(_ clips: [MobileClip]) -> String {
        clips.count == 1 ? clips[0].listTitle : "\(clips.count) items"
    }

    static func badge(_ clips: [MobileClip]) -> ContentBadge.Kind {
        clips.count == 1 ? clips[0].badgeKind : .symbol("square.stack.fill", Theme.accent)
    }
}

/// The system share sheet: other apps, AirDrop, Save to Files, with the items themselves.
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// Save to…: a place (the personal Saved or a folder, or a group's Saved), and a label for one item.
struct SaveSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let clips: [MobileClip]
    var onSaved: () -> Void = {}
    @State private var label = ""
    @State private var destination: SaveDestination?
    @State private var working = false

    private var single: MobileClip? { clips.count == 1 ? clips.first : nil }

    var body: some View {
        let destinations = model.saveDestinations
        let chosen = destination ?? current(in: destinations)
        NavigationStack {
            Form {
                if single != nil {
                    Section {
                        TextField("Label (optional)", text: $label)
                            .submitLabel(.done)
                    } footer: {
                        Text("A label names the item in Saved and on your Mac.")
                    }
                }
                Section("Location") {
                    NavigationLink {
                        SaveDestinationPicker(destinations: destinations,
                                              selection: Binding(get: { chosen }, set: { destination = $0 }))
                    } label: {
                        PickerRow(title: chosen.title, subtitle: chosen.isGroup ? "Group" : nil, badge: chosen.badge, isSelected: false)
                    }
                }
            }
            .navigationTitle(single.map { $0.isSaved ? "Move in Saved" : "Save" } ?? "Save \(clips.count) items")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if working {
                        ProgressView()
                    } else {
                        Button("Save") {
                            working = true
                            Task {
                                await model.save(clips, to: chosen, label: single == nil ? nil : label)
                                onSaved()
                                dismiss()
                            }
                        }
                        .fontWeight(.semibold)
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(working)
        .onAppear { label = single?.payload.label ?? "" }
    }

    /// Where the (first) clip is now, else the top of its space's Saved.
    private func current(in destinations: [SaveDestination]) -> SaveDestination {
        guard let clip = clips.first else { return .personalRoot(model.personalSpaceId) }
        return destinations.first { $0.spaceId == clip.spaceId && $0.folderId == clip.payload.folder }
            ?? destinations.first { $0.spaceId == clip.spaceId && $0.folderId == nil }
            ?? .personalRoot(model.personalSpaceId)
    }
}
