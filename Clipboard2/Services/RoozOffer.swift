import AppKit

/// A copied calendar (an .ics file or its text) is offered to Rooz, the Origin calendar. Rooz
/// opens in the browser with the events in the link's fragment, which never reaches a server,
/// shows them and asks before it adds anything.
nonisolated enum RoozOffer {
    /// Browsers and Rooz take links of this size.
    static let maxBytes = 200_000

    @MainActor
    static func offer(for item: ClipItem) {
        let kind = item.kind, text = item.text, files = item.fileURLs
        guard kind == .file || (kind.isTextual && isCalendar(text)) else { return }
        Task {
            guard let calendar = await calendar(kind: kind, text: text, files: files), let link = link(for: calendar) else { return }
            ActionToast.show(title(of: calendar), detail: "Copied calendar event", symbol: "calendar.badge.plus",
                             actions: [.init(title: "Add to Rooz", isPrimary: true) { NSWorkspace.shared.open(link) }], duration: .seconds(8))
        }
    }

    static func isCalendar(_ text: String) -> Bool {
        text.contains("BEGIN:VCALENDAR") && text.contains("BEGIN:VEVENT")
    }

    /// The copied text, or what is in the one .ics file that was copied. Read off the main thread:
    /// the file may be on a slow disk.
    @concurrent
    static func calendar(kind: ClipKind, text: String, files: [URL]) async -> String? {
        guard kind == .file else { return isCalendar(text) ? text : nil }
        guard files.count == 1, let file = files.first, ["ics", "ical"].contains(file.pathExtension.lowercased()),
              let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= maxBytes,
              let read = try? String(contentsOf: file, encoding: .utf8), isCalendar(read) else { return nil }
        return read
    }

    static func link(for calendar: String) -> URL? {
        let data = Data(calendar.utf8)
        guard data.count <= maxBytes else { return nil }
        let value = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return URL(string: "https://rooz.originkit.net/add#ics=\(value)")
    }

    /// The event's name, or how many there are.
    static func title(of calendar: String) -> String {
        let count = calendar.components(separatedBy: "BEGIN:VEVENT").count - 1
        guard count == 1 else { return "\(count) events" }
        let event = calendar.components(separatedBy: "BEGIN:VEVENT")[1]
        let line = event.components(separatedBy: .newlines).first { $0.hasPrefix("SUMMARY:") || $0.hasPrefix("SUMMARY;") }
        let name = line?.split(separator: ":", maxSplits: 1).last?
            .replacingOccurrences(of: "\\,", with: ",").replacingOccurrences(of: "\\;", with: ";").replacingOccurrences(of: "\\n", with: " ")
            .trimmingCharacters(in: .whitespaces) ?? ""
        return name.isEmpty ? "Event" : name.count > 60 ? name.prefix(59) + "…" : name
    }
}
