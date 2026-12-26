import Foundation
import Testing
@testable import Clipboard2

// How tests get a Mac signed in now that everything goes through Origin (docs/features/origin-identity.md).
// The fake server's Origin access tokens are `origin:<email>`.

@MainActor
extension SyncAccount {
    /// A new account: Origin finds none, so this Mac makes every key.
    func signUp(email: String, username: String, inviteCode: String = "AAAA-BBBB-CCCC-DDDD") async {
        await signInWithOrigin(OriginGrant(accessToken: FakeSyncServer.originToken(email)), window: .day)
        guard originSignup != nil else { return }
        await createOriginAccount(username: username, inviteCode: inviteCode)
    }

    /// Another Mac of the account: Origin says who, `approver` picks the number this Mac shows.
    func signIn(email: String, approvedBy approver: SyncAccount, window: SessionWindow = .day) async throws {
        await signInWithOrigin(OriginGrant(accessToken: FakeSyncServer.originToken(email)), window: window)
        let progress = try #require(deviceLogin)
        await approver.refreshSecurity()
        let request = try #require(approver.deviceRequests.first { $0.id == progress.requestId })
        try await approver.approve(request, picked: progress.number)
        for _ in 0..<400 where !isSignedIn { try? await Task.sleep(for: .milliseconds(25)) }
    }
}

/// A Mac still signed in with a password from before Origin: it holds the account key in its stored
/// session, as an updated app finds it. `linked`: an operator already linked the Origin account.
@MainActor
func legacyMac(_ server: FakeSyncServer, email: String, username: String, linked: Bool = false) async throws -> AccountHarness {
    let ak = SyncCrypto.randomBytes(32)
    let priv = SyncCrypto.newPrivateKey()
    let remote = try await server.legacyAccount(email: email, username: username, accountKey: ak, privateKey: priv, linked: linked)
    let credentials = MemoryCredentials()
    credentials.saved = StoredSyncSession(uid: remote.account.uid, email: email, token: remote.token, accountKey: ak, privateKey: priv,
                                          personalSpaceId: remote.account.personalSpaceId, username: username)
    let mac = try AccountHarness(server, credentials: credentials)
    mac.account.start()
    return mac
}

actor Flag {
    private(set) var isSet = false
    func set() { isSet = true }
}
