import Foundation
import Observation
import UIKit
import UniformTypeIdentifiers
import UserNotifications

/// The app's state: the session, the stores and sync.
@Observable
final class AppModel {
    let store: MobileStore
    let vault: MobileVault
    let codes: SignInCodeStore
    /// Face ID before Auth opens (AuthLock).
    let authLock: AuthLock
    /// New devices, recoveries and contact requests waiting for an answer here.
    let security = SecurityCenter()
    /// Groups: create, rename, members, invites (GroupCenter).
    let groups = GroupCenter()
    private(set) var session: MobileSession?
    private(set) var isSyncing = false
    /// A sync problem the user has to act on (storage full, clock off, signed out). Transient
    /// ones (rate limits, the network, timeouts) are retried quietly and never land here.
    var errorMessage: String?
    /// A short result ("Copied", "Couldn't send …"), cleared after a moment.
    private(set) var notice: Notice?
    private var sync: MobileSync?
    /// Failed syncs in a row, for the quiet retry's backoff (SyncRetry).
    private var failures = 0
    private var retryTask: Task<Void, Never>?

    struct Notice: Equatable {
        var text: String
        var isWarning = false
    }
    /// The live sync while the app is in front (LiveSync).
    private var liveTask: Task<Void, Never>?
    private var isActive = false
    /// One sync at a time; a request meanwhile makes it run once more (nothing is skipped).
    private let syncs = CoalescingRunner()
    /// Uploads, apart from pulls: a change made during a long pull goes up at once.
    private let pushes = CoalescingRunner()
    /// Uploads failing in a row, and why the last one did (rows say "Not uploaded" after a few).
    private(set) var pushProblem: PushProblem?

    struct PushProblem: Equatable {
        var reason: String
        var failures: Int
    }
    /// The APNs token, and the session and switched-off sources it was registered with.
    private var pushToken: String?
    private var registeredPush: (token: String, session: String, off: [String])?

    /// Settings → Notifications: one switch per source. All off unregisters this device; the
    /// server is told which are off, and the notification extension reads them too.
    private(set) var notificationPrefs = NotificationPrefs.load()
    /// The system permission, for Settings (nil until known).
    private(set) var notificationPermission: UNAuthorizationStatus?
    /// A notification was tapped: the clip to show (RootView presents it).
    var revealedClip: MobileClip?
    private var securityTask: Task<Void, Never>?
    /// Heads are checked this often while the app is in front, so approvals don't wait for a sync.
    static let securityInterval: Duration = .seconds(5)

    init(store: MobileStore = MobileStore(), vault: MobileVault = MobileVault(), codes: SignInCodeStore = .shared,
         authLock: AuthLock = AuthLock()) {
        self.store = store
        self.vault = vault
        self.codes = codes
        self.authLock = authLock
        security.context = { [weak self] in
            guard let self, let sync = self.sync, let session = self.session, !session.expired else { return nil }
            return (sync.api, session)
        }
        security.onAlert = { [weak self] in self?.show($0, for: .seconds(4)) }
        groups.context = { [weak self] in
            guard let self, let sync = self.sync, self.session?.expired == false else { return nil }
            return sync
        }
        groups.onChange = { [weak self] in self?.changed() }
        #if DEBUG
        if let demo = DemoData.launch {
            // Screenshots: sample data and a session that never syncs (no `MobileSync`).
            session = demo.session
            firstSync = demo.firstSync
            return
        }
        #endif
        if let session = SessionKeychain.load() {
            adopt(session)
        } else if let pending = RecoveryKeychain.load() {
            resume(pending)
        }
    }

    var isSignedIn: Bool { session != nil }
    /// A session from before Origin ended; the keys are still here, so Sign in with Origin brings it back.
    var needsSignIn: Bool { session?.expired == true }
    /// Where new clips go: the personal space, or (signed out) a local-only placeholder that's
    /// moved into the personal space at sign-in.
    var personalSpaceId: String { session?.personalSpaceId ?? Self.localSpace }
    static let localSpace = MobileState.localSpaceId

    // MARK: Session

    private func adopt(_ session: MobileSession) {
        self.session = session
        DeviceIdentity.rememberPhoneName(username: session.username)
        let sync = MobileSync(session: session, store: store, vault: vault, deviceName: UIDevice.current.name)
        sync.onSessionChange = { [weak self] changed in
            // A passwordless iPhone signed out elsewhere can't sign in again with a password.
            if changed.expired && changed.isDeviceSession {
                self?.windowEnded(message: "This iPhone was signed out from another device, so it removed its synced data.")
            } else {
                self?.session = changed
            }
        }
        self.sync = sync
        if isActive { startLive() }
        Task { await updatePush() }
    }

    // MARK: Signing in with Origin

    /// This iPhone asking a signed-in device to let it in (the number to show, and how it went).
    private(set) var deviceLogin: PasswordlessSignIn.Request?
    /// This iPhone recovering an account with its contacts (72 hours).
    private(set) var recovery: RecoveryProgress?
    private var deviceLoginTask: Task<Void, Never>?
    private var recoveryTask: Task<Void, Never>?

    private var passwordless: PasswordlessSignIn {
        PasswordlessSignIn(api: MobileSync.liveAPI(token: ""), deviceName: UIDevice.current.name)
    }

    /// Approving Origin sign-ins on other devices while the app is in front (docs/features/origin-identity.md).
    let originApprovals = OriginApprovals.shared

    /// An Origin sign-in found no Clipboard2 account: the person creates one here.
    private(set) var originSignup: OriginSignup?
    /// The Origin account to link already opens another Clipboard2 account: the person picks one.
    private(set) var originConflict: OriginLinkConflict?

    /// Origin said who this is: a session that ended comes straight back (its keys are here); else
    /// the account's signed-in devices are asked, or a new account is offered. The grant is kept
    /// once the step succeeds (this iPhone then approves Origin sign-ins), else ended.
    func signInWithOrigin(_ grant: OriginGrant, window: SessionWindow, acknowledgement: String) async throws {
        cancelDeviceLogin()
        let kept = session?.expired == true ? session : nil
        let answer: PasswordlessSignIn.OriginAnswer
        do {
            answer = try await passwordless.signIn(accessToken: grant.accessToken, window: window, acknowledgement: acknowledgement, kept: kept)
        } catch {
            await grant.end()
            throw error
        }
        switch answer {
        case .waiting(let request):
            await grant.keep()
            waitForApproval(request)
        case .noAccount(let username):
            originSignup = OriginSignup(grant: grant, username: username)
        case .signedIn(let fresh):
            await grant.keep()
            finishSignIn(fresh)
            show("This iPhone signs in with Origin now")
        }
    }

    /// Makes the account Origin found missing: every key is made on this iPhone.
    func createOriginAccount(username: String, inviteCode: String) async throws {
        guard let signup = originSignup else { return }
        let fresh = try await passwordless.createAccount(accessToken: signup.accessToken, username: username, inviteCode: inviteCode)
        originSignup = nil
        await signup.grant.keep()
        finishSignIn(fresh)
    }

    func cancelOriginSignup() {
        guard let signup = originSignup else { return }
        originSignup = nil
        Task { await signup.grant.end() }
    }

    /// Signs in to an account from before Origin with its password. After an Origin sign-in that
    /// found no account, it is linked to that one right away; else Settings offers the link.
    func signInToLink(email: String, password: String) async throws {
        let fresh = try await passwordless.signInWithPassword(email: email, password: password)
        let signup = originSignup
        originSignup = nil
        finishSignIn(fresh)
        if let signup { try await linkToOrigin(signup.grant) }
    }

    /// The person's answer to `originConflict`: `keepThis` gives this iPhone's account the other
    /// one's place at Origin; otherwise nothing changes. The other account loses only its link.
    func resolveOriginConflict(keepThis: Bool) async throws {
        guard let conflict = originConflict else { return }
        originConflict = nil
        if keepThis {
            try await linkToOrigin(conflict.grant, replacing: conflict.other.uid)
        } else {
            await conflict.grant.end()
        }
    }

    /// Links this account to an Origin account, without a password: this iPhone holds the account key.
    func linkToOrigin(_ grant: OriginGrant, replacing replaceUid: String? = nil) async throws {
        originConflict = nil
        guard let current = session, let sync else { return await grant.end() }
        let moved: MobileSession
        do {
            moved = try await PasswordlessSignIn(api: sync.api, deviceName: UIDevice.current.name)
                .linkToOrigin(current, accessToken: grant.accessToken, replaceUid: replaceUid)
        } catch let error as OriginOtherAccountError {
            // The grant waits for the answer.
            originConflict = OriginLinkConflict(grant: grant, other: error.other)
            return
        } catch {
            await grant.end()
            throw error
        }
        await grant.keep()
        SessionKeychain.save(moved)
        adopt(moved)
        show("Linked to Origin")
    }

    /// Shows the number for a request and polls every 2 s until a device answers or it expires.
    private func waitForApproval(_ request: PasswordlessSignIn.Request) {
        let flow = passwordless
        deviceLogin = request
        deviceLoginTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self, self.deviceLogin?.ticket == request.ticket else { return }
                if Date.now > request.progress.expiresAt.addingTimeInterval(5) {
                    self.deviceLogin?.progress.status = .expired
                    return
                }
                let answer: PasswordlessSignIn.Answer
                do {
                    answer = try await flow.poll(request)
                } catch let error as SyncAPIError where error.isRateLimited || error.isNetwork {
                    continue
                } catch {
                    self.deviceLogin?.progress.status = .failed(error.localizedDescription)
                    return
                }
                switch answer {
                case .waiting: continue
                case .approved(let session):
                    self.deviceLogin = nil
                    self.finishSignIn(session)
                    self.show("This iPhone is signed in")
                case .closed(let status):
                    self.deviceLogin?.progress.status = status
                }
                return
            }
        }
    }

    /// Stops waiting (the other devices stop asking too).
    func cancelDeviceLogin() {
        deviceLoginTask?.cancel()
        deviceLoginTask = nil
        if let request = deviceLogin, request.progress.isWaiting {
            let flow = passwordless
            Task { await flow.cancel(request) }
        }
        deviceLogin = nil
    }

    /// Starts recovering with contacts, for the account Origin says is yours. The wait survives quitting the app.
    func startRecovery(accessToken: String, window: SessionWindow, acknowledgement: String) async throws {
        let pending = try await passwordless.startRecovery(accessToken: accessToken, window: window, acknowledgement: acknowledgement)
        RecoveryKeychain.save(pending)
        resume(pending)
    }

    private func resume(_ pending: PendingRecovery) {
        guard Date.now <= pending.expiresAt else { return RecoveryKeychain.save(nil) }
        recovery = PasswordlessSignIn.progress(of: pending)
        recoveryTask?.cancel()
        let flow = passwordless
        recoveryTask = Task { [weak self] in
            var first = true
            while !Task.isCancelled {
                if !first { try? await Task.sleep(for: .seconds(15)) }
                first = false
                guard !Task.isCancelled, let self, self.recovery?.recoveryId == pending.recoveryId else { return }
                let answer: PasswordlessSignIn.RecoveryAnswer
                do {
                    answer = try await flow.poll(pending)
                } catch let error as SyncAPIError where error.isRateLimited || error.isNetwork {
                    continue
                } catch {
                    self.recovery?.status = .failed(error.localizedDescription)
                    RecoveryKeychain.save(nil)
                    return
                }
                switch answer {
                case .waiting(let approvals, let needed, let releaseAt):
                    self.recovery?.approvals = approvals
                    self.recovery?.needed = needed
                    if let releaseAt { self.recovery?.releaseAt = releaseAt }
                    continue
                case .ready(let session):
                    RecoveryKeychain.save(nil)
                    self.recovery = nil
                    self.finishSignIn(session)
                    self.show("Your account is recovered", for: .seconds(4))
                case .closed(let status):
                    RecoveryKeychain.save(nil)
                    self.recovery?.status = status
                }
                return
            }
        }
    }

    /// Gives up on the recovery here (the server closes it too).
    func cancelRecoveryHere() {
        recoveryTask?.cancel()
        if let pending = RecoveryKeychain.load() {
            let flow = passwordless
            Task { await flow.cancel(pending) }
        }
        RecoveryKeychain.save(nil)
        recovery = nil
    }

    func dismissRecovery() {
        recoveryTask?.cancel()
        recovery = nil
    }

    /// The sign-in window of a passwordless iPhone ended (or another device signed it out):
    /// sign out and remove everything of the account here, unsynced clips included.
    func windowEnded(message: String = "This iPhone's sign-in window ended, so it signed out and removed its synced data. Sign in again to continue.") {
        let sync = sync
        Task { await sync?.signOut() }
        Task { await originApprovals.forget() }
        vault.clear()
        store.update { state in
            for clip in state.clips { MobileStore.deleteFiles(of: clip) }
            state = MobileState()
        }
        SessionKeychain.clear()
        security.reset()
        liveTask?.cancel()
        retryTask?.cancel()
        registeredPush = nil
        session = nil
        self.sync = nil
        firstSync = nil
        errorMessage = message
    }

    /// Ends a passwordless session whose window is over; true when it did.
    @discardableResult
    func endIfOver(now: Date = .now) -> Bool {
        guard session?.isOver(at: now) == true else { return false }
        windowEnded()
        return true
    }

    /// Stores a new session (from the password or the passwordless flow) and starts syncing: on
    /// the first-sync screen when nothing was synced here yet, else in the background.
    func finishSignIn(_ newSession: MobileSession) {
        var fresh = newSession
        if let previous = session, previous.uid != fresh.uid {
            wipeAccountData()
        } else if let previous = session {
            fresh.spaceKeyPins = previous.spaceKeyPins
        }
        SessionKeychain.save(fresh)
        adopt(fresh)
        claimLocalClips()
        if store.state.lastSync == nil {
            startFirstSync()
        } else {
            Task { await syncNow() }
        }
    }

    /// Clips added while signed out join the personal space.
    private func claimLocalClips() {
        guard let personal = session?.personalSpaceId else { return }
        store.update { state in
            for index in state.clips.indices where state.clips[index].spaceId == Self.localSpace {
                state.clips[index].spaceId = personal
                state.clips[index].needsPush = true
            }
        }
    }

    /// Signs out on the server and deletes everything of the account here (PROTOCOL.md → Log out).
    /// Clips that never synced stay, as local ones.
    func signOut() async {
        liveTask?.cancel()
        retryTask?.cancel()
        try? await sync?.removePushToken()
        registeredPush = nil
        await sync?.signOut()
        await originApprovals.forget()
        if let grant = originConflict?.grant { await grant.end() }
        originConflict = nil
        wipeAccountData()
        SessionKeychain.clear()
        security.reset()
        session = nil
        sync = nil
    }

    private func wipeAccountData() {
        vault.clear()
        store.update { state in
            let keep = state.clips.filter { $0.fingerprint == nil && $0.needsPush }
            for clip in state.clips where !keep.contains(where: { $0.id == clip.id }) { MobileStore.deleteFiles(of: clip) }
            state = MobileState()
            state.clips = keep.map { var clip = $0; clip.spaceId = Self.localSpace; return clip }
        }
    }

    // MARK: Sync

    private var canSync: Bool { !endIfOver() && sync != nil && session?.expired == false }

    /// Syncs now: what's waiting goes up first, then what's new comes down, then thumbnails on
    /// their own. Pushes and pulls run in separate lanes (`pushes`, `syncs`), so a change made
    /// during a long pull is uploaded at once instead of after it. Each lane runs once more when
    /// asked while it runs; this returns once the runs that cover the call are done.
    func syncNow() async {
        guard canSync, firstSync == nil else { return }
        await pushNow()
        await syncs.run { [weak self] in
            guard let self, let sync = self.sync, self.firstSync == nil, self.session?.expired == false else { return }
            self.isSyncing = true
            defer { self.isSyncing = false }
            self.store.reload()
            let before = Set(self.store.state.clips.map(\.id))
            await self.attempt(.pull) { try await sync.pull() }
            self.noteSeen(Set(self.store.state.clips.map(\.id)).subtracting(before))
        }
        if sync?.hasPending == true { await pushNow() }
        fetchThumbnails()
    }

    /// Uploads what's waiting, now (a change made here, a retry).
    func pushNow() async {
        guard canSync else { return }
        await pushes.run { [weak self] in
            guard let self, let sync = self.sync, self.session?.expired == false else { return }
            await self.attempt(.push) { try await sync.pushPending() }
        }
    }

    /// Something changed here: upload it right away (not after the next pull or heads answer).
    func changed() {
        Task { await pushNow() }
    }

    /// The two lanes of a sync, for counting failures.
    private enum Lane { case push, pull }

    /// One step of a sync. Success clears the problems of its lane and reports refusals once;
    /// a failure retries quietly or is shown (`syncFailed`). Cancelling isn't an error.
    private func attempt(_ lane: Lane, _ step: () async throws -> Void) async {
        do {
            try await step()
            succeeded(lane)
        } catch is CancellationError {
        } catch let error as URLError where error.code == .cancelled {
        } catch {
            if lane == .push { pushProblem = PushProblem(reason: error.localizedDescription, failures: (pushProblem?.failures ?? 0) + 1) }
            syncFailed(error)
        }
    }

    private func succeeded(_ lane: Lane) {
        failures = 0
        if lane == .push { pushProblem = nil }
        retryTask?.cancel()
        errorMessage = nil
        let refused = store.takeSendFailures(personalSpaceId: personalSpaceId) + vault.update { $0.takeRefusals() }
        if !refused.isEmpty { show(refused.joined(separator: "\n"), for: .seconds(5), warning: true) }
    }

    /// The first sync: everything in one go (push, pull, previews, push), with its progress.
    /// Errors go to the first-sync screen.
    private func run(_ sync: MobileSync) async throws {
        isSyncing = true
        defer { isSyncing = false }
        store.reload()
        do {
            try await sync.sync()
        } catch is CancellationError {
            return
        } catch let error as URLError where error.code == .cancelled {
            return
        }
        succeeded(.push)
    }

    private var thumbnailTask: Task<Void, Never>?

    /// Thumbnails of new images, after a sync and apart from it: they never hold up the next one.
    private func fetchThumbnails() {
        guard thumbnailTask == nil, let sync else { return }
        thumbnailTask = Task { [weak self] in
            await sync.fetchThumbnails()
            self?.thumbnailTask = nil
        }
    }

    /// A transient problem retries by itself after a backoff (the server's Retry-After when it
    /// sent one); only one the user must act on is shown.
    private func syncFailed(_ error: any Error) {
        failures += 1
        switch SyncRetry.outcome(for: error, failures: failures) {
        case .retry(let delay):
            Log.sync.notice("Sync failed, retrying in \(delay, privacy: .public): \(error.localizedDescription, privacy: .public)")
            retryTask?.cancel()
            retryTask = Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                await self?.syncNow()
            }
        case .report(let message):
            errorMessage = message
        case .ignore:
            break
        }
    }

    // MARK: First sync

    /// The first sync after signing in, shown on its own screen with a progress bar.
    struct FirstSync: Equatable {
        var progress = SyncProgress()
        /// What the bar showed before a retry: it never goes back.
        var floor: Double = 0
        var error: String?

        var fraction: Double { max(progress.fraction, floor) }
        var percent: Int { max(progress.percent, Int((floor * 100).rounded(.down))) }
    }

    private(set) var firstSync: FirstSync?

    func startFirstSync() {
        firstSync = FirstSync()
        Task { await runFirstSync() }
    }

    /// Also Try Again after an error.
    func runFirstSync() async {
        // A background sync that started just before sign-in finishes first (it's short).
        await syncs.wait()
        while isSyncing { try? await Task.sleep(for: .milliseconds(200)) }
        guard let sync, let current = firstSync else { return }
        firstSync = FirstSync(floor: current.fraction)
        sync.onProgress = { [weak self] progress in self?.firstSync?.progress = progress }
        defer { sync.onProgress = nil }
        var attempts = 0
        while true {
            do {
                try await run(sync)
                firstSync = nil
                return
            } catch {
                guard session?.expired == false else {
                    firstSync = nil   // Copies asks to sign in again.
                    return
                }
                attempts += 1
                // A blip or a rate limit: carry on by itself a few times before asking.
                if case .retry(let delay) = SyncRetry.outcome(for: error, failures: attempts), attempts < Self.quietFirstSyncRetries {
                    if let fraction = firstSync?.fraction { firstSync?.floor = fraction }
                    try? await Task.sleep(for: delay)
                    guard firstSync != nil else { return }   // skipped meanwhile
                    continue
                }
                firstSync?.error = error.localizedDescription
                return
            }
        }
    }

    /// Transient failures the first-sync screen rides out before it shows Try Again.
    static let quietFirstSyncRetries = 5

    /// Into the app without waiting; the next syncs carry on where this one stopped.
    func skipFirstSync() {
        firstSync = nil
        Task { await syncNow() }
        if isActive { startLive() }
    }

    /// In front (also at launch): sync now and stay in step (LiveSync) until the app leaves.
    func becameActive() {
        Task { await authLock.becameActive() }
        originApprovals.setAwake(true)
        codes.reload()
        store.reload()
        endIfOver()
        isActive = true
        startLive()
        Task { await updatePush() }
        securityTask?.cancel()
        securityTask = Task { [weak self] in
            while !Task.isCancelled {
                if self?.endIfOver() == false, self?.isSignedIn == true { await self?.security.check() }
                try? await Task.sleep(for: Self.securityInterval)
            }
        }
    }

    func resignedActive() {
        authLock.enteredBackground()
        originApprovals.setAwake(false)
        isActive = false
        liveTask?.cancel()
        liveTask = nil
        securityTask?.cancel()
        securityTask = nil
    }

    private func startLive() {
        liveTask?.cancel()
        guard sync != nil else { return }
        liveTask = Task { [weak self] in
            await LiveSync.run(
                heads: { rev in
                    // Signed out, or the first sync still on screen (it reports its own progress).
                    guard let self, let sync = self.sync, self.session?.expired == false else { throw CancellationError() }
                    while self.firstSync != nil { try await Task.sleep(for: .milliseconds(300)) }
                    return try await sync.heads(after: rev)
                },
                sync: { [weak self] in await self?.syncNow() })
        }
    }

    // MARK: Notifications

    func setNotifies(_ source: NotificationSource, _ on: Bool) {
        if on { notificationPrefs.off.remove(source) } else { notificationPrefs.off.insert(source) }
        notificationPrefs.save()
        Task { await updatePush() }
    }

    func refreshNotificationPermission() async {
        notificationPermission = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    /// What a push about this item should do with the app in front (`PushNotice.showsInFront`).
    func showsInFront(_ push: CopyPush?, category: String) -> Bool {
        let source = push.map { PushNotice.source(of: $0, me: session?.uid, space: store.state.space($0.spaceId), category: category) }
            ?? NotificationSource(category: category)
        return PushNotice.showsInFront(source: source, itemId: push?.itemId, prefs: notificationPrefs,
                                       seen: .load(SharedContainer.defaults, key: PushNotice.seenKey))
    }

    /// A notification was tapped (or its Open or Copy): the item, once a sync has brought it. Copy
    /// copies it as the app does; otherwise it opens full screen.
    func respond(to push: CopyPush?, copy: Bool) async {
        guard let push else { return await syncNow() }
        store.reload()
        if store.state.clip(push.itemId) == nil { await syncNow() }
        guard let clip = store.state.clip(push.itemId) else { return }
        if copy { await self.copy(clip) } else { revealedClip = clip }
    }

    /// Items a sync brought while the app is in front have been seen: a late push about one shows
    /// nothing (`PushNotice.seenKey`).
    private func noteSeen(_ ids: Set<String>) {
        guard isActive, !ids.isEmpty else { return }
        var seen = NotificationLedger.load(SharedContainer.defaults, key: PushNotice.seenKey)
        seen.insert(ids)
        seen.save(SharedContainer.defaults, key: PushNotice.seenKey)
    }

    /// A push woke the app (in the background, or with it in front): sync, then say what came.
    func syncForPush() async -> UIBackgroundFetchResult {
        let before = store.state.clips.count
        await syncNow()
        return store.state.clips.count != before ? .newData : .noData
    }

    // MARK: Push

    /// Asks for notifications once and registers with APNs; the token goes to the server for this
    /// session (PROTOCOL.md → Push). Turned off in Settings, the server forgets it.
    func updatePush() async {
        guard let sync, session?.expired == false else { return }
        guard notificationPrefs.anyOn else {
            guard registeredPush != nil else { return }
            try? await sync.removePushToken()
            registeredPush = nil
            return
        }
        let center = UNUserNotificationCenter.current()
        if await center.notificationSettings().authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
        }
        await refreshNotificationPermission()
        UIApplication.shared.registerForRemoteNotifications()
        if let pushToken { await register(pushToken) }
    }

    /// From the app delegate.
    func receivedPushToken(_ token: Data) {
        let hex = token.map { String(format: "%02x", $0) }.joined()
        pushToken = hex
        Task { await register(hex) }
    }

    private func register(_ token: String) async {
        let off = notificationPrefs.pushOff
        guard notificationPrefs.anyOn, let sync, let current = session, !current.expired else { return }
        if let registeredPush, registeredPush.token == token, registeredPush.session == current.token, registeredPush.off == off { return }
        do {
            _ = try await sync.registerPushToken(token, environment: Self.apsEnvironment, off: off)
            registeredPush = (token, current.token, off)
        } catch {
            Log.sync.notice("Couldn't register for push: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Debug builds get sandbox tokens (aps-environment development), TestFlight and the App Store production ones.
    #if DEBUG
    static let apsEnvironment = "sandbox"
    #else
    static let apsEnvironment = "production"
    #endif

    // MARK: Adding

    func add(_ content: IncomingContent, options: SaveOptions = SaveOptions()) {
        do {
            let clip = try ClipImporter.makeClip(content, spaceId: personalSpaceId, options: options)
            store.add(clip, options: options)
            changed()
        } catch {
            warn(error.localizedDescription)
        }
    }

    // MARK: Copying

    /// Puts a clip on the clipboard: text as text, an image as PNG, files as files.
    func copy(_ clip: MobileClip) async {
        do {
            switch clip.kind {
            case .text, .richText:
                UIPasteboard.general.string = clip.payload.text ?? ""
            case .image:
                let url = try await imageFile(of: clip)
                let data = try Data(contentsOf: url)
                UIPasteboard.general.setData(data, forPasteboardType: UTType.png.identifier)
            case .file:
                let urls = try await files(of: clip)
                if urls.isEmpty {
                    UIPasteboard.general.string = clip.payload.text ?? ""
                } else {
                    UIPasteboard.general.itemProviders = urls.compactMap { NSItemProvider(contentsOf: $0) }
                }
            }
            store.markCopied(clip.id)
            show("Copied")
            changed()
        } catch {
            warn("Couldn't copy: \(error.localizedDescription)")
        }
    }

    /// What the share sheet hands to other apps, for one share of every clip: images and files
    /// themselves, links as URLs, text as text.
    func shareItems(of clips: [MobileClip]) async throws -> [Any] {
        var items: [Any] = []
        for clip in clips {
            switch clip.kind {
            case .image: items.append(try await imageFile(of: clip))
            case .file:
                let urls = try await files(of: clip)
                items += urls.isEmpty ? [clip.payload.text ?? clip.title] : urls
            case .text, .richText:
                if case .link(let url) = clip.content { items.append(url) } else { items.append(clip.payload.text ?? clip.title) }
            }
        }
        return items
    }

    /// The files a preview shows (QuickLook): the image, or every file.
    func previewFiles(of clip: MobileClip) async throws -> [URL] {
        switch clip.kind {
        case .image:
            // Images are stored under their blob id, without an extension QuickLook could use.
            let source = try await imageFile(of: clip)
            let named = FileManager.default.temporaryDirectory.appending(path: "\(clip.id).png")
            if !FileManager.default.fileExists(atPath: named.path) { try FileManager.default.copyItem(at: source, to: named) }
            return [named]
        case .file: return try await files(of: clip)
        case .text, .richText: return []
        }
    }

    // MARK: Saving and deleting

    /// Saves clips into a place in Saved: each clip itself when it's in that space, else a copy
    /// there (a group's Saved), like the share extension's Save. `label` (one clip only) names it;
    /// nil keeps each clip's own.
    func save(_ clips: [MobileClip], to destination: SaveDestination, label: String?) async {
        let label = label?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        do {
            for clip in clips {
                if destination.spaceId == clip.spaceId {
                    withMotion { store.setSaved(clip.id, true, label: label, folderId: destination.folderId) }
                } else {
                    let options = SaveOptions(save: true, label: label ?? clip.payload.label, folderId: destination.folderId)
                    store.add(try ClipImporter.copy(clip, toSpace: destination.spaceId, options: options,
                                                    sources: try await sources(of: clip)), options: options)
                }
            }
            show(destination.folderId == nil && destination.spaceId == personalSpaceId ? "Saved" : "Saved to \(destination.title)")
            changed()
        } catch {
            warn("Couldn't save: \(error.localizedDescription)")
        }
    }

    func unsave(_ clip: MobileClip) {
        withMotion { store.setSaved(clip.id, false) }
        changed()
    }

    func delete(_ clips: [MobileClip]) {
        withMotion { clips.forEach { store.delete($0.id) } }
        if clips.count > 1 { show("Deleted \(clips.count) items") }
        changed()
    }

    // MARK: Upload state

    var canSend: Bool { isSignedIn && !needsSignIn }

    func uploadState(of clip: MobileClip) -> UploadState {
        UploadState.of(waiting: clip.needsPush, refusal: clip.spaceId == personalSpaceId ? clip.pushError : nil,
                       failures: pushProblem?.failures ?? 0, problem: pushProblem?.reason)
    }

    /// A secret, authenticator or origin: waiting while changed, or while its space isn't made yet.
    func uploadState(of item: some VaultItem) -> UploadState {
        UploadState.of(waiting: item.record.needsPush || item.spaceId == MobileOTP.newSpace,
                       failures: pushProblem?.failures ?? 0, problem: pushProblem?.reason)
    }

    func uploadState(of folder: MobileFolder) -> UploadState {
        UploadState.of(waiting: folder.needsPush == true, failures: pushProblem?.failures ?? 0, problem: pushProblem?.reason)
    }

    /// Changes here not on the server yet (Settings).
    var pendingUploads: Int { store.state.pendingUploads + vault.state.pendingUploads }

    /// Retry now: refused clips are queued again, the backoff starts over.
    func retryUpload(_ clips: [MobileClip] = []) {
        let refused = Set(clips.filter { $0.pushError != nil }.map(\.id))
        if !refused.isEmpty {
            store.update { state in
                for index in state.clips.indices where refused.contains(state.clips[index].id) {
                    state.clips[index].pushError = nil
                    state.clips[index].needsPush = true
                }
            }
        }
        failures = 0
        pushProblem = nil
        retryTask?.cancel()
        changed()
    }

    /// Where Save can file a clip (personal folders, then groups you may send to).
    var saveDestinations: [SaveDestination] {
        Destinations.saveDestinations(personalSpaceId: personalSpaceId, folders: store.state.folders, spaces: store.state.spaces)
    }

    // MARK: Folders

    func renameFolder(_ folder: MobileFolder, to name: String) {
        store.renameFolder(folder.id, to: name)
        changed()
    }

    /// Deletes a folder the Mac's way: its items and secrets move up a level.
    func deleteFolder(_ folder: MobileFolder) {
        let moved = withMotion { store.deleteFolder(folder.id) }
        vault.update { state in
            for secret in state.secrets where secret.payload.folder == folder.id {
                var changed = secret
                changed.payload.folder = folder.payload.parent
                state.save(changed, in: \.secrets)
            }
        }
        show("Folder deleted · moved \(moved) \(moved == 1 ? "item" : "items") up")
        changed()
    }

    // MARK: Editing Auth

    /// Whether this account may change an item there: yours, or anything in a group you own.
    func canEdit(spaceId: String, author: String?) -> Bool {
        guard let space = store.state.space(spaceId) else { return true }
        return space.owns || author == nil || author == session?.uid
    }

    func save(_ secret: MobileSecret) {
        vault.update { $0.save(secret, in: \.secrets) }
        changed()
    }

    func deleteSecret(_ secret: MobileSecret) {
        withMotion { vault.update { $0.delete(secret.id, in: \.secrets) } }
        show(secret.isLogin ? "Login deleted" : "Secret deleted")
        changed()
    }

    /// Several of Auth's entries at once (selection): logins, secrets and notes; codes stay.
    func deleteEntries(secrets: [MobileSecret], notes: [(origin: MobileOrigin, noteId: String)]) {
        withMotion {
            vault.update { state in
                for secret in secrets { state.delete(secret.id, in: \.secrets) }
                for note in notes { state.deleteNote(note.noteId, of: note.origin.id) }
            }
        }
        let count = secrets.count + notes.count
        show("Deleted \(count) \(count == 1 ? "entry" : "entries")")
        changed()
    }

    func save(_ otp: MobileOTP) {
        vault.update { $0.save(otp, in: \.otps) }
        changed()
    }

    /// Deletes the authenticator everywhere, with every share of it (as on the Mac).
    func deleteOTP(_ otp: MobileOTP) {
        withMotion { vault.update { $0.delete(otp.id, in: \.otps, wholeSpace: true) } }
        show("Authenticator deleted")
        changed()
    }

    func saveNote(_ text: String, noteId: String?, for source: AuthSource) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        vault.update { $0.saveNote(text, noteId: noteId, for: source, personalSpaceId: personalSpaceId) }
        changed()
    }

    func deleteNote(_ noteId: String, of origin: MobileOrigin) {
        withMotion { vault.update { $0.deleteNote(noteId, of: origin.id) } }
        changed()
    }

    func imageFile(of clip: MobileClip) async throws -> URL {
        if let local = clip.localImage { return SharedContainer.blobsDirectory.appending(path: local) }
        guard let blob = clip.payload.imageBlob, let sync else { throw CocoaError(.fileNoSuchFile) }
        return try await sync.downloadBlob(blob, spaceId: clip.spaceId)
    }

    /// The clip's files under their names, downloaded if needed.
    func files(of clip: MobileClip) async throws -> [URL] {
        let count = clip.localFiles?.count ?? clip.payload.fileBlobs?.count ?? 0
        var urls: [URL] = []
        for index in 0..<count { urls.append(try await file(of: clip, at: index)) }
        return urls
    }

    /// One of the clip's files under its name, downloaded if needed (a thumbnail needs only the first).
    func file(of clip: MobileClip, at index: Int) async throws -> URL {
        if let local = clip.localFiles {
            guard local.indices.contains(index) else { throw CocoaError(.fileNoSuchFile) }
            return SharedContainer.filesDirectory.appending(path: local[index].path)
        }
        guard let blobs = clip.payload.fileBlobs, blobs.indices.contains(index), let sync else { throw CocoaError(.fileNoSuchFile) }
        let blob = blobs[index]
        // One folder per blob: a file under its own name, and an edited item never meets the old copy.
        let folder = FileManager.default.temporaryDirectory.appending(path: blob.blob, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = URL(filePath: blob.localName).lastPathComponent
        let named = folder.appending(path: name.isEmpty ? blob.blob : name)
        if FileManager.default.fileExists(atPath: named.path) { return named }
        let cached = try await sync.downloadBlob(blob.blob, spaceId: clip.spaceId)
        try FileManager.default.copyItem(at: cached, to: named)
        return named
    }

    func thumbnailFile(of clip: MobileClip) async throws -> URL {
        if let url = clip.thumbnailFile { return url }
        guard let blob = clip.payload.thumbBlob, let sync else { throw CocoaError(.fileNoSuchFile) }
        return try await sync.downloadBlob(blob, spaceId: clip.spaceId)
    }

    // MARK: Sending

    /// Contacts and groups this account can send to.
    var sendTargets: [SendTarget] { Destinations.sendTargets(store.state.spaces) }

    /// Puts a copy of the clip in each contact's or group's space, as the Mac's Send to Contact
    /// and Share to Group do; the next sync uploads them.
    func send(_ clips: [MobileClip], to targets: [SendTarget]) async {
        guard !targets.isEmpty else { return }
        do {
            for clip in clips {
                let sources = try await sources(of: clip)
                let source = SaveOptions(save: clip.isSaved, label: clip.payload.label)
                for target in targets {
                    let options = Destinations.sendOptions(for: target.space, source: source)
                    store.add(try ClipImporter.copy(clip, toSpace: target.id, options: options, sources: sources), options: options)
                }
            }
            show(Destinations.sentText(to: targets.map(\.name)))
            changed()
        } catch {
            warn("Couldn't send: \(error.localizedDescription)")
        }
    }

    /// Groups that may see secrets and that you may send to (contacts never get secrets on iOS).
    var secretTargets: [SendTarget] { sendTargets.filter { !$0.space.isContact && $0.space.seesSecrets } }

    /// A copy of each secret in each group (the Mac's Share to Group for secrets).
    func send(_ secrets: [MobileSecret], to targets: [SendTarget]) {
        guard !targets.isEmpty else { return }
        vault.update { state in
            for secret in secrets {
                var payload = secret.payload
                payload.folder = nil
                payload.origin = nil
                payload.rev = nil
                for target in targets {
                    state.save(MobileSecret(id: SyncCrypto.newID(), spaceId: target.id, payload: payload), in: \.secrets)
                }
            }
        }
        show(Destinations.sentText(to: targets.map(\.name)))
        changed()
    }

    // MARK: Share links (docs/features/sharing.md)

    /// Sealed on this phone; only the ciphertext goes to the server, the key stays in the link.
    func makeShareLink(_ item: ShareItem, expiry: ShareExpiry, oneTime: Bool) async throws -> MadeShare {
        guard let sync, session?.expired == false else { throw SyncAPIError.server(status: 401, code: "unauthenticated", message: "", retryAfter: nil) }
        return try await ShareLinkMaker(api: sync.api).make(item, expiry: expiry, oneTime: oneTime)
    }

    /// Share as QR on a copy: its text, or its image (downloaded if needed, at most 10 MB).
    func shareDraft(for clip: MobileClip) async -> ShareLinkDraft? {
        let title = clip.payload.label ?? (clip.kind == .image ? "Image" : "Text")
        switch clip.kind {
        case .text, .richText:
            return ShareLinkDraft(item: .text(clip.payload.text ?? ""), title: title)
        case .image:
            do {
                let url = try await imageFile(of: clip)
                let data = try Data(contentsOf: url)
                guard data.count <= ShareCrypto.maxFileBytes - 4096 else {
                    warn("Images up to 10 MB can be shared")
                    return nil
                }
                let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "image/png"
                return ShareLinkDraft(item: .image(name: url.lastPathComponent, mime: mime, data: data), title: title)
            } catch {
                warn("Couldn't load the image")
                return nil
            }
        case .file:
            return nil
        }
    }

    /// Share link on a login, secret or Wi-Fi network. Asks for Face ID, Touch ID or the passcode
    /// every time, even with Auth unlocked; nil if the person cancels.
    func shareDraft(for secret: MobileSecret) async -> ShareLinkDraft? {
        let p = secret.payload
        guard await authLock.confirm(reason: "Share “\(p.name)”") else { return nil }
        let item: ShareItem = if let wifi = p.wifi {
            .wifi(name: p.name, network: wifi, password: p.value)
        } else if p.username != nil || !(p.urls ?? []).isEmpty {
            .password(name: p.name, username: p.username, password: p.value, urls: p.urls ?? [], notes: p.notes)
        } else {
            .secret(name: p.name, value: p.value)
        }
        return ShareLinkDraft(item: item, title: p.name)
    }

    /// The image, thumbnail or files a copy of the clip needs, downloaded if they aren't here.
    private func sources(of clip: MobileClip) async throws -> ClipSources {
        switch clip.kind {
        case .image: ClipSources(image: try await imageFile(of: clip), thumb: try await thumbnailFile(of: clip))
        case .file: ClipSources(files: try await files(of: clip))
        case .text, .richText: ClipSources()
        }
    }

    /// A password, secret or code: only on this device's clipboard, and gone after 90 seconds.
    func copySensitive(_ value: String, label: String = "Copied", source: String? = nil) {
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: value]],
                                      options: [.localOnly: true, .expirationDate: Date.now.addingTimeInterval(90)])
        RecentSites.record(source)
        show(label)
    }

    func show(_ message: String, for duration: Duration = .seconds(1.5), warning: Bool = false) {
        let shown = Notice(text: message, isWarning: warning)
        notice = shown
        Task { [weak self] in
            try? await Task.sleep(for: duration)
            if self?.notice == shown { self?.notice = nil }
        }
    }

    /// Something that didn't work, said once (not a sync problem: those are `errorMessage`).
    func warn(_ message: String) {
        show(message, for: .seconds(4), warning: true)
    }
}
