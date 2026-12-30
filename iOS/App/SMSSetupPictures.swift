import SwiftUI

/// The picture for each SMS setup step: a simplified drawing of what Shortcuts shows on iOS 27,
/// with the thing to tap ringed. Drawn rather than screenshots, so it stays crisp at any size,
/// follows light and dark, and costs nothing in the app's size. VoiceOver reads one description.
struct SMSSetupPicture: View {
    let picture: SMSSetupStep.Picture

    var body: some View {
        content
            .font(.subheadline)
            .dynamicTypeSize(...DynamicTypeSize.xLarge)
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(description)
            .accessibilityAddTraits(.isImage)
    }

    @ViewBuilder private var content: some View {
        switch picture {
        case .openShortcuts:
            VStack(spacing: Theme.Space.s) {
                ShortcutsAppIcon(size: 88)
                Text("Shortcuts").font(.footnote).foregroundStyle(.secondary)
            }
            .padding(.vertical, Theme.Space.l)
        case .chooseMessage:
            MockScreen {
                MockBanner()
                MockTrigger(expanded: false)
            }
        case .catchEveryText:
            MockScreen {
                MockTrigger(expanded: true)
            }
        case .runWithoutAsking:
            MockScreen {
                MockCard {
                    MockToggleRow(title: "Automation", isOn: true)
                    Divider()
                    MockToggleRow(title: "Confirm Before Run", isOn: false).spotlight()
                }
            }
        case .addAction:
            MockScreen {
                MockCard {
                    HStack(spacing: Theme.Space.s) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        Text("Save Sign-in Code")
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, Theme.Space.xs)
                    Divider()
                    MockActionTitle(text: Text("Save Sign-in Code")).spotlight()
                }
                MockToolbar()
            }
        case .connectMessage:
            MockScreen {
                MockCard {
                    HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
                        MockActionTitle(text: Text("Save sign-in code from"))
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.down.circle.fill").foregroundStyle(.secondary)
                    }
                    MockToken(text: "Shortcut Input").spotlight(1)
                    Divider()
                    HStack {
                        Text("Sender")
                        Spacer(minLength: Theme.Space.s)
                        MockToken(text: "Shortcut Input › Sender").spotlight(2)
                    }
                }
            }
        case .done:
            MockScreen {
                HStack {
                    Spacer()
                    Text("Done").fontWeight(.semibold).foregroundStyle(.tint).spotlight()
                }
                MockCard {
                    HStack(spacing: Theme.Space.s) {
                        MockTile(symbol: "message.fill", fill: .green)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("When I receive a message where Message contains").lineLimit(2).fixedSize(horizontal: false, vertical: true)
                            Text("Save Sign-in Code").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: Theme.Space.s)
                        MockSwitch(isOn: true)
                    }
                }
            }
        }
    }

    private var description: Text {
        switch picture {
        case .openShortcuts: Text("The Shortcuts app icon.")
        case .chooseMessage: Text("The new automation: a banner says Configure Sender to enable this automation. Below it, When I receive a message where, with the arrow after it ringed.")
        case .catchEveryText: Text("The conditions: Sender is Sender, with the word Sender ringed, and Message contains code, with its minus button ringed.")
        case .runWithoutAsking: Text("The Automation switch on, and the Confirm Before Run switch off, ringed.")
        case .addAction: Text("Search at the bottom with Save Sign-in Code typed in, and the Save Sign-in Code action ringed.")
        case .connectMessage: Text("The action Save sign-in code from Shortcut Input, with Shortcut Input ringed, and Sender set to Shortcut Input, Sender, ringed.")
        case .done: Text("Done ringed at the top, and the finished automation switched on.")
        }
    }
}

// MARK: - The highlight

private struct Spotlight: ViewModifier {
    let number: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing = false

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, Theme.Space.xs)
            .padding(.vertical, Theme.Space.xxs)
            .overlay {
                RoundedRectangle(cornerRadius: Theme.Radius.drawing / 2, style: .continuous)
                    .strokeBorder(.tint, lineWidth: 2.5)
                    .padding(-Theme.Space.xs)
                    .scaleEffect(pulsing ? 1.04 : 1)
                    .opacity(pulsing ? 0.6 : 1)
            }
            .overlay(alignment: .topTrailing) {
                if let number {
                    Text("\(number)")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 18, height: 18)
                        .background(Circle().fill(.tint))
                        .offset(x: 12, y: -12)
                }
            }
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { pulsing = true }
            }
    }
}

private extension View {
    /// Rings what to tap, numbered when a picture has more than one.
    func spotlight(_ number: Int? = nil) -> some View { modifier(Spotlight(number: number)) }
}

// MARK: - Drawn pieces of Shortcuts

/// A stand-in for the Shortcuts icon (two stacked tiles), not Apple's artwork.
struct ShortcutsAppIcon: View {
    let size: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: size * Theme.Radius.appIcon, style: .continuous)
            .fill(LinearGradient(colors: [Color(red: 0.98, green: 0.35, blue: 0.55), Color(red: 0.36, green: 0.27, blue: 0.93)],
                                 startPoint: .topTrailing, endPoint: .bottomLeading))
            .overlay {
                Image(systemName: "square.2.layers.3d.fill")
                    .font(.system(size: size * 0.5))
                    .foregroundStyle(.white)
            }
            .frame(width: size, height: size)
            .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
            .accessibilityHidden(true)
    }
}

/// A phone screen's worth of Shortcuts: the editor's background with its parts stacked.
private struct MockScreen<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) { content }
            .padding(Theme.Space.l)
            .frame(maxWidth: 360, alignment: .leading)
            .background(Color(uiColor: .systemGroupedBackground), in: RoundedRectangle(cornerRadius: Theme.Radius.drawing, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.drawing, style: .continuous).strokeBorder(Theme.line))
    }
}

private struct MockCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) { content }
            .padding(Theme.Space.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: Theme.Radius.drawing, style: .continuous))
    }
}

private struct MockBanner: View {
    var body: some View {
        Label("Configure “Sender” to enable this automation.", systemImage: "exclamationmark.triangle.fill")
            .font(.footnote)
            .padding(Theme.Space.s)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.Tint.warning.opacity(0.15), in: RoundedRectangle(cornerRadius: Theme.Radius.drawing / 2, style: .continuous))
    }
}

/// The trigger step: collapsed (the arrow to tap) or with its two conditions.
private struct MockTrigger: View {
    let expanded: Bool

    var body: some View {
        MockCard {
            HStack(spacing: Theme.Space.s) {
                MockTile(symbol: "message.fill", fill: .green)
                Text("When I receive a message where")
                Spacer(minLength: Theme.Space.xs)
                if expanded {
                    Image(systemName: "chevron.up").foregroundStyle(.secondary)
                } else {
                    Image(systemName: "chevron.down").foregroundStyle(.secondary).spotlight()
                }
            }
            if expanded {
                Divider()
                HStack(spacing: Theme.Space.xs) {
                    Text("Sender").foregroundStyle(.tint).spotlight(1)
                    Text("is")
                    MockToken(text: "Sender", placeholder: true)
                }
                HStack(spacing: Theme.Space.xs) {
                    Image(systemName: "minus.circle.fill").foregroundStyle(.red).spotlight(2)
                    Text("Message contains")
                    MockToken(text: "code")
                }
            }
        }
    }
}

private struct MockToggleRow: View {
    let title: LocalizedStringKey
    let isOn: Bool

    var body: some View {
        HStack {
            Text(title)
            Spacer(minLength: Theme.Space.s)
            MockSwitch(isOn: isOn)
        }
    }
}

private struct MockSwitch: View {
    let isOn: Bool

    var body: some View {
        Capsule()
            .fill(isOn ? AnyShapeStyle(Color.green) : AnyShapeStyle(Color.secondary.opacity(0.3)))
            .frame(width: 42, height: 26)
            .overlay(alignment: isOn ? .trailing : .leading) {
                Circle().fill(.white).padding(2).shadow(color: .black.opacity(0.15), radius: 1, y: 1)
            }
    }
}

/// A variable or value inside an action, as Shortcuts shows it: tinted text on a tinted capsule.
private struct MockToken: View {
    let text: LocalizedStringKey
    var placeholder = false

    var body: some View {
        Text(text)
            .lineLimit(1)
            .padding(.horizontal, Theme.Space.s)
            .padding(.vertical, Theme.Space.xxs)
            .foregroundStyle(placeholder ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
            .background(Capsule().fill(placeholder ? AnyShapeStyle(Theme.line) : AnyShapeStyle(.tint.opacity(0.15))))
    }
}

/// Clipboard2's action: its tile and a title.
private struct MockActionTitle: View {
    let text: Text

    var body: some View {
        HStack(spacing: Theme.Space.s) {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Theme.mark)
                .frame(width: 26, height: 26)
                .overlay(Image(systemName: "key.viewfinder").font(.caption.weight(.semibold)).foregroundStyle(.white))
            text
        }
    }
}

private struct MockTile: View {
    let symbol: String
    let fill: Color

    var body: some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(fill)
            .frame(width: 26, height: 26)
            .overlay(Image(systemName: symbol).font(.caption).foregroundStyle(.white))
    }
}

/// The editor's bottom row: undo, redo, info, share, play.
private struct MockToolbar: View {
    var body: some View {
        HStack {
            ForEach(["arrow.uturn.backward", "arrow.uturn.forward", "info.circle", "square.and.arrow.up", "play.fill"],
                    id: \.self) { symbol in
                Image(systemName: symbol).frame(maxWidth: .infinity)
            }
        }
        .foregroundStyle(.secondary)
    }
}
