#if canImport(AuthenticationServices) && !os(tvOS)
import AuthenticationServices

extension OriginIdentity {
    /// Sign in (or create an account) on the identity pages in the system's
    /// secure browser sheet. It shares the browser's identity session, so a
    /// person already signed in to Origin only confirms.
    @MainActor
    public func signIn(from anchor: ASPresentationAnchor, createAccount: Bool = false, deviceName: String? = nil) async throws {
        let request = AuthorizationRequest(config: config, createAccount: createAccount, deviceName: deviceName)
        guard let scheme = config.redirectURI.scheme else { throw OriginIdentityError.badCallback }
        let callback = try await WebAuthentication.run(url: request.url, callbackScheme: scheme, anchor: anchor)
        try await finishSignIn(request: request, callback: callback)
    }
}

/// Runs one ASWebAuthenticationSession and returns the return address it ended on.
@MainActor
final class WebAuthentication: NSObject, ASWebAuthenticationPresentationContextProviding {
    private let anchor: ASPresentationAnchor

    private init(anchor: ASPresentationAnchor) {
        self.anchor = anchor
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated { anchor }
    }

    static func run(url: URL, callbackScheme: String, anchor: ASPresentationAnchor) async throws -> URL {
        let provider = WebAuthentication(anchor: anchor)
        return try await withCheckedThrowingContinuation { continuation in
            let done = { (callback: URL?, error: Error?) in
                // The session holds its provider weakly; keep it until the end.
                _ = provider
                if let callback {
                    continuation.resume(returning: callback)
                } else if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
                    continuation.resume(throwing: OriginIdentityError.cancelled)
                } else {
                    continuation.resume(throwing: error ?? OriginIdentityError.badCallback)
                }
            }
            let session: ASWebAuthenticationSession
            if #available(iOS 17.4, macOS 14.4, *) {
                session = ASWebAuthenticationSession(url: url, callback: .customScheme(callbackScheme), completionHandler: done)
            } else {
                session = ASWebAuthenticationSession(url: url, callbackURLScheme: callbackScheme, completionHandler: done)
            }
            session.presentationContextProvider = provider
            session.start()
        }
    }
}
#endif
