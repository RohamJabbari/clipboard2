import Foundation
import UserNotifications

/// Turns the server's "New copy from Roham's Mac" into "“Meeting at 3” copied on Roham's Mac"
/// (PROTOCOL.md → Push), with the category (Copy, Open) and thread of its source. The server only
/// has ciphertext; it's opened here, on the device, with the keys in the shared Keychain, and a
/// personal clip is stored so Copies has it at once. Something already seen in the app, or from a
/// source switched off on a server that doesn't know it yet, arrives quietly. Anything that doesn't
/// work out leaves the server's text as it is.
nonisolated final class NotificationService: UNNotificationServiceExtension, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: ((UNNotificationContent) -> Void)?
    private var content: UNMutableNotificationContent?

    override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        let content = (request.content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
        lock.withLock {
            handler = contentHandler
            self.content = content
        }
        guard let push = CopyPush(userInfo: request.content.userInfo) else { return finish(nil) }
        let category = request.content.categoryIdentifier
        Task { @MainActor in
            let (source, text) = await PushNotice.open(push, category: category)
            let quiet = PushNotice.isQuiet(source: source, itemId: push.itemId, prefs: .load(),
                                           seen: .load(SharedContainer.defaults, key: PushNotice.seenKey))
            self.finish(Presentation(text: text, source: source, group: push.spaceId, quiet: quiet))
        }
    }

    override func serviceExtensionTimeWillExpire() {
        finish(nil)
    }

    /// What the opened push changes.
    private struct Presentation {
        var text: NotificationText?
        var source: NotificationSource
        var group: String
        var quiet: Bool
    }

    /// Once: the opened text and its source, or what the server said.
    private func finish(_ presentation: Presentation?) {
        let (handler, content) = lock.withLock {
            defer { self.handler = nil }
            return (self.handler, self.content)
        }
        guard let handler, let content else { return }
        if let presentation {
            if let text = presentation.text {
                content.title = text.title
                content.body = text.body
            }
            content.categoryIdentifier = presentation.source.category(copyable: true)
            content.threadIdentifier = presentation.source.thread(group: presentation.group)
            if presentation.quiet {
                content.interruptionLevel = .passive
                content.sound = nil
            }
        }
        handler(content)
    }
}
