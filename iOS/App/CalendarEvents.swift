import EventKit
import Foundation

// Calendar events in copied items (docs/features/ios.md → Other apps): read from an .ics file or
// its text, since iOS has no API for that, and handed to Calendar or Rooz.

/// One event, as an .ics file, a text with a date or a Wallet pass gives it.
nonisolated struct CalendarEvent: Hashable, Sendable {
    var title: String
    var start: Date
    /// When it's over; an all-day event's last day, not the day after.
    var end: Date
    var isAllDay = false
    var timeZone: TimeZone?
    var location: String?
    var notes: String?
    var url: URL?
    /// The RRULE as written ("FREQ=WEEKLY;BYDAY=MO").
    var rule: String?
    /// Seconds before the start (negative), one per alert.
    var alerts: [TimeInterval] = []

    /// It repeats in a way Calendar's rules can't say.
    var losesRepeat: Bool { rule != nil && rule.flatMap(EKRecurrenceRule.init(ics:)) == nil }

    func ekEvent(in store: EKEventStore) -> EKEvent {
        let event = EKEvent(eventStore: store)
        event.title = title
        event.startDate = start
        event.endDate = end
        event.isAllDay = isAllDay
        event.timeZone = isAllDay ? nil : timeZone
        event.location = location
        event.notes = notes
        event.url = url
        if let rule = rule.flatMap(EKRecurrenceRule.init(ics:)) { event.addRecurrenceRule(rule) }
        for alert in alerts { event.addAlarm(EKAlarm(relativeOffset: alert)) }
        return event
    }
}

/// Reads the events out of iCalendar text (RFC 5545): what calendars, tickets and invitations use.
nonisolated enum ICSParser {
    /// Whether text holds a calendar with an event.
    static func isCalendar(_ text: String) -> Bool {
        text.contains("BEGIN:VCALENDAR") && text.contains("BEGIN:VEVENT")
    }

    /// The events in order. A changed single date of a repeating event is left out (the series is
    /// there); an event without a readable start too.
    static func events(in text: String) -> [CalendarEvent] {
        var events: [(uid: String?, isException: Bool, event: CalendarEvent)] = []
        var components: [String] = []
        var properties: [String: Property] = [:]
        var alerts: [TimeInterval] = []
        for line in unfolded(text) {
            guard let property = Property(line) else { continue }
            switch property.name {
            case "BEGIN":
                components.append(property.value.uppercased())
                if components.last == "VEVENT" { properties = [:]; alerts = [] }
            case "END":
                if components.last == "VEVENT", let event = event(from: properties, alerts: alerts) {
                    events.append((properties["UID"]?.value, properties["RECURRENCE-ID"] != nil, event))
                }
                if !components.isEmpty { components.removeLast() }
            case "TRIGGER" where components.last == "VALARM" && components.dropLast().last == "VEVENT":
                if property.parameters["RELATED"] != "END", let offset = duration(property.value) { alerts.append(offset) }
            default:
                if components.last == "VEVENT", properties[property.name] == nil { properties[property.name] = property }
            }
        }
        let series = Set(events.filter { !$0.isException }.compactMap(\.uid))
        return events.filter { !$0.isException || $0.uid.map(series.contains) != true }.map(\.event)
    }

    // MARK: Lines

    /// "DTSTART;TZID=Europe/Vienna:20270128T180000", in parts.
    struct Property {
        var name: String
        var parameters: [String: String] = [:]
        var value: String

        init?(_ line: String) {
            var quoted = false
            guard let colon = line.firstIndex(where: { character in
                if character == "\"" { quoted.toggle() }
                return character == ":" && !quoted
            }) else { return nil }
            value = String(line[line.index(after: colon)...])
            let head = line[..<colon].split(separator: ";")
            guard let first = head.first else { return nil }
            name = first.uppercased()
            for parameter in head.dropFirst() {
                let pair = parameter.split(separator: "=", maxSplits: 1)
                guard pair.count == 2 else { continue }
                parameters[pair[0].uppercased()] = pair[1].trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            }
        }

        /// The value as text: \n, \, and \; are written escaped.
        var text: String? {
            var result = "", escaped = false
            for character in value {
                if escaped {
                    result.append(character == "n" || character == "N" ? "\n" : character)
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else {
                    result.append(character)
                }
            }
            let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    /// Long lines go on in the next one, after a space or tab.
    private static func unfolded(_ text: String) -> [String] {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n ", with: "")
            .replacingOccurrences(of: "\n\t", with: "")
            .components(separatedBy: "\n")
    }

    // MARK: Values

    private static func event(from properties: [String: Property], alerts: [TimeInterval]) -> CalendarEvent? {
        guard let startProperty = properties["DTSTART"], let start = moment(startProperty) else { return nil }
        var end = start.date
        if let endProperty = properties["DTEND"], let value = moment(endProperty) {
            end = value.date
        } else if let length = properties["DURATION"].flatMap({ duration($0.value) }) {
            end = start.date.addingTimeInterval(length)
        }
        // The end of an all-day event is the day after its last.
        if start.isAllDay, end > start.date { end = Calendar.current.date(byAdding: .day, value: -1, to: end) ?? end }
        return CalendarEvent(title: properties["SUMMARY"]?.text ?? "Event", start: start.date, end: max(start.date, end),
                             isAllDay: start.isAllDay, timeZone: start.zone, location: properties["LOCATION"]?.text,
                             notes: properties["DESCRIPTION"]?.text,
                             url: (properties["URL"]?.value).flatMap { URL(string: $0) },
                             rule: properties["RRULE"]?.value, alerts: alerts)
    }

    private static func moment(_ property: Property) -> (date: Date, isAllDay: Bool, zone: TimeZone?)? {
        moment(property.value, zone: property.parameters["TZID"].flatMap(timeZone))
    }

    /// "20270128", "20270128T180000" (in `zone`, or this phone's) or "20270128T170000Z".
    static func moment(_ value: String, zone: TimeZone?) -> (date: Date, isAllDay: Bool, zone: TimeZone?)? {
        let isUTC = value.hasSuffix("Z")
        let digits = value.filter(\.isNumber).compactMap(\.wholeNumberValue)
        guard digits.count == 8 || digits.count == 14 || digits.count == 12 else { return nil }
        func number(_ range: Range<Int>) -> Int { digits[range].reduce(0) { $0 * 10 + $1 } }
        var parts = DateComponents(year: number(0..<4), month: number(4..<6), day: number(6..<8))
        let isAllDay = digits.count == 8
        if !isAllDay {
            parts.hour = number(8..<10)
            parts.minute = number(10..<12)
            parts.second = digits.count == 14 ? number(12..<14) : 0
        }
        let utc = TimeZone(secondsFromGMT: 0)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = isAllDay ? .current : (isUTC ? utc ?? .current : zone ?? .current)
        guard let date = calendar.date(from: parts) else { return nil }
        return (date, isAllDay, isAllDay || isUTC ? nil : zone)
    }

    /// "PT1H30M", "-PT15M", "P1D", "P2W", in seconds.
    static func duration(_ value: String) -> TimeInterval? {
        var rest = Substring(value.uppercased())
        var sign = 1.0
        if let first = rest.first, first == "-" || first == "+" {
            sign = first == "-" ? -1 : 1
            rest.removeFirst()
        }
        guard rest.first == "P" else { return nil }
        var total = 0.0, number = ""
        for character in rest.dropFirst() where character != "T" {
            if character.isNumber { number.append(character); continue }
            guard let amount = Double(number),
                  let unit = ["W": 604_800.0, "D": 86_400, "H": 3_600, "M": 60, "S": 1][String(character)] else { return nil }
            total += amount * unit
            number = ""
        }
        return number.isEmpty ? sign * total : nil
    }

    /// A zone by its IANA name, also at the end of a path, or by the name Outlook gives it.
    static func timeZone(_ name: String) -> TimeZone? {
        if let zone = TimeZone(identifier: name) ?? outlookZones[name].flatMap(TimeZone.init(identifier:)) { return zone }
        let path = name.split(separator: "/")
        return path.count > 2 ? TimeZone(identifier: path.suffix(2).joined(separator: "/")) : nil
    }

    private static let outlookZones = [
        "W. Europe Standard Time": "Europe/Vienna", "Central Europe Standard Time": "Europe/Budapest",
        "Central European Standard Time": "Europe/Warsaw", "Romance Standard Time": "Europe/Paris",
        "GMT Standard Time": "Europe/London", "Greenwich Standard Time": "Atlantic/Reykjavik",
        "FLE Standard Time": "Europe/Kyiv", "GTB Standard Time": "Europe/Bucharest",
        "E. Europe Standard Time": "Europe/Chisinau", "Turkey Standard Time": "Europe/Istanbul",
        "Iran Standard Time": "Asia/Tehran", "Arabian Standard Time": "Asia/Dubai", "India Standard Time": "Asia/Kolkata",
        "China Standard Time": "Asia/Shanghai", "Tokyo Standard Time": "Asia/Tokyo",
        "Eastern Standard Time": "America/New_York", "Central Standard Time": "America/Chicago",
        "Mountain Standard Time": "America/Denver", "Pacific Standard Time": "America/Los_Angeles",
    ]
}

extension EKRecurrenceRule {
    /// An RRULE as EventKit's rule; nil for what it can't say (every hour, chosen weeks of the year…).
    nonisolated convenience init?(ics: String) {
        var parts: [String: String] = [:]
        for part in ics.uppercased().split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1)
            if pair.count == 2 { parts[String(pair[0])] = String(pair[1]) }
        }
        let known: Set = ["FREQ", "INTERVAL", "COUNT", "UNTIL", "BYDAY", "BYMONTHDAY", "BYMONTH", "BYSETPOS", "WKST"]
        let frequencies: [String: EKRecurrenceFrequency] = ["DAILY": .daily, "WEEKLY": .weekly, "MONTHLY": .monthly, "YEARLY": .yearly]
        guard known.isSuperset(of: parts.keys), let frequency = parts["FREQ"].flatMap({ frequencies[$0] }) else { return nil }
        func numbers(_ key: String) -> [NSNumber]? {
            parts[key]?.split(separator: ",").compactMap { Int($0) }.map { NSNumber(value: $0) }
        }
        let weekdays: [String: EKWeekday] = ["SU": .sunday, "MO": .monday, "TU": .tuesday, "WE": .wednesday,
                                             "TH": .thursday, "FR": .friday, "SA": .saturday]
        let days = parts["BYDAY"]?.split(separator: ",").compactMap { day -> EKRecurrenceDayOfWeek? in
            guard let weekday = weekdays[String(day.suffix(2))] else { return nil }
            return EKRecurrenceDayOfWeek(weekday, weekNumber: Int(day.dropLast(2)) ?? 0)
        }
        var end: EKRecurrenceEnd?
        if let count = parts["COUNT"].flatMap({ Int($0) }), count > 0 {
            end = EKRecurrenceEnd(occurrenceCount: count)
        } else if let until = parts["UNTIL"].flatMap({ ICSParser.moment($0, zone: nil) }) {
            end = EKRecurrenceEnd(end: until.date)
        }
        self.init(recurrenceWith: frequency, interval: max(1, parts["INTERVAL"].flatMap { Int($0) } ?? 1), daysOfTheWeek: days,
                  daysOfTheMonth: numbers("BYMONTHDAY"), monthsOfTheYear: numbers("BYMONTH"), weeksOfTheYear: nil,
                  daysOfTheYear: nil, setPositions: numbers("BYSETPOS"), end: end)
    }
}

/// Rooz, the Origin calendar: opened with what to add in the link. It shows a preview and asks
/// before it saves anything.
nonisolated enum RoozLink {
    static let scheme = "rooz"
    /// Larger files go over the share sheet; Rooz opens .ics files.
    static let maxBytes = 200_000

    static var appURL: URL? { URL(string: "\(scheme)://") }

    static func add(ics: String) -> URL? {
        let data = Data(ics.utf8)
        guard data.count <= maxBytes else { return nil }
        let value = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return URL(string: "\(scheme)://add#ics=\(value)")
    }

    static func add(_ event: CalendarEvent) -> URL? {
        let zone = event.timeZone ?? .current
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = event.isAllDay ? .current : zone
        formatter.dateFormat = event.isAllDay ? "yyyy-MM-dd" : "yyyy-MM-dd'T'HH:mm"
        var values = [("title", event.title), ("start", formatter.string(from: event.start)), ("end", formatter.string(from: event.end))]
        if !event.isAllDay { values.append(("tz", zone.identifier)) }
        if let location = event.location { values.append(("location", location)) }
        if let notes = event.notes { values.append(("notes", notes)) }
        if let url = event.url { values.append(("url", url.absoluteString)) }
        let query = values.map { "\($0.0)=\(AppActions.encoded($0.1))" }.joined(separator: "&")
        return URL(string: "\(scheme)://add#\(query)")
    }
}
