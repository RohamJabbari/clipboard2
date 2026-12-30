import SwiftUI

/// At the end of a row, only for what is a picture itself: an image or a file's thumbnail, and a
/// copied colour. Everything else says what it is in words.
struct ContentPicture: View {
    let item: ClipItem
    var size: CGFloat = 30

    var body: some View {
        Group {
            if item.kind == .image || item.kind == .file {
                ClipIconView(item: item, size: size)
            } else if case .color(let color) = ClipContentCache.content(of: item) {
                Rectangle()
                    .fill(color.swiftUIColor)
                    .overlay(Rectangle().strokeBorder(Look.line))
                    .frame(width: size, height: size)
            }
        }
        .accessibilityHidden(true)
    }
}

extension ClipContent {
    /// In the menu of other apps, which macOS draws.
    var symbol: String {
        switch self {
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
}

extension RGBColor {
    var swiftUIColor: Color {
        Color(.sRGB, red: Double(red) / 255, green: Double(green) / 255, blue: Double(blue) / 255, opacity: alpha)
    }
}

/// Text with the characters a search matched marked, for list rows.
enum SearchHighlight {
    static func text(_ string: String, query: String, onAccent: Bool) -> AttributedString {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, let indices = FuzzyMatcher.matchedIndices(query: q, in: string), !indices.isEmpty else {
            return AttributedString(string)
        }
        let hits = Set(indices)
        var result = AttributedString()
        var run = ""
        var runIsHit = false
        func flush() {
            guard !run.isEmpty else { return }
            var part = AttributedString(run)
            if runIsHit {
                part.backgroundColor = onAccent ? Look.signInk.opacity(0.18) : Look.sign.opacity(0.4)
                part.inlinePresentationIntent = .stronglyEmphasized
            }
            result += part
            run = ""
        }
        for (offset, character) in string.enumerated() {
            let isHit = hits.contains(offset)
            if isHit != runIsHit { flush(); runIsHit = isHit }
            run.append(character)
        }
        flush()
        return result
    }
}
