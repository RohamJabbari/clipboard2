import AppKit
import SwiftData
import Observation
import KeyboardShortcuts

extension KeyboardShortcuts.Name {
    static let toggleQuickPanel = Self("toggleQuickPanel", default: .init(.v, modifiers: [.command, .shift]))
    static let selectionActions = Self("selectionActions", default: .init(.k, modifiers: [.command, .option]))
    static let captureText = Self("captureText", default: .init(.two, modifiers: [.command, .shift, .option]))
    static let pasteAsText = Self("pasteAsText", default: .init(.v, modifiers: [.command, .shift, .option]))
    /// Sends wait a few seconds with Undo and hold back anything that looks like a password.
    static let sendToGroup = Self("sendToGroup", default: .init(.c, modifiers: [.command, .option]))
    static let pasteFromGroup = Self("pasteFromGroup", default: .init(.v, modifiers: [.command, .option]))
}

/// Owns every long-lived service. Created once at launch and injected into SwiftUI via `.environment`.
@Observable
final class AppEnvironment {
    static let shared = AppEnvironment()

    static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    let prefs: Preferences
    let container: ModelContainer
    let blobs: BlobStore
    let store: ClipStore
    let appTracker: FrontmostAppTracker
    let monitor: ClipboardMonitor
    let paste: PasteService
    let snippets: SnippetStore
    let secrets: SecretStore
    let slots: QuickSlots
    let authenticators: AuthenticatorStore
    /// Auth's origins: sites edited by hand, with notes and documents (docs/features/auth-autofill.md → Origins).
    let origins: OriginStore
    let sync: SyncAccount
    /// Sleep, network changes and App Nap, for the live sync.
    let syncLiveness: SyncLiveness
    /// System notifications for what syncs bring (docs/features/notifications-contacts.md).
    let notifications: NotificationHub
    /// Codes from email accounts (docs/features/auth-autofill.md, phase 4). Never synced.
    let emailCodes: EmailCodeCenter
    /// Codes from the texts this Mac receives; they join the email codes.
    let messagesCodes: MessagesCodeReader
    let claudeAccount = SubscriptionAccount(cli: .claude)
    let chatGPTAccount = SubscriptionAccount(cli: .codex)
    let updates = UpdateController()
    let modelCatalog = AIModelCatalog()
    /// Personal info cards (Auth → Me): this Mac only, not synced.
    let cards = PersonalCardStore()

    @ObservationIgnored private(set) lazy var panel = QuickPanelController(env: self)
    @ObservationIgnored private let permissionsWindow = PermissionsWindowController()
    /// Approving Origin sign-ins on other devices (docs/features/origin-identity.md).
    let originApprovals = OriginApprovals.shared
    @ObservationIgnored private var originApprovalWindow: OriginApprovalWindowController?
    @ObservationIgnored private var deviceRequestWindow: DeviceRequestWindowController?

    @ObservationIgnored private var maintenanceTimer: Timer?
    @ObservationIgnored private lazy var serviceProvider = ServiceProvider(env: self)
    @ObservationIgnored private(set) lazy var contextMenu = ContextMenuController(env: self)
    @ObservationIgnored private(set) lazy var textFieldWatcher = TextFieldWatcher()
    @ObservationIgnored private(set) lazy var pasteIcon = PasteIconController(env: self)
    /// Offers to save logins whose password was pasted (docs/features/auth-autofill.md → Saving logins).
    @ObservationIgnored private(set) lazy var loginSaver = LoginSaveWatcher(env: self)
    /// Settings → Auth → Import: watching for an export, its review list, the Trash's Undo.
    @ObservationIgnored private(set) lazy var passwordImport = PasswordImportCenter(sink: secrets, authenticators: authenticators)
    @ObservationIgnored private var maintenanceRuns = 0
    /// On-device text recognition for image items (search finds screenshots by their words).
    @ObservationIgnored private(set) lazy var imageText = ImageTextIndexer(store: store, blobs: blobs)
    #if DEBUG
    @ObservationIgnored private var stressMonitor: ClipboardMonitor?
    #endif
    /// Paste from group waiting for an item to finish downloading; the shortcut again cancels it.
    @ObservationIgnored private var groupPasteWait: Task<Void, Never>?

    /// Why the history database couldn't be opened. While set, the app runs on an empty
    /// in-memory store and never captures, sweeps files or syncs, so nothing on disk is touched.
    let storeOpenError: String?

    private init() {
        prefs = Preferences(defaults: .standard)
        blobs = BlobStore(directory: AppPaths.blobsDirectory)
        let opened = Self.openContainer(url: AppPaths.storeURL)
        container = opened.container
        storeOpenError = opened.error
        store = ClipStore(context: container.mainContext, blobs: blobs)
        appTracker = FrontmostAppTracker()
        monitor = ClipboardMonitor(store: store, prefs: prefs, tracker: appTracker, blobs: blobs)
        paste = PasteService(store: store, prefs: prefs, tracker: appTracker)
        snippets = SnippetStore(context: container.mainContext)
        // AutoFill builds: secrets and authenticators move to the shared Keychain first.
        if !Self.isRunningTests { KeychainLocation.prepare() }
        secrets = SecretStore(prefs: prefs)
        // Tests never see a Touch ID sheet: opening Auth (and every other prompt) is answered yes.
        if Self.isRunningTests { secrets.evaluator = { _ in true } }
        slots = QuickSlots(defaults: .standard, store: store, snippets: snippets, secrets: secrets)
        // Tests never touch the login keychain's authenticators.
        authenticators = AuthenticatorStore(backing: Self.isRunningTests ? MemoryAuthenticatorBacking() : KeychainAuthenticatorBacking())
        origins = Self.isRunningTests
            ? OriginStore(backing: MemoryOriginBacking(), documents: MemoryDocumentVault())
            : OriginStore(backing: KeychainOriginBacking(), documents: EncryptedFileDocumentVault.standard())
        sync = SyncAccount(prefs: prefs, context: container.mainContext, store: store, snippets: snippets, secrets: secrets,
                           authenticators: authenticators)
        sync.origins = origins
        syncLiveness = SyncLiveness(sync: sync)
        notifications = NotificationHub(prefs: prefs)
        sync.notifications = notifications
        // Tests never touch the Keychain or any mail account.
        emailCodes = EmailCodeCenter(vault: Self.isRunningTests ? MemoryEmailVault() : KeychainEmailVault())
        messagesCodes = MessagesCodeReader(center: emailCodes)
    }

    /// Every persisted model (the newest store version); tests build in-memory containers from it.
    static let schema = Schema(versionedSchema: StoreSchemaV6.self)

    /// Opens the store with the migration plan. Stores from before the versioned schema (older
    /// than 1.3.0) match no version, so they get the automatic lightweight migration they always
    /// had. If neither works, an in-memory store and the error, never a wiped history.
    static func openContainer(url: URL) -> (container: ModelContainer, error: String?) {
        let schema = Self.schema
        let configuration = ModelConfiguration(schema: schema, url: url)
        do {
            return (try ModelContainer(for: schema, migrationPlan: StoreMigrationPlan.self, configurations: configuration), nil)
        } catch {
            Log.store.error("Opening the store with the migration plan failed: \(error.localizedDescription, privacy: .public)")
        }
        do {
            return (try ModelContainer(for: schema, configurations: configuration), nil)
        } catch {
            Log.store.error("Failed to open store at \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public). Running without history.")
            do {
                let memory = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true))
                return (memory, error.localizedDescription)
            } catch {
                fatalError("SwiftData is unavailable: \(error)")
            }
        }
    }

    /// The history couldn't be opened: say so instead of quietly starting over.
    private func showStoreOpenError(_ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Clipboard2 Can't Open Your History"
        alert.informativeText = "Your history, images and files are untouched, but Clipboard2 won't record or sync anything until it can open them. Quit and open Clipboard2 again; if this keeps happening, restart your Mac or contact support.\n\n\(message)"
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Continue Without History")
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn { NSApp.terminate(nil) }
    }

    // MARK: Lifecycle

    func start() {
        updates.start()
        monitor.shouldDiscard = { [weak self] capture in
            guard let self, capture.kind.isTextual else { return false }
            return OTPAuthURI.isSecretLink(capture.text) || self.secrets.valueHashes.contains(capture.hash)
        }
        monitor.onCapture = { [weak self] item in
            self?.sync.capturedLocally()
            self?.imageText.enqueue(item)
            RoozOffer.offer(for: item)
        }
        monitor.onAuthenticatorLink = { [weak self] link in self?.authenticatorLinkFound(link, inImage: false) }
        imageText.onAuthenticatorLink = { [weak self] link in self?.authenticatorLinkFound(link, inImage: true) }
        authenticators.onChange = { [weak self] in self?.sync.localChange() }
        origins.onChange = { [weak self] in self?.sync.localChange() }
        // Decrypted copies opened or pasted last time.
        OriginDocumentFiles.removeAll()
        paste.onPaste = { [weak self] in self?.sync.reportActivity() }
        secrets.onChange = { [weak self] in
            guard let self else { return }
            self.removeHistoryCopiesOfSecrets()
            self.updateAutoFill()
            self.sync.localChange()
        }
        authenticators.onReload = { [weak self] in self?.updateAutoFill() }
        removeHistoryCopiesOfSecrets()
        updateAutoFill()
        store.onCommit = { [weak self] in self?.sync.localChange() }
        snippets.onCommit = { [weak self] in self?.sync.localChange() }
        // Retention only stops tracking items (ClipStore drops their sync metadata itself), so
        // they're never deleted on other devices.
        restoreSendToGroupDefault()
        sync.onSessionChange = { [weak self] active in
            self?.setSendToGroupShortcut(active: active)
            self?.syncLiveness.setSignedIn(active)
            // Signing out of Clipboard2 ends its Origin sign-in too.
            if !active { Task { await self?.originApprovals.forget() } }
        }
        syncLiveness.start()
        sync.onItemSentHere = { device in HUD.show("Sent from \(device)", symbol: "arrow.down.circle.fill") }
        sync.onSecurityAlert = { [weak self] text in self?.notifications.postSecurityAlert(text) }
        // System notifications; the HUD bubbles for contacts only when they're off or not allowed.
        notifications.poster = SystemNotifier(onOpen: { [weak self] target in self?.open(target) },
                                              onCopy: { [weak self] target in self?.copy(target) })
        notifications.showing = { [weak self] in
            guard let self, self.panel.isVisible else { return nil }
            return self.panel.model.arrivalPlaceShown
        }
        Task { await notifications.refreshPermission() }
        if !Self.isRunningTests {
            originApprovalWindow = OriginApprovalWindowController(approvals: originApprovals, notifications: notifications)
            originApprovals.start()
            deviceRequestWindow = DeviceRequestWindowController(sync: sync, notifications: notifications)
        }
        emailCodes.onNewCode = { [weak self] code in
            guard let self else { return }
            self.notifications.deliver([NotificationDiff.codeEvent(code, detail: self.emailCodes.detail(of: code),
                                                                   showingCode: self.emailCodes.showsCodeInNotification)])
        }
        emailCodes.onAccountsChanged = { [weak self] in self?.updateTextFieldIcons() }
        emailCodes.start()
        if !Self.isRunningTests { messagesCodes.start() }
        applyAppearance()
        if let storeOpenError {
            // On the stand-in store: no capture, no sync, no sweeps (they'd delete every file).
            DispatchQueue.main.async { [weak self] in self?.showStoreOpenError(storeOpenError) }
        } else {
            sync.start()
            migrateDedupeIfNeeded()
            monitor.start()
            runMaintenance()
        }

        // Every minute so short expiry times (15 min, 1 h) are honoured promptly; the work is a
        // single indexed fetch when nothing has expired.
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.runMaintenance() }
        }
        timer.tolerance = 15
        RunLoop.main.add(timer, forMode: .common)
        maintenanceTimer = timer

        KeyboardShortcuts.onKeyDown(for: .toggleQuickPanel) { [weak self] in
            self?.panel.toggle()
        }
        // Key-up, so the user's ⌥⌘ are released before we send ⌘C to the other app.
        KeyboardShortcuts.onKeyUp(for: .selectionActions) { [weak self] in
            self?.showSelectionActions()
        }
        // v1.0 shipped ⇧⌘2 as the default, which collides with a common screenshot remap.
        if KeyboardShortcuts.getShortcut(for: .captureText) == .init(.two, modifiers: [.command, .shift]) {
            KeyboardShortcuts.setShortcut(.init(.two, modifiers: [.command, .shift, .option]), for: .captureText)
        }
        KeyboardShortcuts.onKeyUp(for: .captureText) { [weak self] in
            self?.captureScreenText()
        }
        KeyboardShortcuts.onKeyUp(for: .pasteAsText) { [weak self] in
            self?.pasteClipboardAsText()
        }

        contextMenu.update()
        updateTextFieldIcons()
        // Build and render the quick panel once, off screen, so the first ⇧⌘V has nothing to set up.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.panel.warmUp() }
        Task {
            await claudeAccount.refresh()
            await chatGPTAccount.refresh()
        }
        NSApp.servicesProvider = serviceProvider
        NSUpdateDynamicServices()
        for (index, name) in KeyboardShortcuts.Name.quickSlots.enumerated() {
            KeyboardShortcuts.onKeyDown(for: name) { [weak self] in
                self?.pasteSlot(index + 1)
            }
        }
        paste.onAccessibilityMissing = { [weak self] in
            self?.showPermissions()
        }

        if !prefs.hasLaunchedBefore {
            prefs.hasLaunchedBefore = true
            LoginItem.setEnabled(true)
        }
        // First launch after install: the welcome, then the permissions.
        if !prefs.hasShownPermissions {
            prefs.hasShownPermissions = true
            permissionsWindow.show(welcome: true)
        }
    }

    /// The signed-in account behind a subscription provider, if it is one.
    func account(for provider: AIProviderKind) -> SubscriptionAccount? {
        switch provider {
        case .claudeCode: claudeAccount
        case .chatGPT: chatGPTAccount
        default: nil
        }
    }

    /// Whether the chosen AI provider can actually be used right now.
    var isAIReady: Bool {
        let provider = prefs.aiProvider
        if let account = account(for: provider) { return account.isSignedIn }
        return !provider.requiresAPIKey || provider.apiKey != nil
    }

    func showPermissions() {
        permissionsWindow.show()
    }

    /// One-time: re-hash existing history with the current rules and merge duplicates.
    private func migrateDedupeIfNeeded() {
        let currentVersion = 2
        guard prefs.dedupeVersion < currentVersion else { return }
        let images = store.allItems().compactMap { item -> (id: UUID, url: URL)? in
            guard item.kind == .image, let file = item.imageFile else { return nil }
            return (item.id, blobs.url(for: file))
        }
        Task {
            let hashes = await DedupeMigration.pixelHashes(for: images)
            store.applyHashes(images: hashes)
            store.mergeDuplicates()
            prefs.dedupeVersion = currentVersion
        }
    }

    /// "Remove history copies of saved secrets", within each space.
    private func removeHistoryCopiesOfSecrets() {
        for space in secrets.spaceIDs {
            store.removeUnpinned(matching: secrets.valueHashes(inSpace: space), inSpace: space)
        }
    }

    /// System AutoFill's list and identities (no-op without CLIPBOARD2_AUTOFILL=1). Not in tests.
    private func updateAutoFill() {
        guard !Self.isRunningTests else { return }
        AutoFillIdentities.update(secrets: secrets.secrets, authenticators: authenticators.items)
    }

    func runMaintenance() {
        contextMenu.update()   // starts the right-click tap once Accessibility is granted
        updateTextFieldIcons()   // and the text field icons
        AutoFillIdentities.checkEnabled()   // re-registers once it's turned on in System Settings
        guard storeOpenError == nil else { return }
        store.enforceRetention(maxItems: prefs.maxItems, maxAge: prefs.maxAge)
        // Sync polls on its own cadence (heads every 2 s / 10 s; see SyncConfig).
        if maintenanceRuns > 0 { imageText.scheduleBacklog() }   // older images; not during launch
        maintenanceRuns &+= 1
        if maintenanceRuns % 30 == 1 {   // directory scans: every ~30 min
            store.removeOrphanedBlobs()
            store.removeOrphanedSyncedFiles()
        }
    }

    // MARK: Icons in other apps' text fields

    /// Watches other apps' text fields while Accessibility is allowed and an icon that needs it is
    /// on, or an email account is set up (a focused one-time-code field makes it look faster).
    func updateTextFieldIcons() {
        let watchesCodes = !emailCodes.accounts.isEmpty
        guard prefs.pasteIcon || watchesCodes || prefs.offerToSavePasswords, AXPermission.isTrusted else {
            textFieldWatcher.stop()
            loginSaver.stop()
            pasteIcon.hide()
            emailCodes.setCodeFieldFocused(false)
            return
        }
        if !prefs.pasteIcon { pasteIcon.hide() }
        if prefs.offerToSavePasswords {
            loginSaver.start()
            paste.willPostPaste = { [weak self] in self?.loginSaver.willPostPaste() }
        } else {
            loginSaver.stop()
            paste.willPostPaste = nil
        }
        textFieldWatcher.onChange = { [weak self] field in self?.textFieldChanged(field) }
        textFieldWatcher.detectsCodeFields = watchesCodes
        textFieldWatcher.onCodeFieldChange = { [weak self] isCode in self?.emailCodes.setCodeFieldFocused(isCode) }
        textFieldWatcher.start()
    }

    /// A focused field gets the paste icon; a password field is watched for pastes.
    private func textFieldChanged(_ field: TextFieldWatcher.Field?) {
        if prefs.offerToSavePasswords { loginSaver.fieldChanged(field) }
        guard prefs.pasteIcon else { return }
        pasteIcon.update(field.flatMap { isTextIconHidden(in: $0.app, hiddenApps: prefs.pasteIconHiddenApps) ? nil : $0 })
    }

    /// Never while the quick panel is open, in apps the user hid that icon in, or in apps whose
    /// copies aren't recorded (password managers).
    private func isTextIconHidden(in app: NSRunningApplication, hiddenApps: [AppRef]) -> Bool {
        guard !panel.isVisible, let bundleID = app.bundleIdentifier else { return true }
        return hiddenApps.contains { $0.bundleID == bundleID }
            || prefs.ignoredApps.contains { $0.bundleID == bundleID }
    }

    func applyAppearance() {
        NSApp.appearance = prefs.appearance.nsAppearance
    }

    // MARK: Shared paste flows (quick panel, popover and global slot shortcuts)

    func pasteSnippet(_ snippet: Snippet, values: [String: String], into target: NSRunningApplication?) {
        let expansion = SnippetExpander.expand(
            snippet.body,
            values: values,
            clipboard: NSPasteboard.general.string(forType: .string)
        )
        paste.paste(text: expansion.text, into: target, cursorOffsetFromEnd: expansion.cursorOffsetFromEnd)
    }

    /// Touch ID (unless Auth is open, or a shortcut asked in the last 10 minutes), then a concealed
    /// paste that clears itself.
    func pasteSecret(_ ref: SecretRef, into target: NSRunningApplication?) {
        Task {
            guard let value = await secrets.reveal(ref, reason: "paste “\(ref.name)”", use: .shortcut) else { return }
            paste.pasteSecret(value, into: target ?? appTracker.targetApp, clearAfter: prefs.secretClearSeconds)
        }
    }

    func copySecret(_ ref: SecretRef) {
        Task {
            guard let value = await secrets.reveal(ref, reason: "copy “\(ref.name)”", use: .shortcut) else { return }
            paste.writeSecret(value, clearAfter: prefs.secretClearSeconds)
        }
    }

    // MARK: Authenticators

    /// A copied `otpauth://` link or a QR code in a copied image: offered as Add to Authenticator
    /// at the top of All (never stored as history).
    func authenticatorLinkFound(_ link: String, inImage: Bool) {
        switch OTPAuthURI.parse(link) {
        case .success(let account):
            if authenticators.owned.contains(where: { $0.secret == account.secret && $0.account == account.account }) {
                HUD.show("Already in your authenticators", symbol: "checkmark.shield.fill")
                return
            }
            authenticators.suggestion = account
            HUD.show(inImage ? "Authenticator QR code found" : "Authenticator link copied", symbol: "lock.shield.fill",
                     duration: .seconds(2.5))
        case .failure(let error):
            HUD.show(error.message, symbol: "exclamationmark.shield.fill", duration: .seconds(3.5))
        }
    }

    /// The code goes out marked concealed and transient (no clipboard manager records it) and is
    /// cleared again after 30 s, like a secret.
    static let codeClearSeconds = 30

    func pasteCode(_ code: String, into target: NSRunningApplication?) {
        paste.pasteSecret(code, into: target ?? appTracker.targetApp, clearAfter: Self.codeClearSeconds)
    }

    func copyCode(_ code: String) {
        paste.writeSecret(code, clearAfter: Self.codeClearSeconds)
    }

    // MARK: Actions on selected text (⌥⌘K and Services menu)

    /// Copies the selection in the frontmost app, restores the clipboard, and opens the action
    /// menu for that text. The temporary copy is never recorded in history.
    func showSelectionActions() {
        guard AXPermission.isTrusted else {
            showPermissions()
            return
        }
        let target = appTracker.targetApp
        Task {
            monitor.isSuspended = true
            let saved = paste.snapshot()
            let text = await paste.copySelectedText()
            paste.restore(saved)
            monitor.acknowledgeCurrentChange()
            monitor.isSuspended = false
            guard let text else {
                NSSound.beep()
                return
            }
            panel.showForSelection(text, target: target)
        }
    }

    // MARK: Send selection to the default group

    @ObservationIgnored private var sendToGroupRegistered = false

    /// The group shortcuts (send is ⌥⌘C; paste is ⌥⌘V) take keys other apps use, so
    /// they're registered only while a sync session exists.
    private func setSendToGroupShortcut(active: Bool) {
        guard active != sendToGroupRegistered else { return }
        sendToGroupRegistered = active
        if active {
            KeyboardShortcuts.onKeyUp(for: .sendToGroup) { [weak self] in
                self?.sendSelectionToGroup()
            }
            KeyboardShortcuts.onKeyUp(for: .pasteFromGroup) { [weak self] in
                self?.pasteFromDefaultGroup()
            }
        } else {
            KeyboardShortcuts.removeHandler(for: .sendToGroup)
            KeyboardShortcuts.removeHandler(for: .pasteFromGroup)
        }
    }

    /// Pastes the newest item of the default group. Fetches first (briefly), so something a group
    /// member just sent is pasted; if the server is slow or unreachable, the newest known one is.
    /// An item still downloading (a big file) is waited for, with its progress in a HUD.
    func pasteFromDefaultGroup() {
        guard sync.isSignedIn, let group = sync.defaultGroup else {
            SettingsOpener.open(tab: .sync)
            return
        }
        if let waiting = groupPasteWait {
            waiting.cancel()
            groupPasteWait = nil
            HUD.show("Paste cancelled", symbol: "xmark.circle.fill")
            return
        }
        let target = appTracker.targetApp
        groupPasteWait = Task {
            defer { groupPasteWait = nil }
            await sync.syncAndWait(timeout: .milliseconds(1500))
            guard !Task.isCancelled else { return }
            if let download = sync.downloads.first(where: { $0.spaceId == group.id }) {
                guard let item = await waitForDownload(download), !Task.isCancelled else { return }
                if let target, NSWorkspace.shared.frontmostApplication != target {
                    // The user moved on while it downloaded: don't paste into whatever is in front now.
                    paste.copy(item)
                    HUD.show("Ready — press ⌘V to paste", symbol: "doc.on.clipboard.fill", duration: .seconds(2.5))
                } else {
                    HUD.hide()
                    paste.paste(item, into: target)
                }
                return
            }
            guard let item = store.items(inSpace: group.id).first else {
                HUD.show("Nothing in \(group.name) yet", symbol: "person.2")
                return
            }
            paste.paste(item, into: target)
        }
    }

    /// Shows the download's progress until it ends; the item, or nil when it failed or was cancelled.
    private func waitForDownload(_ download: IncomingDownload) async -> ClipItem? {
        let progress = HUDProgress(title: "Downloading \(download.name)")
        var shown = false
        while !Task.isCancelled, let current = sync.downloads.first(where: { $0.id == download.id }) {
            progress.fraction = current.fraction
            progress.detail = current.progressText
            if !shown {
                HUD.show(progress: progress)
                shown = true
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard !Task.isCancelled else { return nil }
        // Applied in the same main-actor turn the download ended, so it's in the store by now.
        guard let item = store.item(withID: download.id) else {
            HUD.show("Couldn't download \(download.name)", symbol: "exclamationmark.triangle.fill", duration: .seconds(2.5))
            return nil
        }
        return item
    }

    /// Copies the selection in the frontmost app (text, rich text, images or files) and stores it
    /// as history in the default sync group: after a short countdown with Undo, and never at once
    /// for text that looks like a password or key. Without a default group it opens Settings → Sync.
    func sendSelectionToGroup() {
        guard sync.isSignedIn, let group = sync.defaultGroup else {
            SettingsOpener.open(tab: .sync)
            return
        }
        guard group.canSend else {
            NSSound.beep()
            HUD.show("You can't send to \(group.name)", symbol: "person.2.slash", duration: .seconds(2.5))
            return
        }
        guard AXPermission.isTrusted else {
            showPermissions()
            return
        }
        let source = appTracker.targetApp.flatMap(FrontmostAppTracker.ref(for:))
        Task {
            monitor.isSuspended = true
            let saved = paste.snapshot()
            let raw = await paste.copySelection(source: source)
            paste.restore(saved)
            monitor.acknowledgeCurrentChange()
            monitor.isSuspended = false
            guard let raw, let capture = await CaptureProcessor.process(raw, blobs: store.blobs) else {
                NSSound.beep()
                return
            }
            let discard = { [store] in
                store.blobs.delete(capture.imageFile)
                store.blobs.delete(capture.thumbnailFile)
            }
            if monitor.shouldDiscard?(capture) == true || (capture.kind.isTextual && capture.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                // A saved secret (or blank text) never goes to a group this way.
                discard()
                NSSound.beep()
                return
            }
            if capture.kind == .file, let problem = SyncEngine.groupShareProblem(fileURLs: capture.fileURLs) {
                NSSound.beep()
                HUD.show(problem, symbol: "exclamationmark.triangle.fill", duration: .seconds(3.5))
                return
            }
            if prefs.blockSensitiveGroupSends, capture.kind.isTextual, let kind = SensitiveText.detect(capture.text) {
                GroupSendToast.blocked(kind, group: group,
                                       sendAnyway: { [weak self] in self?.commitGroupSend(capture, to: group) },
                                       saveAsSecret: { [weak self] in self?.saveSelectionAsSecret(capture, kind: kind) },
                                       dismissed: discard)
                return
            }
            guard prefs.confirmGroupSends else {
                commitGroupSend(capture, to: group)
                return
            }
            GroupSendToast.confirm(group: group, preview: capture.preview.isEmpty ? capture.kind.displayName : capture.preview,
                                   send: { [weak self] in self?.commitGroupSend(capture, to: group) },
                                   undo: discard)
        }
    }

    /// Stores the capture in the group and confirms, with Remove unless it was already there.
    private func commitGroupSend(_ capture: ProcessedCapture, to group: SyncGroup) {
        let existed = store.item(withHash: capture.hash, inSpace: group.id) != nil
        let item = store.ingest(capture, spaceID: group.id)
        sync.syncNow()
        GroupSendToast.sent(group: group, remove: existed ? nil : { [weak self] in
            guard let self else { return }
            store.delete(item)
            sync.syncNow()
            HUD.show("Removed from \(group.name)", symbol: "arrow.uturn.backward.circle.fill")
        })
    }

    /// "Save as Secret" from the blocked toast: into the Keychain, never into history or a group.
    private func saveSelectionAsSecret(_ capture: ProcessedCapture, kind: SensitiveText.Kind) {
        let name = capture.source.map { "\(kind.shortName) from \($0.name)" } ?? kind.shortName
        if secrets.add(name: name, value: capture.text) != nil {
            HUD.show("Saved as secret “\(name)”", symbol: "key.fill")
        } else {
            HUD.show("Couldn't save to the Keychain", symbol: "exclamationmark.triangle.fill")
        }
    }

    /// 1.3–1.9 cleared ⌥⌘C for every install, which KeyboardShortcuts stores as "no shortcut", so
    /// the default doesn't come back by itself. Put it back once, keeping any shortcut someone chose.
    private func restoreSendToGroupDefault() {
        guard !prefs.restoredSendToGroupDefault else { return }
        prefs.restoredSendToGroupDefault = true
        if KeyboardShortcuts.getShortcut(for: .sendToGroup) == nil {
            KeyboardShortcuts.setShortcut(.init(.c, modifiers: [.command, .option]), for: .sendToGroup)
        }
    }

    // MARK: Text from screen

    /// Screenshot a region, recognise its text on-device, paste it at the cursor and keep it
    /// in history.
    func captureScreenText() {
        let target = appTracker.targetApp
        Task {
            guard await ScreenRecordingPermission.check() else {
                // Shows the system prompt (first time) and adds Clipboard2 to Screen Recording settings.
                if !CGRequestScreenCaptureAccess() {
                    showScreenRecordingHelp()
                }
                return
            }
            // Capture to the clipboard (a file capture shows the floating thumbnail and the
            // image ends up being used instead of its text), then put the old clipboard back.
            monitor.isSuspended = true
            let saved = paste.snapshot()
            let image = await ScreenTextCapture.captureRegionToClipboard()
            paste.restore(saved)
            monitor.acknowledgeCurrentChange()
            monitor.isSuspended = false
            guard let image else { return }        // cancelled with Esc
            let text = (try? await ScreenTextCapture.recognizeText(in: image)) ?? ""
            guard !text.isEmpty else {
                NSSound.beep()
                return
            }
            let source = AppRef(bundleID: Bundle.main.bundleIdentifier ?? "at.softmaze.Clippy", name: "Text from Screen")
            store.ingest(.text(text, source: source))
            pasteKeepingClipboard(text, into: target)
        }
    }

    private func showScreenRecordingHelp() {
        let alert = NSAlert()
        alert.messageText = "Allow Clipboard2 to Read Text from the Screen"
        alert.informativeText = "Turn on Clipboard2 in System Settings → Privacy & Security → Screen & System Audio Recording, then try again. Screenshots are processed on this Mac and deleted immediately."
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Paste as text (⌥⇧⌘V)

    /// Text on the clipboard → pasted as plain text. An image (screenshot, copied picture or image
    /// file) → its text is recognised on-device and pasted. The clipboard is restored afterwards.
    func pasteClipboardAsText() {
        let pasteboard = NSPasteboard.general
        let target = appTracker.targetApp
        guard let image = ClipboardImage.current(in: pasteboard) else {
            if let string = pasteboard.string(forType: .string), !string.isEmpty {
                pasteKeepingClipboard(string, into: target)
            } else {
                NSSound.beep()
            }
            return
        }
        Task {
            let text = (try? await ScreenTextCapture.recognizeText(in: image)) ?? ""
            guard !text.isEmpty else {
                NSSound.beep()
                return
            }
            let source = AppRef(bundleID: Bundle.main.bundleIdentifier ?? "at.softmaze.Clippy", name: "Text from Image")
            store.ingest(.text(text, source: source))
            pasteKeepingClipboard(text, into: target)
        }
    }

    private func pasteKeepingClipboard(_ text: String, into target: NSRunningApplication?) {
        paste.pastePreservingClipboard(text: text, into: target) { [weak self] in
            self?.monitor.acknowledgeCurrentChange()
        }
    }

    /// Services menu entry point: the system hands us the selected text directly.
    func showSelectionActions(text: String) {
        panel.showForSelection(text, target: appTracker.targetApp)
    }

    /// Global quick-slot shortcut: paste straight into the frontmost app.
    func pasteSlot(_ number: Int) {
        guard let entry = slots.entry(for: number) else {
            NSSound.beep()
            return
        }
        let target = appTracker.targetApp
        switch entry {
        case .clip(let item):
            paste.paste(item, into: target)
        case .snippet(let snippet):
            if SnippetExpander.customFields(in: snippet.body).isEmpty {
                pasteSnippet(snippet, values: [:], into: target)
            } else {
                panel.show { [weak self] in self?.panel.model.activate(entry) }
            }
        case .secret(let ref):
            pasteSecret(ref, into: target)
        case .folder, .authenticator, .authenticatorSuggestion, .emailCode:
            NSSound.beep()   // slots never hold folders or authenticators
        }
    }

    func showQuickPanel() {
        panel.show()
    }

    /// A notification was clicked: the panel, at what it was about.
    func open(_ target: NotificationTarget) {
        switch target {
        case .originRequest: originApprovalWindow?.open()
        case .deviceRequest: deviceRequestWindow?.open()
        case .syncSettings: SettingsOpener.open(tab: .sync)
        default: panel.show { [weak self] in self?.panel.model.reveal(target) }
        }
    }

    /// A notification's Copy: a code as a code (cleared after a while, never in history), a clip as
    /// the panel copies it. Anything else, or a clip that's gone, opens instead.
    func copy(_ target: NotificationTarget) {
        if case .emailCode(let id) = target, let code = emailCodes.code(id: id) {
            AuthSourceUsage.shared.record(code.authSource)
            copyCode(code.code)
            HUD.show("Code copied", symbol: "doc.on.doc.fill")
            return
        }
        guard let entryID = target.entryID, entryID.hasPrefix("c-"), let id = UUID(uuidString: String(entryID.dropFirst(2))),
              let item = store.item(withID: id) else { return open(target) }
        paste.copy(item)
        HUD.show("Copied", symbol: "doc.on.doc.fill")
    }

    func handle(url: URL) {
        // "clipboard2test" is this build flavour's own scheme, so links don't land in the released app.
        guard ["clipboard2", "clippy", "clipboard2test"].contains(url.scheme) else { return }
        switch url.host() {
        case "settings":
            // clipboard2://settings?tab=history opens a specific tab.
            let tab = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first { $0.name == "tab" }?.value.flatMap(SettingsTab.init(stored:))
            SettingsOpener.open(tab: tab)
        case "panel":
            #if DEBUG
            // Debug aid: clipboard2://panel?origin=left opens from that edge (and keeps it).
            if let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "origin" })?.value,
               let origin = PanelOrigin(rawValue: raw) {
                prefs.panelOrigin = origin
            }
            // …&action=open / close / toggle (default), like pressing the shortcut.
            let action = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "action" })?.value
            switch action {
            case "close": panel.close(); return
            case "open": if panel.isVisible { return }
            default: if panel.isVisible { panel.close(); return }
            }
            #endif
            panel.show()
        case "accessibility", "permissions": showPermissions()
        #if DEBUG
        case "stress":
            // Debug aid: drives the capture pipeline through a private pasteboard, so memory can
            // be measured without touching the user's real clipboard.
            let count = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "count" }?.value.flatMap(Int.init) ?? 300
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("at.softmaze.clippy.stress"))
            let monitor = ClipboardMonitor(store: store, prefs: prefs, tracker: appTracker, blobs: blobs, pasteboard: pasteboard)
            stressMonitor = monitor
            monitor.start()
            Task {
                for i in 0..<count {
                    pasteboard.clearContents()
                    pasteboard.setString("stress \(i) " + String(repeating: "x", count: 300), forType: .string)
                    try? await Task.sleep(for: .milliseconds(550))
                }
                monitor.stop()
                stressMonitor = nil
                Log.app.notice("stress done: \(count) writes, store has \(self.store.count()) items")
            }
        case "check-updates":
            updates.checkForUpdates()
        case "welcome":
            // Debug aid: the first-run window, welcome step first.
            permissionsWindow.show(welcome: true)
        case "group-toast":
            // Debug aid: clipboard2://group-toast?state=pending|blocked|sent shows the toast with
            // inert buttons, so it can be reviewed without sending anything to a real group.
            let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value
            let group = SyncGroup(id: "preview", name: "Team", isOwner: true, memberCount: 4)
            switch state {
            case "blocked": GroupSendToast.blocked(.apiKey, group: group, sendAnyway: {}, saveAsSecret: {}, dismissed: {})
            case "sent": GroupSendToast.sent(group: group, remove: {})
            default: GroupSendToast.confirm(group: group, preview: "Release notes: smoother panel, quieter updates", delay: .seconds(8), send: {}, undo: {})
            }
        case "demo":
            // Debug aid: neutral sample history for screenshots (Debug builds keep separate data).
            guard store.count() == 0 else { return }
            let samples: [(String, String, String, Int)] = [
                ("Let's move the design review to Thursday at 10 — I'll send a new invite.", "com.apple.mail", "Mail", 2),
                ("https://developer.apple.com/documentation/quartzcore/caspringanimation", "com.apple.Safari", "Safari", 9),
                ("func spring(response: Double, dampingRatio: Double) -> Animation", "com.apple.dt.Xcode", "Xcode", 25),
                ("brew install xcodegen && make debug", "com.apple.Terminal", "Terminal", 48),
                ("{\n  \"name\": \"Clipboard2\",\n  \"version\": \"1.4.0\"\n}", "com.apple.dt.Xcode", "Xcode", 75),
                ("Grocery list: oat milk, lemons, basil, sourdough", "com.apple.Notes", "Notes", 130),
                ("#0A84FF", "com.apple.Safari", "Safari", 200),
                ("Thanks for the quick turnaround — looks great!", "com.apple.MobileSMS", "Messages", 320),
                ("Meeting notes: ship the panel motion, simplify Settings, quiet updates.", "com.apple.Notes", "Notes", 600),
                ("+43 1 234 5678", "com.apple.Safari", "Safari", 1500),
            ]
            for (index, sample) in samples.enumerated().reversed() {
                let item = store.ingest(.text(sample.0, source: AppRef(bundleID: sample.1, name: sample.2)),
                                        now: .now.addingTimeInterval(-Double(sample.3 * 60)))
                if index == 5 { store.setLabel("Meeting notes", for: item) }
            }
            if snippets.all().isEmpty {
                _ = snippets.create(name: "Email sign-off", keyword: ";sig", body: "Best,\n{name}")
            }
        case "snapshot":
            // Debug aid: renders the quick panel to a PNG (no Screen Recording permission needed).
            let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "path" }?.value ?? "/tmp/clippy-panel.png"
            panel.show()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.panel.writeSnapshot(to: URL(fileURLWithPath: path))
            }
        #endif
        default: break
        }
    }
}
