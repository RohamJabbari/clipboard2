import SwiftUI

/// One row of Auth: a login or secret, an authenticator (own or shared), a code from a message,
/// or a note on a site.
enum AuthEntry: Identifiable {
    case secret(MobileSecret)
    case otp(MobileOTP)
    case shared(MobileSharedCodes)
    case code(SignInCode)
    case note(MobileOrigin, OriginPayload.Note)

    var id: String {
        switch self {
        case .secret(let s): "s:" + s.id
        case .otp(let o): "o:" + o.id
        case .shared(let s): "c:" + s.id
        case .code(let c): "m:" + c.id.uuidString
        case .note(_, let n): "n:" + n.id
        }
    }

    var title: String {
        switch self {
        case .secret(let s): s.payload.username ?? s.payload.name
        case .otp(let o): o.payload.account.isEmpty ? o.payload.issuer : o.payload.account
        case .shared(let s): s.batch.account.isEmpty ? s.batch.issuer : s.batch.account
        case .code(let c): c.sender ?? "Text message"
        case .note(_, let n): Self.firstLine(of: n.text)
        }
    }

    /// Logins, secrets and notes this account may change can be selected (to send or delete
    /// together); codes can't.
    func isSelectable(in model: AppModel) -> Bool {
        switch self {
        case .secret(let s): model.canEdit(spaceId: s.spaceId, author: s.record.authorUid)
        case .note: true
        case .otp, .shared, .code: false
        }
    }

    /// Only a group's secrets belong to the group; everything else is yours ("Me").
    var groupSpaceId: String? {
        if case .secret(let s) = self { return s.spaceId }
        return nil
    }

    /// The site it's filed under: the origin it names (the Mac's hand-edited sites), else its own
    /// sites, else its issuer mapped to a site.
    func source(origins: [String: MobileOrigin]) -> AuthSource? {
        switch self {
        case .secret(let s):
            if let origin = s.payload.origin.flatMap({ origins[$0] }) { return Self.source(of: origin) }
            if s.payload.wifi != nil { return .issuer(AuthSource.wifiGroup) }
            return AuthSource.domains(ofSites: s.payload.urls ?? []).first.map(AuthSource.domain)
        case .otp(let o):
            if let origin = o.payload.origin.flatMap({ origins[$0] }) { return Self.source(of: origin) }
            return Self.source(urls: o.payload.urls ?? [], issuer: o.payload.issuer)
        case .shared(let s):
            return Self.source(urls: [], issuer: s.batch.issuer)
        case .code(let c):
            return c.domain.map(AuthSource.domain)
        case .note(let origin, _):
            return Self.source(of: origin)
        }
    }

    /// Like the Mac: a site set on the authenticator, else its issuer mapped to a site, else the issuer.
    static func source(urls: [String], issuer: String) -> AuthSource? {
        if let domain = AuthSource.domains(ofSites: urls).first { return .domain(domain) }
        let trimmed = issuer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return IssuerDomains.domain(for: trimmed).map(AuthSource.domain) ?? .issuer(trimmed)
    }

    /// An origin's site: its first domain, else its name.
    static func source(of origin: MobileOrigin) -> AuthSource? {
        source(urls: origin.payload.domains ?? [], issuer: origin.payload.name)
    }

    static func firstLine(of text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        return line.isEmpty ? "Note" : line
    }

    func matches(_ query: String, source: AuthSource?) -> Bool {
        guard !query.isEmpty else { return true }
        let fields: [String?] = switch self {
        case .secret(let s): [s.payload.name, s.payload.username, s.payload.wifi?.ssid] + (s.payload.urls ?? []).map(Optional.some)
        case .otp(let o): [o.payload.issuer, o.payload.account]
        case .shared(let s): [s.batch.issuer, s.batch.account, s.ownerName]
        case .code(let c): [c.sender, c.domain]
        case .note(_, let n): [n.text]
        }
        return (fields.compactMap { $0 } + [source?.name ?? ""]).contains { $0.localizedStandardContains(query) }
    }
}

/// Auth: "Me" and each group (chips pick one), sites within them, entries within the sites.
/// Locked until Face ID (AuthLock). Every site can take a login, secret, authenticator or note
/// by hand; long-press an entry to edit, send or delete it.
struct AuthView: View {
    @Environment(AppModel.self) private var model
    @State private var search = ""
    @State private var filter = SpaceFilter.all
    @State private var editor: AuthEditor?
    @State private var selection = SelectionModel()
    @State private var sendingSelected = false
    @State private var deletingSelected = false

    /// One site in a space.
    struct SiteSection: Identifiable {
        var id: String
        var title: String
        var source: AuthSource?
        var items: [AuthEntry]
        var isMessages = false
    }

    private func sections(now: Date) -> [SpaceSection<SiteSection>] {
        let vault = model.vault.state
        let origins = Dictionary(vault.origins.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let liveCodes = model.codes.codes.filter { $0.isLive(at: now) }
        let query = search.trimmingCharacters(in: .whitespaces)
        let entries: [AuthEntry] = vault.secrets.map(AuthEntry.secret) + vault.otps.map(AuthEntry.otp)
            + vault.shared.filter { $0.batch.code(at: now) != nil }.map(AuthEntry.shared)
            + liveCodes.filter { $0.domain != nil }.map(AuthEntry.code)
            + vault.origins.filter { $0.spaceId == model.personalSpaceId }
                .flatMap { origin in (origin.payload.notes ?? []).map { AuthEntry.note(origin, $0) } }
        // Sites with a fresh code from a message first, then the ones used last.
        var lastUsed = RecentSites.lastUsed()
        for code in liveCodes {
            guard let domain = code.domain else { continue }
            let key = AuthSource.domain(domain).key
            lastUsed[key] = max(lastUsed[key] ?? .distantPast, code.receivedAt.addingTimeInterval(24 * 3600))
        }
        let unplaced = liveCodes.filter { $0.domain == nil }.map(AuthEntry.code).filter { $0.matches(query, source: nil) }
        let bySpace = SpaceSections.group(entries.filter { $0.matches(query, source: $0.source(origins: origins)) },
                                          spaceId: { $0.groupSpaceId ?? model.personalSpaceId },
                                          personalSpaceId: model.personalSpaceId, spaces: model.store.state.spaces)
        var sections = bySpace.map { space in
            SpaceSection(spaceId: space.spaceId, title: space.title, group: space.group,
                         items: AuthSourceGrouping.group(space.items, source: { $0.source(origins: origins) }, title: \.title,
                                                         lastUsed: lastUsed)
                            .map { SiteSection(id: space.spaceId + "/" + ($0.source?.key ?? "none"), title: $0.title,
                                               source: $0.source, items: $0.items) })
        }
        // Codes nobody could place: on top of "Me", so they're found while they're fresh.
        if !unplaced.isEmpty {
            let messages = SiteSection(id: "messages", title: "From messages", items: unplaced, isMessages: true)
            if let index = sections.firstIndex(where: \.isMe) {
                sections[index].items.insert(messages, at: 0)
            } else {
                sections.insert(SpaceSection(spaceId: model.personalSpaceId, title: SpaceSections.meTitle, group: nil,
                                             items: [messages]), at: 0)
            }
        }
        return sections.filter(filter.includes)
    }

    var body: some View {
        let unlocked = model.authLock.isUnlocked
        let chips = SpaceFilter.chips(personalSpaceId: model.personalSpaceId, spaces: model.store.state.spaces)
        NavigationStack {
            TabScreen(title: "Auth", search: $search, prompt: "Search sites, accounts and codes", searchEnabled: unlocked,
                      selection: selection, selectionActions: selectionActions) {
                if unlocked && chips.count > 2 {
                    ChipBar(values: chips, selection: $filter, title: \.title, symbol: \.symbol)
                }
            } actions: {
                if unlocked { AddMenu(source: nil, spaceId: model.personalSpaceId, editor: $editor) }
            } content: {
                Group {
                    if unlocked {
                        list.transition(.opacity)
                    } else {
                        AuthLockedView(lock: model.authLock).transition(.opacity)
                    }
                }
            }
        }
        .environment(selection)
        .motion(Motion.fade, value: unlocked)
        .onChange(of: unlocked) { _, unlocked in
            if !unlocked {
                search = ""
                editor = nil
                selection.end()
            }
        }
        .sheet(item: $editor) { AuthEditorSheet(editor: $0) }
        .sheet(isPresented: $sendingSelected) {
            let secrets = selectedSecrets
            SendSheet(title: secrets.count == 1 ? secrets[0].payload.name : "\(secrets.count) secrets", badge: .secret,
                      targets: model.secretTargets) {
                model.send(secrets, to: $0)
                selection.end()
            }
        }
        .confirmDelete($deletingSelected, title: selection.count == 1 ? "Delete this entry?" : "Delete \(selection.count) entries?",
                       message: "They're deleted on your other devices too, and group secrets for everyone in the group.") {
            model.deleteEntries(secrets: selectedSecrets, notes: selectedNotes)
            selection.end()
        }
    }

    // MARK: Selecting

    private var selectedSecrets: [MobileSecret] {
        model.vault.state.secrets.filter { selection.contains(AuthEntry.secret($0).id) }
    }

    private var selectedNotes: [(origin: MobileOrigin, noteId: String)] {
        model.vault.state.origins.flatMap { origin in
            (origin.payload.notes ?? []).filter { selection.contains(AuthEntry.note(origin, $0).id) }.map { (origin, $0.id) }
        }
    }

    /// Logins and secrets go to groups; anything selected can be deleted.
    private func selectionActions() -> [SelectionAction] {
        [SelectionAction(title: ClipCommand.send.shortTitle, symbol: ClipCommand.send.symbol,
                         isEnabled: !selectedSecrets.isEmpty && !model.secretTargets.isEmpty) { sendingSelected = true },
         SelectionAction(title: ClipCommand.delete.shortTitle, symbol: ClipCommand.delete.symbol, isDestructive: true,
                         isEnabled: selection.count > 0) { deletingSelected = true }]
    }

    private func selectableIds(_ sections: [SpaceSection<SiteSection>]) -> [String] {
        sections.flatMap(\.items).flatMap(\.items).filter { $0.isSelectable(in: model) }.map(\.id)
    }

    private var list: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let sections = sections(now: context.date)
            List {
                ForEach(sections) { space in
                    SwiftUI.Section { EmptyView() } header: { SpaceHeading(section: space) }
                    ForEach(space.items) { site in
                        SwiftUI.Section {
                            ForEach(site.items) { entry in
                                AuthRow(entry: entry, source: site.source, now: context.date, query: search, editor: $editor)
                            }
                        } header: {
                            SiteHeading(site: site, spaceId: space.spaceId, editor: $editor)
                        }
                    }
                }
            }
            .listStyle(.plain)
            .listSectionSeparator(.hidden)
            .canvasBackground()
            .selectionAvailable(selectableIds(sections))
            .overlay {
                if sections.isEmpty {
                    if search.isEmpty {
                        EmptyState(symbol: "key.fill", tint: Theme.Tint.authenticator, title: "Nothing in Auth yet",
                                   message: "Passwords and authenticators from your Mac show up here, and codes from text messages once SMS codes are set up (Settings). Add one with the + button.")
                    } else {
                        EmptyState(symbol: "magnifyingglass", tint: .secondary, title: "No results",
                                   message: "No password or code matches “\(search)”.")
                    }
                }
            }
        }
    }
}

/// A site above its entries, with + to add a login, secret, authenticator or note for it.
private struct SiteHeading: View {
    @Environment(AppModel.self) private var model
    let site: AuthView.SiteSection
    let spaceId: String
    @Binding var editor: AuthEditor?

    var body: some View {
        SectionHeading(title: site.title) {
            if site.isMessages {
                ContentBadge(kind: .message, size: 22)
            } else if let source = site.source {
                SourceIcon(name: source.name, key: source.key, size: 22)
            }
        }
        .overlay(alignment: .trailing) {
            if !site.isMessages {
                AddMenu(source: site.source, spaceId: spaceId, editor: $editor)
                    .font(.subheadline)
            }
        }
    }
}

/// + : a new login or secret (in this space), and in "Me" an authenticator or a note for the site.
private struct AddMenu: View {
    @Environment(AppModel.self) private var model
    let source: AuthSource?
    let spaceId: String
    @Binding var editor: AuthEditor?

    private var isMine: Bool { spaceId == model.personalSpaceId }
    /// A group you may add secrets to.
    private var canAdd: Bool {
        guard let space = model.store.state.space(spaceId) else { return true }
        return space.canSend && space.seesSecrets
    }

    var body: some View {
        if canAdd {
            Menu {
                Button("New login", systemImage: "person.badge.key") { editor = .newLogin(site: source?.domain, spaceId: spaceId) }
                Button("New secret", systemImage: "key") { editor = .newSecret(site: source?.domain, spaceId: spaceId) }
                if source == nil || source?.name == AuthSource.wifiGroup {
                    Button("New Wi-Fi network", systemImage: "wifi") { editor = .newWiFi(spaceId: spaceId) }
                }
                if isMine {
                    Button("New authenticator", systemImage: "lock.shield") { editor = .newAuthenticator(site: source?.domain) }
                    if let source {
                        Button("New note", systemImage: "note.text") { editor = .note(source: source, noteId: nil, text: "") }
                    }
                }
            } label: {
                Image(systemName: source == nil ? "plus.circle.fill" : "plus.circle")
                    .font(source == nil ? .title2 : .body)
                    .symbolRenderingMode(.hierarchical)
            }
            .accessibilityLabel(source.map { "Add to \($0.name)" } ?? "Add")
        }
    }
}

/// Auth before Face ID: nothing of its contents, only a way to unlock.
struct AuthLockedView: View {
    let lock: AuthLock

    var body: some View {
        VStack(spacing: Theme.Space.l) {
            Spacer()
            ZStack {
                Circle()
                    .fill(Theme.brandGradient)
                    .frame(width: 112, height: 112)
                    .opacity(0.16)
                BrandMark(size: 76, symbol: "lock.fill")
            }
            .padding(.bottom, Theme.Space.s)
            VStack(spacing: Theme.Space.s) {
                Text("Auth is locked")
                    .font(.title2.weight(.bold))
                Text("Unlock with Face ID or your passcode to see your passwords and codes.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            Button {
                Task { await lock.unlock() }
            } label: {
                if lock.state == .unlocking {
                    ProgressView().tint(.white)
                } else {
                    Label("Unlock", systemImage: "faceid")
                }
            }
            .buttonStyle(.prominent)
            .disabled(lock.state == .unlocking)
            .padding(.top, Theme.Space.s)
            Spacer()
            Label("Locks again when you leave Auth", systemImage: "lock.rotation")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(Theme.Space.xxl)
        .frame(maxWidth: 440)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.canvas)
    }
}

/// One entry of Auth as a card: the Mac's badge, name and subtitle, and the live code with its
/// ring. A tap copies (Auth was unlocked on the way in, AuthLock: no prompt here). Long-press
/// and swipes edit, send or delete what this account may change.
struct AuthRow: View {
    @Environment(AppModel.self) private var model
    @Environment(SelectionModel.self) private var selection: SelectionModel?
    let entry: AuthEntry
    let source: AuthSource?
    let now: Date
    var query = ""
    @Binding var editor: AuthEditor?
    @State private var revealed = false
    @State private var assigning = false
    @State private var assignSite = ""
    @State private var confirmingDelete = false
    @State private var sending = false
    @State private var sharing: ShareLinkDraft?
    @State private var showingNetwork = false

    var body: some View {
        switch entry {
        case .secret(let secret):
            if let network = secret.payload.wifi { wifiRow(secret, network: network) } else { secretRow(secret) }
        case .otp(let otp): otpRow(otp)
        case .shared(let shared): sharedRow(shared)
        case .code(let code): codeRow(code)
        case .note(let origin, let note): noteRow(note, in: origin)
        }
    }

    private var selecting: Bool { selection?.isActive == true }

    private var canSelect: Bool { entry.isSelectable(in: model) }

    private var upload: UploadState {
        switch entry {
        case .secret(let secret): model.uploadState(of: secret)
        case .otp(let otp): model.uploadState(of: otp)
        case .note(let origin, _): model.uploadState(of: origin)
        case .shared, .code: .uploaded
        }
    }

    /// A long-press menu's items: none while selecting, Select first where a row can be selected.
    @ViewBuilder private func menuItems(@ViewBuilder _ items: () -> some View) -> some View {
        if !selecting {
            if canSelect, let selection {
                Button("Select", systemImage: "checkmark.circle") { withMotion { selection.start(with: entry.id) } }
            }
            items()
        }
    }

    /// The card around every entry.
    private func row(badge: ContentBadge.Kind, title: String, accessibility: String, hint: String = "Copies it",
                     action: @escaping () -> Void,
                     @ViewBuilder subtitle: () -> some View,
                     @ViewBuilder trailing: () -> some View = { EmptyView() }) -> some View {
        Button(action: action) {
            HStack(spacing: Theme.Space.m) {
                ContentBadge(kind: badge)
                VStack(alignment: .leading, spacing: 3) {
                    Text(SearchHighlight.text(title, query: query))
                        .font(Theme.Font.rowTitle)
                        .lineLimit(1)
                        .foregroundStyle(.primary)
                    HStack(spacing: 4) { subtitle() }
                        .font(Theme.Font.rowSubtitle)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: Theme.Space.s)
                UploadBadge(state: upload).font(.caption)
                trailing()
            }
            .padding(Theme.Space.m)
            .card()
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        }
        .buttonStyle(CardPressStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibility + upload.spoken)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(hint)
        .selectable(entry.id, in: canSelect ? selection : nil)
        .cardRow()
    }

    // MARK: Logins and secrets

    private func secretRow(_ secret: MobileSecret) -> some View {
        let p = secret.payload
        let editable = model.canEdit(spaceId: secret.spaceId, author: secret.record.authorUid)
        return row(badge: .secret, title: p.username ?? p.name,
                   accessibility: "\(secret.isLogin ? "Login" : "Secret") \(p.name)" + (p.username.map { ", \($0)" } ?? ""),
                   action: { copyPassword(secret) }) {
            if p.username != nil { Text(p.name); Text("·") }
            Text(revealed ? p.value : "••••••••")
                .font(revealed ? Theme.Font.rowSubtitle.monospaced() : Theme.Font.rowSubtitle)
                .textSelection(.enabled)
        } trailing: {
            Image(systemName: "doc.on.doc")
                .font(.subheadline)
                .foregroundStyle(.tertiary)
        }
        .editSwipes(editable: editable && !selecting, edit: { edit(secret) }, delete: { confirmingDelete = true })
        .contextMenu {
            menuItems {
                Button(secret.isLogin ? "Copy password" : "Copy secret", systemImage: "key") { copyPassword(secret) }
                if let username = p.username {
                    Button("Copy username", systemImage: "person") {
                        UIPasteboard.general.string = username
                        RecentSites.record(source?.domain)
                    }
                }
                Button(revealed ? "Hide" : "Show", systemImage: revealed ? "eye.slash" : "eye") {
                    withMotion { revealed.toggle() }
                }
                if let site = p.urls?.first, let url = URL(string: site.contains("://") ? site : "https://" + site) {
                    Link(destination: url) { Label("Open \(source?.name ?? site)", systemImage: "safari") }
                }
                sharedMenuItems(secret, editable: editable)
            }
        }
        .secretSheets(model, secret: secret, title: p.username ?? p.name, kind: secret.isLogin ? "login" : "secret",
                      sending: $sending, sharing: $sharing, deleting: $confirmingDelete)
    }

    /// Share link, Send to group, Edit and Delete: the same on every kind of secret.
    @ViewBuilder private func sharedMenuItems(_ secret: MobileSecret, editable: Bool) -> some View {
        if model.isSignedIn {
            Button("Share link…", systemImage: "link") { Task { sharing = await model.shareDraft(for: secret) } }
        }
        if !model.secretTargets.isEmpty {
            Button("Send to group…", systemImage: "paperplane") { sending = true }
        }
        if editable {
            Button("Edit…", systemImage: "pencil") { edit(secret) }
            Divider()
            Button("Delete", systemImage: "trash", role: .destructive) { confirmingDelete = true }
        }
    }

    // MARK: Wi-Fi networks

    /// A tap shows the join QR code; the password copies from the menu.
    private func wifiRow(_ secret: MobileSecret, network: WiFiInfo) -> some View {
        let editable = model.canEdit(spaceId: secret.spaceId, author: secret.record.authorUid)
        return row(badge: .symbol("wifi", Theme.Tint.link), title: secret.payload.name,
                   accessibility: "Wi-Fi network \(network.ssid)", hint: "Shows its QR code",
                   action: { showingNetwork = true }) {
            if secret.payload.name != network.ssid { Text(network.ssid); Text("·") }
            Text(network.security.title)
        } trailing: {
            Image(systemName: "qrcode")
                .font(.subheadline)
                .foregroundStyle(.tertiary)
        }
        .editSwipes(editable: editable && !selecting, edit: { edit(secret) }, delete: { confirmingDelete = true })
        .contextMenu {
            menuItems {
                Button("Show QR code", systemImage: "qrcode") { showingNetwork = true }
                if network.security.needsPassword {
                    Button("Copy password", systemImage: "key") {
                        model.copySensitive(secret.payload.value, label: "Password copied")
                    }
                }
                Button("Copy network name", systemImage: "wifi") {
                    UIPasteboard.general.string = network.ssid
                    model.show("Copied")
                }
                sharedMenuItems(secret, editable: editable)
            }
        }
        .sheet(isPresented: $showingNetwork) { WiFiSheet(secret: secret, network: network) }
        .secretSheets(model, secret: secret, title: secret.payload.name, kind: "Wi-Fi network",
                      sending: $sending, sharing: $sharing, deleting: $confirmingDelete)
    }


    private func edit(_ secret: MobileSecret) {
        editor = .secret(secret, spaceId: secret.spaceId, draft: SecretDraft(secret.payload))
    }

    private func copyPassword(_ secret: MobileSecret) {
        model.copySensitive(secret.payload.value, label: secret.isLogin ? "Password copied" : "Secret copied", source: source?.domain)
    }

    // MARK: Authenticators

    private func otpRow(_ otp: MobileOTP) -> some View {
        let p = otp.payload
        let code = Base32.decode(p.secret).flatMap {
            TOTP.code(key: $0, time: now, algorithm: OTPAlgorithm(parsing: p.algorithm) ?? .sha1, digits: p.digits, period: p.period)
        }
        let edit = { editor = .authenticator(otp, draft: AuthenticatorDraft(p)) }
        return codeCard(code: code, period: p.period) {
            Text(p.issuer.isEmpty ? "Authenticator" : p.issuer)
        }
        .editSwipes(editable: !selecting, edit: edit, delete: { confirmingDelete = true })
        .contextMenu {
            menuItems {
                if let code { Button("Copy code", systemImage: "doc.on.doc") { copyCode(code) } }
                Button("Edit…", systemImage: "pencil", action: edit)
                Divider()
                Button("Delete", systemImage: "trash", role: .destructive) { confirmingDelete = true }
            }
        }
        .confirmDelete($confirmingDelete, title: "Delete this authenticator?",
                       message: "It's removed from all your devices, and anyone you shared its codes with stops getting them. Keep another way to sign in to \(source?.name ?? "the site").") {
            model.deleteOTP(otp)
        }
    }

    private func sharedRow(_ shared: MobileSharedCodes) -> some View {
        let code = shared.batch.code(at: now)
        return codeCard(code: code, period: shared.batch.period) {
            Image(systemName: "person.2.fill").imageScale(.small).foregroundStyle(Theme.Tint.group)
            Text("Shared by \(shared.ownerName)")
                .fontWeight(.semibold)
                .foregroundStyle(Theme.Tint.group)
        }
        .contextMenu {
            menuItems {
                if let code { Button("Copy code", systemImage: "doc.on.doc") { copyCode(code) } }
            }
        }
    }

    private func copyCode(_ code: String) {
        model.copySensitive(code, label: "Code copied", source: source?.domain)
    }

    /// An authenticator: the code large and monospaced, with the ring counting down (the Mac's `LiveCode`).
    private func codeCard(code: String?, period: Int, @ViewBuilder subtitle: () -> some View) -> some View {
        let seconds = TOTP.secondsRemaining(at: now, period: period)
        return row(badge: .authenticator, title: entry.title,
                   accessibility: "Authenticator \(entry.title), code \(code.map { $0.map(String.init).joined(separator: " ") } ?? "unavailable"), \(seconds) seconds left",
                   action: { if let code { copyCode(code) } },
                   subtitle: subtitle) {
            HStack(spacing: Theme.Space.s) {
                Text(code.map(TOTP.grouped) ?? "––– –––")
                    .font(Theme.Font.code)
                    .monospacedDigit()
                    .foregroundStyle(code == nil ? AnyShapeStyle(.tertiary)
                                     : seconds <= 5 ? AnyShapeStyle(Theme.Tint.danger) : AnyShapeStyle(.primary))
                    .contentTransition(.numericText())
                    .motion(Motion.quick, value: code)
                    .minimumScaleFactor(0.7)
                    .lineLimit(1)
                if code != nil {
                    CountdownRing(fraction: TOTP.fractionRemaining(at: now, period: period), secondsLeft: seconds, size: 26)
                }
            }
        }
    }

    // MARK: Notes

    private func noteRow(_ note: OriginPayload.Note, in origin: MobileOrigin) -> some View {
        let rest = note.text.split(whereSeparator: \.isNewline).dropFirst().joined(separator: " ")
        let edit = {
            if let source { editor = .note(source: source, noteId: note.id, text: note.text) }
        }
        return row(badge: .symbol("note.text", Theme.Tint.warning), title: entry.title,
                   accessibility: "Note, \(note.text)", hint: "Edits it", action: edit) {
            Text(rest.isEmpty ? Date(syncMillis: note.updatedAt).shortRelative : rest)
        }
        .editSwipes(editable: !selecting, edit: edit, delete: { confirmingDelete = true })
        .contextMenu {
            menuItems {
                Button("Copy", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = note.text
                    model.show("Copied")
                }
                Button("Edit…", systemImage: "pencil", action: edit)
                Divider()
                Button("Delete", systemImage: "trash", role: .destructive) { confirmingDelete = true }
            }
        }
        .confirmDelete($confirmingDelete, title: "Delete this note?", message: "It's deleted on your other devices too.") {
            model.deleteNote(note.id, of: origin)
        }
    }

    // MARK: Codes from messages

    private func codeRow(_ code: SignInCode) -> some View {
        row(badge: .message, title: code.sender.map { "Message from \($0)" } ?? "Text message",
            accessibility: "Code from \(code.sender ?? "a text message"), \(code.code.map(String.init).joined(separator: " "))",
            action: { model.copySensitive(code.code, label: "Code copied", source: code.domain) }) {
            Text(code.receivedAt.shortRelative)
            if code.reason?.isGuess == true, let domain = code.domain {
                TagLabel(text: "guessed \(domain)", symbol: "questionmark.circle", tint: Theme.Tint.warning)
            }
        } trailing: {
            Text(TOTP.grouped(code.code))
                .font(Theme.Font.code)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .contextMenu {
            menuItems {
                Button(code.domain == nil ? "Assign to site…" : "Change site…", systemImage: "globe") {
                    assignSite = code.domain ?? ""
                    assigning = true
                }
                Button("Remove", systemImage: "trash", role: .destructive) { model.codes.remove(code.id) }
            }
        }
        .alert("Which site is this code for?", isPresented: $assigning) {
            TextField("example.com", text: $assignSite)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
            Button("Save") { model.codes.assign(code.id, to: assignSite) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(code.sender.map { "Codes from \($0) will go there from now on." } ?? "")
        }
    }
}

private extension View {
    /// The sheets every secret row has: Send to group, Share link, and the delete confirmation.
    func secretSheets(_ model: AppModel, secret: MobileSecret, title: String, kind: String, sending: Binding<Bool>,
                      sharing: Binding<ShareLinkDraft?>, deleting: Binding<Bool>) -> some View {
        sheet(isPresented: sending) {
            SendSheet(title: title, badge: .secret, targets: model.secretTargets) { model.send([secret], to: $0) }
        }
        .sheet(item: sharing) { ShareLinkSheet(draft: $0) }
        .confirmDelete(deleting, title: "Delete this \(kind)?",
                       message: secret.spaceId == model.personalSpaceId
                           ? "It's deleted on your other devices too."
                           : "It's deleted from the group for everyone in it.") {
            model.deleteSecret(secret)
        }
    }

    /// Swipe right to edit, left to delete (asked first): for what this account may change.
    @ViewBuilder func editSwipes(editable: Bool, edit: @escaping () -> Void, delete: @escaping () -> Void) -> some View {
        if editable {
            swipeActions(edge: .leading) {
                Button(action: edit) { Label("Edit", systemImage: "pencil") }.tint(Theme.accent)
            }
            .swipeActions(edge: .trailing) {
                Button(action: delete) { Label("Delete", systemImage: "trash") }.tint(Theme.Tint.danger)
            }
        } else {
            self
        }
    }
}
