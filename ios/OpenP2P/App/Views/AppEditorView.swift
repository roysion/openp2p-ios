import SwiftUI

/// Create or edit one port forward.
struct AppEditorView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    let original: ForwardApp?
    let peers: [Peer]
    let defaultPeer: String

    @State private var appName = ""
    @State private var peerNode = ""
    @State private var protocolName = "tcp"
    @State private var srcPort = ""
    @State private var dstHost = "127.0.0.1"
    @State private var dstPort = ""
    @State private var localOnly = true
    @State private var whitelist = ""
    @State private var enabled = true
    @State private var forceRelay = false
    @State private var validation: String?

    private var isEditing: Bool { original != nil }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background
                ScrollView {
                    VStack(spacing: 16) {
                        targetCard
                        portsCard
                        optionsCard
                        if let validation {
                            Label(validation, systemImage: "exclamationmark.triangle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.danger)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        saveButton
                        iosHint
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                }
            }
            .navigationTitle(isEditing ? L10n.s("编辑转发", "Edit forward")
                                       : L10n.s("新建转发", "New forward"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.s("取消", "Cancel")) { dismiss() }
                }
            }
            .onAppear(perform: load)
        }
    }

    // MARK: - Sections

    private var targetCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            label(L10n.s("名称", "Name"), hint: L10n.s("留空则用「节点:端口」", "Empty = peer:port"))
            TextField("", text: $appName, prompt: Text("Office-PC RDP").foregroundColor(.white.opacity(0.25)))
                .padding(12)
                .background(fieldBackground)

            label(L10n.s("对端节点", "Peer node"), hint: nil)
            if peers.isEmpty {
                TextField("", text: $peerNode,
                          prompt: Text(L10n.s("输入节点名（需与对端一致）", "Peer node name")).foregroundColor(.white.opacity(0.25)))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .font(.system(size: 15, design: .monospaced))
                    .padding(12)
                    .background(fieldBackground)
            } else {
                Menu {
                    ForEach(peers) { peer in
                        Button {
                            peerNode = peer.name
                        } label: {
                            Text("\(peer.name)  ·  \(peer.ip)")
                        }
                    }
                } label: {
                    HStack {
                        Text(peerNode.isEmpty ? L10n.s("选择节点", "Select node") : peerNode)
                            .font(.system(size: 15, design: .monospaced))
                            .foregroundStyle(peerNode.isEmpty ? .white.opacity(0.3) : .white)
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.4))
                    }
                    .padding(12)
                    .background(fieldBackground)
                }
                Text(L10n.s("也可以手动输入不在当前网络里的节点名", "You may type a node outside the current network"))
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.3))
            }
        }
        .glassCard(padding: 16)
    }

    private var portsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            label(L10n.s("协议", "Protocol"), hint: nil)
            Picker("", selection: $protocolName) {
                Text("TCP").tag("tcp")
                Text("UDP").tag("udp")
            }
            .pickerStyle(.segmented)

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    label(L10n.s("本机监听端口", "Local port"), hint: nil)
                    TextField("", text: $srcPort, prompt: Text("23389").foregroundColor(.white.opacity(0.25)))
                        .keyboardType(.numberPad)
                        .font(.system(size: 15, design: .monospaced))
                        .padding(12)
                        .background(fieldBackground)
                }
                VStack(alignment: .leading, spacing: 6) {
                    label(L10n.s("目标端口", "Target port"), hint: nil)
                    TextField("", text: $dstPort, prompt: Text("3389").foregroundColor(.white.opacity(0.25)))
                        .keyboardType(.numberPad)
                        .font(.system(size: 15, design: .monospaced))
                        .padding(12)
                        .background(fieldBackground)
                }
            }

            label(L10n.s("目标地址", "Target host"), hint: L10n.s("对端节点所在网络里能访问到的地址", "Address reachable from the peer"))
            TextField("", text: $dstHost, prompt: Text("127.0.0.1").foregroundColor(.white.opacity(0.25)))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                .font(.system(size: 15, design: .monospaced))
                .padding(12)
                .background(fieldBackground)

            HStack(spacing: 8) {
                Text(L10n.s("常用", "Presets"))
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.4))
                ForEach(presets, id: \.0) { preset in
                    Button(preset.0) {
                        dstPort = "\(preset.1)"
                        if srcPort.isEmpty { srcPort = "\(preset.2)" }
                    }
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color.white.opacity(0.07)))
                    .foregroundStyle(.white.opacity(0.75))
                }
            }
        }
        .glassCard(padding: 16)
    }

    private var optionsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle(isOn: $localOnly) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.s("仅本机访问", "Localhost only"))
                        .font(.system(size: 14, weight: .medium))
                    Text(L10n.s("只监听 127.0.0.1，最安全", "Binds 127.0.0.1 only"))
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.4))
                }
            }
            .tint(Theme.accent)

            if !localOnly {
                label(L10n.s("允许的来源网段", "Allowed source CIDRs"),
                      hint: L10n.s("逗号分隔，例如 192.168.0.0/16", "Comma separated, e.g. 192.168.0.0/16"))
                TextField("", text: $whitelist, prompt: Text("192.168.0.0/16").foregroundColor(.white.opacity(0.25)))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .font(.system(size: 14, design: .monospaced))
                    .padding(12)
                    .background(fieldBackground)
            }

            Toggle(isOn: $enabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.s("启用", "Enabled"))
                        .font(.system(size: 14, weight: .medium))
                    Text(L10n.s("关闭后不会建立隧道", "Disabling stops the tunnel"))
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.4))
                }
            }
            .tint(Theme.accent)

            Toggle(isOn: $forceRelay) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.s("强制中转", "Force relay"))
                        .font(.system(size: 14, weight: .medium))
                    Text(L10n.s("打洞失败或对端 NAT 严格时使用", "Use when hole punching fails"))
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.4))
                }
            }
            .tint(Theme.relay)
        }
        .glassCard(padding: 16)
    }

    private var saveButton: some View {
        Button {
            save()
        } label: {
            Text(isEditing ? L10n.s("保存修改", "Save changes") : L10n.s("创建转发", "Create forward"))
        }
        .buttonStyle(PrimaryButtonStyle())
    }

    private var iosHint: some View {
        Text(L10n.s("iPhone 上其它 App 通过 127.0.0.1:端口 访问该服务；隧道关闭时规则保留，重新开启后自动连接。",
                    "Other apps reach the service at 127.0.0.1:port. Rules persist while the tunnel is off and reconnect automatically."))
            .font(.system(size: 11))
            .foregroundStyle(.white.opacity(0.35))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Helpers

    private var fieldBackground: some View {
        RoundedRectangle(cornerRadius: 12)
            .fill(Color.white.opacity(0.06))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.cardStroke, lineWidth: 1))
    }

    private var presets: [(String, Int, Int)] {
        [("SSH", 22, 2222), ("RDP", 3389, 23389), ("HTTP", 80, 8080),
         ("HTTPS", 443, 8443), ("VNC", 5900, 5900)]
    }

    private func label(_ text: String, hint: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(text)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(0.7))
            if let hint {
                Text(hint)
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.35))
            }
        }
    }

    private func load() {
        guard let original else {
            peerNode = defaultPeer
            return
        }
        appName = original.appName
        peerNode = original.peerNode
        protocolName = original.protocolName
        srcPort = "\(original.srcPort)"
        dstHost = original.dstHost
        dstPort = "\(original.dstPort)"
        whitelist = original.whitelist
        localOnly = original.whitelist.isEmpty || original.whitelist == "127.0.0.1"
        enabled = original.enabled
        forceRelay = original.forceRelay
    }

    private func save() {
        guard !peerNode.trimmingCharacters(in: .whitespaces).isEmpty else {
            validation = L10n.s("请填写对端节点", "Peer node is required")
            return
        }
        guard let localPort = Int(srcPort), localPort > 0, localPort <= 65535 else {
            validation = L10n.s("本机端口不合法", "Invalid local port")
            return
        }
        guard let remotePort = Int(dstPort), remotePort > 0, remotePort <= 65535 else {
            validation = L10n.s("目标端口不合法", "Invalid target port")
            return
        }
        guard !dstHost.trimmingCharacters(in: .whitespaces).isEmpty else {
            validation = L10n.s("请填写目标地址", "Target host is required")
            return
        }
        validation = nil

        let newApp = ForwardApp(appName: appName.trimmingCharacters(in: .whitespaces),
                                peerNode: peerNode.trimmingCharacters(in: .whitespaces),
                                protocolName: protocolName,
                                srcPort: localPort,
                                dstHost: dstHost.trimmingCharacters(in: .whitespaces),
                                dstPort: remotePort,
                                whitelist: localOnly ? "127.0.0.1" : whitelist,
                                enabled: enabled,
                                forceRelay: forceRelay)

        Task {
            if let original {
                await model.updateApp(old: original, new: newApp)
            } else {
                await model.addApp(newApp)
            }
            dismiss()
        }
    }
}
