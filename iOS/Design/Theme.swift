import SwiftUI

// Clipboard2's look on iPhone and iPad, taken from the Mac app's panel (Clipboard2/UI): the
// system accent, the same tints per kind of item, the same corner radii and the same quiet
// motion, adapted to touch. Used by the app and the share extension, never styled ad hoc.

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
    }

    // MARK: Corner radii (the Mac's: chips 8, rows 10, previews 14, the panel 22)

    enum Radius {
        static let chip: CGFloat = 8
        static let row: CGFloat = 10
        static let card: CGFloat = 14
        static let panel: CGFloat = 22
        /// A badge tile's radius is this share of its side (the Mac's `ContentBadge`).
        static let badgeRatio: CGFloat = 0.26
    }

    // MARK: Colours

    /// The Mac app has no accent of its own: it follows the system accent, blue by default, which
    /// is also the app icon's blue.
    static let accent = Color.accentColor

    /// What each kind of item is tinted with, everywhere (the Mac's `ContentBadge.tint`).
    enum Tint {
        static let link = Color.blue
        static let contact = Color.teal
        static let code = Color.indigo
        static let sensitive = Color.orange
        static let folder = Color.blue
        /// Groups and anything shared in one (the Mac's `ChipMotion.tint`).
        static let group = Color.purple
        static let authenticator = Color.green
        static let message = Color.mint
        static let saved = Color.accentColor
        static let warning = Color.orange
        static let danger = Color.red
    }

    /// The screen behind cards: grouped background, so cards lift off it in light and dark.
    static let canvas = Color(uiColor: .systemGroupedBackground)
    /// A card or row on the canvas.
    static let card = Color(uiColor: .secondarySystemGroupedBackground)
    /// A card's edge: faint, like the Mac's `Hairline`.
    static let hairline = Color.primary.opacity(0.08)
    /// A neutral tile (plain text, secrets): the Mac's gray badge.
    static let neutralFill = Color.primary.opacity(0.08)

    /// The app icon's sky-to-indigo blue, for the few hero moments (sign-in, first sync, locked Auth).
    static let brandGradient = LinearGradient(
        colors: [Color(red: 0.43, green: 0.78, blue: 0.98), Color(red: 0.18, green: 0.48, blue: 0.96),
                 Color(red: 0.23, green: 0.33, blue: 0.85)],
        startPoint: .topLeading, endPoint: .bottomTrailing)

    // MARK: Type (the Mac's panel: 13.5 pt rows, caption subtitles, semibold monospaced codes)

    enum Font {
        static let rowTitle = SwiftUI.Font.body
        static let rowSubtitle = SwiftUI.Font.caption
        static let sectionHeading = SwiftUI.Font.footnote.weight(.semibold)
        static let code = SwiftUI.Font.system(.title2, design: .monospaced).weight(.semibold)
        static let heroNumber = SwiftUI.Font.system(size: 64, weight: .bold, design: .rounded)
    }
}

// MARK: - Motion

/// Short and purposeful, and none at all with Reduce Motion.
enum Motion {
    /// State changes: a chip, a toast, a row appearing. The Mac's `.snappy(duration: 0.15)`.
    static let quick = Animation.snappy(duration: 0.2)
    /// Larger changes: screens, filters. The Mac's `ChipMotion.morph`.
    static let morph = Animation.spring(response: 0.35, dampingFraction: 0.9)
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
