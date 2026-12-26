import Foundation

/// Where Origin Identity is and who this app is there.
public struct OriginIdentityConfig: Sendable {
    /// Origin Identity's public address: its own origin (id.originkit.net),
    /// so no app's page can script it.
    public static let defaultBaseURL = URL(string: "https://id.originkit.net/identity")!

    /// The identity pages, `defaultBaseURL` unless the app points elsewhere.
    public var baseURL: URL
    /// The app's id in identity's clients.json, e.g. `raha`.
    public var clientID: String
    /// The registered return address, e.g. `raha://auth`.
    public var redirectURI: URL
    /// `read` or `read write` (the default).
    public var scope: String?
    /// Keychain service the tokens are stored under.
    public var keychainService: String

    public init(baseURL: URL = OriginIdentityConfig.defaultBaseURL, clientID: String, redirectURI: URL, scope: String? = nil, keychainService: String? = nil) {
        self.baseURL = baseURL
        self.clientID = clientID
        self.redirectURI = redirectURI
        self.scope = scope
        self.keychainService = keychainService ?? "origin.identity.\(clientID)"
    }

    func endpoint(_ path: String) -> URL {
        baseURL.appendingPathComponent("api/oauth/\(path)")
    }
}

/// The tokens of one sign-in. The refresh token is single use.
public struct TokenSet: Codable, Equatable, Sendable {
    public var accessToken: String
    public var refreshToken: String
    public var expiresAt: Date
    public var scope: String
}

/// The reply of the token endpoint.
struct TokenResponse: Decodable {
    let access_token: String
    let refresh_token: String
    let expires_in: Double
    let scope: String

    func tokens(now: Date = Date()) -> TokenSet {
        TokenSet(accessToken: access_token, refreshToken: refresh_token, expiresAt: now.addingTimeInterval(expires_in), scope: scope)
    }
}

/// What a TV shows while the person approves on their phone.
public struct DeviceAuthorization: Decodable, Sendable {
    public let device_code: String
    /// Show it on screen, e.g. `BCDF-GHJK`.
    public let user_code: String
    public let verification_uri: URL
    /// Show it as a QR code.
    public let verification_uri_complete: URL
    public let expires_in: Double
    public let interval: Double
}

/// The signed-in account.
public struct OriginUser: Decodable, Sendable {
    public let sub: String
    public let username: String
    public let display_name: String?
    public let email: String?
    /// A `data:image/...` URL.
    public let avatar: String?
}

public enum OriginIdentityError: Error, Equatable {
    /// The person closed the sign-in sheet.
    case cancelled
    /// The return address did not carry this sign-in's state or a code.
    case badCallback
    /// No sign-in, or it has ended (revoked, reused, expired). Sign in again.
    case signedOut
    /// An RFC 6749 error from identity, e.g. `access_denied` or `expired_token`.
    case server(code: String, description: String?)
    case invalidResponse
}

struct OAuthErrorBody: Decodable {
    let error: String
    let error_description: String?
}
