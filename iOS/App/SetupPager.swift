import SwiftUI

/// A setup guide, one step per page: a progress bar, the pages, and Back and Next (Finish on the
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
                    .padding(.horizontal, Theme.Space.l)
                    .padding(.top, Theme.Space.s)
                TabView(selection: $current) {
                    ForEach(steps) { step in
                        page(step).tag(step.id)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                controls
            }
            .background(Theme.canvas)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    private var controls: some View {
        HStack(spacing: Theme.Space.m) {
            Button {
                go(by: -1)
            } label: {
                Label("Back", systemImage: "chevron.left").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(current == steps.first?.id)
            .keyboardShortcut(.leftArrow, modifiers: .command)

            if isLast {
                Button {
                    dismiss()
                } label: {
                    Text("Finish").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button {
                    go(by: 1)
                } label: {
                    Label("Next", systemImage: "chevron.right")
                        .labelStyle(TrailingIconLabelStyle())
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .controlSize(.large)
        .padding(Theme.Space.l)
    }

    private func go(by offset: Int) {
        let target = min(max(current + offset, steps.first?.id ?? current), steps.last?.id ?? current)
        withMotion(Motion.morph) { current = target }
    }
}

/// "Step 3 of 8" and a segmented bar.
private struct SetupProgress: View {
    let current: Int
    let total: Int

    var body: some View {
        VStack(spacing: Theme.Space.xs) {
            HStack(spacing: Theme.Space.xs) {
                ForEach(1...total, id: \.self) { index in
                    Capsule()
                        .fill(index <= current ? AnyShapeStyle(.tint) : AnyShapeStyle(Theme.neutralFill))
                        .frame(height: 4)
                }
            }
            .motion(value: current)
            Text("Step \(current) of \(total)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(current) of \(total)")
    }
}

/// "Next ›": the icon after the title.
private struct TrailingIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: Theme.Space.xs) {
            configuration.title
            configuration.icon
        }
    }
}
