import Foundation
import LocalAuthentication
import Network
import Observation
import OriginIdentity

// Approving Origin sign-ins from Clipboard2 (docs/features/origin-identity.md → Approving Origin
// sign-ins), on the Mac and the iPhone. Clipboard2 keeps the person's Origin sign-in in the
// Keychain and holds one long poll to Origin Identity; a device that asks to sign in to any Origin
// app shows up here, and the person picks the number that device shows, after Touch ID / Face ID.

/// A sign-in on another device that waits for this person's answer.
nonisolated struct OriginDeviceRequest: Decodable, Equatable, Sendable, Identifiable {
    var id: String
    /// The app it signs in to ("Origin account" for the account itself).
    var appName: String?
    /// What the device calls itself. Unverified: anyone can claim any name.
    var deviceName: String?
    /// The requester typed this person's username or email (else it named nobody and shares this
    /// device's network address).
    var byName: Bool
    var requesterIP: String?
    var ageSeconds: Int
    /// Three numbers, one of them shown on the requesting device.
    var choices: [Int]
    var expiresIn: Int

    var app: String { appName ?? "Origin" }
    /// The requester's own claim, so always quoted.
    var device: String { deviceName.map { "“\($0)”" } ?? "A device" }

    private enum CodingKeys: String, CodingKey {
        case id, matched, choices
        case appName = "app_name", deviceName = "device_name", requesterIP = "requester_ip"
        case ageSeconds = "age_seconds", expiresIn = "expires_in"
    }

    init(id: String, appName: String?, deviceName: String?, byName: Bool, requesterIP: String?, ageSeconds: Int,
         choices: [Int], expiresIn: Int) {
        (self.id, self.appName, self.deviceName, self.byName) = (id, appName, deviceName, byName)
        (self.requesterIP, self.ageSeconds, self.choices, self.expiresIn) = (requesterIP, ageSeconds, choices, expiresIn)
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        appName = try c.decodeIfPresent(String.self, forKey: .appName)
        deviceName = try c.decodeIfPresent(String.self, forKey: .deviceName)
        // `name` or `network`; a plain flag is read the same way.
        byName = (try? c.decode(String.self, forKey: .matched)) == "name" || (try? c.decode(Bool.self, forKey: .matched)) == true
        requesterIP = try c.decodeIfPresent(String.self, forKey: .requesterIP)
        ageSeconds = try c.decodeIfPresent(Int.self, forKey: .ageSeconds) ?? 0
        choices = try c.decode([Int].self, forKey: .choices)
        expiresIn = try c.decode(Int.self, forKey: .expiresIn)
    }
}

/// Origin's answer to an approval.
nonisolated enum OriginAnswerResult: String, Decodable, Sendable {
    case approved, denied
    case wrongNumber = "wrong_number"
}

nonisolated enum OriginRequestsError: Error, Equatable {
    /// The kept Origin sign-in ended (revoked, expired, password changed).
    case signedOut
    /// 403: this sign-in may not approve (read-only, or not an approver app): stop asking.
    case forbidden
    /// 404: answered elsewhere, expired, or routed to another app.
    case gone
    case status(Int)
}

/// Origin Identity's device request API, with the person's Origin access token.
nonisolated protocol OriginRequestsService: Sendable {
    /// Waits up to `wait` seconds for a request; nil when none came.
    func next(wait: Int) async throws -> OriginDeviceRequest?
    func seen(_ id: String) async throws
    func answer(_ id: String, approve: Bool, number: Int?) async throws -> OriginAnswerResult
}

nonisolated struct OriginRequestsAPI: OriginRequestsService {
    let identity: OriginIdentity

    private var base: URL { identity.config.baseURL.appendingPathComponent("api/device/requests") }

    func next(wait: Int) async throws -> OriginDeviceRequest? {
        var components = URLComponents(url: base.appendingPathComponent("next"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "wait", value: String(wait))]
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = TimeInterval(wait + 20)
        return try JSONDecoder().decode(NextReply.self, from: try await send(request)).request
    }

    func seen(_ id: String) async throws {
        _ = try await send(post(id, "seen", body: nil))
    }

    func answer(_ id: String, approve: Bool, number: Int?) async throws -> OriginAnswerResult {
        let body = try JSONEncoder().encode(AnswerBody(approve: approve, number: number ?? 0))
        return try JSONDecoder().decode(AnswerReply.self, from: try await send(post(id, "answer", body: body))).outcome
    }

    private func post(_ id: String, _ action: String, body: Data?) -> URLRequest {
        var request = URLRequest(url: base.appendingPathComponent(id).appendingPathComponent(action))
        request.httpMethod = "POST"
        request.httpBody = body
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        return request
    }

    /// The identity package adds the token and refreshes it once on a 401.
    private func send(_ request: URLRequest) async throws -> Data {
        let (data, response): (Data, HTTPURLResponse)
        do {
            (data, response) = try await identity.data(for: request)
        } catch OriginIdentityError.signedOut {
            throw OriginRequestsError.signedOut
        }
        switch response.statusCode {
        case 200..<300: return data
        case 401: throw OriginRequestsError.signedOut
        case 403: throw OriginRequestsError.forbidden
        case 404: throw OriginRequestsError.gone
        default: throw OriginRequestsError.status(response.statusCode)
        }
    }
}

nonisolated private struct NextReply: Decodable { var request: OriginDeviceRequest? }
nonisolated private struct AnswerBody: Encodable { var approve: Bool; var number: Int }
nonisolated private struct AnswerReply: Decodable { var outcome: OriginAnswerResult }

/// The request being answered, from its arrival until the prompt closes.
struct OriginApprovalPrompt: Equatable, Identifiable {
    enum Stage: Equatable {
        /// On screen (Origin was told it was seen), waiting for Touch ID / Face ID / the passcode;
        /// the numbers aren't shown yet.
        case locked, unlocking
        /// The numbers are shown.
        case choosing
        case answering
        case done(Outcome)
    }

    enum Outcome: Equatable {
        case approved, denied, wrongNumber
        /// Answered elsewhere, expired or moved to another app before this answer.
        case gone
        case failed(String)
    }

    var request: OriginDeviceRequest
    var stage: Stage
    var id: String { request.id }

    var title: String { "\(request.device) wants to sign in to \(request.app)" }

    /// Below the title: where it comes from.
    var detail: String {
        let found = request.byName ? "Asked for your account by name" : "From a device on your network"
        return [found, request.requesterIP].compactMap(\.self).joined(separator: " · ")
    }

    var isOpen: Bool {
        if case .done = stage { return false }
        return true
    }

    static func message(_ outcome: Outcome, app: String) -> String {
        switch outcome {
        case .approved: "Approved. The other device is now signed in to \(app)."
        case .denied: "Denied."
        case .wrongNumber: "Denied: that was not the number on the other device"
        case .gone: "This request was already answered or ran out."
        case .failed(let reason): "Couldn't send your answer: \(reason)"
        }
    }
}

/// Holds the long poll and the prompt. One request at a time: the poll rests while a prompt is
/// open, so the same request never shows twice, and each is marked seen and answered at most once.
@Observable
final class OriginApprovals {
    private(set) var prompt: OriginApprovalPrompt?
    /// An Origin sign-in is kept on this device (approvals are on).
    private(set) var isOn = false

    @ObservationIgnored var authenticate: (String) async -> Bool = { _ in false }
    /// A request arrived (the Mac posts a notification that opens the prompt).
    @ObservationIgnored var onArrival: (OriginDeviceRequest) -> Void = { _ in }
    @ObservationIgnored var onPromptChange: () -> Void = {}
    @ObservationIgnored private let sleep: (Duration) async throws -> Void
    @ObservationIgnored private var service: (any OriginRequestsService)?
    /// Every request shown here: never prompted for again.
    @ObservationIgnored private var handled: Set<String> = []
    @ObservationIgnored private var seenSent: Set<String> = []
    @ObservationIgnored private var poll: Task<Void, Never>?
    @ObservationIgnored private var unlocking: Task<Void, Never>?
    @ObservationIgnored private var expiry: Task<Void, Never>?
    @ObservationIgnored private var closing: Task<Void, Never>?
    /// The app is in front (iOS) or the Mac is awake.
    @ObservationIgnored private var awake = true
    @ObservationIgnored private var online = true

    static let wait = 25
    /// How long an answered prompt stays before it closes by itself.
    static let resultShown = Duration.seconds(6)

    init(service: (any OriginRequestsService)? = nil, sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.service = service
        self.sleep = sleep
        isOn = service != nil
    }

    // MARK: Conditions

    func use(_ service: (any OriginRequestsService)?) {
        self.service = service
        isOn = service != nil
        if service == nil { close() }
        restart()
    }

    func setAwake(_ awake: Bool) {
        guard awake != self.awake else { return }
        self.awake = awake
        restart()
    }

    func setOnline(_ online: Bool) {
        guard online != self.online else { return }
        self.online = online
        restart()
    }

    var isPolling: Bool { poll != nil }

    private func restart() {
        poll?.cancel()
        poll = nil
        guard let service, awake, online, prompt == nil else { return }
        poll = Task { [weak self] in await self?.run(service) }
    }

    /// One held request at a time; on errors waits 2 s, doubling up to 5 minutes.
    private func run(_ service: any OriginRequestsService) async {
        var failures = 0
        while !Task.isCancelled {
            let started = ContinuousClock.now
            do {
                let request = try await service.next(wait: Self.wait)
                guard !Task.isCancelled else { return }
                failures = 0
                if let request, !handled.contains(request.id) {
                    poll = nil
                    receive(request)
                    return
                }
                // A poll that wasn't held (or brought a request already shown) doesn't loop at once.
                if ContinuousClock.now - started < .seconds(2) { try await sleep(.seconds(5)) }
            } catch is CancellationError {
                return
            } catch let error as OriginRequestsError where error == .signedOut || error == .forbidden {
                // Ended, or a sign-in that may not approve: stop asking until the next sign-in with Origin.
                Log.sync.notice("Origin approvals off: \(String(describing: error), privacy: .public)")
                poll = nil
                onSignedOut()
                return
            } catch {
                guard !Task.isCancelled else { return }
                failures += 1
                Log.sync.notice("Origin requests failed (\(failures, privacy: .public)): \(error.localizedDescription, privacy: .public)")
                do { try await sleep(Self.backoff(failures)) } catch { return }
            }
        }
    }

    static func backoff(_ failures: Int) -> Duration {
        .seconds(min(300, 1 << min(max(failures, 1), 9)))
    }

    /// Set by the keeper: the kept sign-in is gone.
    @ObservationIgnored var onSignedOut: () -> Void = {}

    // MARK: The prompt

    func receive(_ request: OriginDeviceRequest) {
        guard prompt == nil, !handled.contains(request.id) else { return }
        handled.insert(request.id)
        poll?.cancel()
        poll = nil
        prompt = OriginApprovalPrompt(request: request, stage: .locked)
        onPromptChange()
        markSeen(request.id)
        onArrival(request)
        let id = request.id
        expiry = Task { [weak self, sleep] in
            try? await sleep(.seconds(max(request.expiresIn, 1)))
            guard !Task.isCancelled else { return }
            self?.expire(id)
        }
        unlock()
    }

    /// Touch ID / Face ID / the passcode, then the numbers. Cancelling stays locked.
    func unlock() {
        guard let current = prompt, current.stage == .locked else { return }
        set(.unlocking)
        let reason = "Approve \(current.request.device) signing in to \(current.request.app)"
        unlocking = Task { [weak self] in
            guard let self else { return }
            let granted = await self.authenticate(reason)
            guard !Task.isCancelled, self.prompt?.id == current.id, self.prompt?.stage == .unlocking else { return }
            if granted { self.showNumbers() } else { self.set(.locked) }
        }
    }

    /// The prompt is on screen: Origin keeps the request here (else it moves on after 15 s).
    private func markSeen(_ id: String) {
        guard !seenSent.contains(id), let service else { return }
        seenSent.insert(id)
        Task { [weak self] in
            do {
                try await service.seen(id)
            } catch OriginRequestsError.gone {
                self?.drop(id)
            } catch {
                Log.sync.notice("Couldn't mark the Origin request seen: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func showNumbers() {
        set(.choosing)
    }

    /// The person picked a number: Origin checks it.
    func pick(_ number: Int) {
        guard prompt?.stage == .choosing else { return }
        send(approve: true, number: number)
    }

    /// Denies at any point before an answer was sent (no Touch ID needed to say no).
    func deny() {
        guard let stage = prompt?.stage, [.locked, .unlocking, .choosing].contains(stage) else { return }
        unlocking?.cancel()
        send(approve: false, number: nil)
    }

    private func send(approve: Bool, number: Int?) {
        guard let current = prompt, let service else { return }
        expiry?.cancel()
        set(.answering)
        Task { [weak self] in
            let outcome: OriginApprovalPrompt.Outcome
            do {
                switch try await service.answer(current.id, approve: approve, number: number) {
                case .approved: outcome = .approved
                case .denied: outcome = .denied
                case .wrongNumber: outcome = .wrongNumber
                }
            } catch OriginRequestsError.gone {
                outcome = .gone
            } catch {
                outcome = .failed(error.localizedDescription)
            }
            guard let self, self.prompt?.id == current.id else { return }
            self.set(.done(outcome))
            self.closing = Task { [weak self, sleep] in
                try? await sleep(Self.resultShown)
                guard !Task.isCancelled, self?.prompt?.id == current.id else { return }
                self?.close()
            }
        }
    }

    /// Answered elsewhere or moved on before any answer here: the prompt closes.
    private func drop(_ id: String) {
        guard let current = prompt, current.id == id, current.isOpen, current.stage != .answering else { return }
        close()
    }

    /// The request ran out before an answer: the prompt closes.
    private func expire(_ id: String) {
        guard let current = prompt, current.id == id, current.stage != .answering else { return }
        if case .done = current.stage { return }
        close()
    }

    /// Closes the prompt (after the result was read, or expiry) and polls again.
    func close() {
        unlocking?.cancel()
        expiry?.cancel()
        closing?.cancel()
        guard prompt != nil else { return }
        prompt = nil
        onPromptChange()
        restart()
    }

    private func set(_ stage: OriginApprovalPrompt.Stage) {
        prompt?.stage = stage
        onPromptChange()
    }
}

// MARK: - The kept Origin sign-in

extension OriginApprovals {
    /// The one the apps use.
    static let shared = OriginApprovals()

    /// Its own Keychain item per app (the Mac's debug build is a separate app).
    nonisolated static var keptConfig: OriginIdentityConfig {
        var config = OriginWebSignIn.config
        config.keychainService = "\(Bundle.main.bundleIdentifier ?? "at.softmaze.Clippy").origin"
        return config
    }

    /// At launch: approvals are on when an Origin sign-in was kept; watches the network.
    func start() {
        onSignedOut = { [weak self] in self?.forgetLocally() }
        let identity = OriginIdentity(config: Self.keptConfig)
        Task { [weak self] in
            if await identity.isSignedIn { self?.use(OriginRequestsAPI(identity: identity)) }
        }
        Self.paths.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor in self?.setOnline(online) }
        }
        Self.paths.start(queue: .global(qos: .utility))
    }

    nonisolated private static let paths = NWPathMonitor()

    /// A Clipboard2 step with Origin succeeded: its sign-in replaces the one kept before (signed out).
    func keep(_ tokens: TokenSet?) async {
        guard let tokens else { return }
        await OriginIdentity(config: Self.keptConfig).signOut()
        KeychainStore(service: Self.keptConfig.keychainService).save(tokens)
        use(OriginRequestsAPI(identity: OriginIdentity(config: Self.keptConfig)))
    }

    /// Signed out of Clipboard2: the Origin sign-in ends too.
    func forget() async {
        use(nil)
        await OriginIdentity(config: Self.keptConfig).signOut()
    }

    /// Origin ended the sign-in: only the Keychain item is left to remove.
    private func forgetLocally() {
        use(nil)
        KeychainStore(service: Self.keptConfig.keychainService).save(nil)
    }
}

extension OriginApprovals {
    /// Touch ID / Face ID, with the device's passcode or the Mac's login password as fallback. The
    /// system prompt goes away when the request does (task cancelled). A device without a passcode
    /// has nothing to ask.
    nonisolated static func deviceOwner(reason: String) async -> Bool {
        nonisolated(unsafe) let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            return error?.code == LAError.passcodeNotSet.rawValue
        }
        return await withTaskCancellationHandler {
            (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
        } onCancel: {
            context.invalidate()
        }
    }
}
