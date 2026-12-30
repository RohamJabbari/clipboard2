import SwiftUI
import UserNotifications

@main
struct Clipboard2iOSApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var scenePhase

    init() { SystemLook.apply() }

    var body: some Scene {
        WindowGroup {
            RootView()
                .tint(Theme.accent)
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

/// Push (PROTOCOL.md → Push): the APNs token, background wake-ups, alerts while in front, and
/// taps, Open and Copy on them.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    #if DEBUG
    let model = DemoData.launch?.model() ?? AppModel()
    #else
    let model = AppModel()
    #endif

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().setNotificationCategories(NotificationAction.categories)
        model.originApprovals.authenticate = OriginApprovals.deviceOwner
        model.originApprovals.start()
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

    /// In front, Copies already shows your own copies as they arrive, and what a sync brought was
    /// seen; others' new items still show (`PushNotice.showsInFront`).
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        let content = notification.request.content
        return model.showsInFront(CopyPush(userInfo: content.userInfo), category: content.categoryIdentifier)
            ? [.banner, .list, .sound] : []
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let push = CopyPush(userInfo: response.notification.request.content.userInfo)
        switch response.actionIdentifier {
        case NotificationAction.copy: await model.respond(to: push, copy: true)
        case UNNotificationDefaultActionIdentifier, NotificationAction.open: await model.respond(to: push, copy: false)
        default: await model.syncNow()
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var showSignIn = false
    @State private var tabs = TabNamesModel(names: Tab.allCases.map(\.title))
    /// iPad: the sidebar shows in portrait too, like the Mac panel's chips are always there.
    @State private var columns = NavigationSplitViewVisibility.all

    private var tab: Tab { Tab.allCases[tabs.selected] }

    var body: some View {
        Group {
            if let firstSync = model.firstSync {
                FirstSyncView(state: firstSync)
                    .transition(.opacity)
            } else {
                Group {
                    if sizeClass == .regular { sidebar } else { pages }
                }
                .transition(.opacity)
            }
        }
        .motion(Motion.morph, value: model.firstSync == nil)
        .toast(model.notice?.text, isWarning: model.notice?.isWarning == true)
        .sheet(isPresented: $showSignIn) {
            SignInView()
        }
        // Another device asks to sign in to an Origin app: answered here, or it runs out.
        .sheet(item: Binding(get: { model.originApprovals.prompt }, set: { if $0 == nil { model.originApprovals.close() } })) { prompt in
            OriginApprovalSheet(approvals: model.originApprovals, prompt: model.originApprovals.prompt ?? prompt)
                .presentationDetents([.medium, .large])
                .interactiveDismissDisabled(model.originApprovals.prompt?.isOpen ?? false)
        }
        // A tapped notification: its item, full screen, wherever the app was.
        .fullScreenCover(item: Bindable(model).revealedClip) { clip in
            ItemPreview(request: PreviewRequest(clips: [clip], startId: clip.id))
        }
        // Auth asks every time it's opened, and locks when left.
        .onChange(of: tab) { old, new in
            if old == .auth { model.authLock.hide() }
            if new == .auth { Task { await model.authLock.show() } }
        }
        .onChange(of: model.security.attentionCount, initial: true) { _, count in
            withMotion { tabs.items[Tab.settings.index].count = count }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in tabs.isTyping = true }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in tabs.isTyping = false }
        .onAppear {
            #if DEBUG
            if let demo = DemoData.launch {
                tabs.open(demo.tab.index, sliding: false)
                showSignIn = demo.showsSignIn
                if demo.tab == .auth { Task { await model.authLock.show() } }
                return
            }
            #endif
            if !model.isSignedIn || model.needsSignIn { showSignIn = true }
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

        var index: Int { Self.allCases.firstIndex(of: self) ?? 0 }
    }

    @ViewBuilder private func screen(_ tab: Tab) -> some View {
        switch tab {
        case .copies: CopiesView(showSignIn: $showSignIn)
        case .saved: SavedView()
        case .auth: AuthView()
        case .settings: SettingsView(showSignIn: $showSignIn)
        }
    }

    /// iPhone: the names of the pages stand under each first page (`TabNames`), not in a tab bar.
    private var pages: some View {
        TabView(selection: Binding { tabs.selected } set: { tabs.open($0) }) {
            ForEach(Tab.allCases) { tab in
                screen(tab)
                    .toolbar(.hidden, for: .tabBar)
                    .tag(tab.index)
            }
        }
        .sliding(tabs.slide) { TabNames(model: tabs) }
        .sensoryFeedback(.selection, trigger: tabs.marked)
        .environment(tabs)
    }

    /// iPad: the names in a column, the open page beside it at full width.
    private var sidebar: some View {
        NavigationSplitView(columnVisibility: $columns) {
            Paper {
                ForEach(Tab.allCases) { tab in
                    Button { tabs.open(tab.index, sliding: false) } label: {
                        HStack(alignment: .firstTextBaseline) {
                            Text(tab.title)
                                .font(.sign(28, relativeTo: .title))
                                .foregroundStyle(tab == self.tab ? Theme.ink : Theme.soft)
                            if tabs.items[tab.index].count > 0 {
                                Text("\(tabs.items[tab.index].count)").font(.sign(20)).foregroundStyle(Theme.mark)
                            }
                            Spacer(minLength: 0)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.dim)
                    .accessibilityAddTraits(tab == self.tab ? .isSelected : [])
                    .listRowSeparator(.hidden)
                }
            }
            .toolbar(.hidden, for: .navigationBar)
        } detail: {
            screen(tab)
        }
        .navigationSplitViewStyle(.balanced)
    }
}
