import SwiftUI

/// Settings → Set up SMS codes (docs/features/ios.md → SMS codes): one step per page, each with a
/// picture of what to tap in Shortcuts (`SMSSetupStep`, `SMSSetupPicture`), then a test.
///
/// iOS has no API to create a personal automation, and no URL opens a new automation (Shortcuts'
/// documented URLs open the app, a shortcut, or the editor for a new shortcut). "Save Sign-in
/// Code" is an App Shortcut, so the action is already in Shortcuts with nothing to install.
struct SMSSetupView: View {
    var body: some View {
        SetupPager(title: "SMS Codes", steps: SMSSetupStep.all) { SMSSetupPage(step: $0) }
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
                    .font(Theme.Font.heading)
                    .accessibilityAddTraits(.isHeader)
                Text(step.text)
                if step.picture == .openShortcuts {
                    Button {
                        openURL(Self.shortcutsURL)
                    } label: {
                        Text("Open Shortcuts")
                    }
                    .buttonStyle(.word)
                }
                if let older = step.older, !SMSSetupStep.hasNewEditor {
                    Text(older)
                        .font(.callout)
                        .foregroundStyle(Theme.soft)
                        .accessibilityLabel(Text("On this iOS: ") + Text(older))
                }
                if step.picture == nil { SMSSetupTest() }
            }
            .padding(Theme.Space.edge)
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
        Text("Then text yourself something like “Your PIN is 4821”: it should appear in Auth. iPhone also suggests codes above the keyboard; this puts them in Auth, under their site.")
            .font(.footnote)
            .foregroundStyle(Theme.soft)
    }
}
