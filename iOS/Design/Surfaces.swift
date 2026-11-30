import SwiftUI

// Cards, headings and the empty, loading and hero states every screen shares.

extension View {
    /// A card on the canvas: the Mac's rounded preview surface with a hairline edge.
    func card(radius: CGFloat = Theme.Radius.card) -> some View {
        background(Theme.card, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Theme.hairline))
    }

    /// A list row drawn as its own card (swipe actions still work): no separator, no row
    /// background, a little air between cards.
    func cardRow() -> some View {
        listRowInsets(EdgeInsets(top: 4, leading: Theme.Space.l, bottom: 4, trailing: Theme.Space.l))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }

    /// A screen on the grouped canvas, with lists showing it through.
    func canvasBackground() -> some View {
        scrollContentBackground(.hidden).background(Theme.canvas)
    }

    /// The app's confirmation before something is deleted or left: a sheet of choices with the
    /// consequence spelled out, never a plain alert.
    func confirmDelete(_ isPresented: Binding<Bool>, title: String, action: String = "Delete", message: String,
                       perform: @escaping () -> Void) -> some View {
        confirmationDialog(title, isPresented: isPresented, titleVisibility: .visible) {
            Button(action, role: .destructive, action: perform)
        } message: {
            Text(message)
        }
    }
}

/// "Today", "Yesterday", a site: the Mac's `SectionHeading`, above a run of cards.
struct SectionHeading<Leading: View>: View {
    let title: String
    @ViewBuilder var leading: Leading

    var body: some View {
        HStack(spacing: Theme.Space.s) {
            leading
            Text(title)
                .font(Theme.Font.sectionHeading)
                .foregroundStyle(.secondary)
                .textCase(nil)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.Space.xs)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

extension SectionHeading where Leading == EmptyView {
    init(_ title: String) {
        self.title = title
        leading = EmptyView()
    }
}

/// Nothing to show yet, or nothing found: a large tinted tile, a title, a line and maybe a button.
struct EmptyState<Actions: View>: View {
    let symbol: String
    var tint: Color = Theme.accent
    let title: String
    var message: String = ""
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(spacing: Theme.Space.m) {
            ContentBadge(kind: .symbol(symbol, tint), size: 64)
                .padding(.bottom, Theme.Space.xs)
            Text(title)
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
            if !message.isEmpty {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            actions
                .padding(.top, Theme.Space.xs)
        }
        .frame(maxWidth: 340)
        .padding(Theme.Space.xl)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
    }
}

extension EmptyState where Actions == EmptyView {
    init(symbol: String, tint: Color = Theme.accent, title: String, message: String = "") {
        self.init(symbol: symbol, tint: tint, title: title, message: message) { EmptyView() }
    }
}

/// A row-shaped placeholder while something loads; it breathes unless Reduce Motion is on.
struct SkeletonRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false

    var body: some View {
        HStack(spacing: Theme.Space.m) {
            RoundedRectangle(cornerRadius: 40 * Theme.Radius.badgeRatio, style: .continuous)
                .frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 7) {
                Capsule().frame(height: 11).frame(maxWidth: 220)
                Capsule().frame(width: 110, height: 8)
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(Theme.neutralFill)
        .padding(Theme.Space.m)
        .card()
        .opacity(dim ? 0.55 : 1)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { dim = true }
        }
        .accessibilityHidden(true)
    }
}

/// Several skeleton rows with a single VoiceOver label.
struct SkeletonList: View {
    var count = 6

    var body: some View {
        VStack(spacing: Theme.Space.s) {
            ForEach(0..<count, id: \.self) { _ in SkeletonRow() }
        }
        .padding(.horizontal, Theme.Space.l)
        .accessibilityElement()
        .accessibilityLabel("Loading")
    }
}

/// A form row's label: the Mac's tinted badge at row size, then the title (Settings, the share sheet).
struct TileLabel: View {
    let title: String
    let symbol: String
    let tint: Color

    init(_ title: String, symbol: String, tint: Color) {
        self.title = title
        self.symbol = symbol
        self.tint = tint
    }

    var body: some View {
        Label {
            Text(title)
        } icon: {
            ContentBadge(kind: .symbol(symbol, tint), size: 30)
        }
    }
}

/// The app's mark: the icon's blue gradient on a rounded square with the clipboard symbol.
struct BrandMark: View {
    var size: CGFloat = 72
    var symbol = "list.clipboard.fill"

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
            .fill(Theme.brandGradient)
            .overlay {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.46, weight: .medium))
                    .foregroundStyle(.white)
                    .symbolRenderingMode(.hierarchical)
            }
            .frame(width: size, height: size)
            .shadow(color: Color(red: 0.18, green: 0.48, blue: 0.96).opacity(0.35), radius: size * 0.2, y: size * 0.08)
            .accessibilityHidden(true)
    }
}

/// A full-width prominent button with the brand's shape (the large primary action of a screen).
struct ProminentButtonStyle: ButtonStyle {
    var tint: Color = Theme.accent
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .frame(maxWidth: .infinity, minHeight: 50)
            .foregroundStyle(.white)
            .background(tint.opacity(isEnabled ? 1 : 0.4), in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .opacity(configuration.isPressed ? 0.8 : 1)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .motion(Motion.quick, value: configuration.isPressed)
    }
}

extension ButtonStyle where Self == ProminentButtonStyle {
    static var prominent: ProminentButtonStyle { ProminentButtonStyle() }
    static func prominent(_ tint: Color) -> ProminentButtonStyle { ProminentButtonStyle(tint: tint) }
}
