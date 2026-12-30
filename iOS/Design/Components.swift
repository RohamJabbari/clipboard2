import SwiftUI

/// A line under a code that shortens as its time runs out; red for the last 5 seconds.
struct CountdownLine: View {
    let fraction: Double
    let secondsLeft: Int

    var body: some View {
        GeometryReader { space in
            ZStack(alignment: .leading) {
                Theme.line
                (secondsLeft <= 5 ? Theme.Tint.danger : Theme.mark)
                    .frame(width: space.size.width * min(max(fraction, 0), 1))
                    .motion(.linear(duration: 1), value: fraction)
            }
        }
        .frame(height: 2.5)
        .accessibilityHidden(true)
    }
}

/// Text with what a search matched marked (yellow, bold).
enum SearchHighlight {
    static func text(_ string: String, query: String) -> AttributedString {
        var result = AttributedString(string)
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return result }
        var searchStart = result.startIndex
        while searchStart < result.endIndex,
              let range = result[searchStart...].range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) {
            result[range].backgroundColor = .yellow.opacity(0.4)
            result[range].inlinePresentationIntent = .stronglyEmphasized
            searchStart = range.upperBound
        }
        return result
    }
}
