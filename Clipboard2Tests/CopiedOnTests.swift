import Testing
import Foundation
import SwiftData
@testable import Clipboard2

/// "on Roham's iPhone": which device an item was last copied on.
@MainActor
struct CopiedOnTests {
    let stores: TestStores
    var store: ClipStore { stores.store }
    let phone = DeviceIdentity(id: "phone-id", name: "Roham’s iPhone")

    init() throws {
        stores = try TestStores()
    }

    /// A payload as the iPhone writes it.
    private func phonePayload(_ text: String, lastCopiedAt: Int64 = 1_000) -> ClipPayload {
        var payload = ClipPayload(kind: ClipKind.text.rawValue, text: text, createdAt: 1_000, lastCopiedAt: lastCopiedAt,
                                  contentHash: ContentHasher.hash(text: text))
        payload.stampCopied(on: phone)
        return payload
    }

    @Test func aCaptureIsStampedWithThisMac() {
        let item = store.ingest(.text("mine", source: AppRef(bundleID: "com.apple.Safari", name: "Safari")))
        #expect(item.copiedOnId == DeviceIdentity.current.id && item.copiedOn == DeviceIdentity.current.name)
        #expect(item.copiedElsewhere() == nil)
        #expect(item.origin() == "Safari")
        #expect(!DeviceIdentity.current.name.isEmpty)
    }

    @Test func aCopyFromThePhoneSaysSoUntilThisMacCopiesItAgain() {
        let item = ClipItem(syncID: UUID(), spaceID: nil)
        phonePayload("from the phone").apply(to: item, arrivedAt: Date(syncMillis: 5_000))
        store.insertSynced(item)
        store.commitSynced()
        #expect(item.copiedElsewhere() == "Roham’s iPhone")
        #expect(item.origin() == "On Roham’s iPhone")
        item.sourceAppName = "Notes"
        #expect(item.origin() == "Notes on Roham’s iPhone")
        #expect(item.accessibilityDescription.contains("copied on Roham’s iPhone"))
        // The phone itself sees it as its own copy.
        #expect(item.copiedElsewhere(than: phone) == nil)

        store.ingest(.text("from the phone"))
        #expect(item.copiedOnId == DeviceIdentity.current.id && item.copiedElsewhere() == nil)
    }

    @Test func payloadsCarryTheDeviceBothWays() throws {
        let item = ClipItem(syncID: UUID(), spaceID: nil)
        phonePayload("round trip").apply(to: item)
        store.insertSynced(item)
        // Saving it here (a label) keeps the phone as the device it was copied on.
        store.setLabel("Phone note", for: item)
        let payload = SyncPayload.clip(ClipPayload(item: item))
        let json = String(decoding: try payload.canonicalJSON(), as: UTF8.self)
        #expect(json.contains("\"copiedOn\":\"Roham’s iPhone\"") && json.contains("\"copiedOnId\":\"phone-id\""))
        guard case .clip(let decoded) = try SyncPayload.decode(payload.canonicalJSON()) else {
            Issue.record("not a clip")
            return
        }
        #expect(decoded.copiedElsewhere(than: .current) == "Roham’s iPhone")

        // An older app's payload has no device: nothing to show, and no stale device left behind.
        var older = decoded
        older.copiedOn = nil
        older.copiedOnId = nil
        older.apply(to: item)
        #expect(item.copiedOn == nil && item.copiedOnId == nil && item.copiedElsewhere() == nil)
        #expect(!String(decoding: try SyncPayload.clip(ClipPayload(item: item)).canonicalJSON(), as: UTF8.self)
            .contains("copiedOn"))
    }

    @Test func theSyncStampChangesWithTheDevice() {
        let item = store.ingest(.text("stamped"))
        let mine = SyncEngine.stamp(item)
        item.lastCopy = .init(at: item.lastCopiedAt, device: phone.name, deviceId: phone.id)
        #expect(SyncEngine.stamp(item) != mine)
    }

    @Test func mergingDuplicatesKeepsTheNewestCopysDevice() {
        let old = store.ingest(.text("dup"), now: Date(timeIntervalSince1970: 1_000))
        let new = store.ingest(.text("other"), now: Date(timeIntervalSince1970: 2_000))
        store.togglePin(old)
        new.contentHash = old.contentHash
        new.copiedOn = phone.name
        new.copiedOnId = phone.id
        store.mergeDuplicates()
        #expect(store.allItems().map(\.id) == [old.id])
        #expect(old.lastCopiedAt == Date(timeIntervalSince1970: 2_000) && old.copiedElsewhere() == "Roham’s iPhone")
    }

    @Test func convergingDuplicatesKeepsTheNewestCopysDevice() {
        let a = ClipItem(syncID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, spaceID: "g")
        let b = ClipItem(syncID: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, spaceID: "g")
        a.markCopied(at: Date(timeIntervalSince1970: 1_000))
        b.markCopied(at: Date(timeIntervalSince1970: 2_000), on: phone)
        for item in [a, b] {
            item.text = "same"
            item.contentHash = "text:same"
            store.insertSynced(item)
        }
        store.commitSynced()
        store.convergeDuplicates(inSpace: "g")
        #expect(store.items(inSpace: "g").map(\.id) == [a.id])
        #expect(a.lastCopiedAt == Date(timeIntervalSince1970: 2_000) && a.copiedElsewhere() == "Roham’s iPhone")
    }

    @Test func backupsKeepTheDevice() throws {
        let item = ClipItem(syncID: UUID(), spaceID: nil)
        phonePayload("backed up").apply(to: item)
        let clip = BackupClip(item: item)
        let decoded = try JSONDecoder().decode(BackupClip.self, from: JSONEncoder().encode(clip))
        #expect(decoded.copiedOn == "Roham’s iPhone" && decoded.copiedOnId == "phone-id")
    }

    @Test func frozenV5IsTheCurrentModelsWithoutTheDevice() {
        func shape(_ schema: Schema) -> [String: Set<String>] {
            Dictionary(uniqueKeysWithValues: schema.entities.map { ($0.name, Set($0.attributes.map(\.name))) })
        }
        var current = shape(AppEnvironment.schema)
        current["ClipItem"]?.subtract(["copiedOn", "copiedOnId"])
        #expect(shape(Schema(versionedSchema: StoreSchemaV5.self)) == current)
    }

    @Test func aStoreFrom113MigratesWithoutADevice() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "Store-\(UUID())").appending(path: "Clipboard2.store")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        do {
            let v5 = Schema(versionedSchema: StoreSchemaV5.self)
            let old = try ModelContainer(for: v5, configurations: ModelConfiguration(schema: v5, url: url))
            let space = StoreSchemaV5.SyncSpace()
            space.id = "g1"
            space.canSend = false
            old.mainContext.insert(space)
            let item = StoreSchemaV5.ClipItem()
            item.text = "kept"
            item.isConcealed = true
            old.mainContext.insert(item)
            try old.mainContext.save()
        }
        // Straight through the plan (no fallback), so a frozen V5 that doesn't match fails here.
        let schema = AppEnvironment.schema
        let opened = try ModelContainer(for: schema, migrationPlan: StoreMigrationPlan.self,
                                        configurations: ModelConfiguration(schema: schema, url: url))
        let context = opened.mainContext
        let space = try #require(try context.fetch(FetchDescriptor<SyncSpace>()).first)
        #expect(space.id == "g1" && !space.canSend && space.canSeeSecrets)
        let item = try #require(try context.fetch(FetchDescriptor<ClipItem>()).first)
        #expect(item.text == "kept" && item.isConcealed && item.copiedOn == nil && item.copiedOnId == nil)
    }
}
