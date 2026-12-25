import Foundation
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

// Shared by the Mac and iOS apps: content hashes (duplicates merge across devices only when
// every client hashes the same way), PNG and thumbnail encoding, and previews.

nonisolated enum ContentHasher {
    /// Text and rich text share a namespace so the same words copied with and without
    /// formatting dedupe into one item.
    /// Leading/trailing whitespace is ignored, so "hello" and "hello\n" are one item.
    static func hash(text: String) -> String {
        "text:" + sha256(Data(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8))
    }
    static func hash(fileURLs: [URL]) -> String {
        "file:" + sha256(Data(fileURLs.map(\.path).joined(separator: "\n").utf8))
    }
    static func hash(imageData: Data) -> String { "image:" + sha256(imageData) }

    /// Hashes decoded pixels rather than file bytes: apps re-encode the same picture with
    /// different metadata/compression each time it's copied, which defeats a byte hash.
    /// Drawn and hashed `bandHeight` rows at a time: a second full bitmap of a photo (about 50 MB)
    /// is too much for the iPhone's share extension. The hash is the same for any band height.
    static func pixelHash(of image: CGImage, bandHeight: Int = 256) -> String? {
        let width = image.width, height = image.height
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var hasher = SHA256()
        for top in stride(from: 0, to: height, by: bandHeight) {
            let drawn = autoreleasepool {
                let bounds = CGRect(x: 0, y: 0, width: width, height: min(bandHeight, height - top))
                guard let band = image.cropping(to: bounds.offsetBy(dx: 0, dy: CGFloat(top))),
                      let context = CGContext(data: nil, width: width, height: Int(bounds.height), bitsPerComponent: 8,
                                              bytesPerRow: width * 4, space: space,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                      let pixels = context.data
                else { return false }
                context.draw(band, in: bounds)
                hasher.update(bufferPointer: UnsafeRawBufferPointer(start: pixels, count: width * Int(bounds.height) * 4))
                return true
            }
            guard drawn else { return nil }
        }
        return "image:px:\(width)x\(height):" + hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func pixelHash(fileURL: URL) -> String? {
        autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
            else { return nil }
            return pixelHash(of: image)
        }
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

nonisolated enum ImageProcessor {
    struct Output: Sendable {
        var png: Data
        var thumbnail: Data
        var width: Int
        var height: Int
        var pixelHash: String?
    }

    /// Thumbnails are this large on their long side.
    static let thumbnailPixels = 480

    static func process(_ data: Data, thumbnailMaxPixels: Int = thumbnailPixels) -> Output? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }

        let isPNG = (CGImageSourceGetType(source) as String?) == UTType.png.identifier
        guard let png = isPNG ? data : encodePNG(image) else { return nil }

        guard let thumb = scaled(source, maxPixels: thumbnailMaxPixels).flatMap(encodePNG) else { return nil }

        return Output(png: png, thumbnail: thumb, width: image.width, height: image.height,
                      pixelHash: ContentHasher.pixelHash(of: image))
    }

    /// The image at most `maxPixels` on its long side (never enlarged), turned upright. With
    /// `subsampling` it's decoded at that fraction of its size, which takes far less memory.
    static func scaled(_ source: CGImageSource, maxPixels: Int, subsampling: Int = 1) -> CGImage? {
        var options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        if subsampling > 1 { options[kCGImageSourceSubsampleFactor] = subsampling }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    static func encodePNG(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }
}

nonisolated enum TextPreview {
    static func make(_ text: String, limit: Int = 300) -> String {
        var out = ""
        out.reserveCapacity(min(limit, text.count))
        var lastWasSpace = false
        for ch in text.prefix(limit * 4) {
            if ch.isWhitespace {
                if !lastWasSpace && !out.isEmpty { out.append(" ") }
                lastWasSpace = true
            } else {
                out.append(ch)
                lastWasSpace = false
            }
            if out.count >= limit { break }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }
}
