import Foundation

/// What a notification says, the same on the Mac and on iOS. Previews come from `CopyPreview`, so
/// nothing that looks like a password, key or code is ever shown.
nonisolated struct NotificationText: Equatable, Sendable {
    var title: String
    var body: String

    // MARK: My devices

    /// "“Meeting at 3” copied on Roham's iPhone".
    static func copied(_ phrase: String, device: String?) -> NotificationText {
        NotificationText(title: "", body: CopyPreview.copiedOn(phrase, device: device))
    }

    /// "3 copies from Roham's iPhone".
    static func copies(_ count: Int, device: String?) -> NotificationText {
        NotificationText(title: "", body: CopyPreview.copies(count, device: device))
    }

    // MARK: Groups

    /// Title "Ali in Softmaze", body "“Meeting at 3”" (or "Sensitive text", "An image").
    static func group(_ group: String, member: String, phrase: String) -> NotificationText {
        NotificationText(title: groupTitle(group, member: member), body: CopyPreview.capitalized(phrase))
    }

    /// Title "Ali in Softmaze", body "3 new items".
    static func group(_ group: String, member: String, count: Int) -> NotificationText {
        NotificationText(title: groupTitle(group, member: member), body: "\(count) new items")
    }

    private static func groupTitle(_ group: String, member: String) -> String {
        group.isEmpty ? member : "\(member) in \(group)"
    }

    // MARK: Contacts

    /// Title "pat", body "Sent you “Meeting at 3”".
    static func contact(_ person: String, phrase: String) -> NotificationText {
        NotificationText(title: person, body: "Sent you \(phrase)")
    }

    /// Title "pat", body "Sent you 3 items".
    static func contact(_ person: String, count: Int) -> NotificationText {
        NotificationText(title: person, body: "Sent you \(count) items")
    }

    // MARK: Codes

    /// Title "Code 482913 from paypal.com" (or "Sign-in code from paypal.com" when the code isn't
    /// to show), body "In a text from +43 660 1234567" / "In an email to you@example.com".
    static func code(_ code: String, from source: String, channel: CodeChannel, detail: String?,
                     showingCode: Bool = true) -> NotificationText {
        let title = showingCode ? "Code \(code) from \(source)" : "Sign-in code from \(source)"
        let detail = (detail?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
        let body: String
        switch channel {
        case .messages: body = detail.map { "In a text from \($0)" } ?? "In a text message"
        case .email: body = detail.map { "In an email to \($0)" } ?? "In an email"
        }
        return NotificationText(title: title, body: body)
    }
}

/// Where a sign-in code was found.
nonisolated enum CodeChannel: String, Codable, Sendable {
    case messages, email

    var source: NotificationSource {
        switch self {
        case .messages: .messages
        case .email: .email
        }
    }
}
