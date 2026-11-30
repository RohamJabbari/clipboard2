import Foundation

/// Rows ask for their content on every render; classifying once per content hash keeps that cheap.
enum ClipContentCache {
    private static var cache: [String: ClipContent] = [:]

    static func content(of item: ClipItem) -> ClipContent {
        guard item.kind.isTextual else { return .plain }
        let key = item.contentHash.isEmpty ? item.id.uuidString : item.contentHash
        if let cached = cache[key] { return cached }
        let content = ClipContent.classify(item.text)
        if cache.count > 2_000 { cache.removeAll() }
        cache[key] = content
        return content
    }
}
