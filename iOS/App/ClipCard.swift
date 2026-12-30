import SwiftUI

// How a clip looks in Copies and Saved: the copy itself in large words and a quiet line of where
// it came from, set by what the text is (a link shows its site, code is monospaced, a colour its
// swatch, a credential stays hidden), images as a wide picture and files by name and type.

/// Rows ask for their content on every render; classifying once per content hash keeps that cheap.
enum ClipContentCache {
    private static var cache: [String: ClipContent] = [:]

    static func content(of clip: MobileClip) -> ClipContent {
        guard clip.kind.isTextual, let text = clip.payload.text else { return .plain }
        let key = clip.payload.contentHash.isEmpty ? clip.id : clip.payload.contentHash
        if let cached = cache[key] { return cached }
        let content = ClipContent.classify(text)
        if cache.count > 2_000 { cache.removeAll() }
        cache[key] = content
        return content
    }
}

extension MobileClip {
    var content: ClipContent { ClipContentCache.content(of: self) }

    /// A confidently recognised credential: hidden in lists, like on the Mac.
    var hiddenKind: SensitiveText.Kind? {
        guard payload.label == nil, case .sensitive(let kind) = content, kind.isConfident else { return nil }
        return kind
    }

    var fileNames: [String] {
        if let local = localFiles { return local.map(\.name) }
        if let blobs = payload.fileBlobs { return blobs.map(\.name) }
        return (payload.files ?? []).map { URL(filePath: $0).lastPathComponent }
    }

    /// The title as a list shows it: a hidden credential masked, files by name.
    var listTitle: String {
        if let hiddenKind, let text = payload.text { return SensitiveText.masked(text, kind: hiddenKind) }
        if kind == .file, payload.label == nil, let first = fileNames.first {
            return fileNames.count > 1 ? "\(first) and \(fileNames.count - 1) more" : first
        }
        return title
    }

    /// Where it was copied: the app, and the device when that wasn't this iPhone
    /// ("Google Chrome on Roham's MacBook Pro"); nil when neither is known.
    var origin: String? {
        let device = payload.copiedElsewhere(than: .thisPhone)
        switch (payload.sourceName, device) {
        case let (source?, device?): return "\(source) on \(device)"
        case let (nil, device?): return "On \(device)"
        case let (source?, nil): return source
        case (nil, nil): return nil
        }
    }

    /// A preview's heading: the label, what the text is ("Link"), or the file's name.
    var previewTitle: String {
        payload.label ?? content.title ?? (kind == .file ? listTitle : kind.displayName)
    }

    /// The origin and the full time, for previews.
    var originAndTime: String {
        [origin, lastCopiedAt.formatted(date: .abbreviated, time: .shortened)].compactMap { $0 }.joined(separator: " · ")
    }

    var accessibilityDescription: String {
        let what: String = switch kind {
        case .image: "Image"
        case .file: "File, \(listTitle)"
        case .text, .richText:
            if let hiddenKind { "Hidden \(hiddenKind.inlineName)" } else { (content.title.map { "\($0), " } ?? "") + listTitle }
        }
        var parts = [what]
        if let label = payload.label, kind != .text, kind != .richText { parts.append("label \(label)") }
        if let origin { parts.append("from \(origin)") }
        parts.append(lastCopiedAt.formatted(.relative(presentation: .named)))
        if isSaved { parts.append("saved") }
        return parts.joined(separator: ", ")
    }
}

/// The picture of a clip in a row: it fills its strip; a document shows its whole first page.
private struct ClipStrip: View {
    let clip: MobileClip
    let image: UIImage
    let height: CGFloat

    private var isPage: Bool {
        clip.kind == .file && clip.fileNames.first.map { $0.lowercased().hasSuffix(".pdf") } == true
    }

    var body: some View {
        Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .overlay(alignment: .leading) {
                if isPage {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .overlay(Rectangle().strokeBorder(Theme.line))
                } else {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: isPage ? 0 : Theme.Radius.picture, style: .continuous))
    }
}

/// One clip in Copies. The parent handles taps and menus.
struct ClipCard: View {
    @Environment(AppModel.self) private var model
    let clip: MobileClip
    var query = ""
    var isNewest = false

    private var titleFont: Font { isNewest ? Theme.Font.heading : Theme.Font.rowTitle }
    private var codeFont: Font { isNewest ? .title3.monospaced() : .callout.monospaced() }

    var body: some View {
        ClipThumbnail(clip: clip) { image in
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                if let image { ClipStrip(clip: clip, image: image, height: isNewest ? 220 : 150) }
                VStack(alignment: .leading, spacing: 3) {
                    titleView
                    ClipDetail(clip: clip)
                }
            }
        }
        .padding(.vertical, isNewest ? Theme.Space.s : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(clip.accessibilityDescription + model.uploadState(of: clip).spoken)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Opens it")
    }

    @ViewBuilder private var titleView: some View {
        let title = clip.listTitle
        switch clip.content {
        case .link(let url) where clip.payload.label == nil:
            VStack(alignment: .leading, spacing: 1) {
                Text(SearchHighlight.text(url.host(percentEncoded: false) ?? title, query: query))
                    .font(titleFont)
                    .lineLimit(1)
                Text(SearchHighlight.text(title, query: query))
                    .font(.subheadline)
                    .foregroundStyle(Theme.Tint.link)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        case .json, .command:
            Text(SearchHighlight.text(title, query: query))
                .font(codeFont)
                .lineLimit(clip.payload.label == nil ? 3 : 1)
        case .color(let color):
            HStack(spacing: Theme.Space.m) {
                Swatch(color: color, size: isNewest ? 64 : 40)
                Text(color.hex).font(titleFont)
            }
        default:
            Text(SearchHighlight.text(title, query: query))
                .font(titleFont)
                .lineLimit(clip.kind.isTextual && clip.payload.label == nil ? (isNewest ? 5 : 3) : 1)
        }
    }
}

/// A copied colour.
struct Swatch: View {
    let color: RGBColor
    let size: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: Theme.Radius.picture, style: .continuous)
            .fill(color.swiftUIColor)
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.picture, style: .continuous).strokeBorder(Theme.line))
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// The quiet line under a copy: what it is where that isn't plain to see, where it came from, when,
/// and whether it's saved or still waiting to upload.
private struct ClipDetail: View {
    @Environment(AppModel.self) private var model
    let clip: MobileClip

    var body: some View {
        text
            .font(Theme.Font.rowSubtitle)
            .foregroundStyle(Theme.soft)
            .lineLimit(1)
    }

    private var text: Text {
        var parts: [Text] = []
        if let hiddenKind = clip.hiddenKind {
            parts.append(Text("Hidden \(hiddenKind.inlineName)").foregroundStyle(Theme.Tint.warning))
        } else if clip.payload.label != nil, let preview = clip.payload.preview, !preview.isEmpty {
            // Labelled: the label is the title, the value goes underneath.
            parts.append(Text(preview))
        } else if clip.kind == .file {
            if let kind = FileKind.name(of: clip.fileNames.first) { parts.append(Text(kind)) }
            if let size = clip.payload.byteCount ?? clip.localFiles?.reduce(0, { $0 + $1.size }) {
                parts.append(Text(size.formatted(.byteCount(style: .file))))
            }
        }
        switch model.uploadState(of: clip) {
        case .uploaded: break
        case .waiting: parts.append(Text("Waiting to upload"))
        case .failed: parts.append(Text("Not uploaded").foregroundStyle(Theme.Tint.warning))
        }
        parts.append(Text(clip.lastCopiedAt.shortRelative))
        if let origin = clip.origin { parts.append(Text(origin)) }
        if clip.isSaved { parts.append(Text("Saved").foregroundStyle(Theme.Tint.done)) }
        return parts.dropFirst().reduce(parts[0]) { $0 + Text(", ") + $1 }
    }
}

/// One clip on one line (Saved): the title, and beside it only how old it is.
struct SlimClipRow: View {
    @Environment(AppModel.self) private var model
    let clip: MobileClip
    var query = ""

    var body: some View {
        HStack(spacing: Theme.Space.m) {
            if case .color(let color) = clip.content { Swatch(color: color, size: 28) }
            VStack(alignment: .leading, spacing: 2) {
                Text(SearchHighlight.text(clip.listTitle, query: query))
                    .font(Theme.Font.rowTitle)
                    .lineLimit(1)
                ClipDetail(clip: clip)
            }
            Spacer(minLength: 0)
            ClipThumbnail(clip: clip) { image in
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 52, height: 40)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.picture, style: .continuous))
                }
            }
        }
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(clip.accessibilityDescription + model.uploadState(of: clip).spoken)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Opens it")
    }
}

/// The long-press preview: a picture large and at its own shape (the full image once it's here,
/// a file's first page), or more of the text.
struct ClipPreview: View {
    let clip: MobileClip

    var body: some View {
        if ClipThumbnails.hasPicture(clip) {
            VStack(alignment: .leading, spacing: 0) {
                HoldPicture(clip: clip)
                header.padding(Theme.Space.m)
            }
            .frame(width: HoldPicture.width)
            .background(Theme.page)
        } else {
            VStack(alignment: .leading, spacing: Theme.Space.m) {
                header
                if clip.kind == .file {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(clip.fileNames.prefix(8), id: \.self) { name in
                            Text(name)
                                .font(.subheadline)
                                .lineLimit(1)
                        }
                    }
                } else {
                    previewText
                }
            }
            .padding(Theme.Space.l)
            .frame(width: 340, alignment: .leading)
            .background(Theme.page)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(clip.previewTitle)
                .font(Theme.Font.rowTitle)
                .lineLimit(1)
            Text(clip.originAndTime)
                .font(.caption)
                .foregroundStyle(Theme.soft)
        }
    }

    @ViewBuilder private var previewText: some View {
        if let hidden = clip.hiddenKind, let text = clip.payload.text {
            Text(SensitiveText.masked(text, kind: hidden)).font(.body.monospaced())
        } else {
            let text = String((clip.payload.text ?? "").prefix(1200))
            switch clip.content {
            case .json(let pretty):
                Text(String(pretty.prefix(1200))).font(.footnote.monospaced())
            case .command:
                Text(text).font(.callout.monospaced())
            case .color(let color):
                HStack(spacing: Theme.Space.m) {
                    Swatch(color: color, size: 56)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(color.hex).font(.headline.monospaced())
                        Text(color.cssRGB).font(.caption.monospaced()).foregroundStyle(Theme.soft)
                        Text("HSL \(color.hsl)").font(.caption.monospaced()).foregroundStyle(Theme.soft)
                    }
                }
            default:
                Text(text).font(.body).lineLimit(14)
            }
        }
    }
}

/// The picture in a hold preview: the thumbnail at once, swapped for the full image when that's
/// ready, sized to the picture's own shape.
private struct HoldPicture: View {
    static let width: CGFloat = 360
    private static let maxHeight: CGFloat = 520

    @Environment(AppModel.self) private var model: AppModel?
    let clip: MobileClip
    @State private var full: UIImage?

    var body: some View {
        ClipThumbnail(clip: clip) { thumb in
            if let image = full ?? thumb {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: Self.width, height: height(of: image))
                    .background(Color.black.opacity(0.04))
            } else {
                ProgressView().frame(width: Self.width, height: 200)
            }
        }
        .task(id: clip.id) {
            guard clip.kind == .image, let model, let url = try? await model.imageFile(of: clip) else { return }
            full = await Task.detached(priority: .userInitiated) { UIImage(contentsOfFile: url.path)?.preparingForDisplay() }.value
        }
    }

    private func height(of image: UIImage) -> CGFloat {
        let w = CGFloat(clip.payload.imageWidth ?? 0), h = CGFloat(clip.payload.imageHeight ?? 0)
        let ratio = w > 0 && h > 0 ? h / w : image.size.height / max(image.size.width, 1)
        return min(Self.maxHeight, Self.width * ratio)
    }
}
