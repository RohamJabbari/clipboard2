import SwiftUI
import UniformTypeIdentifiers

// Which other apps a copied item belongs in (docs/features/ios.md → Other apps): a pass goes to
// Wallet, an .ics file to the calendar, an address to Maps. Carried out by AppActionRunner.

/// One thing to do with an item in another app.
nonisolated enum AppAction: Hashable, Identifiable, Sendable {
    case wallet
    /// An event found in the text; nil reads the item's file, calendar text or pass.
    case rooz(CalendarEvent?)
    case calendar(CalendarEvent?)
    /// A number or address for a contact; nil reads the item's contact card.
    case contacts(ContactDetail?)
    case maps(String)
    case googleMaps(String)
    case call(String)
    case message(String)
    case whatsApp(String)
    case mail(String)
    case track(Parcel)
    case openLink(URL)
    case savePhotos
    case saveFiles

    enum ContactDetail: Hashable, Sendable {
        case phone(String), email(String)
    }

    var id: Self { self }

    var title: String {
        switch self {
        case .wallet: "Add to Wallet"
        case .rooz: "Add to Rooz"
        case .calendar: "Add to Calendar"
        case .contacts: "Add to Contacts"
        case .maps: "Open in Maps"
        case .googleMaps: "Open in Google Maps"
        case .call(let number): "Call \(number)"
        case .message: "Send a message"
        case .whatsApp: "Open in WhatsApp"
        case .mail: "Write an email"
        case .track(let parcel): "Track with \(parcel.carrier.name)"
        case .openLink: "Open Link"
        case .savePhotos: "Save to Photos"
        case .saveFiles: "Save to Files"
        }
    }

    var symbol: String {
        switch self {
        case .wallet: "wallet.pass"
        case .rooz, .calendar: "calendar.badge.plus"
        case .contacts: "person.crop.circle.badge.plus"
        case .maps, .googleMaps: "map"
        case .call: "phone"
        case .message, .whatsApp: "message"
        case .mail: "envelope"
        case .track: "shippingbox"
        case .openLink: "safari"
        case .savePhotos: "photo.badge.plus"
        case .saveFiles: "folder.badge.plus"
        }
    }

    /// Worth a button of its own, on the item's row and large in its preview. The others are in
    /// the menu.
    var isMain: Bool {
        switch self {
        case .openLink, .savePhotos, .saveFiles: false
        default: true
        }
    }
}

/// A parcel's number, from a carrier whose numbers can't be mistaken for anything else.
nonisolated struct Parcel: Hashable, Sendable {
    enum Carrier: Sendable {
        case ups, dhl, austrianPost

        var name: String {
            switch self {
            case .ups: "UPS"
            case .dhl: "DHL"
            case .austrianPost: "Post"
            }
        }
    }

    var carrier: Carrier
    var number: String

    var url: URL? {
        switch carrier {
        case .ups: URL(string: "https://www.ups.com/track?tracknum=\(number)")
        case .dhl: URL(string: "https://www.dhl.de/de/privatkunden/dhl-sendungsverfolgung.html?piececode=\(number)")
        case .austrianPost: URL(string: "https://www.post.at/sv/sendungsdetails?snr=\(number)")
        }
    }

    /// The first parcel number in a text.
    static func find(in text: String) -> Parcel? {
        // UPS writes its numbers in groups: "1Z 999 AA1 01 2345 6784".
        let grouped = text.range(of: #"\b1Z(\s?[0-9A-Za-z]){16}\b"#, options: .regularExpression).map { String(text[$0]) } ?? text
        let candidates = [grouped.filter { !$0.isWhitespace }]
            + text.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.map(String.init)
        return candidates.lazy.compactMap { Parcel(number: $0.uppercased()) }.first
    }

    init?(number: String) {
        func matches(_ pattern: String) -> Bool { number.range(of: "^(?:\(pattern))$", options: .regularExpression) != nil }
        if matches("1Z[0-9A-Z]{15}[0-9]"), Self.isUPS(number) {
            self.init(carrier: .ups, number: number)
        } else if matches("[A-Z]{2}[0-9]{9}(AT|DE)"), Self.isPostal(number) {
            self.init(carrier: number.hasSuffix("AT") ? .austrianPost : .dhl, number: number)
        } else if matches("JJD[0-9]{12,21}|00340[0-9]{15}") {
            self.init(carrier: .dhl, number: number)
        } else {
            return nil
        }
    }

    init(carrier: Carrier, number: String) {
        self.carrier = carrier
        self.number = number
    }

    /// UPS's check digit, over what follows "1Z".
    private static func isUPS(_ number: String) -> Bool {
        let values = number.dropFirst(2).compactMap { character -> Int? in
            character.wholeNumberValue ?? character.asciiValue.map { (Int($0) - 63) % 10 }
        }
        guard values.count == 16, let check = values.last else { return false }
        let sum = values.dropLast().enumerated().reduce(0) { $0 + $1.element * ($1.offset.isMultiple(of: 2) ? 1 : 2) }
        return (10 - sum % 10) % 10 == check
    }

    /// The check digit of international post numbers (UPU S10).
    private static func isPostal(_ number: String) -> Bool {
        let digits = number.dropFirst(2).dropLast(2).compactMap(\.wholeNumberValue)
        guard digits.count == 9 else { return false }
        let rest = 11 - zip(digits, [8, 6, 4, 2, 3, 5, 9, 7]).reduce(0) { $0 + $1.0 * $1.1 } % 11
        return digits[8] == (rest == 10 ? 0 : rest == 11 ? 5 : rest)
    }
}

nonisolated enum AppActions {
    /// What a clip can go into, the best first, leaving out apps that aren't installed.
    @MainActor
    static func of(_ clip: MobileClip, now: Date = .now) -> [AppAction] {
        found(in: clip, now: now).filter { action in
            switch action {
            case .rooz: Installed.rooz
            case .googleMaps: Installed.googleMaps
            case .whatsApp: Installed.whatsApp
            default: true
            }
        }
    }

    /// The best one, when it deserves a button.
    @MainActor
    static func main(of clip: MobileClip) -> AppAction? {
        of(clip).first.flatMap { $0.isMain ? $0 : nil }
    }

    /// Everything that fits a clip, installed or not.
    @MainActor
    static func found(in clip: MobileClip, now: Date = .now) -> [AppAction] {
        switch clip.kind {
        case .image: return [.savePhotos]
        case .file: return clip.fileNames.isEmpty ? [] : actions(forFiles: clip.fileNames)
        case .text, .richText:
            guard let text = clip.payload.text, clip.hiddenKind == nil else { return [] }
            let created = Date(syncMillis: clip.payload.createdAt)
            return TextCache.actions(for: text, content: clip.content, copiedAt: created, now: now)
        }
    }

    // MARK: Files

    static func actions(forFiles names: [String]) -> [AppAction] {
        let extensions = names.map { ($0 as NSString).pathExtension.lowercased() }
        func all(_ wanted: String...) -> Bool { extensions.allSatisfy(wanted.contains) }
        if all("pkpass") { return [.wallet, .rooz(nil), .calendar(nil), .saveFiles] }
        if all("ics", "ical") { return [.rooz(nil), .calendar(nil), .saveFiles] }
        if all("vcf", "vcard") { return [.contacts(nil), .saveFiles] }
        let types = extensions.map { UTType(filenameExtension: $0) }
        let isMedia = types.allSatisfy { type in
            type.map { ($0.conforms(to: .image) && !$0.conforms(to: .svg)) || $0.conforms(to: .movie) } == true
        }
        return isMedia ? [.savePhotos, .saveFiles] : [.saveFiles]
    }

    // MARK: Text

    /// Longer texts are articles and documents: a date somewhere in one isn't why it was copied.
    private static let maxTextLength = 1_000

    static func actions(for text: String, content: ClipContent, copiedAt: Date, now: Date) -> [AppAction] {
        if ICSParser.isCalendar(text) { return [.rooz(nil), .calendar(nil)] }
        if text.contains("BEGIN:VCARD"), text.contains("END:VCARD") { return [.contacts(nil)] }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch content {
        case .link(let url): return [.openLink(url)]
        case .email(let address): return [.mail(address), .contacts(.email(address))]
        case .color, .json, .command: return []
        case .plain, .phone, .sensitive:
            guard value.count <= maxTextLength else { return [] }
            if let parcel = Parcel.find(in: value) { return [.track(parcel)] }
            if case .sensitive = content { return [] }
            if case .phone(let number) = content { return actions(forPhone: number) }
            return actions(inPlain: value, copiedAt: copiedAt, now: now)
        }
    }

    private static func actions(forPhone number: String) -> [AppAction] {
        [.call(number), .message(number)] + (number.hasPrefix("+") ? [.whatsApp(number)] : []) + [.contacts(.phone(number))]
    }

    /// Dates, addresses and phone numbers in a sentence or a signature.
    private static func actions(inPlain text: String, copiedAt: Date, now: Date) -> [AppAction] {
        let types: NSTextCheckingResult.CheckingType = [.date, .address, .phoneNumber]
        guard let detector = try? NSDataDetector(types: types.rawValue) else { return [] }
        let matches = detector.matches(in: text, range: NSRange(text.startIndex..., in: text))
        func string(_ match: NSTextCheckingResult) -> String {
            Range(match.range, in: text).map { String(text[$0]) } ?? ""
        }
        let address = matches.first { $0.resultType == .address }
            .map { string($0).split(whereSeparator: \.isNewline).joined(separator: ", ") }
        // Order and account numbers look like phone numbers too, but don't start like one.
        let phone = matches.first { $0.resultType == .phoneNumber && ["+", "0", "("].contains(string($0).prefix(1)) }
            .flatMap(\.phoneNumber)
        let event = matches.lazy.filter { $0.resultType == .date }
            .compactMap { event(at: $0, written: string($0), in: text, location: address, copiedAt: copiedAt) }
            .first { ($0.isAllDay ? Calendar.current.startOfDay(for: now) : now) <= $0.start }
        var actions: [AppAction] = []
        if let event { actions += [.rooz(event), .calendar(event)] }
        if let address { actions += [.maps(address), .googleMaps(address)] }
        if let phone { actions += self.actions(forPhone: phone) }
        return actions
    }

    /// An event for a date in a text, titled with the text's first line. Only for a time or a full
    /// date: "today" alone is no appointment. "Tomorrow at 3" is counted from now by iOS, so it
    /// only holds on the day it was copied.
    private static func event(at match: NSTextCheckingResult, written: String, in text: String, location: String?,
                              copiedAt: Date) -> CalendarEvent? {
        guard let start = match.date else { return nil }
        func has(_ pattern: String) -> Bool { written.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil }
        let hasTime = has(#"\d{1,2}:\d{2}|\d\s?(am|pm|a\.m\.|p\.m\.|uhr|h)\b|\b(at|um)\s\d"#)
        let hasDate = has(#"\d{1,2}[./-]\s?\d{1,2}[./-]|\d{4}-\d{2}-\d{2}"#)
            || (has(#"\d"#) && has(#"\b(jan|feb|m[aä]r|apr|ma[iy]|jun|jul|aug|sep|o[ck]t|nov|de[cz]|j[aä]n)"#))
        guard hasTime || hasDate, hasDate || Calendar.current.isDateInToday(copiedAt) else { return nil }
        let line = text.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? text
        let title = line.count > 80 ? String(line.prefix(79)) + "…" : line
        let day = Calendar.current.startOfDay(for: start)
        let end = start.addingTimeInterval(match.duration > 0 ? match.duration : 3600)
        return CalendarEvent(title: title, start: hasTime ? start : day, end: hasTime ? end : day, isAllDay: !hasTime,
                             timeZone: hasTime ? match.timeZone : nil, location: location, notes: text == title ? nil : text)
    }

    // MARK: Addresses to open

    /// A value inside a link: only what never means anything there stays as it is.
    static func encoded(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }

    private static let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")

    /// "+43 (660) 123" as other apps take it: digits, with the + in front.
    static func dialable(_ number: String) -> String {
        // "+43 (0)660": the 0 is for calls from inside the country.
        let number = number.hasPrefix("+") ? number.replacingOccurrences(of: "(0)", with: "") : number
        return (number.hasPrefix("+") ? "+" : "") + number.filter { $0.isASCII && $0.isNumber }
    }

    /// The link that carries an action out; nil when it takes more than opening one.
    static func url(for action: AppAction) -> URL? {
        switch action {
        case .maps(let address): URL(string: "https://maps.apple.com/?q=\(encoded(address))")
        case .googleMaps(let address): URL(string: "comgooglemaps://?q=\(encoded(address))")
        case .call(let number): URL(string: "tel:\(dialable(number))")
        case .message(let number): URL(string: "sms:\(dialable(number))")
        case .whatsApp(let number): URL(string: "whatsapp://send?phone=\(dialable(number).filter(\.isNumber))")
        case .mail(let address): URL(string: "mailto:\(address.split(separator: "@").map { encoded(String($0)) }.joined(separator: "@"))")
        case .track(let parcel): parcel.url
        case .openLink(let url): url
        case .rooz(let event?): RoozLink.add(event)
        default: nil
        }
    }
}

/// Which of the apps with a scheme of their own are on this phone (each is listed under
/// LSApplicationQueriesSchemes). Asked once until the app comes to the front again: rows ask on
/// every render.
@MainActor
private enum Installed {
    static var rooz: Bool { has(RoozLink.scheme) }
    static var googleMaps: Bool { has("comgooglemaps") }
    static var whatsApp: Bool { has("whatsapp") }

    private static var known: [String: Bool] = [:]
    private static var observer: (any NSObjectProtocol)?

    private static func has(_ scheme: String) -> Bool {
        if observer == nil {
            observer = NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil,
                                                              queue: .main) { _ in
                MainActor.assumeIsolated { known = [:] }
            }
        }
        if let answer = known[scheme] { return answer }
        let answer = URL(string: "\(scheme)://").map(UIApplication.shared.canOpenURL) ?? false
        known[scheme] = answer
        return answer
    }
}

/// Rows ask on every render; looking for dates and addresses once per text and day keeps that cheap.
@MainActor
private enum TextCache {
    private struct Key: Hashable {
        var text: String
        var copiedDay: Date
        var day: Date
    }

    private static var cache: [Key: [AppAction]] = [:]

    static func actions(for text: String, content: ClipContent, copiedAt: Date, now: Date) -> [AppAction] {
        let calendar = Calendar.current
        let key = Key(text: text, copiedDay: calendar.startOfDay(for: copiedAt), day: calendar.startOfDay(for: now))
        let found: [AppAction]
        if let cached = cache[key] {
            found = cached
        } else {
            found = AppActions.actions(for: text, content: content, copiedAt: copiedAt, now: now)
            if cache.count > 2_000 { cache.removeAll() }
            cache[key] = found
        }
        // An event that has begun since isn't worth adding any more.
        return found.filter { action in
            switch action {
            case .rooz(let event?), .calendar(let event?): event.isAllDay || event.start >= now
            default: true
            }
        }
    }
}
