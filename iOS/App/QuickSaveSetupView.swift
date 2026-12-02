import SwiftUI
import UIKit

/// Settings → Save copies without opening the app (docs/features/ios.md → Saving without opening
/// the app): the ways to run "Save Clipboard to Clipboard2", one per page. iOS doesn't let an app
/// watch the clipboard or set these up for the user, so this shows where to tap.
struct QuickSaveSetupView: View {
    var body: some View {
        SetupPager(title: "Save Without Opening", steps: QuickSaveStep.all) { QuickSavePage(step: $0) }
    }
}

struct QuickSaveStep: Identifiable {
    enum Link {
        case shortcuts, appSettings

        var title: LocalizedStringKey {
            switch self {
            case .shortcuts: "Open Shortcuts"
            case .appSettings: "Open Clipboard2's Settings"
            }
        }

        var url: URL {
            switch self {
            case .shortcuts: URL(string: "shortcuts://")!
            case .appSettings: URL(string: UIApplication.openSettingsURLString)!
            }
        }
    }

    let id: Int
    let title: LocalizedStringKey
    let text: LocalizedStringKey
    let symbol: String
    let tint: Color
    /// What it needs, if not every iPhone has it.
    var needs: LocalizedStringKey?
    var link: Link?

    static let all: [QuickSaveStep] = [
        .init(id: 1, title: "Copy, then one tap",
              text: "iOS doesn't let apps watch the clipboard or run in the background, so Clipboard2 can't see a copy on its own. Instead, after you copy, one tap or gesture saves it into Copies and sends it to your other devices, without opening Clipboard2.\n\nYou can also tell Siri “Save clipboard to Clipboard2”.",
              symbol: "doc.on.clipboard.fill", tint: Theme.Tint.saved),
        .init(id: 2, title: "Control Center",
              text: "Swipe down from the top-right corner, tap **+** at the top left, then **Add a Control**. Search for **Clipboard2** and tap **Save clipboard**. Copy something, then tap the control.",
              symbol: "switch.2", tint: .gray, needs: "iOS 18 or later."),
        .init(id: 3, title: "Lock Screen",
              text: "Touch and hold the Lock Screen and tap **Customize**, then **Lock Screen**. Remove one of the buttons at the bottom with **−**, tap **+** in its place and choose **Save clipboard**.",
              symbol: "lock.fill", tint: Theme.Tint.code, needs: "iOS 18 or later."),
        .init(id: 4, title: "Action Button",
              text: "Open **Settings** → **Action Button**, swipe to **Controls**, tap **Choose a Control** and pick **Save clipboard** under Clipboard2. Then a press of the button saves what you copied.",
              symbol: "hand.point.up.left.fill", tint: Theme.Tint.sensitive, needs: "iPhone 15 Pro or later, iOS 18 or later."),
        .init(id: 5, title: "Back Tap",
              text: "In Shortcuts, tap **+**, add **Get Clipboard**, then **Save Clipboard to Clipboard2** (it takes the clipboard on its own), and tap **Done**.\n\nThen open **Settings** → **Accessibility** → **Touch** → **Back Tap** → **Double Tap** and pick that shortcut. A double tap on the back of your iPhone saves what you copied.",
              symbol: "hand.tap.fill", tint: Theme.Tint.message, link: .shortcuts),
        .init(id: 6, title: "Allow pasting",
              text: "The control, the Action Button and Siri read the clipboard themselves, so iOS may ask to **Allow Paste** each time. To stop it asking, open **Settings** → **Apps** → **Clipboard2** → **Paste from Other Apps** and choose **Allow**.\n\nA shortcut that starts with **Get Clipboard** hands the clipboard over instead, so Clipboard2 doesn't ask.",
              symbol: "hand.raised.fill", tint: Theme.Tint.warning, link: .appSettings),
        .init(id: 7, title: "Where it goes",
              text: "Each save lands in **Copies** as a copy from this iPhone and is uploaded at once. If it can't be uploaded right then, it shows as waiting to upload and goes up the next time Clipboard2 opens.",
              symbol: "checkmark.circle.fill", tint: Theme.Tint.authenticator),
    ]
}

/// One way: its symbol, title, what to do, what it needs, and a link where one helps.
private struct QuickSavePage: View {
    let step: QuickSaveStep
    @Environment(\.openURL) private var openURL

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.l) {
                ContentBadge(kind: .symbol(step.symbol, step.tint), size: 88)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Theme.Space.l)
                    .accessibilityHidden(true)
                Text(step.title)
                    .font(.title2.weight(.bold))
                    .accessibilityAddTraits(.isHeader)
                Text(step.text)
                if let needs = step.needs {
                    Label { Text(needs) } icon: { Image(systemName: "info.circle") }
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if let link = step.link {
                    Button {
                        openURL(link.url)
                    } label: {
                        Label(link.title, systemImage: "arrow.up.forward.app").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }
            }
            .padding(Theme.Space.l)
        }
    }
}
