import Foundation
import Testing
@testable import Clipboard2

// The passwordless flows against a real server, with throwaway accounts (docs/features/passwordless.md
// → Testing against a server). Off unless C2_LIVE_CONFIG names a JSON file:
//   {"base": "https://…/clipboard2", "codes": ["<sign-up code>", …],
//    "accounts": {"a": {"email", "username", "password"}, "b": …, "c": …}}
// Run one phase at a time with -only-testing; the iOS suite (iOS/Tests/LiveServerTests.swift)
// runs the other side of the cross-platform phases at the same time.

nonisolated struct LiveConfig: Decodable, Sendable {
    struct Account: Decodable, Sendable {
        var email: String
        var username: String
        var password: String
    }
    var base: URL
    var codes: [String]
    var accounts: [String: Account]

    static let current: LiveConfig? = {
        guard let path = ProcessInfo.processInfo.environment["C2_LIVE_CONFIG"],
              let data = FileManager.default.contents(atPath: path) else { return nil }
        return try? JSONDecoder().decode(LiveConfig.self, from: data)
    }()

    static var isOn: Bool { current != nil }

    func account(_ key: String) throws -> Account { try #require(accounts[key]) }
}

@MainActor
@Suite(.serialized, .enabled(if: LiveConfig.isOn))
struct LiveServerTests {
    let config = LiveConfig.current!

    func mac() throws -> AccountHarness {
        let base = config.base
        return try AccountHarness { token in SyncAPI(base: base, transport: URLSessionTransport(), token: token) }
    }

    func signedIn(_ key: String) async throws -> AccountHarness {
        let account = try config.account(key)
        let mac = try mac()
        await mac.account.signIn(email: account.email, password: account.password)
        #expect(mac.account.isSignedIn, "\(mac.account.errorMessage ?? "")")
        try #require(mac.account.isSignedIn)
        return mac
    }

    private func waitUntil(seconds: Double, _ condition: () -> Bool) async {
        let end = Date.now.addingTimeInterval(seconds)
        while !condition() && Date.now < end { try? await Task.sleep(for: .milliseconds(500)) }
    }

    /// Approves this account's pending requests from `platform` until `count` were approved.
    private func approve(on mac: AccountHarness, platform: String, count: Int, seconds: Double) async throws -> Int {
        var approved = 0
        let end = Date.now.addingTimeInterval(seconds)
        while approved < count && Date.now < end {
            await mac.account.refreshSecurity()
            for request in mac.account.deviceRequests where request.platform == platform {
                let number = PasswordlessCrypto.matchNumber(requestId: request.id, devicePublicKey: request.devicePublicKey)
                try await mac.account.approve(request, picked: number)
                approved += 1
            }
            try? await Task.sleep(for: .seconds(5))   // a refresh is several requests: stay under 120/min
        }
        return approved
    }

    // MARK: Phase 0: accounts, a contact, recovery

    @Test func phase0CreateAccounts() async throws {
        for (index, key) in ["a", "b", "c"].enumerated() {
            let account = try config.account(key)
            let mac = try mac()
            await mac.account.signUp(email: account.email, password: account.password, username: account.username,
                                     inviteCode: config.codes[index])
            #expect(mac.account.isSignedIn, "\(key): \(mac.account.errorMessage ?? "")")
            mac.account.signOut()
        }
    }

    /// c asks b to be a contact, b accepts on the Mac, c makes b its recovery contact. b accepts
    /// the invitation on the iPhone (phase 2).
    @Test func phase0ContactAndRecoverySetup() async throws {
        let c = try await signedIn("c"), b = try await signedIn("b")
        try await c.account.requestContact(username: try config.account("b").username)
        await b.account.refreshContacts()
        let request = try #require(b.account.contactRequests.incoming.first)
        try await b.account.accept(request)
        await c.settle()
        await waitUntil(seconds: 20) { !c.account.contacts.isEmpty }
        let contact = try #require(c.account.contacts.first)
        try await c.account.setUpRecovery(with: [contact])
        #expect(c.account.recoverySetup?.status == "pending")
        c.account.signOut()
        b.account.signOut()
    }

    // MARK: Phase 1: Mac approves Mac

    @Test func phase1MacApprovesMac() async throws {
        let mac1 = try await signedIn("a")
        mac1.store.ingest(.text("zz live test item"))
        await mac1.settle()
        let mac2 = try mac()

        // A wrong pick closes the request; the new Mac is told.
        await mac2.account.startDeviceLogin(identifier: try config.account("a").username, window: .hour)
        let first = try #require(mac2.account.deviceLogin, "\(mac2.account.errorMessage ?? "")")
        await mac1.account.refreshSecurity()
        let request = try #require(mac1.account.deviceRequests.first { $0.id == first.requestId })
        let wrong = first.number == 99 ? 98 : first.number + 1
        await #expect(throws: PasswordlessError.numberMismatch) { try await mac1.account.approve(request, picked: wrong) }
        await waitUntil(seconds: 15) { mac2.account.deviceLogin?.status != .waiting }
        #expect(mac2.account.deviceLogin?.status == .mismatch)
        mac2.account.dismissDeviceLogin()

        // The right one lets it in with the same account key and a one-hour window.
        await mac2.account.startDeviceLogin(identifier: try config.account("a").email, window: .hour)
        let second = try #require(mac2.account.deviceLogin)
        await mac1.account.refreshSecurity()
        let next = try #require(mac1.account.deviceRequests.first { $0.id == second.requestId })
        try await mac1.account.approve(next, picked: second.number)
        await waitUntil(seconds: 20) { mac2.account.isSignedIn }
        #expect(mac2.account.isSignedIn)
        #expect(mac2.credentials.saved?.accountKey == mac1.credentials.saved?.accountKey)
        #expect(mac2.credentials.saved?.isDeviceSession == true)
        await mac2.settle()
        #expect(mac2.store.allItems().map(\.text).contains("zz live test item"))
        mac2.account.signOut()
        mac1.account.signOut()
    }

    // MARK: Phase 3: across platforms (run with the iOS phase3 at the same time)

    /// This Mac approves the iPhone's request, and asks the iPhone to let a second Mac in.
    @Test func phase3CrossPlatform() async throws {
        let mac1 = try await signedIn("b")
        let mac2 = try mac()
        await mac2.account.startDeviceLogin(identifier: try config.account("b").username, window: .hour)
        try #require(mac2.account.deviceLogin != nil, "\(mac2.account.errorMessage ?? "")")
        let approved = try await approve(on: mac1, platform: "ios", count: 1, seconds: 180)
        #expect(approved == 1, "the Mac approved the iPhone")
        await waitUntil(seconds: 180) { mac2.account.isSignedIn }
        #expect(mac2.account.isSignedIn, "the iPhone approved the Mac")
        #expect(mac2.credentials.saved?.accountKey == mac1.credentials.saved?.accountKey)
        mac2.account.signOut()
        mac1.account.signOut()
    }

    // MARK: Phase 4: a recovery is seen and stopped by the owner's Mac (production: 72 h wait)

    @Test func phase4OwnerSeesAndCancelsRecovery() async throws {
        let c = try await signedIn("c")
        let end = Date.now.addingTimeInterval(180)
        // Waits until the contact (on the iPhone) approved it, then stops it.
        while !c.account.accountRecoveries.contains(where: { $0.approvals > 0 && $0.approvals == $0.needed }) && Date.now < end {
            await c.account.refreshSecurity()
            try? await Task.sleep(for: .seconds(3))
        }
        let recovery = try #require(c.account.accountRecoveries.first)
        #expect(recovery.approvals == recovery.needed, "the contact approved it on the iPhone")
        try await c.account.cancel(recovery)
        c.account.signOut()
    }

    // MARK: Phase 5: full recovery (a server with RECOVERY_WAIT_HOURS=0)

    /// b vouches on this Mac for c, who recovers on the iPhone (run with the iOS phase5a).
    @Test func phase5aMacVouches() async throws {
        let b = try await signedIn("b")
        // The newest recovery from the other platform (the server lists newest first); older
        // ones of earlier runs may still be waiting.
        let end = Date.now.addingTimeInterval(180)
        var done = false
        while !done && Date.now < end {
            await b.account.refreshSecurity()
            if let help = b.account.recoveryHelpRequests.first(where: { $0.platform == "ios" }) {
                let number = PasswordlessCrypto.matchNumber(requestId: help.id, devicePublicKey: help.devicePublicKey)
                try await b.account.approve(help, picked: number)
                done = true
            }
            try? await Task.sleep(for: .seconds(5))
        }
        #expect(done, "the Mac approved the contact's recovery")
        b.account.signOut()
    }

    /// c recovers on this Mac; b vouches on the iPhone (run with the iOS phase5b).
    @Test func phase5bMacRecovers() async throws {
        let original = try await signedIn("c")
        let ak = original.credentials.saved?.accountKey
        original.account.signOut()
        let mac = try mac()
        await mac.account.startRecovery(identifier: try config.account("c").username, window: .hour)
        try #require(mac.account.recovery != nil, "\(mac.account.errorMessage ?? "")")
        await waitUntil(seconds: 240) { mac.account.isSignedIn || mac.account.recovery?.status != .waiting }
        #expect(mac.account.isSignedIn, "\(String(describing: mac.account.recovery?.status))")
        #expect(mac.credentials.saved?.accountKey == ak)
        mac.account.signOut()
    }

    // MARK: Cleanup

    @Test func phase9DeleteAccounts() async throws {
        for key in ["a", "b", "c"] {
            let account = try config.account(key)
            let mac = try mac()
            await mac.account.signIn(email: account.email, password: account.password)
            guard mac.account.isSignedIn else {
                Issue.record("\(key) didn't sign in: \(mac.account.errorMessage ?? "")")
                continue
            }
            let deleted = await mac.account.deleteAccount(password: account.password)
            #expect(deleted, "\(key): \(mac.account.errorMessage ?? "")")
        }
    }
}
