import ImageIO
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

// The full-screen viewers behind a preview: a picture you can pinch, pan and double-tap, a PDF
// with its pages, and QuickLook for everything else.

/// One file, in the viewer that suits its type.
struct FileViewer: View {
    let url: URL

    var body: some View {
        let type = UTType(filenameExtension: url.pathExtension)
        if type?.conforms(to: .pdf) == true {
            PDFReader(url: url)
        } else if type?.conforms(to: .image) == true, type?.conforms(to: .svg) != true {
            ImageViewer(url: url)
        } else {
            QuickLookView(urls: [url])
        }
    }
}

/// A picture, decoded off the main thread at no more than the screen can show when zoomed in.
private struct ImageViewer: View {
    let url: URL
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                ZoomableImage(image: image, label: url.lastPathComponent)
            } else if failed {
                QuickLookView(urls: [url])
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: url) {
            image = await Task.detached(priority: .userInitiated) { [url] in Self.decode(url) }.value
            failed = image == nil
        }
    }

    /// Downsampled to 4096 px on the long side: sharp at 3× zoom, without a 100 MB bitmap.
    nonisolated private static func decode(_ url: URL) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 4096,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cgImage).preparingForDisplay()
    }
}

/// Pinch to zoom, pan when zoomed, double-tap to zoom in where you tapped (and back out).
/// Fits the screen at rest; a swipe at the edge still turns to the next item.
struct ZoomableImage: UIViewRepresentable {
    let image: UIImage
    var label = ""

    func makeUIView(context: Context) -> ZoomingScrollView {
        ZoomingScrollView(image: image, label: label)
    }

    func updateUIView(_ view: ZoomingScrollView, context: Context) {
        view.show(image)
    }
}

final class ZoomingScrollView: UIScrollView, UIScrollViewDelegate {
    private let imageView = UIImageView()
    private var fittedSize = CGSize.zero

    init(image: UIImage, label: String) {
        super.init(frame: .zero)
        delegate = self
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        decelerationRate = .fast
        bouncesZoom = true
        imageView.isAccessibilityElement = true
        imageView.accessibilityTraits = .image
        imageView.accessibilityLabel = label.isEmpty ? "Image" : label
        addSubview(imageView)
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)
        show(image)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(_ image: UIImage) {
        guard imageView.image !== image else { return }
        imageView.image = image
        fittedSize = .zero
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // A new picture or a new size (rotation): fit again.
        if bounds.size != fittedSize, bounds.width > 0, bounds.height > 0 { fit() }
        centre()
    }

    private func fit() {
        guard let size = imageView.image?.size, size.width > 0, size.height > 0 else { return }
        fittedSize = bounds.size
        zoomScale = 1
        imageView.frame = CGRect(origin: .zero, size: size)
        contentSize = size
        let fit = min(bounds.width / size.width, bounds.height / size.height)
        minimumZoomScale = fit
        maximumZoomScale = max(fit * 6, 3)
        zoomScale = fit
    }

    /// Smaller than the screen: in the middle, not stuck in the top left corner.
    private func centre() {
        let x = max(0, (bounds.width - contentSize.width) / 2)
        let y = max(0, (bounds.height - contentSize.height) / 2)
        contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }

    @objc private func doubleTapped(_ gesture: UITapGestureRecognizer) {
        if zoomScale > minimumZoomScale * 1.01 {
            setZoomScale(minimumZoomScale, animated: true)
            return
        }
        // Fill the screen (a tall screenshot fills its width), at least 2.5× the fitted size.
        guard let size = imageView.image?.size else { return }
        let fill = max(bounds.width / size.width, bounds.height / size.height)
        let scale = min(maximumZoomScale, max(fill, minimumZoomScale * 2.5))
        let point = gesture.location(in: imageView)
        let width = bounds.width / scale, height = bounds.height / scale
        zoom(to: CGRect(x: point.x - width / 2, y: point.y - height / 2, width: width, height: height), animated: true)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) { centre() }
}

/// A PDF: scroll through every page, pinch to zoom, the page strip to jump, "Page 3 of 12".
struct PDFReader: View {
    let url: URL
    @State private var page = 1
    @State private var pages = 0

    var body: some View {
        PDFKitView(url: url, page: $page, pages: $pages)
            .overlay(alignment: .topTrailing) {
                if pages > 1 {
                    Text("Page \(page) of \(pages)")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(Theme.Space.m)
                        .accessibilityAddTraits(.updatesFrequently)
                        .transition(.opacity)
                }
            }
    }
}

private struct PDFKitView: UIViewRepresentable {
    let url: URL
    @Binding var page: Int
    @Binding var pages: Int

    func makeCoordinator() -> Coordinator { Coordinator(page: $page) }

    func makeUIView(context: Context) -> PDFContainer {
        let container = PDFContainer()
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.pageChanged),
                                               name: .PDFViewPageChanged, object: container.pdfView)
        load(into: container)
        return container
    }

    func updateUIView(_ container: PDFContainer, context: Context) {
        if container.pdfView.document?.documentURL != url { load(into: container) }
    }

    private func load(into container: PDFContainer) {
        let document = PDFDocument(url: url)
        container.pdfView.document = document
        container.showsStrip = (document?.pageCount ?? 0) > 1
        let count = document?.pageCount ?? 0
        DispatchQueue.main.async {
            pages = count
            page = 1
        }
    }

    final class Coordinator: NSObject {
        let page: Binding<Int>
        init(page: Binding<Int>) { self.page = page }

        @objc func pageChanged(_ note: Notification) {
            guard let view = note.object as? PDFView, let current = view.currentPage,
                  let index = view.document?.index(for: current) else { return }
            page.wrappedValue = index + 1
        }
    }
}

/// The PDF and, under it, a strip of its pages to tap through.
final class PDFContainer: UIView {
    let pdfView = PDFView()
    private let strip = PDFThumbnailView()
    private var stripHeight: NSLayoutConstraint!

    var showsStrip = false {
        didSet {
            strip.isHidden = !showsStrip
            stripHeight.constant = showsStrip ? 64 : 0
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        pdfView.autoScales = true
        pdfView.displayMode = .singlePageContinuous
        pdfView.displayDirection = .vertical
        pdfView.pageShadowsEnabled = true
        pdfView.backgroundColor = .secondarySystemBackground
        strip.pdfView = pdfView
        strip.layoutMode = .horizontal
        strip.thumbnailSize = CGSize(width: 36, height: 48)
        strip.backgroundColor = .systemBackground
        strip.contentInset = UIEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        for view in [pdfView, strip] as [UIView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        stripHeight = strip.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            pdfView.topAnchor.constraint(equalTo: topAnchor),
            pdfView.leadingAnchor.constraint(equalTo: leadingAnchor),
            pdfView.trailingAnchor.constraint(equalTo: trailingAnchor),
            strip.topAnchor.constraint(equalTo: pdfView.bottomAnchor),
            strip.leadingAnchor.constraint(equalTo: leadingAnchor),
            strip.trailingAnchor.constraint(equalTo: trailingAnchor),
            strip.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor),
            stripHeight,
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}
