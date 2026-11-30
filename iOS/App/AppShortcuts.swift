import AppIntents

/// Clipboard2's actions in Shortcuts, Siri and Spotlight from install, with nothing to set up
/// (docs/features/ios.md → Saving without opening the app, SMS codes).
struct Clipboard2Shortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        // First: the one most people use (Siri, Spotlight, Back Tap, the Action Button).
        AppShortcut(intent: SaveClipboardIntent(),
                    phrases: ["Save clipboard to \(.applicationName)",
                              "Save my clipboard in \(.applicationName)",
                              "Send clipboard to \(.applicationName)",
                              "Save what I copied to \(.applicationName)"],
                    shortTitle: "Save Clipboard",
                    systemImageName: "doc.on.clipboard")
        AppShortcut(intent: SaveSignInCodeIntent(),
                    phrases: ["Save sign-in code in \(.applicationName)",
                              "Save a code with \(.applicationName)"],
                    shortTitle: "Save Sign-in Code",
                    systemImageName: "key.viewfinder")
    }
}
