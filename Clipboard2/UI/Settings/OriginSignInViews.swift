import SwiftUI
import AppKit

extension OriginWebSignIn {
    /// The window the Origin sheet attaches to: Settings, usually.
    static var anchor: NSWindow? { NSApp.keyWindow ?? NSApp.windows.first(where: \.isVisible) }
}

// Sign in with Origin in Settings → Sync (docs/features/origin-identity.md). Origin says who you
// are; a device you already use unlocks the data. Inline only, like the passwordless views.

/// The way in: Origin's sign-in, then either your other device approves this Mac (the number to
/// pick shows next), or, for a new Origin account, this Mac creates the Clipboard2 account.
struct OriginSignInRows: View {
    let sync: SyncAccount
    @State private var window: SessionWindow = .day
    @State private var acknowledgement = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        Text("Sign in with your Origin account. Origin confirms who you are; your data stays encrypted with keys only your devices hold, so a device you already use approves this Mac.")
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
        SessionWindowPicker(window: $window, acknowledgement: $acknowledgement)
        HStack {
            if let error {
                Text(error).font(.caption).foregroundStyle(.orange)
            }
            Spacer()
            Button {
                start()
            } label: {
                Label("Sign in with Origin", systemImage: "person.badge.key.fill")
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(busy || !window.canStart(acknowledgement: acknowledgement))
        }
    }

    private func start() {
        guard let anchor = OriginWebSignIn.anchor else { return }
        busy = true
        error = nil
        let (window, acknowledgement) = (window, acknowledgement)
        Task {
            defer { busy = false }
            do {
                let grant = try await OriginWebSignIn.run(from: anchor, deviceName: DeviceIdentity.current.name)
                await sync.signInWithOrigin(grant, window: window, acknowledgement: acknowledgement)
            } catch where OriginWebSignIn.isCancel(error) {
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

/// An Origin account without a Clipboard2 account: make one here (this Mac makes every key).
struct OriginCreateAccountSection: View {
    let sync: SyncAccount
    let signup: OriginSignup
    @State private var inviteCode = ""
    @State private var username = ""
    @State private var busy = false

    private var problem: String? {
        if inviteCode.trimmingCharacters(in: .whitespaces).isEmpty { return "Enter your invite code." }
        return SyncAccount.usernameProblem(username)
    }

    var body: some View {
        Section {
            Text("Your Origin account “\(signup.username)” has no Clipboard2 account yet. Already have one from before Origin? Cancel, and on a Mac that's still signed in choose Continue with Origin in Settings → Sync; then sign in here again.")
                .fixedSize(horizontal: false, vertical: true)
            TextField("Invite code", text: $inviteCode, prompt: Text("From someone who uses Sync"))
                .font(.body.monospaced())
            TextField("Username", text: $username, prompt: Text("Shown to your groups and contacts"))
                .textContentType(.nickname)
            Text("No password: this Mac makes and holds your keys, and other devices sign in when you approve them here. Origin can't read your data. Set up recovery right after, in case you lose this Mac.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Cancel") { sync.cancelOriginSignup() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                if let problem, !inviteCode.isEmpty {
                    Text(problem).font(.caption).foregroundStyle(.secondary)
                }
                Button("Create Account") {
                    busy = true
                    let (username, code) = (username, inviteCode)
                    Task {
                        await sync.createOriginAccount(username: username, inviteCode: code)
                        busy = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(problem != nil || busy)
            }
        } header: {
            Text("Create your Clipboard2 account")
        }
        .onAppear { if username.isEmpty { username = signup.username } }
    }
}

/// Shown while this account (or this Mac's session) still dates from before Origin: Continue with
/// Origin moves it. This Mac holds the account key, so no password and no other device is needed;
/// the server retires the password.
struct MoveToOriginSection: View {
    let sync: SyncAccount
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        Section {
            Text("Clipboard2 now signs in with Origin. Continue with Origin once: this Mac keeps your keys and becomes a trusted device, your password is retired, and your other devices sign in with Origin and are approved here.")
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                if let error { Text(error).font(.caption).foregroundStyle(.orange) }
                Spacer()
                Button {
                    move()
                } label: {
                    Label("Continue with Origin", systemImage: "person.badge.key.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(busy)
            }
        } header: {
            Text("Move to Origin")
        }
    }

    private func move() {
        guard let anchor = OriginWebSignIn.anchor else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                let grant = try await OriginWebSignIn.run(from: anchor, deviceName: DeviceIdentity.current.name)
                _ = await sync.linkOrigin(grant)
            } catch where OriginWebSignIn.isCancel(error) {
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

/// Recovering with contacts when no signed-in device is left: Origin says whose account it is.
struct OriginRecoveryRows: View {
    let sync: SyncAccount
    @State private var window: SessionWindow = .day
    @State private var acknowledgement = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        Text("Use this only if you no longer have any signed-in device. Your recovery contacts approve it, then there's a **72-hour wait** during which all your devices are told and can stop it.")
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
        SessionWindowPicker(window: $window, acknowledgement: $acknowledgement)
        HStack {
            if let error { Text(error).font(.caption).foregroundStyle(.orange) }
            Spacer()
            Button("Sign in with Origin and Recover") { start() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(busy || !window.canStart(acknowledgement: acknowledgement))
        }
    }

    private func start() {
        guard let anchor = OriginWebSignIn.anchor else { return }
        busy = true
        error = nil
        let (window, acknowledgement) = (window, acknowledgement)
        Task {
            defer { busy = false }
            do {
                let grant = try await OriginWebSignIn.run(from: anchor, deviceName: DeviceIdentity.current.name)
                await sync.startRecovery(accessToken: grant.accessToken, username: "your account", window: window, acknowledgement: acknowledgement)
                await grant.end()
            } catch where OriginWebSignIn.isCancel(error) {
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

/// Approving Origin sign-ins here: on after any sign-in with Origin on this Mac; a Mac signed in
/// before this version turns it on with one more Origin sign-in.
struct OriginApprovalsSection: View {
    let approvals: OriginApprovals
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        Section {
            HStack {
                Label(approvals.isOn ? "On" : "Off", systemImage: approvals.isOn ? "checkmark.shield.fill" : "shield.slash")
                    .foregroundStyle(approvals.isOn ? Color.green : Color.secondary)
                Spacer()
                if let error { Text(error).font(.caption).foregroundStyle(.orange) }
                if approvals.isOn {
                    Button("Turn Off") { Task { await approvals.forget() } }
                } else {
                    Button("Turn On…") { turnOn() }
                        .disabled(busy)
                }
            }
        } header: {
            Text("Origin Sign-in Requests")
        } footer: {
            Text("When you sign in to an Origin app on another device, this Mac asks for Touch ID and shows three numbers: pick the one on that device.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func turnOn() {
        guard let anchor = OriginWebSignIn.anchor else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                let grant = try await OriginWebSignIn.run(from: anchor, deviceName: DeviceIdentity.current.name)
                await grant.keep()
            } catch where OriginWebSignIn.isCancel(error) {
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
