import Foundation

/// Keeps the app in step while it's in front (docs/features/ios.md → Sync): asks for heads, which a
/// server that waits holds open until something changes (PROTOCOL.md → Heads, `wait`), syncs when
/// they moved, and asks again right away. So a copy on the Mac shows here about a second later.
/// Without `rev` (an older server) it syncs every `fallbackInterval`; errors back off.
nonisolated enum LiveSync {
    static let fallbackInterval: Duration = .seconds(20)
    /// Never ask more often than this, even when waits answer at once.
    static let minGap: Duration = .milliseconds(500)

    /// 2, 4, 8, 16, then 30 s.
    static func backoff(_ failures: Int) -> Duration {
        SyncRetry.delay(failures: failures, retryAfter: nil)
    }

    /// Runs until cancelled, or until the session ends. `heads(nil)` answers at once, `heads(rev)`
    /// once heads differ from `rev` (or the server's wait ends). `sync` runs a full sync.
    static func run(heads: (String?) async throws -> RemoteHeads, sync: () async -> Void,
                    sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) async {
        var handled: String?
        var failures = 0
        while !Task.isCancelled {
            let started = ContinuousClock.now
            do {
                let current = try await heads(handled)
                failures = 0
                guard let rev = current.rev else {
                    // An older server: no waiting, poll.
                    await sync()
                    try await sleep(fallbackInterval)
                    continue
                }
                // Taken before the sync, so whatever lands during it moves the next answer.
                if rev != handled {
                    handled = rev
                    await sync()
                }
            } catch {
                if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled { return }
                if let api = error as? SyncAPIError {
                    if api.code == "unauthenticated" || api.code == "no_account" { return }
                    if api.status == 404 {
                        // No heads at all: poll with full syncs.
                        await sync()
                        try? await sleep(fallbackInterval)
                        continue
                    }
                    if api.isRateLimited {
                        failures += 1
                        try? await sleep(SyncRetry.delay(failures: failures, retryAfter: api.retryAfter ?? 30))
                        continue
                    }
                }
                failures += 1
                try? await sleep(backoff(failures))
                continue
            }
            let took = ContinuousClock.now - started
            if took < minGap { try? await sleep(minGap - took) }
        }
    }
}
