import Foundation

/// Runs one job at a time without dropping requests: asked while it runs, it runs once more right
/// after, however many times it was asked meanwhile. Each call returns once a run that started
/// after it finished. (Syncs used to be skipped while one ran, so a clip pasted during a sync
/// waited for some later trigger to be pushed.)
@MainActor
final class CoalescingRunner {
    private var running: Task<Void, Never>?
    private var again = false
    /// Runs started so far (tests).
    private(set) var runs = 0

    var isRunning: Bool { running != nil }

    func run(_ job: @escaping @MainActor () async -> Void) async {
        if let running {
            again = true
            await running.value
            return
        }
        let task = Task { @MainActor in
            repeat {
                again = false
                runs += 1
                await job()
            } while again
            // In the same step as the last check, so a request can't fall in between.
            running = nil
        }
        running = task
        await task.value
    }

    /// Waits for whatever runs now.
    func wait() async {
        await running?.value
    }
}
