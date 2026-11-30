import Foundation
import UserNotifications

// Notification sources (docs/features/notifications-contacts.md → Sources), shared by the Mac
// and iOS: each has its own switch in Settings, its own category (the actions it offers) and its
// own thread, so Notification Center groups them.

/// Where a notification comes from.
nonisolated enum NotificationSource: String, CaseIterable, Identifiable, Codable, Sendable {
    /// A copy made on another of your devices.
    case devices
    /// Something new in a group you're in.
    case groups
    /// What a contact sends you (and, on the Mac, contact requests).
    case contacts
    /// A sign-in code in a text message. Mac only: iOS apps can't read texts.
    case messages
    /// A sign-in code in an email.
    case email

    var id: String { rawValue }

    var title: String {
        switch self {
        case .devices: "My devices"
        case .groups: "Groups"
        case .contacts: "Contacts"
        case .messages: "Messages"
        case .email: "Email"
        }
    }

    var summary: String {
        switch self {
        case .devices: "What you copy on your other devices. Passwords and keys show as “Sensitive text”."
        case .groups: "New items from members of your groups. Secrets never show what's in them."
        case .contacts: "What your contacts send you, contact requests and new contacts."
        case .messages: "Sign-in codes found in your text messages, with a Copy button."
        case .email: "Sign-in codes found in your email, with a Copy button."
        }
    }

    /// What the iPhone offers. Codes are found on the Mac and stay there (Messages can't be read
    /// on iOS, and email codes are never synced).
    static let phone: [NotificationSource] = [.devices, .groups, .contacts]

    /// The name the server knows for a source it pushes (`PUT /v1/push-token` → `off`); nil for
    /// sources it never pushes.
    var pushName: String? {
        switch self {
        case .devices, .groups, .contacts: rawValue
        case .messages, .email: nil
        }
    }

    /// The category: Copy and Open, or Open alone for what can't be copied from a notification
    /// (secrets, snippets, summaries of several items). The server sends the same identifiers.
    func category(copyable: Bool) -> String {
        "c2." + rawValue + (copyable ? "" : ".open")
    }

    /// Notification Center's thread: one per source, and one per group.
    func thread(group: String? = nil) -> String {
        if self == .groups, let group { return "groups:" + group }
        return rawValue
    }

    /// The source a category belongs to (the inverse of `category(copyable:)`).
    init?(category: String) {
        let parts = category.split(separator: ".")
        guard parts.count >= 2, parts[0] == "c2", let source = NotificationSource(rawValue: String(parts[1])) else { return nil }
        self = source
    }

    /// How loudly: codes are wanted now, a pile of copies isn't.
    func urgency(count: Int = 1) -> NotificationUrgency {
        switch self {
        case .messages, .email: .timeSensitive
        case .devices, .groups, .contacts: count > 1 ? .passive : .active
        }
    }
}

/// The interruption level, as both platforms set it. Time Sensitive needs the entitlement; without
/// it the system treats it as active.
nonisolated enum NotificationUrgency: String, Codable, Sendable {
    case passive, active, timeSensitive

    var level: UNNotificationInterruptionLevel {
        switch self {
        case .passive: .passive
        case .active: .active
        case .timeSensitive: .timeSensitive
        }
    }
}

/// The buttons on a notification, and what a notification carries for them.
nonisolated enum NotificationAction {
    static let copy = "c2.copy"
    static let open = "c2.open"

    /// Every category both apps register: one per source, with and without Copy. Copy runs in
    /// the background on the Mac; on iOS it opens the app, which then copies (a background app
    /// can't be relied on to write the clipboard).
    static var categories: Set<UNNotificationCategory> {
        #if os(iOS)
        let copyOptions: UNNotificationActionOptions = [.foreground]
        #else
        let copyOptions: UNNotificationActionOptions = []
        #endif
        let copy = UNNotificationAction(identifier: Self.copy, title: "Copy", options: copyOptions,
                                        icon: UNNotificationActionIcon(systemImageName: "doc.on.doc"))
        let open = UNNotificationAction(identifier: Self.open, title: "Open", options: [.foreground],
                                        icon: UNNotificationActionIcon(systemImageName: "arrow.up.forward.app"))
        var all = Set<UNNotificationCategory>()
        for source in NotificationSource.allCases {
            all.insert(UNNotificationCategory(identifier: source.category(copyable: true), actions: [copy, open],
                                              intentIdentifiers: [], options: []))
            all.insert(UNNotificationCategory(identifier: source.category(copyable: false), actions: [open],
                                              intentIdentifiers: [], options: []))
        }
        return all
    }
}
