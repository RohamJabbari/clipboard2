import EventKit
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import Clipboard2iOS

// Which other apps an item belongs in, and what they're given (docs/features/ios.md → Other apps).

@MainActor
struct AppActionsTests {
    /// 30 December 2026, 11:00 on this machine.
    let now = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 30, hour: 11)) ?? .now

    func actions(_ text: String) -> [AppAction] {
        AppActions.actions(for: text, content: .classify(text), copiedAt: now, now: now)
    }

    @Test func filesGoWhereTheirTypeBelongs() {
        #expect(AppActions.actions(forFiles: ["Ticket.pkpass"]).first == .wallet)
        #expect(AppActions.actions(forFiles: ["a.pkpass", "b.PKPASS"]).first == .wallet)
        #expect(AppActions.actions(forFiles: ["Meeting.ics"]) == [.rooz(nil), .calendar(nil), .saveFiles])
        #expect(AppActions.actions(forFiles: ["Sam.vcf"]).first == .contacts(nil))
        #expect(AppActions.actions(forFiles: ["Beach.heic", "Clip.mov"]).first == .savePhotos)
        #expect(AppActions.actions(forFiles: ["Report.pdf"]) == [.saveFiles])
        #expect(AppActions.actions(forFiles: ["a.pkpass", "b.pdf"]) == [.saveFiles])
    }

    /// iOS declares a pass both as a folder and as data; other apps copy either.
    @Test func pastesPasses() throws {
        for id in ["com.apple.pkpass", "com.apple.pkpass-data"] {
            let type = try #require(UTType(id))
            #expect(IncomingContentLoader.pasteTypes.contains { type.conforms(to: $0) })
        }
    }

    @Test func textGoesWhereItBelongs() throws {
        #expect(actions("hello@example.com") == [.mail("hello@example.com"), .contacts(.email("hello@example.com"))])
        #expect(actions("+43 660 1234567").first == .call("+43 660 1234567"))
        #expect(actions("https://example.com/a") == [.openLink(try #require(URL(string: "https://example.com/a")))])
        #expect(actions("Thanks, see you soon!").isEmpty)
        #expect(actions("Order 4711 0815 2342 is on its way").isEmpty)
        #expect(actions("#3B82F6").isEmpty)
        #expect(actions("BEGIN:VCARD\nVERSION:3.0\nFN:Sam\nEND:VCARD") == [.contacts(nil)])
    }

    @Test func findsAnAddress() {
        #expect(actions("1 Infinite Loop, Cupertino, CA 95014").contains { if case .maps = $0 { true } else { false } })
        #expect(actions("Praterstraße 11, 1020 Wien").contains { if case .maps = $0 { true } else { false } })
    }

    @Test func findsParcels() {
        #expect(actions("1Z999AA10123456784") == [.track(Parcel(carrier: .ups, number: "1Z999AA10123456784"))])
        #expect(actions("Your parcel: 1Z 999 AA1 01 2345 6784 is coming").first == .track(Parcel(carrier: .ups, number: "1Z999AA10123456784")))
        #expect(actions("1Z 999 AA1 01 2345 6784").first == .track(Parcel(carrier: .ups, number: "1Z999AA10123456784")))
        #expect(Parcel(number: "1Z999AA10123456785") == nil)
        #expect(Parcel(number: "RR473124829AT")?.carrier == .austrianPost)
        #expect(Parcel(number: "RR473124828AT") == nil)
        #expect(Parcel(number: "00340434161094042557")?.carrier == .dhl)
    }

    @Test func offersADateOnlyWhenItIsOne() throws {
        guard case .calendar(let found?) = try #require(actions("Lunch with Sam\n14 May 2027 at 12:30").dropFirst().first) else {
            Issue.record("no event"); return
        }
        #expect(found.title == "Lunch with Sam")
        #expect(!found.isAllDay)
        #expect(Calendar.current.dateComponents([.month, .day, .hour, .minute], from: found.start)
            == DateComponents(month: 5, day: 14, hour: 12, minute: 30))
        #expect(actions("Lunch was on 14 May 2025 at 12:30").isEmpty)
        #expect(actions("Yesterday: shipped it. Today: design pass.").isEmpty)
    }

    @Test func hidesWhatIsSecret() {
        var payload = ClipPayload(kind: ClipKind.text.rawValue, text: "AKIAIOSFODNN7EXAMPLE", preview: nil, createdAt: 1, lastCopiedAt: 1,
                                  contentHash: "h")
        payload.sourceName = "Notes"
        #expect(AppActions.of(MobileClip(id: "c", spaceId: "p", payload: payload, updatedAt: 1)).isEmpty)
    }

    @Test func opensOtherAppsWithCleanValues() {
        #expect(AppActions.url(for: .call("+43 (0)660 123-45"))?.absoluteString == "tel:+4366012345")
        #expect(AppActions.url(for: .maps("Praterstraße 11, 1020 Wien & more"))?.absoluteString
            == "https://maps.apple.com/?q=Praterstra%C3%9Fe%2011%2C%201020%20Wien%20%26%20more")
        #expect(AppActions.url(for: .mail("a+b?c@example.com"))?.absoluteString == "mailto:a%2Bb%3Fc@example.com")
    }

    // MARK: Calendar files

    let ics = [
        "BEGIN:VCALENDAR", "BEGIN:VTIMEZONE", "TZID:Europe/Vienna", "BEGIN:STANDARD", "DTSTART:19701025T030000", "END:STANDARD",
        "END:VTIMEZONE", "BEGIN:VEVENT", "UID:1", "SUMMARY:Design review\\, part ", " two", "DTSTART;TZID=\"Europe/Vienna\":20270128T180000",
        "DURATION:PT1H30M", "LOCATION:Room Danube", "DESCRIPTION:Bring notes\\nand coffee", "RRULE:FREQ=WEEKLY;BYDAY=TH;COUNT=4",
        "BEGIN:VALARM", "TRIGGER:-PT15M", "DESCRIPTION:Not this", "END:VALARM", "END:VEVENT",
        "BEGIN:VEVENT", "UID:1", "RECURRENCE-ID:20270204T170000Z", "DTSTART:20270204T190000Z", "SUMMARY:Moved", "END:VEVENT",
        "BEGIN:VEVENT", "UID:2", "SUMMARY:Holiday", "DTSTART;VALUE=DATE:20270201", "DTEND;VALUE=DATE:20270204", "END:VEVENT", "END:VCALENDAR",
    ].joined(separator: "\r\n")

    @Test func readsCalendarFiles() throws {
        let events = ICSParser.events(in: ics)
        #expect(events.map(\.title) == ["Design review, part two", "Holiday"])
        let review = try #require(events.first)
        #expect(review.start == ISO8601DateFormatter().date(from: "2027-01-28T17:00:00Z"))
        #expect(review.end.timeIntervalSince(review.start) == 5400)
        #expect(review.notes == "Bring notes\nand coffee")
        #expect(review.location == "Room Danube")
        #expect(review.alerts == [-900])
        #expect(!review.losesRepeat)
        let holiday = try #require(events.last)
        #expect(holiday.isAllDay)
        #expect(Calendar.current.dateComponents([.day], from: holiday.start, to: holiday.end).day == 2)
        #expect(actions(ics) == [.rooz(nil), .calendar(nil)])
    }

    @Test func readsRepeatsAndZones() throws {
        let rule = try #require(EKRecurrenceRule(ics: "FREQ=MONTHLY;BYDAY=-1FR;INTERVAL=2"))
        #expect(rule.frequency == .monthly && rule.interval == 2)
        #expect(rule.daysOfTheWeek?.first?.weekNumber == -1)
        #expect(EKRecurrenceRule(ics: "FREQ=HOURLY") == nil)
        #expect(ICSParser.timeZone("W. Europe Standard Time")?.identifier == "Europe/Vienna")
        #expect(ICSParser.timeZone("/citadel.org/20250101_1/Europe/Vienna")?.identifier == "Europe/Vienna")
        #expect(ICSParser.duration("P1DT2H") == 93_600)
    }

    @Test func handsEventsToRooz() throws {
        let zone = try #require(TimeZone(identifier: "Europe/Vienna"))
        let start = try #require(ISO8601DateFormatter().date(from: "2027-01-28T17:00:00Z"))
        let event = CalendarEvent(title: "A & B", start: start, end: start.addingTimeInterval(7200), timeZone: zone)
        #expect(RoozLink.add(event)?.absoluteString
            == "rooz://add#title=A%20%26%20B&start=2027-01-28T18:00&end=2027-01-28T20:00&tz=Europe%2FVienna".replacingOccurrences(of: ":00", with: "%3A00"))
        #expect(RoozLink.add(ics: "ü?>")?.absoluteString == "rooz://add#ics=w7w_Pg")
        #expect(RoozLink.add(ics: String(repeating: "a", count: RoozLink.maxBytes + 1)) == nil)
    }
}
