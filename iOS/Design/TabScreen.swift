import SwiftUI

/// The layout every list tab shares (Copies, Saved, Auth): the tab's name and its filter chips
/// fixed at the top, the content below, and the search field at the bottom, just above the tab
/// bar (the iOS 26 placement, within thumb reach). Plain stacked layout, so it holds in portrait,
/// landscape and after rotating back. Screens pushed from a tab use the navigation bar as usual.
///
/// With a `selection`, the header offers Select; while selecting, the title counts what's chosen,
/// Select all and Cancel replace the buttons, and the selection's actions replace the search field.
struct TabScreen<Chips: View, Actions: View, Content: View>: View {
    let title: String
    @Binding var search: String
    let prompt: String
    /// Off while there's nothing to search (Auth locked).
    var searchEnabled = true
    var selection: SelectionModel?
    /// The selection bar's buttons, for what's selected now.
    var selectionActions: () -> [SelectionAction] = { [] }
    @ViewBuilder var chips: Chips
    /// Buttons beside the title (Paste, New).
    @ViewBuilder var actions: Actions
    @ViewBuilder var content: Content

    private var isSelecting: Bool { selection?.isActive == true }

    var body: some View {
        VStack(spacing: 0) {
            header
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Theme.canvas)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if isSelecting {
                SelectionBar(actions: selectionActions())
            } else if searchEnabled {
                BottomSearchField(text: $search, prompt: prompt)
            }
        }
        .motion(Motion.quick, value: isSelecting)
        .toolbar(.hidden, for: .navigationBar)
        .onDisappear { selection?.end() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            HStack(alignment: .center, spacing: Theme.Space.s) {
                Text(isSelecting ? selection?.title ?? title : title)
                    .font(.largeTitle.weight(.bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .contentTransition(.numericText())
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if let selection, isSelecting {
                    Button(selection.allSelected ? "Deselect all" : "Select all") { withMotion { selection.toggleAll() } }
                    Button("Cancel") { withMotion { selection.end() } }
                        .fontWeight(.semibold)
                } else {
                    actions
                    if let selection, searchEnabled, !selection.available.isEmpty {
                        Button("Select") { withMotion { selection.start() } }
                    }
                }
            }
            .padding(.horizontal, Theme.Space.l)
            .padding(.top, Theme.Space.s)
            chips
        }
        .padding(.bottom, Theme.Space.xs)
        .background(Theme.canvas)
    }
}

extension TabScreen where Chips == EmptyView {
    init(title: String, search: Binding<String>, prompt: String, searchEnabled: Bool = true,
         @ViewBuilder actions: () -> Actions, @ViewBuilder content: () -> Content) {
        self.init(title: title, search: search, prompt: prompt, searchEnabled: searchEnabled,
                  chips: { EmptyView() }, actions: actions, content: content)
    }
}

/// The search field at the bottom of a tab: a capsule on the bar material with a clear button.
/// It rises with the keyboard; Search on the keyboard closes it.
struct BottomSearchField: View {
    @Binding var text: String
    let prompt: String
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: Theme.Space.s) {
            HStack(spacing: Theme.Space.xs) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField(prompt, text: $text)
                    .focused($focused)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                if !text.isEmpty {
                    Button {
                        text = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, Theme.Space.m)
            .frame(minHeight: 44)
            .background(Theme.neutralFill, in: Capsule())
            if focused {
                Button("Cancel") {
                    text = ""
                    focused = false
                }
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .padding(.horizontal, Theme.Space.l)
        .padding(.vertical, Theme.Space.s)
        .background(.bar)
        .motion(Motion.quick, value: focused)
    }
}
