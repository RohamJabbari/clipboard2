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
    var symbol: String
    var isDestructive = false
    var isEnabled = true
    var perform: () -> Void

    var id: String { title }
}

/// The bar at the bottom while selecting: the actions for everything selected, in place of the
/// search field.
struct SelectionBar: View {
    let actions: [SelectionAction]

    var body: some View {
        HStack(spacing: 0) {
            ForEach(actions) { action in
                Button(role: action.isDestructive ? .destructive : nil, action: action.perform) {
                    VStack(spacing: 3) {
                        Image(systemName: action.symbol).font(.title3)
                        Text(action.title).font(.caption2.weight(.medium))
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(action.isDestructive ? AnyShapeStyle(Theme.Tint.danger) : AnyShapeStyle(Theme.accent))
                .disabled(!action.isEnabled)
                .opacity(action.isEnabled ? 1 : 0.4)
            }
        }
        .padding(.horizontal, Theme.Space.l)
        .padding(.vertical, Theme.Space.s)
        .background(.bar)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

/// The circle in front of a row while selecting.
struct SelectionMark: View {
    let isSelected: Bool

    var body: some View {
        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
            .font(.title3)
            .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
            .contentTransition(.symbolEffect(.replace))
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
            HStack(spacing: Theme.Space.s) {
                SelectionMark(isSelected: selection.contains(id))
                content.allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .onTapGesture { withMotion { selection.toggle(id) } }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(selection.contains(id) ? [.isButton, .isSelected] : .isButton)
            .accessibilityHint("Selects it")
        } else {
            content
        }
    }
}
