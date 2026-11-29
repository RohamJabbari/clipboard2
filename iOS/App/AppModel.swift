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
    private(set) var session: MobileSession?
    private(set) var isSyncing = false
    var errorMessage: String?
    /// A short confirmation ("Copied"), cleared after a moment.
    var notice: String?
    private var sync: MobileSync?
    /// The live sync while the app is in front (LiveSync).
    private var liveTask: Task<Void, Never>?
    private var isActive = false
    /// One sync at a time; a request meanwhile makes it run once more (nothing is skipped).
    private let syncs = CoalescingRunner()
    /// The APNs token and the session it was registered with.
    private var pushToken: String?
    private var registeredPush: (token: String, session: String)?

    /// Notifications about copies from other devices (Settings): off unregisters this device.
    var notifiesCopies: Bool = SharedContainer.defaults.object(forKey: AppModel.notifiesCopiesKey) as? Bool ?? true {
        didSet {
            SharedContainer.defaults.set(notifiesCopies, forKey: Self.notifiesCopiesKey)
            Task { await updatePush() }
        }
    }
    static let notifiesCopiesKey = "notifiesCopies"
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
    var needsPassword: Bool { session?.expired == true }
    /// Where new clips go: the personal space, or (signed out) a local-only placeholder that's
    /// moved into the personal space at sign-in.
    var personalSpaceId: String { session?.personalSpaceId ?? Self.localSpace }
    static let localSpace = MobileState.localSpaceId

    // MARK: Session

    private func adopt(_ session: MobileSession) {
        self.session = session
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

    func signIn(email: String, password: String) async throws {
        let api = MobileSync.liveAPI(token: "")
        let fresh = try await PasswordSignIn(api: api).signIn(email: email, password: password, deviceName: UIDevice.current.name)
        finishSignIn(fresh)
    }

    // MARK: Signing in without a password

    /// This iPhone asking a signed-in device to let it in (the number to show, and how it went).
    private(set) var deviceLogin: PasswordlessSignIn.Request?
    /// This iPhone recovering an account with its contacts (72 hours).
    private(set) var recovery: RecoveryProgress?
    private var deviceLoginTask: Task<Void, Never>?
    private var recoveryTask: Task<Void, Never>?

    private var passwordless: PasswordlessSignIn {
        PasswordlessSignIn(api: MobileSync.liveAPI(token: ""), deviceName: UIDevice.current.name)
    }

    /// Asks the account's signed-in devices; polls every 2 s until one answers or it expires.
    func startDeviceLogin(identifier: String, window: SessionWindow, acknowledgement: String) async throws {
        cancelDeviceLogin()
        let flow = passwordless
        let request = try await flow.requestAccess(identifier: identifier, window: window, acknowledgement: acknowledgement)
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

    /// Starts recovering with contacts. The wait survives quitting the app.
    func startRecovery(identifier: String, window: SessionWindow, acknowledgement: String) async throws {
        let pending = try await passwordless.startRecovery(identifier: identifier, window: window, acknowledgement: acknowledgement)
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
        vault.clear()
        store.update { state in
            for clip in state.clips { MobileStore.deleteFiles(of: clip) }
            state = MobileState()
        }
        SessionKeychain.clear()
        security.reset()
        liveTask?.cancel()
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
        try? await sync?.removePushToken()
        registeredPush = nil
        await sync?.signOut()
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

    /// Syncs now. While a sync runs, it runs once more afterwards instead (a clip added during a
    /// sync is pushed right after it, not at some later trigger); either way this returns once the
    /// sync that covers the call is done.
    func syncNow() async {
        guard !endIfOver(), sync != nil, firstSync == nil, session?.expired == false else { return }
        await syncs.run { [weak self] in
            guard let self, let sync = self.sync, self.firstSync == nil, self.session?.expired == false else { return }
            do {
                try await self.run(sync)
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    /// One sync. Copies that couldn't be sent to a contact or group are reported and dropped.
    /// Cancelling isn't an error.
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
        let failures = store.takeSendFailures(personalSpaceId: personalSpaceId)
        errorMessage = failures.isEmpty ? nil : failures.joined(separator: "\n")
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
        do {
            try await run(sync)
            firstSync = nil
        } catch {
            if session?.expired == true {
                firstSync = nil   // Copies asks to sign in again.
            } else {
                firstSync?.error = error.localizedDescription
            }
        }
    }

    /// Into the app without waiting; the next syncs carry on where this one stopped.
    func skipFirstSync() {
        firstSync = nil
        Task { await syncNow() }
        if isActive { startLive() }
    }

    /// In front (also at launch): sync now and stay in step (LiveSync) until the app leaves.
    func becameActive() {
        Task { await authLock.becameActive() }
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
        guard notifiesCopies else {
            guard registeredPush != nil else { return }
            try? await sync.removePushToken()
            registeredPush = nil
            return
        }
        let center = UNUserNotificationCenter.current()
        if await center.notificationSettings().authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
        }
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
        guard notifiesCopies, let sync, let current = session, !current.expired else { return }
        if let registeredPush, registeredPush.token == token, registeredPush.session == current.token { return }
        do {
            _ = try await sync.registerPushToken(token, environment: Self.apsEnvironment)
            registeredPush = (token, current.token)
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
            Task { await syncNow() }
        } catch {
            errorMessage = error.localizedDescription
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
            Task { await syncNow() }
        } catch {
            errorMessage = "Couldn't copy: \(error.localizedDescription)"
        }
    }

    func imageFile(of clip: MobileClip) async throws -> URL {
        if let local = clip.localImage { return SharedContainer.blobsDirectory.appending(path: local) }
        guard let blob = clip.payload.imageBlob, let sync else { throw CocoaError(.fileNoSuchFile) }
        return try await sync.downloadBlob(blob, spaceId: clip.spaceId)
    }

    /// The clip's files under their names, downloaded if needed.
    func files(of clip: MobileClip) async throws -> [URL] {
        if let local = clip.localFiles {
            return local.map { SharedContainer.filesDirectory.appending(path: $0.path) }
        }
        guard let blobs = clip.payload.fileBlobs, let sync else { return [] }
        let folder = FileManager.default.temporaryDirectory.appending(path: clip.id, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var urls: [URL] = []
        for blob in blobs {
            let cached = try await sync.downloadBlob(blob.blob, spaceId: clip.spaceId)
            let name = URL(filePath: blob.localName).lastPathComponent
            let named = folder.appending(path: name.isEmpty ? blob.blob : name)
            try? FileManager.default.removeItem(at: named)
            try FileManager.default.copyItem(at: cached, to: named)
            urls.append(named)
        }
        return urls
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
    func send(_ clip: MobileClip, to targets: [SendTarget]) async {
        guard !targets.isEmpty else { return }
        do {
            let sources = try await sources(of: clip)
            let source = SaveOptions(save: clip.isSaved, label: clip.payload.label)
            for target in targets {
                let options = Destinations.sendOptions(for: target.space, source: source)
                store.add(try ClipImporter.copy(clip, toSpace: target.id, options: options, sources: sources), options: options)
            }
            show(Destinations.sentText(to: targets.map(\.name)))
            Task { await syncNow() }
        } catch {
            errorMessage = "Couldn't send: \(error.localizedDescription)"
        }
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

    private func show(_ message: String, for duration: Duration = .seconds(1.5)) {
        notice = message
        Task { [weak self] in
            try? await Task.sleep(for: duration)
            if self?.notice == message { self?.notice = nil }
        }
    }
}
