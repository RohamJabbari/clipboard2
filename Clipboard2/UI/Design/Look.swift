import AppKit
import SwiftUI

// Clipboard2's look on the Mac: the look all of Roham's apps share (docs/design/look.md in the
// origin repository), in the same colours, type and buttons as the iPhone app (iOS/Design), but
// dense: these windows open for a second and are used from the keyboard. Words on paper, no cards,
// no icons beside words. The one sign on the screen is what Return does: the selected row, or the
// main button of a form.

enum Look {
    static let paper = NSColor(light: 0xF6F5F1, dark: 0x131412)
    static let page = Color(nsColor: paper)
    static let ink = Color(light: 0x1D1E1B, dark: 0xECEBE4)
    /// Smaller text beside the main one. `.secondary` is this inside `.look()`.
    static let soft = Color(light: 0x66655F, dark: 0xA3A29A)
    /// Smaller still: small pictures, what is off.
    static let faint = Color(light: 0x85847B, dark: 0x83837B)
    static let line = Color.primary.opacity(0.12)
    /// Under the pointer.
    static let hover = Color.primary.opacity(0.06)

    static let sign = Color(light: 0x84B4E6, dark: 0x79A8DA)
    static let signInk = Color(light: 0x0F1B29, dark: 0x0F1B29)
    /// The wire and the mark over the open filter.
    static let mark = Color(light: 0x2F6DB5, dark: 0x8DBBEC)

    // What a word does or says, by its colour.
    /// Open or go on.
    static let accent = Color(light: 0x2A5C98, dark: 0x9FC4EE)
    /// Groups and anything shared in one.
    static let group = Color(light: 0x5D4A80, dark: 0xC8BAE3)
    static let done = Color(light: 0x2C5C40, dark: 0x9FCDAD)
    static let careful = Color(light: 0x755012, dark: 0xE0C386)
    static let danger = Color(light: 0x933B36, dark: 0xE6A6A0)
    static let rest = Color(light: 0x423F39, dark: 0xCFD1CB)
}

extension NSColor {
    /// Two shades of one colour, for light and dark.
    convenience init(light: UInt32, dark: UInt32) {
        // Sendable: SwiftUI also asks for colours on its drawing thread.
        self.init(name: nil) { @Sendable appearance in
            let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
    }
}

extension Color {
    init(light: UInt32, dark: UInt32) { self.init(nsColor: NSColor(light: light, dark: dark)) }
}

extension Font {
    /// Barlow, drawn after road and trail signs: headings, filters and buttons. What people copied
    /// stays in the system's face. Scripts Barlow lacks fall back to it by themselves.
    static func sign(_ size: CGFloat, bold: Bool = true) -> Font {
        .custom(bold ? "BarlowSemiCondensed-Bold" : "BarlowSemiCondensed-SemiBold", fixedSize: size)
    }
}

extension View {
    /// The look, on the root of every window and pane: colours of text, and buttons as words.
    func look() -> some View {
        // The third colour is the one of dividers and of the lines in forms; faint text is `Look.faint`.
        foregroundStyle(Look.ink, Look.soft, Look.line)
            .tint(Look.accent)
            .labelStyle(.titleOnly)
            .buttonStyle(.word)
    }

    /// The same for something that has its own background: a window, a bubble.
    func paper() -> some View { look().background(Look.page) }

    /// A form as lines on the page: no boxes around its sections.
    func paperForm() -> some View { formStyle(.grouped).scrollContentBackground(.hidden).background(Look.page) }

    /// A bubble over other apps: paper with a thin edge.
    func bubble() -> some View {
        look().background(Look.page, in: .rect(cornerRadius: 6)).overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Look.line))
    }

    /// Behind a row. The selected one is the sign: it points at the preview, and Return pastes it.
    func rowFill(selected: Bool, hovering: Bool = false) -> some View {
        // Room for the sign's tip, selected or not, so nothing moves.
        padding(.trailing, 10).background {
            if selected { SignShape().fill(Look.sign) } else if hovering { Look.hover }
        }
    }

    /// Something can be dropped here.
    func dropFrame(_ on: Bool, color: Color = Look.mark) -> some View {
        overlay { if on { Rectangle().strokeBorder(color, lineWidth: 2).allowsHitTesting(false) } }
    }
}

/// Rounds the size of its content up to whole points.
private struct WholePoints: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews.first?.sizeThatFits(proposal) ?? .zero
        return CGSize(width: size.width.rounded(.up), height: size.height.rounded(.up))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: proposal)
    }
}

extension View {
    /// For the content of a window that takes its size from it (`preferredContentSize`). With a
    /// fraction of a point AppKit can resize such a window without end, and then ends the app.
    func wholePoints() -> some View { WholePoints { self } }
}

// MARK: - Buttons

/// The one main button of a window or form: what Return does.
struct SignStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration) }

    private struct Face: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false
        @Environment(\.isEnabled) private var enabled
        @Environment(\.controlSize) private var size
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            let small = size == .small || size == .mini
            configuration.label
                .labelStyle(.titleOnly)
                .font(.sign(small ? 14 : 16))
                .foregroundStyle(Look.signInk)
                .lineLimit(1)
                .padding(.leading, small ? 9 : 12)
                .padding(.trailing, small ? 18 : 24)
                .frame(minHeight: small ? 24 : 32)
                .background(Look.sign, in: SignShape())
                .contentShape(.rect)
                .offset(x: reduceMotion || !enabled ? 0 : configuration.isPressed ? 4 : hovering ? 2 : 0)
                .opacity(!enabled ? 0.45 : configuration.isPressed && reduceMotion ? 0.7 : 1)
                .animation(reduceMotion ? nil : .snappy(duration: 0.15), value: hovering)
                .animation(reduceMotion ? nil : .snappy(duration: 0.15), value: configuration.isPressed)
                .onHover { hovering = $0 }
        }
    }
}

/// Every other button: a word in the colour of what it does.
struct WordStyle: ButtonStyle {
    var color: Color?
    /// Larger than the usual word: a number to pick.
    var fontSize: CGFloat?

    func makeBody(configuration: Configuration) -> some View { Face(color: color, fontSize: fontSize, configuration: configuration) }

    private struct Face: View {
        let color: Color?
        let fontSize: CGFloat?
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false
        @Environment(\.isEnabled) private var enabled
        @Environment(\.controlSize) private var size

        private var ink: Color {
            if let color { return color }
            if configuration.role == .destructive { return Look.danger }
            return configuration.role == .cancel ? Look.rest : Look.accent
        }

        var body: some View {
            let small = size == .small || size == .mini
            configuration.label
                .font(.sign(fontSize ?? (small ? 14 : 16), bold: fontSize != nil))
                .foregroundStyle(ink)
                .underline(hovering && enabled)
                .frame(minHeight: small ? 20 : 26)
                .contentShape(.rect)
                .opacity(!enabled ? 0.45 : configuration.isPressed ? 0.55 : 1)
                .onHover { hovering = $0 }
        }
    }
}

extension ButtonStyle where Self == SignStyle {
    static var sign: SignStyle { SignStyle() }
}

extension ButtonStyle where Self == WordStyle {
    static var word: WordStyle { WordStyle() }
    static func word(_ color: Color) -> WordStyle { WordStyle(color: color) }
    static func word(size: CGFloat) -> WordStyle { WordStyle(fontSize: size) }
}

/// A key, in a thin frame.
struct KeyCap: View {
    let key: String
    var selected = false

    init(_ key: String, selected: Bool = false) {
        self.key = key
        self.selected = selected
    }

    var body: some View {
        Text(key)
            .font(.caption.monospacedDigit().weight(.medium))
            .padding(.horizontal, 4)
            .overlay(Rectangle().strokeBorder(selected ? Look.signInk.opacity(0.4) : Look.line))
    }
}

// MARK: - The mark over the open filter

private struct MarkPlace: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
}

extension View {
    /// The open one of a row of words (`markedRow`).
    func marked(_ on: Bool) -> some View {
        anchorPreference(key: MarkPlace.self, value: .bounds) { on ? $0 : nil }
    }

    /// Draws the bend of the wire over the word that is `marked`; it slides when that changes.
    func markedRow(_ color: Color = Look.mark) -> some View {
        overlayPreferenceValue(MarkPlace.self) { place in
            GeometryReader { space in
                if let place {
                    let word = space[place]
                    BendShape().stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                        .frame(width: 9, height: 5)
                        .position(x: word.midX, y: word.minY - 2)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        // One mark for each row, not one for the row around it too.
        .transformPreference(MarkPlace.self) { $0 = nil }
    }
}

// MARK: - The wire

/// Clipboard2's one ornament, drawing itself once: over an empty list.
struct WireDrawn: View {
    @State private var share: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        WireShape(share: reduceMotion ? 1 : share)
            .stroke(Look.mark, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            .frame(height: 30)
            .accessibilityHidden(true)
            .onAppear { withAnimation(.easeInOut(duration: 0.6)) { share = 1 } }
    }
}

/// Nothing to show: the wire, a few large words, a line and maybe a button.
struct Nothing<Actions: View>: View {
    let title: String
    let text: String
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            WireDrawn().padding(.bottom, 10)
            Group {
                Text(title).font(.sign(22)).foregroundStyle(.primary)
                Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                actions.padding(.top, 6)
            }
            .padding(.horizontal, 18)
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension Nothing where Actions == EmptyView {
    init(title: String, text: String) { self.init(title: title, text: text) { EmptyView() } }
}

/// When a list last moved to its selected row.
private enum LastGlide { static var time: TimeInterval = 0 }

extension ScrollViewProxy {
    /// Glides to a row, so the eye can follow the selection. At once with Reduce Motion, and when
    /// steps follow each other quickly (an arrow key held down): each would start before the glide
    /// before it ended, and the selection would run out of sight.
    func glide<ID: Hashable>(to id: ID, _ animation: Animation = .snappy(duration: 0.15)) {
        let now = ProcessInfo.processInfo.systemUptime
        let quick = now - LastGlide.time < 0.2
        LastGlide.time = now
        let calm = quick || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        withAnimation(calm ? nil : animation) { scrollTo(id) }
    }
}

// MARK: - Going to another tab

extension View {
    /// What a tab shows comes in from the side its name is on. Short, because tabs are changed by key too.
    func arrives(at place: Int?) -> some View { modifier(Arrives(place: place)) }
}

private struct Arrives: ViewModifier {
    let place: Int?
    @State private var x: CGFloat = 0
    @State private var opacity = 1.0
    @State private var width: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .offset(x: x)
            .opacity(opacity)
            .clipped()
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .onChange(of: place) { old, new in
                guard let old, let new, !reduceMotion else { return }
                x = (new > old ? 1 : -1) * min(width * 0.4, 180)
                opacity = 0
                // After the new tab is laid out, so that it starts from its side.
                DispatchQueue.main.async {
                    withAnimation(.spring(response: 0.3, dampingFraction: 1)) {
                        x = 0
                        opacity = 1
                    }
                }
            }
    }
}
