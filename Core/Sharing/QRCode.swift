import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// QR codes drawn on the device (CoreImage), for Wi-Fi join codes, share links and authenticators.
nonisolated enum QRCode {
    /// The code as CoreImage makes it: one pixel per module, with its quiet zone.
    static func modules(for text: String, correction: String = "M") -> CIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = correction
        guard let output = filter.outputImage, output.extent.width > 0 else { return nil }
        return output
    }

    /// A crisp image `size` points square (drawn at 2x, whole pixels per module).
    static func image(for text: String, size: CGFloat = 220) -> CGImage? {
        guard let output = modules(for: text) else { return nil }
        let scale = max(1, (size * 2 / output.extent.width).rounded(.down))
        return render(output.transformed(by: CGAffineTransform(scaleX: scale, y: scale)))
    }

    /// A PNG with one pixel per module: what a share link carries for the page to show scaled up.
    static func modulePNG(for text: String) -> Data? {
        guard let output = modules(for: text), let image = render(output) else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    private static func render(_ image: CIImage) -> CGImage? {
        CIContext(options: [.useSoftwareRenderer: false]).createCGImage(image, from: image.extent)
    }
}
