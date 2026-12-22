import Foundation

/// One app's sign-in with Origin Identity: tokens in the Keychain, refreshed
/// before they expire, and sent with every API request.
///
/// ```swift
/// let identity = OriginIdentity(config: .init(
///     clientID: "raha", redirectURI: URL(string: "raha://auth")!))   // baseURL: defaultBaseURL
/// try await identity.signIn(from: window)                // iOS and macOS
/// let (data, _) = try await identity.data(for: URLRequest(url: apiURL))
/// ```
///
/// On a TV, use `startDeviceFlow` and `completeDeviceFlow` instead of `signIn`.
public actor OriginIdentity {
    public nonisolated let config: OriginIdentityConfig
    private let store: TokenStore
    private let session: URLSession
    private var tokens: TokenSet?
    private var refreshing: Task<TokenSet, Error>?

    public init(config: OriginIdentityConfig, store: TokenStore? = nil, session: URLSession = .shared) {
        self.config = config
        self.store = store ?? KeychainStore(service: config.keychainService)
        self.session = session
        self.tokens = self.store.load()
    }

    public var isSignedIn: Bool { tokens != nil }

    private func set(_ new: TokenSet?) {
        tokens = new
        store.save(new)
    }

    /// Exchange the code of a finished sign-in for tokens.
    func finishSignIn(request: AuthorizationRequest, callback: URL) async throws {
        let code = try request.code(from: callback)
        let reply: TokenResponse = try await post("token", [
            "grant_type": "authorization_code",
            "code": code,
            "code_verifier": request.pkce.verifier,
            "redirect_uri": config.redirectURI.absoluteString,
        ])
        set(reply.tokens())
    }

    /// A valid access token, refreshed first if it expires within a minute.
    public func accessToken() async throws -> String {
        guard let tokens else { throw OriginIdentityError.signedOut }
        if tokens.expiresAt.timeIntervalSinceNow > 60 { return tokens.accessToken }
        return try await refresh().accessToken
    }

    /// New tokens from the refresh token. Concurrent callers share one refresh,
    /// because a refresh token works once: reusing it ends the sign-in.
    @discardableResult
    public func refresh() async throws -> TokenSet {
        if let refreshing { return try await refreshing.value }
        guard let current = tokens else { throw OriginIdentityError.signedOut }
        let task = Task { () throws -> TokenSet in
            let reply: TokenResponse = try await post("token", ["grant_type": "refresh_token", "refresh_token": current.refreshToken])
            return reply.tokens()
        }
        refreshing = task
        defer { refreshing = nil }
        do {
            let new = try await task.value
            set(new)
            return new
        } catch OriginIdentityError.server(code: "invalid_grant", description: _) {
            set(nil)
            throw OriginIdentityError.signedOut
        }
    }

    /// Send a request with the access token. On a 401 it refreshes once and retries.
    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var request = request
        request.setValue("Bearer \(try await accessToken())", forHTTPHeaderField: "Authorization")
        let (data, response) = try await send(request)
        guard response.statusCode == 401 else { return (data, response) }
        request.setValue("Bearer \(try await refresh().accessToken)", forHTTPHeaderField: "Authorization")
        return try await send(request)
    }

    public func userInfo() async throws -> OriginUser {
        let (data, response) = try await data(for: URLRequest(url: config.endpoint("userinfo")))
        guard response.statusCode == 200 else { throw OriginIdentityError.invalidResponse }
        return try JSONDecoder().decode(OriginUser.self, from: data)
    }

    /// Start signing in a TV: show `user_code` and a QR code of `verification_uri_complete`.
    public func startDeviceFlow(deviceName: String? = nil) async throws -> DeviceAuthorization {
        var form: [String: String] = [:]
        form["scope"] = config.scope
        form["device_name"] = deviceName
        return try await post("device", form)
    }

    /// Wait for the person to approve on their phone, then keep the tokens.
    /// Throws `.cancelled` if they deny and `.server(code: "expired_token")` if the code runs out.
    public func completeDeviceFlow(_ device: DeviceAuthorization) async throws {
        var interval = device.interval
        while true {
            try await Task.sleep(for: .seconds(interval))
            do {
                let reply: TokenResponse = try await post("token", [
                    "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
                    "device_code": device.device_code,
                ])
                set(reply.tokens())
                return
            } catch OriginIdentityError.server(code: "authorization_pending", description: _) {
                continue
            } catch OriginIdentityError.server(code: "slow_down", description: _) {
                interval += 5
            } catch OriginIdentityError.server(code: "access_denied", description: _) {
                throw OriginIdentityError.cancelled
            }
        }
    }

    /// Sign out here and end the sign-in at identity.
    public func signOut() async {
        if let refreshToken = tokens?.refreshToken {
            _ = try? await send(formRequest("revoke", ["token": refreshToken]))
        }
        set(nil)
    }

    // HTTP

    private func formRequest(_ path: String, _ form: [String: String]) -> URLRequest {
        var request = URLRequest(url: config.endpoint(path))
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formBody(form.merging(["client_id": config.clientID]) { mine, _ in mine })
        return request
    }

    private func post<T: Decodable>(_ path: String, _ form: [String: String]) async throws -> T {
        let (data, response) = try await send(formRequest(path, form))
        guard response.statusCode == 200 else {
            let body = try? JSONDecoder().decode(OAuthErrorBody.self, from: data)
            throw OriginIdentityError.server(code: body?.error ?? "server_error", description: body?.error_description)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw OriginIdentityError.invalidResponse }
        return (data, http)
    }

    /// `application/x-www-form-urlencoded`, escaping everything but unreserved characters.
    static func formBody(_ form: [String: String]) -> Data {
        let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let escape = { (s: String) in s.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "" }
        return Data(form.sorted { $0.key < $1.key }.map { "\(escape($0.key))=\(escape($0.value))" }.joined(separator: "&").utf8)
    }
}
