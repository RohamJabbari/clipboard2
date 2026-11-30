import AppIntents
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import Clipboard2iOS

// Saving without opening the app (docs/features/ios.md → Saving without opening the app): the
// Save Clipboard intent stores what you copied as a copy from this iPhone and uploads it at once;
// what can't be uploaded in time stays waiting for the app.

@MainActor
struct QuickSaveTests {
    /// The in-memory server, session and push lane of `PushLaneTests`.
    let lane: PushLaneTests

    init() throws { lane = try PushLaneTests() }

    var saver: QuickSave { QuickSave(store: lane.store, session: lane.session, sync: lane.sync) }

    @Test func aCopyIsStoredAsFromThisIPhoneAndUploadedAtOnce() async throws {
        let outcome = try await saver.save([.text("copied on the phone")])
        #expect(outcome == .uploaded)
        let clip = try #require(lane.store.state.clips.first)
        #expect(clip.spaceId == lane.session.personalSpaceId && clip.isInCopies)
        #expect(clip.payload.sourceName == ClipImporter.sourceName)
        #expect(!clip.needsPush)
        #expect(lane.server.count("PUT /v1/spaces/\(lane.session.personalSpaceId)/items/\(clip.id)") == 1)
        // Only the push lane: no pull.
        #expect(lane.server.count("GET /v1/spaces/\(lane.session.personalSpaceId)/changes") == 0)
    }

    @Test func anUploadThatDoesntFinishInTimeStaysWaiting() async throws {
        lane.server.holdWrites()
        let started = ContinuousClock.now
        let outcome = try await saver.save([.text("slow network")], within: .milliseconds(200))
        #expect(outcome == .waiting)
        #expect(ContinuousClock.now - started < .seconds(5))
        let clip = try #require(lane.store.state.clips.first)
        #expect(clip.needsPush)
        #expect(UploadState.of(waiting: clip.needsPush, failures: 0, problem: nil) == .waiting)
        // The app's next push sends it.
        try await lane.sync.pushPending()
        #expect(lane.store.state.clip(clip.id)?.needsPush == false)
    }

    @Test func signedOutItStaysOnThisIPhone() async throws {
        let outcome = try await QuickSave(store: lane.store, session: nil, sync: nil).save([.url(URL(string: "https://example.com")!)])
        #expect(outcome == .signedOut)
        let clip = try #require(lane.store.state.clips.first)
        #expect(clip.spaceId == MobileState.localSpaceId && clip.needsPush && clip.payload.text == "https://example.com")
        #expect(lane.server.log.isEmpty)
    }

    @Test func anEndedSessionKeepsItForLater() async throws {
        var session = lane.session
        session.expired = true
        let outcome = try await QuickSave(store: lane.store, session: session, sync: nil).save([.text("later")])
        #expect(outcome == .signInAgain)
        #expect(lane.store.state.clips.first?.needsPush == true)
        #expect(lane.server.log.isEmpty)
    }

    @Test func copyingTheSameAgainMovesItToTheTop() async throws {
        _ = try await saver.save([.text("again")])
        _ = try await saver.save([.text("again")])
        #expect(lane.store.state.clips.count == 1)
        #expect(lane.store.state.clips.first?.payload.copyCount == 2)
    }

    @Test func shortcutsInputBecomesTextLinksImagesAndFiles() async throws {
        let text = IntentFile(data: Data("hello".utf8), filename: "Text.txt", type: .plainText)
        let link = IntentFile(data: Data("https://example.com/a".utf8), filename: "Link", type: .url)
        let image = IntentFile(data: Data([0x89, 0x50, 0x4E, 0x47]), filename: "Image.png", type: .png)
        let pdf = IntentFile(data: Data("%PDF-1.7".utf8), filename: "Doc.pdf", type: .pdf)
        let contents = try await SaveClipboardIntent.contents(of: [text, link, image, pdf])
        #expect(contents.count == 4)
        if case .text(let value) = contents[0] { #expect(value == "hello") } else { Issue.record("not text") }
        if case .url(let url) = contents[1] { #expect(url.absoluteString == "https://example.com/a") } else { Issue.record("not a link") }
        if case .image(let data) = contents[2] { #expect(data.count == 4) } else { Issue.record("not an image") }
        if case .files(let urls) = contents[3] { #expect(urls.first?.lastPathComponent == "Doc.pdf") } else { Issue.record("not a file") }
    }

    @Test func emptyInputIsAnError() async {
        let empty = IntentFile(data: Data(), filename: "Empty.txt", type: .plainText)
        await #expect(throws: SaveClipboardError.self) { try await SaveClipboardIntent.contents(of: [empty]) }
    }

    @Test func eachOutcomeSaysWhereTheCopyIs() {
        #expect(SaveClipboardIntent.message(for: .uploaded) == "Saved to Clipboard2.")
        #expect(SaveClipboardIntent.message(for: .waiting).contains("uploading"))
        #expect(SaveClipboardIntent.message(for: .signedOut).contains("Sign in"))
        #expect(SaveClipboardIntent.message(for: .signInAgain).contains("Sign in again"))
    }
}
