import AppIntents
import SwiftUI
import WidgetKit

/// "Clipboard2 Controls" (docs/features/ios.md → Saving without opening the app): controls for
/// Control Center, the Lock Screen and the Action Button (iOS 18 and later).
@main
struct Clipboard2Controls: WidgetBundle {
    var body: some Widget {
        SaveClipboardControl()
    }
}

/// "Save clipboard": runs `SaveClipboardIntent` with no input, so it reads the clipboard itself.
struct SaveClipboardControl: ControlWidget {
    static let kind = "at.softmaze.Clippy.ios.save-clipboard"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: SaveClipboardIntent()) {
                Label("Save clipboard", systemImage: "doc.on.clipboard")
            }
        }
        .displayName("Save clipboard")
        .description("Saves what you copied into Clipboard2 and syncs it to your other devices.")
    }
}
