import SwiftUI

// Clipboard2's one ornament: a wire that runs across the screen and bends into a paperclip on its
// way. It shows how far something is (the first sync, pulling to sync), closes over what's locked
// and lies grey over an empty list. The mark over the open tab is its bend.

struct Wire: View {
    var share: Double = 1
    /// The part still to come shows faintly.
    var showsRest = true
    var color: Color = Theme.mark

    var body: some View {
        ZStack {
            if showsRest {
                WireShape().stroke(Theme.faint.opacity(0.6), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            }
            WireShape(share: share).stroke(color, style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
        }
        .frame(height: 40)
        .accessibilityHidden(true)
    }
}

/// The wire drawing itself once as the page opens.
struct WireDrawn: View {
    var color: Color = Theme.mark
    @State private var share = 0.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Wire(share: reduceMotion ? 1 : share, showsRest: false, color: color)
            .onAppear { withAnimation(.easeInOut(duration: 0.9)) { share = 1 } }
    }
}

// MARK: - Pull to sync

extension View {
    /// Pulling the list down draws the wire; once it's whole, letting go runs `action`, and the wire
    /// keeps running until that's done. Before iOS 18: the system's own way.
    @ViewBuilder func pullToSync(_ action: @escaping () async -> Void) -> some View {
        if #available(iOS 18, *) {
            modifier(PullToSync(action: action))
        } else {
            refreshable { await action() }
        }
    }
}

@available(iOS 18, *)
private struct PullToSync: ViewModifier {
    let action: () async -> Void
    /// How far to pull, in points.
    private static let distance: CGFloat = 96
    @State private var pull: CGFloat = 0
    @State private var working = false
    @State private var turn = 0.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        // While it syncs, the wire has a strip of its own above the list. (An inset of the list
        // would leave its first heading under the wire.)
        VStack(spacing: 0) {
            Color.clear.frame(height: working ? 46 : 0)
            content
                .onScrollGeometryChange(for: CGFloat.self) { max(0, -($0.contentOffset.y + $0.contentInsets.top)) } action: { _, new in pull = new }
                .onScrollPhaseChange { old, new in
                    if old == .interacting, new != .interacting, pull >= Self.distance, !working { run() }
                }
        }
        .background(Theme.page)
        .overlay(alignment: .top) {
            let share = working ? 1 : min(1, pull / Self.distance)
            Wire(share: working && !reduceMotion ? turn : share, showsRest: working)
                .frame(height: 30)
                .opacity(working ? 1 : Double(min(1, pull / 24)))
                .padding(.top, 8)
                .allowsHitTesting(false)
        }
        .motion(Motion.morph, value: working)
        .sensoryFeedback(.impact(weight: .medium), trigger: pull >= Self.distance) { _, whole in whole && !working }
        .accessibilityAction(named: "Sync now") { run() }
    }

    private func run() {
        working = true
        turn = 0
        Task {
            // An update of its own, or the strip would open and close with the wire.
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { turn = 1 }
            // Long enough to see that something happened.
            async let pause: Void? = try? Task.sleep(for: .milliseconds(700))
            await action()
            _ = await pause
            working = false
        }
    }
}
