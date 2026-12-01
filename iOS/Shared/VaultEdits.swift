import Foundation

// Changes to the vault (docs/features/ios.md → Editing in Auth): edits made here, versions from
// the server, and what a push did. One set of rules for secrets, authenticators and origins, the
// same last-write-wins as clips.

nonisolated extension VaultState {
    /// An item made or edited here: stamped newer than what's stored and marked for the next push.
    mutating func save<Item: VaultItem>(_ item: Item, in list: WritableKeyPath<VaultState, [Item]>, now: Date = .now) {
        var item = item
        let previous = self[keyPath: list].first { $0.id == item.id }?.record
        item.record = SyncRecord(updatedAt: max(now.syncMillis, (previous?.updatedAt ?? 0) + 1), needsPush: true,
                                 synced: previous?.synced ?? false, authorUid: previous?.authorUid, pushError: nil)
        upsert(item, in: list)
    }

    /// Deleted here: gone at once, and a tombstone for the server when it was synced. An
    /// authenticator takes its whole space along (`wholeSpace`).
    mutating func delete<Item: VaultItem>(_ id: String, in list: WritableKeyPath<VaultState, [Item]>, wholeSpace: Bool = false,
                                          now: Date = .now) {
        guard let item = self[keyPath: list].first(where: { $0.id == id }) else { return }
        self[keyPath: list].removeAll { $0.id == id }
        guard item.record.synced, item.spaceId != MobileOTP.newSpace else { return }
        deletes.append(PendingDelete(id: id, spaceId: item.spaceId, at: max(now.syncMillis, item.record.updatedAt + 1),
                                     wholeSpace: wholeSpace ? true : nil))
    }

    /// A version from the server. A newer one here (changed and not pushed yet) stays.
    mutating func receive<Item: VaultItem>(_ item: Item, in list: WritableKeyPath<VaultState, [Item]>) {
        if let local = self[keyPath: list].first(where: { $0.id == item.id }), local.record.updatedAt > item.record.updatedAt { return }
        upsert(item, in: list)
    }

    /// The server accepted `sent` at `updatedAt`. Changed again meanwhile: that change still waits.
    mutating func pushed<Item: VaultItem>(_ sent: Item, in list: WritableKeyPath<VaultState, [Item]>, updatedAt: Int64,
                                          author: String) {
        guard let index = self[keyPath: list].firstIndex(where: { $0.id == sent.id }) else { return }
        var current = self[keyPath: list][index]
        let changedMeanwhile = current.syncPayload != sent.syncPayload
        current.record = SyncRecord(updatedAt: max(updatedAt, current.record.updatedAt), needsPush: changedMeanwhile, synced: true,
                                    authorUid: author, pushError: nil)
        self[keyPath: list][index] = current
    }

    /// The server's version wins (a conflict, or a push refused for good: someone else's item in
    /// a group, no access): this one stops waiting and takes what the server sends next. A
    /// refusal keeps its reason to report.
    mutating func yield<Item: VaultItem>(_ id: String, in list: WritableKeyPath<VaultState, [Item]>, reason: String? = nil) {
        guard let index = self[keyPath: list].firstIndex(where: { $0.id == id }) else { return }
        self[keyPath: list][index].record.needsPush = false
        self[keyPath: list][index].record.updatedAt = 0
        self[keyPath: list][index].record.pushError = reason
    }

    /// Reasons pushes were refused, once each.
    mutating func takeRefusals() -> [String] {
        var reasons: [String] = []
        func take<Item: VaultItem>(_ list: WritableKeyPath<VaultState, [Item]>) {
            for index in self[keyPath: list].indices {
                guard let reason = self[keyPath: list][index].record.pushError else { continue }
                reasons.append(reason)
                self[keyPath: list][index].record.pushError = nil
            }
        }
        take(\.secrets)
        take(\.otps)
        take(\.origins)
        return reasons
    }

    /// A tombstone from the server: whatever it was, it's gone.
    mutating func forget(_ id: String) {
        secrets.removeAll { $0.id == id }
        otps.removeAll { $0.id == id }
        origins.removeAll { $0.id == id }
    }

    private mutating func upsert<Item: VaultItem>(_ item: Item, in list: WritableKeyPath<VaultState, [Item]>) {
        if let index = self[keyPath: list].firstIndex(where: { $0.id == item.id }) {
            self[keyPath: list][index] = item
        } else {
            self[keyPath: list].append(item)
        }
    }
}

// MARK: - Notes on a site

nonisolated extension VaultState {
    /// The origin a site's notes live in: one that claims its domain, else one with its name.
    func origin(for source: AuthSource) -> MobileOrigin? {
        if let domain = source.domain,
           let match = origins.first(where: { AuthSource.domains(ofSites: $0.payload.domains ?? []).contains(domain) }) {
            return match
        }
        return origins.first { $0.payload.name.localizedCaseInsensitiveCompare(source.name) == .orderedSame }
    }

    /// Adds a note to a site, or changes one (`noteId`). A site without an origin gets one, in the
    /// personal space, claiming its domain, so the Mac files it there too.
    mutating func saveNote(_ text: String, noteId: String? = nil, for source: AuthSource, personalSpaceId: String,
                           now: Date = .now) {
        let ms = now.syncMillis
        var origin = origin(for: source) ?? MobileOrigin(
            id: SyncCrypto.newID(), spaceId: personalSpaceId,
            payload: OriginPayload(name: source.name, domains: source.domain.map { [$0] } ?? [], createdAt: ms, updatedAt: ms))
        var notes = origin.payload.notes ?? []
        if let noteId, let index = notes.firstIndex(where: { $0.id == noteId }) {
            guard notes[index].text != text else { return }
            notes[index].text = text
            notes[index].updatedAt = ms
        } else {
            notes.append(OriginPayload.Note(id: SyncCrypto.newID(), text: text, createdAt: ms, updatedAt: ms))
        }
        origin.payload.notes = notes
        origin.payload.updatedAt = ms
        save(origin, in: \.origins, now: now)
    }

    mutating func deleteNote(_ noteId: String, of originId: String, now: Date = .now) {
        guard var origin = origins.first(where: { $0.id == originId }) else { return }
        let notes = (origin.payload.notes ?? []).filter { $0.id != noteId }
        origin.payload.notes = notes.isEmpty ? nil : notes
        origin.payload.updatedAt = now.syncMillis
        save(origin, in: \.origins, now: now)
    }
}

// MARK: - Drafts

/// The login, secret or Wi-Fi editor's fields (the Mac's secret editor): a login has a username,
/// both may have sites and notes; a Wi-Fi network has its name, security and hidden flag.
nonisolated struct SecretDraft: Equatable, Sendable {
    var name = ""
    var username = ""
    var value = ""
    /// Comma or newline separated.
    var sites = ""
    var notes = ""
    var isLogin = true
    /// A Wi-Fi network (docs/features/sharing.md): `value` is its password.
    var isWiFi = false
    var ssid = ""
    var security = WiFiSecurity.wpa2
    var hidden = false

    init(isLogin: Bool = true, site: String? = nil) {
        self.isLogin = isLogin
        sites = site ?? ""
        name = site ?? ""
    }

    static func newWiFi() -> SecretDraft {
        var draft = SecretDraft(isLogin: false)
        draft.isWiFi = true
        return draft
    }

    init(_ secret: SecretPayload) {
        name = secret.name
        username = secret.username ?? ""
        value = secret.value
        sites = (secret.urls ?? []).joined(separator: ", ")
        notes = secret.notes ?? ""
        isLogin = secret.username != nil
        if let wifi = secret.wifi {
            isWiFi = true
            ssid = wifi.ssid
            security = wifi.security
            hidden = wifi.isHidden
        }
    }

    var siteList: [String] {
        sites.split(whereSeparator: { $0 == "," || $0.isNewline }).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// Why it can't be saved yet; nil when it can.
    var problem: String? {
        if isWiFi {
            if ssid.isEmpty { return "Enter the network name." }
            return security.needsPassword && value.isEmpty ? "Enter the password." : nil
        }
        if value.isEmpty { return isLogin ? "Enter the password." : "Enter the secret." }
        if isLogin && username.trimmingCharacters(in: .whitespaces).isEmpty { return "Enter the username." }
        if !isLogin && name.trimmingCharacters(in: .whitespaces).isEmpty { return "Enter a name." }
        return nil
    }

    /// The payload to store: what the fields say, on top of what the item had (its folder,
    /// origin and creation time stay).
    func payload(updating existing: SecretPayload?, now: Date = .now) -> SecretPayload {
        if isWiFi {
            let title = name.trimmingCharacters(in: .whitespaces)
            return SecretPayload(name: title.isEmpty ? ssid : title, value: security.needsPassword ? value : "",
                                 createdAt: existing?.createdAt ?? now.syncMillis, folder: existing?.folder, notes: notes,
                                 origin: existing?.origin, wifi: WiFiInfo(ssid: ssid, security: security, hidden: hidden))
        }
        let user = isLogin ? username : ""
        let fallbackName = AuthSource.domains(ofSites: siteList).first ?? user
        let title = name.trimmingCharacters(in: .whitespaces)
        return SecretPayload(name: title.isEmpty ? fallbackName : title, value: value,
                             createdAt: existing?.createdAt ?? now.syncMillis, folder: existing?.folder,
                             username: user, urls: siteList, notes: notes, origin: existing?.origin)
    }
}

/// The authenticator editor's fields (the Mac's `AuthenticatorFormView`): typed in, or from a
/// pasted `otpauth://` link.
nonisolated struct AuthenticatorDraft: Equatable, Sendable {
    var issuer = ""
    var account = ""
    var website = ""
    /// Base32, or an `otpauth://` link (which also sets the rest).
    var key = ""
    var algorithm = OTPAlgorithm.sha1
    var digits = 6
    var period = 30

    init(site: String? = nil) {
        website = site ?? ""
    }

    init(_ otp: OTPPayload) {
        issuer = otp.issuer
        account = otp.account
        website = (otp.urls ?? []).joined(separator: ", ")
        key = otp.secret
        algorithm = OTPAlgorithm(parsing: otp.algorithm) ?? .sha1
        digits = otp.digits
        period = otp.period
    }

    /// A pasted link fills every field it carries.
    mutating func useLink(_ text: String) -> String? {
        switch OTPAuthURI.parse(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
        case .success(let parsed):
            if !parsed.issuer.isEmpty { issuer = parsed.issuer }
            if !parsed.account.isEmpty { account = parsed.account }
            key = parsed.secret
            algorithm = parsed.algorithm
            digits = parsed.digits
            period = parsed.period
            return nil
        case .failure(let error):
            return error.message
        }
    }

    /// The payload to store, or why it can't be made.
    func payload(updating existing: OTPPayload?, now: Date = .now) -> Result<OTPPayload, DraftError> {
        let name = issuer.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty || !account.trimmingCharacters(in: .whitespaces).isEmpty else {
            return .failure(DraftError("Enter the issuer or the account."))
        }
        guard let secret = Base32.normalize(key), let decoded = Base32.decode(secret), !decoded.isEmpty else {
            return .failure(DraftError("The setup key isn't valid. It's the letters and digits the site shows next to the QR code."))
        }
        guard TOTP.digitRange.contains(digits), (10...300).contains(period) else {
            return .failure(DraftError(OTPAuthError.unsupportedDigits.message))
        }
        let ms = now.syncMillis
        let sites = website.split(whereSeparator: { $0 == "," || $0.isNewline }).map { $0.trimmingCharacters(in: .whitespaces) }
        return .success(OTPPayload(issuer: name, account: account.trimmingCharacters(in: .whitespaces), secret: secret,
                                   algorithm: algorithm.rawValue, digits: digits, period: period,
                                   createdAt: existing?.createdAt ?? ms, updatedAt: ms, urls: sites, origin: existing?.origin))
    }
}

nonisolated struct DraftError: Error, Equatable, Sendable {
    let message: String
    init(_ message: String) { self.message = message }
}
