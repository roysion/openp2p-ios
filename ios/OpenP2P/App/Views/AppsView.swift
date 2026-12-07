import SwiftUI

/// Port forward list with native swipe actions and a card-style editor.
struct AppsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var editing: ForwardApp?
    @State private var showingNew = false

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background
                if model.apps.isEmpty {
                    ScrollView {
                        EmptyState(icon: "square.stack.3d.up.slash",
                                   title: L10n.s("还没有端口转发", "No port forwards yet"),
                                   message: L10n.s("新建一条规则，把远端节点的服务映射到本机的 127.0.0.1 端口。例如把办公室电脑的 3389 映射到本机 23389。",
                                                   "Add a rule to map a remote service onto a local 127.0.0.1 port, e.g. office RDP 3389 onto local 23389."))
                            .glassCard()
                            .padding(.horizontal, 18)
                            .padding(.top, 40)
                    }
                } else {
                    List {
                        Section {
                            if model.runMode == .ikev2 {
                        Text(L10n.s("IKEv2 模式下本机不运行核心，这些转发规则不会生效；需要端口转发请切到「仅转发」或「扩展组网」模式。",
                                    "In IKEv2 mode no core runs on the phone, so these forwards are inactive. Use forward-only or extension mode for port forwarding."))
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.4))
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 4)
                            .padding(.bottom, 4)
                    }
                    ForEach(model.apps) { app in
                                row(app)
                                    .listRowBackground(Color.clear)
                                    .listRowSeparator(.hidden)
                                    .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
                                    .contentShape(Rectangle())
                                    .onTapGesture { edit(app) }
                                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                        Button(role: .destructive) {
                                            Task { await model.deleteApp(app) }
                                        } label: {
                                            Label(L10n.s("删除", "Delete"), systemImage: "trash")
                                        }
                                        Button {
                                            Task { await model.toggleApp(app, enabled: !app.enabled) }
                                        } label: {
                                            Label(app.enabled ? L10n.s("停用", "Disable") : L10n.s("启用", "Enable"),
                                                  systemImage: app.enabled ? "pause.circle" : "play.circle")
                                        }
                                        .tint(Theme.relay)
                                    }
                            }
                        } header: {
                            SectionHeader(title: L10n.s("转发规则", "Rules"),
                                          trailing: "\(model.apps.count)")
                                .padding(.bottom, 4)
                        } footer: {
                            Text(L10n.s("规则保存在设备本地，隧道开启后自动建立连接。远端节点必须在线。",
                                        "Rules are stored on device and connect once the tunnel is up. The peer must be online."))
                                .font(.system(size: 11))
                                .foregroundStyle(.white.opacity(0.35))
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                }
            }
            .navigationTitle(L10n.s("应用", "Apps"))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingNew = true
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 15, weight: .semibold))
                    }
                }
            }
            .sheet(isPresented: $showingNew) {
                AppEditorView(original: nil,
                              peers: model.snapshot.peers,
                              defaultPeer: model.snapshot.peers.first?.name ?? "")
                    .environmentObject(model)
            }
            .sheet(item: $editing) { app in
                AppEditorView(original: app,
                              peers: model.snapshot.peers,
                              defaultPeer: app.peerNode)
                    .environmentObject(model)
            }
        }
    }

    private func row(_ app: ForwardRuntime) -> some View {
        HStack(spacing: 14) {
            // Left: local port block
            VStack(spacing: 2) {
                Text(":\(app.srcPort)")
                    .font(.system(size: 15, weight: .bold, design: .monospaced))
                    .foregroundStyle(app.enabled ? .white : .white.opacity(0.35))
                Text(L10n.s("本机", "local"))
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.white.opacity(0.35))
            }
            .frame(width: 66, height: 46)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color.white.opacity(app.enabled ? 0.07 : 0.03))
            )

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(app.appName.isEmpty ? app.peerNode : app.appName)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                    ProtocolBadge(name: app.protocolName)
                }
                HStack(spacing: 5) {
                    Text(app.peerNode)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.5))
                        .lineLimit(1)
                    Image(systemName: "arrow.right")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.white.opacity(0.28))
                    Text("\(app.dstHost):\(app.dstPort)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.5))
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            VStack(alignment: .trailing, spacing: 4) {
                StatusPill(text: stateLabel(app),
                           color: stateColor(app),
                           pulsing: app.active)
                if !app.linkMode.isEmpty {
                    Text(app.linkModeLabel)
                        .font(.system(size: 9))
                        .foregroundStyle(.white.opacity(0.35))
                }
            }
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 14)
        .glassCard(padding: 0, radius: 18)
        .opacity(app.enabled ? 1 : 0.6)
    }

    private func stateLabel(_ app: ForwardRuntime) -> String {
        if !app.enabled { return L10n.s("已停用", "Off") }
        if app.active { return app.isRelayed ? L10n.s("中转", "Relay") : L10n.s("直连", "Direct") }
        if !app.error.isEmpty { return L10n.s("异常", "Error") }
        return L10n.s("等待", "Idle")
    }

    private func stateColor(_ app: ForwardRuntime) -> Color {
        if !app.enabled { return Theme.offline }
        if app.active { return app.isRelayed ? Theme.relay : Theme.online }
        if !app.error.isEmpty { return Theme.danger }
        return Theme.offline
    }

    private func edit(_ app: ForwardRuntime) {
        editing = ForwardApp(appName: app.appName,
                             peerNode: app.peerNode,
                             protocolName: app.protocolName,
                             srcPort: app.srcPort,
                             dstHost: app.dstHost,
                             dstPort: app.dstPort,
                             whitelist: app.whitelist,
                             enabled: app.enabled,
                             forceRelay: app.forceRelay)
    }
}
