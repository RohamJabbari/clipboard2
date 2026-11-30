import Foundation

/// A folder row's caption: "3 folders · 12 items", leaving out a zero part. Mac and iOS.
nonisolated enum FolderCaption {
    static func text(folders: Int, items: Int) -> String {
        var parts: [String] = []
        if folders > 0 { parts.append(folders == 1 ? "1 folder" : "\(folders) folders") }
        if items > 0 { parts.append(items == 1 ? "1 item" : "\(items) items") }
        return parts.isEmpty ? "Empty folder" : parts.joined(separator: " · ")
    }
}
