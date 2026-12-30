import SwiftUI

/// Right after signing in: the first sync on its own screen, the wire drawing itself across it as
/// it goes on, with a percentage (docs/features/ios.md → Sign-in). An error shows with Try again.
struct FirstSyncView: View {
    @Environment(AppModel.self) private var model
    let state: AppModel.FirstSync

    private var failed: Bool { state.error != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer()
            Wire(share: state.fraction, color: failed ? Theme.Tint.danger : Theme.mark)
                .motion(.easeOut(duration: 0.4), value: state.fraction)
                .padding(.bottom, Theme.Space.xxl)
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                Text("\(state.percent) %")
                    .font(Theme.Font.heroNumber)
                    .monospacedDigit()
                    .contentTransition(.numericText(value: Double(state.percent)))
                    .motion(Motion.quick, value: state.percent)
                Text(failed ? "Sync stopped" : state.progress.status)
                    .font(Theme.Font.rowTitle)
                    .lineLimit(1)
                Text(state.error ?? "Your copies, saved items and passwords come here once. After that, only changes sync.")
                    .font(.callout)
                    .foregroundStyle(failed ? Theme.Tint.danger : Theme.soft)
                if failed {
                    VStack(alignment: .leading, spacing: Theme.Space.xs) {
                        Button("Try again") { Task { await model.runFirstSync() } }
                            .buttonStyle(.sign)
                        Button("Skip for now") { model.skipFirstSync() }
                            .buttonStyle(.word)
                    }
                    .padding(.top, Theme.Space.l)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .frame(maxWidth: 480, alignment: .leading)
            .padding(.horizontal, Theme.Space.edge)
            .accessibilityElement(children: .contain)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(Theme.page)
        .motion(Motion.morph, value: state.error)
    }
}
