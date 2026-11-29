import SwiftUI
import UserNotifications

@main
struct Clipboard2iOSApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(delegate.model)
        }
        // `initial`: the app usually starts already active, and then there's no change to see.
        .onChange(of: scenePhase, initial: true) { _, phase in
            switch phase {
            case .active: delegate.model.becameActive()
            case .background: delegate.model.resignedActive()
            default: break
            }
        }
    }
}

/// Push (PROTOCOL.md → Push): the APNs token, background wake-ups, and alerts while in front.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    let model = AppModel()

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        model.receivedPushToken(deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        Log.sync.notice("APNs registration failed: \(error.localizedDescription, privacy: .public)")
    }

    /// `content-available`: iOS may wake the app in the background to sync the copy.
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async
        -> UIBackgroundFetchResult {
        await model.syncForPush()
    }

    /// In front, Copies already shows a copy as it arrives; others' copies still show.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        let push = CopyPush(userInfo: notification.request.content.userInfo)
        if let push, push.spaceId == model.session?.personalSpaceId { return [] }
        return [.banner, .list, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        await model.syncNow()
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model
    @State private var showSignIn = false
    @State private var tab = Tab.copies

    var body: some View {
        Group {
            if let firstSync = model.firstSync {
                FirstSyncView(state: firstSync)
                    .transition(.opacity)
            } else {
                tabs.transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: model.firstSync == nil)
        .sheet(isPresented: $showSignIn) {
            SignInView()
        }
        .onAppear {
            if !model.isSignedIn || model.needsPassword { showSignIn = true }
        }
    }

    enum Tab: Hashable { case copies, saved, auth, settings }

    private var tabs: some View {
        TabView(selection: $tab) {
            CopiesView(showSignIn: $showSignIn)
                .tabItem { Label("Copies", systemImage: "doc.on.clipboard") }
                .tag(Tab.copies)
            SavedView()
                .tabItem { Label("Saved", systemImage: "bookmark") }
                .tag(Tab.saved)
            AuthView()
                .tabItem { Label("Auth", systemImage: "key") }
                .tag(Tab.auth)
            SettingsView(showSignIn: $showSignIn)
                .tabItem { Label("Settings", systemImage: "gear") }
                .badge(model.security.attentionCount)
                .tag(Tab.settings)
        }
        // Auth asks every time it's opened, and locks when left.
        .onChange(of: tab) { old, new in
            if old == .auth { model.authLock.hide() }
            if new == .auth { Task { await model.authLock.show() } }
        }
        .overlay(alignment: .top) {
            if let notice = model.notice {
                Text(notice)
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(.thinMaterial, in: Capsule())
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: model.notice)
    }
}
