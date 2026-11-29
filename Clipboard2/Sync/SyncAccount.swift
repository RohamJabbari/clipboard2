import Foundation
import Security
import SwiftData
import Observation

/// What stays on this Mac between launches: the session token and the unwrapped keys, so the
/// password is asked for only when the session ends. Kept in the Keychain, never in settings files.
nonisolated struct StoredSyncSession: Codable, Sendable, Equatable {
    var uid: String
    var email: String
    /// nil once the server has ended the session; the keys stay so sync resumes after the password.
    var token: String?
    var accountKey: Data
    var privateKey: Data
    var personalSpaceId: String
    var username: String?
    /// SHA-256 (hex) of each space key as first unwrapped, by space id (key pinning).
    var spaceKeyPins: [String: String]?
    /// This Mac's session id from `/v1/sessions`.
    var deviceId: String?
    /// Passwordless (docs/features/passwordless.md): this Mac's own P-256 key, and whether its
    /// session is a device session (wiped, not paused, when it ends). nil on password sessions.
    var devicePrivateKey: Data? = nil
    var isDeviceSession: Bool? = nil
    /// When a device session's window ends (nil: indefinitely, or a password session).
    var expiresAt: Date? = nil
}

/// A recovery this Mac started and is waiting out (kept across launches: it takes 72 hours).
nonisolated struct PendingRecovery: Codable, Sendable, Equatable {
    var recoveryId: String
    var secret: String
    var devicePrivateKey: Data
    var identifier: String
    var releaseAt: Date
    var expiresAt: Date
    var windowMs: Int64?
}

protocol SyncSessionStore: AnyObject {
    func load() -> StoredSyncSession?
    func save(_ session: StoredSyncSession)
    func clear()
    /// The PBKDF2 iterations last used successfully, by email digest. Survives sign-out.
    func kdfFloors() -> [String: Int]
    func saveKDFFloors(_ floors: [String: Int])
    /// A recovery waiting on this Mac (nil clears it).
    func pendingRecovery() -> PendingRecovery?
    func savePendingRecovery(_ recovery: PendingRecovery?)
}

extension SyncSessionStore {
    func pendingRecovery() -> PendingRecovery? { nil }
    func savePendingRecovery(_ recovery: PendingRecovery?) {}
}

/// Generic-password items (service `<bundle id>.sync`), readable only on this device: the session,
/// and the remembered KDF parameters.
final class KeychainSyncSessionStore: SyncSessionStore {
    private let sessionAccount = "session"
    private let kdfAccount = "kdf"

    private func query(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: SyncConfig.keychainService, kSecAttrAccount: account]
    }

    private func read(_ account: String) -> Data? {
        var query = query(account)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    private func write(_ data: Data, account: String) {
        SecItemDelete(query(account) as CFDictionary)
        var attributes = query(account)
        attributes[kSecAttrLabel] = "Clipboard2 Sync"
        attributes[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        attributes[kSecValueData] = data
        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status != errSecSuccess { Log.sync.error("Keychain save failed: \(status)") }
    }

    func load() -> StoredSyncSession? {
        read(sessionAccount).flatMap { try? JSONDecoder().decode(StoredSyncSession.self, from: $0) }
    }

    func save(_ session: StoredSyncSession) {
        guard let data = try? JSONEncoder().encode(session) else { return }
        write(data, account: sessionAccount)
    }

    func clear() {
        SecItemDelete(query(sessionAccount) as CFDictionary)
    }

    func kdfFloors() -> [String: Int] {
        read(kdfAccount).flatMap { try? JSONDecoder().decode([String: Int].self, from: $0) } ?? [:]
    }

    func saveKDFFloors(_ floors: [String: Int]) {
        guard let data = try? JSONEncoder().encode(floors) else { return }
        write(data, account: kdfAccount)
    }

    private let recoveryAccount = "recovery"

    func pendingRecovery() -> PendingRecovery? {
        read(recoveryAccount).flatMap { try? JSONDecoder().decode(PendingRecovery.self, from: $0) }
    }

    func savePendingRecovery(_ recovery: PendingRecovery?) {
        guard let recovery, let data = try? JSONEncoder().encode(recovery) else {
            SecItemDelete(query(recoveryAccount) as CFDictionary)
            return
        }
        write(data, account: recoveryAccount)
    }
}

/// A group as the UI shows it (the name is decrypted on this device).
nonisolated struct SyncGroup: Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var isOwner: Bool
    var memberCount: Int
    /// Your own access (PROTOCOL.md → Member access): Send adds anything to the group, Secrets
    /// sees its secrets. The owner always has both.
    var canSend = true
    var canSeeSecrets = true
}

/// Someone an authenticator can be shared with: a contact or a member of one of your groups.
nonisolated struct SharePerson: Identifiable, Hashable, Sendable {
    var uid: String
    var name: String
    var id: String { uid }
}

/// Someone items can be sent to: a two-person space with no name (PROTOCOL.md → Contacts).
nonisolated struct SyncContact: Identifiable, Hashable, Sendable {
    /// The direct space's id.
    var id: String
    /// The other person's username (or the part of their email before the @).
    var name: String
    var uid: String?
}

/// The badge on a synced item's row: who copied a group item, or who a contact's item is from or to.
nonisolated struct SyncBadge: Equatable, Sendable {
    var text: String
    var symbol: String
    var help: String
}

/// A device signed in to the account (one session).
nonisolated struct SyncDevice: Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var createdAt: Date
    var lastUsedAt: Date
    /// This Mac.
    var isCurrent: Bool
    /// A passwordless device (it has a window); false for password sessions.
    var isDeviceSession = false
    var platform: String?
    var window: SessionWindow?
    /// When it signs out by itself (device sessions; nil: indefinitely).
    var expiresAt: Date?
    var location: String?

    init(_ remote: RemoteDevice) {
        id = remote.id
        name = remote.deviceName?.isEmpty == false ? remote.deviceName! : "Unnamed device"
        createdAt = Date(syncMillis: remote.createdAt)
        lastUsedAt = Date(syncMillis: remote.lastUsedAt)
        isCurrent = remote.current
        isDeviceSession = remote.kind == "device"
        platform = remote.platform
        window = isDeviceSession ? SessionWindow(milliseconds: remote.windowMs) : nil
        expiresAt = isDeviceSession ? remote.expiresAt.map(Date.init(syncMillis:)) : nil
        location = PasswordlessText.location(country: remote.country, city: remote.city)
    }
}

/// A pasted invite code, opened: enough to ask "Join ‹name›?" (or, for a contact code,
/// "Add ‹name› as a contact?") and then join.
nonisolated struct InvitePreview: Sendable, Equatable {
    var inviteId: String
    var spaceId: String
    /// The group's name, or for a contact code the name of whoever made it.
    var name: String
    var memberCount: Int
    var expiresAt: Date
    var spaceKey: Data
    var isContact = false
}

nonisolated enum SyncAccountError: LocalizedError, Equatable {
    case notSignedIn
    case missingGroupKey
    case invalidInviteCode
    case inviteNotFound
    case alreadyMember(String)
    case emailTaken
    case usernameTaken
    case inviteRequired
    case unsafePasswordSettings
    case weakerPasswordSettings
    case cantSendToThisDevice
    case notSaved
    case unknownUsername(String)
    case cantAddYourself
    case alreadyContacts(String)
    case ownContactCode
    /// Over a contact limit; the server's words.
    case contactLimit(String)
    /// A passwordless account has no password to sign in with.
    case noPassword
    case numberMismatch
    case acknowledgementNeeded
    case invalidWindow
    case recoveryShareMissing

    var errorDescription: String? {
        switch self {
        case .notSignedIn: "Sign in to sync first."
        case .missingGroupKey: "This group's key isn't available yet. Try again after the next sync."
        case .invalidInviteCode: "That isn't a valid invite code. Check it and try again."
        case .inviteNotFound: "This invite code is unknown, already used or expired. Ask for a new one."
        case .alreadyMember(let name): "You're already in “\(name)”."
        case .emailTaken: "An account with this email already exists. Sign in instead."
        case .usernameTaken: "That username is taken. Try another one."
        case .inviteRequired: "Enter the invite code you were sent. Sign-up is by invitation only."
        case .unsafePasswordSettings:
            "The sync service asked for password settings outside the safe range, so your password wasn't used. Try again later."
        case .weakerPasswordSettings:
            "The sync service asked for weaker password protection than this Mac used before, so your password wasn't used."
        case .cantSendToThisDevice: "That's this Mac. Pick another device."
        case .notSaved: "Only items in your history can be sent."
        case .unknownUsername(let name): "Nobody has the username “\(name)”. Check the spelling."
        case .cantAddYourself: "That's your own username."
        case .alreadyContacts(let name): "You and \(name) are already contacts, or a request between you is waiting."
        case .ownContactCode: "That's your own contact code. Send it to the person you want to add."
        case .contactLimit(let message):
            message.isEmpty ? "You've reached the limit for contacts." : message.hasSuffix(".") ? message : message + "."
        case .noPassword: "This account signs in without a password. Use “Sign in with another device”."
        case .numberMismatch: "That wasn't the number on the new device, so it wasn't let in. If you're signing in yourself, start again there."
        case .acknowledgementNeeded: "To stay signed in indefinitely, type the sentence exactly as shown."
        case .invalidWindow: "Pick a window between 15 minutes and 365 days."
        case .recoveryShareMissing: "The recovery didn't include every share. Start it again."
        }
    }
}

/// Sync sign-in state and the account-level actions (PROTOCOL.md → Auth and sessions, Invites),
/// plus scheduling of sync ticks. The engine does the actual data sync.
@Observable
final class SyncAccount {
    enum State: Equatable {
        case signedOut
        /// Talking to the server; the text says what for.
        case working(String)
        /// The session ended; the password signs in again (the keys are still on this Mac).
        case needsPassword(email: String)
        case signedIn(email: String)
    }

    /// One line of sync health for the menu bar and the panel.
    enum Status: Equatable, Sendable {
        case idle
        case syncing
        /// The last tick couldn't reach the server.
        case offline
        case error(String)
        case signedOut
    }

    private(set) var state: State = .signedOut
    private(set) var errorMessage: String?
    private(set) var notice: String?
    private(set) var isSyncing = false
    private(set) var isOffline = false
    private(set) var lastSyncAt: Date?
    private(set) var lastSyncError: String?
    private(set) var groups: [SyncGroup] = []
    /// The account's signed-in devices, after `refreshDevices()`; this Mac first.
    private(set) var devices: [SyncDevice] = []
    /// Shown to group members on the items you copy. nil until you pick one.
    private(set) var username: String?
    /// Space id → member uid → display name, for "copied by" badges.
    private(set) var memberNames: [String: [String: String]] = [:]
    /// Synced item id → uid of whoever last wrote it (nil: synced, author not known yet).
    @ObservationIgnored private var authors: [String: String?] = [:]
    /// Established contacts (both people in the space), by name.
    private(set) var contacts: [SyncContact] = []
    /// Pending requests both ways, after `refreshContacts()`.
    private(set) var contactRequests = ContactRequests()
    /// This account's unused contact codes, after `refreshContacts()`.
    private(set) var contactCodes: [ContactCode] = []
    @ObservationIgnored private var lastContactsRefresh: Date?
    /// Bumped by every contact action, so a refresh that started before one doesn't undo it.
    @ObservationIgnored private var contactsGeneration = 0
    /// Incoming requests already seen this session (nil before the first look).
    @ObservationIgnored private var seenRequests: Set<String>?

    // Passwordless (docs/features/passwordless.md)
    /// This Mac asking an existing device to let it in.
    private(set) var deviceLogin: DeviceLoginProgress?
    /// This Mac recovering an account (waiting out the 72 hours).
    private(set) var recovery: RecoveryProgress?
    /// New devices asking to join this account.
    private(set) var deviceRequests: [PendingDeviceRequest] = []
    private(set) var recoverySetup: RecoverySetupState?
    /// The recovery setup was loaded at least once (nil setup then means none).
    private(set) var recoveryLoaded = false
    /// Contacts asking you to be their recovery contact (and those you are).
    private(set) var recoveryInvitations: [RecoveryInvitation] = []
    /// Contacts recovering their account with your share.
    private(set) var recoveryHelpRequests: [RecoveryHelpRequest] = []
    /// Recoveries of this account in progress (someone may be taking it over).
    private(set) var accountRecoveries: [AccountRecovery] = []
    /// The account still has a password (nil until known).
    private(set) var accountHasPassword: Bool?
    private(set) var emailVerified: Bool?
    private(set) var emailReleased = false
    @ObservationIgnored private var lastSecurityRevision: String?
    @ObservationIgnored private var expiryTask: Task<Void, Never>?
    @ObservationIgnored private var deviceLoginTask: Task<Void, Never>?
    @ObservationIgnored private var recoveryTask: Task<Void, Never>?
    @ObservationIgnored private var deviceLoginTicket: DeviceLoginTicket?
    /// Requests already announced, so a notification goes out once each.
    @ObservationIgnored private var announcedSecurity: Set<String> = []
    /// A new device or recovery wants attention: what to say ("“MacBook” wants to sign in").
    @ObservationIgnored var onSecurityAlert: ((String) -> Void)?

    @ObservationIgnored private let credentials: any SyncSessionStore
    @ObservationIgnored private let prefs: Preferences
    @ObservationIgnored private let context: ModelContext
    @ObservationIgnored private let store: ClipStore
    @ObservationIgnored private let snippets: SnippetStore
    @ObservationIgnored private let secrets: any SyncSecretSource
    @ObservationIgnored let authenticators: AuthenticatorStore?
    /// Auth's origins (sites edited by hand); set by the app before signing in.
    @ObservationIgnored var origins: OriginStore?
    @ObservationIgnored private let makeService: (@escaping @Sendable () async throws -> String) -> any SyncService

    @ObservationIgnored private(set) var engine: SyncEngine?
    /// Group and personal clips still downloading their image or files, newest first.
    private(set) var downloads: [IncomingDownload] = []
    @ObservationIgnored private var session: StoredSyncSession?
    /// The 3 s debounce after local changes (and the wait out of a rate limit). Cancelling it
    /// never touches a running tick.
    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    /// The pending debounce is a capture's short one: later edits don't push it back.
    @ObservationIgnored private var debounceIsUrgent = false
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var isTicking = false
    /// A tick task was created and hasn't started yet.
    @ObservationIgnored private var tickPending = false
    @ObservationIgnored private var tickRequested = false
    @ObservationIgnored private var startedTicks = 0
    @ObservationIgnored private var finishedTicks = 0
    /// After a 429: no tick starts before this.
    @ObservationIgnored private(set) var backoffUntil: Date?
    @ObservationIgnored private(set) var isPanelOpen = false
    @ObservationIgnored private var lastActivity: Date = .distantPast
    /// Heads as of the start of the last successful tick; a poll that sees others syncs.
    @ObservationIgnored private(set) var lastHeads: RemoteHeads?
    /// The `rev` of the newest heads this device has acted on: a waiting poll is answered once the
    /// server's differs. Set after a successful tick, or by a poll that needed no tick.
    @ObservationIgnored private(set) var handledRev: String?
    /// The server's heads carry `rev`, so polls wait for changes instead of sleeping between.
    @ObservationIgnored private(set) var serverWaits = false
    @ObservationIgnored private var lastContactsRevision: String?
    /// When the last tick finished; a full sync runs at least every `fullSyncInterval`.
    @ObservationIgnored private var lastTickAt: Date?
    /// The server answered heads with `404`: poll with full ticks until then.
    @ObservationIgnored private(set) var headsUnsupportedUntil: Date?
    /// Heads polls failed in a row (offline, server errors): the poll interval backs off.
    @ObservationIgnored private var headsFailures = 0
    /// Ticks started so far (tests compare it around a poll).
    var ticksStarted: Int { startedTicks }
    /// The time source for polling and back-off (tests move it).
    @ObservationIgnored var clock: () -> Date = { .now }
    /// true once a session is active, false after sign-out (drives the ⌥⌘C shortcut).
    @ObservationIgnored var onSessionChange: ((Bool) -> Void)?
    /// Another device sent an item here; the argument is that device's name.
    @ObservationIgnored var onItemSentHere: ((String) -> Void)?
    /// Contacts sent something: what to say ("Sam sent you “Report.pdf”").
    @ObservationIgnored var onContactArrivals: ((String) -> Void)?
    /// A new contact request came in: what to say ("Sam wants to add you as a contact").
    @ObservationIgnored var onContactRequest: ((String) -> Void)?
    /// Told what every sync found (and about new contact requests); it decides what to notify.
    @ObservationIgnored var notifications: NotificationHub?
    /// New items from others since the last finished sync, for `notifications`.
    @ObservationIgnored private var pendingArrivals: [NotificationArrival] = []
    /// Group changes made here, so they aren't announced back.
    @ObservationIgnored private(set) var ownActions = OwnActions()

    /// `makeService` builds the API client from a token provider (tests pass an in-memory server).
    init(prefs: Preferences, context: ModelContext, store: ClipStore, snippets: SnippetStore,
         secrets: any SyncSecretSource, authenticators: AuthenticatorStore? = nil,
         credentials: any SyncSessionStore = KeychainSyncSessionStore(),
         makeService: ((@escaping @Sendable () async throws -> String) -> any SyncService)? = nil) {
        self.prefs = prefs
        self.context = context
        self.store = store
        self.snippets = snippets
        self.secrets = secrets
        self.authenticators = authenticators
        self.credentials = credentials
        self.makeService = makeService ?? { token in
            SyncAPI(base: SyncConfig.apiBase, transport: URLSessionTransport(), token: token)
        }
    }

    // MARK: Derived state

    var isSignedIn: Bool {
        #if DEBUG
        if testSignedIn { return true }
        #endif
        if case .signedIn = state { return true }
        return false
    }

    var email: String? { session?.email }
    /// This account's uid while signed in.
    var uid: String? { myUID }

    var isWorking: Bool {
        if case .working = state { return true }
        return false
    }

    var status: Status {
        switch state {
        case .signedOut: return .signedOut
        case .working: return .syncing
        case .needsPassword: return .error("Enter your password to keep syncing.")
        case .signedIn:
            if isSyncing { return .syncing }
            if isOffline { return .offline }
            if let lastSyncError { return .error(lastSyncError) }
            return .idle
        }
    }

    var defaultGroup: SyncGroup? {
        guard let id = prefs.syncDefaultGroupID else { return nil }
        return groups.first { $0.id == id }
    }

    /// Groups this account may add things to: the targets of Share to Group, drops and ⌥⌘C.
    var sendableGroups: [SyncGroup] { groups.filter(\.canSend) }

    /// Whether this account may add to or change things in a space: always outside groups.
    func canSend(to spaceID: String?) -> Bool {
        guard let spaceID, let group = groups.first(where: { $0.id == spaceID }) else { return true }
        return group.canSend
    }

    /// Whether this account sees a space's secrets: always outside groups.
    func canSeeSecrets(in spaceID: String?) -> Bool {
        guard let spaceID, let group = groups.first(where: { $0.id == spaceID }) else { return true }
        return group.canSeeSecrets
    }

    func groupName(for spaceID: String?) -> String? {
        guard let spaceID else { return nil }
        return groups.first { $0.id == spaceID }?.name ?? "Group"
    }

    /// Who copied a group item: their username. Falls back to the group's name when that isn't
    /// known (no username yet, or a server that doesn't list member names). Unsynced items are yours.
    func copiedBy(_ item: ClipItem) -> String? {
        guard let spaceID = item.spaceID else { return nil }
        let author = author(of: item)
        if let author, author == session?.uid { return username ?? groupName(for: spaceID) }
        if let author, let name = memberNames[spaceID]?[author] { return name }
        return groupName(for: spaceID)
    }

    /// Whoever last wrote a synced item. Items never synced are yours; nil when synced but the
    /// author isn't known yet. Looks up what arrived since the last `loadGroups()`.
    private func author(of item: ClipItem) -> String? {
        author(ofItemID: item.id.uuidString)
    }

    private func author(ofItemID id: String) -> String? {
        let key = id.lowercased()
        if let known = authors[key] { return known }
        if let meta = engine?.meta(for: key) {
            authors[key] = meta.authorUid
            return meta.authorUid
        }
        return myUID
    }

    private var myUID: String? {
        #if DEBUG
        if let testUID { return testUID }
        #endif
        return session?.uid
    }

    /// Whether the server lets this account change (save, move, label, delete) a group item:
    /// only its author or the group's owner can (PROTOCOL.md → Write checks). True outside
    /// groups, and when the author isn't known yet (the server still decides).
    func canChange(itemID: String, spaceID: String?) -> Bool {
        guard let spaceID, let group = groups.first(where: { $0.id == spaceID }) else { return true }
        if group.isOwner { return true }
        guard group.canSend else { return false }
        guard let author = author(ofItemID: itemID) else { return true }
        return author == myUID
    }

    func canChange(_ item: ClipItem) -> Bool { canChange(itemID: item.id.uuidString, spaceID: item.spaceID) }

    #if DEBUG
    @ObservationIgnored private var testUID: String?
    /// Tests with contacts act signed in.
    @ObservationIgnored private var testSignedIn = false

    /// Tests: pretend to be `uid` in these groups, with these item authors (id → uid).
    func setUpForTesting(groups: [SyncGroup], uid: String?, authors: [String: String], contacts: [SyncContact] = [],
                         requests: ContactRequests = ContactRequests(), signedIn: Bool = false) {
        self.groups = groups
        self.contacts = contacts
        contactRequests = requests
        testSignedIn = signedIn || !contacts.isEmpty || !requests.incoming.isEmpty || !requests.outgoing.isEmpty
        testUID = uid
        for (id, author) in authors { self.authors[id.lowercased()] = .some(author) }
    }

    func tearDownTesting() {
        groups = []
        contacts = []
        contactRequests = ContactRequests()
        testSignedIn = false
        testUID = nil
        authors = [:]
    }
    #endif

    func contact(for spaceID: String?) -> SyncContact? {
        guard let spaceID else { return nil }
        return contacts.first { $0.id == spaceID }
    }

    /// An item a contact sent you: it's in their space and they wrote it. These make up the Inbox.
    func isFromContact(_ item: ClipItem) -> Bool {
        guard contact(for: item.spaceID) != nil, let author = author(of: item) else { return false }
        return author != session?.uid
    }

    /// Whether an item is in a contact's space, sent or received. Those live in the Inbox only:
    /// never in All, the other chips, the menu bar popover or the right-click menu.
    func isContactItem(_ item: ClipItem) -> Bool { contact(for: item.spaceID) != nil }

    func isContactSpace(_ spaceID: String?) -> Bool { contact(for: spaceID) != nil }

    /// A secret a contact sent you (they're listed in the Inbox, like clips).
    func isFromContact(secret ref: SecretRef) -> Bool {
        guard contact(for: ref.spaceID) != nil, let author = author(ofItemID: ref.id) else { return false }
        return author != myUID
    }

    /// When you last sent each contact something or got something from them, by space id.
    func lastExchange() -> [String: Date] {
        var result: [String: Date] = [:]
        for contact in contacts {
            if let date = store.newestDate(inSpace: contact.id) { result[contact.id] = date }
        }
        return result
    }

    /// Whether a list shows an item: the Inbox only what contacts sent you; everything else
    /// nothing of a contact's (what you sent is still in your history as the original).
    func isListed(_ item: ClipItem, inInbox: Bool) -> Bool {
        inInbox ? isFromContact(item) : !isContactItem(item)
    }

    /// The row badge of a group or contact item; nil for personal ones.
    func badge(for item: ClipItem) -> SyncBadge? {
        guard let spaceID = item.spaceID else { return nil }
        if let contact = contact(for: spaceID) {
            return isFromContact(item)
                ? SyncBadge(text: contact.name, symbol: "tray.and.arrow.down.fill", help: "\(contact.name) sent you this")
                : SyncBadge(text: contact.name, symbol: "paperplane.fill", help: "You sent this to \(contact.name)")
        }
        guard let name = copiedBy(item) else { return nil }
        return SyncBadge(text: name, symbol: "person.2.fill", help: "Shared with \(groupName(for: spaceID) ?? "the group") by \(name)")
    }

    /// Why a username can't be used, or nil when it's fine (PROTOCOL.md → Usernames).
    nonisolated static func usernameProblem(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (3...24).contains(name.count) else { return "Use 3 to 24 characters for your username." }
        guard name.wholeMatch(of: /[\p{L}\p{Nd}][\p{L}\p{Nd}_.\-]*/) != nil else {
            return "Use letters, digits, _ . or -, starting with a letter or digit."
        }
        return nil
    }

    func clearMessages() {
        errorMessage = nil
        notice = nil
    }

    /// Trimmed and lowercased, as the protocol requires before every use.
    nonisolated static func normalize(email: String) -> String {
        email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    // MARK: Lifecycle

    /// Restores the stored session at launch.
    func start() {
        guard let saved = credentials.load() else {
            state = .signedOut
            resumePendingRecovery()
            return
        }
        if saved.isDeviceSession == true, SessionExpiry.isExpired(saved.expiresAt, now: clock()) {
            // The window ended while the app wasn't running: nothing of the account stays.
            session = saved
            windowEnded()
            return
        }
        session = saved
        username = saved.username
        loadGroups()
        if saved.token == nil, saved.isDeviceSession == true {
            session = saved
            windowEnded(message: "This Mac was signed out of Sync, and its synced data was removed.")
            return
        }
        if saved.token == nil {
            state = .needsPassword(email: saved.email)
            onSessionChange?(true)
        } else if let identity = identity(from: saved) {
            activate(identity)
            scheduleExpiry()
            Task {
                await refreshAccount()
                await refreshDevices()
                await refreshSecurity()
            }
        } else {
            state = .needsPassword(email: saved.email)
        }
    }

    private func identity(from session: StoredSyncSession) -> SyncIdentity? {
        guard let pub = try? SyncCrypto.publicKey(of: session.privateKey) else { return nil }
        return SyncIdentity(uid: session.uid, privateKey: session.privateKey, publicKey: pub, personalSpaceId: session.personalSpaceId)
    }

    /// `signingIn`: a fresh sign-in, whose first sync downloads what's already there without
    /// announcing it as new.
    private func activate(_ identity: SyncIdentity, adopting keys: [String: Data] = [:], signingIn: Bool = false) {
        self.engine?.stop()
        let engine = SyncEngine(api: makeAPI(), identity: identity, context: context, store: store,
                                snippets: snippets, secrets: secrets, authenticators: authenticators, origins: origins,
                                keyPins: session?.spaceKeyPins ?? [:])
        engine.deviceId = session?.deviceId
        engine.deviceName = deviceName
        engine.announcesArrivals = !signingIn
        engine.onPinsChanged = { [weak self] pins in self?.rememberPins(pins) }
        engine.onSpacesUpdated = { [weak self] in self?.loadGroups() }
        engine.onDownloadsChanged = { [weak self] in self?.downloads = $0 }
        engine.onSentToThisDevice = { [weak self] _, from in self?.onItemSentHere?(from ?? "another device") }
        engine.onArrivals = { [weak self] in self?.announce($0) }
        engine.onPulled = { [weak self, weak engine] in
            guard let self, let engine, self.engine === engine else { return }
            // The end of the tick reports again, for what the rest of it changes (authenticators).
            self.reportToNotifications(recordOnly: !engine.announcesArrivals)
        }
        for (space, key) in keys { engine.adoptSpaceKey(key, for: space) }
        self.engine = engine
        backoffUntil = nil
        resetHeads()
        isOffline = false
        state = .signedIn(email: session?.email ?? "")
        onSessionChange?(true)
        requestTick(after: .zero)
        restartPolling()
    }

    /// The API client, authenticated with the current session token.
    func makeAPI() -> any SyncService {
        makeService { [weak self] in
            guard let token = await self?.session?.token else {
                throw SyncAPIError.server(status: 401, code: "unauthenticated", message: "", retryAfter: nil)
            }
            return token
        }
    }

    private var deviceName: String? { Host.current().localizedName }

    private func rememberPins(_ pins: [String: String]) {
        guard var current = session, current.spaceKeyPins != pins else { return }
        current.spaceKeyPins = pins
        session = current
        credentials.save(current)
    }

    // MARK: KDF parameters

    nonisolated static func kdfKey(email: String) -> String { SyncCrypto.sha256Hex(Data(email.utf8)) }

    /// Refuses KDF parameters outside the safe range, or weaker than the ones this Mac last used
    /// for the account, before the password is put through them.
    private func checkedKDF(_ kdf: KDFParams, email: String) throws -> KDFParams {
        guard kdf.alg == nil || kdf.alg == "pbkdf2-sha256",
              SyncConfig.kdfIterationRange.contains(kdf.iterations),
              kdf.salt.count >= 16
        else { throw SyncAccountError.unsafePasswordSettings }
        if let last = credentials.kdfFloors()[Self.kdfKey(email: email)], kdf.iterations < last {
            throw SyncAccountError.weakerPasswordSettings
        }
        return kdf
    }

    /// The parameters that just worked (the account key opened with them, or we chose them).
    private func rememberKDF(iterations: Int, email: String) {
        var floors = credentials.kdfFloors()
        guard floors[Self.kdfKey(email: email)] != iterations else { return }
        floors[Self.kdfKey(email: email)] = iterations
        credentials.saveKDFFloors(floors)
    }

    // MARK: Sign up / sign in

    /// Creates the account: every key is made and wrapped here; the server gets only `authKey`.
    /// `inviteCode` is a sign-up code or a group invite code (then the new account joins that
    /// group right away). nil sends none, for servers from before invite-only sign-up.
    func signUp(email rawEmail: String, password: String, username rawUsername: String, inviteCode: String? = nil) async {
        clearMessages()
        let email = Self.normalize(email: rawEmail)
        let username = rawUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = Self.usernameProblem(username) {
            errorMessage = problem
            return
        }
        var signupCode: String?
        var groupCode: Data?
        if let typed = inviteCode {
            if typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                errorMessage = SyncAccountError.inviteRequired.errorDescription
                return
            } else if let code = SyncCrypto.Invite.parse(typed) {
                groupCode = code
            } else if let code = SyncCrypto.Invite.normalizeSignupCode(typed) {
                signupCode = code
            } else {
                errorMessage = SyncAccountError.invalidInviteCode.errorDescription
                return
            }
        }
        state = .working("Creating your account…")
        do {
            let salt = SyncCrypto.randomBytes(16)
            let keys = try await SyncCrypto.derivePasswordKeys(password: password, salt: salt, iterations: SyncConfig.kdfIterations)
            let uid = SyncCrypto.newID()
            let ak = SyncCrypto.randomBytes(32)
            let priv = SyncCrypto.newPrivateKey()
            let pub = try SyncCrypto.publicKey(of: priv)
            let personalId = SyncCrypto.newID()
            let spaceKey = SyncCrypto.randomBytes(32)
            let body = SignupRequest(
                email: email,
                authKey: keys.authKey,
                kdf: KDFParams(salt: salt, iterations: SyncConfig.kdfIterations),
                uid: uid,
                wrappedAccountKey: try SyncCrypto.seal(ak, key: keys.wrapKey, aad: SyncCrypto.AAD.accountKey(uid: uid)),
                publicKey: pub,
                wrappedPrivateKey: try SyncCrypto.seal(priv, key: ak, aad: SyncCrypto.AAD.privateKey(uid: uid)),
                personalSpace: .init(id: personalId, wrappedKey: try SyncCrypto.wrapSpaceKey(
                    spaceKey, spaceId: personalId, memberUid: uid, memberPublicKey: pub)),
                deviceName: deviceName,
                username: username,
                signupCode: signupCode,
                groupInviteId: groupCode.map(SyncCrypto.Invite.id)
            )
            let remote: RemoteSession
            do {
                remote = try await makeAPI().signup(body)
            } catch let error as SyncAPIError where error.code == "username_taken" {
                throw SyncAccountError.usernameTaken
            } catch let error as SyncAPIError where error.code == "conflict" {
                throw SyncAccountError.emailTaken
            }
            try adopt(remote, wrapKey: keys.wrapKey, adopting: [remote.account.personalSpaceId: spaceKey])
            rememberKDF(iterations: SyncConfig.kdfIterations, email: email)
        } catch {
            fail(error)
            return
        }
        if let groupCode {
            do {
                let preview = try await previewInvite(code: SyncCrypto.Invite.format(groupCode))
                try await join(preview)
                notice = "You joined “\(preview.name)”."
            } catch {
                errorMessage = "Your account is ready, but joining the group didn't work: \(error.localizedDescription)"
            }
        }
    }

    func signIn(email rawEmail: String, password: String) async {
        clearMessages()
        let email = Self.normalize(email: rawEmail)
        state = .working("Signing in…")
        do {
            let api = makeAPI()
            let kdf = try checkedKDF(try await api.prelogin(email: email), email: email)
            let keys = try await SyncCrypto.derivePasswordKeys(password: password, salt: kdf.salt, iterations: kdf.iterations)
            let remote = try await api.login(email: email, authKey: keys.authKey, deviceName: deviceName)
            try adopt(remote, wrapKey: keys.wrapKey)
            rememberKDF(iterations: kdf.iterations, email: email)
        } catch {
            fail(error)
        }
    }

    /// After the session ended: sign in again as the stored email.
    func unlock(password: String) async {
        guard let email = session?.email else { return }
        await signIn(email: email, password: password)
    }

    /// Opens the account key from a fresh `Account`, stores the session and starts syncing.
    private func adopt(_ remote: RemoteSession, wrapKey: Data, adopting keys: [String: Data] = [:]) throws {
        let account = remote.account
        guard let wrapped = account.wrappedAccountKey else { throw SyncAccountError.noPassword }
        let ak = try SyncCrypto.open(wrapped, key: wrapKey, aad: SyncCrypto.AAD.accountKey(uid: account.uid))
        try adopt(remote, accountKey: ak, adopting: keys)
    }

    /// Stores a session whose account key this Mac already has (opened with the password, or
    /// wrapped to this device). `device` makes it a passwordless device session.
    private func adopt(_ remote: RemoteSession, accountKey ak: Data, device: Data? = nil, adopting keys: [String: Data] = [:]) throws {
        let account = remote.account
        // The account key is right only if it opens the private key (GCM authenticates).
        let priv = try SyncCrypto.open(account.wrappedPrivateKey, key: ak, aad: SyncCrypto.AAD.privateKey(uid: account.uid))
        let previous = session
        if let previous, previous.uid != account.uid {
            // A different account: nothing of the old one may stay.
            engine?.stop()
            engine = nil
            SyncEngine.wipeLocalState(context: context, store: store, snippets: snippets, secrets: secrets, authenticators: authenticators)
            groups = []
        }
        let sameAccount = previous?.uid == account.uid
        let stored = StoredSyncSession(uid: account.uid, email: account.email, token: remote.token, accountKey: ak,
                                       privateKey: priv, personalSpaceId: account.personalSpaceId, username: account.username,
                                       spaceKeyPins: sameAccount ? previous?.spaceKeyPins : nil,
                                       deviceId: nil,
                                       devicePrivateKey: device,
                                       isDeviceSession: device != nil ? true : nil,
                                       expiresAt: device != nil ? remote.expiresAt.map(Date.init(syncMillis:)) : nil)
        session = stored
        username = account.username
        rememberAccount(account)
        credentials.save(stored)
        guard let identity = identity(from: stored) else { throw SyncCryptoError.badKey }
        activate(identity, adopting: keys, signingIn: true)
        scheduleExpiry()
        Task {
            await refreshDevices()
            await refreshSecurity()
        }
    }

    // MARK: Account management

    /// Sets or changes the username. False (with `errorMessage`) when it's invalid or taken.
    func setUsername(_ raw: String) async -> Bool {
        clearMessages()
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = Self.usernameProblem(name) {
            errorMessage = problem
            return false
        }
        guard let api = engine?.api else { return false }
        do {
            let stored = try await api.setUsername(name)
            rememberUsername(stored)
            syncNow()   // refreshes the member names other devices show
            return true
        } catch let error as SyncAPIError where error.code == "username_taken" {
            errorMessage = SyncAccountError.usernameTaken.localizedDescription
        } catch {
            fail(error)
        }
        return false
    }

    /// The username as the server has it (another device may have changed it).
    private func refreshAccount() async {
        guard let api = engine?.api, let account = try? await api.account() else { return }
        rememberUsername(account.username)
        rememberAccount(account)
    }

    private func rememberAccount(_ account: RemoteAccount) {
        accountHasPassword = account.hasPassword ?? (account.wrappedAccountKey != nil)
        emailVerified = account.emailVerified
        emailReleased = account.emailReleased ?? false
    }

    private func rememberUsername(_ name: String?) {
        username = name
        guard var current = session, current.username != name else { return }
        current.username = name
        session = current
        credentials.save(current)
    }

    func changePassword(current: String, new: String) async -> Bool {
        clearMessages()
        guard let session, let api = engine?.api else { return false }
        do {
            let kdf = try checkedKDF(try await api.prelogin(email: session.email), email: session.email)
            let currentKeys = try await SyncCrypto.derivePasswordKeys(password: current, salt: kdf.salt, iterations: kdf.iterations)
            let salt = SyncCrypto.randomBytes(16)
            let newKeys = try await SyncCrypto.derivePasswordKeys(password: new, salt: salt, iterations: SyncConfig.kdfIterations)
            let change = PasswordChange(
                authKey: currentKeys.authKey,
                newAuthKey: newKeys.authKey,
                kdf: KDFParams(salt: salt, iterations: SyncConfig.kdfIterations),
                wrappedAccountKey: try SyncCrypto.seal(session.accountKey, key: newKeys.wrapKey,
                                                       aad: SyncCrypto.AAD.accountKey(uid: session.uid))
            )
            do {
                try await api.changePassword(change)
            } catch let error as SyncAPIError where error.code == "invalid_credentials" {
                errorMessage = "The current password is wrong."
                return false
            }
            rememberKDF(iterations: SyncConfig.kdfIterations, email: session.email)
            notice = "Password changed. Your other devices will ask for the new password."
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    /// Deletes the account and everything synced on the server. Local personal history stays.
    func deleteAccount(password: String) async -> Bool {
        clearMessages()
        guard let session else { return false }
        do {
            let api = makeAPI()
            let kdf = try checkedKDF(try await api.prelogin(email: session.email), email: session.email)
            let keys = try await SyncCrypto.derivePasswordKeys(password: password, salt: kdf.salt, iterations: kdf.iterations)
            do {
                try await api.deleteAccount(authKey: keys.authKey)
            } catch let error as SyncAPIError where error.code == "invalid_credentials" {
                errorMessage = "Wrong password."
                return false
            }
            forgetLocally()
            notice = "Your account and synced data were deleted."
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    /// Ends the session on the server (best effort) and removes group data, sync state and keys
    /// from this Mac. Personal history stays.
    func signOut() {
        if let token = session?.token {
            let api = makeService { token }
            Task { try? await api.logout() }
        }
        forgetLocally()
    }

    /// `includingPersonal`: a passwordless device leaving takes everything of the account with it.
    private func forgetLocally(includingPersonal: Bool = false) {
        debounceTask?.cancel()
        pollTask?.cancel()
        expiryTask?.cancel()
        engine?.stop()
        engine = nil
        SyncEngine.wipeLocalState(context: context, store: store, snippets: snippets, secrets: secrets, authenticators: authenticators,
                                  includingPersonal: includingPersonal)
        credentials.clear()
        session = nil
        deviceRequests = []
        recoverySetup = nil
        recoveryLoaded = false
        recoveryInvitations = []
        recoveryHelpRequests = []
        accountRecoveries = []
        accountHasPassword = nil
        emailVerified = nil
        emailReleased = false
        lastSecurityRevision = nil
        announcedSecurity = []
        groups = []
        contacts = []
        contactRequests = ContactRequests()
        contactCodes = []
        seenRequests = nil
        pendingArrivals = []
        ownActions = OwnActions()
        notifications?.forget()
        lastContactsRefresh = nil
        contactsGeneration += 1
        devices = []
        lastSyncAt = nil
        lastSyncError = nil
        isOffline = false
        backoffUntil = nil
        resetHeads()
        prefs.syncDefaultGroupID = nil
        clearMessages()
        state = .signedOut
        onSessionChange?(false)
    }

    // MARK: Devices

    /// Loads the signed-in devices and learns this Mac's session id.
    func refreshDevices() async {
        guard engine != nil else { return }
        do {
            let remote = try await call { try await $0.api.sessions() }
            devices = remote.map(SyncDevice.init).sorted {
                $0.isCurrent != $1.isCurrent ? $0.isCurrent : $0.lastUsedAt > $1.lastUsedAt
            }
            if let current = remote.first(where: \.current) {
                engine?.deviceId = current.id
                if var stored = session, stored.deviceId != current.id {
                    stored.deviceId = current.id
                    session = stored
                    credentials.save(stored)
                }
            }
        } catch {
            Log.sync.notice("Can't load devices: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Signs a device out. This Mac signs out the usual way (its group items are removed here).
    func signOut(_ device: SyncDevice) async throws {
        if device.isCurrent {
            signOut()
            return
        }
        try await call { try await $0.api.revokeSession(id: device.id) }
        devices.removeAll { $0.id == device.id }
    }

    /// Pushes the item (a personal copy, for a group item) with `toDevice`, so that device shows
    /// "Sent from ‹this Mac›" and puts it at the top. Returns at once; a failure lands in
    /// `errorMessage`.
    func sendToDevice(_ item: ClipItem, deviceId: String) {
        Task {
            do {
                if try await send(item, toDevice: deviceId) == false {
                    notice = "Not sent yet. It goes out with the next sync."
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// `sendToDevice`, awaitable: waits briefly for the push; false when it hasn't gone out yet
    /// (it will with a later sync).
    @discardableResult
    func send(_ item: ClipItem, toDevice deviceId: String) async throws -> Bool {
        let engine = try requireEngine()
        guard item.modelContext != nil else { throw SyncAccountError.notSaved }
        if let mine = engine.deviceId, mine == deviceId { throw SyncAccountError.cantSendToThisDevice }
        let target = item.spaceID == nil ? item : store.shareCopy(of: item, toSpace: nil)
        let id = target.id
        engine.send(itemID: id, toDevice: deviceId)
        store.touch(target)
        await syncAndWait(timeout: .seconds(8))
        return self.engine.map { !$0.isSendPending(itemID: id) } ?? false
    }

    // MARK: Invite someone (sign-up codes)

    /// A new sign-up code, shown once (the server keeps only its hash).
    func createSignupCode() async throws -> SignupCode {
        try await call { try await $0.api.createSignupCode() }
    }

    func openSignupCodes() async throws -> [OpenSignupCode] {
        try await call { try await $0.api.signupCodes() }
    }

    func revoke(_ code: OpenSignupCode) async throws {
        try await call { try await $0.api.revokeSignupCode(id: code.id) }
    }

    // MARK: Scheduling

    /// A local store changed: sync after the debounce. Commits sync makes itself don't count.
    func localChange() {
        guard let engine, !engine.isApplyingRemote else { return }
        engine.noteLocalChange()
        reportActivity()
        requestTick(after: SyncConfig.debounce)
    }

    /// A copy was just captured: pushed after `captureDebounce`, not the edit debounce, so other
    /// devices show it about a second later.
    func capturedLocally() {
        reportActivity()
        guard engine != nil else { return }
        requestTick(after: SyncConfig.captureDebounce, urgent: true)
    }

    /// The Mac woke from sleep or the network changed: a poll held open may hang on a connection
    /// that's gone, so polling starts over at once (no back-off from the outage) and a sync runs.
    func connectivityChanged() {
        guard engine != nil else { return }
        headsFailures = 0
        restartPolling()
        requestTick(after: .zero)
    }

    /// Panel opens (and a manual nudge): sync now unless a tick is already running.
    func periodicSync() {
        guard engine != nil, !isTicking else { return }
        requestTick(after: .zero)
    }

    func syncNow() {
        guard let engine else { return }
        engine.noteLocalChange()   // a manual sync (or a send) always does a full pass
        requestTick(after: .zero)
    }

    /// The user did something (a copy, paste, panel or menu): poll faster for a while.
    func reportActivity() {
        let before = pollInterval
        lastActivity = clock()
        if pollInterval < before { restartPolling() }
    }

    /// The quick panel opened or closed. Opening syncs at once and polls fast while open.
    func setPanelOpen(_ open: Bool) {
        guard open != isPanelOpen else { return }
        isPanelOpen = open
        if open {
            lastActivity = clock()
            syncNow()
        }
        restartPolling()
    }

    /// The server has `GET /v1/heads` (or hasn't said otherwise lately).
    var usesHeads: Bool {
        headsUnsupportedUntil.map { clock() >= $0 } ?? true
    }

    /// With a server that waits: none, each poll is held open until something changes. With
    /// heads: 2 s while the panel is open or after recent activity, otherwise 10 s. Both back off
    /// after failed polls. Without heads: full ticks every 3 s / 15 s / 60 s.
    var pollInterval: Duration {
        let active = isPanelOpen || clock().timeIntervalSince(lastActivity) < SyncConfig.activeWindow
        guard usesHeads else {
            if isPanelOpen { return SyncConfig.pollWhilePanelOpen }
            return active ? SyncConfig.pollWhileActive : SyncConfig.pollWhileIdle
        }
        let base = serverWaits ? .zero : active ? SyncConfig.headsWhileActive : SyncConfig.headsWhileIdle
        guard headsFailures > 0 else { return base }
        return max(base, min(SyncConfig.headsMaxBackoff, .seconds(1 << min(headsFailures, 6))))
    }

    private func restartPolling() {
        pollTask?.cancel()
        guard engine != nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let interval = self?.pollInterval else { return }
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self, self.engine != nil else { return }
                let started = ContinuousClock.now
                await self.poll()
                // A waiting poll that answered at once (a change, or a tick still running): don't spin.
                let took = ContinuousClock.now - started
                if took < SyncConfig.headsMinGap { try? await Task.sleep(for: SyncConfig.headsMinGap - took) }
            }
        }
    }

    /// One poll: asks the server for heads and starts a tick only when something moved, the
    /// safety-net interval passed, or the server has no heads. Returns whether a tick was started.
    @discardableResult
    func poll() async -> Bool {
        // A passwordless device whose window ended (the timer may not have fired during sleep).
        if session?.isDeviceSession == true, SessionExpiry.isExpired(session?.expiresAt, now: clock()) {
            windowEnded()
            return false
        }
        guard let engine, !isTicking, !tickPending else { return false }
        if let until = backoffUntil, until > clock() { return false }
        let fullSyncDue = lastTickAt.map { clock().timeIntervalSince($0) >= SyncConfig.fullSyncInterval } ?? true
        guard usesHeads, !fullSyncDue else {
            startTick()
            return true
        }
        let heads: RemoteHeads
        do {
            // Held open by the server until something moves past what this device has handled.
            if serverWaits, let handledRev {
                heads = try await engine.api.heads(after: handledRev)
            } else {
                heads = try await engine.api.heads()
            }
        } catch {
            // Polling restarted (the panel opened, a new session) while the server held this one.
            guard self.engine === engine, !Task.isCancelled else { return false }
            return headsFailed(error)
        }
        guard self.engine === engine else { return false }
        serverWaits = heads.rev != nil
        headsFailures = 0
        if isOffline { isOffline = false }
        if heads.contacts != lastContactsRevision {
            lastContactsRevision = heads.contacts
            lastContactsRefresh = clock()
            Task { await refreshContacts() }
        }
        if let security = heads.security, security != lastSecurityRevision {
            lastSecurityRevision = security
            Task { await refreshSecurity() }
        }
        guard heads.needsSync(since: lastHeads) else {
            handledRev = heads.rev
            return false
        }
        // A tick already running records its own heads; this change gets the next poll's answer.
        guard !isTicking else { return false }
        startTick()
        return true
    }

    /// A heads poll failed: fall back on `404`, wait out a rate limit, back off otherwise.
    private func headsFailed(_ error: any Error) -> Bool {
        if error is CancellationError { return false }
        if let api = error as? SyncAPIError {
            if api.status == 404 {
                Log.sync.notice("The sync server has no heads; polling with full syncs")
                headsUnsupportedUntil = clock().addingTimeInterval(SyncConfig.headsRetryInterval)
                startTick()
                return true
            }
            if api.code == "unauthenticated" || api.code == "no_account" {
                sessionEnded()
                return false
            }
            if api.isRateLimited {
                backoffUntil = clock().addingTimeInterval(TimeInterval(max(1, api.retryAfter ?? 30)))
                return false
            }
            if api.isNetwork, !isOffline { isOffline = true }
        }
        headsFailures += 1
        return false
    }

    /// Heads as they were before this tick's pull, so whatever lands after it is seen next poll.
    private func headsBeforeTick(_ engine: SyncEngine) async -> RemoteHeads? {
        guard usesHeads else { return nil }
        do {
            return try await engine.api.heads()
        } catch let error as SyncAPIError where error.status == 404 {
            headsUnsupportedUntil = clock().addingTimeInterval(SyncConfig.headsRetryInterval)
        } catch {}
        return nil
    }

    private func resetHeads() {
        lastHeads = nil
        handledRev = nil
        serverWaits = false
        lastContactsRevision = nil
        lastTickAt = nil
        headsUnsupportedUntil = nil
        headsFailures = 0
    }

    /// Syncs now and waits up to `timeout` for a tick that started after this call (so its pull is
    /// fresh) to finish, e.g. before pasting from a group.
    func syncAndWait(timeout: Duration) async {
        guard engine != nil else { return }
        let target = startedTicks + 1
        requestTick(after: .zero)
        let deadline = ContinuousClock.now + timeout
        while finishedTicks < target, engine != nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(40))
        }
    }

    /// `urgent` (a capture): later, longer debounces don't push it back.
    private func requestTick(after delay: Duration, urgent: Bool = false) {
        guard delay > .zero else {
            startTick()
            return
        }
        if debounceIsUrgent, !urgent, let pending = debounceTask, !pending.isCancelled { return }
        debounceTask?.cancel()
        debounceIsUrgent = urgent
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.debounceTask = nil
            self.debounceIsUrgent = false
            self.startTick()
        }
    }

    /// Starts a tick, or asks the running one for another pass. Never cancels a running tick.
    private func startTick() {
        guard engine != nil else { return }
        if let until = backoffUntil {
            let wait = until.timeIntervalSince(clock())
            if wait > 0 {
                requestTick(after: .milliseconds(Int((wait * 1000).rounded(.up))))
                return
            }
            backoffUntil = nil
        }
        if isTicking {
            tickRequested = true
            return
        }
        guard !tickPending else { return }
        tickPending = true
        Task { [weak self] in await self?.runTick() }
    }

    /// One tick at a time; requests that arrive mid-tick get one more pass.
    func runTick() async {
        tickPending = false
        guard let engine else { return }
        if isTicking {
            tickRequested = true
            return
        }
        isTicking = true
        isSyncing = true
        repeat {
            tickRequested = false
            startedTicks &+= 1
            // The first sync after signing in only records what's there.
            let recordOnly = !engine.announcesArrivals
            do {
                let heads = await headsBeforeTick(engine)
                try await engine.tick()
                if let heads {
                    lastHeads = heads
                    handledRev = heads.rev
                }
                lastTickAt = clock()
                headsFailures = 0
                engine.announcesArrivals = true   // from the second sync after signing in on
                lastSyncAt = .now
                isOffline = false
                lastSyncError = engine.problem
            } catch {
                finishedTicks = startedTicks
                handleSyncError(error)
                break
            }
            finishedTicks = startedTicks
            loadGroups()
            if self.engine === engine { reportToNotifications(recordOnly: recordOnly) }
        } while tickRequested && self.engine === engine
        isTicking = false
        isSyncing = false
        // Contact requests aren't part of a tick; look for new ones about once a minute.
        if self.engine === engine, lastContactsRefresh.map({ clock().timeIntervalSince($0) >= SyncConfig.contactsRefreshInterval }) ?? true {
            lastContactsRefresh = clock()
            Task { await refreshContacts() }
        }
        // A request that arrived while this tick failed, or a new session started meanwhile.
        if tickRequested, self.engine != nil {
            tickRequested = false
            startTick()
        }
    }

    private func handleSyncError(_ error: any Error) {
        if error is CancellationError { return }
        Log.sync.error("Sync failed: \(String(describing: error), privacy: .public)")
        if let api = error as? SyncAPIError {
            if api.code == "unauthenticated" || api.code == "no_account" {
                sessionEnded()
                return
            }
            if api.isRateLimited {
                // Wait it out; the next tick starts with deletions, so nothing starves.
                let seconds = max(1, api.retryAfter ?? 30)
                backoffUntil = clock().addingTimeInterval(TimeInterval(seconds))
                requestTick(after: .seconds(seconds))
                return
            }
            isOffline = api.isNetwork
        }
        headsFailures += 1   // offline or failing: poll less often until something works
        lastSyncError = error.localizedDescription
    }

    /// `401 unauthenticated`: keep the keys, drop the token, ask for the password. A passwordless
    /// device can't sign in again by itself: it was signed out elsewhere or its window ended, so it
    /// removes everything of the account instead.
    private func sessionEnded() {
        if session?.isDeviceSession == true {
            windowEnded(message: SessionExpiry.isExpired(session?.expiresAt, now: clock())
                        ? nil : "This Mac was signed out of Sync from another device, and its synced data was removed.")
            return
        }
        engine?.stop()
        engine = nil
        debounceTask?.cancel()
        pollTask?.cancel()
        guard var current = session else { return }
        current.token = nil
        session = current
        credentials.save(current)
        lastSyncError = nil
        errorMessage = "Your sync session ended. Enter your password to continue."
        state = .needsPassword(email: current.email)
    }

    // MARK: Groups

    func loadGroups() {
        let spaces = (try? context.fetch(FetchDescriptor<SyncSpace>(sortBy: [SortDescriptor(\.createdAt)]))) ?? []
        let loaded = spaces.filter(\.isGroup).map {
            SyncGroup(id: $0.id, name: $0.name.isEmpty ? "Group" : $0.name, isOwner: $0.isOwner, memberCount: $0.memberCount,
                      canSend: $0.isOwner || $0.canSend, canSeeSecrets: $0.isOwner || $0.canSeeSecrets)
        }
        if loaded != groups { groups = loaded }
        let me = session?.uid
        let people = spaces.filter(\.isDirect).map {
            SyncContact(id: $0.id, name: $0.name.isEmpty ? "Contact" : $0.name, uid: $0.memberNames.keys.first { $0 != me })
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if people != contacts { contacts = people }
        // A request accepted or a code used on the other side: it's a contact now, not pending.
        let established = Set(people.map(\.id))
        if contactRequests.outgoing.contains(where: { established.contains($0.spaceId) }) {
            contactRequests.outgoing.removeAll { established.contains($0.spaceId) }
        }
        if contactCodes.contains(where: { established.contains($0.spaceId) }) {
            contactCodes.removeAll { established.contains($0.spaceId) }
        }
        let names = Dictionary(spaces.map { ($0.id, $0.memberNames) }, uniquingKeysWith: { first, _ in first })
        if names != memberNames { memberNames = names }
        let metas = (try? context.fetch(FetchDescriptor<SyncMeta>())) ?? []
        authors = Dictionary(metas.map { ($0.localId, $0.authorUid) }, uniquingKeysWith: { first, _ in first })
        if let id = prefs.syncDefaultGroupID, !groups.isEmpty, !groups.contains(where: { $0.id == id }) {
            prefs.syncDefaultGroupID = nil
        }
    }

    private func requireEngine() throws -> SyncEngine {
        guard let engine else { throw SyncAccountError.notSignedIn }
        return engine
    }

    /// Runs a server call and turns `401` into the needs-password state.
    private func call<T>(_ operation: (SyncEngine) async throws -> T) async throws -> T {
        let engine = try requireEngine()
        do {
            return try await operation(engine)
        } catch let error as SyncAPIError where error.code == "unauthenticated" {
            sessionEnded()
            throw error
        }
    }

    @discardableResult
    func createGroup(named name: String) async throws -> SyncGroup {
        try await call { engine in
            let id = SyncCrypto.newID()
            let key = SyncCrypto.randomBytes(32)
            let space = try await engine.api.createGroup(
                id: id,
                encryptedName: try SyncCrypto.encryptGroupName(name, spaceKey: key, spaceId: id),
                wrappedKey: try SyncCrypto.wrapSpaceKey(key, spaceId: id, memberUid: engine.identity.uid,
                                                       memberPublicKey: engine.identity.publicKey)
            )
            engine.adoptSpaceKey(key, for: id)
            let group = SyncGroup(id: space.id, name: name, isOwner: true, memberCount: space.memberCount)
            groups.append(group)
            if prefs.syncDefaultGroupID == nil { prefs.syncDefaultGroupID = id }
            syncNow()
            return group
        }
    }

    func renameGroup(_ group: SyncGroup, to name: String) async throws {
        ownActions.renamedGroups[group.id] = name
        try await call { engine in
            guard let key = engine.spaceKey(for: group.id) else { throw SyncAccountError.missingGroupKey }
            try await engine.api.renameGroup(id: group.id,
                                             encryptedName: try SyncCrypto.encryptGroupName(name, spaceKey: key, spaceId: group.id))
            if let index = groups.firstIndex(where: { $0.id == group.id }) { groups[index].name = name }
            syncNow()
        }
    }

    func members(of group: SyncGroup) async throws -> [RemoteMember] {
        try await call { try await $0.api.members(groupId: group.id) }
    }

    /// Owner only: turns a member's Send or Secrets on or off (nil leaves it). Returns the member
    /// as the server now has them.
    func setAccess(of member: RemoteMember, in group: SyncGroup, canSend: Bool? = nil,
                   canSeeSecrets: Bool? = nil) async throws -> RemoteMember {
        try await call {
            try await $0.api.setMemberAccess(groupId: group.id, uid: member.uid, canSend: canSend, canSeeSecrets: canSeeSecrets)
        }
    }

    func remove(_ member: RemoteMember, from group: SyncGroup) async throws {
        // Noted first: a sync finishing while the call returns must already know it was us.
        let key = OwnActions.member(member.uid, in: group.id)
        ownActions.removedMembers.insert(key)
        do {
            try await call { try await $0.api.removeMember(groupId: group.id, uid: member.uid) }
        } catch {
            ownActions.removedMembers.remove(key)
            throw error
        }
        syncNow()
    }

    func leave(_ group: SyncGroup) async throws {
        ownActions.leftGroups.insert(group.id)
        do {
            try await call { try await $0.api.removeMember(groupId: group.id, uid: $0.identity.uid) }
        } catch {
            ownActions.leftGroups.remove(group.id)
            throw error
        }
        syncNow()
    }

    func delete(_ group: SyncGroup) async throws {
        ownActions.leftGroups.insert(group.id)
        do {
            try await call { try await $0.api.deleteGroup(id: group.id) }
        } catch {
            ownActions.leftGroups.remove(group.id)
            throw error
        }
        syncNow()
    }

    // MARK: Authenticators

    /// People an authenticator can be shared with: your contacts and the members of your groups,
    /// each once, without you and without `excluding` (those it's already shared with). By name.
    func shareCandidates(excluding: Set<String>) -> [SharePerson] {
        Self.shareCandidates(contacts: contacts, groups: groups, memberNames: memberNames, me: session?.uid, excluding: excluding)
    }

    nonisolated static func shareCandidates(contacts: [SyncContact], groups: [SyncGroup], memberNames: [String: [String: String]],
                                            me: String?, excluding: Set<String>) -> [SharePerson] {
        var seen = excluding
        if let me { seen.insert(me) }
        var people: [SharePerson] = []
        for contact in contacts {
            guard let uid = contact.uid, seen.insert(uid).inserted else { continue }
            people.append(SharePerson(uid: uid, name: contact.name))
        }
        for group in groups {
            for (uid, name) in (memberNames[group.id] ?? [:]).sorted(by: { $0.key < $1.key }) where seen.insert(uid).inserted {
                people.append(SharePerson(uid: uid, name: name))
            }
        }
        return people.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func shares(of authenticator: Authenticator) async throws -> [AuthenticatorShare] {
        guard let spaceId = authenticator.spaceID else { return [] }
        return try await call { try await $0.api.authenticatorShares(id: spaceId) }
    }

    /// Sends them 24 hours of codes at once; your devices keep topping them up.
    func share(_ authenticator: Authenticator, with person: SharePerson) async throws {
        try await call { try await $0.share(authenticator, with: person.uid) }
        syncNow()
    }

    func removeShare(_ share: AuthenticatorShare, of authenticator: Authenticator) async throws {
        guard let spaceId = authenticator.spaceID else { return }
        try await call { try await $0.removeShare(spaceId: spaceId, uid: share.uid) }
    }

    func transfer(_ authenticator: Authenticator, to share: AuthenticatorShare) async throws {
        try await call { try await $0.transfer(authenticator, to: share.uid) }
        syncNow()
    }

    func leave(_ shared: SharedAuthenticator) async throws {
        try await call { try await $0.leave(sharedIn: shared.spaceId) }
    }

    // MARK: Invites

    /// Seals the group key with a fresh code and returns the code, formatted for display. It's
    /// shown once: the server only keeps its hash.
    func createInviteCode(for group: SyncGroup) async throws -> String {
        try await call { engine in
            guard let key = engine.spaceKey(for: group.id) else { throw SyncAccountError.missingGroupKey }
            let code = SyncCrypto.Invite.newCode()
            try await engine.api.createInvite(groupId: group.id, inviteId: SyncCrypto.Invite.id(code),
                                              sealedKey: try SyncCrypto.Invite.sealSpaceKey(key, code: code, spaceId: group.id))
            return SyncCrypto.Invite.format(code)
        }
    }

    func pendingInvites(for group: SyncGroup) async throws -> [PendingInvite] {
        try await call { try await $0.api.invites(groupId: group.id) }
    }

    func revoke(_ invite: PendingInvite, in group: SyncGroup) async throws {
        try await call { try await $0.api.revokeInvite(groupId: group.id, inviteId: invite.inviteId) }
    }

    /// Looks up a pasted code and opens the group key and name it carries.
    func previewInvite(code typed: String) async throws -> InvitePreview {
        guard let code = SyncCrypto.Invite.parse(typed) else { throw SyncAccountError.invalidInviteCode }
        return try await call { engine in
            let id = SyncCrypto.Invite.id(code)
            guard let details = try await engine.api.invite(id: id) else { throw SyncAccountError.inviteNotFound }
            guard let key = try? SyncCrypto.Invite.openSpaceKey(details.sealedKey, code: code, spaceId: details.spaceId) else {
                throw SyncAccountError.invalidInviteCode
            }
            if details.isContactCode {
                let name = details.ownerName ?? "Someone"
                if contacts.contains(where: { $0.id == details.spaceId }) { throw SyncAccountError.alreadyContacts(name) }
                return InvitePreview(inviteId: id, spaceId: details.spaceId, name: name, memberCount: details.memberCount,
                                     expiresAt: Date(syncMillis: details.expiresAt), spaceKey: key, isContact: true)
            }
            let name = details.encryptedName.flatMap {
                try? SyncCrypto.decryptGroupName($0, spaceKey: key, spaceId: details.spaceId)
            } ?? "Group"
            if groups.contains(where: { $0.id == details.spaceId }) { throw SyncAccountError.alreadyMember(name) }
            return InvitePreview(inviteId: id, spaceId: details.spaceId, name: name, memberCount: details.memberCount,
                                 expiresAt: Date(syncMillis: details.expiresAt), spaceKey: key)
        }
    }

    /// Accepts the invite with the group key wrapped to this account's own public key. A contact
    /// code makes its creator a contact instead (see `addContact(_:)`).
    @discardableResult
    func join(_ invite: InvitePreview) async throws -> SyncGroup {
        try await call { engine in
            guard !invite.isContact else { throw SyncAccountError.invalidInviteCode }
            let wrapped = try SyncCrypto.wrapSpaceKey(invite.spaceKey, spaceId: invite.spaceId, memberUid: engine.identity.uid,
                                                     memberPublicKey: engine.identity.publicKey)
            let space: RemoteSpace
            do {
                space = try await engine.api.acceptInvite(id: invite.inviteId, wrappedKey: wrapped)
            } catch let error as SyncAPIError where error.code == "conflict" {
                throw SyncAccountError.alreadyMember(invite.name)
            } catch let error as SyncAPIError where error.status == 404 {
                throw SyncAccountError.inviteNotFound
            }
            engine.adoptSpaceKey(invite.spaceKey, for: invite.spaceId)
            let group = SyncGroup(id: space.id, name: invite.name, isOwner: false, memberCount: space.memberCount)
            if !groups.contains(where: { $0.id == group.id }) { groups.append(group) }
            if prefs.syncDefaultGroupID == nil { prefs.syncDefaultGroupID = group.id }
            syncNow()
            return group
        }
    }

    // MARK: Contacts

    /// Looks the username up and asks them to become a contact: a new direct space whose key is
    /// wrapped to both of you. Nothing can be sent until they accept.
    @discardableResult
    func requestContact(username raw: String) async throws -> ContactRequest {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        if name.hasPrefix("@") { name.removeFirst() }
        if Self.usernameProblem(name) != nil { throw SyncAccountError.unknownUsername(name) }
        if let mine = username, mine.caseInsensitiveCompare(name) == .orderedSame { throw SyncAccountError.cantAddYourself }
        return try await call { engine in
            let user: RemoteUser
            do {
                user = try await engine.api.user(named: name)
            } catch {
                throw Self.contactError(error, name: name)
            }
            if contacts.contains(where: { $0.uid == user.uid }) { throw SyncAccountError.alreadyContacts(user.name) }
            let id = SyncCrypto.newID()
            let key = SyncCrypto.randomBytes(32)
            let request: ContactRequest
            do {
                request = try await engine.api.requestContact(
                    username: user.username ?? name, spaceId: id,
                    wrappedKey: try SyncCrypto.wrapSpaceKey(key, spaceId: id, memberUid: engine.identity.uid,
                                                           memberPublicKey: engine.identity.publicKey),
                    recipientWrappedKey: try SyncCrypto.wrapSpaceKey(key, spaceId: id, memberUid: user.uid,
                                                                    memberPublicKey: user.publicKey))
            } catch {
                throw Self.contactError(error, name: user.name)
            }
            engine.adoptSpaceKey(key, for: id)
            contactsGeneration += 1
            contactRequests.outgoing.removeAll { $0.spaceId == request.spaceId }
            contactRequests.outgoing.insert(request, at: 0)
            return request
        }
    }

    /// Server refusals of a contact action, in the user's terms.
    private static func contactError(_ error: any Error, name: String) -> any Error {
        guard let api = error as? SyncAPIError else { return error }
        switch api.code {
        case "not_found": return SyncAccountError.unknownUsername(name)
        case "invalid": return SyncAccountError.cantAddYourself
        case "conflict": return SyncAccountError.alreadyContacts(name)
        case "quota_exceeded": return SyncAccountError.contactLimit(api.message ?? "")
        default: return error
        }
    }

    func accept(_ request: ContactRequest) async throws {
        try await call { engine in
            do {
                _ = try await engine.api.acceptContactRequest(spaceId: request.spaceId)
            } catch let error as SyncAPIError where error.status == 404 {
                // Cancelled meanwhile; the refresh below drops it.
                Log.sync.notice("Contact request \(request.spaceId, privacy: .public) is gone")
            }
            contactsGeneration += 1
            contactRequests.incoming.removeAll { $0.spaceId == request.spaceId }
        }
        syncNow()   // brings the new space and its key
        await refreshContacts()
    }

    /// Declines an incoming request or cancels an outgoing one.
    func dismiss(_ request: ContactRequest) async throws {
        try await call { engine in
            do {
                try await engine.api.deleteContactRequest(spaceId: request.spaceId)
            } catch let error as SyncAPIError where error.status == 404 {
                Log.sync.notice("Contact request \(request.spaceId, privacy: .public) is already gone")
            }
            contactsGeneration += 1
            contactRequests.incoming.removeAll { $0.spaceId == request.spaceId }
            contactRequests.outgoing.removeAll { $0.spaceId == request.spaceId }
        }
    }

    /// A one-time code that makes whoever enters it a contact, formatted for display. Shown once:
    /// the server only keeps its hash.
    func createContactCode() async throws -> String {
        try await call { engine in
            let id = SyncCrypto.newID()
            let key = SyncCrypto.randomBytes(32)
            let code = SyncCrypto.Invite.newCode()
            do {
                try await engine.api.createContactCode(
                    spaceId: id,
                    wrappedKey: try SyncCrypto.wrapSpaceKey(key, spaceId: id, memberUid: engine.identity.uid,
                                                           memberPublicKey: engine.identity.publicKey),
                    inviteId: SyncCrypto.Invite.id(code),
                    sealedKey: try SyncCrypto.Invite.sealSpaceKey(key, code: code, spaceId: id))
            } catch {
                throw Self.contactError(error, name: "")
            }
            engine.adoptSpaceKey(key, for: id)
            contactsGeneration += 1
            await loadContactCodes()
            return SyncCrypto.Invite.format(code)
        }
    }

    func revoke(_ code: ContactCode) async throws {
        try await call { try await $0.api.revokeContactCode(inviteId: code.inviteId) }
        contactsGeneration += 1
        contactCodes.removeAll { $0.inviteId == code.inviteId }
    }

    /// Enters someone's contact code: they're a contact right away (sharing the code was the consent).
    @discardableResult
    func addContact(_ invite: InvitePreview) async throws -> SyncContact {
        try await call { engine in
            let wrapped = try SyncCrypto.wrapSpaceKey(invite.spaceKey, spaceId: invite.spaceId, memberUid: engine.identity.uid,
                                                     memberPublicKey: engine.identity.publicKey)
            let space: RemoteSpace
            do {
                space = try await engine.api.acceptInvite(id: invite.inviteId, wrappedKey: wrapped)
            } catch let error as SyncAPIError where error.code == "invalid" {
                throw SyncAccountError.ownContactCode
            } catch let error as SyncAPIError where error.status == 404 {
                throw SyncAccountError.inviteNotFound
            } catch {
                throw Self.contactError(error, name: invite.name)
            }
            engine.adoptSpaceKey(invite.spaceKey, for: invite.spaceId)
            let them = space.members?.first { $0.uid != engine.identity.uid }
            let contact = SyncContact(id: space.id, name: them?.name ?? invite.name, uid: them?.uid)
            if !contacts.contains(where: { $0.id == contact.id }) { contacts.append(contact) }
            syncNow()
            return contact
        }
    }

    /// Ends the contact for both of you: everything you sent each other is deleted, and its items
    /// leave this Mac with the next sync.
    func remove(_ contact: SyncContact) async throws {
        try await call { engine in
            do {
                try await engine.api.deleteContact(spaceId: contact.id)
            } catch let error as SyncAPIError where error.status == 404 {
                Log.sync.notice("Contact \(contact.id, privacy: .public) is already gone")
            }
        }
        contacts.removeAll { $0.id == contact.id }
        syncNow()
    }

    /// Pending requests and open codes (not part of a sync tick). Announces requests that are new
    /// since the last look.
    func refreshContacts() async {
        guard engine != nil else { return }
        let generation = contactsGeneration
        do {
            let requests = try await call { try await $0.api.contactRequests() }
            let codes = try await call { try await $0.api.contactCodes() }
            lastContactsRefresh = clock()
            guard generation == contactsGeneration, engine != nil else { return }
            announceNewRequests(requests.incoming)
            if requests != contactRequests { contactRequests = requests }
            if codes != contactCodes { contactCodes = codes }
        } catch {
            Log.sync.notice("Can't load contact requests: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func loadContactCodes() async {
        guard let codes = try? await call({ try await $0.api.contactCodes() }) else { return }
        contactCodes = codes
    }

    private func announceNewRequests(_ incoming: [ContactRequest]) {
        let ids = Set(incoming.map(\.spaceId))
        defer { seenRequests = (seenRequests ?? []).union(ids) }
        // The first look of a session only shows them in Settings and the menu bar.
        guard let seen = seenRequests else { return }
        let new = incoming.filter { !seen.contains($0.spaceId) }
        guard let first = new.first else { return }
        notifications?.requestsArrived(new)
        onContactRequest?(new.count == 1 ? "\(first.name) wants to add you as a contact"
                                         : "\(new.count) people want to add you as a contact")
    }

    /// Others put something in a group or sent it: refresh who wrote what, keep it for the
    /// notifications at the end of the sync, and tell `onContactArrivals` about contacts' items.
    private func announce(_ arrivals: [SyncArrival]) {
        loadGroups()
        for arrival in arrivals {
            guard let found = notificationArrival(arrival) else { continue }
            pendingArrivals.append(found)
        }
        let fromContacts = arrivals.filter { contact(for: $0.spaceId) != nil && $0.category.isClip }
        let items = fromContacts.compactMap { UUID(uuidString: $0.itemID).flatMap(store.item(withID:)) }
        guard !items.isEmpty else { return }
        let senders = Set(fromContacts.compactMap { contact(for: $0.spaceId)?.name })
        onContactArrivals?(Self.arrivalText(items, from: senders.count == 1 ? senders.first : nil))
    }

    /// What an arrival is, for a notification's preview; nil when it's gone already.
    private func notificationArrival(_ arrival: SyncArrival) -> NotificationArrival? {
        let what: NotificationArrival.What
        let entryID: String
        switch arrival.category {
        case .history, .pinned:
            guard let id = UUID(uuidString: arrival.itemID), let item = store.item(withID: id) else { return nil }
            what = NotificationDiff.what(of: item)
            entryID = PanelEntry.clip(item).id
        case .secret:
            what = .secret
            entryID = "k-" + arrival.itemID
        case .snippet:
            guard let id = UUID(uuidString: arrival.itemID), let snippet = snippets.snippet(withID: id) else { return nil }
            what = .snippet(snippet.name)
            entryID = PanelEntry.snippet(snippet).id
        case .folder, .otp, .origin:
            return nil
        }
        return NotificationArrival(entryID: entryID, spaceId: arrival.spaceId, authorUid: arrival.authorUid, what: what,
                                   isPersonal: arrival.isPersonal, fromDevice: arrival.fromDevice)
    }

    /// What notifications compare from one sync to the next.
    func notificationSnapshot() -> NotificationSnapshot {
        let spaces = (try? context.fetch(FetchDescriptor<SyncSpace>())) ?? []
        let me = session?.uid
        var snapshot = NotificationSnapshot()
        for space in spaces {
            if space.isGroup {
                snapshot.groups[space.id] = .init(name: space.name.isEmpty ? "Group" : space.name, isOwner: space.isOwner,
                                                  members: space.memberNames, canSend: space.canSend,
                                                  canSeeSecrets: space.canSeeSecrets)
            } else if space.isDirect {
                snapshot.contacts[space.id] = .init(name: space.name.isEmpty ? "Contact" : space.name, ownedByMe: space.ownerUid == me)
            } else if space.isAuthenticator {
                snapshot.owned[space.id] = authenticators?.owned.first { $0.spaceID == space.id }?.issuer ?? ""
            }
        }
        for shared in authenticators?.shared ?? [] {
            snapshot.shared[shared.spaceId] = .init(ownerName: shared.ownerName, issuer: shared.issuer)
        }
        return snapshot
    }

    private func reportToNotifications(recordOnly: Bool) {
        let arrivals = pendingArrivals
        pendingArrivals = []
        guard let notifications, let me = session?.uid else { return }
        let snapshot = notificationSnapshot()
        notifications.observe(snapshot, arrivals: arrivals, me: me, own: ownActions, recordOnly: recordOnly)
        ownActions = ownActions.pruned(by: snapshot)
    }

    /// "Sam sent you “Report.pdf”", "Sam sent you 3 items", or for several senders "4 new items in your Inbox".
    static func arrivalText(_ items: [ClipItem], from sender: String?) -> String {
        guard let sender else { return "\(items.count) new items in your Inbox" }
        guard items.count == 1, let item = items.first else { return "\(sender) sent you \(items.count) items" }
        if let label = item.label { return "\(sender) sent you “\(label)”" }
        switch item.kind {
        case .image:
            return "\(sender) sent you an image"
        case .file:
            let files = item.fileURLs
            return files.count == 1 ? "\(sender) sent you “\(files[0].lastPathComponent)”" : "\(sender) sent you \(files.count) files"
        case .text, .richText:
            let line = item.preview.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            let short = line.count > 40 ? line.prefix(39).trimmingCharacters(in: .whitespaces) + "…" : line
            return short.isEmpty ? "\(sender) sent you some text" : "\(sender) sent you “\(short)”"
        }
    }

    // MARK: Errors

    private func fail(_ error: any Error) {
        Log.sync.error("Account action failed: \(String(describing: error), privacy: .public)")
        errorMessage = (error as? SyncCryptoError) != nil
            ? "This password can't unlock your synced data."
            : error.localizedDescription
        if let session {
            state = engine != nil ? .signedIn(email: session.email) : .needsPassword(email: session.email)
        } else {
            state = .signedOut
        }
    }
}

// MARK: - Passwordless (docs/features/passwordless.md)

/// This Mac waiting for another device to let it in: the number to show, and how it went.
nonisolated struct DeviceLoginProgress: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case waiting
        case denied
        case mismatch
        case expired
        case cancelled
        case failed(String)
    }
    var requestId: String
    var identifier: String
    var number: Int
    var expiresAt: Date
    var window: SessionWindow
    var status: Status = .waiting

    var isWaiting: Bool { status == .waiting }
}

/// This Mac recovering an account: the number contacts must pick, and when the server lets go.
nonisolated struct RecoveryProgress: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case waiting
        case denied
        case mismatch
        case cancelled
        case expired
        case failed(String)
    }
    var recoveryId: String
    var identifier: String
    var number: Int
    var releaseAt: Date
    var approvals = 0
    var needed = 1
    var status: Status = .waiting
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
}

extension SyncAccount {
    /// This Mac signs in without a password (its session ends at its window and wipes it).
    var isPasswordlessDevice: Bool { session?.isDeviceSession == true }

    /// When this Mac's sign-in ends (nil: indefinitely, or a password session).
    var sessionExpiresAt: Date? { session?.isDeviceSession == true ? session?.expiresAt : nil }

    /// Only this Mac and no recovery: losing it loses the synced data.
    var needsRecoveryWarning: Bool {
        recoveryLoaded && recoverySetup?.status != "active" && devices.count == 1
    }

    private var platformName: String { "macos" }

    // MARK: Sign up

    /// A passwordless account: this Mac makes every key, including its own device key, and is
    /// trusted indefinitely. `googleIdToken` verifies the email (it replaces `email`).
    func signUpPasswordless(email rawEmail: String?, googleIdToken: String? = nil, username rawUsername: String, inviteCode: String) async {
        clearMessages()
        let username = rawUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = Self.usernameProblem(username) {
            errorMessage = problem
            return
        }
        var signupCode: String?
        var groupCode: Data?
        if let code = SyncCrypto.Invite.parse(inviteCode) {
            groupCode = code
        } else if let code = SyncCrypto.Invite.normalizeSignupCode(inviteCode) {
            signupCode = code
        } else {
            errorMessage = (inviteCode.trimmingCharacters(in: .whitespaces).isEmpty
                            ? SyncAccountError.inviteRequired : SyncAccountError.invalidInviteCode).errorDescription
            return
        }
        state = .working("Creating your account…")
        do {
            let uid = SyncCrypto.newID()
            let ak = SyncCrypto.randomBytes(32)
            let priv = SyncCrypto.newPrivateKey()
            let pub = try SyncCrypto.publicKey(of: priv)
            let devicePriv = SyncCrypto.newPrivateKey()
            let personalId = SyncCrypto.newID()
            let spaceKey = SyncCrypto.randomBytes(32)
            let body = PasswordlessSignupRequest(
                email: googleIdToken == nil ? rawEmail.map(Self.normalize(email:)) : nil,
                googleIdToken: googleIdToken,
                username: username,
                signupCode: signupCode,
                groupInviteId: groupCode.map(SyncCrypto.Invite.id),
                uid: uid,
                publicKey: pub,
                wrappedPrivateKey: try SyncCrypto.seal(priv, key: ak, aad: SyncCrypto.AAD.privateKey(uid: uid)),
                personalSpace: .init(id: personalId, wrappedKey: try SyncCrypto.wrapSpaceKey(
                    spaceKey, spaceId: personalId, memberUid: uid, memberPublicKey: pub)),
                device: DeviceInfo(publicKey: try SyncCrypto.publicKey(of: devicePriv), name: deviceName, platform: platformName))
            let remote: RemoteSession
            do {
                remote = try await makeAPI().passwordlessSignup(body)
            } catch let error as SyncAPIError where error.code == "username_taken" {
                throw SyncAccountError.usernameTaken
            } catch let error as SyncAPIError where error.code == "conflict" {
                throw SyncAccountError.emailTaken
            }
            try adopt(remote, accountKey: ak, device: devicePriv, adopting: [remote.account.personalSpaceId: spaceKey])
        } catch {
            fail(error)
            return
        }
        if let groupCode {
            do {
                let preview = try await previewInvite(code: SyncCrypto.Invite.format(groupCode))
                try await join(preview)
                notice = "You joined “\(preview.name)”."
            } catch {
                errorMessage = "Your account is ready, but joining the group didn't work: \(error.localizedDescription)"
            }
        }
    }

    // MARK: Signing in on a new device

    /// Asks the account's signed-in devices to let this Mac in. Polls until one answers, the
    /// request expires or it's cancelled.
    func startDeviceLogin(identifier raw: String, window: SessionWindow, acknowledgement: String = "") async {
        clearMessages()
        guard window.isValid else {
            errorMessage = SyncAccountError.invalidWindow.errorDescription
            return
        }
        guard window.canStart(acknowledgement: acknowledgement) else {
            errorMessage = SyncAccountError.acknowledgementNeeded.errorDescription
            return
        }
        let identifier = raw.contains("@") ? Self.normalize(email: raw) : raw.trimmingCharacters(in: .whitespacesAndNewlines)
        deviceLoginTask?.cancel()
        do {
            let devicePriv = SyncCrypto.newPrivateKey()
            let devicePub = try SyncCrypto.publicKey(of: devicePriv)
            let api = makeAPI()
            let ticket = try await api.requestDeviceLogin(WindowedRequest(
                identifier: identifier, method: nil, device: DeviceInfo(publicKey: devicePub, name: deviceName, platform: platformName),
                window: window, acknowledgement: SessionWindow.acknowledgement))
            deviceLoginTicket = ticket
            deviceLogin = DeviceLoginProgress(
                requestId: ticket.requestId, identifier: identifier,
                number: PasswordlessCrypto.matchNumber(requestId: ticket.requestId, devicePublicKey: devicePub),
                expiresAt: Date(syncMillis: ticket.expiresAt), window: window)
            deviceLoginTask = Task { [weak self] in
                await self?.pollDeviceLogin(ticket: ticket, devicePrivateKey: devicePriv, api: api)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func pollDeviceLogin(ticket: DeviceLoginTicket, devicePrivateKey: Data, api: any SyncService) async {
        while !Task.isCancelled, deviceLogin?.requestId == ticket.requestId, deviceLogin?.isWaiting == true {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, deviceLogin?.requestId == ticket.requestId else { return }
            if clock() > Date(syncMillis: ticket.expiresAt).addingTimeInterval(5) {
                deviceLogin?.status = .expired
                return
            }
            let result: DeviceLoginPoll
            do {
                result = try await api.pollDeviceLogin(id: ticket.requestId, secret: ticket.secret)
            } catch let error as SyncAPIError where error.isRateLimited || error.isNetwork {
                continue
            } catch {
                deviceLogin?.status = .failed(error.localizedDescription)
                return
            }
            switch result.status {
            case "pending": continue
            case "approved":
                await finishDeviceLogin(result, ticket: ticket, devicePrivateKey: devicePrivateKey)
                return
            case "denied": deviceLogin?.status = .denied
            case "mismatch": deviceLogin?.status = .mismatch
            case "cancelled": deviceLogin?.status = .cancelled
            case "expired": deviceLogin?.status = .expired
            default: deviceLogin?.status = .failed("This sign-in request can't be used any more. Start again.")
            }
            return
        }
    }

    private func finishDeviceLogin(_ result: DeviceLoginPoll, ticket: DeviceLoginTicket, devicePrivateKey: Data) async {
        guard let token = result.token, let account = result.account, let wrapped = result.wrappedAccountKey else {
            deviceLogin?.status = .failed("The approval was incomplete. Start again.")
            return
        }
        do {
            let ak = try PasswordlessCrypto.unwrapAccountKey(wrapped, uid: account.uid, requestId: ticket.requestId,
                                                             devicePrivateKey: devicePrivateKey)
            try adopt(RemoteSession(token: token, expiresAt: result.expiresAt, account: account), accountKey: ak, device: devicePrivateKey)
            deviceLogin = nil
            notice = "This Mac is signed in."
        } catch {
            deviceLogin?.status = .failed("The approval couldn't be opened on this Mac. Start again.")
        }
    }

    /// Stops waiting (and tells the server, so the other devices stop asking).
    func cancelDeviceLogin() {
        deviceLoginTask?.cancel()
        deviceLoginTask = nil
        if let ticket = deviceLoginTicket {
            let api = makeAPI()
            Task { try? await api.cancelDeviceLogin(id: ticket.requestId, secret: ticket.secret) }
        }
        deviceLoginTicket = nil
        deviceLogin = nil
    }

    // MARK: Approving new devices

    /// Reloads what the heads `security` revision covers: device requests, recoveries both ways,
    /// the recovery setup and the device list. Announces new requests once.
    func refreshSecurity() async {
        guard let api = engine?.api else { return }
        async let requests = try? api.deviceRequests()
        async let invitations = try? api.recoveryInvitations()
        async let help = try? api.recoveryRequests()
        async let mine = try? api.accountRecoveries()
        async let setup = try? api.recoverySetup()
        let (r, i, h, m) = await (requests, invitations, help, mine)
        let s: RecoverySetupState?? = await setup
        if let r, r != deviceRequests { deviceRequests = r }
        if let i, i != recoveryInvitations { recoveryInvitations = i }
        if let h, h != recoveryHelpRequests { recoveryHelpRequests = h }
        if let m, m != accountRecoveries { accountRecoveries = m }
        if let s {
            if s != recoverySetup { recoverySetup = s }
            recoveryLoaded = true
        }
        await refreshDevices()
        announceSecurity()
    }

    private func announceSecurity() {
        var alerts: [String] = []
        for request in deviceRequests where announcedSecurity.insert("device:\(request.id)").inserted {
            alerts.append("“\(request.deviceName ?? PasswordlessText.platform(request.platform))” wants to sign in to your Sync account")
        }
        for recovery in accountRecoveries where announcedSecurity.insert("recovery:\(recovery.id)").inserted {
            alerts.append("Someone started recovering your Sync account. Cancel it if it isn't you.")
        }
        for help in recoveryHelpRequests where announcedSecurity.insert("help:\(help.id)").inserted {
            alerts.append("\(help.name) is recovering their account and needs your approval")
        }
        for invitation in recoveryInvitations where !invitation.accepted && announcedSecurity.insert("invite:\(invitation.id)").inserted {
            alerts.append("\(invitation.name) asked you to be their recovery contact")
        }
        for alert in alerts { onSecurityAlert?(alert) }
    }

    /// The approver's side of number matching: the pick is checked here, against the number this
    /// Mac derives from the new device's key, before the account key is wrapped to it.
    func approve(_ request: PendingDeviceRequest, picked number: Int) async throws {
        let session = try requireSession()
        let correct = PasswordlessCrypto.matchNumber(requestId: request.id, devicePublicKey: request.devicePublicKey)
        guard number == correct else {
            // Tell the server, which closes the request; then say so.
            try? await call { try await $0.api.approveDeviceRequest(id: request.id, number: number, wrappedAccountKey: nil) }
            deviceRequests.removeAll { $0.id == request.id }
            throw SyncAccountError.numberMismatch
        }
        let wrapped = try PasswordlessCrypto.wrapAccountKey(session.accountKey, uid: session.uid, requestId: request.id,
                                                            devicePublicKey: request.devicePublicKey)
        do {
            try await call { try await $0.api.approveDeviceRequest(id: request.id, number: number, wrappedAccountKey: wrapped) }
        } catch let error as SyncAPIError where error.code == "number_mismatch" {
            deviceRequests.removeAll { $0.id == request.id }
            throw SyncAccountError.numberMismatch
        }
        deviceRequests.removeAll { $0.id == request.id }
        Task { await refreshDevices() }
    }

    /// `block`: "This wasn't me" (that source is blocked and new requests pause for a while).
    func deny(_ request: PendingDeviceRequest, block: Bool) async throws {
        try await call { try await $0.api.denyDeviceRequest(id: request.id, block: block) }
        deviceRequests.removeAll { $0.id == request.id }
    }

    // MARK: Session windows

    /// Wipes this Mac when its window ends, to the second.
    private func scheduleExpiry() {
        expiryTask?.cancel()
        guard session?.isDeviceSession == true, let ends = session?.expiresAt else { return }
        expiryTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let left = ends.timeIntervalSince(self.clock())
                if left <= 0 { break }
                // Re-checks at least every minute, so a sleeping Mac catches up when it wakes.
                try? await Task.sleep(for: .seconds(min(left, 60)))
            }
            guard !Task.isCancelled else { return }
            self?.windowEnded()
        }
    }

    /// The window ended (or the server signed this device out): sign out and remove everything
    /// of the account from this Mac, personal history included.
    func windowEnded(message: String? = nil) {
        if let token = session?.token {
            let api = makeService { token }
            Task { try? await api.logout() }
        }
        deviceLoginTask?.cancel()
        forgetLocally(includingPersonal: true)
        notice = message ?? "This Mac's sign-in window ended, so it signed out of Sync and removed its synced data. Sign in again from another device to continue."
    }

    /// Any device may shorten any device's window; only this Mac may lengthen its own.
    func changeWindow(of device: SyncDevice, to window: SessionWindow, acknowledgement: String = "") async throws {
        guard window.isValid else { throw SyncAccountError.invalidWindow }
        guard window.canStart(acknowledgement: acknowledgement) else { throw SyncAccountError.acknowledgementNeeded }
        let updated = try await call {
            try await $0.api.setSessionWindow(id: device.id, window: window, acknowledgement: SessionWindow.acknowledgement)
        }
        if device.isCurrent, var stored = session {
            stored.expiresAt = updated.expiresAt.map(Date.init(syncMillis:))
            session = stored
            credentials.save(stored)
            scheduleExpiry()
        }
        await refreshDevices()
    }

    // MARK: Switching an existing account

    /// Makes this Mac a passwordless device (signed in indefinitely). `retirePassword` removes the
    /// password too; the server refuses while another device still signs in with it.
    func switchToPasswordless(password: String, retirePassword: Bool) async -> Bool {
        clearMessages()
        guard var stored = session, let api = engine?.api else { return false }
        do {
            let kdf = try checkedKDF(try await api.prelogin(email: stored.email), email: stored.email)
            let keys = try await SyncCrypto.derivePasswordKeys(password: password, salt: kdf.salt, iterations: kdf.iterations)
            let devicePriv = stored.devicePrivateKey ?? SyncCrypto.newPrivateKey()
            let result: PasswordlessSwitch
            do {
                result = try await api.switchToPasswordless(authKey: keys.authKey, devicePublicKey: try SyncCrypto.publicKey(of: devicePriv),
                                                            retirePassword: retirePassword)
            } catch let error as SyncAPIError where error.code == "invalid_credentials" {
                errorMessage = "The password is wrong."
                return false
            } catch let error as SyncAPIError where error.code == "password_devices" {
                errorMessage = "Other devices still sign in with your password (Windows needs it). Sign them out under Devices first, or keep the password."
                return false
            }
            stored.devicePrivateKey = devicePriv
            stored.isDeviceSession = true
            stored.expiresAt = result.session.expiresAt.map(Date.init(syncMillis:))
            session = stored
            credentials.save(stored)
            rememberAccount(result.account)
            scheduleExpiry()
            notice = retirePassword
                ? "This Mac is now passwordless, and the password was removed. New devices sign in with your approval."
                : "This Mac is now passwordless. Your password still works on other devices."
            await refreshDevices()
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    /// Deletes a passwordless account; the username, typed, confirms it.
    func deletePasswordlessAccount(confirm: String) async -> Bool {
        clearMessages()
        do {
            try await call { try await $0.api.deletePasswordlessAccount(confirm: confirm) }
            forgetLocally(includingPersonal: true)
            notice = "Your account and synced data were deleted."
            return true
        } catch let error as SyncAPIError where error.code == "invalid" {
            errorMessage = "Type your username exactly to confirm."
        } catch {
            errorMessage = error.localizedDescription
        }
        return false
    }

    /// Verifies (or changes) the email with a Google ID token.
    func verifyEmail(googleIdToken: String) async throws {
        let account = try await call { try await $0.api.setEmail(nil, googleIdToken: googleIdToken) }
        rememberAccount(account)
        if var stored = session, stored.email != account.email {
            stored.email = account.email
            session = stored
            credentials.save(stored)
            state = .signedIn(email: account.email)
        }
        notice = "Your email is verified."
    }

    // MARK: Recovery (owner)

    /// Splits the account key between `contacts` (1 or 2) and the server, wrapping each share to
    /// that contact's key. They must accept before it's active.
    func setUpRecovery(with contacts: [SyncContact]) async throws {
        let session = try requireSession()
        guard (1...2).contains(contacts.count) else { throw SyncAccountError.notSaved }
        let setupId = SyncCrypto.newID()
        let shares = PasswordlessCrypto.split(session.accountKey, into: contacts.count + 1)
        var wrapped: [(uid: String, wrappedShare: Data)] = []
        for (index, contact) in contacts.enumerated() {
            guard let uid = contact.uid else { throw SyncAccountError.unknownUsername(contact.name) }
            let user = try await call { try await $0.api.user(id: uid) }
            let share = try PasswordlessCrypto.wrap(shares[index], to: user.publicKey,
                                                    info: PasswordlessCrypto.shareInfo(setupId: setupId),
                                                    aad: PasswordlessCrypto.shareAAD(setupId: setupId, contactUid: uid))
            wrapped.append((uid, share))
        }
        let escrow = shares[contacts.count]
        recoverySetup = try await call { try await $0.api.setUpRecovery(setupId: setupId, contacts: wrapped, escrowShare: escrow) }
        recoveryLoaded = true
    }

    func removeRecovery() async throws {
        try await call { try await $0.api.deleteRecovery() }
        recoverySetup = nil
    }

    /// Someone may be taking over the account: stop it (new recoveries then wait a day).
    func cancel(_ recovery: AccountRecovery) async throws {
        try await call { try await $0.api.cancelAccountRecovery(id: recovery.id) }
        accountRecoveries.removeAll { $0.id == recovery.id }
    }

    // MARK: Recovery (contact)

    func accept(_ invitation: RecoveryInvitation) async throws {
        try await call { try await $0.api.acceptRecoveryInvitation(setupId: invitation.setupId) }
        await refreshSecurity()
    }

    func decline(_ invitation: RecoveryInvitation) async throws {
        try await call { try await $0.api.declineRecoveryInvitation(setupId: invitation.setupId) }
        recoveryInvitations.removeAll { $0.id == invitation.id }
    }

    /// The contact's side: check the number, open your share and wrap it to their new device.
    func approve(_ help: RecoveryHelpRequest, picked number: Int) async throws {
        let session = try requireSession()
        let correct = PasswordlessCrypto.matchNumber(requestId: help.id, devicePublicKey: help.devicePublicKey)
        guard number == correct else {
            try? await call { try await $0.api.approveRecovery(id: help.id, number: number, wrappedShare: nil) }
            recoveryHelpRequests.removeAll { $0.id == help.id }
            throw SyncAccountError.numberMismatch
        }
        let share = try PasswordlessCrypto.unwrap(help.wrappedShare, privateKey: session.privateKey,
                                                  info: PasswordlessCrypto.shareInfo(setupId: help.setupId),
                                                  aad: PasswordlessCrypto.shareAAD(setupId: help.setupId, contactUid: session.uid))
        let rewrapped = try PasswordlessCrypto.wrap(share, to: help.devicePublicKey,
                                                    info: PasswordlessCrypto.recoveredInfo(recoveryId: help.id),
                                                    aad: PasswordlessCrypto.recoveredAAD(recoveryId: help.id, holder: session.uid))
        try await call { try await $0.api.approveRecovery(id: help.id, number: number, wrappedShare: rewrapped) }
        recoveryHelpRequests.removeAll { $0.id == help.id }
    }

    func deny(_ help: RecoveryHelpRequest) async throws {
        try await call { try await $0.api.denyRecovery(id: help.id) }
        recoveryHelpRequests.removeAll { $0.id == help.id }
    }

    // MARK: Recovering on a new device

    /// Starts recovering with contacts. The wait (72 h) survives quitting the app.
    func startRecovery(identifier raw: String, window: SessionWindow, acknowledgement: String = "") async {
        clearMessages()
        guard window.isValid else {
            errorMessage = SyncAccountError.invalidWindow.errorDescription
            return
        }
        guard window.canStart(acknowledgement: acknowledgement) else {
            errorMessage = SyncAccountError.acknowledgementNeeded.errorDescription
            return
        }
        let identifier = raw.contains("@") ? Self.normalize(email: raw) : raw.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let devicePriv = SyncCrypto.newPrivateKey()
            let devicePub = try SyncCrypto.publicKey(of: devicePriv)
            let ticket = try await makeAPI().startRecovery(WindowedRequest(
                identifier: identifier, method: "contacts",
                device: DeviceInfo(publicKey: devicePub, name: deviceName, platform: platformName),
                window: window, acknowledgement: SessionWindow.acknowledgement))
            let pending = PendingRecovery(recoveryId: ticket.recoveryId, secret: ticket.secret, devicePrivateKey: devicePriv,
                                          identifier: identifier, releaseAt: Date(syncMillis: ticket.releaseAt),
                                          expiresAt: Date(syncMillis: ticket.expiresAt), windowMs: window.milliseconds)
            credentials.savePendingRecovery(pending)
            resumeRecovery(pending)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Picks a stored recovery back up (at launch).
    func resumePendingRecovery() {
        guard session == nil, recovery == nil, let pending = credentials.pendingRecovery() else { return }
        if clock() > pending.expiresAt {
            credentials.savePendingRecovery(nil)
            return
        }
        resumeRecovery(pending)
    }

    private func resumeRecovery(_ pending: PendingRecovery) {
        let pub = (try? SyncCrypto.publicKey(of: pending.devicePrivateKey)) ?? Data()
        recovery = RecoveryProgress(recoveryId: pending.recoveryId, identifier: pending.identifier,
                                    number: PasswordlessCrypto.matchNumber(requestId: pending.recoveryId, devicePublicKey: pub),
                                    releaseAt: pending.releaseAt)
        recoveryTask?.cancel()
        recoveryTask = Task { [weak self] in await self?.pollRecovery(pending) }
    }

    private func pollRecovery(_ pending: PendingRecovery) async {
        let api = makeAPI()
        var first = true
        while !Task.isCancelled, recovery?.recoveryId == pending.recoveryId, recovery?.status == .waiting {
            if !first { try? await Task.sleep(for: .seconds(15)) }
            first = false
            guard !Task.isCancelled else { return }
            let result: RecoveryPoll
            do {
                result = try await api.pollRecovery(id: pending.recoveryId, secret: pending.secret)
            } catch let error as SyncAPIError where error.isRateLimited || error.isNetwork {
                continue
            } catch {
                recovery?.status = .failed(error.localizedDescription)
                return
            }
            switch result.status {
            case "waiting":
                recovery?.approvals = result.approvals ?? 0
                recovery?.needed = result.needed ?? 1
                if let releaseAt = result.releaseAt { recovery?.releaseAt = Date(syncMillis: releaseAt) }
                continue
            case "ready":
                finishRecovery(result, pending: pending)
                return
            case "denied": recovery?.status = .denied
            case "mismatch": recovery?.status = .mismatch
            case "cancelled": recovery?.status = .cancelled
            case "expired": recovery?.status = .expired
            default: recovery?.status = .failed("This recovery can't be used any more.")
            }
            credentials.savePendingRecovery(nil)
            return
        }
    }

    /// Opens every share with this Mac's key, puts the account key back together and signs in.
    private func finishRecovery(_ result: RecoveryPoll, pending: PendingRecovery) {
        do {
            guard let token = result.token, let account = result.account, let escrow = result.escrowShare,
                  let contactShares = result.shares, !contactShares.isEmpty else { throw SyncAccountError.recoveryShareMissing }
            var shares = try contactShares.map {
                try PasswordlessCrypto.unwrap($0.wrappedShare, privateKey: pending.devicePrivateKey,
                                              info: PasswordlessCrypto.recoveredInfo(recoveryId: pending.recoveryId),
                                              aad: PasswordlessCrypto.recoveredAAD(recoveryId: pending.recoveryId, holder: $0.uid))
            }
            shares.append(try PasswordlessCrypto.unwrap(escrow, privateKey: pending.devicePrivateKey,
                                                        info: PasswordlessCrypto.recoveredInfo(recoveryId: pending.recoveryId),
                                                        aad: PasswordlessCrypto.recoveredAAD(recoveryId: pending.recoveryId, holder: "server")))
            let ak = PasswordlessCrypto.combine(shares)
            try adopt(RemoteSession(token: token, expiresAt: result.expiresAt, account: account), accountKey: ak,
                      device: pending.devicePrivateKey)
            credentials.savePendingRecovery(nil)
            recovery = nil
            notice = "Your account is recovered. Set up recovery again: the old shares were used."
        } catch {
            credentials.savePendingRecovery(nil)
            recovery?.status = .failed("The recovered key didn't open your account. Ask your contacts and start again.")
        }
    }

    /// Gives up on the recovery here (the server closes it too).
    func cancelRecoveryHere() {
        recoveryTask?.cancel()
        if let pending = credentials.pendingRecovery() {
            let api = makeAPI()
            Task { try? await api.cancelRecovery(id: pending.recoveryId, secret: pending.secret) }
        }
        credentials.savePendingRecovery(nil)
        recovery = nil
    }

    func dismissRecovery() {
        recoveryTask?.cancel()
        recovery = nil
    }

    func dismissDeviceLogin() {
        deviceLoginTask?.cancel()
        deviceLogin = nil
    }

    private func requireSession() throws -> StoredSyncSession {
        guard let session, engine != nil else { throw SyncAccountError.notSignedIn }
        return session
    }
}

// MARK: - Keychain-backed secrets for sync

extension SecretStore: SyncSecretSource {
    var syncSecrets: [SecretRef] { SecretVault.list() }

    func syncValue(id: String) -> String? { SecretVault.value(id: id) }

    func syncNotes(id: String) -> String? { SecretVault.notes(id: id) }

    func syncUpsert(id: String, name: String, value: String, spaceID: String?, folderID: UUID?,
                    username: String?, urls: [String], notes: String?, origin: String?) {
        if let existing = SecretVault.list().first(where: { $0.id.lowercased() == id.lowercased() }) {
            SecretVault.update(id: existing.id, name: name, value: value,
                               folder: existing.folderID == folderID ? nil : .some(folderID),
                               username: .some(username), urls: urls, notes: .some(notes), origin: .some(origin))
        } else {
            SecretVault.add(name: name, value: value, id: id, spaceID: spaceID, folderID: folderID,
                            username: username, urls: urls, notes: notes, origin: origin)
        }
    }

    func syncDelete(id: String) {
        for ref in SecretVault.list() where ref.id.lowercased() == id.lowercased() {
            SecretVault.delete(id: ref.id)
        }
    }

    func syncDidChange() {
        reload()
    }
}
