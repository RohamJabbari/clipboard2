import SwiftUI
import UIKit

/// "Share to Clipboard2" (docs/features/ios.md → Share extension): text, links, images and files
/// go into Copies, or into Saved (yours or a group's) with a label and folder, and copies go to
/// the contacts and groups picked under Send To. Saved in the shared store first, then pushed
/// right away when signed in; whatever doesn't make it is pushed by the app next time.
final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? [])
            .flatMap { $0.attachments ?? [] }
        let model = ShareModel(providers: providers) { [weak self] error in
            if let error {
                self?.extensionContext?.cancelRequest(withError: error)
            } else {
                self?.extensionContext?.completeRequest(returningItems: nil)
            }
        }
        let host = UIHostingController(rootView: ShareView(model: model))
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
    }
}

@Observable
final class ShareModel {
    private let providers: [NSItemProvider]
    private let finish: ((any Error)?) -> Void
    private(set) var contents: [IncomingContent] = []
    private(set) var previews: [SharePreviewItem] = []
    private(set) var loading = true
    private(set) var working = false
    /// Stored, but some copies couldn't be sent: the sheet stays to say so, then closes on Done.
    private(set) var finished = false
    var save = false
    var label = ""
    var destination: SaveDestination
    var sendTo: Set<String> = []
    var error: String?
    let store = MobileStore()
    let session = SessionKeychain.load()

    /// How long the sheet waits for the upload before closing anyway (the app finishes it).
    static let pushTimeout: Duration = .seconds(15)

    init(providers: [NSItemProvider], finish: @escaping ((any Error)?) -> Void) {
        self.providers = providers
        self.finish = finish
        destination = .personalRoot(session?.personalSpaceId ?? MobileState.localSpaceId)
        Task { await load() }
    }

    var spaceId: String { session?.personalSpaceId ?? MobileState.localSpaceId }
    var isSignedIn: Bool { session != nil }

    var destinations: [SaveDestination] {
        Destinations.saveDestinations(personalSpaceId: spaceId, folders: store.state.folders, spaces: store.state.spaces)
    }

    var targets: [SendTarget] { Destinations.sendTargets(store.state.spaces) }

    var footer: String {
        guard isSignedIn else { return "Kept on this iPhone. Sign in to Clipboard2 to sync it to your Mac." }
        var parts = [save && destination.isGroup ? "Saved in \(destination.title) and added to your Copies."
                     : save ? "Added to Saved on all your devices." : "Added to Copies on all your devices."]
        if let names = SendTargetPicker.summary(of: sendTo, in: targets) { parts.append("A copy goes to \(names).") }
        return parts.joined(separator: " ")
    }

    private func load() async {
        contents = await IncomingContentLoader.loadAll(providers)
        previews = SharePreviewItem.items(for: contents)
        loading = false
    }

    func cancel() { finish(CocoaError(.userCancelled)) }

    func add() async {
        if finished { return finish(nil) }
        working = true
        defer { working = false }
        let chosen = targets.filter { sendTo.contains($0.id) }
        let placements = Destinations.placements(personalSpaceId: spaceId, save: SaveOptions(save: save, label: label),
                                                 destination: save ? destination : nil, targets: chosen)
        do {
            for content in contents { try store.add(content, placements: placements) }
        } catch {
            self.error = error.localizedDescription
            return
        }
        if let session, !session.expired {
            let sync = MobileSync(session: session, store: store, vault: nil, deviceName: UIDevice.current.name)
            let push = Task { try? await sync.pushPending() }
            let timeout = Task {
                try? await Task.sleep(for: Self.pushTimeout)
                push.cancel()
            }
            _ = await push.value
            timeout.cancel()
        }
        let failures = store.takeSendFailures(personalSpaceId: spaceId)
        guard failures.isEmpty else {
            error = failures.joined(separator: "\n")
            finished = true
            return
        }
        finish(nil)
    }
}

struct ShareView: View {
    @Bindable var model: ShareModel

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if model.loading {
                        ProgressView("Loading…")
                            .frame(maxWidth: .infinity, minHeight: 120)
                    } else if model.previews.isEmpty {
                        Text("Nothing Clipboard2 can keep.").foregroundStyle(.secondary)
                    } else {
                        SharePreviewCarousel(items: model.previews)
                            .listRowInsets(EdgeInsets(top: 12, leading: 12, bottom: 8, trailing: 12))
                    }
                }
                Section {
                    Toggle("Save", isOn: $model.save.animation(.snappy))
                    if model.save {
                        TextField("Label (optional)", text: $model.label)
                        if model.destinations.count > 1 {
                            NavigationLink {
                                SaveDestinationPicker(destinations: model.destinations, selection: $model.destination)
                            } label: {
                                LabeledContent("Location", value: model.destination.title)
                            }
                        }
                    }
                } footer: {
                    if !model.isSignedIn { Text(model.footer) }
                }
                if model.isSignedIn {
                    Section {
                        NavigationLink {
                            SendTargetPicker(targets: model.targets, selection: $model.sendTo)
                        } label: {
                            LabeledContent("Send To", value: SendTargetPicker.summary(of: model.sendTo, in: model.targets) ?? "None")
                        }
                    } footer: {
                        Text(model.footer)
                    }
                }
                if let error = model.error {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Share to Clipboard2")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if !model.finished { Button("Cancel") { model.cancel() } }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if model.working {
                        ProgressView()
                    } else {
                        Button(model.finished ? "Done" : model.sendTo.isEmpty ? "Add" : "Send") { Task { await model.add() } }
                            .disabled(model.loading || model.contents.isEmpty)
                    }
                }
            }
        }
    }
}
