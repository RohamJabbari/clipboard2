import SwiftUI
import UniformTypeIdentifiers

// Buttons. Only the next step has a face, a sign pointing right, one per screen. Every other
// button is a word in the colour of what it does.

/// The board on Austrian hiking paths: it points to the next step.
nonisolated struct SignShape: Shape {
    func path(in rect: CGRect) -> Path {
        let tip = min(rect.height * 0.36, 26)
        return Path { path in
            path.addLines([
                CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX - tip, y: rect.minY), CGPoint(x: rect.maxX, y: rect.midY),
                CGPoint(x: rect.maxX - tip, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY),
            ])
            path.closeSubpath()
        }
    }
}

/// The one main button of a screen. It moves a little the way it points when pressed.
struct SignStyle: ButtonStyle {
    var wide = true

    func makeBody(configuration: Configuration) -> some View { Face(wide: wide, configuration: configuration) }

    private struct Face: View {
        let wide: Bool
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var enabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
                .labelStyle(.titleOnly)
                .font(.sign(22))
                .foregroundStyle(Theme.signInk)
                .tint(Theme.signInk)
                .multilineTextAlignment(.leading)
                .padding(.leading, 20)
                .padding(.trailing, 38)
                .padding(.vertical, 12)
                .frame(maxWidth: wide ? .infinity : nil, minHeight: 58, alignment: .leading)
                .background(Theme.sign, in: SignShape())
                .contentShape(.rect)
                .offset(x: configuration.isPressed && !reduceMotion ? 6 : 0)
                .opacity(!enabled ? 0.45 : configuration.isPressed && reduceMotion ? 0.7 : 1)
                .animation(.snappy(duration: 0.18), value: configuration.isPressed)
                .sensoryFeedback(.impact(weight: .light), trigger: configuration.isPressed) { _, pressed in pressed }
        }
    }
}

/// Everything beside it: only a word, in the colour of what it does, large enough to hit.
struct WordStyle: ButtonStyle {
    var color: Color = Theme.accent
    var font = Theme.Font.word

    func makeBody(configuration: Configuration) -> some View { Face(style: self, configuration: configuration) }

    private struct Face: View {
        let style: WordStyle
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            configuration.label
                .labelStyle(.titleOnly)
                .font(style.font)
                .foregroundStyle(configuration.role == .destructive ? Theme.Tint.danger : style.color)
                .frame(minWidth: 44, minHeight: 48)
                .contentShape(.rect)
                .opacity(!enabled ? 0.4 : configuration.isPressed ? 0.5 : 1)
        }
    }
}

/// A row or a word that only dims while pressed.
struct DimStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.55 : 1)
            .motion(Motion.quick, value: configuration.isPressed)
    }
}

extension ButtonStyle where Self == SignStyle {
    static var sign: SignStyle { SignStyle() }
    static var smallSign: SignStyle { SignStyle(wide: false) }
}

extension ButtonStyle where Self == WordStyle {
    static var word: WordStyle { WordStyle() }
    static func word(_ color: Color) -> WordStyle { WordStyle(color: color) }
}

extension ButtonStyle where Self == DimStyle {
    static var dim: DimStyle { DimStyle() }
}

/// Pastes without iOS asking: its own paste button, in the sign's colour, with the sign's tip
/// beside it. Only there while something can be pasted. (iOS ignores a tap on a paste button that is covered, clipped or see-through.)
struct PasteSign: View {
    let paste: ([NSItemProvider]) -> Void
    /// Only counts, so iOS doesn't tell the user that the app read the clipboard.
    @State private var hasContent = UIPasteboard.general.numberOfItems > 0

    var body: some View {
        Group {
            if hasContent {
                HStack(spacing: 0) {
                    PasteControl(paste: paste).frame(width: 96, height: 52)
                    Tip().fill(Theme.sign).frame(width: 18, height: 52).accessibilityHidden(true)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIPasteboard.changedNotification)) { _ in look() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in look() }
    }

    private func look() { hasContent = UIPasteboard.general.numberOfItems > 0 }

    private nonisolated struct Tip: Shape {
        func path(in rect: CGRect) -> Path {
            Path {
                // A hair to the left, so no gap shows between the two.
                $0.addLines([CGPoint(x: rect.minX - 0.5, y: rect.minY), CGPoint(x: rect.maxX, y: rect.midY), CGPoint(x: rect.minX - 0.5, y: rect.maxY)])
                $0.closeSubpath()
            }
        }
    }
}

private struct PasteControl: UIViewRepresentable {
    let paste: ([NSItemProvider]) -> Void

    func makeCoordinator() -> Receiver { Receiver() }

    func makeUIView(context: Context) -> UIPasteControl {
        let look = UIPasteControl.Configuration()
        look.baseBackgroundColor = UIColor(Theme.sign)
        look.baseForegroundColor = UIColor(Theme.signInk)
        look.cornerStyle = .fixed
        look.cornerRadius = 0
        look.displayMode = .labelOnly
        let control = UIPasteControl(configuration: look)
        control.target = context.coordinator
        return control
    }

    func updateUIView(_ control: UIPasteControl, context: Context) { context.coordinator.paste = paste }

    final class Receiver: UIResponder {
        var paste: ([NSItemProvider]) -> Void = { _ in }

        override init() {
            super.init()
            pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: IncomingContentLoader.pasteTypes.map(\.identifier))
        }

        override func paste(itemProviders: [NSItemProvider]) { paste(itemProviders) }
    }
}
