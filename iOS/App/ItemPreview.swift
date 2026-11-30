import QuickLook
import SwiftUI

/// Which clip to preview, among the list it was opened from (swiped through in order).
struct PreviewRequest: Identifiable {
    var clips: [MobileClip]
    var startId: String
    var id: String { startId }
}

extension View {
    /// Opens the full-screen preview for a request.
    func itemPreview(_ request: Binding<PreviewRequest?>) -> some View {
        fullScreenCover(item: request) { ItemPreview(request: $0) }
    }
}

/// Tapping an item: the whole thing, full screen. Images and files in QuickLook (zoom, every
/// page of a PDF), text in full and selectable, a link with its address and Open. Swipe for the
/// next item; the toolbar copies, shares and has the rest of the item's menu.
struct ItemPreview: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let request: PreviewRequest
    @State private var currentId: String
    @State private var command: ClipCommand?

    init(request: PreviewRequest) {
        self.request = request
        _currentId = State(initialValue: request.startId)
    }

    /// The clips as the store has them now (one deleted meanwhile drops out).
    private var clips: [MobileClip] {
        request.clips.compactMap { model.store.state.clip($0.id) }
    }

    var body: some View {
        let clips = clips
        let current = clips.first { $0.id == currentId }
        NavigationStack {
            TabView(selection: $currentId) {
                ForEach(clips) { clip in
                    PreviewPage(clip: clip).tag(clip.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .background(Theme.canvas)
            .navigationTitle(current.map { $0.payload.label ?? $0.content.title ?? $0.kind.displayName } ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                if clips.count > 1, let index = clips.firstIndex(where: { $0.id == currentId }) {
                    ToolbarItem(placement: .principal) {
                        Text("\(index + 1) of \(clips.count)").font(.subheadline.weight(.semibold)).monospacedDigit()
                    }
                }
                if let current {
                    ToolbarItemGroup(placement: .bottomBar) {
                        Button { command = .copy } label: { Label("Copy", systemImage: ClipCommand.copy.symbol) }
                        Spacer()
                        Button { command = .share } label: { Label("Share", systemImage: ClipCommand.share.symbol) }
                        Spacer()
                        Menu {
                            ClipMenu(clip: current, canSend: model.isSignedIn && !model.needsPassword) { command = $0 }
                        } label: {
                            Label("More", systemImage: "ellipsis.circle")
                        }
                    }
                }
            }
            .modifier(OptionalClipCommands(clip: current, command: $command))
        }
        // Deleted here: the next one shows, or the preview closes after the last.
        .onChange(of: clips.map(\.id)) { _, ids in
            if ids.isEmpty { return dismiss() }
            if !ids.contains(currentId), let first = ids.first { currentId = first }
        }
    }
}

/// `clipCommands` for whichever clip shows; nothing while none does.
private struct OptionalClipCommands: ViewModifier {
    let clip: MobileClip?
    @Binding var command: ClipCommand?

    func body(content: Content) -> some View {
        if let clip {
            content.clipCommands(clip, command: $command)
        } else {
            content
        }
    }
}

/// One item, full size.
private struct PreviewPage: View {
    let clip: MobileClip

    var body: some View {
        switch clip.kind {
        case .image, .file:
            FilePreview(clip: clip)
        case .text, .richText:
            if case .link(let url) = clip.content, clip.hiddenKind == nil {
                LinkPreview(url: url, clip: clip)
            } else {
                TextPreviewPage(clip: clip)
            }
        }
    }
}

/// Text in full: selectable, monospaced for code, a hidden credential masked until shown.
private struct TextPreviewPage: View {
    let clip: MobileClip
    @State private var revealed = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.m) {
                PreviewCaption(clip: clip)
                text
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let hidden = clip.hiddenKind {
                    Button(revealed ? "Hide" : "Show \(hidden.inlineName)", systemImage: revealed ? "eye.slash" : "eye") {
                        withMotion { revealed.toggle() }
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(Theme.Space.l)
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder private var text: some View {
        let value = clip.payload.text ?? ""
        if let hidden = clip.hiddenKind, !revealed {
            Text(SensitiveText.masked(value, kind: hidden)).font(.body.monospaced())
        } else {
            switch clip.content {
            case .json(let pretty): Text(pretty).font(.callout.monospaced())
            case .command: Text(value).font(.callout.monospaced())
            default: Text(value).font(.body)
            }
        }
    }
}

/// A link: its site, the whole address, and a button to open it.
private struct LinkPreview: View {
    let url: URL
    let clip: MobileClip

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.Space.l) {
                ContentBadge(kind: clip.badgeKind, size: 72)
                    .padding(.top, Theme.Space.xxl)
                VStack(spacing: Theme.Space.xs) {
                    Text(url.host(percentEncoded: false) ?? url.absoluteString)
                        .font(.title2.weight(.semibold))
                        .multilineTextAlignment(.center)
                    Text(url.absoluteString)
                        .font(.callout)
                        .foregroundStyle(Theme.Tint.link)
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                }
                Link(destination: url) {
                    Label("Open", systemImage: "safari")
                }
                .buttonStyle(.prominent)
                .frame(maxWidth: 320)
                PreviewCaption(clip: clip)
            }
            .padding(Theme.Space.l)
            .frame(maxWidth: .infinity)
        }
    }
}

/// An image or files in QuickLook, downloaded first.
private struct FilePreview: View {
    @Environment(AppModel.self) private var model
    let clip: MobileClip
    @State private var urls: [URL]?
    @State private var error: String?

    var body: some View {
        Group {
            if let urls, !urls.isEmpty {
                QuickLookView(urls: urls)
            } else if let error {
                EmptyState(symbol: "exclamationmark.triangle.fill", tint: Theme.Tint.warning, title: "Can't open this item",
                           message: error)
            } else if urls != nil {
                EmptyState(symbol: "doc", tint: .secondary, title: "Nothing to show",
                           message: "This item's files weren't synced.")
            } else {
                ProgressView("Loading…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: clip.id) {
            do {
                urls = try await model.previewFiles(of: clip)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

/// Where and when it was copied, under the content.
private struct PreviewCaption: View {
    let clip: MobileClip

    var body: some View {
        Text([clip.payload.sourceName, clip.lastCopiedAt.formatted(date: .abbreviated, time: .shortened)]
            .compactMap { $0 }.joined(separator: " · "))
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// QuickLook inside SwiftUI: pinch to zoom, every page of a PDF, swipe between several files.
struct QuickLookView: UIViewControllerRepresentable {
    let urls: [URL]

    func makeCoordinator() -> Coordinator { Coordinator(urls: urls) }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {
        guard context.coordinator.urls != urls else { return }
        context.coordinator.urls = urls
        controller.reloadData()
    }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var urls: [URL]
        init(urls: [URL]) { self.urls = urls }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { urls.count }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            urls[index] as NSURL
        }
    }
}
