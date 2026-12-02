import AuthenticationServices
import OriginIdentity

// Sign in with Origin, the web part (docs/features/origin-identity.md), for the Mac and iOS apps:
// Origin's own pages in the system's secure browser sheet, back to `clipboard2://auth`. Clipboard2
// keeps its own session, never Origin's: the tokens stay in memory, the server checks the access
// token once, and `end` revokes the sign-in.

/// One Origin sign-in for one Clipboard2 step.
nonisolated struct OriginGrant: Sendable {
    var accessToken: String
    /// Signs the Origin sign-in out (revokes its tokens). Call it once the server has seen the token.
    var end: @Sendable () async -> Void
}

@MainActor
enum OriginWebSignIn {
    /// Clipboard2 in Origin's clients.json: open to any Origin account, native return address.
    static let config = OriginIdentityConfig(clientID: "clipboard2", redirectURI: URL(string: "clipboard2://auth")!)

    /// Throws `OriginIdentityError.cancelled` when the person closes the sheet.
    static func run(from anchor: ASPresentationAnchor, createAccount: Bool = false, deviceName: String?) async throws -> OriginGrant {
        let identity = OriginIdentity(config: config, store: MemoryTokenStore())
        try await identity.signIn(from: anchor, createAccount: createAccount, deviceName: deviceName)
        let token = try await identity.accessToken()
        return OriginGrant(accessToken: token, end: { await identity.signOut() })
    }

    /// Nothing to tell the person when they closed the sheet themselves.
    static func isCancel(_ error: any Error) -> Bool { (error as? OriginIdentityError) == .cancelled }
}

/// Tokens in memory only, for the length of one step.
private nonisolated final class MemoryTokenStore: TokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: TokenSet?

    func load() -> TokenSet? { lock.withLock { tokens } }
    func save(_ tokens: TokenSet?) { lock.withLock { self.tokens = tokens } }
}
