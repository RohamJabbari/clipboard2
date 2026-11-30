import ImageIO
import QuickLook
import QuickLookThumbnailing
import SwiftUI
import UniformTypeIdentifiers

// What's being shared, page by page: text, links, real thumbnails of images and documents (a
// PDF's first page, QuickLook thumbnails for the rest), and a full preview on tap with every page
// and pinch zoom. Thumbnails are downsampled to the size shown, so ten photos stay well inside the
// share extension's memory limit (about 120 MB).

/// One page of the preview carousel.
nonisolated enum SharePreviewItem: Identifiable, Sendable {
    case text(String)
    case link(URL)
    case image(URL)
    case file(URL)

    var id: String {
        switch self {
        case .text(let text): "t:\(text.hashValue)"
        case .link(let url): "l:" + url.absoluteString
        case .image(let url), .file(let url): "f:" + url.path
        }
    }

    /// The file QuickLook opens; nil for text and links.
    var previewURL: URL? {
        switch self {
        case .image(let url), .file(let url): url
        case .text, .link: nil
        }
    }

    var accessibilityName: String {
        switch self {
        case .text: "Text"
        case .link(let url): "Link, \(url.host() ?? url.absoluteString)"
        case .image: "Image"
        case .file(let url):
            "\(UTType(filenameExtension: url.pathExtension)?.localizedDescription ?? "File"), \(url.lastPathComponent)"
        }
    }

    /// The pages for what was shared: each file of a file clip gets its own. Images are written
    /// to a temporary file once, so thumbnails and QuickLook read them from disk.
    static func items(for contents: [IncomingContent]) -> [SharePreviewItem] {
        contents.flatMap { content -> [SharePreviewItem] in
            switch content {
            case .text(let text): [.text(text)]
            case .url(let url): [.link(url)]
            case .image(let data): temporaryFile(for: data).map { [.image($0)] } ?? []
            case .files(let urls): urls.map(SharePreviewItem.file)
            }
        }
    }

    private static func temporaryFile(for data: Data) -> URL? {
        let type = CGImageSourceCreateWithData(data as CFData, nil).flatMap(CGImageSourceGetType).map { UTType($0 as String) }
        let ext = type??.preferredFilenameExtension ?? "png"
        let url = FileManager.default.temporaryDirectory.appending(path: "share-\(UUID().uuidString).\(ext)")
        return (try? data.write(to: url, options: .atomic)) == nil ? nil : url
    }
}

/// Downsampled thumbnails: ImageIO for images, QuickLook for documents (PDFs show their first page).
nonisolated enum PreviewThumbnails {
    static func make(for item: SharePreviewItem, side: CGFloat, scale: CGFloat) async -> UIImage? {
        switch item {
        case .image(let url):
            if let image = downsample(url, maxPixels: side * scale) { return image }
            return await quickLook(url, side: side, scale: scale)
        case .file(let url): return await quickLook(url, side: side, scale: scale)
        case .text, .link: return nil
        }
    }

    static func downsample(_ url: URL, maxPixels: CGFloat) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(Int(maxPixels), 1),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map(UIImage.init(cgImage:))
    }

    static func quickLook(_ url: URL, side: CGFloat, scale: CGFloat) async -> UIImage? {
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: side, height: side), scale: scale,
                                                   representationTypes: [.thumbnail, .icon])
        return try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).uiImage
    }
}

/// The carousel: swipe between pages, a page indicator and "2 of 5"; tapping an image or a
/// document opens it in QuickLook.
struct SharePreviewCarousel: View {
    let items: [SharePreviewItem]
    @State private var page = 0
    @State private var preview: PreviewRequest?

    struct PreviewRequest: Identifiable {
        var urls: [URL]
        var index: Int
        var id: Int { index }
    }

    var body: some View {
        VStack(spacing: 8) {
            TabView(selection: $page) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    SharePreviewPage(item: item, position: position(index)) { open(item) }
                        .tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: items.count > 1 ? .always : .never))
            .indexViewStyle(.page(backgroundDisplayMode: .always))
            .frame(height: 240)
            if items.count > 1 {
                Text(position(page))
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
                    .animation(.snappy, value: page)
                    .accessibilityHidden(true)
            }
        }
        .sheet(item: $preview) { request in
            QuickLookPreview(urls: request.urls, index: request.index)
                .ignoresSafeArea()
        }
    }

    private func position(_ index: Int) -> String { "\(index + 1) of \(items.count)" }

    private func open(_ item: SharePreviewItem) {
        let urls = items.compactMap(\.previewURL)
        guard let url = item.previewURL, let index = urls.firstIndex(of: url) else { return }
        preview = PreviewRequest(urls: urls, index: index)
    }
}

/// One page: the text, the link, or the thumbnail with the file's name.
struct SharePreviewPage: View {
    let item: SharePreviewItem
    let position: String
    let open: () -> Void
    @Environment(\.displayScale) private var scale
    @State private var thumbnail: UIImage?
    @State private var loading = true

    /// Thumbnails are made at this many points on the long side.
    static let thumbnailSide: CGFloat = 260

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.bottom, 28)   // room for the page dots
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(item.accessibilityName), \(position)")
            .accessibilityHint(item.previewURL == nil ? "" : "Opens a full preview")
            .accessibilityAddTraits(item.previewURL == nil ? [] : .isButton)
            .accessibilityAction { if item.previewURL != nil { open() } }
    }

    @ViewBuilder private var content: some View {
        switch item {
        case .text(let text):
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.s) {
                    ContentBadge(kind: .content(ClipContent.classify(text)), size: 28)
                    Text(text)
                        .font(.body)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Theme.Space.m)
            }
            .card()
        case .link(let url):
            VStack(spacing: Theme.Space.s) {
                ContentBadge(kind: .content(.link(url)), size: 56)
                Text(url.host() ?? url.absoluteString)
                    .font(.headline)
                Text(url.absoluteString)
                    .font(.footnote)
                    .foregroundStyle(Theme.Tint.link)
                    .lineLimit(3)
                    .multilineTextAlignment(.center)
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .card()
        case .image(let url), .file(let url):
            Button(action: open) {
                VStack(spacing: 6) {
                    thumbnailView
                    if case .file = item {
                        Text(url.lastPathComponent)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
            .buttonStyle(.plain)
            .task(id: item.id) {
                thumbnail = await PreviewThumbnails.make(for: item, side: Self.thumbnailSide, scale: scale)
                loading = false
            }
        }
    }

    @ViewBuilder private var thumbnailView: some View {
        if let thumbnail {
            Image(uiImage: thumbnail)
                .resizable()
                .scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous).strokeBorder(Theme.hairline))
                .shadow(color: .black.opacity(0.15), radius: 6, y: 3)
                .transition(.opacity)
        } else if loading {
            ProgressView()
        } else {
            ContentBadge(kind: .file(item.previewURL?.lastPathComponent), size: 72)
        }
    }
}

/// QuickLook for the shared files: every page of a document, pinch to zoom, swipe between files.
struct QuickLookPreview: UIViewControllerRepresentable {
    let urls: [URL]
    let index: Int
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator { Coordinator(urls: urls) }

    func makeUIViewController(context: Context) -> UINavigationController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        controller.currentPreviewItemIndex = index
        let dismiss = dismiss
        controller.navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { _ in dismiss() })
        return UINavigationController(rootViewController: controller)
    }

    func updateUIViewController(_ controller: UINavigationController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let urls: [URL]
        init(urls: [URL]) { self.urls = urls }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { urls.count }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            urls[index] as NSURL
        }
    }
}
