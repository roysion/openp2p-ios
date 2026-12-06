import SwiftUI

/// Onboarding and profile editing.
///
/// The openp2p client authenticates with a numeric token from
/// console.openp2p.cn; there is no password login in the official clients, so
/// the primary field is the token with a link to copy it from the console.
struct SetupView: View {
    @EnvironmentObject private var model: AppModel
    @State var profile: Profile
    var isOnboarding: Bool = false

    @Environment(\.dismiss) private var dismiss

    @State private var token: String = ""
    @State private var nodeName: String = ""
    @State private var displayName: String = ""
    @State private var showAdvanced = false
    @State private var serverHost: String = Profile.defaultServerHost
    @State private var serverPort: String = "\(Profile.defaultServerPort)"
    @State private var shareBandwidth: Double = 10
    @State private var validation: String?
    /// A secret already exists in the Keychain for this profile id.
    @State private var hasStoredToken = false
    @State private var revealing = false

    var body: some View {
        ZStack {
            Theme.background
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    credentialsCard
                    advancedCard
                    if let validation {
                        Label(validation, systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.danger)
                            .padding(.horizontal, 4)
                    }
                    actionButton
                    helpCard
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 40)
            }
        }
        .navigationTitle(isOnboarding ? "" : L10n.s("编辑配置", "Edit profile"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !isOnboarding {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.s("取消", "Cancel")) { dismiss() }
                }
            }
        }
        .onAppear(perform: syncFromProfile)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: "network.badge.shield.half.filled")
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 52, height: 52)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Theme.accent.opacity(0.14))
                    )
                VStack(alignment: .leading, spacing: 3) {
                    Text("OpenP2P")
                        .font(.system(size: 24, weight: .bold, design: .rounded))
                    Text(L10n.s("把 iPhone 接入你的 P2P 私有网络", "Join your private P2P network from iPhone"))
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.55))
                }
            }
            .padding(.top, isOnboarding ? 28 : 4)
        }
    }

    private var credentialsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            fieldLabel(L10n.s("Token", "Token"),
                       hint: L10n.s("控制台「我的」页面里的那串数字，保存在钥匙串", "Numeric token from console.openp2p.cn; stored in the Keychain"))

            if hasStoredToken && token.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "lock.shield.fill")
                        .foregroundStyle(Theme.online)
                    Text(L10n.s("已保存在钥匙串", "Stored in the Keychain"))
                        .font(.system(size: 14, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.7))
                    Spacer()
                    Button {
                        Task { await reveal() }
                    } label: {
                        if revealing {
                            ProgressView().controlSize(.mini).tint(.white)
                        } else {
                            Text(L10n.s("查看 / 更换", "Reveal / replace"))
                                .font(.system(size: 12, weight: .semibold))
                        }
                    }
                    .foregroundStyle(Theme.accent)
                    .buttonStyle(.plain)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.06)))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.cardStroke, lineWidth: 1))
            } else {
                TextField("", text: $token, prompt: Text("1234567890").foregroundColor(.white.opacity(0.25)))
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .font(.system(size: 16, design: .monospaced))
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.06)))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.cardStroke, lineWidth: 1))
            }

            fieldLabel(L10n.s("节点名", "Node name"), hint: L10n.s("至少 8 个字符，网络内唯一", "8+ characters, unique in the network"))
            TextField("", text: $nodeName, prompt: Text("iphone-ios").foregroundColor(.white.opacity(0.25)))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .font(.system(size: 16, design: .monospaced))
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.06)))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.cardStroke, lineWidth: 1))

            fieldLabel(L10n.s("显示名称", "Display name"), hint: nil)
            TextField("", text: $displayName, prompt: Text(L10n.s("我的设备", "My device")).foregroundColor(.white.opacity(0.25)))
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.06)))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.cardStroke, lineWidth: 1))
        }
        .glassCard()
    }

    private var advancedCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { showAdvanced.toggle() }
            } label: {
                HStack {
                    Text(L10n.s("高级设置", "Advanced"))
                        .font(.system(size: 14, weight: .semibold))
                    Spacer()
                    Image(systemName: showAdvanced ? "chevron.up" : "chevron.down")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.5))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showAdvanced {
                Divider().overlay(Color.white.opacity(0.08))

                fieldLabel(L10n.s("服务器", "Server"), hint: L10n.s("自建服务端时修改", "Change only for self-hosted servers"))
                HStack(spacing: 10) {
                    TextField("", text: $serverHost)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .padding(12)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.06)))
                    TextField("", text: $serverPort)
                        .keyboardType(.numberPad)
                        .frame(width: 84)
                        .padding(12)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.06)))
                }
                .font(.system(size: 14, design: .monospaced))

                fieldLabel(L10n.s("共享带宽", "Shared bandwidth"),
                           hint: L10n.s("0 表示不共享（也就无法使用他人的共享节点）", "0 disables sharing and blocks using shared relays"))
                HStack {
                    Slider(value: $shareBandwidth, in: 0...100, step: 5)
                    Text("\(Int(shareBandwidth)) Mbps")
                        .font(Theme.monoFont)
                        .frame(width: 82, alignment: .trailing)
                }
            }
        }
        .glassCard()
    }

    private var actionButton: some View {
        Button {
            save()
        } label: {
            Text(isOnboarding ? L10n.s("保存并继续", "Save and continue") : L10n.s("保存", "Save"))
        }
        .buttonStyle(PrimaryButtonStyle())
    }

    private var helpCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "questionmark.circle")
                Text(L10n.s("Token 在哪", "Where is the token"))
                    .font(.system(size: 13, weight: .semibold))
            }
            .foregroundStyle(.white.opacity(0.75))

            Text(L10n.s("打开 console.openp2p.cn 用邮箱注册登录，进入「我的」即可看到 token。同一账号下所有设备组成一个私有 P2P 网络，节点名不能重复。",
                        "Sign in at console.openp2p.cn and open “Mine” to copy the token. All devices under one account form a private P2P network; node names must be unique."))
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.45))
                .fixedSize(horizontal: false, vertical: true)

            Link(destination: URL(string: "https://console.openp2p.cn")!) {
                HStack(spacing: 4) {
                    Text(L10n.s("打开控制台", "Open console"))
                    Image(systemName: "arrow.up.right")
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.accent)
            }
        }
        .glassCard(padding: 14)
    }

    private func fieldLabel(_ text: String, hint: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(text)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(0.7))
            if let hint {
                Text(hint)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.35))
            }
        }
    }

    private func syncFromProfile() {
        // The token never comes from the profile any more; only its presence.
        token = ""
        hasStoredToken = profile.hasToken || TokenVault.hasToken(for: profile.id)
        nodeName = profile.nodeName
        displayName = profile.name
        serverHost = profile.serverHost
        serverPort = "\(profile.serverPort)"
        shareBandwidth = Double(profile.shareBandwidth)
    }

    private func reveal() async {
        revealing = true
        defer { revealing = false }
        guard let secret = await model.revealToken() else { return }
        token = secret
        validation = nil
    }

    private func save() {
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedToken.isEmpty && !hasStoredToken {
            validation = L10n.s("请填写 Token", "Token is required")
            return
        }
        if !trimmedToken.isEmpty && !trimmedToken.allSatisfy(\.isNumber) {
            validation = L10n.s("Token 必须是纯数字", "Token must be numeric")
            return
        }
        let name = Profile.sanitizedNodeName(nodeName)
        guard name.count >= Profile.minNodeNameLength else {
            validation = L10n.s("节点名至少 8 个字符", "Node name needs at least 8 characters")
            return
        }
        let port = Int(serverPort) ?? Profile.defaultServerPort
        guard port > 0, port <= 65535 else {
            validation = L10n.s("端口不合法", "Invalid port")
            return
        }
        validation = nil

        profile.nodeName = name
        profile.name = displayName.isEmpty ? L10n.s("我的设备", "My device") : displayName
        profile.serverHost = serverHost.isEmpty ? Profile.defaultServerHost : serverHost
        profile.serverPort = port
        profile.shareBandwidth = Int(shareBandwidth)
        profile.hasToken = hasStoredToken || !trimmedToken.isEmpty

        model.saveProfile(profile, token: trimmedToken.isEmpty ? nil : trimmedToken)
        hasStoredToken = true
        if isOnboarding {
            model.show(L10n.s("配置已保存，开启连接即可入网", "Saved — turn on the tunnel to join"))
        } else {
            dismiss()
        }
    }
}
