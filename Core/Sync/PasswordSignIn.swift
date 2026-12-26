import Foundation

// Signing in with a Clipboard2 password (docs/features/origin-identity.md → Linking): only for an
// account from before Origin, on a device that isn't signed in to it, so it can be linked. New
// accounts have no password. The password never leaves the device: the server sees a key derived from it.

nonisolated struct KDFParams: Codable, Sendable, Equatable {
    var alg: String? = "pbkdf2-sha256"
    var salt: Data
    var iterations: Int
}

nonisolated protocol PasswordService: Sendable {
    func prelogin(email: String) async throws -> KDFParams
    func login(email: String, authKey: Data, deviceName: String?) async throws -> RemoteSession
}

private func unsupported() -> SyncAPIError { .server(status: 404, code: "not_found", message: "", retryAfter: nil) }

extension SyncService {
    func prelogin(email: String) async throws -> KDFParams { throw unsupported() }
    func login(email: String, authKey: Data, deviceName: String?) async throws -> RemoteSession { throw unsupported() }
}

extension SyncAPI {
    nonisolated private struct EmailBody: Codable { var email: String }
    nonisolated private struct PreloginBody: Codable { var kdf: KDFParams }
    nonisolated private struct LoginBody: Codable {
        var email: String; var authKey: Data; var deviceName: String?; var platform: String? = SyncConfig.platform
    }

    func prelogin(email: String) async throws -> KDFParams {
        try await send("POST", "v1/auth/prelogin", body: EmailBody(email: email), as: PreloginBody.self, authenticated: false).kdf
    }

    func login(email: String, authKey: Data, deviceName: String?) async throws -> RemoteSession {
        try await send("POST", "v1/auth/login", body: LoginBody(email: email, authKey: authKey, deviceName: deviceName),
                       as: RemoteSession.self, authenticated: false)
    }
}

nonisolated enum PasswordSignInError: LocalizedError, Equatable {
    case unsafeSettings
    case noPassword
    case wrongPassword

    var errorDescription: String? {
        switch self {
        case .unsafeSettings:
            "The sync service asked for password settings outside the safe range, so your password wasn't used. Try again later."
        case .noPassword: "This account has no password. Use “Sign in with Origin”."
        case .wrongPassword: "Wrong email or password."
        }
    }
}

nonisolated enum PasswordSignIn {
    static func normalize(email: String) -> String { email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    /// A password session and the account key it opens.
    static func run(api: any SyncService, email rawEmail: String, password: String,
                    deviceName: String?) async throws -> (session: RemoteSession, accountKey: Data) {
        let email = normalize(email: rawEmail)
        let kdf = try await api.prelogin(email: email)
        // Checked before the password is put through them: a server can't ask for a weak derivation.
        guard kdf.alg == nil || kdf.alg == "pbkdf2-sha256", SyncConfig.kdfIterationRange.contains(kdf.iterations), kdf.salt.count >= 16
        else { throw PasswordSignInError.unsafeSettings }
        let keys = try await SyncCrypto.derivePasswordKeys(password: password, salt: kdf.salt, iterations: kdf.iterations)
        let remote: RemoteSession
        do {
            remote = try await api.login(email: email, authKey: keys.authKey, deviceName: deviceName)
        } catch let error as SyncAPIError where error.code == "invalid_credentials" {
            throw PasswordSignInError.wrongPassword
        }
        guard let wrapped = remote.account.wrappedAccountKey else { throw PasswordSignInError.noPassword }
        return (remote, try SyncCrypto.open(wrapped, key: keys.wrapKey, aad: SyncCrypto.AAD.accountKey(uid: remote.account.uid)))
    }
}
