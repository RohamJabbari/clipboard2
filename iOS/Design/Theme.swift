import SwiftUI

// Clipboard2's look on iPhone and iPad: the look all of Roham's apps share (docs/design/look.md in
// the origin repository, first made for Gipfel). Large Barlow type on paper, no cards, no boxes, no
// icons beside words: space and size set things apart. One sign-shaped button per screen for the
// next step, everything else is a word. Clipboard2's own parts are its blue and its wire (Wire.swift).
// Used by the app and the share extension, never styled ad hoc.

enum Theme {
    // MARK: Spacing

    enum Space {
        static let xxs: CGFloat = 2
        static let xs: CGFloat = 4
        static let s: CGFloat = 8
        static let m: CGFloat = 12
        static let l: CGFloat = 16
        static let xl: CGFloat = 24
        static let xxl: CGFloat = 32
        /// From the screen's edge to the words, on every page.
        static let edge: CGFloat = 24
    }

    /// Pictures and swatches only: nothing else has corners.
    enum Radius {
        static let picture: CGFloat = 4
        /// The drawings of Shortcuts in the setup guides, which look like iOS.
        static let drawing: CGFloat = 12
        static let appIcon: CGFloat = 0.26
    }

    // MARK: Colours

    /// Paper and charcoal: quieter than the system's grey and black.
    static let page = Color(light: 0xF6F5F1, dark: 0x131412)
    static let ink = Color.primary
    /// Smaller text beside the main one: the system's grey is too pale on paper.
    static let soft = Color(light: 0x66655F, dark: 0xA3A29A)
    static let faint = Color(light: 0xA6A49B, dark: 0x62625C)
    static let line = Color.primary.opacity(0.12)

    /// The sign-shaped button: the app icon's blue, quiet enough for dark words on it.
    static let sign = Color(light: 0x84B4E6, dark: 0x79A8DA)
    static let signInk = Color(light: 0x0F1B29, dark: 0x0F1B29)
    /// The wire, the mark over the open tab, counts.
    static let mark = Color(light: 0x2F6DB5, dark: 0x8DBBEC)
    /// Words that do something.
    static let accent = Color(light: 0x2A5C98, dark: 0x9FC4EE)

    /// What a word says by its colour, the same everywhere.
    enum Tint {
        static let link = Theme.accent
        /// Groups and anything shared in one.
        static let group = Color(light: 0x5D4A80, dark: 0xC8BAE3)
        static let done = Color(light: 0x2C5C40, dark: 0x9FCDAD)
        static let warning = Color(light: 0x755012, dark: 0xE0C386)
        static let danger = Color(light: 0x933B36, dark: 0xE6A6A0)
    }

    // MARK: Type

    enum Font {
        static let title = SwiftUI.Font.sign(38, relativeTo: .largeTitle)
        static let heading = SwiftUI.Font.sign(28, relativeTo: .title)
        static let rowTitle = SwiftUI.Font.sign(20, bold: false, relativeTo: .headline)
        static let rowSubtitle = SwiftUI.Font.footnote
        static let section = SwiftUI.Font.sign(17, bold: false, relativeTo: .subheadline)
        static let word = SwiftUI.Font.sign(19, bold: false, relativeTo: .body)
        static let code = SwiftUI.Font.sign(38, relativeTo: .title).monospacedDigit()
        static let heroNumber = SwiftUI.Font.sign(88, relativeTo: .largeTitle)
    }
}

extension Color {
    init(light: UInt32, dark: UInt32) {
        // Sendable: SwiftUI also asks for colours on its drawing thread, and one tied to the main
        // actor crashes there.
        self.init(uiColor: UIColor { @Sendable traits in UIColor(rgb: traits.userInterfaceStyle == .dark ? dark : light) })
    }
}

extension UIColor {
    nonisolated convenience init(rgb: UInt32) {
        self.init(red: CGFloat(rgb >> 16 & 0xFF) / 255, green: CGFloat(rgb >> 8 & 0xFF) / 255, blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
    }
}

extension Font {
    /// Barlow, drawn after road and trail signs. It grows with the text size.
    static func sign(_ size: CGFloat, bold: Bool = true, relativeTo style: TextStyle = .title2) -> Font {
        .custom(bold ? "BarlowSemiCondensed-Bold" : "BarlowSemiCondensed-SemiBold", size: size, relativeTo: style)
    }
}

/// What UIKit draws for us: bars and questions, in the same type and colours.
enum SystemLook {
    static func apply() {
        let bar = UINavigationBarAppearance()
        bar.configureWithTransparentBackground()
        bar.backgroundColor = UIColor(Theme.page)
        if let font = UIFont(name: "BarlowSemiCondensed-SemiBold", size: 19) {
            bar.titleTextAttributes = [.font: font]
            for button in [bar.buttonAppearance, bar.doneButtonAppearance] {
                for state in [button.normal, button.highlighted, button.disabled] { state.titleTextAttributes[.font] = font }
            }
        }
        if let font = UIFont(name: "BarlowSemiCondensed-Bold", size: 38) {
            // In line with the words below it. UIKit starts at 16 on phones narrower than 414, at 20 on the rest.
            let screen = UIScreen.main.bounds.size
            let line = NSMutableParagraphStyle()
            line.firstLineHeadIndent = Theme.Space.edge - (min(screen.width, screen.height) < 414 ? 16 : 20)
            line.headIndent = line.firstLineHeadIndent
            bar.largeTitleTextAttributes = [.font: font, .paragraphStyle: line]
        }
        UINavigationBar.appearance().standardAppearance = bar
        // Clear at the top of a page: a colour there covers the large title.
        let top = UINavigationBarAppearance(barAppearance: bar)
        top.backgroundColor = .clear
        UINavigationBar.appearance().scrollEdgeAppearance = top
        UIView.appearance(whenContainedInInstancesOf: [UIAlertController.self]).tintColor = UIColor(Theme.accent)
    }
}

// MARK: - Motion

/// Short and purposeful, and none at all with Reduce Motion.
enum Motion {
    /// State changes: a filter, a notice, a row appearing.
    static let quick = Animation.snappy(duration: 0.2)
    /// Larger changes: screens, filters, a new copy arriving.
    static let morph = Animation.spring(response: 0.35, dampingFraction: 0.85)
    static let fade = Animation.easeOut(duration: 0.2)
}

private struct ReducibleAnimation<V: Equatable>: ViewModifier {
    let animation: Animation
    let value: V
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.animation(reduceMotion ? nil : animation, value: value)
    }
}

extension View {
    /// `.animation(_:value:)` that honours Reduce Motion.
    func motion<V: Equatable>(_ animation: Animation = Motion.quick, value: V) -> some View {
        modifier(ReducibleAnimation(animation: animation, value: value))
    }
}

/// `withAnimation` that honours Reduce Motion.
@MainActor
@discardableResult
func withMotion<T>(_ animation: Animation = Motion.quick, _ body: () -> T) -> T {
    if UIAccessibility.isReduceMotionEnabled { return body() }
    return withAnimation(animation, body)
}

extension String {
    /// Nil for an empty string (an optional field left blank).
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

// MARK: - Time

extension Date {
    /// "now", "5 min. ago": the Mac's row time.
    var shortRelative: String {
        if Date.now.timeIntervalSince(self) < 60 { return "now" }
        return formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
    }
}
