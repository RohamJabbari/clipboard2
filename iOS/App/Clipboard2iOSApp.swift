import SwiftUI

@main
struct Clipboard2iOSApp: App {
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: model.becameActive()
            case .background: model.resignedActive()
            default: break
            }
        }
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
