import Foundation
import Testing
@testable import Clipboard2

// Approving Origin sign-ins (OriginApprovals): each request is marked seen once and answered once,
// expiry closes the prompt, and the poll rests while a prompt is open.

private actor FakeOriginRequests: OriginRequestsService {
    var queued: [OriginDeviceRequest] = []
    var result: OriginAnswerResult = .approved
    private(set) var nextCalls = 0
    private(set) var seenIDs: [String] = []
    private(set) var answers: [(id: String, approve: Bool, number: Int?)] = []

    init(_ queued: [OriginDeviceRequest] = [], result: OriginAnswerResult = .approved) {
        self.queued = queued
        self.result = result
    }

    func next(wait: Int) async throws -> OriginDeviceRequest? {
        nextCalls += 1
        if queued.isEmpty {
            try await Task.sleep(for: .seconds(3600))
            return nil
        }
        return queued.removeFirst()
    }

    private var goneOnSeen = false

    func seen(_ id: String) async throws {
        seenIDs.append(id)
        if goneOnSeen { throw OriginRequestsError.gone }
    }

    func setGoneOnSeen() { goneOnSeen = true }

    func answer(_ id: String, approve: Bool, number: Int?) async throws -> OriginAnswerResult {
        answers.append((id, approve, number))
        return approve ? result : .denied
    }
}

private func request(_ id: String = "r1", expiresIn: Int = 300) -> OriginDeviceRequest {
    OriginDeviceRequest(id: id, appName: "Raha", deviceName: "Living room TV", byName: true, requesterIP: "203.0.113.4",
                        ageSeconds: 2, choices: [12, 47, 83], expiresIn: expiresIn)
}

/// Sleeps that never end on their own: expiry and the result's auto-close stay out of the way.
private let forever: (Duration) async throws -> Void = { _ in try await Task.sleep(for: .seconds(3600)) }

@MainActor
private func settle(until condition: () async -> Bool) async {
    for _ in 0..<200 where !(await condition()) { try? await Task.sleep(for: .milliseconds(10)) }
}

@MainActor
struct OriginApprovalsTests {
    @Test func decodesTheWireFormat() throws {
        let json = #"{"request":{"id":"abc","app_name":"Raha","device_name":"TV","matched":"network","requester_ip":"1.2.3.4","age_seconds":3,"choices":[11,22,33],"expires_in":290}}"#
        struct Reply: Decodable { var request: OriginDeviceRequest? }
        let decoded = try #require(try JSONDecoder().decode(Reply.self, from: Data(json.utf8)).request)
        #expect(decoded == OriginDeviceRequest(id: "abc", appName: "Raha", deviceName: "TV", byName: false, requesterIP: "1.2.3.4",
                                               ageSeconds: 3, choices: [11, 22, 33], expiresIn: 290))
        #expect(try JSONDecoder().decode(Reply.self, from: Data(#"{"request":null}"#.utf8)).request == nil)
    }

    @Test func markedSeenOnceWhenShownBeforeUnlocking() async {
        let service = FakeOriginRequests()
        let approvals = OriginApprovals(service: service, sleep: forever)
        approvals.authenticate = { _ in true }
        approvals.receive(request())
        await settle { approvals.prompt?.stage == .choosing }
        #expect(approvals.prompt?.stage == .choosing)
        approvals.unlock()
        approvals.receive(request())
        await settle { await service.seenIDs.count == 1 }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(await service.seenIDs == ["r1"])
    }

    @Test func cancelledAuthenticationStaysLocked() async {
        let service = FakeOriginRequests()
        let approvals = OriginApprovals(service: service, sleep: forever)
        approvals.authenticate = { _ in false }
        approvals.receive(request())
        await settle { approvals.prompt?.stage == .locked }
        #expect(approvals.prompt?.stage == .locked)
        approvals.pick(12)
        try? await Task.sleep(for: .milliseconds(50))
        // On screen, so seen (it stays with this app), but nothing approved without the person.
        #expect(await service.seenIDs == ["r1"])
        #expect(await service.answers.isEmpty)
    }

    @Test func answersOnce() async {
        let service = FakeOriginRequests()
        let approvals = OriginApprovals(service: service, sleep: forever)
        approvals.authenticate = { _ in true }
        approvals.receive(request())
        await settle { approvals.prompt?.stage == .choosing }
        approvals.pick(47)
        approvals.pick(12)
        approvals.deny()
        await settle { approvals.prompt?.stage == .done(.approved) }
        approvals.pick(83)
        approvals.deny()
        try? await Task.sleep(for: .milliseconds(50))
        let answers = await service.answers
        #expect(answers.count == 1)
        #expect(answers.first?.approve == true && answers.first?.number == 47)
        #expect(approvals.prompt?.stage == .done(.approved))
    }

    @Test func aWrongNumberIsDenied() async {
        let service = FakeOriginRequests(result: .wrongNumber)
        let approvals = OriginApprovals(service: service, sleep: forever)
        approvals.authenticate = { _ in true }
        approvals.receive(request())
        await settle { approvals.prompt?.stage == .choosing }
        approvals.pick(12)
        await settle { approvals.prompt?.stage == .done(.wrongNumber) }
        #expect(approvals.prompt?.stage == .done(.wrongNumber))
        #expect(OriginApprovalPrompt.message(.wrongNumber, app: "Raha") == "Denied: that was not the number on the other device")
    }

    @Test func denyWorksWithoutUnlocking() async {
        let service = FakeOriginRequests()
        let approvals = OriginApprovals(service: service, sleep: forever)
        approvals.authenticate = { _ in false }
        approvals.receive(request())
        await settle { approvals.prompt?.stage == .locked }
        approvals.deny()
        await settle { approvals.prompt?.stage == .done(.denied) }
        let answers = await service.answers
        #expect(answers.count == 1 && answers.first?.approve == false && answers.first?.number == nil)
    }

    @Test func expiryClosesThePromptAndItNeverShowsAgain() async {
        let service = FakeOriginRequests()
        // Every sleep ends at once: the request has run out as soon as it arrived.
        let approvals = OriginApprovals(service: service, sleep: { _ in await Task.yield() })
        approvals.authenticate = { _ in true }
        approvals.receive(request(expiresIn: 1))
        await settle { approvals.prompt == nil }
        #expect(approvals.prompt == nil)
        approvals.receive(request(expiresIn: 1))
        #expect(approvals.prompt == nil)
        #expect(await service.answers.isEmpty)
    }

    @Test func thePollRestsWhileAPromptIsOpen() async {
        let service = FakeOriginRequests([request("a"), request("b")])
        let approvals = OriginApprovals(sleep: forever)
        approvals.authenticate = { _ in true }
        approvals.use(service)
        await settle { approvals.prompt?.stage == .choosing }
        #expect(approvals.prompt?.id == "a")
        #expect(!approvals.isPolling)
        #expect(await service.nextCalls == 1)
        approvals.deny()
        await settle { approvals.prompt?.stage == .done(.denied) }
        approvals.close()
        await settle { approvals.prompt?.id == "b" }
        #expect(approvals.prompt?.id == "b")
        #expect(await service.nextCalls == 2)
    }

    @Test func pausedWhileAsleepOrOffline() async {
        let approvals = OriginApprovals(service: FakeOriginRequests(), sleep: forever)
        approvals.use(FakeOriginRequests())
        #expect(approvals.isPolling)
        approvals.setAwake(false)
        #expect(!approvals.isPolling)
        approvals.setAwake(true)
        approvals.setOnline(false)
        #expect(!approvals.isPolling)
        approvals.setOnline(true)
        #expect(approvals.isPolling)
        approvals.use(nil)
        #expect(!approvals.isPolling && !approvals.isOn)
    }

    @Test func aRequestAnsweredElsewhereCloses() async {
        let service = FakeOriginRequests()
        await service.setGoneOnSeen()
        let approvals = OriginApprovals(service: service, sleep: forever)
        approvals.authenticate = { _ in false }
        approvals.receive(request())
        await settle { approvals.prompt == nil }
        #expect(approvals.prompt == nil)
        #expect(await service.answers.isEmpty)
    }

    @Test func backoffDoublesUpToFiveMinutes() {
        #expect(OriginApprovals.backoff(1) == .seconds(2))
        #expect(OriginApprovals.backoff(2) == .seconds(4))
        #expect(OriginApprovals.backoff(8) == .seconds(256))
        #expect(OriginApprovals.backoff(9) == .seconds(300))
        #expect(OriginApprovals.backoff(40) == .seconds(300))
    }
}
