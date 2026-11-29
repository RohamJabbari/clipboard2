import Foundation

/// Signing in without a password (docs/features/passwordless.md → Sign in on a new device,
/// Recovery): this iPhone makes its own P-256 key, asks the account's signed-in devices (or its
/// recovery contacts) and shows the number they must pick. The account key comes back wrapped to
/// that key, so it never leaves a trusted device in the clear.
nonisolated struct PasswordlessSignIn: Sendable {
    let api: any SyncService
    let deviceName: String?

    /// A request to be let in, as this iPhone waits for it.
    struct Request: Sendable, Equatable {
        var ticket: DeviceLoginTicket
        var deviceKey: Data
        var progress: DeviceLoginProgress
    }

    enum Answer: Sendable, Equatable {
        case waiting
        case approved(MobileSession)
        case closed(DeviceLoginProgress.Status)
    }

    enum RecoveryAnswer: Sendable, Equatable {
        case waiting(approvals: Int, needed: Int, releaseAt: Date?)
        case ready(MobileSession)
        case closed(RecoveryProgress.Status)
    }

    private func device(_ key: Data) throws -> DeviceInfo {
        DeviceInfo(publicKey: try SyncCrypto.publicKey(of: key), name: deviceName)
    }

    private static func check(_ window: SessionWindow, acknowledgement: String) throws {
        guard window.isValid else { throw SignInError.invalidWindow }
        guard window.canStart(acknowledgement: acknowledgement) else { throw SignInError.acknowledgementNeeded }
    }

    // MARK: Approval from another device

    func requestAccess(identifier raw: String, window: SessionWindow, acknowledgement: String) async throws -> Request {
        try Self.check(window, acknowledgement: acknowledgement)
        let identifier = PasswordlessText.identifier(raw)
        let key = SyncCrypto.newPrivateKey()
        let device = try device(key)
        let ticket = try await api.requestDeviceLogin(WindowedRequest(identifier: identifier, method: nil, device: device,
                                                                      window: window, acknowledgement: SessionWindow.acknowledgement))
        let progress = DeviceLoginProgress(requestId: ticket.requestId, identifier: identifier,
                                           number: PasswordlessCrypto.matchNumber(requestId: ticket.requestId, devicePublicKey: device.publicKey),
                                           expiresAt: Date(syncMillis: ticket.expiresAt), window: window)
        return Request(ticket: ticket, deviceKey: key, progress: progress)
    }

    func poll(_ request: Request) async throws -> Answer {
        let result = try await api.pollDeviceLogin(id: request.ticket.requestId, secret: request.ticket.secret)
        return try Self.answer(result, request: request)
    }

    /// What a poll means for this iPhone (pure, so it's testable).
    static func answer(_ result: DeviceLoginPoll, request: Request) throws -> Answer {
        switch result.status {
        case "pending": return .waiting
        case "approved":
            let (remote, ak) = try PasswordlessCrypto.approvedAccountKey(result, requestId: request.ticket.requestId,
                                                                        devicePrivateKey: request.deviceKey)
            return .approved(try MobileSession.make(remote, accountKey: ak, deviceKey: request.deviceKey))
        default: return .closed(DeviceLoginProgress.Status(closed: result.status))
        }
    }

    /// Stops waiting; the other devices stop asking.
    func cancel(_ request: Request) async {
        try? await api.cancelDeviceLogin(id: request.ticket.requestId, secret: request.ticket.secret)
    }

    // MARK: Recovery with contacts

    func startRecovery(identifier raw: String, window: SessionWindow, acknowledgement: String) async throws -> PendingRecovery {
        try Self.check(window, acknowledgement: acknowledgement)
        let identifier = PasswordlessText.identifier(raw)
        let key = SyncCrypto.newPrivateKey()
        let ticket = try await api.startRecovery(WindowedRequest(identifier: identifier, method: "contacts", device: try device(key),
                                                                 window: window, acknowledgement: SessionWindow.acknowledgement))
        return PendingRecovery(recoveryId: ticket.recoveryId, secret: ticket.secret, devicePrivateKey: key, identifier: identifier,
                               releaseAt: Date(syncMillis: ticket.releaseAt), expiresAt: Date(syncMillis: ticket.expiresAt),
                               windowMs: window.milliseconds)
    }

    func poll(_ pending: PendingRecovery) async throws -> RecoveryAnswer {
        let result = try await api.pollRecovery(id: pending.recoveryId, secret: pending.secret)
        return try Self.answer(result, pending: pending)
    }

    static func answer(_ result: RecoveryPoll, pending: PendingRecovery) throws -> RecoveryAnswer {
        switch result.status {
        case "waiting":
            return .waiting(approvals: result.approvals ?? 0, needed: result.needed ?? 1,
                            releaseAt: result.releaseAt.map(Date.init(syncMillis:)))
        case "ready":
            guard let token = result.token, let account = result.account else { throw PasswordlessError.recoveryShareMissing }
            let ak = try PasswordlessCrypto.recoveredAccountKey(result, recoveryId: pending.recoveryId,
                                                                devicePrivateKey: pending.devicePrivateKey)
            return .ready(try MobileSession.make(RemoteSession(token: token, expiresAt: result.expiresAt, account: account),
                                                 accountKey: ak, deviceKey: pending.devicePrivateKey))
        default:
            return .closed(RecoveryProgress.Status(closed: result.status))
        }
    }

    func cancel(_ pending: PendingRecovery) async {
        try? await api.cancelRecovery(id: pending.recoveryId, secret: pending.secret)
    }

    static func progress(of pending: PendingRecovery) -> RecoveryProgress {
        let pub = (try? SyncCrypto.publicKey(of: pending.devicePrivateKey)) ?? Data()
        return RecoveryProgress(recoveryId: pending.recoveryId, identifier: pending.identifier,
                                number: PasswordlessCrypto.matchNumber(requestId: pending.recoveryId, devicePublicKey: pub),
                                releaseAt: pending.releaseAt)
    }
}

/// A recovery this iPhone is waiting out (72 hours): kept in the app's own Keychain until it's done.
nonisolated enum RecoveryKeychain {
    static let item = KeychainJSON<PendingRecovery>(service: "at.softmaze.Clippy.ios.recovery", account: "pending", shared: false)

    static func load() -> PendingRecovery? { item.read() }
    static func save(_ pending: PendingRecovery?) {
        if let pending { item.write(pending) } else { item.delete() }
    }
}
