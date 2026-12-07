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
    @State private var ipv6Translation = false
    @State private var runModeDraft: AppModel.RunMode = .vpn
    @State private var ikev2Server = ""
    @State private var ikev2RemoteID = ""
    @State private var ikev2LocalID = ""
    @State private var ikev2PSK = ""
    @State private var ikev2MTU = "1400"
    @FocusState private var keyboardFocused: Bool
    @State private var onDemandMode: OnDemandConfig.Mode = .off
    @State private var ssidDraft = ""

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background
                ScrollView {
                    VStack(spacing: 16) {
                        profileSection
                        deviceSection
                        securitySection
                        modeSection
                        if model.runMode == .ikev2 { ikev2Section }
                        networkSection
                        onDemandSection
                        interfaceSection
                        aboutSection
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 8)
                    .padding(.bottom, 30)
                }
                .scrollDismissesKeyboard(.interactively)
                .simultaneousGesture(TapGesture().onEnded { keyboardFocused = false })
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
            .onChange(of: model.onDemand) { config in
                if onDemandMode != config.mode { onDemandMode = config.mode }
            }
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

    // MARK: - Run mode

    private var modeSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: L10n.s("运行模式", "Run mode"), trailing: nil)

            Picker("", selection: $runModeDraft) {
                ForEach(availableModes) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            .onChange(of: runModeDraft) { newValue in
                guard newValue != model.runMode else { return }
                Task { await model.setRunMode(newValue) }
            }

            if !BuildVariant.hasTunnelExtension {
                // This package has no PlugIns/*.appex — offering VPN mode would
                // just install a VPN profile that can never start.
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill").foregroundStyle(Theme.relay)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(AppModel.RunMode.forward.title)
                            .font(.system(size: 14, weight: .semibold))
                        Text(BuildVariant.description)
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.45))
                    }
                    Spacer()
                }
                Text(L10n.s("这个包不含隧道扩展，只能用仅转发模式；VPN 模式（组网）需要另一份带扩展的包，并在签名时提供两份描述文件。",
                            "This package has no tunnel extension, so only forward-only works. VPN mode needs the full build signed with two profiles."))
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.35))
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text(runModeDraft.detail)
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.4))
                .fixedSize(horizontal: false, vertical: true)

            if runModeDraft == .vpn {
                Text(L10n.s("VPN 模式需要签名时提供两份描述文件（主 App + .tunnel）。只有一份时请用仅转发模式。",
                            "VPN mode needs two provisioning profiles (host app + .tunnel). With a single profile use forward-only."))
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.35))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .glassCard(padding: 16)
    }

    private var availableModes: [AppModel.RunMode] {
        AppModel.RunMode.allCases.filter { BuildVariant.hasTunnelExtension || $0 != .vpn }
    }

    // MARK: - IKEv2

    private var ikev2Section: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: L10n.s("IKEv2 网关", "IKEv2 gateway"), trailing: nil)

            fieldRow(L10n.s("服务器地址", "Server"), text: $ikev2Server,
                     prompt: "vpn.example.com / 1.2.3.4")
            fieldRow(L10n.s("Remote ID", "Remote ID"), text: $ikev2RemoteID,
                     prompt: L10n.s("留空则用服务器地址", "empty = server address"))
            fieldRow(L10n.s("Local ID", "Local ID"), text: $ikev2LocalID,
                     prompt: L10n.s("可选", "optional"))

            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.s("预共享密钥 (PSK)", "Pre-shared key"))
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.6))
                SecureField("", text: $ikev2PSK,
                            prompt: Text("psk").foregroundColor(.white.opacity(0.25)))
                    .focused($keyboardFocused)
                    .submitLabel(.done)
                    .onSubmit { keyboardFocused = false }
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .font(.system(size: 13, design: .monospaced))
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.06)))
            }

            HStack(spacing: 10) {
                Text(L10n.s("MTU", "MTU"))
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.6))
                TextField("", text: $ikev2MTU)
                    .keyboardType(.numberPad)
                    .font(.system(size: 13, design: .monospaced))
                    .frame(width: 80)
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.06)))
                Spacer()
                Button(L10n.s("保存", "Save")) {
                    var settings = model.ikev2Settings
                    settings.server = ikev2Server.trimmingCharacters(in: .whitespaces)
                    settings.remoteIdentifier = ikev2RemoteID.trimmingCharacters(in: .whitespaces)
                    settings.localIdentifier = ikev2LocalID.trimmingCharacters(in: .whitespaces)
                    settings.mtu = Int(ikev2MTU) ?? 1400
                    // Order matters: the save persists whatever is in ikev2PSK.
                    model.ikev2PSK = ikev2PSK
                    model.saveIKEv2Settings(settings)
                    keyboardFocused = false
                    model.show(L10n.s("IKEv2 配置已保存", "IKEv2 settings saved"))
                }
                .font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Capsule().fill(Theme.accent.opacity(0.16)))
                .foregroundStyle(Theme.accent)
            }

            Text(L10n.s("系统级 VPN：连接后 App 可退到后台。流量经网关转发进 openp2p 网络，不是手机直连 P2P。",
                        "System VPN: keeps running in the background. Traffic is relayed through the gateway, not peer-to-peer."))
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.35))
                .fixedSize(horizontal: false, vertical: true)
        }
        .glassCard(padding: 16)
    }

    private func fieldRow(_ title: String, text: Binding<String>, prompt: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.6))
            TextField("", text: text,
                      prompt: Text(prompt).foregroundColor(.white.opacity(0.25)))
                .focused($keyboardFocused)
                .submitLabel(.done)
                .onSubmit { keyboardFocused = false }
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .font(.system(size: 13, design: .monospaced))
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.06)))
        }
    }

    // MARK: - Network behaviour

    private var networkSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: L10n.s("隧道行为", "Tunnel behaviour"), trailing: nil)

            Toggle(isOn: $ipv6Translation) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Image(systemName: "globe")
                            .font(.system(size: 13))
                        Text(L10n.s("IPv6 → IPv4 转换（实验）", "IPv6 → IPv4 translation (experimental)"))
                            .font(.system(size: 14, weight: .medium))
                    }
                    Text(L10n.s("开启后可以用隧道内 ULA 地址访问对端；关掉时 v6 报文直接丢弃。",
                                "When on, the tunnel's ULA addresses reach peers; when off, IPv6 packets are dropped."))
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.4))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .tint(Theme.accentSoft)
            .onChange(of: ipv6Translation) { newValue in
                guard newValue != (model.activeProfile?.ipv6Translation ?? false) else { return }
                Task { await model.setIPv6Translation(newValue) }
            }

            Text(L10n.s("状态：\(ipv6StateText)", "State: \(ipv6StateText)"))
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.35))
        }
        .glassCard(padding: 16)
    }

    private var ipv6StateText: String {
        guard let profile = model.activeProfile else { return "—" }
        if !profile.ipv6Translation { return L10n.s("未启用", "disabled") }
        if let v6 = model.snapshot.virtualIPv6, !v6.isEmpty {
            return L10n.s("已启用，本机 \(v6)", "on, \(v6)")
        }
        return L10n.s("已启用，等待隧道下发地址", "on, waiting for the tunnel address")
    }

    // MARK: - On-demand

    private var onDemandSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: L10n.s("自动连接", "On-demand"), trailing: nil)

            Picker("", selection: $onDemandMode) {
                ForEach(OnDemandConfig.Mode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.menu)
            .tint(Theme.accent)
            .onChange(of: onDemandMode) { newValue in
                var config = model.onDemand
                config.mode = newValue
                Task { await model.updateOnDemand(config) }
            }

            Text(onDemandMode.detail)
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.4))
                .fixedSize(horizontal: false, vertical: true)

            if onDemandMode == .wifiList {
                HStack(spacing: 8) {
                    TextField("", text: $ssidDraft,
                              prompt: Text(L10n.s("Wi-Fi 名称", "Wi-Fi SSID"))
                                .foregroundColor(.white.opacity(0.25)))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .font(.system(size: 13, design: .monospaced))
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.06)))
                    Button {
                        addSSID()
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 13, weight: .semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(Capsule().fill(Theme.accent.opacity(0.16)))
                            .foregroundStyle(Theme.accent)
                    }
                    .buttonStyle(.plain)
                    .disabled(ssidDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                }

                if model.onDemand.ssids.isEmpty {
                    Text(L10n.s("还没有 Wi-Fi；留空时会退化成任意 Wi-Fi 自动连接。",
                                "No SSIDs yet; an empty list falls back to any Wi-Fi."))
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.35))
                } else {
                    FlowChips(items: model.onDemand.ssids) { ssid in
                        removeSSID(ssid)
                    }
                }
            }
        }
        .glassCard(padding: 16)
    }

    private func addSSID() {
        let value = ssidDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        var config = model.onDemand
        if !config.ssids.contains(value) { config.ssids.append(value) }
        config.mode = .wifiList
        ssidDraft = ""
        Task { await model.updateOnDemand(config) }
    }

    private func removeSSID(_ ssid: String) {
        var config = model.onDemand
        config.ssids.removeAll { $0 == ssid }
        Task { await model.updateOnDemand(config) }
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
        ipv6Translation = profile.ipv6Translation
        onDemandMode = model.onDemand.mode
        runModeDraft = model.runMode
        ikev2Server = model.ikev2Settings.server
        ikev2RemoteID = model.ikev2Settings.remoteIdentifier
        ikev2LocalID = model.ikev2Settings.localIdentifier
        ikev2MTU = "\(model.ikev2Settings.mtu)"
    }
}

extension Bundle {
    var appVersion: String {
        let version = infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(version) (\(build))"
    }
}
