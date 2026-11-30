import Foundation

/// Item ids already told about (or already seen), so an item that arrives twice, by a live sync and
/// by a push, or by two syncs, is announced once. Bounded: an hour, at most 500 ids. Persisted, so
/// the iPhone's app and its notification extension share it.
nonisolated struct NotificationLedger: Codable, Equatable, Sendable {
    static let window: TimeInterval = 60 * 60
    static let limit = 500

    private(set) var seen: [String: Date] = [:]

    func contains(_ id: String) -> Bool { seen[id] != nil }

    /// Records ids at `now`, dropping what's older than the window and the oldest past the limit.
    mutating func insert<S: Sequence>(_ ids: S, at now: Date = .now) where S.Element == String {
        for id in ids { seen[id] = now }
        prune(now: now)
    }

    /// True when every id was seen already (an event about nothing new). An empty list is never seen.
    func allSeen(_ ids: [String]) -> Bool { !ids.isEmpty && ids.allSatisfy(contains) }

    private mutating func prune(now: Date) {
        let cutoff = now.addingTimeInterval(-Self.window)
        seen = seen.filter { $0.value >= cutoff }
        if seen.count > Self.limit {
            let keep = seen.sorted { $0.value > $1.value }.prefix(Self.limit)
            seen = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
    }

    // MARK: Storage

    static func load(_ defaults: UserDefaults, key: String) -> NotificationLedger {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(NotificationLedger.self, from: $0) } ?? NotificationLedger()
    }

    func save(_ defaults: UserDefaults, key: String) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: key) }
    }
}
