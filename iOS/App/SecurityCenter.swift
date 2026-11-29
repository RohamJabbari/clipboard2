import Foundation
import Observation

/// What this signed-in iPhone is asked to approve (docs/features/passwordless.md): new devices of
/// the account, recoveries of it, contacts' recoveries it vouches for, recovery invitations and
/// contact requests. Watched through `GET /v1/heads` (`security`, `contacts`); acting on them uses
/// the same checks and key wrapping as the Mac (PasswordlessCrypto).
@Observable
final class SecurityCenter {
    private(set) var deviceRequests: [PendingDeviceRequest] = []
    private(set) var accountRecoveries: [AccountRecovery] = []
    private(set) var helpRequests: [RecoveryHelpRequest] = []
    private(set) var invitations: [RecoveryInvitation] = []
    private(set) var contactRequests = ContactRequests()
    /// Something new arrived: what to say ("“MacBook” wants to sign in").
    @ObservationIgnored var onAlert: ((String) -> Void)?

    /// The API and session to act with; nil while signed out.
    @ObservationIgnored var context: () -> (api: any SyncService, session: MobileSession)? = { nil }
    @ObservationIgnored private var securityRevision: String?
    @ObservationIgnored private var contactsRevision: String?
    @ObservationIgnored private var announced: Set<String> = []

    /// Items waiting for an answer here (the Settings tab's badge).
    var attentionCount: Int {
        deviceRequests.count + accountRecoveries.count + helpRequests.count + invitations.filter { !$0.accepted }.count
            + contactRequests.incoming.count
    }

    /// Recovery contacts you already are, for whom.
    var vouchingFor: [RecoveryInvitation] { invitations.filter(\.accepted) }

    func reset() {
        deviceRequests = []
        accountRecoveries = []
        helpRequests = []
        invitations = []
        contactRequests = ContactRequests()
        securityRevision = nil
        contactsRevision = nil
        announced = []
    }

    // MARK: Watching

    /// One heads poll; reloads what moved. Servers without heads are asked directly.
    func check() async {
        guard let (api, _) = context() else { return }
        guard let heads = try? await api.heads() else { return await refresh() }
        if heads.security != securityRevision || heads.security == nil {
            securityRevision = heads.security
            await refreshSecurity()
        }
        if heads.contacts != contactsRevision {
            contactsRevision = heads.contacts
            await refreshContacts()
        }
    }

    func refresh() async {
        await refreshSecurity()
        await refreshContacts()
    }

    private func refreshSecurity() async {
        guard let (api, _) = context() else { return }
        async let requests = try? api.deviceRequests()
        async let recoveries = try? api.accountRecoveries()
        async let help = try? api.recoveryRequests()
        async let invited = try? api.recoveryInvitations()
        let (r, m, h, i) = await (requests, recoveries, help, invited)
        if let r, r != deviceRequests { deviceRequests = r }
        if let m, m != accountRecoveries { accountRecoveries = m }
        if let h, h != helpRequests { helpRequests = h }
        if let i, i != invitations { invitations = i }
        announce()
    }

    private func refreshContacts() async {
        guard let (api, _) = context(), let requests = try? await api.contactRequests() else { return }
        if requests != contactRequests { contactRequests = requests }
        announce()
    }

    private func announce() {
        var alerts: [String] = []
        for request in deviceRequests where announced.insert("device:\(request.id)").inserted {
            alerts.append("“\(request.deviceName ?? PasswordlessText.platform(request.platform))” wants to sign in")
        }
        for recovery in accountRecoveries where announced.insert("recovery:\(recovery.id)").inserted {
            alerts.append("Someone started recovering your account")
        }
        for help in helpRequests where announced.insert("help:\(help.id)").inserted {
            alerts.append("\(help.name) needs your approval to recover their account")
        }
        for invitation in invitations where !invitation.accepted && announced.insert("invite:\(invitation.id)").inserted {
            alerts.append("\(invitation.name) asked you to be their recovery contact")
        }
        for request in contactRequests.incoming where announced.insert("contact:\(request.id)").inserted {
            alerts.append("\(request.name) wants to add you as a contact")
        }
        if let first = alerts.first { onAlert?(alerts.count == 1 ? first : "\(first) (+\(alerts.count - 1) more)") }
    }

    private func require() throws -> (api: any SyncService, session: MobileSession) {
        guard let context = context() else { throw CocoaError(.userCancelled) }
        return context
    }

    // MARK: New devices

    /// The pick is checked here first; only the right number wraps the account key to the new
    /// device. A wrong one is reported (which closes the request) and throws.
    func approve(_ request: PendingDeviceRequest, picked number: Int) async throws {
        let (api, session) = try require()
        defer { deviceRequests.removeAll { $0.id == request.id } }
        guard let wrapped = try PasswordlessCrypto.approval(requestId: request.id, devicePublicKey: request.devicePublicKey,
                                                            picked: number, accountKey: session.accountKey, uid: session.uid)
        else {
            try? await api.approveDeviceRequest(id: request.id, number: number, wrappedAccountKey: nil)
            throw PasswordlessError.numberMismatch
        }
        do {
            try await api.approveDeviceRequest(id: request.id, number: number, wrappedAccountKey: wrapped)
        } catch let error as SyncAPIError where error.code == "number_mismatch" {
            throw PasswordlessError.numberMismatch
        }
    }

    /// `block`: "This wasn't me" (that source is blocked and new requests pause for a while).
    func deny(_ request: PendingDeviceRequest, block: Bool) async throws {
        try await require().api.denyDeviceRequest(id: request.id, block: block)
        deviceRequests.removeAll { $0.id == request.id }
    }

    /// Someone may be taking over the account: stop it.
    func cancel(_ recovery: AccountRecovery) async throws {
        try await require().api.cancelAccountRecovery(id: recovery.id)
        accountRecoveries.removeAll { $0.id == recovery.id }
    }

    // MARK: Vouching for a contact

    func accept(_ invitation: RecoveryInvitation) async throws {
        try await require().api.acceptRecoveryInvitation(setupId: invitation.setupId)
        await refreshSecurity()
    }

    func decline(_ invitation: RecoveryInvitation) async throws {
        try await require().api.declineRecoveryInvitation(setupId: invitation.setupId)
        invitations.removeAll { $0.id == invitation.id }
    }

    /// Open your share and wrap it to their new device, after the number check.
    func approve(_ help: RecoveryHelpRequest, picked number: Int) async throws {
        let (api, session) = try require()
        defer { helpRequests.removeAll { $0.id == help.id } }
        guard let rewrapped = try PasswordlessCrypto.recoveryApproval(help, picked: number, privateKey: session.privateKey,
                                                                      uid: session.uid)
        else {
            try? await api.approveRecovery(id: help.id, number: number, wrappedShare: nil)
            throw PasswordlessError.numberMismatch
        }
        try await api.approveRecovery(id: help.id, number: number, wrappedShare: rewrapped)
    }

    func deny(_ help: RecoveryHelpRequest) async throws {
        try await require().api.denyRecovery(id: help.id)
        helpRequests.removeAll { $0.id == help.id }
    }

    // MARK: Contacts

    /// Asks someone to become a contact: a new direct space whose key is wrapped to both of you.
    func requestContact(username raw: String) async throws {
        let (api, session) = try require()
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        if name.hasPrefix("@") { name.removeFirst() }
        let user = try await api.user(named: name)
        let id = SyncCrypto.newID()
        let key = SyncCrypto.randomBytes(32)
        let request = try await api.requestContact(
            username: user.username ?? name, spaceId: id,
            wrappedKey: try SyncCrypto.wrapSpaceKey(key, spaceId: id, memberUid: session.uid,
                                                   memberPublicKey: try SyncCrypto.publicKey(of: session.privateKey)),
            recipientWrappedKey: try SyncCrypto.wrapSpaceKey(key, spaceId: id, memberUid: user.uid, memberPublicKey: user.publicKey))
        contactRequests.outgoing.removeAll { $0.spaceId == request.spaceId }
        contactRequests.outgoing.insert(request, at: 0)
    }

    func accept(_ request: ContactRequest) async throws {
        do {
            _ = try await require().api.acceptContactRequest(spaceId: request.spaceId)
        } catch let error as SyncAPIError where error.status == 404 {
            // Cancelled meanwhile.
        }
        contactRequests.incoming.removeAll { $0.spaceId == request.spaceId }
    }

    /// Declines an incoming request or cancels an outgoing one.
    func dismiss(_ request: ContactRequest) async throws {
        do {
            try await require().api.deleteContactRequest(spaceId: request.spaceId)
        } catch let error as SyncAPIError where error.status == 404 {
            // Already gone.
        }
        contactRequests.incoming.removeAll { $0.spaceId == request.spaceId }
        contactRequests.outgoing.removeAll { $0.spaceId == request.spaceId }
    }

    /// Ends the contact for both of you.
    func remove(contact spaceId: String) async throws {
        try await require().api.deleteContact(spaceId: spaceId)
    }

    /// Server refusals of a contact action, in the user's terms.
    static func contactError(_ error: any Error, name: String) -> String {
        switch (error as? SyncAPIError)?.code {
        case "not_found": "Nobody has the username “\(name)”. Check the spelling."
        case "invalid": "That's your own username."
        case "conflict": "You and \(name) are already contacts, or a request between you is waiting."
        case "quota_exceeded": "You've reached the limit for contacts."
        default: error.localizedDescription
        }
    }
}
