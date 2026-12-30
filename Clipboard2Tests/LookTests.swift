import SwiftUI
import Testing
@testable import Clipboard2

@MainActor
struct LookTests {
    /// A window sized by its content crashed the app when the height had a fraction.
    @Test func windowContentHasWholePoints() {
        let view = Color.clear.frame(width: 460.5, height: 200.3)
        let size = NSHostingController(rootView: view.wholePoints()).sizeThatFits(in: CGSize(width: 2000, height: 2000))
        #expect(size == CGSize(width: 461, height: 201))
    }
}
