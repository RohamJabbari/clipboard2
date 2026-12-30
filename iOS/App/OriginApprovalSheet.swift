import SwiftUI

/// An Origin sign-in on another device, to approve here by picking its number, or to deny.
struct OriginApprovalSheet: View {
    let approvals: OriginApprovals
    let prompt: OriginApprovalPrompt

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.l) {
                Text(prompt.title)
                    .font(Theme.Font.heading)
                    .accessibilityAddTraits(.isHeader)
                Text(prompt.detail)
                    .foregroundStyle(Theme.soft)
                stage
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Theme.Space.edge)
            .padding(.top, Theme.Space.s)
        }
        .scrollBounceBehavior(.basedOnSize)
        .paper()
        .motion(Motion.fade, value: prompt.stage)
        .sensoryFeedback(trigger: prompt.stage) { _, stage in
            guard case .done(let outcome) = stage else { return nil }
            return outcome == .approved ? .success : .warning
        }
    }

    @ViewBuilder private var stage: some View {
        switch prompt.stage {
        case .locked, .unlocking:
            Text("Confirm it's you to see the numbers.")
            Button("Unlock") { approvals.unlock() }
                .buttonStyle(.sign)
                .disabled(prompt.stage == .unlocking)
            deny
        case .choosing, .answering:
            Text("Only approve if you are signing in yourself right now. Pick the number shown on \(prompt.request.device):")
            HStack(spacing: 0) {
                ForEach(Array(prompt.request.choices.prefix(3)), id: \.self) { number in
                    Button { approvals.pick(number) } label: {
                        Text("\(number)")
                            .monospacedDigit()
                            .frame(maxWidth: .infinity, minHeight: 72)
                    }
                    .accessibilityLabel("Number \(number)")
                }
            }
            .buttonStyle(WordStyle(font: Theme.Font.title))
            .disabled(prompt.stage == .answering)
            deny
        case .done(let outcome):
            Text(OriginApprovalPrompt.message(outcome, app: prompt.request.app))
                .foregroundStyle(outcome == .approved ? Theme.Tint.done : Theme.Tint.warning)
            Button("Close") { approvals.close() }
                .buttonStyle(.word)
        }
    }

    private var deny: some View {
        Button("Deny", role: .destructive) { approvals.deny() }
            .buttonStyle(.word)
            .disabled(prompt.stage == .answering)
    }
}
