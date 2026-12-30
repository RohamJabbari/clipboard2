import QuickLook
import SwiftUI

/// Which clip to preview, among the list it was opened from (swiped through in order).
struct PreviewRequest: Identifiable {
    var clips: [MobileClip]
    var startId: String
    var id: String { startId }
}

extension View {
    /// Opens an item full screen for a request: it grows out of its row, and goes back into it when
    /// closed or dragged down (iOS 18 and later).
    func itemPreview(_ request: Binding<PreviewRequest?>) -> some View {
        modifier(ItemPreviewHost(request: request))
    }

    /// Where an item grows from.
    func previewSource(_ id: String) -> some View { modifier(PreviewSource(id: id)) }
}

/// Ties a row to the item opened from it.
@Observable
final class PreviewZoom {
    let space: Namespace.ID
    init(space: Namespace.ID) { self.space = space }
}

private struct ItemPreviewHost: ViewModifier {
    @Binding var request: PreviewRequest?
    @Namespace private var space

    func body(content: Content) -> some View {
        content
            .environment(PreviewZoom(space: space))
            .fullScreenCover(item: $request) { ItemPreview(request: $0, zoom: space) }
    }
}

private struct PreviewSource: ViewModifier {
    @Environment(PreviewZoom.self) private var zoom: PreviewZoom?
    let id: String

    func body(content: Content) -> some View {
        if #available(iOS 18, *), let zoom {
            content.matchedTransitionSource(id: id, in: zoom.space) { $0.background(Theme.page) }
        } else {
            content
        }
    }
}

private extension View {
    @ViewBuilder func zooms(from id: String, in space: Namespace.ID?) -> some View {
        if #available(iOS 18, *), let space {
            navigationTransition(.zoom(sourceID: id, in: space))
        } else {
            self
        }
    }
}

/// Tapping an item: the whole thing, full screen. A picture to pinch, pan and double-tap, a PDF
/// with its pages, other files in QuickLook, text in full and selectable, a link with its address.
/// Swipe sideways for the next item, drag down to close. At the bottom, the likely next step as the
/// sign (into the app it belongs in, open a link, else copy) and the rest as words.
struct ItemPreview: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let request: PreviewRequest
    var zoom: Namespace.ID?
    @State private var currentId: String
    @State private var command: ClipCommand?

    init(request: PreviewRequest, zoom: Namespace.ID? = nil) {
        self.request = request
        self.zoom = zoom
        _currentId = State(initialValue: request.startId)
    }

    /// The clips as the store has them now (one deleted meanwhile drops out).
    private var clips: [MobileClip] {
        request.clips.compactMap { model.store.state.clip($0.id) }
    }

    var body: some View {
        let clips = clips
        let current = clips.first { $0.id == currentId }
        VStack(spacing: 0) {
            top(clips)
            if let current {
                UploadStatusBanner(state: model.uploadState(of: current)) { model.retryUpload([current]) }
            }
            // Not a paged TabView: its first swipe stops halfway between two items (iOS 27).
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 0) {
                    ForEach(clips) { clip in
                        PreviewPage(clip: clip).containerRelativeFrame([.horizontal, .vertical])
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: Binding(get: { currentId }, set: { if let id = $0 { currentId = id } }))
            if let current { bottom(current) }
        }
        .background(Theme.page)
        .clipCommands(current.map { [$0] } ?? [], command: $command)
        .toast(model.notice?.text, isWarning: model.notice?.isWarning == true)
        .sensoryFeedback(.selection, trigger: currentId)
        .zooms(from: currentId, in: zoom)
        // Deleted here: the next one shows, or the preview closes after the last.
        .onChange(of: clips.map(\.id)) { _, ids in
            if ids.isEmpty { return dismiss() }
            if !ids.contains(currentId), let first = ids.first { currentId = first }
        }
    }

    private func top(_ clips: [MobileClip]) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Button("Close") { dismiss() }
                .buttonStyle(.word)
                .keyboardShortcut(.cancelAction)
            Spacer()
            if clips.count > 1, let index = clips.firstIndex(where: { $0.id == currentId }) {
                Text("\(index + 1) of \(clips.count)")
                    .font(.sign(17, bold: false, relativeTo: .subheadline))
                    .monospacedDigit()
                    .foregroundStyle(Theme.soft)
                    .contentTransition(.numericText())
                    .motion(Motion.quick, value: index)
            }
        }
        .padding(.horizontal, Theme.Space.edge)
    }

    /// The likely next step as the sign: into the app the item belongs in, or open the link, or copy.
    private func bottom(_ clip: MobileClip) -> some View {
        let next = AppActions.main(of: clip) ?? AppActions.of(clip).first { if case .openLink = $0 { true } else { false } }
        return VStack(spacing: Theme.Space.xs) {
            Button(next?.title ?? "Copy") { command = next.map(ClipCommand.app) ?? .copy }
                .buttonStyle(.sign)
                .contentTransition(.opacity)
                .motion(Motion.quick, value: next)
            HStack {
                if next != nil {
                    Button("Copy") { command = .copy }
                    Spacer()
                }
                Button("Share") { command = .share }
                Spacer()
                Button(clip.isSaved ? "Move" : "Save") { command = .save }
                Spacer()
                Menu {
                    ClipMenu(clip: clip) { command = $0 }
                } label: {
                    Text("More")
                        .font(Theme.Font.word)
                        .foregroundStyle(Theme.accent)
                        .frame(minWidth: 44, minHeight: 48)
                        .contentShape(.rect)
                }
            }
            .buttonStyle(.word)
        }
        .padding(.horizontal, Theme.Space.edge)
        .padding(.top, Theme.Space.s)
        .frame(maxWidth: 760)
        .frame(maxWidth: .infinity)
        .background(Theme.page)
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
                    Button(revealed ? "Hide" : "Show \(hidden.inlineName)") {
                        withMotion { revealed.toggle() }
                    }
                    .buttonStyle(.word)
                }
            }
            .padding(.horizontal, Theme.Space.edge)
            .padding(.vertical, Theme.Space.l)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
        // A bounce would take the drag down that closes the item.
        .scrollBounceBehavior(.basedOnSize)
    }

    @ViewBuilder private var text: some View {
        let value = clip.payload.text ?? ""
        if let hidden = clip.hiddenKind, !revealed {
            Text(SensitiveText.masked(value, kind: hidden)).font(.body.monospaced())
        } else {
            switch clip.content {
            case .json(let pretty): Text(pretty).font(.callout.monospaced())
            case .command: Text(value).font(.callout.monospaced())
            case .color(let color):
                VStack(alignment: .leading, spacing: Theme.Space.l) {
                    Rectangle().fill(color.swiftUIColor).frame(height: 260)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.picture, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.picture, style: .continuous).strokeBorder(Theme.line))
                        .accessibilityHidden(true)
                    Text(color.hex).font(Theme.Font.title)
                    Text("\(color.cssRGB)\nHSL \(color.hsl)").font(.callout.monospaced()).foregroundStyle(Theme.soft)
                }
            // A few words stand large; anything longer is there to be read.
            default: Text(value).font(value.count <= 120 ? .sign(30, relativeTo: .title) : .body)
            }
        }
    }
}

/// A link: its site in large words and the whole address.
private struct LinkPreview: View {
    let url: URL
    let clip: MobileClip

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.m) {
                PreviewCaption(clip: clip)
                Text(url.host(percentEncoded: false) ?? url.absoluteString)
                    .font(Theme.Font.title)
                Text(url.absoluteString)
                    .font(.body)
                    .foregroundStyle(Theme.Tint.link)
                    .textSelection(.enabled)
            }
            .padding(.horizontal, Theme.Space.edge)
            .padding(.vertical, Theme.Space.l)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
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
                EmptyState(title: "Can't open this item",
                           message: error)
            } else if urls != nil {
                EmptyState(title: "Nothing to show",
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
                Text("Loading…")
                    .font(Theme.Font.word)
                    .padding(Theme.Space.m)
                    .background(Theme.page)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func fileBar(_ urls: [URL]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.xl) {
                ForEach(urls.indices, id: \.self) { index in
                    let name = urls[index].lastPathComponent
                    Button {
                        withMotion { shown = index }
                    } label: {
                        Text(name)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 220)
                    }
                    .buttonStyle(.word(index == shown ? Theme.ink : Theme.soft))
                    .accessibilityAddTraits(index == shown ? .isSelected : [])
                }
            }
            .padding(.horizontal, Theme.Space.edge)
        }
        .background(Theme.page)
    }
}

/// Where and when it was copied, under the content.
private struct PreviewCaption: View {
    let clip: MobileClip

    var body: some View {
        Text(clip.originAndTime)
            .font(.caption)
            .foregroundStyle(Theme.soft)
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
