import Foundation

/// How far the first sync after sign-in is (docs/features/ios.md → Sign-in), for the progress bar.
///
/// The server doesn't say how many items a space has, so each space is measured by its `seq`
/// range: from the cursor it starts at to its head (`GET /v1/heads`). Without heads (an older
/// server) every page counts as half of what's left. Previews count once their number is known.
/// `fraction` never goes down, even when an estimate turns out low or a space starts over.
nonisolated struct SyncProgress: Equatable, Sendable {
    enum Stage: Int, Comparable, Sendable {
        case connecting, items, previews, finishing, done

        static func < (a: Stage, b: Stage) -> Bool { a.rawValue < b.rawValue }
    }

    struct SpaceRange: Equatable, Sendable {
        var start: Int64
        /// The newest seq the server reported; nil without heads.
        var head: Int64?
        var position: Int64
        var pages = 0
        var finished = false

        /// Seqs this space spans, at least 1 so an empty space still counts.
        var span: Double { Double(max((head ?? start) - start, 1)) }

        var fraction: Double {
            if finished { return 1 }
            guard let head else { return 1 - pow(0.5, Double(pages)) }
            guard head > start else { return 0 }
            return min(max(Double(position - start) / Double(head - start), 0), 1)
        }
    }

    /// Share of the bar each stage fills.
    static let weights: [Stage: Double] = [.connecting: 0.05, .items: 0.75, .previews: 0.15, .finishing: 0.05]

    private(set) var stage: Stage = .connecting
    private(set) var spaces: [String: SpaceRange] = [:]
    private(set) var itemsFetched = 0
    private(set) var previewsTotal = 0
    private(set) var previewsDone = 0
    /// 0…1, never decreasing.
    private(set) var fraction: Double = 0

    init() {}

    var percent: Int { Int((fraction * 100).rounded(.down)) }

    var status: String {
        switch stage {
        case .connecting: "Connecting…"
        case .items: itemsFetched == 0 ? "Downloading items…" : "Downloading items… \(itemsFetched.formatted())"
        case .previews: "Loading previews \(previewsDone) of \(previewsTotal)"
        case .finishing: "Finishing up…"
        case .done: "Done"
        }
    }

    // MARK: Events

    /// The spaces to pull, each with the cursor it starts from and its head (when known).
    mutating func begin(cursors: [String: Int64], heads: [String: Int64]?) {
        spaces = cursors.reduce(into: [:]) { result, entry in
            let head = heads.map { $0[entry.key] ?? entry.value }
            result[entry.key] = SpaceRange(start: entry.value, head: head, position: entry.value)
        }
        stage = .items
        recompute()
    }

    mutating func page(spaceId: String, items: Int, nextSince: Int64, hasMore: Bool) {
        itemsFetched += items
        if var range = spaces[spaceId] {
            range.position = max(range.position, nextSince)
            range.pages += 1
            range.finished = !hasMore
            spaces[spaceId] = range
        }
        recompute()
    }

    /// The space is walked from 0 again (`resetRequired`); the bar holds until it catches up.
    mutating func restart(spaceId: String) {
        guard var range = spaces[spaceId] else { return }
        range.start = 0
        range.position = 0
        range.pages = 0
        range.finished = false
        spaces[spaceId] = range
        recompute()
    }

    mutating func beginPreviews(total: Int) {
        for id in spaces.keys { spaces[id]?.finished = true }
        stage = .previews
        previewsTotal = max(total, 0)
        previewsDone = 0
        recompute()
    }

    mutating func previewDone() {
        previewsDone = min(previewsDone + 1, previewsTotal)
        recompute()
    }

    mutating func beginFinishing() {
        stage = max(stage, .finishing)
        recompute()
    }

    mutating func finish() {
        stage = .done
        recompute()
    }

    // MARK: Computing

    var itemsFraction: Double {
        if stage > .items { return 1 }
        guard !spaces.isEmpty else { return 0 }
        let ranges = Array(spaces.values)
        // With heads, big spaces weigh more; without, every space counts the same.
        if ranges.allSatisfy({ $0.head != nil }) {
            let total = ranges.reduce(0) { $0 + $1.span }
            return ranges.reduce(0) { $0 + $1.fraction * $1.span } / total
        }
        return ranges.reduce(0) { $0 + $1.fraction } / Double(ranges.count)
    }

    var previewsFraction: Double {
        if stage > .previews { return 1 }
        guard stage == .previews else { return 0 }
        return previewsTotal == 0 ? 1 : Double(previewsDone) / Double(previewsTotal)
    }

    private mutating func recompute() {
        if stage == .done {
            fraction = 1
            return
        }
        let w = Self.weights
        var computed = (stage > .connecting ? w[.connecting]! : 0)
        computed += w[.items]! * itemsFraction
        computed += w[.previews]! * previewsFraction
        // The last share fills only when everything is done, so the bar never sits at 100 % early.
        fraction = min(max(fraction, computed), 0.99)
    }
}
