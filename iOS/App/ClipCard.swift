import SwiftUI

// How a clip looks in Copies and Saved: a card with the Mac row's badge, title and "App · 5m"
// line, styled by what the text is (a link shows its site, code is monospaced, a colour its
// swatch, a credential stays hidden), images as a wide thumbnail and files by name and type.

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

    var badgeKind: ContentBadge.Kind {
        switch kind {
        case .image: .image(ThumbnailCache.image(at: thumbnailFile))
        case .file: .file(fileNames.first)
        case .text, .richText: .content(content)
        }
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

/// One clip as a card. The parent handles taps and menus.
struct ClipCard: View {
    @Environment(AppModel.self) private var model
    let clip: MobileClip
    var query = ""
    /// Leaves room for this button at the bottom; the row lays the real one over it.
    var action: AppAction?

    var body: some View {
        ClipThumbnail(clip: clip) { image in
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                if let image { imagePreview(image) }
                HStack(alignment: .center, spacing: Theme.Space.m) {
                    if image == nil { ContentBadge(kind: clip.badgeKind) }
                    VStack(alignment: .leading, spacing: 3) {
                        titleView
                        subtitleLine
                    }
                    Spacer(minLength: 0)
                    trailingMarkers
                }
                if let action { AppActionButton(action: action) {}.hidden() }
            }
        }
        .padding(Theme.Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
        .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(clip.accessibilityDescription + model.uploadState(of: clip).spoken)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Opens it")
    }

    /// A picture fills the strip; a document shows its whole first page, on a backdrop.
    private func imagePreview(_ image: UIImage) -> some View {
        let page = clip.kind == .file && clip.fileNames.first.map { $0.lowercased().hasSuffix(".pdf") } == true
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
        return (page ? Theme.canvas : Color.clear)
            .frame(maxWidth: .infinity)
            .frame(height: 150)
            .overlay {
                if page {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .shadow(color: .black.opacity(0.15), radius: 2, y: 1)
                        .padding(.vertical, Theme.Space.s)
                } else {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                }
            }
            .clipShape(shape)
            .overlay(alignment: .bottomLeading) {
                if let w = clip.payload.imageWidth, let h = clip.payload.imageHeight {
                    Text("\(w) × \(h)")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(Theme.Space.s)
                }
            }
    }

    @ViewBuilder private var titleView: some View {
        let title = clip.listTitle
        switch clip.content {
        case .link(let url) where clip.payload.label == nil:
            VStack(alignment: .leading, spacing: 1) {
                Text(SearchHighlight.text(url.host(percentEncoded: false) ?? title, query: query))
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                Text(SearchHighlight.text(title, query: query))
                    .font(.footnote)
                    .foregroundStyle(Theme.Tint.link)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        case .json, .command:
            Text(SearchHighlight.text(title, query: query))
                .font(.callout.monospaced())
                .lineLimit(clip.payload.label == nil ? 3 : 1)
        case .color(let color):
            Text(color.hex)
                .font(.body.monospaced().weight(.medium))
        default:
            Text(SearchHighlight.text(title, query: query))
                .font(Theme.Font.rowTitle)
                .fontWeight(clip.payload.label == nil ? .regular : .semibold)
                .lineLimit(clip.kind.isTextual && clip.payload.label == nil ? 3 : 1)
        }
    }

    private var subtitleLine: some View {
        HStack(spacing: 4) {
            if let hiddenKind = clip.hiddenKind {
                Image(systemName: "eye.slash.fill").imageScale(.small)
                    .foregroundStyle(Theme.Tint.sensitive)
                Text("Hidden \(hiddenKind.inlineName)")
                    .fontWeight(.semibold)
                    .foregroundStyle(Theme.Tint.sensitive)
                Text("·")
            } else if clip.payload.label != nil, let preview = clip.payload.preview, !preview.isEmpty {
                // Labelled: the label is the title, the value goes underneath.
                Text(preview).lineLimit(1)
                Text("·")
            } else if clip.kind == .file, let size = clip.payload.byteCount ?? clip.localFiles?.reduce(0, { $0 + $1.size }) {
                Text(size.formatted(.byteCount(style: .file)))
                Text("·")
            }
            if let origin = clip.origin {
                Text(origin).lineLimit(1)
                Text("·")
            }
            Text(clip.lastCopiedAt.shortRelative)
                .layoutPriority(1)
        }
        .font(Theme.Font.rowSubtitle)
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }

    @ViewBuilder private var trailingMarkers: some View {
        HStack(spacing: 6) {
            UploadBadge(state: model.uploadState(of: clip))
            if clip.isSaved {
                Image(systemName: clip.payload.label == nil ? "bookmark.fill" : "tag.fill")
                    .foregroundStyle(Theme.Tint.saved)
            }
        }
        .font(.caption)
        .accessibilityHidden(true)
    }
}

/// One clip as a slim row (Saved): a small badge, the title on one line, and a quiet detail
/// (label's value, size, source, time) beside it.
struct SlimClipRow: View {
    @Environment(AppModel.self) private var model
    let clip: MobileClip
    var query = ""

    var body: some View {
        HStack(spacing: Theme.Space.m) {
            ClipThumbnail(clip: clip) { image in
                ContentBadge(kind: image.map { .image($0) } ?? clip.badgeKind, size: 28)
            }
            Text(SearchHighlight.text(clip.listTitle, query: query))
                .font(Theme.Font.rowTitle)
                .lineLimit(1)
                .foregroundStyle(.primary)
            Spacer(minLength: Theme.Space.s)
            Text(detail)
                .font(Theme.Font.rowSubtitle)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
            UploadBadge(state: model.uploadState(of: clip)).font(.caption)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(clip.accessibilityDescription + model.uploadState(of: clip).spoken)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Opens it")
    }

    private var detail: String {
        var parts: [String] = []
        if clip.hiddenKind != nil {
            parts.append("Hidden")
        } else if let size = clip.payload.byteCount, clip.kind == .file {
            parts.append(size.formatted(.byteCount(style: .file)))
        } else if let w = clip.payload.imageWidth, let h = clip.payload.imageHeight {
            parts.append("\(w) × \(h)")
        }
        if let origin = clip.origin { parts.append(origin) }
        parts.append(clip.lastCopiedAt.shortRelative)
        return parts.joined(separator: " · ")
    }
}

/// The long-press preview: a picture large and at its own shape (the full image once it's here,
/// a file's first page), or more of the text, on a card.
struct ClipPreview: View {
    let clip: MobileClip

    var body: some View {
        if ClipThumbnails.hasPicture(clip) {
            VStack(alignment: .leading, spacing: 0) {
                HoldPicture(clip: clip)
                header.padding(Theme.Space.m)
            }
            .frame(width: HoldPicture.width)
            .background(Theme.card)
        } else {
            VStack(alignment: .leading, spacing: Theme.Space.m) {
                header
                if clip.kind == .file {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(clip.fileNames.prefix(8), id: \.self) { name in
                            Label(name, systemImage: ContentBadge.fileSymbol(for: name))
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
            .background(Theme.card)
        }
    }

    private var header: some View {
        HStack(spacing: Theme.Space.m) {
            ContentBadge(kind: clip.badgeKind, size: 32)
            VStack(alignment: .leading, spacing: 1) {
                Text(clip.previewTitle)
                    .font(.headline)
                    .lineLimit(1)
                Text(clip.originAndTime)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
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
                    RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
                        .fill(color.swiftUIColor)
                        .frame(width: 56, height: 56)
                        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous).strokeBorder(Theme.hairline))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(color.hex).font(.headline.monospaced())
                        Text(color.cssRGB).font(.caption.monospaced()).foregroundStyle(.secondary)
                        Text("HSL \(color.hsl)").font(.caption.monospaced()).foregroundStyle(.secondary)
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
