import SwiftUI

/// The steps of Settings → Set up SMS codes, worded after what Shortcuts shows on iOS 27, where an
/// automation is a shortcut whose first step is its trigger ("When I receive a message where").
/// iOS 26 and earlier still have the Automation tab and its older screens; `older` says what
/// differs there. docs/features/ios.md → SMS codes.
struct SMSSetupStep: Identifiable {
    enum Picture {
        case openShortcuts, chooseMessage, catchEveryText, runWithoutAsking, addAction, connectMessage, done
    }

    let id: Int
    let title: LocalizedStringKey
    let text: LocalizedStringKey
    /// What's different before iOS 27, if anything.
    var older: LocalizedStringKey?
    /// None for the test step, which shows the test form instead.
    let picture: Picture?

    /// Whether Shortcuts has the iOS 27 editor (automations built into shortcuts).
    static var hasNewEditor: Bool {
        if #available(iOS 27, *) { true } else { false }
    }

    static let all: [SMSSetupStep] = [
        .init(id: 1, title: "Open Shortcuts",
              text: "iOS doesn't let apps make automations, so this takes a few taps in Shortcuts, once. Open Shortcuts, go to **Automation** and tap **+**. If it opens on **Describe a shortcut**, tap **Edit**.",
              older: "Tap **Automation** at the bottom, then **+** or **New Automation**.",
              picture: .openShortcuts),
        .init(id: 2, title: "Choose Message",
              text: "Tap **Automation** and choose **Message**. Then tap the arrow after **When I receive a message where** to show the conditions.",
              older: "Choose **Message**.",
              picture: .chooseMessage),
        .init(id: 3, title: "Catch every text",
              text: "Sender only offers your contacts, and codes come from banks and short numbers. So tap **Sender** in **Sender is** and change it to **Message**, then type a single space. Remove **Message contains code** with its minus button. The “Configure Sender” banner goes away.\n\nA space matches every text of more than one word, so codes arrive whether they say code, PIN, TAN or nothing at all. Texts without a code are ignored.",
              older: "Leave **Sender** as it is. Tap **Message Contains**, type a single space, then tap **Next**.",
              picture: .catchEveryText),
        .init(id: 4, title: "Run without asking",
              text: "Keep **Automation** on and turn **Confirm Before Run** off. It then runs on its own, with no notification.",
              older: "Choose **Run Immediately**, turn off **Notify When Run** and tap **Next**. Then tap **New Blank Automation**.",
              picture: .runWithoutAsking),
        .init(id: 5, title: "Add Clipboard2's action",
              text: "Tap **Search** at the bottom, type **Save Sign-in Code** and tap it. The action comes with Clipboard2; there's nothing to install.",
              older: "Tap **Add Action** and search for **Save Sign-in Code**.",
              picture: .addAction),
        .init(id: 6, title: "Connect the message",
              text: "In the action, tap **Message**, then **Select Variable**, and choose **Shortcut Input**. If Shortcuts adds a **Receive** step at the top, leave it.\n\nTap the arrow on the action, tap **Sender**, choose **Shortcut Input** again, then tap that blue token and pick **Sender**. The sender tells Clipboard2 which site the code is for.",
              older: "Tap **Message** and pick **Shortcut Input**. Tap **Sender**, pick **Shortcut Input** again, then tap that blue token and choose **Sender**.",
              picture: .connectMessage),
        .init(id: 7, title: "Tap Done",
              text: "Tap **Done** or go back to save it. From now on every text runs it: a code goes to Auth for 10 minutes, under its site, and everything else is ignored. The message itself isn't kept.",
              picture: .done),
        .init(id: 8, title: "Test it",
              text: "Paste a text to see the code and site it would save. Nothing is stored.",
              picture: nil),
    ]
}
