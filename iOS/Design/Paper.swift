import SwiftUI

/// A list or form as lines on the page, without rows that look like cards.
struct Paper<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        List {
            Group { content }
                .paperRow()
        }
        .font(Theme.Font.word)
        .labelStyle(.titleOnly)
        .paper()
    }
}

extension View {
    /// The page behind a list: paper from edge to edge, lines no wider than is good to read.
    func paper() -> some View { modifier(PaperList()) }

    /// A row of it: a thin line under it, none around the section.
    func paperRow() -> some View {
        // As wide as the page, so the line under a short row is as long as the others.
        frame(maxWidth: .infinity, alignment: .leading)
            .listRowBackground(Theme.page)
            .listRowSeparatorTint(Theme.line)
            .listSectionSeparator(.hidden)
            // From the edge of the row, not from wherever its last word starts.
            .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
            .alignmentGuide(.listRowSeparatorTrailing) { $0.width }
            .listRowInsets(EdgeInsets(top: 12, leading: Theme.Space.edge, bottom: 12, trailing: Theme.Space.edge))
    }

    /// The name of a section. It stays at the top while its rows scroll by, on the page's colour.
    func paperHeader(above: CGFloat = 20, below: CGFloat = 4) -> some View {
        font(Theme.Font.section)
            .foregroundStyle(Theme.soft)
            .textCase(nil)
            .padding(.horizontal, Theme.Space.edge)
            .padding(.top, above)
            .padding(.bottom, below)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.page)
            .listRowInsets(EdgeInsets())
            .accessibilityAddTraits(.isHeader)
    }

    /// What a section means, under it.
    func paperFooter() -> some View {
        font(.footnote)
            .foregroundStyle(Theme.soft)
            .listRowInsets(EdgeInsets(top: 8, leading: Theme.Space.edge, bottom: 12, trailing: Theme.Space.edge))
    }
}

private struct PaperList: ViewModifier {
    /// The widest a line may be; beyond it the page keeps margins (iPad, landscape).
    private static let widest: CGFloat = 760
    @State private var width: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .listStyle(.plain)
            .listSectionSpacing(0)   // the headings bring their own space (paperHeader)
            .scrollContentBackground(.hidden)
            .modifier(PlainTop())
            .background(Theme.page)
            .contentMargins(.horizontal, max(0, (width - Self.widest) / 2), for: .scrollContent)
            .environment(\.defaultMinListRowHeight, 52)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}

/// Rows go under the top of the page without a trace: iOS 26 blurs them into a pale band there.
private struct PlainTop: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) { content.scrollEdgeEffectHidden(true, for: .top) } else { content }
    }
}

/// A section with a name.
struct Titled<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        Section { content } header: { Text(title).paperHeader() }
    }
}

/// The next step at the bottom of a sheet, within reach of the thumb and above the keyboard.
struct SheetSign: View {
    let title: String
    var working = false
    var enabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title)
                if working { ProgressView().padding(.leading, Theme.Space.xs) }
            }
        }
        .buttonStyle(.sign)
        .disabled(working || !enabled)
        .padding(.horizontal, Theme.Space.edge)
        .padding(.vertical, Theme.Space.m)
        .frame(maxWidth: 760)
        .frame(maxWidth: .infinity)
        .background(Theme.page)
    }
}

/// One of a few values, picked from a menu: its name, and what's picked as a word. (A menu-style
/// Picker always shows its value in the system's type.)
struct MenuChoice<Value: Hashable>: View {
    let name: String
    @Binding var selection: Value
    let values: [Value]
    let title: (Value) -> String

    var body: some View {
        Menu {
            Picker(name, selection: $selection) {
                ForEach(values, id: \.self) { Text(title($0)).tag($0) }
            }
        } label: {
            HStack(alignment: .firstTextBaseline) {
                Text(name).foregroundStyle(Theme.ink)
                Spacer(minLength: Theme.Space.m)
                Text(title(selection)).foregroundStyle(Theme.accent)
            }
            .font(Theme.Font.word)
            .contentShape(.rect)
        }
        .accessibilityLabel(name)
        .accessibilityValue(title(selection))
    }
}
