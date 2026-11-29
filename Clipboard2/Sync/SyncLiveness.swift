import AppKit
import Network

/// Keeps background sync live while signed in (PROTOCOL.md → Heads, Client use): a held heads poll
/// must survive sleep and network changes, and a menu bar app with no window would otherwise be
/// put in App Nap, which defers its timers and network callbacks for many seconds (new copies only
/// showed once the panel opened and woke the app).
final class SyncLiveness {
    private let sync: SyncAccount
    private var activity: (any NSObjectProtocol)?
    private var wakeObserver: (any NSObjectProtocol)?
    private let paths = NWPathMonitor()
    /// The last path seen, so the first report (at start) isn't taken for a change.
    private var lastPath: (status: NWPath.Status, interfaces: [String])?

    init(sync: SyncAccount) {
        self.sync = sync
    }

    func start() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sync.connectivityChanged() }
        }
        paths.pathUpdateHandler = { [weak self] path in
            let now = (path.status, path.availableInterfaces.map(\.name))
            Task { @MainActor in self?.pathChanged(now) }
        }
        paths.start(queue: .global(qos: .utility))
    }

    private func pathChanged(_ path: (status: NWPath.Status, interfaces: [String])) {
        defer { lastPath = path }
        guard let lastPath, lastPath.status != path.status || lastPath.interfaces != path.interfaces,
              path.status == .satisfied else { return }
        sync.connectivityChanged()
    }

    /// Signed in: no App Nap (idle system sleep still happens; a waiting poll costs no CPU).
    func setSignedIn(_ signedIn: Bool) {
        if signedIn, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep],
                                                             reason: "Receiving copies from your other devices")
        } else if !signedIn, let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }
}
