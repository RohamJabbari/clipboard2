import SwiftUI

// Headings and the empty and loading states every screen shares.

extension View {
    /// The app's confirmation before something is deleted or left: a sheet of choices with the
    /// consequence spelled out, never a plain alert.
    func confirmDelete(_ isPresented: Binding<Bool>, title: String, action: String = "Delete", message: String,
                       perform: @escaping () -> Void) -> some View {
        confirmationDialog(title, isPresented: isPresented, titleVisibility: .visible) {
            Button(action, role: .destructive, action: perform)
        } message: {
            Text(message)
        }
    }
}

/// "Today", "Yesterday", a site: over a run of rows.
struct SectionHeading: View {
    let title: String

    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title)
            .lineLimit(1)
            .truncationMode(.middle)
            .paperHeader()
    }
}

/// Nothing to show yet, or nothing found: the wire, a few large words, a line and maybe a button.
struct EmptyState<Actions: View>: View {
    let title: String
    var message: String = ""
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            WireDrawn(color: Theme.faint)
                .padding(.bottom, Theme.Space.xxl)
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                Text(title)
                    .font(Theme.Font.heading)
                if !message.isEmpty {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(Theme.soft)
                }
                actions
            }
            .frame(maxWidth: 420, alignment: .leading)
            .padding(.horizontal, Theme.Space.edge)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }
}

extension EmptyState where Actions == EmptyView {
    init(title: String, message: String = "") {
        self.init(title: title, message: message) { EmptyView() }
    }
}

/// A row-shaped placeholder while something loads; it breathes unless Reduce Motion is on.
struct SkeletonRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Rectangle().frame(height: 15).frame(maxWidth: 240)
            Rectangle().frame(width: 120, height: 9)
        }
        .foregroundStyle(Theme.line)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, Theme.Space.m)
        .padding(.horizontal, Theme.Space.edge)
        .opacity(dim ? 0.45 : 1)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { dim = true }
        }
        .accessibilityHidden(true)
    }
}

/// Several skeleton rows with a single VoiceOver label.
struct SkeletonList: View {
    var count = 6

    var body: some View {
        VStack(spacing: Theme.Space.m) {
            ForEach(0..<count, id: \.self) { _ in SkeletonRow() }
        }
        .accessibilityElement()
        .accessibilityLabel("Loading")
    }
}
