import SwiftUI

/// Three numbers, enabled after 3 seconds; the right one is the one on the new device.
/// The caller sets the button style and the font.
struct NumberMatchButtons: View {
    let correct: Int
    let onPick: (Int) -> Void
    @State private var choices: [Int] = []
    @State private var armed = false

    var body: some View {
        HStack(spacing: 10) {
            ForEach(choices, id: \.self) { number in
                Button {
                    onPick(number)
                } label: {
                    Text("\(number)").monospacedDigit().frame(minWidth: 44)
                }
                .disabled(!armed)
                .accessibilityLabel("Number \(number)")
            }
        }
        .task {
            if choices.isEmpty { choices = PasswordlessCrypto.choices(correct: correct) }
            try? await Task.sleep(for: .seconds(3))
            armed = true
        }
    }
}
