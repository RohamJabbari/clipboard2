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
                        Text("Notifications are off")
                    }
                }
                .foregroundStyle(Theme.ink)
            }
            ForEach(NotificationSource.phone) { source in
                Toggle(isOn: Binding(get: { model.notificationPrefs.notifies(source) }, set: { model.setNotifies(source, $0) })) {
                    Text(source.title)
                }
                .disabled(model.notificationPermission == .denied)
            }
        } header: {
            Text("Notifications").paperHeader()
        } footer: {
            Text("Previews are decrypted on this iPhone; Apple and the server only see ciphertext. Passwords and keys show as “Sensitive text”. Sign-in codes from Messages and email are found on your Mac and stay there.").paperFooter()
        }
        .task { await model.refreshNotificationPermission() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await model.refreshNotificationPermission() } }
        }
    }
}
