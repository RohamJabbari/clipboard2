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

/// Tapping an item: the whole thing, full screen. A picture to pinch, pan and double-tap, a PDF
/// with its pages, other files in QuickLook, text in full and selectable, a link with its address
/// and Open. Swipe for the next item; the toolbar copies, shares and has the rest of the menu.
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
            .safeAreaInset(edge: .top, spacing: 0) {
                if let current {
                    UploadStatusBanner(state: model.uploadState(of: current)) { model.retryUpload([current]) }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let current, let action = AppActions.main(of: current) {
                    Button(action.title, systemImage: action.symbol) { command = .app(action) }
                        .buttonStyle(.prominent)
                        .frame(maxWidth: 420)
                        .padding(.horizontal, Theme.Space.l)
                        .padding(.vertical, Theme.Space.s)
                }
            }
            .navigationTitle(current.map(\.previewTitle) ?? "")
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
                            ClipMenu(clip: current) { command = $0 }
                        } label: {
                            Label("More", systemImage: "ellipsis.circle")
                        }
                    }
                }
            }
            .clipCommands(current.map { [$0] } ?? [], command: $command)
        }
        // Deleted here: the next one shows, or the preview closes after the last.
        .onChange(of: clips.map(\.id)) { _, ids in
            if ids.isEmpty { return dismiss() }
            if !ids.contains(currentId), let first = ids.first { currentId = first }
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

/// An image or files, downloaded first: a picture zooms and pans, a PDF pages through, other
/// files open in QuickLook. Several files: a bar of their names to switch between them.
private struct FilePreview: View {
    @Environment(AppModel.self) private var model
    let clip: MobileClip
    @State private var urls: [URL]?
    @State private var shown = 0
    @State private var error: String?

    var body: some View {
        Group {
            if let urls, urls.indices.contains(shown) {
                FileViewer(url: urls[shown])
                    .id(urls[shown])
                    .safeAreaInset(edge: .top, spacing: 0) {
                        if urls.count > 1 { fileBar(urls) }
                    }
            } else if let error {
                EmptyState(symbol: "exclamationmark.triangle.fill", tint: Theme.Tint.warning, title: "Can't open this item",
                           message: error)
            } else if urls != nil {
                EmptyState(symbol: "doc", tint: .secondary, title: "Nothing to show",
                           message: "This item's files weren't synced.")
            } else {
                loading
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

    /// While it downloads: the thumbnail, so there's something to look at straight away.
    private var loading: some View {
        ClipThumbnail(clip: clip) { image in
            ZStack {
                if let image {
                    Image(uiImage: image).resizable().scaledToFit().opacity(0.6)
                }
                ProgressView("Loading…")
                    .padding(Theme.Space.l)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func fileBar(_ urls: [URL]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.s) {
                ForEach(urls.indices, id: \.self) { index in
                    let name = urls[index].lastPathComponent
                    Button {
                        withMotion { shown = index }
                    } label: {
                        Label(name, systemImage: ContentBadge.fileSymbol(for: name))
                            .lineLimit(1)
                            .frame(maxWidth: 200)
                    }
                    .buttonStyle(.bordered)
                    .tint(index == shown ? .accentColor : .secondary)
                    .accessibilityAddTraits(index == shown ? .isSelected : [])
                }
            }
            .padding(.horizontal, Theme.Space.l)
            .padding(.vertical, Theme.Space.s)
        }
        .background(.bar)
    }
}

/// Where and when it was copied, under the content.
private struct PreviewCaption: View {
    let clip: MobileClip

    var body: some View {
        Text(clip.originAndTime)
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
