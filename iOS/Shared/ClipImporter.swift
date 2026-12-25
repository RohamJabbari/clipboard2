import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Something to add to Copies, from the share extension or the app's paste button.
nonisolated enum IncomingContent: Sendable {
    case text(String)
    case url(URL)
    case image(Data)
    /// Files already copied somewhere this process can read.
    case files([URL])
}

/// How a new clip is filed: in history (Copies), or saved with a label and folder.
nonisolated struct SaveOptions: Sendable, Equatable {
    var save = false
    var label: String?
    var folderId: String?

    init(save: Bool = false, label: String? = nil, folderId: String? = nil) {
        self.save = save
        self.label = label
        self.folderId = folderId
    }
}

nonisolated enum ClipImporterError: LocalizedError {
    case unreadableImage
    case noFiles

    var errorDescription: String? {
        switch self {
        case .unreadableImage: "This image couldn't be read."
        case .noFiles: "There was nothing to add."
        }
    }
}

/// Builds clips the way the Mac does (same content hashes, previews and payload fields), so a
/// text shared on the iPhone and copied on the Mac merge into one item.
nonisolated enum ClipImporter {
    static var sourceName: String { "iPhone" }

    static func makeClip(_ content: IncomingContent, spaceId: String, options: SaveOptions,
                         now: Date = .now, id: String = SyncCrypto.newID()) throws -> MobileClip {
        let ms = now.syncMillis
        var clip: MobileClip
        switch content {
        case .text(let text):
            var payload = ClipPayload(kind: ClipKind.text.rawValue, text: text, preview: TextPreview.make(text),
                                      createdAt: ms, lastCopiedAt: ms, contentHash: ContentHasher.hash(text: text))
            payload.byteCount = text.utf8.count
            clip = MobileClip(id: id, spaceId: spaceId, payload: payload, updatedAt: ms)
        case .url(let url):
            return try makeClip(.text(url.absoluteString), spaceId: spaceId, options: options, now: now, id: id)
        case .image(let data):
            guard let output = processImage(data) else { throw ClipImporterError.unreadableImage }
            let full = "local-\(id).png", thumb = "local-\(id)-thumb.png"
            try output.png.write(to: SharedContainer.blobsDirectory.appending(path: full), options: .atomic)
            try output.thumbnail.write(to: SharedContainer.blobsDirectory.appending(path: thumb), options: .atomic)
            var payload = ClipPayload(kind: ClipKind.image.rawValue, text: "", preview: "Image \(output.width)×\(output.height)",
                                      createdAt: ms, lastCopiedAt: ms,
                                      contentHash: output.pixelHash ?? ContentHasher.hash(imageData: data))
            payload.imageWidth = output.width
            payload.imageHeight = output.height
            payload.byteCount = output.png.count
            clip = MobileClip(id: id, spaceId: spaceId, payload: payload, updatedAt: ms, localImage: full, localThumb: thumb)
        case .files(let urls):
            let regular = urls.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
                .prefix(SyncConfig.maxFilesPerItem)
            guard !regular.isEmpty else { throw ClipImporterError.noFiles }
            let files = try storeFiles(Array(regular), id: id)
            let folder = SharedContainer.filesDirectory.appending(path: id, directoryHint: .isDirectory)
            let names = files.map(\.name)
            var payload = ClipPayload(kind: ClipKind.file.rawValue, text: names.joined(separator: "\n"),
                                      preview: names.count == 1 ? names[0] : "\(names.count) files: " + names.joined(separator: ", "),
                                      createdAt: ms, lastCopiedAt: ms,
                                      contentHash: ContentHasher.hash(fileURLs: files.map { folder.appending(path: $0.name) }))
            payload.byteCount = files.reduce(0) { $0 + $1.size }
            clip = MobileClip(id: id, spaceId: spaceId, payload: payload, updatedAt: ms, localFiles: files)
        }
        clip.payload.sourceName = sourceName
        clip.payload.stampCopied(on: .thisPhone)
        apply(options, to: &clip.payload, now: now)
        clip.needsPush = true
        return clip
    }

    /// One shared or pasted thing as a clip for each placement: made once, then copied for the
    /// other spaces. Off the main actor: encoding a photo takes seconds, and the sheet has to show
    /// that it's working.
    @concurrent
    static func makeClips(_ content: IncomingContent, placements: [ClipPlacement], now: Date) async throws -> [MobileClip] {
        guard let first = placements.first else { return [] }
        let original = try makeClip(content, spaceId: first.spaceId, options: first.options, now: now)
        let sources = ClipSources.local(of: original)
        return [original] + (try placements.dropFirst().map {
            try copy(original, toSpace: $0.spaceId, options: $0.options, sources: sources, now: now)
        })
    }

    /// Copies files into `Files/<id>/`, under their names (a repeated name gets a "1 " in front).
    private static func storeFiles(_ urls: [URL], id: String) throws -> [LocalFile] {
        let folder = SharedContainer.filesDirectory.appending(path: id, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var files: [LocalFile] = []
        var used = Set<String>()
        for url in urls.prefix(SyncConfig.maxFilesPerItem) {
            var name = url.lastPathComponent
            while !used.insert(name.lowercased()).inserted { name = "1 " + name }
            let destination = folder.appending(path: name)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.copyItem(at: url, to: destination)
            let size = (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            files.append(LocalFile(name: name, path: "\(id)/\(name)", size: size))
        }
        return files
    }

    /// A copy of a clip for another space (Send to, Save into a group), like the Mac's share copy:
    /// a new id and the same content, filed by `options`. Blobs are sealed per space, so the copy
    /// gets its own image, thumbnail and files to upload again.
    static func copy(_ clip: MobileClip, toSpace spaceId: String, options: SaveOptions, sources: ClipSources,
                     now: Date = .now, id: String = SyncCrypto.newID()) throws -> MobileClip {
        let ms = now.syncMillis
        var payload = clip.payload
        payload.imageBlob = nil
        payload.thumbBlob = nil
        payload.fileBlobs = nil
        payload.isPinned = false
        payload.pinnedAt = nil
        payload.label = nil
        payload.folder = nil
        payload.rev = nil
        payload.toDevice = nil
        payload.fromDevice = nil
        payload.copyCount = 1
        payload.createdAt = ms
        payload.lastCopiedAt = ms
        payload.stampCopied(on: .thisPhone)
        var copy = MobileClip(id: id, spaceId: spaceId, payload: payload, updatedAt: ms)
        switch clip.kind {
        case .image:
            guard let image = sources.image, let thumb = sources.thumb else { throw ClipImporterError.unreadableImage }
            let full = "local-\(id).png", small = "local-\(id)-thumb.png"
            for (from, name) in [(image, full), (thumb, small)] {
                let to = SharedContainer.blobsDirectory.appending(path: name)
                try? FileManager.default.removeItem(at: to)
                try FileManager.default.copyItem(at: from, to: to)
            }
            copy.localImage = full
            copy.localThumb = small
        case .file where !sources.files.isEmpty:
            copy.localFiles = try storeFiles(sources.files, id: id)
        default:
            break
        }
        apply(options, to: &copy.payload, now: now)
        copy.needsPush = true
        return copy
    }

    /// How many pixels an image may have while it's made into a clip.
    struct ImageLimits: Equatable {
        /// The most it's decoded at; larger ones are decoded at a half, a quarter… of their size.
        var decoded: Int
        /// The most a photo keeps; larger ones are scaled down.
        var kept: Int

        static let app = ImageLimits(decoded: .max, kept: 3072 * 2304)
        /// Extensions are killed at about 120 MB, without a word to the user, and scaling a JPEG
        /// down doesn't help once it's decoded whole: that alone takes 126 MB for a 12 MP photo,
        /// and 41 MB decoded at half size.
        static let appExtension = ImageLimits(decoded: 3072 * 2304, kept: 2448 * 1836)

        /// For the process this runs in.
        static let current = Bundle.main.bundleURL.pathExtension == "appex" ? appExtension : app

        /// What an image of this size is divided by when decoding (1, 2, 4 or 8, as ImageIO can).
        func subsampling(width: Int, height: Int) -> Int {
            [1, 2, 4].first { (width / $0) * (height / $0) <= decoded } ?? 8
        }

        /// The long side an image of this size is kept at.
        func keptLongSide(width: Int, height: Int) -> Int {
            let factor = subsampling(width: width, height: height)
            let long = max(width, height) / factor
            let area = Double(width / factor) * Double(height / factor)
            guard area > Double(kept) else { return long }
            return Int((Double(long) * (Double(kept) / area).squareRoot()).rounded())
        }

        /// A PNG small enough stays as it is.
        func keepsPNG(width: Int, height: Int) -> Bool { width * height <= min(decoded, ImageLimits.app.kept) }
    }

    /// A PNG small enough stays as it is (so it merges with the same one copied on the Mac).
    /// Anything else (camera photos) is decoded once, upright and at the size kept.
    static func processImage(_ data: Data, limits: ImageLimits = .current) -> ImageProcessor.Output? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        if limits.keepsPNG(width: width, height: height), CGImageSourceGetType(source) as String? == UTType.png.identifier {
            return ImageProcessor.process(data)
        }
        // The thumbnail first, so its decoding is over before the large bitmap is there.
        guard let thumbnail = autoreleasepool(invoking: {
                  ImageProcessor.scaled(source, maxPixels: ImageProcessor.thumbnailPixels).flatMap(ImageProcessor.encodePNG)
              }),
              let image = autoreleasepool(invoking: {
                  ImageProcessor.scaled(source, maxPixels: limits.keptLongSide(width: width, height: height),
                                        subsampling: limits.subsampling(width: width, height: height))
              }),
              let png = autoreleasepool(invoking: { ImageProcessor.encodePNG(image) })
        else { return nil }
        return ImageProcessor.Output(png: png, thumbnail: thumbnail, width: image.width, height: image.height,
                                     pixelHash: ContentHasher.pixelHash(of: image))
    }

    static func apply(_ options: SaveOptions, to payload: inout ClipPayload, now: Date) {
        guard options.save else { return }
        payload.isPinned = true
        payload.pinnedAt = now.syncMillis
        let label = options.label?.trimmingCharacters(in: .whitespacesAndNewlines)
        payload.label = label?.isEmpty == false ? label : nil
        payload.folder = options.folderId
    }
}

/// What a clip's copy is made from: its image, thumbnail and files, local or downloaded.
nonisolated struct ClipSources: Sendable {
    var image: URL?
    var thumb: URL?
    var files: [URL] = []

    /// A clip made on this device that isn't uploaded yet.
    static func local(of clip: MobileClip) -> ClipSources {
        ClipSources(image: clip.localImage.map { SharedContainer.blobsDirectory.appending(path: $0) },
                    thumb: clip.localThumb.map { SharedContainer.blobsDirectory.appending(path: $0) },
                    files: (clip.localFiles ?? []).map { SharedContainer.filesDirectory.appending(path: $0.path) })
    }
}

// MARK: - Local changes

extension MobileStore {
    /// Adds a clip, merging it into an item of the same space with the same content (PROTOCOL.md →
    /// Duplicates): that one moves to the top instead.
    @discardableResult
    func add(_ clip: MobileClip, options: SaveOptions = SaveOptions(), now: Date = .now) -> MobileClip {
        update { state in
            if let index = state.clips.firstIndex(where: { $0.spaceId == clip.spaceId && $0.payload.contentHash == clip.payload.contentHash
                                                           && !clip.payload.contentHash.isEmpty }) {
                var existing = state.clips[index]
                existing.payload.lastCopiedAt = now.syncMillis
                existing.payload.copyCount += 1
                existing.payload.stampCopied(on: .thisPhone)
                ClipImporter.apply(options, to: &existing.payload, now: now)
                existing.updatedAt = max(now.syncMillis, existing.updatedAt + 1)
                existing.needsPush = true
                existing.trimmed = false
                existing.pushError = nil
                state.clips[index] = existing
                MobileStore.deleteFiles(of: clip)
                return existing
            }
            state.upsert(clip)
            state.trimHistory()
            return clip
        }
    }

    /// One shared or pasted thing into each placement (Destinations.placements). Every clip is made
    /// before anything is stored (adding may merge the original away).
    @discardableResult
    func add(_ content: IncomingContent, placements: [ClipPlacement], now: Date = .now) async throws -> [MobileClip] {
        let clips = try await ClipImporter.makeClips(content, placements: placements, now: now)
        return zip(clips, placements).map { add($0, options: $1.options, now: now) }
    }

    /// Copies of a clip that couldn't be sent (refused for good), taken out of the store; the
    /// caller says so. Each is named by where it was going.
    func takeSendFailures(personalSpaceId: String) -> [String] {
        update { state in
            let failed = state.clips.filter { $0.spaceId != personalSpaceId && $0.pushError != nil && !$0.needsPush }
            for clip in failed { state.remove(clip.id) }
            return failed.map { clip in
                "Couldn't send to \(state.space(clip.spaceId)?.name ?? "a contact or group"): \(clip.pushError ?? "")"
            }
        }
    }

    /// Changes a clip and marks it for the next push.
    func change(_ id: String, now: Date = .now, _ edit: (inout ClipPayload) -> Void) {
        update { state in
            guard let index = state.clips.firstIndex(where: { $0.id == id }) else { return }
            var clip = state.clips[index]
            edit(&clip.payload)
            guard clip.payload != state.clips[index].payload else { return }
            clip.updatedAt = max(now.syncMillis, clip.updatedAt + 1)
            clip.needsPush = true
            clip.trimmed = false
            clip.pushError = nil
            state.clips[index] = clip
        }
    }

    /// Save to (or remove from) Saved. Removing clears the folder (PROTOCOL.md → Folders).
    func setSaved(_ id: String, _ saved: Bool, label: String? = nil, folderId: String? = nil, now: Date = .now) {
        change(id, now: now) { payload in
            if saved {
                ClipImporter.apply(SaveOptions(save: true, label: label ?? payload.label, folderId: folderId ?? payload.folder),
                                   to: &payload, now: now)
            } else {
                payload.isPinned = false
                payload.pinnedAt = nil
                payload.folder = nil
            }
        }
    }

    /// Copying from Clipboard2 counts as using it again: it moves to the top everywhere.
    func markCopied(_ id: String, now: Date = .now) {
        change(id, now: now) { payload in
            payload.lastCopiedAt = now.syncMillis
            payload.copyCount += 1
            payload.stampCopied(on: .thisPhone)
        }
    }

    func delete(_ id: String, now: Date = .now) {
        update { state in
            guard let clip = state.clip(id) else { return }
            // Never synced (or trimmed by the server already): nothing to delete there.
            if clip.fingerprint != nil {
                state.deletes.append(PendingDelete(id: id, spaceId: clip.spaceId, at: max(now.syncMillis, clip.updatedAt + 1)))
            }
            state.remove(id)
        }
    }
}
