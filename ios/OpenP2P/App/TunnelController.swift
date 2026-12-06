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
    @Published private(set) var lastError: String?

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

    func refresh() async {
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            manager = managers.first
            status = manager?.connection.status ?? .disconnected
        } catch {
            lastError = error.localizedDescription
            status = .invalid
        }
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
        do {
            let manager = try await installManager(profile: profile, token: token)
            self.manager = manager
            try manager.connection.startVPNTunnel()
            status = manager.connection.status
        } catch {
            // Missing entitlement / user denied the VPN profile lands here.
            lastError = error.localizedDescription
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
        let manager = existing.first ?? NETunnelProviderManager()

        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = AppGroup.tunnelBundleIdentifier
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
}
