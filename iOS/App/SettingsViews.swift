import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Binding var showSignIn: Bool
    @State private var showSMSSetup = false
    @State private var showQuickSaveSetup = false
    @State private var confirmSignOut = false

    var body: some View {
        NavigationStack {
            Form {
                if model.isSignedIn {
                    SecurityAlertsSection(security: model.security)
                } else if let recovery = model.recovery {
                    RecoveryWaitingSection(progress: recovery)
                }
                AccountSection(showSignIn: $showSignIn)
                if let session = model.session, !session.isDeviceSession, !session.expired {
                    MoveToOriginSection()
                }
                if model.session?.isDeviceSession == true {
                    OriginApprovalsSection(approvals: model.originApprovals)
                }

                if let session = model.session {
                    NotificationsSection()
                    if session.isDeviceSession {
                        Section("Sync") {
                            LabeledContent {
                                Text(SessionExpiry.describe(session.expiresAt, now: .now))
                            } label: {
                                TileLabel("Signed in", symbol: "clock.fill", tint: .gray)
                            }
                        }
                    }
                }

                if model.canSend {
                    Section {
                        NavigationLink {
                            ContactsView()
                        } label: {
                            LabeledContent {
                                if !model.security.contactRequests.incoming.isEmpty {
                                    Text("\(model.security.contactRequests.incoming.count) waiting")
                                }
                            } label: {
                                TileLabel("Contacts", symbol: "person.crop.circle.fill", tint: Theme.Tint.contact)
                            }
                        }
                        NavigationLink {
                            GroupsView()
                        } label: {
                            LabeledContent {
                                let count = model.store.state.spaces.filter { $0.kind == .group }.count
                                if count > 0 { Text("\(count)") }
                            } label: {
                                TileLabel("Groups", symbol: "person.2.fill", tint: Theme.Tint.group)
                            }
                        }
                    } footer: {
                        Text("Send items to contacts and groups, manage your groups, and vouch for contacts when they recover their account.")
                    }
                }

                Section {
                    Button {
                        showQuickSaveSetup = true
                    } label: {
                        TileLabel("Save copies without opening the app", symbol: "doc.on.clipboard.fill", tint: Theme.Tint.saved)
                    }
                    .foregroundStyle(.primary)
                } header: {
                    Text("Copies from this iPhone")
                } footer: {
                    Text("iOS doesn't let apps watch the clipboard. Save what you copied from Control Center, the Lock Screen, the Action Button, Back Tap or Siri, and it syncs at once.")
                }

                Section {
                    Button {
                        showSMSSetup = true
                    } label: {
                        TileLabel("Set up SMS codes", symbol: "message.badge.filled.fill", tint: Theme.Tint.message)
                    }
                    .foregroundStyle(.primary)
                } header: {
                    Text("Codes from text messages")
                } footer: {
                    Text("Sign-in codes from texts appear in Auth under their site for 10 minutes. Only the code is kept, on this iPhone.")
                }

                Section("About") {
                    LabeledContent {
                        Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                    } label: {
                        TileLabel("Version", symbol: "info.circle.fill", tint: .gray)
                    }
                }

                if model.isSignedIn {
                    Section {
                        Button("Sign Out", role: .destructive) { confirmSignOut = true }
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .navigationTitle("Settings")
            .refreshable { await model.security.refresh() }
            .sheet(isPresented: $showSMSSetup) { SMSSetupView() }
            .sheet(isPresented: $showQuickSaveSetup) { QuickSaveSetupView() }
            .confirmationDialog("Sign out of Clipboard2 Sync?", isPresented: $confirmSignOut, titleVisibility: .visible) {
                Button("Sign Out", role: .destructive) { Task { await model.signOut() } }
            } message: {
                Text("Synced items, passwords and authenticators are removed from this iPhone. They stay on your other devices.")
            }
        }
    }
}

/// The account at the top of Settings: who's signed in and how sync is doing, or a way in.
private struct AccountSection: View {
    @Environment(AppModel.self) private var model
    @Binding var showSignIn: Bool

    var body: some View {
        Section {
            if let session = model.session {
                HStack(spacing: Theme.Space.m) {
                    SourceIcon(name: session.username ?? session.email, key: session.uid, size: 52)
                        .clipShape(Circle())
                    VStack(alignment: .leading, spacing: 2) {
                        Text(session.username ?? session.email)
                            .font(.headline)
                            .lineLimit(1)
                        if session.username != nil {
                            Text(session.email).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                        }
                        status(session)
                    }
                }
                .padding(.vertical, Theme.Space.xs)
                .accessibilityElement(children: .combine)
                if session.expired {
                    Button("Sign in again…") { showSignIn = true }
                }
                if let error = model.errorMessage {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(Theme.Tint.warning)
                }
            } else {
                VStack(alignment: .leading, spacing: Theme.Space.m) {
                    HStack(spacing: Theme.Space.m) {
                        BrandMark(size: 52)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Clipboard2 Sync").font(.headline)
                            Text("Copies, Saved and Auth come from your Mac once you sign in.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Button("Sign In…") { showSignIn = true }
                        .buttonStyle(.prominent)
                }
                .padding(.vertical, Theme.Space.xs)
                if let error = model.errorMessage {
                    Text(error).font(.footnote).foregroundStyle(Theme.Tint.warning)
                }
            }
        }
    }

    @ViewBuilder private func status(_ session: MobileSession) -> some View {
        Group {
            if session.expired {
                Label("Signed out by the server", systemImage: "exclamationmark.circle.fill")
                    .foregroundStyle(Theme.Tint.warning)
            } else if model.pendingUploads > 0 {
                // Everything here that isn't on the server yet, deletions included.
                let count = model.pendingUploads
                let failing = (model.pushProblem?.failures ?? 0) >= UploadState.failingAfter
                Label(failing ? "\(count) \(count == 1 ? "change" : "changes") not uploaded"
                              : "Waiting to upload \(count) \(count == 1 ? "change" : "changes")",
                      systemImage: failing ? "exclamationmark.arrow.circlepath" : "arrow.up.circle")
                    .foregroundStyle(failing ? AnyShapeStyle(Theme.Tint.warning) : AnyShapeStyle(.secondary))
                if failing {
                    Button("Retry now") { model.retryUpload() }
                        .font(.caption.weight(.semibold))
                }
            } else if model.isSyncing {
                Label("Syncing…", systemImage: "arrow.triangle.2.circlepath")
                    .foregroundStyle(.secondary)
            } else if let last = model.store.state.lastSync {
                Label {
                    Text("Synced \(last.formatted(.relative(presentation: .named)))")
                } icon: {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.Tint.authenticator)
                }
                .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .labelStyle(.titleAndIcon)
    }
}

/// Sign in with Origin (docs/features/origin-identity.md): Origin says who you are, a device you
/// already use approves this iPhone. A new Origin account creates its Clipboard2 account here; with
/// no signed-in device left, recovery contacts approve instead.
struct SignInView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var window: SessionWindow = .week
    @State private var acknowledgement = ""
    @State private var recovering = false
    @State private var working = false
    @State private var error: String?
    @State private var inviteCode = ""
    @State private var username = ""
    @State private var withPassword = false
    @State private var email = ""
    @State private var password = ""

    var body: some View {
        NavigationStack {
            Form {
                if let request = model.deviceLogin {
                    DeviceLoginWaitingSection(progress: request.progress)
                } else if let recovery = model.recovery {
                    RecoveryWaitingSection(progress: recovery)
                } else if let signup = model.originSignup {
                    if withPassword || model.needsSignIn {
                        passwordForm(linking: signup)
                    } else {
                        createAccount(signup)
                    }
                } else if withPassword {
                    passwordForm(linking: nil)
                } else {
                    welcome
                    form
                }
                if let error {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(Theme.Tint.danger)
                    }
                }
            }
            .motion(Motion.quick, value: error)
            .navigationTitle(model.needsSignIn ? "Sign In Again" : "Sign In")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Not Now") { dismiss() } }
            }
            .onChange(of: model.isSignedIn && !model.needsSignIn) { _, signedIn in
                if signedIn { dismiss() }
            }
        }
        .interactiveDismissDisabled(working)
    }

    /// The Mac's welcome, on the phone: the mark, a greeting and what signing in brings.
    private var welcome: some View {
        Section {
            VStack(spacing: Theme.Space.m) {
                BrandMark(size: 76)
                    .padding(.bottom, Theme.Space.xs)
                Text(model.needsSignIn ? "Welcome Back" : "Welcome to Clipboard2")
                    .font(.title2.weight(.bold))
                    .multilineTextAlignment(.center)
                Text("Everything you copy on your Mac, here on your iPhone. Encrypted on your devices, never readable by the server or by Origin.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, Theme.Space.s)
            .listRowBackground(Color.clear)
        }
    }

    @ViewBuilder private var form: some View {
        Section {
            SessionWindowPicker(window: $window, acknowledgement: $acknowledgement)
            if !model.needsSignIn {
                Toggle("I have no signed-in device left", isOn: $recovering.animation(.snappy))
            }
            if recovering {
                Text("Your recovery contacts approve it, then there's a **72-hour wait** during which all your devices are told and can stop it.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        } footer: {
            Text(model.needsSignIn
                 ? "This iPhone still has your keys, so no other device is needed."
                 : recovering ? "Use this only if you lost every device that's signed in."
                 : "A Mac or iPhone that's already signed in shows a request; you pick the number shown here.")
        }

        Section {
            Button {
                Task { await start() }
            } label: {
                if working {
                    ProgressView().tint(.white)
                } else {
                    Label(recovering ? "Sign in with Origin and Recover" : "Sign in with Origin", systemImage: "person.badge.key.fill")
                }
            }
            .buttonStyle(.prominent)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .disabled(working || !window.canStart(acknowledgement: acknowledgement))
            Button("I have a Clipboard2 password from before Origin") { withPassword = true }
                .frame(maxWidth: .infinity)
                .disabled(working)
        }
    }

    /// The email and password of an account from before Origin: proves it's yours and brings its
    /// keys here, so it can be linked. The password itself never leaves this iPhone.
    @ViewBuilder private func passwordForm(linking signup: OriginSignup?) -> some View {
        Section {
            TextField("Email", text: $email)
                .textContentType(.username)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onAppear { if email.isEmpty { email = model.session?.email ?? "" } }
            SecureField("Clipboard2 password", text: $password)
                .textContentType(.password)
        } header: {
            Text(signup == nil ? "Sign in with your old password" : "Link your Clipboard2 account")
        } footer: {
            Text(signup == nil
                 ? "Then link the account to Origin in Settings."
                 : "Everything in that account stays. Your username and email come from Origin from then on.")
        }
        Section {
            Button {
                Task { await signInToLink() }
            } label: {
                if working { ProgressView().tint(.white) } else { Text(signup == nil ? "Sign In" : "Sign In and Link") }
            }
            .buttonStyle(.prominent)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .disabled(working || !email.contains("@") || password.isEmpty)
            Button("Cancel", role: .cancel) {
                withPassword = false
                password = ""
                model.cancelOriginSignup()
            }
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder private func createAccount(_ signup: OriginSignup) -> some View {
        Section {
            TextField("Invite code", text: $inviteCode)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .font(.body.monospaced())
            TextField("Username", text: $username)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onAppear { if username.isEmpty { username = signup.username } }
        } header: {
            Text("Create your Clipboard2 account")
        } footer: {
            Text("Your Origin account “\(signup.username)” has no Clipboard2 account yet. This iPhone makes and holds your keys; Origin can't read your data.")
        }
        Section {
            Button {
                Task { await create() }
            } label: {
                if working { ProgressView().tint(.white) } else { Text("Create Account") }
            }
            .buttonStyle(.prominent)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .disabled(working || inviteCode.trimmingCharacters(in: .whitespaces).isEmpty || username.trimmingCharacters(in: .whitespaces).count < 3)
            Button("Link the Clipboard2 account I have") { withPassword = true }
                .frame(maxWidth: .infinity)
            Button("Cancel", role: .cancel) { model.cancelOriginSignup() }
                .frame(maxWidth: .infinity)
        }
    }

    private func start() async {
        guard let anchor = OriginWebSignIn.anchor else { return }
        working = true
        error = nil
        defer { working = false }
        do {
            let grant = try await OriginWebSignIn.run(from: anchor, deviceName: UIDevice.current.name)
            if recovering {
                defer { Task { await grant.end() } }
                try await model.startRecovery(accessToken: grant.accessToken, window: window, acknowledgement: acknowledgement)
            } else {
                try await model.signInWithOrigin(grant, window: window, acknowledgement: acknowledgement)
            }
        } catch where OriginWebSignIn.isCancel(error) {
        } catch {
            self.error = OriginText.message(error)
        }
    }

    private func signInToLink() async {
        working = true
        error = nil
        defer { working = false }
        do {
            try await model.signInToLink(email: email, password: password)
        } catch {
            self.error = error is SyncCryptoError ? "This password can't unlock your synced data." : OriginText.message(error)
        }
        password = ""
    }

    private func create() async {
        working = true
        error = nil
        defer { working = false }
        do {
            try await model.createOriginAccount(username: username, inviteCode: inviteCode)
        } catch {
            self.error = OriginText.message(error)
        }
    }
}

/// Shown while this iPhone's session dates from before Origin: Link to Origin makes the two accounts
/// one, with no password (this iPhone holds the account key).
struct MoveToOriginSection: View {
    @Environment(AppModel.self) private var model
    @State private var working = false
    @State private var error: String?

    var body: some View {
        Section {
            if let conflict = model.originConflict {
                Text("Your Origin account already opens another Clipboard2 account: \(conflict.other.summary). Origin can open only one, and the two can't be joined because each is encrypted with its own keys.")
                Button("Keep This iPhone's Account") { Task { await resolve(keepThis: true) } }
                    .disabled(working)
                Button("Keep the Other One", role: .cancel) { Task { await resolve(keepThis: false) } }
                    .disabled(working)
            } else {
                Button {
                    Task { await link() }
                } label: {
                    Label("Link to Origin", systemImage: "person.badge.key.fill")
                }
                .disabled(working)
            }
            if let error {
                Text(error).font(.footnote).foregroundStyle(Theme.Tint.warning)
            }
        } header: {
            Text("Link to Origin")
        } footer: {
            Text(model.originConflict == nil
                 ? "Makes this account and your Origin account one. Everything here stays; your username and email come from Origin. Your old password stops working once your other devices are linked too."
                 : "The other account isn't deleted, but once its devices are signed out, nobody can open it. To bring its items along, export a backup on a Mac signed in to it first.")
        }
    }

    private func resolve(keepThis: Bool) async {
        working = true
        error = nil
        defer { working = false }
        do {
            try await model.resolveOriginConflict(keepThis: keepThis)
        } catch {
            self.error = OriginText.message(error)
        }
    }

    private func link() async {
        guard let anchor = OriginWebSignIn.anchor else { return }
        working = true
        error = nil
        defer { working = false }
        do {
            let grant = try await OriginWebSignIn.run(from: anchor, deviceName: UIDevice.current.name)
            try await model.linkToOrigin(grant)
        } catch where OriginWebSignIn.isCancel(error) {
        } catch {
            self.error = OriginText.message(error)
        }
    }
}

/// Approving Origin sign-ins here: on after any sign-in with Origin on this iPhone; one signed in
/// before this version turns it on with one more Origin sign-in.
struct OriginApprovalsSection: View {
    let approvals: OriginApprovals
    @State private var working = false
    @State private var error: String?

    var body: some View {
        Section {
            if approvals.isOn {
                Button("Turn Off", role: .destructive) { Task { await approvals.forget() } }
            } else {
                Button {
                    Task { await turnOn() }
                } label: {
                    Label("Turn On", systemImage: "person.badge.key.fill")
                }
                .disabled(working)
            }
            if let error {
                Text(error).font(.footnote).foregroundStyle(Theme.Tint.warning)
            }
        } header: {
            Text("Origin Sign-in Requests")
        } footer: {
            Text("While Clipboard2 is open, signing in to an Origin app on another device asks here: Face ID, then pick the number shown on that device.")
        }
    }

    private func turnOn() async {
        guard let anchor = OriginWebSignIn.anchor else { return }
        working = true
        error = nil
        defer { working = false }
        do {
            let grant = try await OriginWebSignIn.run(from: anchor, deviceName: UIDevice.current.name)
            await grant.keep()
        } catch where OriginWebSignIn.isCancel(error) {
        } catch {
            self.error = OriginText.message(error)
        }
    }
}

extension OriginWebSignIn {
    /// The window the Origin sheet attaches to.
    static var anchor: UIWindow? {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
    }
}
