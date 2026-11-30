import SwiftUI

/// Settings → Set up SMS codes (docs/features/ios.md → SMS codes): one step per page, each with a
/// picture of what to tap in Shortcuts (`SMSSetupStep`, `SMSSetupPicture`), then a test.
///
/// iOS has no API to create a personal automation, and no URL opens a new automation (Shortcuts'
/// documented URLs open the app, a shortcut, or the editor for a new shortcut). "Save Sign-in
/// Code" is an App Shortcut, so the action is already in Shortcuts with nothing to install.
struct SMSSetupView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var page = SMSSetupStep.all[0].id

    private let steps = SMSSetupStep.all
    private var isLast: Bool { page == steps.last?.id }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                SMSSetupProgress(current: page, total: steps.count)
                    .padding(.horizontal, Theme.Space.l)
                    .padding(.top, Theme.Space.s)
                TabView(selection: $page) {
                    ForEach(steps) { step in
                        SMSSetupPage(step: step).tag(step.id)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                controls
            }
            .background(Theme.canvas)
            .navigationTitle("SMS Codes")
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
            .disabled(page == steps.first?.id)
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
        let target = min(max(page + offset, steps.first?.id ?? page), steps.last?.id ?? page)
        withMotion(Motion.morph) { page = target }
    }
}

/// "Step 3 of 8" and a segmented bar.
private struct SMSSetupProgress: View {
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

/// One step: picture, title, what to do, and the older-iOS wording where it differs.
private struct SMSSetupPage: View {
    let step: SMSSetupStep
    @Environment(\.openURL) private var openURL

    static let shortcutsURL = URL(string: "shortcuts://")!

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.l) {
                if let picture = step.picture {
                    SMSSetupPicture(picture: picture)
                        .frame(maxWidth: .infinity)
                }
                Text(step.title)
                    .font(.title2.weight(.bold))
                    .accessibilityAddTraits(.isHeader)
                Text(step.text)
                if step.picture == .openShortcuts {
                    Button {
                        openURL(Self.shortcutsURL)
                    } label: {
                        Label("Open Shortcuts", systemImage: "arrow.up.forward.app").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }
                if let older = step.older, !SMSSetupStep.hasNewEditor {
                    Label { Text(older) } icon: { Image(systemName: "info.circle") }
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(Text("On this iOS: ") + Text(older))
                }
                if step.picture == nil { SMSSetupTest() }
            }
            .padding(Theme.Space.l)
        }
        .scrollDismissesKeyboard(.interactively)
    }
}

/// Paste a message, see the code and site it would save. Nothing is stored.
private struct SMSSetupTest: View {
    @State private var sample = ""
    @State private var sampleSender = ""

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            TextField("Paste a text message", text: $sample, axis: .vertical)
                .lineLimit(2...6)
            Divider()
            TextField("Sender (optional)", text: $sampleSender)
                .textInputAutocapitalization(.never)
            if !sample.isEmpty {
                let result = SMSCodeExtractor.extract(sample)
                let match = SMSOriginMatcher.match(message: sample, sender: sampleSender.isEmpty ? nil : sampleSender,
                                                   boundDomain: result?.boundDomain)
                Divider()
                LabeledContent("Code", value: result?.code ?? "None found")
                LabeledContent("Site", value: match?.domain ?? "Unknown")
            }
        }
        .padding(Theme.Space.m)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        Text("Then text yourself something like “Your PIN is 4821”: it should appear in Auth. iPhone also suggests codes above the keyboard; this puts them in Auth, under their site.")
            .font(.footnote)
            .foregroundStyle(.secondary)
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
