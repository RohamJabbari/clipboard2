import SwiftUI

// The prompt for an Origin sign-in on another device (OriginApprovals), in the Mac's
// window; the iPhone has its own sheet (iOS/App/OriginApprovalSheet). Keys: 1, 2, 3 pick a number, Esc denies; Deny has the focus at first.

struct OriginApprovalView: View {
    let approvals: OriginApprovals
    let prompt: OriginApprovalPrompt
    @FocusState private var denyFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 36))
                .foregroundStyle(tint)
                .contentTransition(.symbolEffect(.replace))
                .accessibilityHidden(true)
            VStack(spacing: 4) {
                Text(prompt.title)
                    .font(.sign(21))
                    .multilineTextAlignment(.center)
                Text(prompt.detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .fixedSize(horizontal: false, vertical: true)
            stage
        }
        .padding(24)
        .frame(maxWidth: 420)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: prompt.stage)
        .defaultFocus($denyFocused, true)
    }

    @ViewBuilder private var stage: some View {
        switch prompt.stage {
        case .locked, .unlocking:
            Text("Confirm it's you to see the numbers.")
                .font(.callout)
            Button {
                approvals.unlock()
            } label: {
                Label("Unlock", systemImage: "lock.open.fill").frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .buttonStyle(.sign)
            .disabled(prompt.stage == .unlocking)
            denyButton
        case .choosing, .answering:
            Text("Only approve if you are signing in yourself right now. Pick the number shown on \(prompt.request.device):")
                .font(.callout)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                ForEach(Array(prompt.request.choices.prefix(3).enumerated()), id: \.offset) { index, number in
                    Button {
                        approvals.pick(number)
                    } label: {
                        Text("\(number)")
                            .font(.system(size: 34, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .frame(maxWidth: .infinity, minHeight: 64)
                    }
                    .buttonStyle(.word)
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: [])
                    .accessibilityLabel("Number \(number)")
                }
            }
            .disabled(prompt.stage == .answering)
            denyButton
        case .done(let outcome):
            Text(OriginApprovalPrompt.message(outcome, app: prompt.request.app))
                .font(.sign(15, bold: false))
                .foregroundStyle(outcome == .approved ? Color.primary : Look.careful)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                approvals.close()
            } label: {
                Text("Close").frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .keyboardShortcut(.cancelAction)
        }
    }

    private var denyButton: some View {
        Button(role: .destructive) {
            approvals.deny()
        } label: {
            Text("Deny").frame(maxWidth: .infinity)
        }
        .controlSize(.large)
        .keyboardShortcut(.cancelAction)
        .focused($denyFocused)
        .disabled(prompt.stage == .answering)
    }

    private var symbol: String {
        switch prompt.stage {
        case .locked, .unlocking: "lock.fill"
        case .choosing, .answering: "person.badge.key.fill"
        case .done(.approved): "checkmark.circle.fill"
        case .done: "xmark.octagon.fill"
        }
    }

    private var tint: Color {
        switch prompt.stage {
        case .done(.approved): Look.done
        case .done: Look.careful
        default: Look.accent
        }
    }
}
