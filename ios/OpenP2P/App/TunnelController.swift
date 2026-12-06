import Foundation
import NetworkExtension
import Combine

/// Owns the `NETunnelProviderManager` lifecycle and the provider message
/// channel. Everything user-facing goes through here; no view touches
/// NetworkExtension directly.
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

    func connect(profile: Profile) async {
        guard profile.isConfigured else {
            lastError = L10n.s("请先填写 Token 与节点名", "Token and node name are required")
            return
        }
        lastError = nil
        do {
            let manager = try await installManager(profile: profile)
            self.manager = manager
            manager.connection.startVPNTunnel()
            status = manager.connection.status
        } catch {
            // Missing entitlement / user denied the VPN profile ends up here.
            lastError = error.localizedDescription
        }
    }

    func disconnect() async {
        manager?.connection.stopVPNTunnel()
        try? await Task.sleep(nanoseconds: 300_000_000)
        status = manager?.connection.status ?? .disconnected
    }

    /// Reinstall the provider configuration without changing connection state.
    /// Used when the active profile's token or node name was edited.
    func updateConfiguration(profile: Profile) async throws {
        _ = try await installManager(profile: profile)
    }

    private func installManager(profile: Profile) async throws -> NETunnelProviderManager {
        let existing = try await NETunnelProviderManager.loadAllFromPreferences()
        let manager = existing.first ?? NETunnelProviderManager()

        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = AppGroup.tunnelBundleIdentifier
        proto.serverAddress = profile.serverHost
        proto.username = profile.nodeName
        proto.providerConfiguration = ["config": try Self.configString(profile: profile)]

        manager.protocolConfiguration = proto
        manager.localizedDescription = "OpenP2P · \(profile.name)"
        manager.isEnabled = true
        manager.onDemandRules = []
        manager.isOnDemandEnabled = false

        try await manager.saveToPreferences()
        try await manager.loadFromPreferences()
        return manager
    }

    static func configString(profile: Profile) throws -> String {
        let config = TunnelConfig(
            profileID: profile.id,
            baseDir: AppGroup.profileDirectory(profile.id).path,
            token: profile.token.trimmingCharacters(in: .whitespacesAndNewlines),
            nodeName: profile.nodeName,
            serverHost: profile.serverHost,
            serverPort: profile.serverPort,
            shareBandwidth: profile.shareBandwidth,
            logLevel: profile.logLevel)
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

    func decode<T: Decodable>(_ type: T.Type, from data: Data?) -> T? {
        guard let data else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
