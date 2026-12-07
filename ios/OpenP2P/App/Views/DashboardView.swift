import SwiftUI

/// The home screen: one glance gives tunnel state, virtual IP, membership and
/// the count of live port forwards.
struct DashboardView: View {
    @EnvironmentObject private var model: AppModel
    @State private var busy = false

    private var snapshot: StatusSnapshot { model.snapshot }
    private var isConnected: Bool { model.isConnected }
    private var activeApps: Int { model.apps.filter { $0.enabled }.count }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background
                ScrollView {
                    VStack(spacing: 16) {
                        if model.runMode == .forward {
                            hint(L10n.s("仅转发模式", "Forward-only mode"),
                                 L10n.s("核心跑在 App 进程内：端口转发可用，SDWAN 组网（虚拟 IP、访问对端内网）需要 Network Extension。App 进入后台会被系统挂起，长连接会断。",
                                        "The core runs inside the app: forwards work, SDWAN routing needs a Network Extension. iOS suspends the app in the background, so long-lived connections drop."))
                        }
                        if model.runMode == .ikev2 {
                            ikev2Card
                        } else {
                            hero
                            TrafficCard()
                            stats
                            if !snapshot.peers.isEmpty {
                                members
                            }
                        }
                        if snapshot.netName.isEmpty && isConnected {
                            hint(L10n.s("尚未加入 SDWAN 网络",
                                        "No SDWAN membership yet"),
                                 L10n.s("到 console.openp2p.cn 的「网络」里把本设备加入一个网络，即可访问其它节点的虚拟 IP 与内网网段。加入后这里会自动出现成员列表。",
                                        "Add this device to a network in the console to reach other nodes and their LAN subnets. The member list appears here automatically."))
                        }
                        forwardsCard
                        footer
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 8)
                    .padding(.bottom, 28)
                }
            }
            .navigationTitle(L10n.s("网络", "Network"))
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    StatusPill(text: model.statusLabel,
                               color: statusColor,
                               pulsing: isConnected)
                }
            }
        }
    }

    private var statusColor: Color {
        if model.runMode == .ikev2 {
            switch model.ikev2.status {
            case .connected: return Theme.online
            case .connecting, .reasserting, .disconnecting: return Theme.relay
            default: return Theme.offline
            }
        }
        switch model.tunnel.status {
        case .connected: return Theme.online
        case .connecting, .reasserting: return Theme.relay
        case .disconnecting: return Theme.relay
        default: return Theme.offline
        }
    }

    // MARK: - IKEv2 card
    //
    // In this mode the openp2p core is not running on the phone at all: iOS runs
    // the IKEv2 tunnel and the gateway forwards into the SDWAN. Rates, peers and
    // core logs therefore have no source here, which is what the empty cards were
    // showing. This card reports the tunnel instead, and offers a real
    // reachability test through it.

    private var ikev2Card: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Circle()
                    .fill(model.ikev2.isConnected ? Theme.online : Color.white.opacity(0.25))
                    .frame(width: 8, height: 8)
                Text(model.ikev2.statusLabel)
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Text("IKEv2")
                    .font(.system(size: 10, weight: .bold))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(Color.white.opacity(0.08)))
                    .foregroundStyle(.white.opacity(0.5))
            }

            VStack(spacing: 8) {
                row(L10n.s("网关", "Gateway"), model.ikev2Settings.server.isEmpty ? "—" : model.ikev2Settings.server)
                row(L10n.s("Remote ID", "Remote ID"), model.ikev2Settings.remoteIdentifier.isEmpty ? "—" : model.ikev2Settings.remoteIdentifier)
                row(L10n.s("下发网段", "Routed subnet"), "10.2.3.0/24")
                row("MTU", "\(model.ikev2Settings.mtu)")
            }

            connectButton

            if let error = model.ikev2.lastError, !error.isEmpty {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.offline)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                Task {
                    busy = true
                    await model.testGateway()
                    busy = false
                }
            } label: {
                HStack(spacing: 6) {
                    if busy { ProgressView().tint(Theme.accent) }
                    Text(L10n.s("测试到 10.2.3.12 的连通性", "Test reachability to 10.2.3.12"))
                        .font(.system(size: 12, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: 10).fill(Theme.accent.opacity(0.14)))
                .foregroundStyle(Theme.accent)
            }
            .disabled(busy)

            if let result = model.gatewayTestResult {
                Text(result)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.6))
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text(L10n.s("该模式由系统内置 IKEv2 建立隧道，手机本地不运行 openp2p 核心，所以速率、成员、核心日志在这里没有数据源；需要这些请用「扩展组网」模式。本模式只有 10.2.3.0/24 走隧道，上网流量仍然直连。",
                        "iOS runs this tunnel itself and no openp2p core runs on the phone, so rates, peers and core logs have no source here. Only 10.2.3.0/24 is routed into the tunnel."))
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.35))
                .fixedSize(horizontal: false, vertical: true)
        }
        .glassCard(padding: 16)
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).font(.system(size: 11)).foregroundStyle(.white.opacity(0.45))
            Spacer()
            Text(value)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.white.opacity(0.8))
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    // MARK: - Hero

    private var hero: some View {
        VStack(spacing: 18) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.s("当前节点", "This node"))
                        .font(.system(size: 11, weight: .semibold))
                        .tracking(1.1)
                        .foregroundStyle(.white.opacity(0.45))
                    Text(snapshot.node.isEmpty ? (model.activeProfile?.nodeName ?? "—") : snapshot.node)
                        .font(.system(size: 22, weight: .bold, design: .rounded))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                Spacer()
                if let profile = model.activeProfile {
                    Text(profile.name)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.55))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(Color.white.opacity(0.07)))
                }
            }

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(snapshot.virtualIP.isEmpty ? "—" : snapshot.virtualIP)
                    .font(.system(size: 34, weight: .semibold, design: .monospaced))
                    .foregroundStyle(isConnected ? .white : .white.opacity(0.4))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                Text(L10n.s("虚拟 IP", "virtual IP"))
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.4))
                Spacer()
            }

            if model.runMode == .forward, !snapshot.virtualIP.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9))
                    Text(L10n.s("仅显示：此模式没有隧道，虚拟 IP 不可达", "Display only: no tunnel in this mode"))
                        .font(.system(size: 10))
                }
                .foregroundStyle(Theme.relay.opacity(0.9))
            }

            if let v6 = snapshot.virtualIPv6, !v6.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "globe")
                        .font(.system(size: 9, weight: .semibold))
                    Text(v6)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                    Text(L10n.s("隧道内 IPv6", "in-tunnel IPv6"))
                        .font(.system(size: 9))
                        .foregroundStyle(.white.opacity(0.3))
                }
                .foregroundStyle(Theme.accentSoft.opacity(0.9))
            }

            connectButton
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(padding: 20)
    }

    /// One connect button for every mode. It used to live inside `hero`, so
    /// replacing the hero in IKEv2 mode removed the only way to connect.
    private var connectButton: some View {
        Button {
            Task {
                busy = true
                if isConnected || model.connecting {
                    await model.disconnect()
                } else {
                    await model.connect()
                }
                busy = false
            }
        } label: {
            HStack(spacing: 8) {
                if busy || model.connecting {
                    ProgressView().tint(isConnected ? .white : .black)
                } else {
                    Image(systemName: isConnected ? "stop.fill" : "bolt.fill")
                }
                Text(isConnected
                     ? L10n.s("断开连接", "Disconnect")
                     : L10n.s("开启连接", "Connect"))
            }
        }
        .buttonStyle(PrimaryButtonStyle(tint: isConnected ? Color.white.opacity(0.12) : Theme.accent,
                                        filled: !isConnected))
        .foregroundStyle(isConnected ? Color.white : Color.black)
        .disabled(busy || model.connecting)
    }

    // MARK: - Stats

    private var stats: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)],
                  spacing: 12) {
            StatTile(title: L10n.s("NAT 类型", "NAT type"),
                     value: snapshot.natTypeLabel,
                     caption: snapshot.publicIP.isEmpty ? nil : snapshot.publicIP)
            StatTile(title: L10n.s("网络", "Network"),
                     value: snapshot.netName.isEmpty ? "—" : snapshot.netName,
                     caption: snapshot.mode.isEmpty ? nil : snapshot.mode)
            StatTile(title: L10n.s("网关 / MTU", "Gateway / MTU"),
                     value: snapshot.gateway.isEmpty ? "—" : snapshot.gateway,
                     caption: snapshot.mtu > 0 ? "MTU \(snapshot.mtu)" : nil)
            StatTile(title: L10n.s("成员 / 转发", "Peers / forwards"),
                     value: "\(snapshot.peers.count) / \(activeApps)",
                     caption: L10n.s("同网段节点 / 已启用转发", "peers / enabled forwards"),
                     tint: activeApps > 0 ? Theme.accentSoft : .white)
        }
    }

    // MARK: - Members

    private var members: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: L10n.s("网络成员", "Members"),
                          trailing: "\(snapshot.peers.count)")

            VStack(spacing: 0) {
                ForEach(Array(snapshot.peers.enumerated()), id: \.element.id) { index, peer in
                    HStack(alignment: .top, spacing: 12) {
                        Circle()
                            .fill(Theme.accentSoft.opacity(0.18))
                            .frame(width: 30, height: 30)
                            .overlay(
                                Image(systemName: "desktopcomputer")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(Theme.accentSoft)
                            )
                        VStack(alignment: .leading, spacing: 5) {
                            Text(peer.name)
                                .font(.system(size: 14, weight: .semibold))
                                .lineLimit(1)
                            HStack(spacing: 6) {
                                MonoChip(text: peer.ip)
                                ForEach(peer.resources.prefix(2), id: \.self) { resource in
                                    Text(resource)
                                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                                        .foregroundStyle(Theme.relay)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 3)
                                        .background(
                                            RoundedRectangle(cornerRadius: 5)
                                                .fill(Theme.relay.opacity(0.14))
                                        )
                                }
                                if peer.resources.count > 2 {
                                    Text("+\(peer.resources.count - 2)")
                                        .font(.system(size: 10))
                                        .foregroundStyle(.white.opacity(0.4))
                                }
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 11)

                    if index < snapshot.peers.count - 1 {
                        Divider().overlay(Color.white.opacity(0.06))
                    }
                }
            }
            .padding(.horizontal, 14)
            .glassCard(padding: 0, radius: 18)
        }
    }

    // MARK: - Forwards summary

    private var forwardsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L10n.s("端口转发", "Port forwards"))
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Text("\(model.apps.count)")
                    .font(Theme.monoFont)
                    .foregroundStyle(.white.opacity(0.5))
            }
            if model.apps.isEmpty {
                Text(L10n.s("还没有转发规则。到「应用」页新建，把远端机器的 SSH、RDP、HTTP 映射到本机 127.0.0.1 端口。",
                            "No rules yet. Create one in Apps to map a remote SSH/RDP/HTTP service onto a local port."))
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.45))
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(model.apps.prefix(8)) { app in
                            HStack(spacing: 6) {
                                ProtocolBadge(name: app.protocolName)
                                Text(":\(app.srcPort)")
                                    .font(Theme.monoFont)
                                    .foregroundStyle(.white.opacity(0.8))
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 9)
                                    .fill(Color.white.opacity(0.05))
                            )
                        }
                    }
                }
            }
        }
        .glassCard(padding: 16)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "info.circle")
                Text(L10n.s("iOS 只在虚拟网段内转发", "iOS routes only inside the virtual subnet"))
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(.white.opacity(0.7))

            Text(L10n.s("本客户端采用分流式 VPN：只把 SDWAN 网段与各节点声明的内网网段导入隧道，其余流量仍走蜂窝/Wi-Fi，因此不会拖慢日常上网，也更省电。",
                        "This client uses split tunnelling: only the SDWAN subnet and the LAN subnets advertised by peers enter the tunnel. Everything else keeps using Wi-Fi/cellular."))
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.4))
                .fixedSize(horizontal: false, vertical: true)
        }
        .glassCard(padding: 14)
    }

    private func hint(_ title: String, _ message: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.relay)
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.5))
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(padding: 14)
    }
}
