import AppKit
import Observation

/// Finds sign-in codes in the texts this Mac receives (Settings → Auth → "Find codes in Messages",
/// off until switched on). Codes go to `EmailCodeCenter` like email codes: in Auth for 10 minutes,
/// in AutoFill, and announced under the Messages notification switch. Messages' database is looked
/// at when it changes (and at least every 30 s while on), never the history before the last 10 min.
@Observable
final class MessagesCodeReader {
    nonisolated enum Status: Equatable, Sendable {
        case off
        /// Switched on, but Clipboard2 has no Full Disk Access.
        case needsAccess
        case reading
    }

    private(set) var status: Status = .off

    @ObservationIgnored private let center: EmailCodeCenter
    @ObservationIgnored private let database: MessagesDatabase
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var lastRowID: Int64 = 0

    static let enabledKey = "messagesCodes"
    static let interval: Duration = .seconds(30)

    init(center: EmailCodeCenter, database: MessagesDatabase = .standard, defaults: UserDefaults = .standard) {
        self.center = center
        self.database = database
        self.defaults = defaults
    }

    var isOn: Bool {
        get { access(keyPath: \.status); return defaults.bool(forKey: Self.enabledKey) }
        set {
            defaults.set(newValue, forKey: Self.enabledKey)
            newValue ? start() : stop()
        }
    }

    func start() {
        guard defaults.bool(forKey: Self.enabledKey), task == nil else { return }
        status = .reading
        task = Task { [weak self] in await self?.run() }
    }

    func stop() {
        task?.cancel()
        task = nil
        status = .off
    }

    /// One look: codes in what arrived since the last one.
    func look(now: Date = .now) {
        do {
            let texts = try database.texts(after: lastRowID, since: now.addingTimeInterval(-EmailCode.lifetime))
            if status != .reading { status = .reading }
            for text in texts {
                lastRowID = max(lastRowID, text.rowID)
                if let code = Self.code(in: text) { center.received(code) }
            }
        } catch MessagesDatabaseError.noAccess {
            if status != .needsAccess { status = .needsAccess }
        } catch {
            Log.app.error("Messages codes: \(String(describing: error), privacy: .public)")
        }
    }

    /// The code in a text, filed under its site when one can be told (`SMSOriginMatcher`), else
    /// under its sender. Pure.
    static func code(in text: ReceivedText) -> EmailCode? {
        guard let found = SMSCodeExtractor.extract(text.text) else { return nil }
        let sender = text.sender?.trimmingCharacters(in: .whitespacesAndNewlines)
        let match = SMSOriginMatcher.match(message: text.text, sender: sender, boundDomain: found.boundDomain)
        return EmailCode(code: found.code, source: match?.domain ?? sender ?? "Messages", accountID: EmailCode.messagesAccount,
                         receivedAt: text.date, channel: .messages, sender: sender?.isEmpty == false ? sender : nil)
    }

    private func run() async {
        let changes = MessagesChanges(directory: database.url.deletingLastPathComponent())
        defer { changes.cancel() }
        while !Task.isCancelled {
            look()
            await changes.next(timeout: Self.interval)
        }
    }

    /// System Settings → Privacy & Security → Full Disk Access.
    static func openPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// Wakes when Messages writes its database (its write-ahead log changes), or after a timeout.
private final class MessagesChanges {
    private let waker = Waker()
    private var source: DispatchSourceFileSystemObject?
    private let url: URL

    init(directory: URL) {
        url = directory.appending(path: "chat.db-wal")
        watch()
    }

    private func watch() {
        source?.cancel()
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename],
                                                               queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let source = self.source else { return }
                // A checkpoint can replace the log: watch the new one.
                if !source.data.isDisjoint(with: [.delete, .rename]) { self.watch() }
                self.waker.kick()
            }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        self.source = source
    }

    func next(timeout: Duration) async {
        if source == nil { watch() }
        await waker.wait(timeout)
    }

    func cancel() {
        source?.cancel()
        source = nil
        waker.kick()
    }
}
