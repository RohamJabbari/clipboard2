import UIKit

/// Decoded thumbnails by file path, so scrolling never decodes the same picture twice (the Mac's
/// `ThumbnailCache`). NSCache lets the system take them back under memory pressure.
enum ThumbnailCache {
    private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 120
        return cache
    }()

    static func image(at url: URL?) -> UIImage? {
        guard let url else { return nil }
        let key = url.path as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let image = UIImage(contentsOfFile: url.path)?.preparingForDisplay() else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }
}
