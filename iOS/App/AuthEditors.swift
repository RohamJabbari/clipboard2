import SwiftUI

// Adding and editing Auth's entries by hand (the Mac's secret and authenticator editors and an
// origin's notes): logins, secrets, authenticators and notes, saved to the same payloads and
// synced the same way (VaultEdits), so they show on the Mac too.

/// What an editor sheet edits.
enum AuthEditor: Identifiable {
    /// A login or secret: an existing one, or a new one in a space (a site filled in).
    case secret(MobileSecret?, spaceId: String, draft: SecretDraft)
    case authenticator(MobileOTP?, draft: AuthenticatorDraft)
    case note(source: AuthSource, noteId: String?, text: String)

    var id: String {
        switch self {
        case .secret(let secret, let spaceId, let draft): "s:" + (secret?.id ?? "new-\(spaceId)-\(draft.isLogin)-\(draft.isWiFi)")
        case .authenticator(let otp, _): "o:" + (otp?.id ?? "new")
        case .note(let source, let noteId, _): "n:" + source.key + (noteId ?? "new")
        }
    }

    /// New entries for a site (nil: none chosen yet), in a space.
    static func newLogin(site: String?, spaceId: String) -> AuthEditor {
        .secret(nil, spaceId: spaceId, draft: SecretDraft(isLogin: true, site: site))
    }

    static func newSecret(site: String?, spaceId: String) -> AuthEditor {
        .secret(nil, spaceId: spaceId, draft: SecretDraft(isLogin: false, site: site))
    }

    static func newWiFi(spaceId: String) -> AuthEditor {
        .secret(nil, spaceId: spaceId, draft: .newWiFi())
    }

    static func newAuthenticator(site: String?) -> AuthEditor {
        .authenticator(nil, draft: AuthenticatorDraft(site: site))
    }
}

struct AuthEditorSheet: View {
    let editor: AuthEditor

    var body: some View {
        switch editor {
        case .secret(let secret, let spaceId, let draft): SecretEditor(existing: secret, spaceId: spaceId, draft: draft)
        case .authenticator(let otp, let draft): AuthenticatorEditor(existing: otp, draft: draft)
        case .note(let source, let noteId, let text): NoteEditor(source: source, noteId: noteId, text: text)
        }
    }
}

/// The chrome every editor shares: a titled form with Cancel and Save, and why Save is off.
private struct EditorForm<Content: View>: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    /// Why it can't be saved yet; nil when it can.
    let problem: String?
    let save: () -> Bool
    @ViewBuilder var content: Content

    var body: some View {
        NavigationStack {
            Paper {
                content
                if let problem {
                    Section {
                        Text(problem)
                            .font(.footnote)
                            .foregroundStyle(Theme.soft)
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.font(Theme.Font.word) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { if save() { dismiss() } }
                        .font(Theme.Font.word)
                        .disabled(problem != nil)
                }
            }
        }
    }
}

/// A login (site, username, password, notes), a secret (name, value, notes) or a Wi-Fi network
/// (network name, security, hidden, password, name, notes).
private struct SecretEditor: View {
    @Environment(AppModel.self) private var model
    let existing: MobileSecret?
    let spaceId: String
    @State var draft: SecretDraft
    @State private var revealed = false

    init(existing: MobileSecret?, spaceId: String, draft: SecretDraft) {
        self.existing = existing
        self.spaceId = spaceId
        _draft = State(initialValue: draft)
    }

    var body: some View {
        EditorForm(title: title, problem: draft.problem, save: save) {
            if draft.isWiFi {
                wifiFields
            } else {
                loginFields
            }
            Titled("Notes") {
                TextField("Notes", text: $draft.notes, axis: .vertical)
                    .lineLimit(3...8)
            }
            if let space = model.store.state.space(spaceId) {
                Section {
                    Label("In \(space.name)", systemImage: "person.2.fill").foregroundStyle(Theme.Tint.group)
                } footer: {
                    Text("Everyone in the group who may see secrets sees it.").paperFooter()
                }
            }
        }
    }

    @ViewBuilder private var wifiFields: some View {
        Section {
            TextField("Network name (SSID)", text: $draft.ssid)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            MenuChoice(name: "Security", selection: $draft.security, values: Array(WiFiSecurity.allCases), title: \.title)
            Toggle("Hidden network", isOn: $draft.hidden)
            if draft.security.needsPassword { valueField("Password") }
            TextField("Name (optional), e.g. Home", text: $draft.name)
        } footer: {
            Text("Its QR code lets any phone join by scanning it.").paperFooter()
        }
    }

    @ViewBuilder private var loginFields: some View {
        Group {
            if existing == nil {
                HStack(spacing: Theme.Space.xl) {
                    ForEach([true, false], id: \.self) { isLogin in
                        let on = draft.isLogin == isLogin
                        Button(isLogin ? "Login" : "Secret") { withMotion(Motion.morph) { draft.isLogin = isLogin } }
                            .buttonStyle(WordStyle(color: on ? Theme.ink : Theme.soft, font: Theme.Font.heading))
                            .accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
                .listRowSeparator(.hidden)
            }
            Section {
                TextField(draft.isLogin ? "Name (optional)" : "Name", text: $draft.name)
                if draft.isLogin {
                    TextField("Username or email", text: $draft.username)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                valueField(draft.isLogin ? "Password" : "Secret")
                TextField("Websites, e.g. example.com", text: $draft.sites)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } footer: {
                Text("Separate several with commas. Auth files it under the first site.").paperFooter()
            }
        }
    }

    /// The password or secret, hidden until the eye is tapped.
    private func valueField(_ title: String) -> some View {
        HStack {
            Group {
                if revealed {
                    TextField(title, text: $draft.value)
                } else {
                    SecureField(title, text: $draft.value)
                }
            }
            .font(.body.monospaced())
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            Button(revealed ? "Hide" : "Show") { revealed.toggle() }
                .buttonStyle(.word)
        }
    }

    private var title: String {
        if draft.isWiFi { return existing == nil ? "New Wi-Fi network" : "Edit Wi-Fi network" }
        return switch (existing == nil, draft.isLogin) {
        case (true, true): "New login"
        case (true, false): "New secret"
        case (false, true): "Edit login"
        case (false, false): "Edit secret"
        }
    }

    private func save() -> Bool {
        model.save(MobileSecret(id: existing?.id ?? SyncCrypto.newID(), spaceId: existing?.spaceId ?? spaceId,
                                payload: draft.payload(updating: existing?.payload), syncRecord: existing?.syncRecord))
        return true
    }
}

/// An authenticator: issuer, account, website, and (when adding) the setup key or an
/// `otpauth://` link, with the Mac's advanced settings.
private struct AuthenticatorEditor: View {
    @Environment(AppModel.self) private var model
    let existing: MobileOTP?
    @State var draft: AuthenticatorDraft
    @State private var error: String?
    @State private var showsAdvanced = false

    init(existing: MobileOTP?, draft: AuthenticatorDraft) {
        self.existing = existing
        _draft = State(initialValue: draft)
    }

    var body: some View {
        EditorForm(title: existing == nil ? "New authenticator" : "Edit authenticator", problem: error, save: save) {
            Section {
                TextField("Issuer, e.g. GitHub", text: $draft.issuer)
                TextField("Account, e.g. me@example.com", text: $draft.account)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Website (optional)", text: $draft.website)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if existing == nil {
                    TextField("Setup key or otpauth:// link", text: $draft.key, axis: .vertical)
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .onChange(of: draft.key) { _, text in
                            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                            if OTPAuthURI.isSecretLink(trimmed) { error = draft.useLink(trimmed) }
                        }
                }
            } footer: {
                if existing == nil {
                    Text("The letters and digits the site shows next to its QR code, or a copied otpauth:// link.").paperFooter()
                }
            }
            if existing == nil {
                Section {
                    DisclosureGroup("Advanced", isExpanded: $showsAdvanced) {
                        MenuChoice(name: "Algorithm", selection: $draft.algorithm, values: Array(OTPAlgorithm.allCases), title: \.title)
                        MenuChoice(name: "Digits", selection: $draft.digits, values: Array(TOTP.digitRange)) { "\($0)" }
                        Stepper("Every \(draft.period) seconds", value: $draft.period, in: 10...300, step: 5)
                    }
                }
            }
        }
        .onChange(of: draft) { _, _ in if error != nil, !OTPAuthURI.isSecretLink(draft.key) { error = nil } }
    }

    private func save() -> Bool {
        switch draft.payload(updating: existing?.payload) {
        case .success(let payload):
            model.save(MobileOTP(id: existing?.id ?? SyncCrypto.newID(), spaceId: existing?.spaceId ?? MobileOTP.newSpace,
                                 payload: payload, syncRecord: existing?.syncRecord))
            return true
        case .failure(let failure):
            error = failure.message
            return false
        }
    }
}

/// A note on a site (an origin's note on the Mac).
private struct NoteEditor: View {
    @Environment(AppModel.self) private var model
    let source: AuthSource
    let noteId: String?
    @State var text: String

    var body: some View {
        EditorForm(title: noteId == nil ? "New note" : "Edit note",
                   problem: text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Write the note." : nil,
                   save: {
                       model.saveNote(text, noteId: noteId, for: source)
                       return true
                   }) {
            Section {
                TextField("Note", text: $text, axis: .vertical)
                    .lineLimit(6...20)
            } header: {
                Text(source.name).paperHeader()
            } footer: {
                Text("Notes aren't secret: they show without hiding, on all your devices.").paperFooter()
            }
        }
    }
}
