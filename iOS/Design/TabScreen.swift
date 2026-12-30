import SwiftUI

/// The layout every list tab shares (Copies, Saved, Auth): the tab's name in large letters and its
/// filters as words at the top, the content below, and the search field at the bottom within thumb
/// reach, over the names of the tabs. Plain stacked layout, so it holds in portrait, landscape and
/// after rotating back. Screens pushed from a tab use the navigation bar as usual.
///
/// With a `selection`, the header offers Select; while selecting, the title counts what's chosen,
/// All and Cancel replace the buttons, and the selection's actions replace the search field.
struct TabScreen<Filters: View, Actions: View, Sign: View, Content: View>: View {
    @Environment(TabNamesModel.self) private var tabs: TabNamesModel?
    let title: String
    @Binding var search: String
    let prompt: String
    /// Off while there's nothing to search (Auth locked).
    var searchEnabled = true
    var selection: SelectionModel?
    /// The selection bar's buttons, for what's selected now.
    var selectionActions: () -> [SelectionAction] = { [] }
    @ViewBuilder var filters: Filters
    /// Words beside the title (New).
    @ViewBuilder var actions: Actions
    /// The tab's next step, beside the search field (Paste).
    @ViewBuilder var sign: Sign
    @ViewBuilder var content: Content
    @State private var searching = false

    private var isSelecting: Bool { selection?.isActive == true }

    var body: some View {
        VStack(spacing: 0) {
            header
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Theme.page)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if isSelecting {
                    SelectionBar(actions: selectionActions())
                } else {
                    if searchEnabled {
                        HStack(spacing: Theme.Space.m) {
                            SearchLine(text: $search, prompt: prompt, focused: $searching)
                            if !searching { sign }
                        }
                        .padding(.leading, Theme.Space.edge)
                        .padding(.trailing, Theme.Space.edge)
                        .padding(.vertical, Theme.Space.s)
                        .frame(maxWidth: 760)
                        .frame(maxWidth: .infinity)
                    }
                    if let tabs, !tabs.isTyping { TabNames(model: tabs) }
                }
            }
            .background(Theme.page)
        }
        .motion(Motion.morph, value: isSelecting)
        .motion(Motion.quick, value: searching)
        .toolbar(.hidden, for: .navigationBar)
        .onDisappear { selection?.end() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.l) {
                Text(isSelecting ? selection?.title ?? title : title)
                    .font(Theme.Font.title)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .contentTransition(.numericText())
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Group {
                    if let selection, isSelecting {
                        Button(selection.allSelected ? "None" : "All") { withMotion { selection.toggleAll() } }
                            .accessibilityLabel(selection.allSelected ? "Deselect all" : "Select all")
                        Button("Cancel") { withMotion(Motion.morph) { selection.end() } }
                    } else {
                        actions
                        if let selection, searchEnabled, !selection.available.isEmpty {
                            Button("Select") { withMotion(Motion.morph) { selection.start() } }
                        }
                    }
                }
                .buttonStyle(.word)
            }
            .padding(.horizontal, Theme.Space.edge)
            .padding(.top, Theme.Space.s)
            filters
        }
        .background(Theme.page)
    }
}

/// The search field: words on a line. It rises with the keyboard; Search on the keyboard closes it.
struct SearchLine: View {
    @Binding var text: String
    let prompt: String
    /// Whether it's being typed in, for what stands beside it.
    @Binding var focused: Bool
    @FocusState private var focus: Bool

    var body: some View {
        HStack(spacing: Theme.Space.s) {
            TextField(prompt, text: $text, prompt: Text(prompt).foregroundStyle(Theme.soft))
                .font(Theme.Font.word)
                .focused($focus)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .frame(minHeight: 52)
                .overlay(alignment: .bottom) {
                    (focus ? Theme.mark : Theme.faint).frame(height: focus ? 2 : 1).padding(.bottom, 6)
                }
            if focus || !text.isEmpty {
                Button("Clear") {
                    text = ""
                    focus = false
                }
                .buttonStyle(.word)
                .accessibilityLabel("Clear search")
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .motion(Motion.quick, value: focus)
        .motion(Motion.quick, value: text.isEmpty)
        .onChange(of: focus) { focused = focus }
    }
}
