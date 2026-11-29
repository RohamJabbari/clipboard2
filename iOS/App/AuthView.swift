import SwiftUI

/// One row of Auth: a password or secret, an authenticator (own or shared), or a code from a message.
enum AuthEntry: Identifiable {
    case secret(MobileSecret)
    case otp(MobileOTP)
    case shared(MobileSharedCodes)
    case code(SignInCode)

    var id: String {
        switch self {
        case .secret(let s): "s:" + s.id
        case .otp(let o): "o:" + o.id
        case .shared(let s): "c:" + s.id
        case .code(let c): "m:" + c.id.uuidString
        }
    }

    var title: String {
        switch self {
        case .secret(let s): s.payload.username ?? s.payload.name
        case .otp(let o): o.payload.account.isEmpty ? o.payload.issuer : o.payload.account
        case .shared(let s): s.batch.account.isEmpty ? s.batch.issuer : s.batch.account
        case .code(let c): c.sender ?? "Text message"
        }
    }

    var source: AuthSource? {
        switch self {
        case .secret(let s):
            return AuthSource.domains(ofSites: s.payload.urls ?? []).first.map(AuthSource.domain)
        case .otp(let o):
            return Self.source(urls: o.payload.urls ?? [], issuer: o.payload.issuer)
        case .shared(let s):
            return Self.source(urls: [], issuer: s.batch.issuer)
        case .code(let c):
            return c.domain.map(AuthSource.domain)
        }
    }

    /// Like the Mac: a site set on the authenticator, else its issuer mapped to a site, else the issuer.
    static func source(urls: [String], issuer: String) -> AuthSource? {
        if let domain = AuthSource.domains(ofSites: urls).first { return .domain(domain) }
        let trimmed = issuer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return IssuerDomains.domain(for: trimmed).map(AuthSource.domain) ?? .issuer(trimmed)
    }

    func matches(_ query: String) -> Bool {
        guard !query.isEmpty else { return true }
        let fields: [String?] = switch self {
        case .secret(let s): [s.payload.name, s.payload.username] + (s.payload.urls ?? []).map(Optional.some)
        case .otp(let o): [o.payload.issuer, o.payload.account]
        case .shared(let s): [s.batch.issuer, s.batch.account, s.ownerName]
        case .code(let c): [c.sender, c.domain]
        }
        return (fields.compactMap { $0 } + [source?.name ?? ""]).contains { $0.localizedStandardContains(query) }
    }
}

struct AuthView: View {
    @Environment(AppModel.self) private var model
    @State private var search = ""

    struct Section: Identifiable {
        var id: String
        var title: String
        var source: AuthSource?
        var items: [AuthEntry]
    }

    private func sections(now: Date) -> [Section] {
        let vault = model.vault.state
        let liveCodes = model.codes.codes.filter { $0.isLive(at: now) }
        let query = search.trimmingCharacters(in: .whitespaces)
        let entries: [AuthEntry] = (vault.secrets.map(AuthEntry.secret) + vault.otps.map(AuthEntry.otp)
            + vault.shared.filter { $0.batch.code(at: now) != nil }.map(AuthEntry.shared)
            + liveCodes.filter { $0.domain != nil }.map(AuthEntry.code))
            .filter { $0.matches(query) }
        // Sites with a fresh code from a message first, then the ones used last.
        var lastUsed = RecentSites.lastUsed()
        for code in liveCodes {
            guard let domain = code.domain else { continue }
            let key = AuthSource.domain(domain).key
            lastUsed[key] = max(lastUsed[key] ?? .distantPast, code.receivedAt.addingTimeInterval(24 * 3600))
        }
        var sections = AuthSourceGrouping.group(entries, source: \.source, title: \.title, lastUsed: lastUsed)
            .map { Section(id: $0.source?.key ?? "none", title: $0.title, source: $0.source, items: $0.items) }
        // Codes nobody could place: on top, so they're found while they're fresh.
        let unplaced = liveCodes.filter { $0.domain == nil }.map(AuthEntry.code).filter { $0.matches(query) }
        if !unplaced.isEmpty { sections.insert(Section(id: "messages", title: "From messages", items: unplaced), at: 0) }
        return sections
    }

    var body: some View {
        NavigationStack {
            Group {
                if model.authLock.isUnlocked {
                    unlocked.transition(.opacity)
                } else {
                    AuthLockedView(lock: model.authLock).transition(.opacity)
                }
            }
            .navigationTitle("Auth")
        }
        .motion(Motion.fade, value: model.authLock.isUnlocked)
        .onChange(of: model.authLock.isUnlocked) { _, unlocked in
            if !unlocked { search = "" }
        }
    }

    private var unlocked: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let sections = sections(now: context.date)
            List {
                ForEach(sections) { section in
                    SwiftUI.Section {
                        ForEach(section.items) { entry in
                            AuthRow(entry: entry, source: section.source, now: context.date, query: search)
                        }
                    } header: {
                        SectionHeading(title: section.title) {
                            if section.id == "messages" {
                                ContentBadge(kind: .message, size: 22)
                            } else if let source = section.source {
                                SourceIcon(name: source.name, key: source.key, size: 22)
                            }
                        }
                    }
                }
            }
            .listStyle(.plain)
            .listSectionSeparator(.hidden)
            .canvasBackground()
            .overlay {
                if sections.isEmpty {
                    if search.isEmpty {
                        EmptyState(symbol: "key.fill", tint: Theme.Tint.authenticator, title: "Nothing in Auth Yet",
                                   message: "Passwords and authenticators from your Mac show up here, and codes from text messages once SMS codes are set up (Settings).")
                    } else {
                        EmptyState(symbol: "magnifyingglass", tint: .secondary, title: "No Results",
                                   message: "No password or code matches “\(search)”.")
                    }
                }
            }
        }
        .searchable(text: $search, prompt: "Search sites, accounts and codes")
        .refreshable { await model.syncNow() }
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
                Text("Auth Is Locked")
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
/// ring. A tap copies (Auth was unlocked on the way in, AuthLock: no prompt here).
struct AuthRow: View {
    @Environment(AppModel.self) private var model
    let entry: AuthEntry
    let source: AuthSource?
    let now: Date
    var query = ""
    @State private var revealed = false
    @State private var assigning = false
    @State private var assignSite = ""

    var body: some View {
        switch entry {
        case .secret(let secret): secretRow(secret)
        case .otp(let otp): otpRow(otp)
        case .shared(let shared): sharedRow(shared)
        case .code(let code): codeRow(code)
        }
    }

    /// The card around every entry.
    private func row(badge: ContentBadge.Kind, title: String, accessibility: String,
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
                trailing()
            }
            .padding(Theme.Space.m)
            .card()
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        }
        .buttonStyle(CardPressStyle())
        .cardRow()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibility)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Copies it")
    }

    private func secretRow(_ secret: MobileSecret) -> some View {
        let p = secret.payload
        return row(badge: .secret, title: p.username ?? p.name,
                   accessibility: "Password \(p.name)" + (p.username.map { ", \($0)" } ?? ""),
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
        .contextMenu {
            Button("Copy Password", systemImage: "key") { copyPassword(secret) }
            if let username = p.username {
                Button("Copy Username", systemImage: "person") {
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
        }
    }

    private func copyPassword(_ secret: MobileSecret) {
        model.copySensitive(secret.payload.value, label: "Password copied", source: source?.domain)
    }

    private func otpRow(_ otp: MobileOTP) -> some View {
        let p = otp.payload
        let code = Base32.decode(p.secret).flatMap {
            TOTP.code(key: $0, time: now, algorithm: OTPAlgorithm(parsing: p.algorithm) ?? .sha1, digits: p.digits, period: p.period)
        }
        return codeCard(code: code, period: p.period) {
            Text(p.issuer.isEmpty ? "Authenticator" : p.issuer)
        }
    }

    private func sharedRow(_ shared: MobileSharedCodes) -> some View {
        codeCard(code: shared.batch.code(at: now), period: shared.batch.period) {
            Image(systemName: "person.2.fill").imageScale(.small).foregroundStyle(Theme.Tint.group)
            Text("Shared by \(shared.ownerName)")
                .fontWeight(.semibold)
                .foregroundStyle(Theme.Tint.group)
        }
    }

    /// An authenticator: the code large and monospaced, with the ring counting down (the Mac's `LiveCode`).
    private func codeCard(code: String?, period: Int, @ViewBuilder subtitle: () -> some View) -> some View {
        let seconds = TOTP.secondsRemaining(at: now, period: period)
        return row(badge: .authenticator, title: entry.title,
                   accessibility: "Authenticator \(entry.title), code \(code.map { $0.map(String.init).joined(separator: " ") } ?? "unavailable"), \(seconds) seconds left",
                   action: { if let code { model.copySensitive(code, label: "Code copied", source: source?.domain) } },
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
            Button(code.domain == nil ? "Assign to Site…" : "Change Site…", systemImage: "globe") {
                assignSite = code.domain ?? ""
                assigning = true
            }
            Button("Remove", systemImage: "trash", role: .destructive) { model.codes.remove(code.id) }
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
