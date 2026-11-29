import Foundation

// The passwordless flows both apps run (docs/features/passwordless.md → Flows): the new device's
// progress, the approver's number check and key wrapping, and putting a recovered account key
// back together. The Mac (SyncAccount) and iOS (DeviceSignIn, SecurityCenter) share these.

nonisolated enum PasswordlessError: LocalizedError, Equatable {
    case numberMismatch
    case recoveryShareMissing
    case approvalIncomplete

    var errorDescription: String? {
        switch self {
        case .numberMismatch: "That wasn't the number on the new device, so it wasn't let in. If you're signing in yourself, start again there."
        case .recoveryShareMissing: "The recovery didn't include every share. Start it again."
        case .approvalIncomplete: "The approval was incomplete. Start again."
        }
    }
}

/// A new device waiting for another device to let it in: the number to show, and how it went.
nonisolated struct DeviceLoginProgress: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case waiting
        case denied
        case mismatch
        case expired
        case cancelled
        case failed(String)

        /// A poll's `status` once it isn't `pending` or `approved`.
        init(closed status: String) {
            switch status {
            case "denied": self = .denied
            case "mismatch": self = .mismatch
            case "cancelled": self = .cancelled
            case "expired": self = .expired
            default: self = .failed("This sign-in request can't be used any more. Start again.")
            }
        }
    }
    var requestId: String
    var identifier: String
    var number: Int
    var expiresAt: Date
    var window: SessionWindow
    var status: Status = .waiting

    var isWaiting: Bool { status == .waiting }
}

/// A device recovering an account: the number contacts must pick, and when the server lets go.
nonisolated struct RecoveryProgress: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case waiting
        case denied
        case mismatch
        case cancelled
        case expired
        case failed(String)

        init(closed status: String) {
            switch status {
            case "denied": self = .denied
            case "mismatch": self = .mismatch
            case "cancelled": self = .cancelled
            case "expired": self = .expired
            default: self = .failed("This recovery can't be used any more.")
            }
        }
    }
    var recoveryId: String
    var identifier: String
    var number: Int
    var releaseAt: Date
    var approvals = 0
    var needed = 1
    var status: Status = .waiting
}

/// A recovery started on this device, kept until it's done (the wait is 72 hours).
nonisolated struct PendingRecovery: Codable, Sendable, Equatable {
    var recoveryId: String
    var secret: String
    var devicePrivateKey: Data
    var identifier: String
    var releaseAt: Date
    var expiresAt: Date
    var windowMs: Int64?
}

/// Words the passwordless UI shares.
nonisolated enum PasswordlessText {
    /// "Vienna, AT", "AT", or nil when unknown.
    static func location(country: String?, city: String?) -> String? {
        switch (city?.isEmpty == false ? city : nil, country?.isEmpty == false ? country : nil) {
        case let (city?, country?): "\(city), \(country)"
        case let (nil, country?): country
        case let (city?, nil): city
        default: nil
        }
    }

    static func platform(_ platform: String?) -> String {
        switch platform {
        case "macos": "Mac"
        case "windows": "Windows PC"
        case "ios": "iPhone or iPad"
        case let other?: other
        case nil: "Unknown device"
        }
    }

    /// Email addresses are matched in lowercase; usernames as typed (trimmed).
    static func identifier(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.contains("@") ? trimmed.lowercased() : trimmed
    }
}

nonisolated extension PasswordlessCrypto {
    /// The approver's side of number matching. The pick is checked against the number derived
    /// here from the new device's key; only the right one wraps the account key to that device.
    /// nil: the wrong number (report it without a key, which closes the request).
    static func approval(requestId: String, devicePublicKey: Data, picked: Int, accountKey: Data, uid: String) throws -> Data? {
        guard picked == matchNumber(requestId: requestId, devicePublicKey: devicePublicKey) else { return nil }
        return try wrapAccountKey(accountKey, uid: uid, requestId: requestId, devicePublicKey: devicePublicKey)
    }

    /// A recovery contact's side: check the number, open your share and wrap it to their new
    /// device. nil: the wrong number.
    static func recoveryApproval(_ help: RecoveryHelpRequest, picked: Int, privateKey: Data, uid: String) throws -> Data? {
        guard picked == matchNumber(requestId: help.id, devicePublicKey: help.devicePublicKey) else { return nil }
        let share = try unwrap(help.wrappedShare, privateKey: privateKey, info: shareInfo(setupId: help.setupId),
                               aad: shareAAD(setupId: help.setupId, contactUid: uid))
        return try wrap(share, to: help.devicePublicKey, info: recoveredInfo(recoveryId: help.id),
                        aad: recoveredAAD(recoveryId: help.id, holder: uid))
    }

    /// The account key from a finished recovery: every contact's share and the server's, each
    /// wrapped to this device. Opening `wrappedPrivateKey` with it is the caller's check.
    static func recoveredAccountKey(_ result: RecoveryPoll, recoveryId: String, devicePrivateKey: Data) throws -> Data {
        guard let escrow = result.escrowShare, let contactShares = result.shares, !contactShares.isEmpty else {
            throw PasswordlessError.recoveryShareMissing
        }
        var shares = try contactShares.map {
            try unwrap($0.wrappedShare, privateKey: devicePrivateKey, info: recoveredInfo(recoveryId: recoveryId),
                       aad: recoveredAAD(recoveryId: recoveryId, holder: $0.uid))
        }
        shares.append(try unwrap(escrow, privateKey: devicePrivateKey, info: recoveredInfo(recoveryId: recoveryId),
                                 aad: recoveredAAD(recoveryId: recoveryId, holder: "server")))
        return combine(shares)
    }

    /// The account key a device approval brought, opened with this device's key.
    static func approvedAccountKey(_ result: DeviceLoginPoll, requestId: String, devicePrivateKey: Data) throws -> (RemoteSession, Data) {
        guard let token = result.token, let account = result.account, let wrapped = result.wrappedAccountKey else {
            throw PasswordlessError.approvalIncomplete
        }
        let ak = try unwrapAccountKey(wrapped, uid: account.uid, requestId: requestId, devicePrivateKey: devicePrivateKey)
        return (RemoteSession(token: token, expiresAt: result.expiresAt, account: account), ak)
    }
}
