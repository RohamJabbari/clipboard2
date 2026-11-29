import SwiftUI

/// A ring that empties as a code's time runs out; red for the last 5 seconds (the Mac's).
struct CountdownRing: View {
    let fraction: Double
    let secondsLeft: Int
    var size: CGFloat = 22

    var body: some View {
        ZStack {
            Circle().stroke(.quaternary, lineWidth: 3)
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(secondsLeft <= 5 ? AnyShapeStyle(Theme.Tint.danger) : AnyShapeStyle(.tint),
                        style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .motion(.linear(duration: 1), value: fraction)
            Text("\(secondsLeft)")
                .font(.system(size: size * 0.36, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .frame(width: size, height: size)
        .accessibilityElement()
        .accessibilityLabel("\(secondsLeft) seconds left")
    }
}

/// Text with what a search matched marked, like the Mac's rows (yellow, bold).
enum SearchHighlight {
    static func text(_ string: String, query: String) -> AttributedString {
        var result = AttributedString(string)
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return result }
        var searchStart = result.startIndex
        while searchStart < result.endIndex,
              let range = result[searchStart...].range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) {
            result[range].backgroundColor = .yellow.opacity(0.45)
            result[range].inlinePresentationIntent = .stronglyEmphasized
            searchStart = range.upperBound
        }
        return result
    }
}

/// A small outlined capsule with a symbol: a row's tag ("Shared by Sam", "guessed").
struct TagLabel: View {
    let text: String
    let symbol: String
    var tint: Color?

    var body: some View {
        Label(text, systemImage: symbol)
            .labelStyle(.titleAndIcon)
            .font(.caption2.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .foregroundStyle(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.secondary))
            .background(Capsule().fill(tint.map { AnyShapeStyle($0.opacity(0.12)) } ?? AnyShapeStyle(Theme.neutralFill)))
    }
}
