import SwiftUI

/// A short confirmation ("Copied", "Password copied"): a dark strip with a few words. It slides in
/// above the content, gives a haptic, and VoiceOver reads it.
struct ToastView: View {
    let text: String
    var isWarning = false

    var body: some View {
        Text(text)
            .font(Theme.Font.word)
            .foregroundStyle(Theme.page)
            .lineLimit(3)
            .padding(.leading, 20)
            .padding(.trailing, 32)
            .padding(.vertical, 13)
            .background(isWarning ? Theme.Tint.danger : Theme.ink, in: SignShape())
    }
}

private struct ToastModifier: ViewModifier {
    let message: String?
    let isWarning: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .topLeading) {
                if let message {
                    ToastView(text: message, isWarning: isWarning)
                        .padding(.top, Theme.Space.s)
                        .padding(.trailing, Theme.Space.edge)
                        // It comes in from the edge the way a sign points.
                        .transition(reduceMotion ? .opacity : .move(edge: .leading).combined(with: .opacity))
                        .allowsHitTesting(false)
                        .id(message)
                }
            }
            .animation(reduceMotion ? .easeOut(duration: 0.15) : Motion.morph, value: message)
            .sensoryFeedback(isWarning ? .warning : .success, trigger: message) { _, new in new != nil }
            .onChange(of: message) { _, new in
                if let new { UIAccessibility.post(notification: .announcement, argument: new) }
            }
    }
}

extension View {
    func toast(_ message: String?, isWarning: Bool = false) -> some View {
        modifier(ToastModifier(message: message, isWarning: isWarning))
    }
}
