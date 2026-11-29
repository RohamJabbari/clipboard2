import Foundation
import Testing
@testable import Clipboard2iOS

// The first-sync progress bar (docs/features/ios.md → Sign-in): estimated from seq ranges, never
// going backwards, 100 % only at the very end.

struct SyncProgressTests {
    @Test func startsEmptyAndConnecting() {
        let progress = SyncProgress()
        #expect(progress.fraction == 0)
        #expect(progress.percent == 0)
        #expect(progress.stage == .connecting)
        #expect(progress.status == "Connecting…")
    }

    @Test func itemsAreMeasuredBySeqRangeWithHeads() {
        var progress = SyncProgress()
        progress.begin(cursors: ["a": 0, "b": 0], heads: ["a": 900, "b": 100])
        #expect(abs(progress.fraction - 0.05) < 0.0001)
        progress.page(spaceId: "a", items: 500, nextSince: 450, hasMore: true)
        // Half of a's 900 of the 1000 seqs: 45 % of the item share.
        #expect(abs(progress.itemsFraction - 0.45) < 0.0001)
        #expect(progress.itemsFetched == 500)
        #expect(progress.status == "Downloading items… \(500.formatted())")
        progress.page(spaceId: "a", items: 20, nextSince: 900, hasMore: false)
        progress.page(spaceId: "b", items: 3, nextSince: 100, hasMore: false)
        #expect(progress.itemsFraction == 1)
        #expect(abs(progress.fraction - 0.80) < 0.0001)
    }

    @Test func resumesFromTheCursor() {
        var progress = SyncProgress()
        progress.begin(cursors: ["a": 800], heads: ["a": 1_000])
        progress.page(spaceId: "a", items: 10, nextSince: 900, hasMore: true)
        #expect(abs(progress.itemsFraction - 0.5) < 0.0001)
    }

    @Test func aSpaceWithNothingNewCountsOnceItsPageArrives() {
        var progress = SyncProgress()
        progress.begin(cursors: ["a": 500], heads: ["a": 500])
        #expect(progress.itemsFraction == 0)
        progress.page(spaceId: "a", items: 0, nextSince: 500, hasMore: false)
        #expect(progress.itemsFraction == 1)
    }

    @Test func withoutHeadsEachPageHalvesWhatIsLeft() {
        var progress = SyncProgress()
        progress.begin(cursors: ["a": 0, "b": 0], heads: nil)
        progress.page(spaceId: "a", items: 500, nextSince: 10, hasMore: true)
        #expect(abs(progress.itemsFraction - 0.25) < 0.0001)
        progress.page(spaceId: "a", items: 500, nextSince: 20, hasMore: true)
        #expect(abs(progress.itemsFraction - 0.375) < 0.0001)
        progress.page(spaceId: "b", items: 5, nextSince: 30, hasMore: false)
        #expect(abs(progress.itemsFraction - 0.875) < 0.0001)
    }

    @Test func neverGoesBackwards() {
        var progress = SyncProgress()
        progress.begin(cursors: ["a": 0], heads: ["a": 1_000])
        progress.page(spaceId: "a", items: 500, nextSince: 600, hasMore: true)
        let before = progress.fraction
        // Past the purge horizon: the space is walked from 0 again.
        progress.restart(spaceId: "a")
        #expect(progress.fraction == before)
        progress.page(spaceId: "a", items: 500, nextSince: 300, hasMore: true)
        #expect(progress.fraction == before)
        // An estimate that was too low (more seqs than heads said) doesn't go past the item share.
        progress.page(spaceId: "a", items: 500, nextSince: 1_500, hasMore: true)
        #expect(progress.fraction <= 0.80 + 0.0001)
        #expect(progress.fraction >= before)
    }

    @Test func previewsThenDone() {
        var progress = SyncProgress()
        progress.begin(cursors: ["a": 0], heads: ["a": 10])
        progress.page(spaceId: "a", items: 10, nextSince: 10, hasMore: false)
        progress.beginPreviews(total: 4)
        #expect(progress.status == "Loading previews 0 of 4")
        progress.previewDone()
        progress.previewDone()
        #expect(abs(progress.fraction - (0.80 + 0.15 * 0.5)) < 0.0001)
        progress.previewDone()
        progress.previewDone()
        progress.previewDone()   // more than announced: capped
        #expect(progress.previewsDone == 4)
        progress.beginFinishing()
        #expect(progress.percent == 95)
        #expect(progress.fraction < 1)
        progress.finish()
        #expect(progress.fraction == 1)
        #expect(progress.percent == 100)
        #expect(progress.status == "Done")
    }

    @Test func noPreviewsFillTheirShareRightAway() {
        var progress = SyncProgress()
        progress.begin(cursors: [:], heads: [:])
        progress.beginPreviews(total: 0)
        #expect(abs(progress.fraction - 0.95) < 0.0001)
    }

    @Test func staysBelowOneHundredUntilFinished() {
        var progress = SyncProgress()
        progress.begin(cursors: ["a": 0], heads: ["a": 1])
        progress.page(spaceId: "a", items: 1, nextSince: 1, hasMore: false)
        progress.beginPreviews(total: 0)
        progress.beginFinishing()
        #expect(progress.percent < 100)
    }
}
