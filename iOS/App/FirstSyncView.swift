import SwiftUI

/// Right after signing in: the first sync on its own screen, with a progress bar and a
/// percentage (docs/features/ios.md → Sign-in). An error shows with Try Again.
struct FirstSyncView: View {
    @Environment(AppModel.self) private var model
    let state: AppModel.FirstSync

    var body: some View {
        VStack(spacing: 28) {
            Spacer()
            Image(systemName: state.error == nil ? "arrow.triangle.2.circlepath.icloud" : "exclamationmark.icloud")
                .font(.system(size: 60))
                .foregroundStyle(state.error == nil ? Color.accentColor : .orange)
                .symbolEffect(.pulse, isActive: state.error == nil)
                .accessibilityHidden(true)
            VStack(spacing: 8) {
                Text(state.error == nil ? "Setting Up Clipboard2" : "Sync Stopped")
                    .font(.title2.bold())
                Text("Downloading your copies, saved items and passwords. This happens once; after that, only changes sync.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            VStack(spacing: 8) {
                ProgressView(value: state.fraction)
                    .progressViewStyle(.linear)
                    .tint(state.error == nil ? Color.accentColor : .orange)
                    .animation(.easeOut(duration: 0.25), value: state.fraction)
                HStack {
                    Text(state.progress.status)
                    Spacer()
                    Text("\(state.percent) %")
                        .monospacedDigit()
                        .contentTransition(.numericText(value: Double(state.percent)))
                        .animation(.snappy, value: state.percent)
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Sync progress")
            .accessibilityValue("\(state.percent) percent, \(state.progress.status)")

            if let error = state.error {
                VStack(spacing: 12) {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                    Button {
                        Task { await model.runFirstSync() }
                    } label: {
                        Text("Try Again").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    Button("Skip for Now") { model.skipFirstSync() }
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
            Spacer()
        }
        .padding(32)
        .frame(maxWidth: 480)
        .animation(.snappy, value: state.error)
    }
}
