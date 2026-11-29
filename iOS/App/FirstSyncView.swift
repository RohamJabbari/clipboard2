import SwiftUI

/// Right after signing in: the first sync on its own screen, with a progress bar and a
/// percentage (docs/features/ios.md → Sign-in). An error shows with Try Again.
struct FirstSyncView: View {
    @Environment(AppModel.self) private var model
    let state: AppModel.FirstSync

    private var failed: Bool { state.error != nil }

    var body: some View {
        VStack(spacing: Theme.Space.xl) {
            Spacer()
            ZStack {
                Circle()
                    .fill(failed ? AnyShapeStyle(Theme.Tint.warning) : AnyShapeStyle(Theme.brandGradient))
                    .frame(width: 120, height: 120)
                    .opacity(0.14)
                if failed {
                    ContentBadge(kind: .symbol("exclamationmark.icloud.fill", Theme.Tint.warning), size: 80)
                } else {
                    BrandMark(size: 80, symbol: "arrow.triangle.2.circlepath.icloud.fill")
                        .symbolEffect(.pulse, isActive: true)
                }
            }
            VStack(spacing: Theme.Space.s) {
                Text(failed ? "Sync Stopped" : "Setting Up Clipboard2")
                    .font(.title2.bold())
                Text("Downloading your copies, saved items and passwords. This happens once; after that, only changes sync.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            progress
            if let error = state.error {
                VStack(spacing: Theme.Space.m) {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(Theme.Tint.danger)
                        .multilineTextAlignment(.center)
                    Button("Try Again") {
                        Task { await model.runFirstSync() }
                    }
                    .buttonStyle(.prominent)
                    Button("Skip for Now") { model.skipFirstSync() }
                        .fontWeight(.medium)
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
            Spacer()
        }
        .padding(Theme.Space.xxl)
        .frame(maxWidth: 480)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.canvas)
        .motion(Motion.morph, value: state.error)
    }

    /// A thick rounded bar on a card, the status line and the percentage under it.
    private var progress: some View {
        VStack(spacing: Theme.Space.s) {
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.neutralFill)
                    Capsule()
                        .fill(failed ? AnyShapeStyle(Theme.Tint.warning) : AnyShapeStyle(Theme.brandGradient))
                        .frame(width: max(10, geometry.size.width * state.fraction))
                        .motion(.easeOut(duration: 0.25), value: state.fraction)
                }
            }
            .frame(height: 10)
            HStack {
                Text(state.progress.status)
                    .lineLimit(1)
                Spacer()
                Text("\(state.percent) %")
                    .fontWeight(.semibold)
                    .monospacedDigit()
                    .contentTransition(.numericText(value: Double(state.percent)))
                    .motion(Motion.quick, value: state.percent)
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .padding(Theme.Space.l)
        .card()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Sync progress")
        .accessibilityValue("\(state.percent) percent, \(state.progress.status)")
    }
}
