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
    @State private var linking = false

    private var problem: String? {
        if inviteCode.trimmingCharacters(in: .whitespaces).isEmpty { return "Enter your invite code." }
        return SyncAccount.usernameProblem(username)
    }

    var body: some View {
        Section {
            Text("Your Origin account “\(signup.username)” has no Clipboard2 account yet.")
                .fixedSize(horizontal: false, vertical: true)
            Picker("Clipboard2 account", selection: $linking) {
                Text("I'm new here").tag(false)
                Text("Link the one I have").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            if linking {
                PasswordLinkRows(sync: sync, onCancel: { sync.cancelOriginSignup() })
            } else {
                createRows
            }
        } header: {
            Text(linking ? "Link your Clipboard2 account" : "Create your Clipboard2 account")
        }
        .onAppear { if username.isEmpty { username = signup.username } }
        .onChange(of: linking) { sync.clearMessages() }
    }

    @ViewBuilder private var createRows: some View {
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
    }
}

/// The email and password of an account from before Origin: proves it is yours and brings its keys
/// here, so it can be linked. The password itself never leaves this Mac.
struct PasswordLinkRows: View {
    let sync: SyncAccount
    var email = ""
    var onCancel: (() -> Void)?
    @State private var typedEmail = ""
    @State private var password = ""

    private var ready: Bool { typedEmail.contains("@") && !password.isEmpty }

    var body: some View {
        TextField("Email", text: $typedEmail)
            .textContentType(.username)
            .onAppear { if typedEmail.isEmpty { typedEmail = email } }
        SecureField("Clipboard2 password", text: $password)
            .textContentType(.password)
            .onSubmit { if ready { signIn() } }
        Text("Everything in that account stays. Your username and email come from Origin from then on. If that account never had a password, choose Link to Origin on a device that's signed in to it.")
            .font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        HStack {
            if let onCancel {
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
            }
            Spacer()
            Button(sync.originSignup == nil ? "Sign In" : "Sign In and Link") { signIn() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!ready)
        }
    }

    private func signIn() {
        let (email, password) = (typedEmail, password)
        self.password = ""
        Task { await sync.signInToLink(email: email, password: password) }
    }
}

/// Both this Mac's account and the one the Origin account already opens are yours: which one stays?
struct OriginConflictSection: View {
    let sync: SyncAccount
    let conflict: OriginLinkConflict

    var body: some View {
        Section {
            Text("Your Origin account already opens another Clipboard2 account: \(conflict.other.summary). Origin can open only one, and the two can't be joined because each is encrypted with its own keys.")
                .fixedSize(horizontal: false, vertical: true)
            Text("Keeping this Mac's account doesn't delete the other one, but once its devices are signed out, nobody can open it. To bring its items along, export a backup on one of its devices first.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Keep the Other One") { Task { await sync.resolveOriginConflict(keepThis: false) } }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Keep This Mac's Account") { Task { await sync.resolveOriginConflict(keepThis: true) } }
                    .buttonStyle(.borderedProminent)
            }
        } header: {
            Text("Which account do you want to keep?")
        }
    }
}

/// Shown while this account (or this Mac's session) still dates from before Origin: Link to Origin
/// makes the two one. This Mac holds the account key, so no password and no other device is needed.
struct MoveToOriginSection: View {
    let sync: SyncAccount
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        Section {
            Text("Link this account to your Origin account to make them one. Everything here stays; your username and email come from Origin. Your other devices then sign in with Origin and are approved here. Your old password stops working once your other devices are linked too. Windows can't sign in with Origin yet: a PC that's signed in now keeps working.")
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                if let error { Text(error).font(.caption).foregroundStyle(.orange) }
                Spacer()
                Button {
                    move()
                } label: {
                    Label("Link to Origin", systemImage: "person.badge.key.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(busy)
            }
        } header: {
            Text("Link to Origin")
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
