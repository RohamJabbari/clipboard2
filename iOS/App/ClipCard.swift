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
        if let source = payload.sourceName { parts.append("from \(source)") }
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

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            if clip.kind == .image, let image = ThumbnailCache.image(at: clip.thumbnailFile) {
                imagePreview(image)
            }
            HStack(alignment: .center, spacing: Theme.Space.m) {
                if clip.kind != .image || ThumbnailCache.image(at: clip.thumbnailFile) == nil {
                    ContentBadge(kind: clip.badgeKind)
                }
                VStack(alignment: .leading, spacing: 3) {
                    titleView
                    subtitleLine
                }
                Spacer(minLength: 0)
                trailingMarkers
            }
        }
        .padding(Theme.Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
        .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(clip.accessibilityDescription)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Opens it")
    }

    private func imagePreview(_ image: UIImage) -> some View {
        Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: 150)
            .overlay {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            }
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous))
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
            if let source = clip.payload.sourceName {
                Text(source).lineLimit(1)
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
            if clip.pushError != nil {
                Image(systemName: "exclamationmark.icloud.fill").foregroundStyle(Theme.Tint.warning)
            } else if clip.needsPush && model.isSignedIn {
                Image(systemName: "icloud.and.arrow.up").foregroundStyle(.tertiary)
            }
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
    let clip: MobileClip
    var query = ""

    var body: some View {
        HStack(spacing: Theme.Space.m) {
            ContentBadge(kind: clip.badgeKind, size: 28)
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
            if clip.needsPush || clip.pushError != nil {
                Image(systemName: clip.pushError == nil ? "icloud.and.arrow.up" : "exclamationmark.icloud.fill")
                    .font(.caption)
                    .foregroundStyle(clip.pushError == nil ? AnyShapeStyle(.tertiary) : AnyShapeStyle(Theme.Tint.warning))
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(clip.accessibilityDescription)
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
        if let source = clip.payload.sourceName { parts.append(source) }
        parts.append(clip.lastCopiedAt.shortRelative)
        return parts.joined(separator: " · ")
    }
}

/// The long-press preview: more of the text, or the picture, on a card.
struct ClipPreview: View {
    let clip: MobileClip

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            HStack(spacing: Theme.Space.m) {
                ContentBadge(kind: clip.badgeKind, size: 32)
                VStack(alignment: .leading, spacing: 1) {
                    Text(clip.payload.label ?? clip.content.title ?? clip.kind.displayName)
                        .font(.headline)
                        .lineLimit(1)
                    Text([clip.payload.sourceName, clip.lastCopiedAt.formatted(date: .abbreviated, time: .shortened)]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            switch clip.kind {
            case .image:
                if let image = ThumbnailCache.image(at: clip.thumbnailFile) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous))
                }
            case .file:
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(clip.fileNames.prefix(8), id: \.self) { name in
                        Label(name, systemImage: ContentBadge.fileSymbol(for: name))
                            .font(.subheadline)
                            .lineLimit(1)
                    }
                }
            case .text, .richText:
                previewText
            }
        }
        .padding(Theme.Space.l)
        .frame(width: 340, alignment: .leading)
        .background(Theme.card)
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
