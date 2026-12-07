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

/// Lightweight first frame: nothing heavy, no permission prompts, no keychain.
struct LaunchView: View {
    var body: some View {
        ZStack {
            Theme.background
            VStack(spacing: 18) {
                Image(systemName: "network.badge.shield.half.filled")
                    .font(.system(size: 46, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                Text("OpenP2P")
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.9))
                ProgressView().tint(Theme.accent).padding(.top, 6)
            }
        }
        .task {
            // Give the first frame a chance to render before the heavy work
            // (profile store, keychain, NetworkExtension query) runs.
            try? await Task.sleep(nanoseconds: 60_000_000)
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @State private var tab: Tab = .network

    enum Tab: Hashable { case network, apps, logs, settings }

    var body: some View {
        Group {
            if !model.ready {
                LaunchView()
            } else if let profile = model.activeProfile,
                      profile.isConfigured || model.runMode == .ikev2 {
                // IKEv2 does not need an openp2p token at all: the tunnel is the
                // system's, the gateway is the SDWAN member. Do not trap a
                // gateway-only user on the token setup screen.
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
