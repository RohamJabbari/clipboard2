import Foundation

/// What a failed sync means for the person using the app (docs/features/ios.md → Sync). Sync is
/// automatic: a rate limit, a network blip, a timeout or a server hiccup is retried quietly with
/// backoff while the data on screen stays; only a problem the user has to act on is shown.
nonisolated enum SyncRetry {
    enum Outcome: Equatable {
        /// Try again by itself after this long; say nothing.
        case retry(after: Duration)
        /// Show this; retrying won't fix it.
        case report(String)
        /// Nothing to do (cancelled, or the session ended and sign-in asks already).
        case ignore
    }

    /// The longest quiet wait, even when a server asks for more.
    static let maxDelay: Duration = .seconds(300)

    /// `failures` counts this one (1 for the first failure in a row).
    static func outcome(for error: any Error, failures: Int) -> Outcome {
        if error is CancellationError || (error as? URLError)?.code == .cancelled { return .ignore }
        if let api = error as? SyncAPIError {
            if api.code == "unauthenticated" || api.code == "no_account" { return .ignore }
            if api.isRateLimited { return .retry(after: delay(failures: failures, retryAfter: api.retryAfter)) }
            if isTransient(api) { return .retry(after: delay(failures: failures, retryAfter: nil)) }
            return .report(api.localizedDescription)
        }
        if error is URLError { return .retry(after: delay(failures: failures, retryAfter: nil)) }
        return .report(error.localizedDescription)
    }

    /// The network, a timeout, or the server having a bad moment.
    static func isTransient(_ error: SyncAPIError) -> Bool {
        if error.isNetwork || error.isRateLimited || error == .invalidResponse { return true }
        guard let status = error.status else { return false }
        return status >= 500 || status == 408 || ["upload_failed", "download_failed"].contains(error.code ?? "")
    }

    /// The server's Retry-After when it sent one (never under a second), else 2, 4, 8, 16, then
    /// 30 s; never more than `maxDelay`.
    static func delay(failures: Int, retryAfter: Int?) -> Duration {
        if let retryAfter { return min(.seconds(max(1, retryAfter)), maxDelay) }
        return .seconds(min(30, 1 << min(max(failures, 1), 5)))
    }
}
