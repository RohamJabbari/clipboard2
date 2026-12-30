import AppKit
import SwiftUI
@preconcurrency import UserNotifications

// The Mac side of approving Origin sign-ins (OriginApprovals): a floating window with the prompt,
// a notification that brings it back, and the long poll paused while the Mac sleeps.

final class OriginApprovalWindowController: NSObject, NSWindowDelegate {
    private let approvals: OriginApprovals
    private var window: NSWindow?
    private var sleepObservers: [any NSObjectProtocol] = []

    init(approvals: OriginApprovals, notifications: NotificationHub) {
        self.approvals = approvals
        super.init()
        approvals.authenticate = OriginApprovals.deviceOwner
        approvals.onArrival = { notifications.postOriginRequest($0) }
        approvals.onPromptChange = { [weak self] in self?.update() }
        let center = NSWorkspace.shared.notificationCenter
        sleepObservers = [
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { approvals.setAwake(false) }
            },
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { approvals.setAwake(true) }
            },
        ]
    }

    /// The notification was clicked: the prompt comes forward, asking Touch ID again if it was cancelled.
    func open() {
        guard approvals.prompt != nil else { return }
        show()
        approvals.unlock()
    }

    private func update() {
        guard let prompt = approvals.prompt else {
            window?.close()
            return
        }
        if window == nil { show() }
        if !prompt.isOpen { Self.removeNotification() }
    }

    private func show() {
        if let window {
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            return
        }
        let hosting = NSHostingController(rootView: OriginApprovalWindowContent(approvals: approvals))
        hosting.sizingOptions = [.preferredContentSize]
        let window = NSWindow(contentViewController: hosting)
        window.title = "Sign-in Request"
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.backgroundColor = Look.paper
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.delegate = self
        window.center()
        self.window = window
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    /// Closing the window while the request waits says no; after the answer it only closes.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if approvals.prompt?.isOpen == true {
            approvals.deny()
            return false
        }
        approvals.close()
        return true
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        Self.removeNotification()
    }

    private static func removeNotification() {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [NotificationHub.originRequestID])
    }
}

private struct OriginApprovalWindowContent: View {
    let approvals: OriginApprovals

    var body: some View {
        if let prompt = approvals.prompt {
            OriginApprovalView(approvals: approvals, prompt: prompt)
                .frame(width: 400)
                .look()
                .wholePoints()
        }
    }
}

extension NotificationHub {
    /// One at a time: a newer request replaces the notification of the one before.
    static let originRequestID = "origin-request"

    /// Always posted (it isn't one of the per-kind switches): clicking it opens the prompt.
    func postOriginRequest(_ request: OriginDeviceRequest) {
        postAlways(AppNotification(kind: .contacts, text: NotificationText(title: "Sign-in request",
                                                                            body: "\(request.device) wants to sign in to \(request.app)"),
                                   target: .originRequest, itemIDs: [Self.originRequestID], urgency: .timeSensitive,
                                   threadID: "security"))
    }
}
