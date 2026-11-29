import Foundation

/// Where a secret is being used, which decides when Touch ID is asked for.
nonisolated enum SecretUse: Sendable {
    /// Showing or copying inside Auth, or anything else in the app (editing, sharing).
    case app
    /// Pasting, copying or filling a secret or password from a shortcut (slots, the panel's
    /// Return and ⌘C, the services menu).
    case shortcut
}

/// When secrets need Touch ID (or the login password):
/// - Opening Auth asks once. While it stays open, showing and copying need nothing more; leaving
///   it (another chip, closing the panel) locks it, and coming back asks again.
/// - A shortcut paste asks at most every 10 minutes: after it was allowed, shortcut pastes work
///   without asking until 10 minutes have passed.
nonisolated struct SecretAccess: Equatable, Sendable {
    static let shortcutWindow: TimeInterval = 10 * 60

    /// Auth is open and was unlocked on the way in.
    private(set) var authOpen = false
    /// Shortcut pastes are allowed until then.
    private(set) var shortcutUntil: Date?

    /// Allowed without asking: anything while Auth is open, shortcuts inside their window.
    func allows(_ use: SecretUse, now: Date) -> Bool {
        if authOpen { return true }
        switch use {
        case .app: return false
        case .shortcut: return shortcutUntil.map { now < $0 } ?? false
        }
    }

    /// Touch ID succeeded for `use`; a shortcut's window starts now.
    mutating func granted(_ use: SecretUse, now: Date) {
        if use == .shortcut { shortcutUntil = now.addingTimeInterval(Self.shortcutWindow) }
    }

    /// Touch ID succeeded on the way into Auth.
    mutating func openedAuth() { authOpen = true }

    mutating func leftAuth() { authOpen = false }

    /// Sleep, screen lock or Lock Now: everything asks again.
    mutating func lock() {
        authOpen = false
        shortcutUntil = nil
    }
}
