import Foundation
import NetworkExtension
import Combine

/// Owns the `NETunnelProviderManager` lifecycle and the provider message
/// channel. Every view goes through here; no screen touches NetworkExtension
/// directly.
///
/// The node token is passed in per call and written into
/// `NETunnelProviderProtocol.providerConfiguration` — the system stores the VPN
/// profile in its own protected store, and the extension reads it from there.
/// This is the only way the extension ever sees the secret.
@MainActor
final class TunnelController: NSObject, ObservableObject {

    @Published private(set) var status: NEVPNStatus = .invalid
    /// Set by the calls in this file that can fail synchronously.
    @Published private(set) var lastError: String?
    /// Why the *extension* refused to stay up, read back from the shared
    /// diagnostics file. `startVPNTunnel` reports nothing when the provider
    /// fails after being launched, so this file is the only channel that
    /// explains a connect that turns into `.disconnected` two seconds later.
    @Published private(set) var lastFailure: String?

    private var manager: NETunnelProviderManager?
    private var cancellables: Set<AnyCancellable> = []

    override init() {
        super.init()
        NotificationCenter.default
            .publisher(for: .NEVPNStatusDidChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.status = self.manager?.connection.status ?? .invalid
            }
            .store(in: &cancellables)
    }

    var isActive: Bool {
        status == .connected || status == .reasserting || status == .connecting
    }

    var isConnected: Bool {
        status == .connected || status == .reasserting
    }

    var statusLabel: String {
        switch status {
        case .connected: return L10n.s("已连接", "Connected")
        case .connecting: return L10n.s("连接中", "Connecting")
        case .reasserting: return L10n.s("重连中", "Reconnecting")
        case .disconnecting: return L10n.s("断开中", "Disconnecting")
        case .disconnected: return L10n.s("未连接", "Disconnected")
        case .invalid: return L10n.s("未配置", "Not configured")
        @unknown default: return L10n.s("未知", "Unknown")
        }
    }

    // MARK: - Preferences

    func refresh(profileID: UUID?) async {
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            manager = Self.matchingManager(in: managers)
            status = manager?.connection.status ?? .disconnected
            refreshFailure(profileID: profileID)
        } catch {
            lastError = error.localizedDescription
            status = .invalid
            TunnelDiagnostics.log("app", "loadAllFromPreferences failed: \(TunnelDiagnostics.describe(error))",
                                  profileID: profileID)
        }
    }

    /// Picks the manager that points at this app's extension. `loadAllFromPreferences`
    /// only returns packet-tunnel managers, but a leftover entry from an older
    /// build can point at a different `providerBundleIdentifier`; starting that
    /// one asks the system for an extension that is not in this bundle, and the
    /// connection dies without ever reaching our code.
    private static func matchingManager(in managers: [NETunnelProviderManager]) -> NETunnelProviderManager? {
        let wanted = AppGroup.tunnelBundleIdentifier
        let matching = managers.filter {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == wanted
        }
        return matching.first ?? managers.first
    }

    /// Reloads the extension's own failure note. Cheap enough to poll from the
    /// two-second status tick, and polling is what makes it show up without any
    /// help from NetworkExtension.
    func refreshFailure(profileID: UUID?) {
        guard let profileID else { return }
        let failure = TunnelDiagnostics.lastFailure(profileID: profileID)
        if failure != lastFailure { lastFailure = failure }
    }

    // MARK: - Start / stop

    func connect(profile: Profile, token: String) async {
        guard profile.nodeName.count >= Profile.minNodeNameLength else {
            lastError = L10n.s("节点名至少 8 个字符", "Node name needs at least 8 characters")
            return
        }
        guard !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            lastError = L10n.s("请先填写 Token", "Token is required")
            return
        }
        lastError = nil
        // The previous attempt's verdict does not describe this one.
        TunnelDiagnostics.clearFailure(profileID: profile.id)
        lastFailure = nil
        TunnelDiagnostics.log("app", "connect requested profile=\(profile.id.uuidString) node=\(profile.nodeName) "
                              + "extension=\(AppGroup.tunnelBundleIdentifier) "
                              + "appGroup=\(AppGroup.hasContainer ? "ok" : "NIL")",
                              profileID: profile.id)
        do {
            let manager = try await installManager(profile: profile, token: token)
            self.manager = manager
            TunnelDiagnostics.log("app", "starting tunnel", profileID: profile.id)
            try manager.connection.startVPNTunnel()
            status = manager.connection.status
            TunnelDiagnostics.log("app", "startVPNTunnel returned, status=\(Self.statusName(status))",
                                  profileID: profile.id)
            verifyExtensionLaunched(profileID: profile.id)
        } catch {
            let text = Self.describe(error)
            lastError = text
            TunnelDiagnostics.log("app", "FATAL startVPNTunnel threw: \(text)", profileID: profile.id)
            TunnelDiagnostics.recordFailure("启动失败: \(text)", profileID: profile.id)
        }
    }

    /// `startVPNTunnel` succeeds even when the provider never runs: the system
    /// launches the extension, it crashes on load, and the status slides from
    /// `.connecting` to `.disconnected` without a single callback. The trace can
    /// tell those apart - the app already wrote its own line, so the absence of
    /// an `enter` line from the extension means our code never executed.
    private func verifyExtensionLaunched(profileID: UUID) {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard let self else { return }
            guard self.status == .disconnected || self.status == .invalid else {
                self.refreshFailure(profileID: profileID)
                return
            }
            let trace = TunnelDiagnostics.tail(profileID: profileID, maxBytes: 16 * 1024)
            if !trace.contains("startTunnel enter") {
                let text = "扩展没有启动：诊断里没有 startTunnel 记录。可能是扩展签名/嵌入异常，或系统在启动前就杀掉了它"
                TunnelDiagnostics.log("app", "FATAL \(text)", profileID: profileID)
                TunnelDiagnostics.recordFailure(text, profileID: profileID)
            }
            self.refreshFailure(profileID: profileID)
        }
    }

    /// Re-applies the saved on-demand rules without touching the tunnel state.
    func applyOnDemandRules() async {
        guard let manager else { return }
        let config = OnDemandConfig.load()
        manager.onDemandRules = config.rules()
        manager.isOnDemandEnabled = config.isEnabled
        try? await manager.saveToPreferences()
    }

    func disconnect() async {
        manager?.connection.stopVPNTunnel()
        try? await Task.sleep(nanoseconds: 300_000_000)
        status = manager?.connection.status ?? .disconnected
    }

    /// Reinstall the provider configuration without changing connection state.
    /// Used when the active profile's node name or server changed.
    func updateConfiguration(profile: Profile, token: String) async throws {
        _ = try await installManager(profile: profile, token: token)
    }

    private func installManager(profile: Profile, token: String) async throws -> NETunnelProviderManager {
        let existing = try await NETunnelProviderManager.loadAllFromPreferences()
        let wanted = AppGroup.tunnelBundleIdentifier
        let ours = existing.filter {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == wanted
        }
        // Keep exactly one of our own configurations; a second one is what made
        // the system raise two VPN rows and pick the dead one. Disabling beats
        // deleting: the leftover is inert and the user can still see it in
        // Settings, which is less surprising than a row that vanishes.
        for duplicate in ours.dropFirst() {
            duplicate.isEnabled = false
            try? await duplicate.saveToPreferences()
        }
        let manager = ours.first ?? NETunnelProviderManager()

        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = wanted
        proto.serverAddress = profile.serverHost
        proto.username = profile.nodeName
        proto.providerConfiguration = ["config": try Self.configString(profile: profile, token: token)]

        manager.protocolConfiguration = proto
        manager.localizedDescription = "OpenP2P · \(profile.name)"
        manager.isEnabled = true

        // On-demand rules are app-side only: the extension never sees them.
        let onDemand = OnDemandConfig.load()
        manager.onDemandRules = onDemand.rules()
        manager.isOnDemandEnabled = onDemand.isEnabled

        try await manager.saveToPreferences()
        try await manager.loadFromPreferences()
        TunnelDiagnostics.log("app", "preferences saved (reused=\(ours.first != nil))", profileID: profile.id)
        return manager
    }

    static func configString(profile: Profile, token: String) throws -> String {
        let config = TunnelConfig(
            profileID: profile.id,
            baseDir: AppGroup.profileDirectory(profile.id).path,
            token: token.trimmingCharacters(in: .whitespacesAndNewlines),
            nodeName: profile.nodeName,
            serverHost: profile.serverHost,
            serverPort: profile.serverPort,
            shareBandwidth: profile.shareBandwidth,
            logLevel: profile.logLevel,
            ipv6Translation: profile.ipv6Translation)
        let data = try JSONEncoder().encode(config)
        guard let text = String(data: data, encoding: .utf8) else {
            throw NSError(domain: "openp2p", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "配置编码失败"])
        }
        return text
    }

    // MARK: - Provider messages

    /// Send one command to the running extension. Returns nil when the tunnel
    /// is not up (caller should queue instead).
    func send(action: String, payload: [String: String] = [:]) async -> Data? {
        guard let session = manager?.connection as? NETunnelProviderSession, isConnected else {
            return nil
        }
        let body: [String: Any] = ["action": action, "payload": payload]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        return await withCheckedContinuation { continuation in
            do {
                try session.sendProviderMessage(data) { reply in
                    continuation.resume(returning: reply)
                }
            } catch {
                continuation.resume(returning: nil)
            }
        }
    }

    // MARK: - Error text

    /// `NEVPNError` has five cases and the raw message is unhelpful; spell out
    /// what each one means, because they need different fixes.
    static func describe(_ error: Error) -> String {
        let ns = error as NSError
        var text = "\(ns.localizedDescription) (\(ns.domain) \(ns.code))"
        // Matched by domain string and raw code: the numeric values are the
        // documented NEVPNError order and do not depend on how a given SDK names
        // the Swift cases.
        if ns.domain == "NEVPNErrorDomain" {
            switch ns.code {
            case 1: text += " — VPN 配置无效（描述文件 / 扩展没被系统接受）"
            case 2: text += " — VPN 配置被禁用"
            case 3: text += " — 系统没能建立连接（扩展很可能启动即退出）"
            case 4: text += " — VPN 配置过期，需要重新保存"
            case 5: text += " — 读写 VPN 配置失败"
            case 6: text += " — 未知配置错误"
            default: break
            }
        }
        return text
    }

    static func statusName(_ status: NEVPNStatus) -> String {
        switch status {
        case .invalid: return "invalid"
        case .disconnected: return "disconnected"
        case .connecting: return "connecting"
        case .connected: return "connected"
        case .reasserting: return "reasserting"
        case .disconnecting: return "disconnecting"
        @unknown default: return "unknown(\(status.rawValue))"
        }
    }
}
