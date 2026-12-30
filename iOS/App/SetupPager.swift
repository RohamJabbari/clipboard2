import SwiftUI

/// A setup guide, one step per page: the wire as progress, the pages, and Back and Next (Finish on the
/// last). Settings → Set up SMS codes and Save copies without opening the app.
struct SetupPager<Step: Identifiable, Page: View>: View where Step.ID == Int {
    let title: LocalizedStringKey
    let steps: [Step]
    @ViewBuilder let page: (Step) -> Page

    @Environment(\.dismiss) private var dismiss
    @State private var current: Int

    init(title: LocalizedStringKey, steps: [Step], @ViewBuilder page: @escaping (Step) -> Page) {
        self.title = title
        self.steps = steps
        self.page = page
        _current = State(initialValue: steps.first?.id ?? 1)
    }

    private var isLast: Bool { current == steps.last?.id }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                SetupProgress(current: current, total: steps.count)
                    .padding(.top, Theme.Space.s)
                TabView(selection: $current) {
                    ForEach(steps) { step in
                        page(step).tag(step.id)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                controls
            }
            .background(Theme.page)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.font(Theme.Font.word) }
            }
        }
    }

    private var controls: some View {
        HStack(spacing: Theme.Space.l) {
            Button("Back") { go(by: -1) }
                .buttonStyle(.word)
                .disabled(current == steps.first?.id)
                .keyboardShortcut(.leftArrow, modifiers: .command)
            Button(isLast ? "Finish" : "Next") {
                if isLast { dismiss() } else { go(by: 1) }
            }
            .buttonStyle(.sign)
            .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, Theme.Space.edge)
        .padding(.vertical, Theme.Space.m)
    }

    private func go(by offset: Int) {
        let target = min(max(current + offset, steps.first?.id ?? current), steps.last?.id ?? current)
        withMotion(Motion.morph) { current = target }
    }
}

/// "Step 3 of 8" and the wire, drawn as far as the guide has come.
private struct SetupProgress: View {
    let current: Int
    let total: Int

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            Wire(share: Double(current) / Double(max(total, 1)))
                .motion(.easeInOut(duration: 0.45), value: current)
            Text("Step \(current) of \(total)")
                .font(Theme.Font.section)
                .foregroundStyle(Theme.soft)
                .contentTransition(.numericText())
                .motion(Motion.quick, value: current)
                .padding(.horizontal, Theme.Space.edge)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(current) of \(total)")
    }
}
