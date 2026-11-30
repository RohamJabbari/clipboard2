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
    #if DEBUG
    let model = DemoData.launch?.model() ?? AppModel()
    #else
    let model = AppModel()
    #endif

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
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var showSignIn = false
    @State private var tab = Tab.copies
    /// iPad: the sidebar shows in portrait too, like the Mac panel's chips are always there.
    @State private var columns = NavigationSplitViewVisibility.all

    var body: some View {
        Group {
            if let firstSync = model.firstSync {
                FirstSyncView(state: firstSync)
                    .transition(.opacity)
            } else {
                Group {
                    if sizeClass == .regular { sidebar } else { tabs }
                }
                .transition(.opacity)
            }
        }
        .motion(Motion.morph, value: model.firstSync == nil)
        .toast(model.notice?.text, symbol: model.notice?.isWarning == true ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
        .sheet(isPresented: $showSignIn) {
            SignInView()
        }
        // Auth asks every time it's opened, and locks when left.
        .onChange(of: tab) { old, new in
            if old == .auth { model.authLock.hide() }
            if new == .auth { Task { await model.authLock.show() } }
        }
        .onAppear {
            #if DEBUG
            if let demo = DemoData.launch {
                tab = demo.tab
                showSignIn = demo.showsSignIn
                if tab == .auth { Task { await model.authLock.show() } }
                return
            }
            #endif
            if !model.isSignedIn || model.needsPassword { showSignIn = true }
        }
    }

    enum Tab: String, Hashable, CaseIterable, Identifiable {
        case copies, saved, auth, settings

        var id: Self { self }

        var title: String {
            switch self {
            case .copies: "Copies"
            case .saved: "Saved"
            case .auth: "Auth"
            case .settings: "Settings"
            }
        }

        var symbol: String {
            switch self {
            case .copies: "doc.on.clipboard"
            case .saved: "bookmark"
            case .auth: "key"
            case .settings: "gear"
            }
        }
    }

    @ViewBuilder private func screen(_ tab: Tab) -> some View {
        switch tab {
        case .copies: CopiesView(showSignIn: $showSignIn)
        case .saved: SavedView()
        case .auth: AuthView()
        case .settings: SettingsView(showSignIn: $showSignIn)
        }
    }

    private var tabs: some View {
        TabView(selection: $tab) {
            ForEach(Tab.allCases) { tab in
                screen(tab)
                    .tabItem { Label(tab.title, systemImage: tab.symbol) }
                    .badge(tab == .settings ? model.security.attentionCount : 0)
                    .tag(tab)
            }
        }
    }

    /// iPad: the sections in a sidebar, the chosen one beside it at full width.
    private var sidebar: some View {
        NavigationSplitView(columnVisibility: $columns) {
            List(Tab.allCases, selection: Binding<Tab?>(get: { tab }, set: { if let new = $0 { tab = new } })) { tab in
                Label(tab.title, systemImage: tab.symbol)
                    .badge(tab == .settings ? model.security.attentionCount : 0)
                    .tag(tab)
            }
            .navigationTitle("Clipboard2")
        } detail: {
            screen(tab)
        }
        .navigationSplitViewStyle(.balanced)
    }
}
