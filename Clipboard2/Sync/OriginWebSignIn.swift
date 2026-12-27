import AuthenticationServices
import OriginIdentity

// Sign in with Origin, the web part (docs/features/origin-identity.md), for the Mac and iOS apps:
// Origin's own pages in the system's secure browser sheet, back to `clipboard2://auth`. Clipboard2
// keeps its own session: the tokens stay in memory while the server checks the access token. A step
// that succeeds keeps the sign-in for approving Origin sign-ins (OriginApprovals); `end` revokes it.

@MainActor
enum OriginWebSignIn {
    /// Clipboard2 in Origin's clients.json: open to any Origin account, native return address.
    nonisolated static let config = OriginIdentityConfig(clientID: "clipboard2", redirectURI: URL(string: "clipboard2://auth")!)

    /// Throws `OriginIdentityError.cancelled` when the person closes the sheet.
    static func run(from anchor: ASPresentationAnchor, createAccount: Bool = false, deviceName: String?) async throws -> OriginGrant {
        let store = MemoryTokenStore()
        let identity = OriginIdentity(config: config, store: store)
        try await identity.signIn(from: anchor, createAccount: createAccount, deviceName: deviceName)
        let token = try await identity.accessToken()
        return OriginGrant(accessToken: token, end: { await identity.signOut() },
                           keep: { await OriginApprovals.shared.keep(store.load()) })
    }

    /// Nothing to tell the person when they closed the sheet themselves.
    static func isCancel(_ error: any Error) -> Bool { (error as? OriginIdentityError) == .cancelled }
}

/// Tokens in memory, for the length of one step (`keep` moves them to the Keychain).
private nonisolated final class MemoryTokenStore: TokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: TokenSet?

    func load() -> TokenSet? { lock.withLock { tokens } }
    func save(_ tokens: TokenSet?) { lock.withLock { self.tokens = tokens } }
}
