import QuickLookThumbnailing
import SwiftUI
import UniformTypeIdentifiers

/// Pictures for lists and the hold preview, fetched when a row first shows: an image's own
/// thumbnail, or one drawn from a file's first page (a photo, PDF or video copied in Finder).
/// Nothing needs copying first, and a row redraws as soon as its picture lands.
@MainActor
final class ClipThumbnails {
    static let shared = ClipThumbnails()

    /// Files larger than this are not downloaded just for a thumbnail.
    static let maxFileBytes = 25 << 20
    /// Long side of a file thumbnail, in pixels.
    static let filePixels: CGFloat = 720
    /// A failed load is tried again after this long (offline, server busy).
    private static let retryAfter: TimeInterval = 60

    private var running: [String: Task<UIImage?, Never>] = [:]
    private var failedAt: [String: Date] = [:]
    private static let directory: URL = {
        let url = URL.cachesDirectory.appending(path: "FileThumbnails", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    /// Whether the clip has a picture to show at all.
    static func hasPicture(_ clip: MobileClip) -> Bool {
        switch clip.kind {
        case .image: clip.payload.thumbBlob != nil || clip.localThumb != nil || clip.payload.imageBlob != nil || clip.localImage != nil
        case .file: firstFileIsVisual(clip)
        case .text, .richText: false
        }
    }

    /// Already on disk: shown on the first frame, without a flash of the badge.
    func cached(_ clip: MobileClip) -> UIImage? {
        switch clip.kind {
        case .image: ThumbnailCache.image(at: clip.thumbnailFile)
        case .file: ThumbnailCache.image(at: existing(Self.fileThumbnailURL(clip)))
        case .text, .richText: nil
        }
    }

    func load(_ clip: MobileClip, model: AppModel) async -> UIImage? {
        if let image = cached(clip) { return image }
        guard Self.hasPicture(clip) else { return nil }
        let key = Self.key(clip)
        if let failed = failedAt[key], Date().timeIntervalSince(failed) < Self.retryAfter { return nil }
        if let task = running[key] { return await task.value }
        // Not tied to the row: scrolling past doesn't throw away a download that's half done.
        let task = Task { await Self.make(clip, model: model) }
        running[key] = task
        let image = await task.value
        running[key] = nil
        if image == nil { failedAt[key] = Date() } else { failedAt[key] = nil }
        return image
    }

    private static func make(_ clip: MobileClip, model: AppModel) async -> UIImage? {
        do {
            switch clip.kind {
            case .image:
                if clip.payload.thumbBlob != nil || clip.localThumb != nil {
                    return ThumbnailCache.image(at: try await model.thumbnailFile(of: clip))
                }
                return try await drawThumbnail(of: try await model.imageFile(of: clip), into: fileThumbnailURL(clip))
            case .file:
                return try await drawThumbnail(of: try await model.file(of: clip, at: 0), into: fileThumbnailURL(clip))
            case .text, .richText:
                return nil
            }
        } catch {
            Log.sync.notice("No thumbnail for \(clip.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// QuickLook draws the file's first page or frame; it's kept as a JPEG for next time.
    private static func drawThumbnail(of file: URL, into target: URL) async throws -> UIImage? {
        let scale = UIScreen.main.scale
        let size = CGSize(width: filePixels / scale, height: filePixels / scale)
        let request = QLThumbnailGenerator.Request(fileAt: file, size: size, scale: scale, representationTypes: .thumbnail)
        let image = try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).uiImage
        try image.jpegData(compressionQuality: 0.8)?.write(to: target, options: .atomic)
        return ThumbnailCache.image(at: target)
    }

    private static func firstFileIsVisual(_ clip: MobileClip) -> Bool {
        guard let name = clip.fileNames.first,
              let type = UTType(filenameExtension: URL(filePath: name).pathExtension) else { return false }
        let size = clip.localFiles?.first?.size ?? clip.payload.fileBlobs?.first?.size ?? Int.max
        return size <= maxFileBytes && [UTType.image, .pdf, .movie].contains { type.conforms(to: $0) }
    }

    private static func key(_ clip: MobileClip) -> String {
        clip.payload.contentHash.isEmpty ? clip.id : clip.payload.contentHash
    }

    private static func fileThumbnailURL(_ clip: MobileClip) -> URL {
        directory.appending(path: "\(key(clip)).jpg")
    }

    private func existing(_ url: URL) -> URL? {
        FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
}

/// A clip's picture for a row or preview, with `content` drawing it (nil: none, or not yet).
struct ClipThumbnail<Content: View>: View {
    @Environment(AppModel.self) private var model: AppModel?
    let clip: MobileClip
    @ViewBuilder let content: (UIImage?) -> Content
    @State private var image: UIImage?

    init(clip: MobileClip, @ViewBuilder content: @escaping (UIImage?) -> Content) {
        self.clip = clip
        self.content = content
        _image = State(initialValue: ClipThumbnails.shared.cached(clip))
    }

    var body: some View {
        content(image)
            .task(id: "\(clip.id)/\(clip.payload.contentHash)/\(clip.payload.thumbBlob ?? "")") {
                guard ClipThumbnails.hasPicture(clip), let model else { return }
                let loaded = await ClipThumbnails.shared.load(clip, model: model)
                if loaded !== image { withMotion { image = loaded } }
            }
    }
}
