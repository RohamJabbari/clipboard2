import Foundation
import SwiftData

@Model
final class ClipItem {
    var id: UUID = UUID()
    var createdAt: Date = Date.now
    /// Sort key: bumped whenever the same content is copied again or pasted from Clipboard2.
    var lastCopiedAt: Date = Date.now
    var kindRaw: String = ClipKind.text.rawValue
    /// Plain text. For files: newline-separated paths. Empty for images.
    var text: String = ""
    /// Short single-line excerpt for list rows.
    var preview: String = ""
    @Attribute(.externalStorage) var rtfData: Data?
    @Attribute(.externalStorage) var htmlData: Data?
    var contentHash: String = ""
    var fileURLStrings: [String] = []
    /// File names inside the blob directory (never absolute paths).
    var imageFile: String?
    var thumbnailFile: String?
    var imageWidth: Int = 0
    var imageHeight: Int = 0
    var byteCount: Int = 0
    var sourceBundleID: String?
    var sourceAppName: String?
    var isPinned: Bool = false
    /// User-chosen name; a labelled item is pinned (kept forever) ("Prod DB host"); the content stays in `text`.
    var label: String?
    var pinnedAt: Date?
    var copyCount: Int = 1
    /// The sync group this item belongs to; nil is the personal space (also when not signed in).
    var spaceID: String?
    /// Text recognised on this Mac in an image item, for search. nil = not looked at yet;
    /// "" = looked at, no text. Never synced; each device recognises its own copy.
    var imageText: String?
    /// The Saved folder (`ClipFolder.id`) this item is in; only set while `isPinned`. An id with
    /// no folder in the item's space (deleted, or not synced yet) reads as the root of Saved.
    var folderID: UUID?
    /// An image holding an authenticator QR code (found on this Mac, never synced): it's kept like
    /// any image but never shared to a group or contact, and never sent to AI.
    var isConcealed: Bool = false
    /// The device it was last copied on: its name, and its `DeviceIdentity.id`, so a copy from
    /// another device can say "on Roham's iPhone". Synced; nil for copies made before it was recorded.
    var copiedOn: String?
    var copiedOnId: String?

    init(capture: ProcessedCapture, now: Date = .now) {
        id = UUID()
        createdAt = now
        lastCopiedAt = now
        kindRaw = capture.kind.rawValue
        text = capture.text
        preview = capture.preview
        rtfData = capture.rtfData
        htmlData = capture.htmlData
        contentHash = capture.hash
        fileURLStrings = capture.fileURLs.map(\.absoluteString)
        imageFile = capture.imageFile
        thumbnailFile = capture.thumbnailFile
        imageWidth = capture.imageWidth
        imageHeight = capture.imageHeight
        byteCount = capture.byteCount
        sourceBundleID = capture.source?.bundleID
        sourceAppName = capture.source?.name
    }

    var kind: ClipKind {
        get { ClipKind(rawValue: kindRaw) ?? .text }
        set { kindRaw = newValue.rawValue }
    }

    var fileURLs: [URL] { fileURLStrings.compactMap { URL(string: $0) } }

    var source: AppRef? {
        guard let sourceBundleID else { return nil }
        return AppRef(bundleID: sourceBundleID, name: sourceAppName ?? sourceBundleID)
    }

    /// True for text selected in another app that hasn't been saved to history.
    var isTransient: Bool { modelContext == nil }

    /// Row title: the label if there is one, otherwise the content excerpt.
    var displayTitle: String {
        if let label, !label.isEmpty { return label }
        return preview.isEmpty ? kind.displayName : preview
    }

    /// Text used for searching.
    var searchableText: String {
        (label.map { $0 + " " } ?? "") + contentSearchText
    }

    private var contentSearchText: String {
        switch kind {
        case .image: "Image \(imageWidth)×\(imageHeight)" + (imageText.map { " " + $0 } ?? "")
        case .file: fileURLs.map(\.lastPathComponent).joined(separator: " ") + " " + text
        default: text
        }
    }

    /// When this item will be removed by the age limit, or nil if it never expires.
    func expiryDate(maxAge: TimeInterval?) -> Date? {
        guard !isPinned, let maxAge else { return nil }
        return lastCopiedAt.addingTimeInterval(maxAge)
    }

    var accessibilityDescription: String {
        let app = sourceAppName.map { ", from \($0)" } ?? ""
        let device = copiedElsewhere().map { ", copied on \($0)" } ?? ""
        let pin = isPinned && label == nil ? ", saved" : ""
        let name = label.map { "\($0), " } ?? ""
        return "\(name)\(kind.displayName): \(preview)\(app)\(device)\(pin)"
    }
}

// MARK: - Where it was copied

extension ClipItem {
    /// When and on which device it was last copied, kept together so a merge never pairs one
    /// copy's time with another copy's device.
    struct LastCopy: Equatable {
        var at: Date
        var device: String?
        var deviceId: String?
    }

    var lastCopy: LastCopy {
        get { LastCopy(at: lastCopiedAt, device: copiedOn, deviceId: copiedOnId) }
        set {
            lastCopiedAt = newValue.at
            copiedOn = newValue.device
            copiedOnId = newValue.deviceId
        }
    }

    /// Records a copy made on `device` (this Mac unless a test says otherwise): it goes to the top
    /// of history and no longer reads as copied elsewhere.
    func markCopied(at date: Date = .now, on device: DeviceIdentity = .current) {
        lastCopy = LastCopy(at: date, device: device.name, deviceId: device.id)
    }

    /// The other device it was last copied on, for "on Roham's iPhone"; nil when that was this Mac
    /// or isn't known. The same rule as `ClipPayload.copiedElsewhere(than:)`.
    func copiedElsewhere(than device: DeviceIdentity = .current) -> String? {
        guard let copiedOn, !copiedOn.isEmpty, copiedOnId != device.id else { return nil }
        return copiedOn
    }

    /// Where it came from, for row subtitles: "Safari on Roham's iPhone", "On Roham's iPhone",
    /// "Safari", or nil. Copies made on this Mac name only the app, as they always did.
    func origin(on device: DeviceIdentity = .current) -> String? {
        guard let elsewhere = copiedElsewhere(than: device) else { return sourceAppName }
        return sourceAppName.map { "\($0) on \(elsewhere)" } ?? "On \(elsewhere)"
    }
}

/// A folder in Saved: groups saved clips of one space, one level deep. Not `FolderSaver` or
/// `FolderArchive`, which are about folders on disk.
@Model
final class ClipFolder {
    var id: UUID = UUID()
    var name: String = ""
    /// Optional tag, like an item's label.
    var label: String?
    var createdAt: Date = Date.now
    var updatedAt: Date = Date.now
    /// The sync group this folder belongs to; nil is the personal space.
    var spaceID: String?
    /// The folder it's in (same space); nil at the top level. An unknown parent, a cycle or more
    /// than 8 levels reads as top level (`FolderTree`).
    var parentID: UUID?

    init(name: String, spaceID: String? = nil, now: Date = .now) {
        self.id = UUID()
        self.name = name
        self.spaceID = spaceID
        self.createdAt = now
        self.updatedAt = now
    }
}

@Model
final class Snippet {
    var id: UUID = UUID()
    var name: String = ""
    var keyword: String = ""
    var body: String = ""
    var createdAt: Date = Date.now
    var updatedAt: Date = Date.now
    /// The sync group this snippet belongs to; nil is the personal space.
    var spaceID: String?

    init(name: String, keyword: String = "", body: String = "") {
        self.id = UUID()
        self.name = name
        self.keyword = keyword
        self.body = body
        self.createdAt = .now
        self.updatedAt = .now
    }
}
