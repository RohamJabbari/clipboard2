import Foundation
import Testing
@testable import Clipboard2

struct RoozOfferTests {
    static let event = "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nSUMMARY;LANGUAGE=en:Dinner\\, late\r\nDTSTART:20270128T180000Z\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"

    @Test func onlyCalendarsWithAnEventCount() {
        #expect(RoozOffer.isCalendar(Self.event))
        #expect(!RoozOffer.isCalendar("BEGIN:VCALENDAR\r\nEND:VCALENDAR"))
        #expect(!RoozOffer.isCalendar("Dinner at eight"))
    }

    @Test func linkCarriesTheWholeCalendar() throws {
        let link = try #require(RoozOffer.link(for: Self.event))
        #expect(link.absoluteString.hasPrefix("https://rooz.originkit.net/add#ics="))
        var value = try #require(link.fragment()).dropFirst("ics=".count).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        value += String(repeating: "=", count: (4 - value.count % 4) % 4)
        #expect(Data(base64Encoded: value) == Data(Self.event.utf8))
        #expect(RoozOffer.link(for: String(repeating: "a", count: RoozOffer.maxBytes + 1)) == nil)
    }

    @Test func titleNamesTheEventOrCountsThem() {
        #expect(RoozOffer.title(of: Self.event) == "Dinner, late")
        #expect(RoozOffer.title(of: Self.event + Self.event) == "2 events")
    }

    @Test func readsOneCopiedFile() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).ics")
        try Self.event.write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(await RoozOffer.calendar(kind: .file, text: "", files: [file]) == Self.event)
        #expect(await RoozOffer.calendar(kind: .file, text: "", files: [file, file]) == nil)
    }
}
