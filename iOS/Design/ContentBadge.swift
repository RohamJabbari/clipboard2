import SwiftUI
import UniformTypeIdentifiers

/// Leading tile of a row: what the item is at a glance. The Mac's `ContentBadge`: a colour shows
/// itself, a link a chain, code braces, a credential a shield; images their thumbnail, files a
/// document symbol for their type. A tinted rounded square, gray for plain text and secrets.
struct ContentBadge: View {
    enum Kind {
        case content(ClipContent)
        case image(UIImage?)
        /// A file clip: the first file's name (for its type).
        case file(String?)
        case folder
        case group
        case contact
        case secret
        case authenticator
        case message
        case saved
        case symbol(String, Color?)
    }

    let kind: Kind
    var size: CGFloat = 40

    var body: some View {
        Group {
            switch kind {
            case .content(.color(let color)):
                shape.fill(color.swiftUIColor)
                    .overlay(shape.strokeBorder(.primary.opacity(0.12), lineWidth: 1))
            case .content(let content):
                tile(Self.symbol(for: content), tint: Self.tint(for: content))
            case .image(let image?):
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(Theme.hairline))
            case .image(nil):
                tile("photo", tint: .teal)
            case .file(let name):
                tile(Self.fileSymbol(for: name), tint: .cyan)
            case .folder: tile("folder.fill", tint: Theme.Tint.folder)
            case .group: tile("person.2.fill", tint: Theme.Tint.group)
            case .contact: tile("person.crop.circle.fill", tint: Theme.Tint.contact)
            case .secret: tile("lock.fill", tint: nil)
            case .authenticator: tile("lock.shield.fill", tint: Theme.Tint.authenticator)
            case .message: tile("message.fill", tint: Theme.Tint.message)
            case .saved: tile("bookmark.fill", tint: Theme.Tint.saved)
            case .symbol(let name, let tint): tile(name, tint: tint)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: size * Theme.Radius.badgeRatio, style: .continuous)
    }

    /// A nil tint is the neutral gray tile used for plain text and secrets.
    private func tile(_ name: String, tint: Color?) -> some View {
        Image(systemName: name)
            .font(.system(size: size * 0.45, weight: .medium))
            .foregroundStyle(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.secondary))
            .frame(width: size, height: size)
            .background(tint.map { AnyShapeStyle($0.opacity(0.14)) } ?? AnyShapeStyle(Theme.neutralFill), in: shape)
    }

    static func symbol(for content: ClipContent) -> String {
        switch content {
        case .plain: "text.alignleft"
        case .color: "paintpalette"
        case .link: "link"
        case .email: "envelope"
        case .phone: "phone"
        case .json: "curlybraces"
        case .command: "terminal"
        case .sensitive: "exclamationmark.shield"
        }
    }

    static func tint(for content: ClipContent) -> Color? {
        switch content {
        case .plain, .color: nil
        case .link: Theme.Tint.link
        case .email, .phone: Theme.Tint.contact
        case .json, .command: Theme.Tint.code
        case .sensitive: Theme.Tint.sensitive
        }
    }

    static func fileSymbol(for name: String?) -> String {
        guard let ext = name.map({ ($0 as NSString).pathExtension }), !ext.isEmpty,
              let type = UTType(filenameExtension: ext) else { return "doc.fill" }
        if type.conforms(to: .pdf) { return "doc.richtext.fill" }
        if type.conforms(to: .image) { return "photo.fill" }
        if type.conforms(to: .movie) || type.conforms(to: .video) { return "film.fill" }
        if type.conforms(to: .audio) { return "waveform" }
        if type.conforms(to: .archive) { return "doc.zipper" }
        if type.conforms(to: .spreadsheet) { return "tablecells.fill" }
        if type.conforms(to: .presentation) { return "rectangle.on.rectangle.angled.fill" }
        if type.conforms(to: .sourceCode) || type.conforms(to: .json) { return "chevron.left.forwardslash.chevron.right" }
        if type.conforms(to: .text) { return "doc.text.fill" }
        return "doc.fill"
    }
}

extension RGBColor {
    var swiftUIColor: Color {
        Color(.sRGB, red: Double(red) / 255, green: Double(green) / 255, blue: Double(blue) / 255, opacity: alpha)
    }
}

/// The Mac's `SourceIcon` without favicons (never fetched on iOS): a site's first letter on a
/// stable colour, the same colour the Mac gives it.
struct SourceIcon: View {
    let name: String
    let key: String
    var size: CGFloat = 28

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.25, style: .continuous)
            .fill(Self.color(for: key).gradient)
            .overlay {
                Text(name.first.map { String($0).uppercased() } ?? "?")
                    .font(.system(size: size * 0.55, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }

    /// A stable colour per source (the Mac's palette and hash, so a site looks the same on both).
    static func color(for key: String) -> Color {
        let palette: [Color] = [.blue, .indigo, .purple, .pink, .red, .orange, .teal, .green, .mint, .cyan, .brown]
        let hash = key.unicodeScalars.reduce(UInt32(5381)) { ($0 &* 33) &+ $1.value }
        return palette[Int(hash % UInt32(palette.count))]
    }
}
