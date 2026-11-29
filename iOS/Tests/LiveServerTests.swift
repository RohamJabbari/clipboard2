import Foundation
import Testing
@testable import Clipboard2iOS

// The iPhone's side of the passwordless flows against a real server, with throwaway accounts.
// Off unless C2_LIVE_CONFIG names the same JSON file as the Mac suite
// (Clipboard2Tests/LiveServerTests.swift), passed as TEST_RUNNER_C2_LIVE_CONFIG. Phases run one at
// a time with -only-testing; the cross-platform ones run together with the Mac's.

nonisolated struct LiveConfig: Decodable, Sendable {
    struct Account: Decodable, Sendable {
        var email: String
        var username: String
        var password: String
    }
    var base: URL
    var accounts: [String: Account]

    static let current: LiveConfig? = {
        guard let path = ProcessInfo.processInfo.environment["C2_LIVE_CONFIG"],
              let data = FileManager.default.contents(atPath: path) else { return nil }
        return try? JSONDecoder().decode(LiveConfig.self, from: data)
    }()

    static var isOn: Bool { current != nil }
}

@MainActor
@Suite(.serialized, .enabled(if: LiveConfig.isOn))
struct LiveServerTests {
    let config = LiveConfig.current!

    func api(_ token: String = "") -> any SyncService {
        SyncAPI(base: config.base, transport: URLSessionTransport(), token: { token })
    }

    func account(_ key: String) throws -> LiveConfig.Account { try #require(config.accounts[key]) }

    /// An iPhone signed in with the password, and what it's asked to approve.
    func phone(_ key: String) async throws -> (session: MobileSession, security: SecurityCenter) {
        let account = try account(key)
        let session = try await PasswordSignIn(api: api()).signIn(email: account.email, password: account.password,
                                                                  deviceName: "zz test iPhone")
        let security = SecurityCenter()
        let api = api(session.token)
        security.context = { (api, session) }
        return (session, security)
    }

    var newPhone: PasswordlessSignIn { PasswordlessSignIn(api: api(), deviceName: "zz new iPhone") }

    /// Polls a request until it's answered.
    func answer(_ request: PasswordlessSignIn.Request, seconds: Double) async throws -> PasswordlessSignIn.Answer {
        let end = Date.now.addingTimeInterval(seconds)
        while Date.now < end {
            let answer = try await newPhone.poll(request)
            if answer != .waiting { return answer }
            try await Task.sleep(for: .seconds(2))
        }
        return .waiting
    }

    func signOut(_ session: MobileSession) async { try? await api(session.token).logout() }

    // MARK: Phase 2: iPhone approves iPhone, and vouching is accepted on the iPhone

    @Test func phase2IPhoneApprovesIPhone() async throws {
        let (session, security) = try await phone("c")

        // A wrong pick closes the request; the new iPhone is told.
        let first = try await newPhone.requestAccess(identifier: try account("c").username, window: .hour, acknowledgement: "")
        await security.refresh()
        let request = try #require(security.deviceRequests.first { $0.id == first.ticket.requestId })
        #expect(request.platform == "ios")
        let wrong = first.progress.number == 99 ? 98 : first.progress.number + 1
        await #expect(throws: PasswordlessError.numberMismatch) { try await security.approve(request, picked: wrong) }
        #expect(try await answer(first, seconds: 10) == .closed(.mismatch))

        // The right one: in, with the same account key, a device session that ends in an hour.
        let second = try await newPhone.requestAccess(identifier: try account("c").email, window: .hour, acknowledgement: "")
        await security.refresh()
        let next = try #require(security.deviceRequests.first { $0.id == second.ticket.requestId })
        try await security.approve(next, picked: second.progress.number)
        guard case .approved(let approved) = try await answer(second, seconds: 20) else {
            Issue.record("not approved")
            return
        }
        #expect(approved.accountKey == session.accountKey)
        #expect(approved.privateKey == session.privateKey)
        #expect(approved.isDeviceSession)
        let left = try #require(approved.expiresAt).timeIntervalSinceNow
        #expect(left > 3000 && left <= 3660)   // the server's clock may be a little ahead
        // The new session works.
        let spaces = try await api(approved.token).spaces()
        #expect(spaces.contains { $0.id == approved.personalSpaceId })
        await signOut(approved)
        await signOut(session)
    }

    @Test func phase2VouchingAccepted() async throws {
        let (session, security) = try await phone("b")
        await security.refresh()
        let invitation = try #require(security.invitations.first { !$0.accepted })
        #expect(invitation.name.hasPrefix("zz-test-c"))
        try await security.accept(invitation)
        #expect(security.vouchingFor.map(\.setupId) == [invitation.setupId])
        await signOut(session)
    }

    // MARK: Phase 3: across platforms (run with the Mac's phase3 at the same time)

    @Test func phase3CrossPlatform() async throws {
        let (session, security) = try await phone("b")
        let request = try await newPhone.requestAccess(identifier: try account("b").username, window: .hour, acknowledgement: "")
        var macApproved = false
        var answer = PasswordlessSignIn.Answer.waiting
        let end = Date.now.addingTimeInterval(180)
        while (!macApproved || answer == .waiting) && Date.now < end {
            await security.refresh()
            for mac in security.deviceRequests where mac.platform == "macos" {
                try await security.approve(mac, picked: PasswordlessCrypto.matchNumber(requestId: mac.id, devicePublicKey: mac.devicePublicKey))
                macApproved = true
            }
            if answer == .waiting { answer = try await newPhone.poll(request) }
            try await Task.sleep(for: .seconds(5))   // a refresh is several requests: stay under 120/min
        }
        #expect(macApproved, "the iPhone approved the Mac")
        guard case .approved(let approved) = answer else {
            Issue.record("the Mac didn't approve the iPhone: \(answer)")
            return
        }
        #expect(approved.accountKey == session.accountKey)
        await signOut(approved)
        await signOut(session)
    }

    // MARK: Phase 4: recovery started on the iPhone, vouched for on another iPhone (production)

    /// c recovers on a new iPhone, b approves on the iPhone, c's own iPhone sees it; the Mac's
    /// phase4 (run at the same time) cancels it, which this iPhone is told.
    @Test func phase4RecoveryVouchedAndCancelled() async throws {
        let (vouching, contact) = try await phone("b")
        let (owner, ownerSecurity) = try await phone("c")
        let pending = try await newPhone.startRecovery(identifier: try account("c").username, window: .hour, acknowledgement: "")
        #expect(pending.releaseAt > Date.now.addingTimeInterval(60))

        // Wrong-number protection is covered for devices; here the right number.
        await contact.refresh()
        let help = try #require(contact.helpRequests.first { $0.id == pending.recoveryId })
        try await contact.approve(help, picked: PasswordlessSignIn.progress(of: pending).number)
        #expect(try await newPhone.poll(pending) == .waiting(approvals: 1, needed: 1, releaseAt: pending.releaseAt))

        await ownerSecurity.refresh()
        #expect(ownerSecurity.accountRecoveries.contains { $0.id == pending.recoveryId }, "c's iPhone is told")

        // The Mac cancels it.
        let end = Date.now.addingTimeInterval(180)
        var answer = try await newPhone.poll(pending)
        while case .waiting = answer, Date.now < end {
            try await Task.sleep(for: .seconds(3))
            answer = try await newPhone.poll(pending)
        }
        #expect(answer == .closed(.cancelled))
        await signOut(vouching)
        await signOut(owner)
    }

    // MARK: Phase 5: full recovery (a server with RECOVERY_WAIT_HOURS=0)

    /// c recovers on this iPhone; b vouches on the Mac (its phase5a, at the same time).
    @Test func phase5aIPhoneRecovers() async throws {
        let (owner, _) = try await phone("c")
        await signOut(owner)
        let pending = try await newPhone.startRecovery(identifier: try account("c").email, window: .hour, acknowledgement: "")
        let end = Date.now.addingTimeInterval(240)
        var answer = try await newPhone.poll(pending)
        while case .waiting = answer, Date.now < end {
            try await Task.sleep(for: .seconds(2))
            answer = try await newPhone.poll(pending)
        }
        guard case .ready(let recovered) = answer else {
            Issue.record("not recovered: \(answer)")
            return
        }
        #expect(recovered.accountKey == owner.accountKey)
        #expect(recovered.privateKey == owner.privateKey)
        #expect(recovered.isDeviceSession)
        await signOut(recovered)
    }

    /// b vouches on this iPhone for c, who recovers on the Mac (its phase5b).
    @Test func phase5bIPhoneVouches() async throws {
        let (session, security) = try await phone("b")
        // The newest recovery from the other platform (the server lists newest first); older
        // ones of earlier runs may still be waiting.
        let end = Date.now.addingTimeInterval(180)
        var done = false
        while !done && Date.now < end {
            await security.refresh()
            if let help = security.helpRequests.first(where: { $0.platform == "macos" }) {
                try await security.approve(help, picked: PasswordlessCrypto.matchNumber(requestId: help.id, devicePublicKey: help.devicePublicKey))
                done = true
            }
            try await Task.sleep(for: .seconds(5))
        }
        #expect(done, "the iPhone approved the contact's recovery")
        await signOut(session)
    }
}
