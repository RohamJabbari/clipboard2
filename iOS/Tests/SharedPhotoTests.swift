import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Clipboard2iOS

// Photos from the share sheet: scaled to what the share extension's memory allows, upright, with
// the same pixel hash as on the Mac.

@MainActor
struct SharedPhotoTests {
    /// A picture with a different colour in every corner, half see-through at the bottom.
    func picture(width: Int, height: Int) throws -> CGImage {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                             space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let w = CGFloat(width) / 2, h = CGFloat(height) / 2
        for (x, y, color) in [(0, 0, CGColor(red: 1, green: 0, blue: 0, alpha: 0.5)), (w, 0, CGColor(red: 0, green: 1, blue: 0, alpha: 0.5)),
                              (0, h, CGColor(red: 0, green: 0, blue: 1, alpha: 1)), (w, h, CGColor(red: 1, green: 1, blue: 0, alpha: 1))] {
            context.setFillColor(color)
            context.fill(CGRect(x: x, y: y, width: w, height: h))
        }
        return try #require(context.makeImage())
    }

    func jpeg(_ image: CGImage, orientation: Int) throws -> Data {
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// The hash as it was made before, from one bitmap of the whole image.
    func wholeHash(_ image: CGImage) throws -> String {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                             bytesPerRow: image.width * 4, space: space,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let digest = SHA256.hash(data: UnsafeRawBufferPointer(start: try #require(context.data), count: image.width * image.height * 4))
        return "image:px:\(image.width)x\(image.height):" + digest.map { String(format: "%02x", $0) }.joined()
    }

    @Test func theHashInBandsIsTheHashOfTheWholeImage() throws {
        let image = try picture(width: 300, height: 700)
        let whole = try wholeHash(image)
        for bandHeight in [1, 256, 700, 1000] {
            #expect(ContentHasher.pixelHash(of: image, bandHeight: bandHeight) == whole)
        }
    }

    /// The limits a photo is made into a clip with, and the size a 12 MP one ends up at.
    @Test(arguments: [(ClipImporter.ImageLimits.app, 3072, 2304), (.appExtension, 2016, 1512)])
    func aCameraPhotoIsScaledDownAndTurnedUpright(limits: ClipImporter.ImageLimits, long: Int, short: Int) throws {
        // As the iPhone stores a photo taken upright: lying on its side, orientation 6.
        let photo = try jpeg(try picture(width: 4032, height: 3024), orientation: 6)
        let output = try #require(ClipImporter.processImage(photo, limits: limits))
        #expect(output.height == long && output.width == short)
        let source = try #require(CGImageSourceCreateWithData(output.png as CFData, nil))
        let kept = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(kept.height == long && kept.width == short)
    }

    @Test(arguments: [ClipImporter.ImageLimits.app, .appExtension])
    func aScreenshotKeepsItsBytes(limits: ClipImporter.ImageLimits) throws {
        for height in [2796, 5000] {
            let png = try #require(ImageProcessor.encodePNG(try picture(width: 1290, height: height)))
            #expect(try #require(ClipImporter.processImage(png, limits: limits)).png == png)
        }
    }

    @Test func theAppKeepsPhotosLarger() {
        let app = ClipImporter.ImageLimits.app
        #expect(ClipImporter.ImageLimits.current == app)
        #expect(app.keptLongSide(width: 1290, height: 5000) == 5000)
        #expect(app.keptLongSide(width: 3072, height: 2304) == 3072)
        #expect(app.keptLongSide(width: 4032, height: 3024) == 3072)
        #expect(app.keptLongSide(width: 8064, height: 6048) == 3072)
        #expect(app.subsampling(width: 8064, height: 6048) == 1)
    }

    @Test func extensionsDecodeLargePhotosSmaller() {
        let share = ClipImporter.ImageLimits.appExtension
        #expect(share.subsampling(width: 3000, height: 2250) == 1)
        #expect(share.keptLongSide(width: 3000, height: 2250) == 2448)
        #expect(share.keptLongSide(width: 2000, height: 1500) == 2000)
        #expect(share.subsampling(width: 4032, height: 3024) == 2)
        #expect(share.keptLongSide(width: 4032, height: 3024) == 2016)
        #expect(share.subsampling(width: 5712, height: 4284) == 2)
        #expect(share.keptLongSide(width: 5712, height: 4284) == 2448)
        #expect(share.subsampling(width: 8064, height: 6048) == 4)
        #expect(share.keptLongSide(width: 8064, height: 6048) == 2016)
    }

    @Test func aPhotoIsStoredForEveryPlacement() async throws {
        let store = MobileStore(url: FileManager.default.temporaryDirectory.appending(path: "store-\(UUID().uuidString).json"))
        let photo = try jpeg(try picture(width: 400, height: 300), orientation: 1)
        let clips = try await store.add(.image(photo), placements: [ClipPlacement(spaceId: "me", options: SaveOptions()),
                                                                    ClipPlacement(spaceId: "friend", options: SaveOptions())])
        defer { clips.forEach(MobileStore.deleteFiles) }
        #expect(clips.map(\.spaceId) == ["me", "friend"])
        #expect(clips.allSatisfy { $0.thumbnailFile != nil && $0.needsPush })
        #expect(clips[0].localImage != clips[1].localImage)
    }
}
