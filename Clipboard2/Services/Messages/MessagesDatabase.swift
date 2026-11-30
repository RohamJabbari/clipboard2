import Foundation
import SQLite3

// Codes from Messages (docs/features/notifications-contacts.md → Messages): the texts this Mac
// receives are in Messages' own database. Reading it needs Full Disk Access. Read-only, and only
// what arrived since the last look: the text, its sender and its time.

/// One received text.
nonisolated struct ReceivedText: Equatable, Sendable {
    var rowID: Int64
    var text: String
    var sender: String?
    var date: Date
}

nonisolated enum MessagesDatabaseError: Error, Equatable {
    /// No Full Disk Access (or no Messages database at all).
    case noAccess
    case query(String)
}

/// `~/Library/Messages/chat.db`, opened read-only for one look at a time.
nonisolated struct MessagesDatabase: Sendable {
    var url: URL

    static let standard = MessagesDatabase(url: FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library/Messages/chat.db"))

    /// Messages counts in nanoseconds since 2001.
    static func date(fromMessages value: Int64) -> Date {
        Date(timeIntervalSinceReferenceDate: Double(value) / 1_000_000_000)
    }

    static func messagesTime(_ date: Date) -> Int64 {
        Int64(date.timeIntervalSinceReferenceDate * 1_000_000_000)
    }

    /// Texts others sent after `rowID` and no earlier than `since`, oldest first.
    func texts(after rowID: Int64, since: Date, limit: Int = 200) throws -> [ReceivedText] {
        var handle: OpaquePointer?
        let uri = "file:" + url.path(percentEncoded: true) + "?mode=ro"
        guard sqlite3_open_v2(uri, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw MessagesDatabaseError.noAccess
        }
        defer { sqlite3_close(handle) }
        let sql = """
            SELECT m.ROWID, m.text, m.attributedBody, m.date, h.id FROM message m LEFT JOIN handle h ON h.ROWID = m.handle_id
            WHERE m.ROWID > ?1 AND m.date >= ?2 AND m.is_from_me = 0 ORDER BY m.ROWID LIMIT ?3
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            let message = String(cString: sqlite3_errmsg(handle))
            // Without Full Disk Access the file opens but can't be read.
            if message.contains("authorization denied") || message.contains("unable to open") { throw MessagesDatabaseError.noAccess }
            throw MessagesDatabaseError.query(message)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, rowID)
        sqlite3_bind_int64(statement, 2, Self.messagesTime(since))
        sqlite3_bind_int64(statement, 3, Int64(limit))
        var texts: [ReceivedText] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                let message = String(cString: sqlite3_errmsg(handle))
                if step == SQLITE_AUTH || step == SQLITE_CANTOPEN || step == SQLITE_PERM { throw MessagesDatabaseError.noAccess }
                throw MessagesDatabaseError.query(message)
            }
            let id = sqlite3_column_int64(statement, 0)
            let plain = sqlite3_column_text(statement, 1).map { String(cString: $0) }
            let body = plain?.isEmpty == false ? plain : Self.blob(statement, column: 2).flatMap(Self.text(inAttributedBody:))
            guard let body else { continue }
            let sender = sqlite3_column_text(statement, 4).map { String(cString: $0) }
            texts.append(ReceivedText(rowID: id, text: body, sender: sender, date: Self.date(fromMessages: sqlite3_column_int64(statement, 3))))
        }
        return texts
    }

    private static func blob(_ statement: OpaquePointer, column: Int32) -> Data? {
        guard let bytes = sqlite3_column_blob(statement, column) else { return nil }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
    }

    /// The plain text of an `attributedBody`, an `NSAttributedString` in the old typedstream
    /// format (newer macOS leaves `text` empty). Its string follows the `NSString` class name: a
    /// `+`, a length (one byte; 0x81 then two bytes; 0x82 then four, little-endian), then UTF-8.
    static func text(inAttributedBody data: Data) -> String? {
        let bytes = [UInt8](data)
        guard let start = bytes.firstRange(of: Array("NSString".utf8))?.upperBound,
              let plus = bytes[start..<min(bytes.count, start + 16)].firstIndex(of: 0x2B) else { return nil }
        var index = plus + 1
        guard index < bytes.count else { return nil }
        let length: Int
        switch bytes[index] {
        case 0x81:
            guard index + 2 < bytes.count else { return nil }
            length = Int(bytes[index + 1]) | Int(bytes[index + 2]) << 8
            index += 3
        case 0x82:
            guard index + 4 < bytes.count else { return nil }
            length = (0..<4).reduce(0) { $0 | Int(bytes[index + 1 + $1]) << (8 * $1) }
            index += 5
        default:
            length = Int(bytes[index])
            index += 1
        }
        guard length > 0, index + length <= bytes.count else { return nil }
        return String(bytes: bytes[index..<index + length], encoding: .utf8)
    }
}
