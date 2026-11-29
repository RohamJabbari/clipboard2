import SwiftUI

/// A short confirmation ("Copied", "Password copied"): the Mac's `ActionToast`, a material
/// capsule with a tinted symbol and a hairline edge. It slides in above the content, gives a
/// success haptic, and VoiceOver reads it.
struct ToastView: View {
    let text: String
    var symbol = "checkmark.circle.fill"

    var body: some View {
        HStack(spacing: Theme.Space.s) {
            Image(systemName: symbol)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text(text)
                .font(.subheadline.weight(.semibold))
                .lineLimit(2)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 11)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12)))
        .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
    }
}

private struct ToastModifier: ViewModifier {
    let message: String?
    let symbol: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if let message {
                    ToastView(text: message, symbol: symbol)
                        .padding(.bottom, Theme.Space.m)
                        .padding(.horizontal, Theme.Space.l)
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                        .allowsHitTesting(false)
                        .id(message)
                }
            }
            .animation(reduceMotion ? .easeOut(duration: 0.15) : Motion.quick, value: message)
            .sensoryFeedback(.success, trigger: message) { _, new in new != nil }
            .onChange(of: message) { _, new in
                if let new { UIAccessibility.post(notification: .announcement, argument: new) }
            }
    }
}

extension View {
    func toast(_ message: String?, symbol: String = "checkmark.circle.fill") -> some View {
        modifier(ToastModifier(message: message, symbol: symbol))
    }
}
