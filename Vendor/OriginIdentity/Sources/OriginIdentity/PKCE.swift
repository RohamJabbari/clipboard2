import CryptoKit
import Foundation
import Security

/// PKCE (RFC 7636), S256: the verifier stays here, the challenge goes to identity.
public struct PKCE: Sendable {
    public let verifier: String
    public let challenge: String

    public init() {
        self.init(verifier: Self.randomString(bytes: 32))
    }

    init(verifier: String) {
        self.verifier = verifier
        self.challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
    }

    static func randomString(bytes count: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        precondition(status == errSecSuccess, "no system randomness")
        return Data(bytes).base64URL
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// The address that starts a sign-in, and what the return address must carry.
struct AuthorizationRequest {
    let url: URL
    let pkce: PKCE
    let state: String

    init(config: OriginIdentityConfig, createAccount: Bool, deviceName: String?) {
        pkce = PKCE()
        state = PKCE.randomString(bytes: 16)
        var parts = URLComponents(url: config.baseURL.appendingPathComponent("authorize"), resolvingAgainstBaseURL: false)!
        var items = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: config.clientID),
            URLQueryItem(name: "redirect_uri", value: config.redirectURI.absoluteString),
            URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
        ]
        if let scope = config.scope { items.append(URLQueryItem(name: "scope", value: scope)) }
        if let deviceName { items.append(URLQueryItem(name: "device_name", value: deviceName)) }
        if createAccount { items.append(URLQueryItem(name: "screen", value: "signup")) }
        parts.queryItems = items
        url = parts.url!
    }

    /// The code from the return address, after checking its state.
    func code(from callback: URL) throws -> String {
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let value = { (name: String) in items.first { $0.name == name }?.value }
        if let error = value("error") {
            throw error == "access_denied" ? OriginIdentityError.cancelled : OriginIdentityError.server(code: error, description: value("error_description"))
        }
        guard value("state") == state, let code = value("code") else { throw OriginIdentityError.badCallback }
        return code
    }
}
