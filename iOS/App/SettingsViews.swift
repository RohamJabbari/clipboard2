import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Binding var showSignIn: Bool
    @State private var showSMSSetup = false
    @State private var confirmSignOut = false

    var body: some View {
        NavigationStack {
            Form {
                if model.isSignedIn {
                    SecurityAlertsSection(security: model.security)
                } else if let recovery = model.recovery {
                    RecoveryWaitingSection(progress: recovery)
                }
                Section {
                    if let session = model.session {
                        LabeledContent("Account", value: session.username ?? session.email)
                        if session.isDeviceSession {
                            LabeledContent("Signed in") {
                                Text(SessionExpiry.describe(session.expiresAt, now: .now))
                            }
                        }
                        if session.expired {
                            Button("Sign In Again…") { showSignIn = true }
                        } else {
                            Button {
                                Task { await model.syncNow() }
                            } label: {
                                HStack {
                                    Text("Sync Now")
                                    Spacer()
                                    if model.isSyncing { ProgressView() }
                                }
                            }
                            .disabled(model.isSyncing)
                        }
                        if let last = model.store.state.lastSync {
                            LabeledContent("Last synced") { Text(last, format: .relative(presentation: .named)) }
                        }
                        if let error = model.errorMessage {
                            Text(error).font(.footnote).foregroundStyle(.red)
                        }
                        Toggle("Notify About New Copies", isOn: Bindable(model).notifiesCopies)
                        Button("Sign Out", role: .destructive) { confirmSignOut = true }
                    } else {
                        Button("Sign In…") { showSignIn = true }
                        if let error = model.errorMessage {
                            Text(error).font(.footnote).foregroundStyle(.orange)
                        }
                        Text("Copies, Saved and Auth come from your Mac once you sign in with your Clipboard2 Sync account.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Sync")
                } footer: {
                    if model.isSignedIn {
                        Text("New copies from your other devices arrive by themselves while Clipboard2 is open. With notifications on, you're told about them when it isn't (“Meeting at 3” copied on your Mac); the preview is decrypted on this iPhone.")
                    }
                }

                if model.isSignedIn && !model.needsPassword {
                    Section {
                        NavigationLink {
                            ContactsView()
                        } label: {
                            LabeledContent {
                                if !model.security.contactRequests.incoming.isEmpty {
                                    Text("\(model.security.contactRequests.incoming.count) waiting")
                                }
                            } label: {
                                Label("Contacts", systemImage: "person.2")
                            }
                        }
                    } footer: {
                        Text("Send items to contacts, and vouch for them when they recover their account.")
                    }
                }

                Section {
                    Button {
                        showSMSSetup = true
                    } label: {
                        Label("Set up SMS codes", systemImage: "message.badge")
                    }
                } header: {
                    Text("Codes from text messages")
                } footer: {
                    Text("Sign-in codes from texts appear in Auth under their site for 10 minutes. Only the code is kept, on this iPhone.")
                }

                Section("About") {
                    LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                    Link("Sync protocol and privacy", destination: URL(string: "https://github.com/RohamJabbari/clipboard2-macOS")!)
                }
            }
            .navigationTitle("Settings")
            .refreshable { await model.security.refresh() }
            .sheet(isPresented: $showSMSSetup) { SMSSetupView() }
            .confirmationDialog("Sign out of Clipboard2 Sync?", isPresented: $confirmSignOut, titleVisibility: .visible) {
                Button("Sign Out", role: .destructive) { Task { await model.signOut() } }
            } message: {
                Text("Synced items, passwords and authenticators are removed from this iPhone. They stay on your other devices.")
            }
        }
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
                    form
                }
                if let error {
                    Text(error).foregroundStyle(.red)
                }
            }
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
            Button {
                Task { await signIn() }
            } label: {
                HStack {
                    Text("Sign In with Password")
                    Spacer()
                    if working { ProgressView() }
                }
            }
            .disabled(working || !identifier.contains("@") || password.isEmpty)
        } header: {
            Text("With your password")
        } footer: {
            Text("Use your email for this. Your password never leaves this iPhone: it unlocks your encryption keys here.")
        }

        Section {
            SessionWindowPicker(window: $window, acknowledgement: $acknowledgement)
            Toggle("I have no signed-in device left", isOn: $recovering.animation(.snappy))
            if recovering {
                Text("Your recovery contacts approve it, then there's a **72-hour wait** during which all your devices are told and can stop it.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Button(recovering ? "Recover with Contacts" : "Ask My Other Device") {
                Task { await startPasswordless() }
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
