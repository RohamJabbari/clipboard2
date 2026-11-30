import Foundation
import Testing
@testable import Clipboard2iOS

// Copies' filter chips, its day headings, what a clip shows in a list, and search highlights
// (docs/features/ios.md → Design).

@MainActor
struct DesignTests {
    func clip(_ id: String, _ kind: ClipKind = .text, text: String? = nil, at date: Date = .now,
              saved: Bool = false, label: String? = nil) -> MobileClip {
        let time = Int64(date.timeIntervalSince1970 * 1000)
        var payload = ClipPayload(kind: kind.rawValue, text: text, preview: text, createdAt: time, lastCopiedAt: time,
                                  contentHash: "test:\(id)")
        if saved {
            payload.isPinned = true
            payload.pinnedAt = time
            payload.label = label
        }
        return MobileClip(id: id, spaceId: "p", payload: payload, updatedAt: time)
    }

    @Test func filtersByKind() {
        let text = clip("t", text: "Meeting at 3")
        let link = clip("l", text: "https://example.com/a")
        let image = clip("i", .image)
        let file = clip("f", .file)
        let saved = clip("s", text: "kept", saved: true)
        let all = [text, link, image, file, saved]
        func ids(_ filter: CopiesFilter) -> [String] { all.filter(filter.includes).map(\.id) }
        #expect(ids(.all) == ["t", "l", "i", "f"])   // saved and not copied since: Saved only
        #expect(ids(.text) == ["t"])
        #expect(ids(.links) == ["l"])
        #expect(ids(.images) == ["i"])
        #expect(ids(.files) == ["f"])
        #expect(ids(.saved) == ["s"])
    }

    @Test func groupsByDay() {
        let calendar = Calendar.current
        let now = Date.now
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now)!
        let old = calendar.date(byAdding: .day, value: -30, to: now)!
        let sections = DaySection.group([clip("a", text: "a", at: now), clip("b", text: "b", at: now),
                                         clip("c", text: "c", at: yesterday), clip("d", text: "d", at: old)])
        #expect(sections.map(\.title).prefix(2) == ["Today", "Yesterday"])
        #expect(sections.map { $0.clips.map(\.id) } == [["a", "b"], ["c"], ["d"]])
    }

    @Test func hidesCredentialsInLists() {
        let key = clip("k", text: "AKIAIOSFODNN7EXAMPLE")
        #expect(key.hiddenKind == .apiKey)
        #expect(key.listTitle != "AKIAIOSFODNN7EXAMPLE")
        #expect(key.accessibilityDescription.hasPrefix("Hidden API key"))
        // Labelled by the user: the label is shown, nothing to hide.
        #expect(clip("l", text: "AKIAIOSFODNN7EXAMPLE", saved: true, label: "AWS").hiddenKind == nil)
    }

    @Test func namesFileClipsByTheirFiles() {
        var files = clip("f", .file)
        files.payload.fileBlobs = [FileBlob(name: "Report.pdf", blob: "b1", size: 10), FileBlob(name: "Budget.xlsx", blob: "b2", size: 10)]
        #expect(files.listTitle == "Report.pdf and 1 more")
        #expect(ContentBadge.fileSymbol(for: "Report.pdf") == "doc.richtext.fill")
        #expect(matches(files, "budget"))
    }

    @Test func highlightsEveryMatch() {
        let text = SearchHighlight.text("Copy, copy, COPY", query: "copy")
        let marked = text.runs.filter { $0.backgroundColor != nil }.count
        #expect(marked == 3)
        #expect(SearchHighlight.text("Nothing", query: " ").runs.allSatisfy { $0.backgroundColor == nil })
    }
}
