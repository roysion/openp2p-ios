import SwiftUI

@main
struct OpenP2PApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @State private var tab: Tab = .network

    enum Tab: Hashable { case network, apps, logs, settings }

    var body: some View {
        Group {
            if let profile = model.activeProfile, profile.isConfigured {
                main
            } else {
                NavigationStack {
                    SetupView(profile: model.activeProfile ?? ProfileStore.bootstrapProfile(),
                              isOnboarding: true)
                }
            }
        }
        .overlay(alignment: .bottom) {
            if let toast = model.toast {
                Text(toast)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(Color.black.opacity(0.72)))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
                    .padding(.bottom, 90)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.22), value: model.toast)
    }

    private var main: some View {
        TabView(selection: $tab) {
            DashboardView()
                .tabItem { Label(L10n.s("网络", "Network"), systemImage: "globe.asia.australia") }
                .tag(Tab.network)

            AppsView()
                .tabItem { Label(L10n.s("应用", "Apps"), systemImage: "square.stack.3d.up") }
                .tag(Tab.apps)

            LogsView()
                .tabItem { Label(L10n.s("日志", "Logs"), systemImage: "text.alignleft") }
                .tag(Tab.logs)

            SettingsView()
                .tabItem { Label(L10n.s("设置", "Settings"), systemImage: "slider.horizontal.3") }
                .tag(Tab.settings)
        }
        .onChange(of: tab) { newValue in
            if newValue == .logs {
                Task { await model.loadLog() }
            }
        }
    }
}
