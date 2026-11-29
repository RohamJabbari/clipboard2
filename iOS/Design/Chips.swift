import SwiftUI

/// One filter in a chip row: the Mac panel's `FilterChip`. Unselected it's quiet secondary text;
/// selected it lifts onto a card with a soft shadow. A tint (groups) fills it instead.
struct FilterChip: View {
    let title: String
    var symbol: String?
    var tint: Color?
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button {
            withMotion(Motion.quick, action)
        } label: {
            HStack(spacing: 5) {
                if let symbol {
                    Image(systemName: symbol).imageScale(.small)
                }
                Text(title)
            }
            .font(.subheadline.weight(selected ? .semibold : .medium))
            .lineLimit(1)
            .padding(.horizontal, Theme.Space.m)
            .padding(.vertical, 7)
            .foregroundStyle(foreground)
            .background { background }
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title) filter")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var foreground: AnyShapeStyle {
        if let tint { return selected ? AnyShapeStyle(.white) : AnyShapeStyle(tint) }
        return selected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary)
    }

    @ViewBuilder private var background: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
        if let tint {
            shape.fill(selected ? AnyShapeStyle(tint) : AnyShapeStyle(tint.opacity(0.13)))
        } else if selected {
            shape.fill(Theme.card)
                .shadow(color: .black.opacity(0.12), radius: 1.5, y: 0.5)
                .overlay(shape.strokeBorder(Theme.hairline))
        }
    }
}

/// A horizontally scrolling row of chips for one selection.
struct ChipBar<Value: Hashable & Identifiable>: View {
    let values: [Value]
    @Binding var selection: Value
    let title: (Value) -> String
    var symbol: (Value) -> String? = { _ in nil }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.xxs) {
                ForEach(values) { value in
                    FilterChip(title: title(value), symbol: symbol(value), selected: value == selection) {
                        selection = value
                    }
                }
            }
            .padding(.horizontal, Theme.Space.l)
            .padding(.vertical, Theme.Space.xs)
        }
        .scrollClipDisabled()
    }
}
