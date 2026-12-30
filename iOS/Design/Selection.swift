import Observation
import SwiftUI

/// Selecting several rows of a tab (Select in its header, or Select in a row's menu): which are
/// chosen, and which can be. Each tab has its own, in the environment for its rows.
@Observable
final class SelectionModel {
    private(set) var isActive = false
    private(set) var ids: Set<String> = []
    /// What the tab shows that can be selected, in order (Select all).
    var available: [String] = [] {
        didSet { if isActive { ids.formIntersection(available) } }
    }

    var count: Int { ids.count }
    var allSelected: Bool { !available.isEmpty && ids.count == available.count }

    func start(with id: String? = nil) {
        isActive = true
        ids = id.map { [$0] } ?? []
    }

    func end() {
        isActive = false
        ids = []
    }

    func toggle(_ id: String) {
        if ids.remove(id) == nil { ids.insert(id) }
    }

    func toggleAll() {
        ids = allSelected ? [] : Set(available)
    }

    func contains(_ id: String) -> Bool { ids.contains(id) }

    /// "3 selected", or "Select items" before any.
    var title: String { ids.isEmpty ? "Select items" : "\(ids.count) selected" }
}

/// One button of the selection bar.
struct SelectionAction: Identifiable {
    var title: String
    var isDestructive = false
    var isEnabled = true
    var perform: () -> Void

    var id: String { title }
}

/// The words at the bottom while selecting: the actions for everything selected, in place of the
/// search field and the names of the tabs.
struct SelectionBar: View {
    let actions: [SelectionAction]

    var body: some View {
        HStack(spacing: 0) {
            ForEach(actions) { action in
                Button(role: action.isDestructive ? .destructive : nil, action: action.perform) {
                    Text(action.title).frame(maxWidth: .infinity)
                }
                .buttonStyle(.word)
                .disabled(!action.isEnabled)
            }
        }
        .padding(.horizontal, Theme.Space.m)
        .padding(.vertical, Theme.Space.s)
        .frame(maxWidth: 760)
        .frame(maxWidth: .infinity)
        .background(Theme.page)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

/// The mark in front of a row while selecting: a line that fills.
struct SelectionMark: View {
    let isSelected: Bool

    var body: some View {
        ZStack {
            Rectangle().strokeBorder(Theme.faint, lineWidth: 1.5).opacity(isSelected ? 0 : 1)
            Rectangle().fill(Theme.mark).scaleEffect(isSelected ? 1 : 0.2).opacity(isSelected ? 1 : 0)
            Path { $0.addLines([CGPoint(x: 5, y: 11), CGPoint(x: 9, y: 15), CGPoint(x: 17, y: 6)]) }
                .trim(from: 0, to: isSelected ? 1 : 0)
                .stroke(Theme.page, style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
        }
        .frame(width: 22, height: 22)
        .motion(Motion.morph, value: isSelected)
        .accessibilityHidden(true)
    }
}

extension View {
    /// A row that can be selected: while selecting, its mark shows in front and a tap toggles it
    /// (instead of `action`); its swipes stay off.
    func selectable(_ id: String, in selection: SelectionModel?) -> some View {
        modifier(SelectableRow(id: id, selection: selection))
    }
}

private struct SelectableRow: ViewModifier {
    let id: String
    let selection: SelectionModel?

    func body(content: Content) -> some View {
        if let selection, selection.isActive {
            HStack(spacing: Theme.Space.l) {
                SelectionMark(isSelected: selection.contains(id))
                content.allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .onTapGesture { withMotion { selection.toggle(id) } }
            .sensoryFeedback(.selection, trigger: selection.contains(id))
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(selection.contains(id) ? [.isButton, .isSelected] : .isButton)
            .accessibilityHint("Selects it")
        } else {
            content
        }
    }
}
