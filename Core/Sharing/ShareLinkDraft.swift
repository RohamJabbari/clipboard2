import Foundation
import Observation

/// One item on its way to a share link, as the Mac pane and the iOS sheet show it: the options,
/// then the link (docs/features/sharing.md → In the apps).
@Observable
final class ShareLinkDraft: Identifiable {
    let id = UUID()
    let item: ShareItem
    /// What's being shared, for the heading ("Home Wi-Fi", "Text").
    let title: String
    var oneTime: Bool
    var expiry: ShareExpiry = .day
    private(set) var made: MadeShare?
    private(set) var isWorking = false
    private(set) var error: String?

    init(item: ShareItem, title: String) {
        self.item = item
        self.title = title
        oneTime = item.isSecret
    }

    /// Seals and uploads once; a second call while it runs (or after) does nothing.
    func create(using make: (ShareItem, ShareExpiry, Bool) async throws -> MadeShare) async {
        guard made == nil, !isWorking else { return }
        isWorking = true
        error = nil
        defer { isWorking = false }
        do {
            made = try await make(item, expiry, oneTime)
        } catch {
            self.error = Self.message(for: error)
        }
    }

    var summary: String {
        guard let made else { return "" }
        let when = made.expiresAt.formatted(date: .abbreviated, time: .shortened)
        return made.oneTime ? "Opens once, until \(when)." : "Works until \(when)."
    }

    static func message(for error: any Error) -> String {
        if let error = error as? ShareError, error == .tooLarge {
            return "Too large to share: at most 64 KB of text or a 10 MB image."
        }
        if let error = error as? SyncAPIError {
            switch error.code {
            case "not_found": return "This sync server doesn't have share links yet."
            case "quota_exceeded": return "Too many open links. Older ones free up when they expire."
            case "too_large": return "Too large to share."
            case "unauthenticated": return "Sign in to sync first."
            case "rate_limited": return "Too many requests. Try again in a moment."
            default: break
            }
            if case .network = error { return "Couldn't reach the sync server." }
        }
        return "Couldn't make the link."
    }
}
