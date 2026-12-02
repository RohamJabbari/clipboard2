import LocalAuthentication
import Observation

/// Auth asks for Face ID, Touch ID or the passcode each time it's opened: switching to its tab,
/// or coming back to the app while it shows. Once unlocked, passwords and codes in it show and
/// copy without asking again. Leaving the tab or sending the app to the background locks it.
@Observable
final class AuthLock {
    enum State: Equatable { case locked, unlocking, unlocked }

    private(set) var state: State = .locked
    /// The Auth tab is the one showing.
    private(set) var isShowing = false
    /// Set by going to the background, so the prompt's own inactive → active round trip (or a
    /// cancelled prompt) doesn't ask again on its own.
    private var returningFromBackground = false
    /// Bumped by every lock, so an answer that arrives after the tab was left is ignored.
    private var generation = 0
    private let authenticate: (String) async -> Bool

    static let reason = "Open Auth to see your passwords and codes"

    init(authenticate: @escaping (String) async -> Bool = AuthLock.deviceOwner) {
        self.authenticate = authenticate
    }

    var isUnlocked: Bool { state == .unlocked }

    /// Asks once; cancelling or failing stays locked.
    func unlock() async {
        guard state == .locked else { return }
        state = .unlocking
        let attempt = generation
        let granted = await authenticate(Self.reason)
        guard attempt == generation else { return }
        state = granted ? .unlocked : .locked
    }

    /// Asks now, whatever the state: for a step that hands a secret to someone else (a share link),
    /// which needs the person holding the phone now, not one who opened Auth earlier.
    func confirm(reason: String) async -> Bool {
        await authenticate(reason)
    }

    func lock() {
        generation += 1
        state = .locked
    }

    /// The user switched to the Auth tab.
    func show() async {
        isShowing = true
        await unlock()
    }

    /// The user switched to another tab.
    func hide() {
        isShowing = false
        lock()
    }

    func enteredBackground() {
        lock()
        returningFromBackground = true
    }

    /// Back in front: asks again if Auth is the tab showing.
    func becameActive() async {
        guard returningFromBackground else { return }
        returningFromBackground = false
        if isShowing { await unlock() }
    }

    /// Face ID / Touch ID with the passcode as fallback. A device without a passcode can't
    /// protect anything, so it isn't asked.
    nonisolated static func deviceOwner(reason: String) async -> Bool {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else { return true }
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
    }
}
