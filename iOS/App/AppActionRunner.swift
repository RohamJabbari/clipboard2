import Contacts
import ContactsUI
import EventKit
import EventKitUI
import PassKit
import Photos
import SwiftUI
import UniformTypeIdentifiers

// Carries out AppActions: opens the other app with the item, or shows the system's own sheet for
// adding it (Wallet, Calendar, Contacts, Files).

/// What an action needs on screen before it's done.
enum AppActionSheet: Identifiable {
    case wallet([PKPass])
    case events([CalendarEvent])
    case contacts([CNContact])
    case files([URL])
    case share([Any])

    var id: String {
        switch self {
        case .wallet: "wallet"
        case .events: "events"
        case .contacts: "contacts"
        case .files: "files"
        case .share: "share"
        }
    }
}

enum AppActionError: LocalizedError {
    case noApp, noPass(String), walletUnavailable, noEvent, noDate, noContact, contactsDenied, photosDenied, noFiles

    var errorDescription: String? {
        switch self {
        case .noApp: "No app on this device can open this."
        case .noPass(let reason): "Wallet can't read this pass: \(reason)"
        case .walletUnavailable: "This device can't add passes to Wallet."
        case .noEvent: "There's no event in this item."
        case .noDate: "This pass has no date."
        case .noContact: "There's no contact in this item."
        case .contactsDenied: "Allow Contacts for Clipboard2 in the Settings app first."
        case .photosDenied: "Allow adding photos for Clipboard2 in the Settings app first."
        case .noFiles: "This item's files weren't synced."
        }
    }
}

extension AppModel {
    /// Does an action with a clip; gives back the sheet to show when it takes one. Problems are
    /// said in a toast.
    func perform(_ action: AppAction, with clip: MobileClip) async -> AppActionSheet? {
        do {
            switch action {
            case .wallet:
                return try await addToWallet(clip)
            case .rooz(nil):
                return try await addToRooz(clip)
            case .calendar(let event):
                let events = if let event { [event] } else { try await self.events(of: clip) }
                if events.contains(where: \.losesRepeat) { warn("Calendar can't repeat this event the way it's written.") }
                return .events(events)
            case .contacts(let detail):
                return .contacts(try await contacts(detail, of: clip))
            case .savePhotos:
                try await PhotoSaver.save(try await itemFiles(of: clip))
                show("Saved to Photos")
            case .saveFiles:
                return .files(try await itemFiles(of: clip))
            default:
                guard let url = AppActions.url(for: action), await UIApplication.shared.open(url) else { throw AppActionError.noApp }
            }
        } catch {
            warn(error.localizedDescription)
        }
        return nil
    }

    private func itemFiles(of clip: MobileClip) async throws -> [URL] {
        let files = try await previewFiles(of: clip)
        guard !files.isEmpty else { throw AppActionError.noFiles }
        return files
    }

    /// The item's text: its own, or its files' one after the other.
    private func itemTexts(of clip: MobileClip) async throws -> [Data] {
        if clip.kind.isTextual { return [Data((clip.payload.text ?? "").utf8)] }
        return try await itemFiles(of: clip).map { try Data(contentsOf: $0) }
    }

    private func isPass(_ clip: MobileClip) -> Bool {
        clip.kind == .file && AppActions.actions(forFiles: clip.fileNames).first == .wallet
    }

    private func passes(of clip: MobileClip) async throws -> [PKPass] {
        try await itemFiles(of: clip).map { file in
            do {
                return try PKPass(data: Data(contentsOf: file))
            } catch {
                throw AppActionError.noPass(error.localizedDescription)
            }
        }
    }

    /// Wallet's own sheet with the pass; a pass that's in Wallet already opens there.
    private func addToWallet(_ clip: MobileClip) async throws -> AppActionSheet? {
        let passes = try await passes(of: clip)
        guard PKPassLibrary.isPassLibraryAvailable(), PKAddPassesViewController.canAddPasses() else { throw AppActionError.walletUnavailable }
        let library = PKPassLibrary()
        let new = passes.filter { !library.containsPass($0) }
        guard new.isEmpty else { return .wallet(new) }
        show("Already in Wallet")
        if let url = passes.first?.passURL { await UIApplication.shared.open(url) }
        return nil
    }

    private func events(of clip: MobileClip) async throws -> [CalendarEvent] {
        if isPass(clip) {
            return try await passes(of: clip).map { pass in
                guard let date = pass.relevantDate else { throw AppActionError.noDate }
                return CalendarEvent(title: pass.localizedDescription, start: date, end: date.addingTimeInterval(3600))
            }
        }
        let events = try await itemTexts(of: clip).flatMap { ICSParser.events(in: String(decoding: $0, as: UTF8.self)) }
        guard !events.isEmpty else { throw AppActionError.noEvent }
        return events
    }

    private func addToRooz(_ clip: MobileClip) async throws -> AppActionSheet? {
        let url: URL?
        if isPass(clip) {
            url = try await events(of: clip).first.flatMap(RoozLink.add)
        } else {
            let texts = try await itemTexts(of: clip)
            url = texts.count == 1 ? texts.first.flatMap { RoozLink.add(ics: String(decoding: $0, as: UTF8.self)) } : nil
        }
        // Too large for a link, or several files: Rooz takes the files from the share sheet.
        guard let url else { return .share(try await shareItems(of: [clip])) }
        guard await UIApplication.shared.open(url) else { throw AppActionError.noApp }
        return nil
    }

    private func contacts(_ detail: AppAction.ContactDetail?, of clip: MobileClip) async throws -> [CNContact] {
        let contacts: [CNContact]
        if let detail {
            let contact = CNMutableContact()
            switch detail {
            case .phone(let number):
                contact.phoneNumbers = [CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: number))]
            case .email(let address):
                contact.emailAddresses = [CNLabeledValue(label: CNLabelHome, value: address as NSString)]
            }
            contacts = [contact]
        } else {
            contacts = try await itemTexts(of: clip).flatMap { try CNContactVCardSerialization.contacts(with: $0) }
        }
        guard !contacts.isEmpty else { throw AppActionError.noContact }
        // The contact card saves through this app's access.
        guard (try? await CNContactStore().requestAccess(for: .contacts)) == true else { throw AppActionError.contactsDenied }
        return contacts
    }
}

/// Adds pictures and videos to Photos, asking for no more than adding.
private nonisolated enum PhotoSaver {
    static func save(_ files: [URL]) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw AppActionError.photosDenied }
        try await PHPhotoLibrary.shared().performChanges { @Sendable in
            for file in files {
                let isVideo = UTType(filenameExtension: file.pathExtension)?.conforms(to: .movie) == true
                PHAssetCreationRequest.forAsset().addResource(with: isVideo ? .video : .photo, fileURL: file, options: nil)
            }
        }
    }
}

// MARK: - Sheets

struct AppActionSheetView: View {
    let sheet: AppActionSheet

    var body: some View {
        switch sheet {
        case .wallet(let passes): AddPassesView(passes: passes).ignoresSafeArea()
        case .events(let events):
            AddOneByOne(items: events, title: "Events", label: { ($0.title, $0.when) }) { event, onDone in
                AddEventView(event: event, onDone: onDone)
            }
        case .contacts(let contacts):
            AddOneByOne(items: contacts, title: "Contacts", label: { ($0.displayName, $0.displayDetail) }) { contact, onDone in
                AddContactView(contact: contact, onDone: onDone)
            }
        case .files(let files): ExportFilesView(files: files).ignoresSafeArea()
        case .share(let items): ShareSheet(items: items).presentationDetents([.medium, .large]).ignoresSafeArea()
        }
    }
}

/// The system's editor for one thing; for several, a list to add them from, with a check on the
/// added ones.
private struct AddOneByOne<Item, Editor: View>: View {
    let items: [Item]
    let title: String
    let label: (Item) -> (title: String, detail: String)
    /// The editor, and what it calls when it's finished: whether the item was added.
    @ViewBuilder let editor: (Item, @escaping (Bool) -> Void) -> Editor
    @Environment(\.dismiss) private var dismiss
    @State private var editing: Editing?
    @State private var added: Set<Int> = []

    private struct Editing: Identifiable { var id: Int }

    var body: some View {
        if items.count == 1 {
            editor(items[0]) { _ in dismiss() }.ignoresSafeArea()
        } else {
            NavigationStack {
                List(items.indices, id: \.self) { index in
                    let text = label(items[index])
                    Button { editing = Editing(id: index) } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(text.title).foregroundStyle(.primary)
                                if !text.detail.isEmpty { Text(text.detail).font(.caption).foregroundStyle(.secondary) }
                            }
                            Spacer()
                            Image(systemName: added.contains(index) ? "checkmark.circle.fill" : "plus.circle")
                                .foregroundStyle(Theme.accent)
                                .accessibilityLabel(added.contains(index) ? "Added" : "Add")
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .navigationTitle("\(items.count) \(title)")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.font(Theme.Font.word) } }
            }
            .sheet(item: $editing) { item in
                editor(items[item.id]) { wasAdded in
                    if wasAdded { added.insert(item.id) }
                    editing = nil
                }
                .ignoresSafeArea()
            }
        }
    }
}

private extension CalendarEvent {
    var when: String {
        isAllDay ? start.formatted(date: .abbreviated, time: .omitted) : start.formatted(date: .abbreviated, time: .shortened)
    }
}

private extension CNContact {
    var displayName: String {
        CNContactFormatter.string(from: self, style: .fullName) ?? organizationName.nilIfEmpty ?? displayDetail
    }

    var displayDetail: String {
        phoneNumbers.first?.value.stringValue ?? emailAddresses.first.map { $0.value as String } ?? ""
    }
}

/// Wallet's sheet: the pass itself, with Add.
private struct AddPassesView: UIViewControllerRepresentable {
    let passes: [PKPass]

    func makeUIViewController(context: Context) -> UIViewController {
        // Nil only for no passes or a device without Wallet, both ruled out before.
        PKAddPassesViewController(passes: passes) ?? UIViewController()
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {}
}

/// Calendar's editor, filled in. It runs outside the app, so no calendar access is asked for.
private struct AddEventView: UIViewControllerRepresentable {
    let event: CalendarEvent
    let onDone: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onDone: onDone) }

    func makeUIViewController(context: Context) -> EKEventEditViewController {
        let store = EKEventStore()
        let controller = EKEventEditViewController()
        controller.eventStore = store
        controller.event = event.ekEvent(in: store)
        controller.editViewDelegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: EKEventEditViewController, context: Context) {}

    final class Coordinator: NSObject, @preconcurrency EKEventEditViewDelegate {
        let onDone: (Bool) -> Void
        init(onDone: @escaping (Bool) -> Void) { self.onDone = onDone }

        func eventEditViewController(_ controller: EKEventEditViewController, didCompleteWith action: EKEventEditViewAction) {
            onDone(action == .saved)
        }
    }
}

/// The contact with Create New Contact and Add to Existing Contact.
private struct AddContactView: UIViewControllerRepresentable {
    let contact: CNContact
    let onDone: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onDone: onDone) }

    func makeUIViewController(context: Context) -> UINavigationController {
        let controller = CNContactViewController(forUnknownContact: contact)
        controller.contactStore = CNContactStore()
        controller.allowsActions = true
        controller.delegate = context.coordinator
        let coordinator = context.coordinator
        controller.navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { _ in
            coordinator.onDone(coordinator.wasAdded)
        })
        return UINavigationController(rootViewController: controller)
    }

    func updateUIViewController(_ controller: UINavigationController, context: Context) {}

    final class Coordinator: NSObject, @preconcurrency CNContactViewControllerDelegate {
        let onDone: (Bool) -> Void
        var wasAdded = false
        init(onDone: @escaping (Bool) -> Void) { self.onDone = onDone }

        func contactViewController(_ controller: CNContactViewController, didCompleteWith contact: CNContact?) {
            if contact != nil { wasAdded = true }
        }
    }
}

/// Files' picker for where to put a copy.
private struct ExportFilesView: UIViewControllerRepresentable {
    let files: [URL]

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        UIDocumentPickerViewController(forExporting: files, asCopy: true)
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
}
