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

/// Sign in with a password, or without one: another signed-in device approves this iPhone, or
/// recovery contacts do when no device is left (docs/features/passwordless.md).
struct SignInView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var identifier = ""
    @State private var password = ""
    @State private var window: SessionWindow = .week
    @State private var acknowledgement = ""
    @State private var recovering = false
    @State private var working = false
    @State private var error: String?
    @FocusState private var focus: Field?

    enum Field { case identifier, password }

    private var hasIdentifier: Bool { !identifier.trimmingCharacters(in: .whitespaces).isEmpty }

    var body: some View {
        NavigationStack {
            Form {
                if let request = model.deviceLogin {
                    DeviceLoginWaitingSection(progress: request.progress)
                } else if let recovery = model.recovery {
                    RecoveryWaitingSection(progress: recovery)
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
            .navigationTitle(model.needsPassword ? "Sign In Again" : "Sign In")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Not Now") { dismiss() } }
            }
            .onAppear {
                if let session = model.session { identifier = session.email }
                focus = identifier.isEmpty ? .identifier : .password
            }
            .onChange(of: model.isSignedIn && !model.needsPassword) { _, signedIn in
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
                Text(model.needsPassword ? "Welcome Back" : "Welcome to Clipboard2")
                    .font(.title2.weight(.bold))
                    .multilineTextAlignment(.center)
                Text("Everything you copy on your Mac, here on your iPhone. Encrypted on your devices, never readable by the server.")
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
            TextField("Email or username", text: $identifier)
                .textContentType(.username)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focus, equals: .identifier)
                .submitLabel(.next)
                .onSubmit { focus = .password }
        }

        Section {
            SecureField("Password", text: $password)
                .textContentType(.password)
                .focused($focus, equals: .password)
                .submitLabel(.go)
                .onSubmit { Task { await signIn() } }
        } header: {
            Text("With your password")
        } footer: {
            Text("Use your email for this. Your password never leaves this iPhone: it unlocks your encryption keys here.")
        }

        Section {
            Button {
                Task { await signIn() }
            } label: {
                if working {
                    ProgressView().tint(.white)
                } else {
                    Text("Sign In with Password")
                }
            }
            .buttonStyle(.prominent)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .disabled(working || !identifier.contains("@") || password.isEmpty)
        }

        Section {
            SessionWindowPicker(window: $window, acknowledgement: $acknowledgement)
            Toggle("I have no signed-in device left", isOn: $recovering.animation(.snappy))
            if recovering {
                Text("Your recovery contacts approve it, then there's a **72-hour wait** during which all your devices are told and can stop it.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Button {
                Task { await startPasswordless() }
            } label: {
                Label(recovering ? "Recover with Contacts" : "Ask My Other Device",
                      systemImage: recovering ? "person.2.badge.key.fill" : "laptopcomputer.and.iphone")
                    .fontWeight(.semibold)
            }
            .disabled(working || !hasIdentifier || !window.canStart(acknowledgement: acknowledgement))
        } header: {
            Text("Without a password")
        } footer: {
            Text(recovering
                 ? "Use this only if you lost every device that's signed in."
                 : "A Mac or iPhone that's already signed in shows a number; you pick the one shown here. No password needed.")
        }
    }

    private func signIn() async {
        guard !working else { return }
        working = true
        error = nil
        defer { working = false }
        do {
            try await model.signIn(email: identifier, password: password)
            password = ""
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func startPasswordless() async {
        working = true
        error = nil
        defer { working = false }
        do {
            if recovering {
                try await model.startRecovery(identifier: identifier, window: window, acknowledgement: acknowledgement)
            } else {
                try await model.startDeviceLogin(identifier: identifier, window: window, acknowledgement: acknowledgement)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }
}
