import AppKit
import Foundation
import SQLite3
import Testing
@testable import Clipboard2

// Codes from Messages (docs/features/notifications-contacts.md → Messages).

/// A small stand-in for Messages' database: the two tables and columns the reader uses.
private struct FakeMessagesDB {
    let url = FileManager.default.temporaryDirectory.appending(path: "chat-\(UUID()).db")
    private var handle: OpaquePointer?

    init() throws {
        guard sqlite3_open(url.path, &handle) == SQLITE_OK else { throw MessagesDatabaseError.noAccess }
        try exec("""
            CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT);
            CREATE TABLE message (ROWID INTEGER PRIMARY KEY, text TEXT, attributedBody BLOB, date INTEGER, is_from_me INTEGER,
                                  handle_id INTEGER);
            """)
    }

    func exec(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw MessagesDatabaseError.query(sql) }
    }

    /// A received (or sent) text; `body` goes in `attributedBody` like newer macOS writes it.
    func add(_ id: Int64, text: String?, body: Data? = nil, from sender: String?, at date: Date, mine: Bool = false) throws {
        if let sender { try exec("INSERT OR IGNORE INTO handle (ROWID, id) VALUES (\(id), '\(sender)')") }
        var statement: OpaquePointer?
        sqlite3_prepare_v2(handle, "INSERT INTO message VALUES (?, ?, ?, ?, ?, ?)", -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_int64(statement, 1, id)
        if let text { sqlite3_bind_text(statement, 2, text, -1, transient) } else { sqlite3_bind_null(statement, 2) }
        if let body { _ = body.withUnsafeBytes { sqlite3_bind_blob(statement, 3, $0.baseAddress, Int32(body.count), transient) } }
        sqlite3_bind_int64(statement, 4, MessagesDatabase.messagesTime(date))
        sqlite3_bind_int64(statement, 5, mine ? 1 : 0)
        if sender != nil { sqlite3_bind_int64(statement, 6, id) } else { sqlite3_bind_int64(statement, 6, 0) }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw MessagesDatabaseError.query("insert") }
    }

    func close() {
        sqlite3_close(handle)
        try? FileManager.default.removeItem(at: url)
    }
}

/// What Messages stores in `attributedBody`: an archived attributed string (typedstream).
private func attributedBody(_ text: String) -> Data {
    NSArchiver.archivedData(withRootObject: NSAttributedString(string: text))
}

struct MessagesDatabaseTests {
    @Test func readsTheTextOfAnAttributedBody() throws {
        #expect(MessagesDatabase.text(inAttributedBody: attributedBody("Your code is 482913")) == "Your code is 482913")
        // Long texts carry a two-byte length.
        let long = String(repeating: "x", count: 300) + " 123456"
        #expect(MessagesDatabase.text(inAttributedBody: attributedBody(long)) == long)
        #expect(MessagesDatabase.text(inAttributedBody: attributedBody("Grüße, Code 554433 ✅")) == "Grüße, Code 554433 ✅")
        #expect(MessagesDatabase.text(inAttributedBody: Data("nothing here".utf8)) == nil)
    }

    @Test func onlyRecentTextsFromOthersAfterTheLastLook() throws {
        let db = try FakeMessagesDB()
        defer { db.close() }
        let now = Date.now
        try db.add(1, text: "Old code 111111", from: "+43660", at: now.addingTimeInterval(-3600))
        try db.add(2, text: "G-482913 is your Google verification code.", from: "22000", at: now.addingTimeInterval(-60))
        try db.add(3, text: "Code 999999", from: nil, at: now.addingTimeInterval(-30), mine: true)
        try db.add(4, text: nil, body: attributedBody("Your PayPal code is 554433"), from: "PayPal", at: now.addingTimeInterval(-10))
        let database = MessagesDatabase(url: db.url)
        let texts = try database.texts(after: 0, since: now.addingTimeInterval(-600))
        #expect(texts.map(\.rowID) == [2, 4])
        #expect(texts.map(\.sender) == ["22000", "PayPal"])
        #expect(texts[1].text == "Your PayPal code is 554433")
        #expect(try database.texts(after: 2, since: now.addingTimeInterval(-600)).map(\.rowID) == [4])
    }

    @Test func noDatabaseMeansNoAccess() {
        let missing = MessagesDatabase(url: FileManager.default.temporaryDirectory.appending(path: "missing-\(UUID())/chat.db"))
        #expect(throws: MessagesDatabaseError.noAccess) { try missing.texts(after: 0, since: .now) }
    }
}

@MainActor
struct MessagesCodeReaderTests {
    @Test func aCodeIsFiledUnderItsSiteOrItsSender() throws {
        let google = try #require(MessagesCodeReader.code(in: ReceivedText(rowID: 1, text: "G-482913 is your Google verification code.",
                                                                            sender: "22000", date: .now)))
        #expect(google.code == "482913" && google.source == "google.com" && google.channel == .messages && google.sender == "22000")
        #expect(google.accountID == EmailCode.messagesAccount)
        let unknown = try #require(MessagesCodeReader.code(in: ReceivedText(rowID: 2, text: "Your login code: 7788",
                                                                             sender: "+43 660 1234567", date: .now)))
        #expect(unknown.source == "+43 660 1234567")
        #expect(MessagesCodeReader.code(in: ReceivedText(rowID: 3, text: "See you at 5", sender: "+1", date: .now)) == nil)
    }

    @Test func newTextsBecomeCodesAndNotificationsOnce() throws {
        let db = try FakeMessagesDB()
        defer { db.close() }
        let defaults = UserDefaults(suiteName: "MessagesCodes-\(UUID())")!
        let center = EmailCodeCenter(vault: MemoryEmailVault(), clients: OAuthClients(), defaults: defaults)
        var heard: [AppNotification] = []
        center.onNewCode = { heard.append(NotificationDiff.codeEvent($0, detail: center.detail(of: $0), showingCode: true)) }
        let reader = MessagesCodeReader(center: center, database: MessagesDatabase(url: db.url), defaults: defaults)
        let now = Date.now
        try db.add(1, text: "G-482913 is your Google verification code.", from: "22000", at: now.addingTimeInterval(-20))
        reader.look(now: now)
        #expect(reader.status == .reading)
        #expect(heard.map { "\($0.title) · \($0.body)" } == ["Code 482913 from google.com · In a text from 22000"])
        #expect(heard.first?.kind == .messages)
        // Looked at again, and the same code resent: still one.
        try db.add(2, text: "G-482913 is your Google verification code.", from: "22000", at: now.addingTimeInterval(-5))
        reader.look(now: now)
        #expect(heard.count == 1 && center.codes.count == 1)
    }

    @Test func withoutAccessItSaysSo() {
        let defaults = UserDefaults(suiteName: "MessagesCodes-\(UUID())")!
        let center = EmailCodeCenter(vault: MemoryEmailVault(), clients: OAuthClients(), defaults: defaults)
        let missing = MessagesDatabase(url: FileManager.default.temporaryDirectory.appending(path: "missing-\(UUID())/chat.db"))
        let reader = MessagesCodeReader(center: center, database: missing, defaults: defaults)
        #expect(!reader.isOn && reader.status == .off)
        reader.look()
        #expect(reader.status == .needsAccess)
    }
}
