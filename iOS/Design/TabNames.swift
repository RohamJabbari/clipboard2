import SwiftUI

/// The first pages and which one is open. In the environment, so each first page puts the names at
/// its bottom (`TabNames`) and pages further in have the whole screen.
@Observable
final class TabNamesModel {
    struct Item: Equatable {
        var name: String
        /// Something waits there: its count, beside the name.
        var count = 0
    }

    var items: [Item]
    var selected = 0
    /// The names don't climb onto the keyboard.
    var isTyping = false

    init(names: [String]) { items = names.map { Item(name: $0) } }
}

/// The way between the first pages: their names, the wire's bend over the open one. Tap a name, or
/// slide a finger along them: the mark follows, and the page opens on letting go. (Not while sliding:
/// each page has its own names, so changing the page would take them from under the finger.)
struct TabNames: View {
    @Bindable var model: TabNamesModel
    @Namespace private var space
    @State private var width: CGFloat = 1
    /// The name under the finger.
    @State private var under: Int?
    @GestureState private var touching = false

    /// Where the mark is.
    private var marked: Int { under ?? model.selected }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(model.items.enumerated()), id: \.offset) { index, item in
                let on = index == marked
                VStack(spacing: 4) {
                    ZStack {
                        Color.clear.frame(width: 12, height: 9)
                        if on {
                            BendShape().stroke(Theme.mark, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                                .frame(width: 12, height: 9)
                                .matchedGeometryEffect(id: "bend", in: space)
                        }
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(item.name).font(.sign(18, bold: on, relativeTo: .callout))
                        if item.count > 0 {
                            Text("\(item.count)").font(.sign(15, relativeTo: .caption)).foregroundStyle(Theme.mark)
                        }
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                }
                .foregroundStyle(on ? Theme.ink : Theme.soft)
                .frame(maxWidth: .infinity, minHeight: 52)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(item.count > 0 ? "\(item.name), \(item.count) waiting" : item.name)
                .accessibilityAddTraits(index == model.selected ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction { model.selected = index }
                .accessibilityShowsLargeContentViewer { Text(item.name) }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = max($0, 1) }
        .contentShape(.rect)
        .gesture(DragGesture(minimumDistance: 0)
            .updating($touching) { _, touching, _ in touching = true }
            .onChanged { drag in mark(name(at: drag.location)) }
            .onEnded { drag in
                // Let go far above the names: never mind.
                if let index = name(at: drag.location) { model.selected = index }
                under = nil
            })
        // The system took the touch away (a call, the home gesture).
        .onChange(of: touching) { _, touching in if !touching { mark(nil) } }
        .padding(.horizontal, Theme.Space.m)
        .frame(maxWidth: 640)
        .frame(maxWidth: .infinity)
        .background(Theme.page)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .sensoryFeedback(.selection, trigger: marked)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isTabBar)
    }

    private func name(at point: CGPoint) -> Int? {
        guard point.y > -60 else { return nil }
        return min(max(Int(point.x / width * CGFloat(model.items.count)), 0), model.items.count - 1)
    }

    private func mark(_ index: Int?) {
        guard index != under else { return }
        withMotion(Motion.morph) { under = index }
    }
}

extension View {
    /// A first page without a search field: only the names under it.
    func tabNames() -> some View { modifier(TabNamesInset()) }
}

private struct TabNamesInset: ViewModifier {
    @Environment(TabNamesModel.self) private var tabs: TabNamesModel?

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            if let tabs, !tabs.isTyping { TabNames(model: tabs) }
        }
    }
}
