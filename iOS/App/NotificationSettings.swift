import SwiftUI
import UserNotifications

/// Settings → Notifications: one switch per source this iPhone gets, and a way to the system's
/// settings when notifications are off there. Codes from Messages and email are found on the Mac
/// and stay there, so they aren't offered here.
struct NotificationsSection: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Section {
            if model.notificationPermission == .denied {
                Button {
                    if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
                } label: {
                    LabeledContent {
                        Text("Open Settings")
                    } label: {
                        TileLabel("Notifications are off", symbol: "bell.slash.fill", tint: Theme.Tint.warning)
                    }
                }
                .foregroundStyle(.primary)
            }
            ForEach(NotificationSource.phone) { source in
                Toggle(isOn: Binding(get: { model.notificationPrefs.notifies(source) }, set: { model.setNotifies(source, $0) })) {
                    TileLabel(source.title, symbol: source.symbol, tint: source.tint)
                }
                .disabled(model.notificationPermission == .denied)
            }
        } header: {
            Text("Notifications")
        } footer: {
            Text("Previews are decrypted on this iPhone; Apple and the server only see ciphertext. Passwords and keys show as “Sensitive text”. Sign-in codes from Messages and email are found on your Mac and stay there.")
        }
        .task { await model.refreshNotificationPermission() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await model.refreshNotificationPermission() } }
        }
    }
}

private extension NotificationSource {
    var symbol: String {
        switch self {
        case .devices: "laptopcomputer.and.iphone"
        case .groups: "person.2.fill"
        case .contacts: "person.crop.circle.fill"
        case .messages: "message.fill"
        case .email: "envelope.fill"
        }
    }

    var tint: Color {
        switch self {
        case .devices: Theme.accent
        case .groups: Theme.Tint.group
        case .contacts: Theme.Tint.contact
        case .messages: Theme.Tint.message
        case .email: Theme.Tint.link
        }
    }
}
