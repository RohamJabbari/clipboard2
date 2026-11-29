import Foundation
import UserNotifications

/// Turns the server's "New copy from Roham's Mac" into "“Meeting at 3” copied on Roham's Mac"
/// (PROTOCOL.md → Push). The server only has ciphertext; it's opened here, on the device, with the
/// keys in the shared Keychain, and a personal clip is stored so Copies has it at once. Anything
/// that doesn't work out leaves the server's text as it is.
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
        Task { @MainActor in
            let text = await CopyAlert.open(push)
            self.finish(text)
        }
    }

    override func serviceExtensionTimeWillExpire() {
        finish(nil)
    }

    /// Once: the opened text, or what the server said.
    private func finish(_ text: (title: String, body: String)?) {
        let (handler, content) = lock.withLock {
            defer { self.handler = nil }
            return (self.handler, self.content)
        }
        guard let handler, let content else { return }
        if let text {
            content.title = text.title
            content.body = text.body
        }
        handler(content)
    }
}
