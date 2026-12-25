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
    /// Stored, but not everything went out: the sheet stays to say so, then closes on Done.
    private(set) var finished = false
    var save = false
    var label = ""
    var destination: SaveDestination
    var sendTo: Set<String> = []
    var error: String?
    /// Stored here and not uploaded yet: when it will be.
    private(set) var notice: String?
    private let saver: QuickSave
    var store: MobileStore { saver.store }
    var session: MobileSession? { saver.session }

    /// How long the sheet waits for the upload before closing anyway (the app finishes it).
    static let pushTimeout: Duration = .seconds(15)

    init(providers: [NSItemProvider], finish: @escaping ((any Error)?) -> Void) {
        let saver = QuickSave.live()
        self.saver = saver
        self.providers = providers
        self.finish = finish
        destination = .personalRoot(saver.spaceId)
        Task { await load() }
    }

    var spaceId: String { saver.spaceId }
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
        error = nil
        defer { working = false }
        let chosen = targets.filter { sendTo.contains($0.id) }
        let placements = Destinations.placements(personalSpaceId: spaceId, save: SaveOptions(save: save, label: label),
                                                 destination: save ? destination : nil, targets: chosen)
        var clips: [MobileClip] = []
        do {
            for content in contents { clips += try await store.add(content, placements: placements) }
        } catch {
            Log.store.error("Share failed: \(String(describing: error), privacy: .public)")
            self.error = error.localizedDescription
            return
        }
        let outcome = await saver.upload(clips, within: Self.pushTimeout)
        let failures = store.takeSendFailures(personalSpaceId: spaceId)
        guard failures.isEmpty else {
            error = failures.joined(separator: "\n")
            finished = true
            return
        }
        notice = Self.notice(for: outcome)
        guard notice == nil else {
            finished = true
            return
        }
        finish(nil)
    }

    /// What to say before closing; nil when there's nothing more to know (signed out, the footer
    /// says it already).
    static func notice(for outcome: QuickSave.Outcome) -> String? {
        switch outcome {
        case .uploaded, .signedOut: nil
        case .waiting: "Saved on this iPhone. It isn't uploaded yet: open Clipboard2 to finish."
        case .signInAgain: "Saved on this iPhone. Sign in again in Clipboard2 to sync it."
        }
    }
}

struct ShareView: View {
    @Bindable var model: ShareModel

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if model.loading {
                        SkeletonRow()
                            .frame(maxWidth: .infinity, minHeight: 120)
                    } else if model.previews.isEmpty {
                        EmptyState(symbol: "questionmark.square.dashed", tint: .secondary, title: "Nothing to Keep",
                                   message: "Clipboard2 keeps text, links, images and files.")
                    } else {
                        SharePreviewCarousel(items: model.previews)
                    }
                }
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                .listRowBackground(Color.clear)

                Section {
                    Toggle(isOn: $model.save.animation(Motion.quick)) {
                        TileLabel("Save", symbol: "bookmark.fill", tint: Theme.Tint.saved)
                    }
                    if model.save {
                        TextField("Label (optional)", text: $model.label)
                        if model.destinations.count > 1 {
                            NavigationLink {
                                SaveDestinationPicker(destinations: model.destinations, selection: $model.destination)
                            } label: {
                                LabeledContent {
                                    Text(model.destination.title)
                                } label: {
                                    TileLabel("Location", symbol: model.destination.isGroup ? "person.2.fill" : "folder.fill",
                                              tint: model.destination.isGroup ? Theme.Tint.group : Theme.Tint.folder)
                                }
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
                            LabeledContent {
                                Text(SendTargetPicker.summary(of: model.sendTo, in: model.targets) ?? "None")
                            } label: {
                                TileLabel("Send To", symbol: "paperplane.fill", tint: Theme.Tint.group)
                            }
                        }
                    } footer: {
                        Text(model.footer)
                    }
                }
                if let notice = model.notice {
                    Section {
                        Label(notice, systemImage: "icloud.and.arrow.up")
                            .foregroundStyle(.secondary)
                    }
                }
                if let error = model.error {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(Theme.Tint.danger)
                    }
                }
            }
            .motion(Motion.quick, value: model.error)
            .motion(Motion.quick, value: model.notice)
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
                            .fontWeight(.semibold)
                            .disabled(model.loading || model.contents.isEmpty)
                    }
                }
            }
        }
    }
}
