import SwiftUI

// What can be done with a clip, wherever it shows (a row's swipes and long-press menu, the
// preview's toolbar): one list of commands, one place that carries them out.

/// One thing to do with a clip.
enum ClipCommand: Hashable, Identifiable {
    case copy, share, send, save, unsave, delete

    var id: Self { self }

    var title: String {
        switch self {
        case .copy: "Copy"
        case .share: "Share…"
        case .send: "Send to…"
        case .save: "Save to…"
        case .unsave: "Remove from Saved"
        case .delete: "Delete"
        }
    }

    /// Short, for swipe buttons.
    var shortTitle: String {
        switch self {
        case .share: "Share"
        case .send: "Send"
        case .save: "Save"
        case .unsave: "Unsave"
        default: title
        }
    }

    var symbol: String {
        switch self {
        case .copy: "doc.on.doc"
        case .share: "square.and.arrow.up"
        case .send: "paperplane"
        case .save: "bookmark"
        case .unsave: "bookmark.slash"
        case .delete: "trash"
        }
    }

    var tint: Color {
        switch self {
        case .copy: Theme.accent
        case .share: Theme.Tint.link
        case .send: Theme.Tint.group
        case .save: Theme.Tint.saved
        case .unsave: Theme.Tint.warning
        case .delete: Theme.Tint.danger
        }
    }

    /// The commands for a clip, in menu order. Sending needs a live session.
    static func all(for clip: MobileClip, canSend: Bool) -> [ClipCommand] {
        var commands: [ClipCommand] = [.copy, .share]
        if canSend { commands.append(.send) }
        commands.append(.save)
        if clip.isSaved { commands.append(.unsave) }
        commands.append(.delete)
        return commands
    }
}

/// The long-press menu (and the preview's More menu): every command, Open Link for a link, and
/// Delete set apart.
struct ClipMenu: View {
    let clip: MobileClip
    let canSend: Bool
    let perform: (ClipCommand) -> Void

    var body: some View {
        let commands = ClipCommand.all(for: clip, canSend: canSend)
        ForEach(commands.filter { $0 != .delete }) { command in
            Button(command.title, systemImage: command.symbol) { perform(command) }
        }
        if case .link(let url) = clip.content {
            Link(destination: url) { Label("Open Link", systemImage: "safari") }
        }
        Divider()
        Button(ClipCommand.delete.title, systemImage: ClipCommand.delete.symbol, role: .destructive) { perform(.delete) }
    }
}

extension View {
    /// Carries out the clip commands set in `command`: the share sheet with the real image or
    /// files, Send and Save sheets, and Delete after a confirmation. `onDeleted` runs once it's gone.
    func clipCommands(_ clip: MobileClip, command: Binding<ClipCommand?>, onDeleted: @escaping () -> Void = {}) -> some View {
        modifier(ClipCommandsModifier(clip: clip, command: command, onDeleted: onDeleted))
    }

    /// A row's gestures: swipe right to save (or unsave) and share or send, swipe left to delete;
    /// long-press for the whole menu with a preview.
    func clipRowActions(_ clip: MobileClip, canSend: Bool, command: Binding<ClipCommand?>) -> some View {
        swipeActions(edge: .leading, allowsFullSwipe: true) {
            ForEach([clip.isSaved ? ClipCommand.unsave : .save, canSend ? .send : .share]) { action in
                Button { command.wrappedValue = action } label: { Label(action.shortTitle, systemImage: action.symbol) }
                    .tint(action.tint)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button { command.wrappedValue = .delete } label: { Label(ClipCommand.delete.title, systemImage: ClipCommand.delete.symbol) }
                .tint(Theme.Tint.danger)
            if canSend {
                Button { command.wrappedValue = .share } label: { Label(ClipCommand.share.shortTitle, systemImage: ClipCommand.share.symbol) }
                    .tint(ClipCommand.share.tint)
            }
        }
        .contextMenu {
            ClipMenu(clip: clip, canSend: canSend) { command.wrappedValue = $0 }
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
    let clip: MobileClip
    @Binding var command: ClipCommand?
    let onDeleted: () -> Void
    @State private var sheet: Sheet?
    @State private var confirmingDelete = false

    private enum Sheet: Identifiable {
        case share([Any]), send, save
        var id: String {
            switch self {
            case .share: "share"
            case .send: "send"
            case .save: "save"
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
                case .send:
                    SendSheet(title: clip.listTitle, badge: clip.badgeKind, targets: model.sendTargets) { await model.send(clip, to: $0) }
                case .save: SaveSheet(clip: clip)
                }
            }
            .confirmDelete($confirmingDelete, title: "Delete this item?",
                           message: clip.spaceId == model.personalSpaceId
                               ? "It's deleted on your other devices too."
                               : "It's deleted from the group for everyone in it.") {
                model.delete(clip)
                onDeleted()
            }
    }

    private func run(_ command: ClipCommand) {
        switch command {
        case .copy: Task { await model.copy(clip) }
        case .share:
            Task {
                do {
                    sheet = .share(try await model.shareItems(of: clip))
                } catch {
                    model.warn("Couldn't share: \(error.localizedDescription)")
                }
            }
        case .send: sheet = .send
        case .save: sheet = .save
        case .unsave: model.unsave(clip)
        case .delete: confirmingDelete = true
        }
    }
}

/// The system share sheet: other apps, AirDrop, Save to Files, with the item itself.
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// Save to…: a label and a place (the personal Saved or a folder, or a group's Saved).
struct SaveSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let clip: MobileClip
    @State private var label = ""
    @State private var destination: SaveDestination?
    @State private var working = false

    var body: some View {
        let destinations = model.saveDestinations
        let chosen = destination ?? current(in: destinations)
        NavigationStack {
            Form {
                Section {
                    TextField("Label (optional)", text: $label)
                        .submitLabel(.done)
                } footer: {
                    Text("A label names the item in Saved and on your Mac.")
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
            .navigationTitle(clip.isSaved ? "Move in Saved" : "Save")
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
                                await model.save(clip, to: chosen, label: label)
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
        .onAppear { label = clip.payload.label ?? "" }
    }

    /// Where the clip is now, else the top of its space's Saved.
    private func current(in destinations: [SaveDestination]) -> SaveDestination {
        destinations.first { $0.spaceId == clip.spaceId && $0.folderId == clip.payload.folder }
            ?? destinations.first { $0.spaceId == clip.spaceId && $0.folderId == nil }
            ?? .personalRoot(model.personalSpaceId)
    }
}
