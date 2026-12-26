import Foundation
import Testing
@testable import Clipboard2iOS

// The iPhone's passwordless rules (docs/features/passwordless.md): approving with the right number
// only, opening an approval or a recovery with this device's key, and device-session windows.

struct PasswordlessIOSTests {
    let uid = SyncCrypto.newID()
    let accountKey = SyncCrypto.randomBytes(32)
    let identity = SyncCrypto.newPrivateKey()

    func account() throws -> RemoteAccount {
        RemoteAccount(uid: uid, email: "zz@example.com", wrappedAccountKey: nil,
                      publicKey: try SyncCrypto.publicKey(of: identity),
                      wrappedPrivateKey: try SyncCrypto.seal(identity, key: accountKey, aad: SyncCrypto.AAD.privateKey(uid: uid)),
                      personalSpaceId: SyncCrypto.newID(), username: "zz")
    }

    func request(_ deviceKey: Data, id: String = SyncCrypto.newID()) throws -> PasswordlessSignIn.Request {
        let pub = try SyncCrypto.publicKey(of: deviceKey)
        return PasswordlessSignIn.Request(
            ticket: DeviceLoginTicket(requestId: id, secret: "s", expiresAt: Date.now.addingTimeInterval(300).syncMillis),
            deviceKey: deviceKey,
            progress: DeviceLoginProgress(requestId: id, identifier: "zz", number: PasswordlessCrypto.matchNumber(requestId: id, devicePublicKey: pub),
                                          expiresAt: .now.addingTimeInterval(300), window: .hour))
    }

    // MARK: Approving

    @Test func onlyTheRightNumberWrapsTheKey() throws {
        let device = SyncCrypto.newPrivateKey()
        let pub = try SyncCrypto.publicKey(of: device)
        let id = SyncCrypto.newID()
        let right = PasswordlessCrypto.matchNumber(requestId: id, devicePublicKey: pub)
        let wrong = right == 99 ? 98 : right + 1
        #expect(try PasswordlessCrypto.approval(requestId: id, devicePublicKey: pub, picked: wrong, accountKey: accountKey, uid: uid) == nil)
        let wrapped = try #require(try PasswordlessCrypto.approval(requestId: id, devicePublicKey: pub, picked: right,
                                                                   accountKey: accountKey, uid: uid))
        #expect(try PasswordlessCrypto.unwrapAccountKey(wrapped, uid: uid, requestId: id, devicePrivateKey: device) == accountKey)
    }

    @Test func anApprovalOpensIntoADeviceSession() throws {
        let device = SyncCrypto.newPrivateKey()
        let request = try request(device)
        let wrapped = try PasswordlessCrypto.wrapAccountKey(accountKey, uid: uid, requestId: request.ticket.requestId,
                                                            devicePublicKey: try SyncCrypto.publicKey(of: device))
        let ends = Date.now.addingTimeInterval(3600)
        let poll = DeviceLoginPoll(status: "approved", token: "tok", expiresAt: ends.syncMillis, account: try account(),
                                   wrappedAccountKey: wrapped)
        guard case .approved(let session) = try PasswordlessSignIn.answer(poll, request: request) else {
            Issue.record("not approved")
            return
        }
        #expect(session.accountKey == accountKey)
        #expect(session.privateKey == identity)
        #expect(session.deviceKey == device)
        #expect(session.isDeviceSession)
        #expect(abs(try #require(session.expiresAt).timeIntervalSince(ends)) < 0.01)
    }

    @Test func anApprovalForAnotherDeviceDoesNotOpen() throws {
        let request = try request(SyncCrypto.newPrivateKey())
        let wrapped = try PasswordlessCrypto.wrapAccountKey(accountKey, uid: uid, requestId: request.ticket.requestId,
                                                            devicePublicKey: try SyncCrypto.publicKey(of: SyncCrypto.newPrivateKey()))
        let poll = DeviceLoginPoll(status: "approved", token: "tok", expiresAt: nil, account: try account(), wrappedAccountKey: wrapped)
        #expect(throws: (any Error).self) { try PasswordlessSignIn.answer(poll, request: request) }
        let incomplete = DeviceLoginPoll(status: "approved", token: nil, expiresAt: nil, account: nil, wrappedAccountKey: nil)
        #expect(throws: PasswordlessError.approvalIncomplete) { try PasswordlessSignIn.answer(incomplete, request: request) }
    }

    @Test func closedRequestsSayWhy() throws {
        let request = try request(SyncCrypto.newPrivateKey())
        func answer(_ status: String) throws -> PasswordlessSignIn.Answer {
            try PasswordlessSignIn.answer(DeviceLoginPoll(status: status), request: request)
        }
        #expect(try answer("pending") == .waiting)
        #expect(try answer("mismatch") == .closed(.mismatch))
        #expect(try answer("denied") == .closed(.denied))
        #expect(try answer("expired") == .closed(.expired))
        #expect(try answer("cancelled") == .closed(.cancelled))
        guard case .closed(.failed) = try answer("completed") else {
            Issue.record("an unknown status is a failure")
            return
        }
    }

    // MARK: Recovery

    /// One contact and the server: their shares, re-wrapped to the new device, add up to the key.
    @Test func aRecoveryPutsTheKeyBackTogether() throws {
        let device = SyncCrypto.newPrivateKey()
        let devicePub = try SyncCrypto.publicKey(of: device)
        let recoveryId = SyncCrypto.newID(), setupId = SyncCrypto.newID()
        let contactUid = SyncCrypto.newID(), contactKey = SyncCrypto.newPrivateKey()
        let shares = PasswordlessCrypto.split(accountKey, into: 2)
        // Set up: the contact's share wrapped to the contact.
        let toContact = try PasswordlessCrypto.wrap(shares[0], to: try SyncCrypto.publicKey(of: contactKey),
                                                    info: PasswordlessCrypto.shareInfo(setupId: setupId),
                                                    aad: PasswordlessCrypto.shareAAD(setupId: setupId, contactUid: contactUid))
        let help = RecoveryHelpRequest(id: recoveryId, uid: uid, name: "zz", setupId: setupId, devicePublicKey: devicePub,
                                       wrappedShare: toContact, createdAt: 0, releaseAt: 0, expiresAt: 0)
        let right = PasswordlessCrypto.matchNumber(requestId: recoveryId, devicePublicKey: devicePub)
        #expect(try PasswordlessCrypto.recoveryApproval(help, picked: right == 99 ? 98 : right + 1, privateKey: contactKey, uid: contactUid) == nil)
        let fromContact = try #require(try PasswordlessCrypto.recoveryApproval(help, picked: right, privateKey: contactKey, uid: contactUid))
        let fromServer = try PasswordlessCrypto.wrap(shares[1], to: devicePub, info: PasswordlessCrypto.recoveredInfo(recoveryId: recoveryId),
                                                     aad: PasswordlessCrypto.recoveredAAD(recoveryId: recoveryId, holder: "server"))
        let pending = PendingRecovery(recoveryId: recoveryId, secret: "s", devicePrivateKey: device, identifier: "zz",
                                      releaseAt: .now, expiresAt: .now.addingTimeInterval(600), windowMs: 3_600_000)
        let ready = RecoveryPoll(status: "ready", token: "tok", expiresAt: Date.now.addingTimeInterval(3600).syncMillis,
                                 account: try account(), method: "contacts", setupId: setupId,
                                 shares: [.init(uid: contactUid, wrappedShare: fromContact)], escrowShare: fromServer)
        guard case .ready(let session) = try PasswordlessSignIn.answer(ready, pending: pending) else {
            Issue.record("not ready")
            return
        }
        #expect(session.accountKey == accountKey)
        #expect(session.privateKey == identity)
        #expect(session.isDeviceSession)
        #expect(PasswordlessSignIn.progress(of: pending).number == right)

        // A missing share can't recover, and a wrong one fails when the identity key is opened.
        var missing = ready
        missing.escrowShare = nil
        #expect(throws: PasswordlessError.recoveryShareMissing) { try PasswordlessSignIn.answer(missing, pending: pending) }
        var wrong = ready
        wrong.escrowShare = try PasswordlessCrypto.wrap(SyncCrypto.randomBytes(32), to: devicePub,
                                                        info: PasswordlessCrypto.recoveredInfo(recoveryId: recoveryId),
                                                        aad: PasswordlessCrypto.recoveredAAD(recoveryId: recoveryId, holder: "server"))
        #expect(throws: (any Error).self) { try PasswordlessSignIn.answer(wrong, pending: pending) }
    }

    @Test func aWaitingRecoveryCountsApprovals() throws {
        let pending = PendingRecovery(recoveryId: "r", secret: "s", devicePrivateKey: SyncCrypto.newPrivateKey(), identifier: "zz",
                                      releaseAt: .now, expiresAt: .now, windowMs: nil)
        let release = Date(syncMillis: 2_000_000_000_000)
        #expect(try PasswordlessSignIn.answer(RecoveryPoll(status: "waiting", releaseAt: release.syncMillis, approvals: 1, needed: 2),
                                              pending: pending) == .waiting(approvals: 1, needed: 2, releaseAt: release))
        #expect(try PasswordlessSignIn.answer(RecoveryPoll(status: "cancelled"), pending: pending) == .closed(.cancelled))
    }

    // MARK: Windows

    @Test func onlyDeviceSessionsEnd() throws {
        let remote = RemoteSession(token: "t", expiresAt: Date(syncMillis: 1_000_000).syncMillis, account: try account())
        let password = try MobileSession.make(remote, accountKey: accountKey)
        #expect(!password.isDeviceSession)
        #expect(password.expiresAt == nil)
        #expect(!password.isOver(at: .now))
        let device = try MobileSession.make(remote, accountKey: accountKey, deviceKey: SyncCrypto.newPrivateKey())
        #expect(device.isOver(at: .now))
        #expect(!device.isOver(at: Date(syncMillis: 999_999)))
        let forever = try MobileSession.make(RemoteSession(token: "t", expiresAt: nil, account: try account()),
                                             accountKey: accountKey, deviceKey: SyncCrypto.newPrivateKey())
        #expect(!forever.isOver(at: .distantFuture))
    }

    @Test func aWrongAccountKeyDoesNotSignIn() throws {
        let remote = RemoteSession(token: "t", expiresAt: nil, account: try account())
        #expect(throws: (any Error).self) { try MobileSession.make(remote, accountKey: SyncCrypto.randomBytes(32)) }
    }

    @Test func platforms() {
        #expect(PasswordlessText.platform("ios") == "iPhone or iPad")
    }

    /// Sign in with Origin on an iPhone that kept its keys: the session token comes sealed to the
    /// account's identity key, which only a device holding the account key can open.
    @Test func aKeptSessionOpensTheSealedToken() throws {
        let remoteAccount = try account()
        let priv = identity
        let sessionId = SyncCrypto.newID()
        let sealed = try PasswordlessCrypto.wrap(Data("the-token".utf8), to: remoteAccount.publicKey,
                                                 info: PasswordlessCrypto.originSessionInfo(sessionId: sessionId),
                                                 aad: PasswordlessCrypto.originSessionAAD(uid: remoteAccount.uid, sessionId: sessionId))
        let reply = OriginSignInReply(status: "signed_in", sessionId: sessionId, sealedToken: sealed, account: remoteAccount)
        guard case .signedIn(let remote) = try OriginSignInOutcome.from(reply, identityPrivateKey: priv) else {
            Issue.record("not signed in")
            return
        }
        #expect(remote.token == "the-token")
        // Another key (a device key alone) can't open it; and pending/no_account need no key.
        #expect(throws: (any Error).self) { try OriginSignInOutcome.from(reply, identityPrivateKey: SyncCrypto.newPrivateKey()) }
        #expect(throws: (any Error).self) { try OriginSignInOutcome.from(reply, identityPrivateKey: nil) }
        let none = OriginSignInReply(status: "no_account", username: "roham")
        #expect(try OriginSignInOutcome.from(none, identityPrivateKey: nil) == .noAccount(username: "roham"))
    }
}
