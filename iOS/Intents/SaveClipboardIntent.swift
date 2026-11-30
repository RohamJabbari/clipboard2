import AppIntents
import UIKit
import UniformTypeIdentifiers

/// "Save Clipboard to Clipboard2" (docs/features/ios.md → Saving without opening the app): what
/// you copied goes into Copies as a copy from this iPhone and is uploaded at once, without opening
/// the app. iOS doesn't let apps watch the clipboard, so this is what Siri, Shortcuts, Back Tap,
/// the Action Button and the Control Center control run.
///
/// Given the clipboard as input (Shortcuts' Get Clipboard), iOS asks nothing. Run on its own, it
/// reads the clipboard itself, and iOS may ask to allow pasting (Settings → Apps → Clipboard2 →
/// Paste from Other Apps → Allow stops that).
struct SaveClipboardIntent: AppIntent {
    static let title: LocalizedStringResource = "Save Clipboard to Clipboard2"
    static let description = IntentDescription(
        "Saves what you copied into Clipboard2's Copies and syncs it to your other devices, without opening the app. Give it Get Clipboard as input so iOS doesn't ask to paste.",
        categoryName: "Copies")
    static let openAppWhenRun = false

    @Parameter(title: "Clipboard", description: "What to save: text, a link, an image or files. Leave empty to read the clipboard.",
               inputConnectionBehavior: .connectToPreviousIntentResult)
    var content: [IntentFile]?

    static var parameterSummary: some ParameterSummary {
        Summary("Save \(\.$content) to Clipboard2")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let contents = try await Self.contents(of: content ?? [])
        let outcome = try await QuickSave.live().save(contents)
        return .result(dialog: IntentDialog(stringLiteral: Self.message(for: outcome)))
    }

    /// The input, or the clipboard when there's none.
    @MainActor
    static func contents(of files: [IntentFile]) async throws -> [IncomingContent] {
        if !files.isEmpty {
            let contents = files.compactMap { IncomingContentLoader.load(data: $0.data, type: $0.type, name: $0.filename) }
            guard !contents.isEmpty else { throw SaveClipboardError.empty }
            return contents
        }
        // Counting items doesn't ask to paste; reading them may.
        guard UIPasteboard.general.numberOfItems > 0 else { throw SaveClipboardError.empty }
        let contents = await IncomingContentLoader.loadAll(UIPasteboard.general.itemProviders)
        guard !contents.isEmpty else { throw SaveClipboardError.notAllowed }
        return contents
    }

    static func message(for outcome: QuickSave.Outcome) -> String {
        switch outcome {
        case .uploaded: "Saved to Clipboard2."
        case .waiting: "Saved. It finishes uploading when Clipboard2 next opens."
        case .signedOut: "Saved on this iPhone. Sign in to Clipboard2 to sync it."
        case .signInAgain: "Saved. Sign in again in Clipboard2 to sync it."
        }
    }
}

enum SaveClipboardError: Error, CustomLocalizedStringResourceConvertible {
    case empty
    case notAllowed

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .empty: "The clipboard is empty."
        case .notAllowed: "Clipboard2 couldn't read the clipboard. Allow pasting when iOS asks, or set Settings → Apps → Clipboard2 → Paste from Other Apps to Allow."
        }
    }
}
