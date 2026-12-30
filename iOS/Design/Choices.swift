import SwiftUI

/// One of a few values, as a row of words that scrolls. The picked one is dark and bold.
struct Choices<Value: Hashable & Identifiable>: View {
    let values: [Value]
    @Binding var selection: Value
    let title: (Value) -> String

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Space.xl) {
                    ForEach(values) { value in
                        let on = value == selection
                        Button {
                            withMotion(Motion.morph) { selection = value }
                        } label: {
                            // Bold takes more room: it's kept free, so the words beside it stay put.
                            Text(title(value)).font(.sign(19, relativeTo: .body)).hidden()
                                .overlay(alignment: .leading) { Text(title(value)).font(.sign(19, bold: on, relativeTo: .body)).fixedSize() }
                                .foregroundStyle(on ? Theme.ink : Theme.soft)
                                .frame(minWidth: 30, minHeight: 44, alignment: .leading)
                                .contentShape(.rect)
                        }
                        .buttonStyle(.dim)
                        .accessibilityLabel("\(title(value)) filter")
                        .accessibilityAddTraits(on ? .isSelected : [])
                        .id(value)
                    }
                }
                .padding(.horizontal, Theme.Space.edge)
            }
            .onChange(of: selection) { withMotion(Motion.morph) { scroll.scrollTo(selection, anchor: .center) } }
            .sensoryFeedback(.selection, trigger: selection)
        }
    }
}
