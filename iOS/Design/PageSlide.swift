import SwiftUI

/// How the first pages change places: the new one comes in from the side its name is on and pushes
/// the last one out on the other. The names stay where they are, and the mark glides.
///
/// The tab view shows one page at a time, so the last one is a picture of the screen.
@MainActor @Observable
final class PageSlide {
    fileprivate var picture: UIView?
    /// 1 onwards, -1 back.
    fileprivate var way: CGFloat = 1
    /// How far the new page still has to go: 1 is a whole screen.
    fileprivate var rest: CGFloat = 0

    /// Right before another page opens.
    func start(onwards: Bool) {
        guard !UIAccessibility.isReduceMotionEnabled, let picture = Self.screen() else { return }
        self.picture = picture
        way = onwards ? 1 : -1
        rest = 1
        Task {
            // The new page is laid out first, beside the screen.
            try? await Task.sleep(for: .milliseconds(20))
            guard self.picture === picture else { return }
            // A curve with an end, so the picture goes the moment the pages stand still.
            withAnimation(.timingCurve(0.25, 0.9, 0.3, 1, duration: 0.42), completionCriteria: .removed) { rest = 0 } completion: {
                if self.picture === picture { self.picture = nil }
            }
        }
    }

    /// What the screen shows now. Nil when it isn't in front, or a sheet covers it.
    private static func screen() -> UIView? {
        let scene = UIApplication.shared.connectedScenes.first { $0.activationState == .foregroundActive } as? UIWindowScene
        guard let window = scene?.keyWindow, window.rootViewController?.presentedViewController == nil else { return nil }
        return window.snapshotView(afterScreenUpdates: false)
    }
}

extension View {
    /// Lets the pages of a tab view change places. `names` stands over them meanwhile, where each page has its own.
    func sliding(_ slide: PageSlide, @ViewBuilder names: () -> some View) -> some View {
        modifier(Sliding(slide: slide, names: names()))
    }
}

private struct Sliding<Names: View>: ViewModifier {
    let slide: PageSlide
    let names: Names
    @State private var width: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .offset(x: slide.way * slide.rest * width)
            .overlay {
                if let picture = slide.picture {
                    Picture(view: picture).id(ObjectIdentifier(picture))
                        .offset(x: slide.way * (slide.rest - 1) * width)
                        .ignoresSafeArea()
                        .accessibilityHidden(true)
                }
            }
            // Always there, so that its mark glides too; it only shows while the pages move.
            .overlay(alignment: .bottom) {
                names.opacity(slide.picture == nil ? 0 : 1).allowsHitTesting(false).accessibilityHidden(true)
            }
            .background { Theme.page.ignoresSafeArea() }
            .onGeometryChange(for: CGFloat.self) { $0.size.width + $0.safeAreaInsets.leading + $0.safeAreaInsets.trailing } action: { width = $0 }
    }
}

private struct Picture: UIViewRepresentable {
    let view: UIView

    func makeUIView(context: Context) -> UIView { view }
    func updateUIView(_ view: UIView, context: Context) {}
}
