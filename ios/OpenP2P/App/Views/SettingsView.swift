import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel

    @State private var editingProfile: Profile?
    @State private var nodeNameDraft = ""
    @State private var shareBandwidth: Double = 10
    @State private var language: L10n.Lang = L10n.lang
    @State private var showAddProfile = false
    @State private var newProfileName = ""
    @State private var biometricsToggle = false
    @State private var biometricBusy = false

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background
                ScrollView {
                    VStack(spacing: 16) {
                        profileSection
                        deviceSection
                        securitySection
                        interfaceSection
                        aboutSection
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 8)
                    .padding(.bottom, 30)
                }
            }
            .navigationTitle(L10n.s("设置", "Settings"))
            .sheet(item: $editingProfile) { profile in
                NavigationStack {
                    SetupView(profile: profile, isOnboarding: false)
                        .environmentObject(model)
                }
            }
            .alert(L10n.s("新增配置", "New profile"), isPresented: $showAddProfile) {
                TextField(L10n.s("配置名称", "Profile name"), text: $newProfileName)
                Button(L10n.s("添加", "Add")) {
                    model.addProfile(named: newProfileName)
                    newProfileName = ""
                }
                Button(L10n.s("取消", "Cancel"), role: .cancel) { newProfileName = "" }
            }
            .onAppear {
                syncDrafts()
                biometricsToggle = model.biometricsRequired
            }
            .onChange(of: model.activeProfile) { _ in syncDrafts() }
        }
    }

    // MARK: - Profiles

    private var profileSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: L10n.s("账号与配置", "Profiles"),
                          trailing: "\(model.profiles.count)")

            VStack(spacing: 0) {
                ForEach(Array(model.profiles.enumerated()), id: \.element.id) { index, profile in
                    HStack(spacing: 12) {
                        Image(systemName: profile.isConfigured ? "checkmark.seal.fill" : "exclamationmark.circle")
                            .font(.system(size: 16))
                            .foregroundStyle(profile.isConfigured ? Theme.online : Theme.relay)

                        VStack(alignment: .leading, spacing: 3) {
                            Text(profile.name)
                                .font(.system(size: 14, weight: .semibold))
                            Text(profile.nodeName)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.45))
                        }

                        Spacer()

                        if model.activeProfile?.id == profile.id {
                            Text(L10n.s("使用中", "Active"))
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Theme.accent)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Capsule().fill(Theme.accent.opacity(0.15)))
                        }
                        Button {
                            editingProfile = profile
                        } label: {
                            Image(systemName: "pencil")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.white.opacity(0.5))
                                .frame(width: 30, height: 30)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.vertical, 11)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        guard model.activeProfile?.id != profile.id else { return }
                        model.activate(profile)
                        model.show(L10n.s("已切换配置", "Profile switched"))
                    }
                    .contextMenu {
                        Button(role: .destructive) {
                            model.deleteProfile(profile)
                        } label: {
                            Label(L10n.s("删除配置", "Delete profile"), systemImage: "trash")
                        }
                    }

                    if index < model.profiles.count - 1 {
                        Divider().overlay(Color.white.opacity(0.06))
                    }
                }
            }
            .padding(.horizontal, 14)
            .glassCard(padding: 0, radius: 18)

            Button {
                showAddProfile = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus.circle.fill")
                    Text(L10n.s("新增配置", "Add profile"))
                        .font(.system(size: 13, weight: .medium))
                }
                .foregroundStyle(Theme.accent)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 11)
                .background(Capsule().fill(Theme.accent.opacity(0.1)))
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Device

    private var deviceSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: L10n.s("本机节点", "This device"), trailing: nil)

            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.s("节点名", "Node name"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.7))
                HStack(spacing: 10) {
                    TextField("", text: $nodeNameDraft)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .font(.system(size: 14, design: .monospaced))
                        .padding(11)
                        .background(
                            RoundedRectangle(cornerRadius: 11)
                                .fill(Color.white.opacity(0.06))
                                .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(Theme.cardStroke, lineWidth: 1))
                        )
                    Button(L10n.s("保存", "Save")) {
                        Task {
                            do {
                                try await model.applyNodeName(nodeNameDraft)
                            } catch {
                                model.show(error.localizedDescription)
                            }
                        }
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(Theme.accent.opacity(0.16)))
                    .foregroundStyle(Theme.accent)
                }
                Text(L10n.s("改名后需要断开重连一次，控制台才会显示新名字。",
                            "Reconnect after renaming so the console picks it up."))
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.35))
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(L10n.s("共享带宽", "Shared bandwidth"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.7))
                    Spacer()
                    Text("\(Int(shareBandwidth)) Mbps")
                        .font(Theme.monoFont)
                        .foregroundStyle(.white.opacity(0.6))
                }
                Slider(value: $shareBandwidth, in: 0...100, step: 5) { editing in
                    if !editing {
                        Task { await model.applyShareBandwidth(Int(shareBandwidth)) }
                    }
                }
                .tint(Theme.accent)
                Text(L10n.s("只有提供共享节点的用户才能使用他人的共享中转节点。设 0 表示不共享。",
                            "Sharing is reciprocal: set 0 to opt out of both sharing and using public relays."))
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.35))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .glassCard(padding: 16)
    }

    // MARK: - Security

    private var securitySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: L10n.s("安全", "Security"), trailing: nil)

            Toggle(isOn: $biometricsToggle) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Image(systemName: "faceid")
                            .font(.system(size: 13))
                        Text(L10n.s("\(TokenVault.biometryLabel) 保护", "\(TokenVault.biometryLabel) protection"))
                            .font(.system(size: 14, weight: .medium))
                    }
                    Text(L10n.s("Token 用生物识别封存；连接前与查看 Token 时都需要验证",
                                "Seals the token behind biometrics; required to connect and to reveal it"))
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.4))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .tint(Theme.accent)
            .disabled(!TokenVault.biometricsAvailable || biometricBusy)
            .onChange(of: biometricsToggle) { newValue in
                guard newValue != model.biometricsRequired else { return }
                biometricBusy = true
                Task {
                    await model.setBiometricRequirement(newValue)
                    // The model is the source of truth: resync if the user
                    // cancelled or biometrics are unavailable.
                    biometricsToggle = model.biometricsRequired
                    biometricBusy = false
                }
            }

            if !TokenVault.biometricsAvailable {
                Text(L10n.s("本机未启用 Face ID / Touch ID，Token 仍保存在钥匙串，但无法用生物识别封存。",
                            "Biometrics are not set up on this device. The token stays in the Keychain without biometric sealing."))
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.35))
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider().overlay(Color.white.opacity(0.07))

            HStack(spacing: 8) {
                Image(systemName: "key.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.4))
                Text(L10n.s("Token 只存在钥匙串，不会写入配置文件；隧道扩展从系统的 VPN 配置里取用。",
                            "The token never touches config files; the extension receives it from the system VPN configuration."))
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.35))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .glassCard(padding: 16)
    }

    // MARK: - Interface

    private var interfaceSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: L10n.s("界面", "Interface"), trailing: nil)
            Picker("", selection: $language) {
                ForEach(L10n.Lang.allCases) { lang in
                    Text(lang.label).tag(lang)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: language) { newValue in
                L10n.lang = newValue
                // A restart is the honest way to re-render every inline string.
                model.show(L10n.s("语言已保存，重启 App 生效", "Saved — restart the app to apply"))
            }
        }
        .glassCard(padding: 16)
    }

    // MARK: - About

    private var aboutSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: L10n.s("关于", "About"), trailing: nil)

            aboutRow(L10n.s("App 版本", "App version"), Bundle.main.appVersion)
            aboutRow(L10n.s("核心版本", "Core version"),
                     model.snapshot.version.isEmpty ? "—" : model.snapshot.version)
            aboutRow(L10n.s("运行模式", "Mode"),
                     model.isConnected ? L10n.s("隧道已连接", "Tunnel connected")
                                       : L10n.s("隧道未连接", "Tunnel stopped"))

            Divider().overlay(Color.white.opacity(0.07))

            Link(destination: URL(string: "https://console.openp2p.cn")!) {
                linkRow(L10n.s("打开 openp2p 控制台", "Open openp2p console"), icon: "safari")
            }
            Link(destination: URL(string: "https://github.com/openp2p-cn/openp2p")!) {
                linkRow(L10n.s("上游 openp2p 项目", "Upstream openp2p project"), icon: "chevron.left.forwardslash.chevron.right")
            }

            Text(L10n.s("本客户端是 openp2p 的非官方 iOS 前端，核心逻辑复用上游 Go 实现（MIT）。iOS 端新增了 Network Extension 数据面与分流路由，其余协议与桌面端完全一致。",
                        "This is an unofficial iOS front-end for openp2p. The Go core is reused as-is (MIT); only the iOS data path and split-tunnel routing are new."))
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.3))
                .fixedSize(horizontal: false, vertical: true)
        }
        .glassCard(padding: 16)
    }

    private func aboutRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.6))
            Spacer()
            Text(value)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.white.opacity(0.8))
        }
    }

    private func linkRow(_ title: String, icon: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 12))
            Text(title)
                .font(.system(size: 13, weight: .medium))
            Spacer()
            Image(systemName: "arrow.up.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.white.opacity(0.3))
        }
        .foregroundStyle(Theme.accent)
    }

    private func syncDrafts() {
        guard let profile = model.activeProfile else { return }
        nodeNameDraft = profile.nodeName
        shareBandwidth = Double(profile.shareBandwidth)
        biometricsToggle = model.biometricsRequired
    }
}

extension Bundle {
    var appVersion: String {
        let version = infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(version) (\(build))"
    }
}
