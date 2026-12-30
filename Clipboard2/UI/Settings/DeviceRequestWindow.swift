import AppKit
import SwiftUI

/// A new device asks to be let in: the card of Settings → Sync in a floating window, because the
/// person is looking at the new device and a notification is easily missed (or not allowed). It never
/// takes the keyboard focus: anyone who knows the username can ask. Closing it leaves the request in
/// Settings → Sync; it closes by itself once every request is answered or over.
final class DeviceRequestWindowController: NSObject, NSWindowDelegate {
    private let sync: SyncAccount
    private var window: NSWindow?

    init(sync: SyncAccount, notifications: NotificationHub) {
        self.sync = sync
        super.init()
        sync.onDeviceRequest = { [weak self] device in
            notifications.postDeviceRequest(from: device)
            self?.show()
        }
    }

    /// The notification was clicked: the numbers, or Settings → Sync when the request is over.
    func open() {
        guard !sync.deviceRequests.isEmpty else { return SettingsOpener.open(tab: .sync) }
        show()
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    private func show() {
        if window == nil {
            let hosting = NSHostingController(rootView: DeviceRequestWindowContent(sync: sync) { [weak self] in self?.window?.close() })
            hosting.sizingOptions = [.preferredContentSize]
            let window = NSWindow(contentViewController: hosting)
            window.title = "Clipboard2 Sync"
            window.styleMask = [.titled, .closable]
            // Paper up to the edge, like the other windows.
            window.titlebarAppearsTransparent = true
            window.backgroundColor = Look.paper
            window.isReleasedWhenClosed = false
            window.level = .floating
            window.delegate = self
            window.center()
            self.window = window
        }
        window?.orderFrontRegardless()
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
    }
}

extension NotificationHub {
    /// Always posted, like the other security alerts: clicking it opens the numbers.
    func postDeviceRequest(from device: String) {
        postAlways(AppNotification(kind: .contacts,
                                   text: NotificationText(title: "“\(device)” wants to sign in to Clipboard2",
                                                          body: "Click here, then pick the number it shows."),
                                   target: .deviceRequest, urgency: .timeSensitive, threadID: "security"))
    }
}

private struct DeviceRequestWindowContent: View {
    let sync: SyncAccount
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(sync.deviceRequests) { DeviceRequestCard(sync: sync, request: $0) }
        }
        .padding(20)
        .frame(width: 460, alignment: .leading)
        .look()
        .wholePoints()
        .onChange(of: sync.deviceRequests.isEmpty) { _, none in
            if none { close() }
        }
    }
}
