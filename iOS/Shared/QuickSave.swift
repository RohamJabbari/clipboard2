import Foundation
import UIKit

/// Saving into Clipboard2 from outside the app (docs/features/ios.md → Saving without opening the
/// app): the Save Clipboard intent and its control, and the share extension. Stored in the shared
/// store first, then uploaded at once on the push lane. What isn't uploaded in time stays waiting
/// ("waiting to upload" in the app), and the app pushes it next time it opens or wakes.
struct QuickSave {
    let store: MobileStore
    let session: MobileSession?
    /// nil when signed out or the session ended: nothing is uploaded.
    let sync: MobileSync?

    /// Inside App Intents' background time (about 30 seconds), with room to answer.
    static let pushLimit: Duration = .seconds(20)

    enum Outcome: Equatable, Sendable {
        /// On the server: your other devices have it.
        case uploaded
        /// Stored, the upload didn't finish in time.
        case waiting
        /// Kept on this iPhone: signed out.
        case signedOut
        /// Stored, the session ended: it uploads after signing in again.
        case signInAgain
    }

    init(store: MobileStore, session: MobileSession?, sync: MobileSync?) {
        self.store = store
        self.session = session
        self.sync = sync
    }

    /// The shared store and the signed-in session, as the app's extensions and intents see them.
    static func live() -> QuickSave {
        let store = MobileStore()
        let session = SessionKeychain.load()
        let sync = session.flatMap { $0.expired ? nil : MobileSync(session: $0, store: store, vault: nil, deviceName: UIDevice.current.name) }
        return QuickSave(store: store, session: session, sync: sync)
    }

    /// Where clips made here go: the personal space, or the local one while signed out.
    var spaceId: String { session?.personalSpaceId ?? MobileState.localSpaceId }

    /// Into Copies, as copies from this iPhone, and uploaded right away.
    func save(_ contents: [IncomingContent], within limit: Duration = pushLimit) async throws -> Outcome {
        var clips: [MobileClip] = []
        for content in contents {
            clips += try await store.add(content, placements: [ClipPlacement(spaceId: spaceId, options: SaveOptions())])
        }
        return await upload(clips, within: limit)
    }

    /// Pushes what's waiting (`clips` among it) within `limit`, and says where `clips` stand.
    func upload(_ clips: [MobileClip], within limit: Duration = pushLimit) async -> Outcome {
        guard session != nil else { return .signedOut }
        guard let sync else { return .signInAgain }
        await sync.pushPending(within: limit)
        if sync.session.expired { return .signInAgain }
        // A copy sent elsewhere leaves the store once it's uploaded.
        return clips.contains { store.state.clip($0.id)?.needsPush == true } ? .waiting : .uploaded
    }
}
