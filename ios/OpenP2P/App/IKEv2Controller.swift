import Foundation
import NetworkExtension
import Security
import Combine
import os

/// IKEv2 "personal VPN" client.
///
/// Why this exists: `NEPacketTunnelProvider` lives in an app extension, and an
/// app extension needs its own App ID and provisioning profile. A certificate
/// that covers a single App ID therefore cannot run it. Personal VPN is a
/// different mechanism: the tunnel is terminated by the system's built-in IKEv2
/// stack, the app only *configures* it, so it needs no extension at all — just
/// `com.apple.developer.networking.vpn.api` in the app's own entitlements (which
/// a Network Extensions profile already carries).
///
/// What it costs: the phone tunnels to one IKEv2 endpoint, so traffic to the
/// openp2p virtual network goes through that endpoint instead of peer-to-peer.
@MainActor
final class IKEv2Controller: NSObject, ObservableObject {

    /// Everything except the pre-shared key, which lives in the keychain.
    struct Settings: Codable, Hashable {
        var server: String = ""
        var remoteIdentifier: String = ""
        var localIdentifier: String = ""
        var mtu: Int = 1400

        var isConfigured: Bool {
            !server.trimmingCharacters(in: .whitespaces).isEmpty
        }
    }

    @Published private(set) var status: NEVPNStatus = .invalid
    @Published private(set) var lastError: String?

    private var manager: NEVPNManager?
    private static let pskService = "cn.openp2p.ios.ikev2.psk"
    private static let pskValueService = "cn.openp2p.ios.ikev2.psk.value"

    /// Persists the PSK so it survives an app restart. Kept in the keychain
    /// (AfterFirstUnlock, this device only) rather than a JSON file.
    static func savePSKValue(_ psk: String, account: String) {
        guard let data = psk.data(using: .utf8) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: pskValueService,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    static func loadPSKValue(account: String) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: pskValueService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let psk = String(data: data, encoding: .utf8) else { return "" }
        return psk
    }

    var isConnected: Bool { status == .connected || status == .reasserting }

    var statusLabel: String {
        switch status {
        case .connected: return L10n.s("IKEv2 已连接", "IKEv2 connected")
        case .connecting: return L10n.s("IKEv2 连接中", "IKEv2 connecting")
        case .reasserting: return L10n.s("IKEv2 重连中", "IKEv2 reconnecting")
        case .disconnecting: return L10n.s("IKEv2 断开中", "IKEv2 disconnecting")
        case .disconnected: return L10n.s("IKEv2 未连接", "IKEv2 disconnected")
        case .invalid: return L10n.s("IKEv2 未配置", "IKEv2 not configured")
        @unknown default: return L10n.s("IKEv2 未知", "IKEv2 unknown")
        }
    }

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

    private var cancellables: Set<AnyCancellable> = []

    // MARK: - Keychain (PSK)

    private func storePSK(_ psk: String, account: String) throws -> Data {
        guard let data = psk.data(using: .utf8) else {
            throw NSError(domain: "openp2p", code: 30,
                          userInfo: [NSLocalizedDescriptionKey: "PSK 编码失败"])
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.pskService,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        add[kSecReturnPersistentRef as String] = true

        var result: CFTypeRef?
        let status = SecItemAdd(add as CFDictionary, &result)
        guard status == errSecSuccess, let ref = result as? Data else {
            throw NSError(domain: "openp2p", code: 31,
                          userInfo: [NSLocalizedDescriptionKey: "PSK 保存失败 (\(status))"])
        }
        return ref
    }

    // MARK: - Public API

    func refresh() async {
        manager = NEVPNManager.shared()
        do { try await manager?.loadFromPreferences() } catch { lastError = error.localizedDescription }
        status = manager?.connection.status ?? .invalid
    }

    func connect(settings: Settings, psk: String) async {
        guard settings.isConfigured else {
            lastError = L10n.s("请先填写 IKEv2 服务器地址", "Server address is required")
            return
        }
        lastError = nil
        do {
            let manager = NEVPNManager.shared()
            try await manager.loadFromPreferences()

            let proto = NEVPNProtocolIKEv2()
            proto.serverAddress = settings.server.trimmingCharacters(in: .whitespaces)
            proto.remoteIdentifier = settings.remoteIdentifier.isEmpty
                ? proto.serverAddress : settings.remoteIdentifier
            if !settings.localIdentifier.isEmpty {
                proto.localIdentifier = settings.localIdentifier
            }
            proto.authenticationMethod = .sharedSecret
            proto.sharedSecretReference = try storePSK(psk, account: proto.serverAddress ?? "ikev2")
            // Plain IKEv2 + NAT-T; no child SA rekey tricks needed for a home box.
            proto.useExtendedAuthentication = false
            proto.disconnectOnSleep = false
            proto.deadPeerDetectionRate = .medium
            proto.mtu = max(1200, min(settings.mtu, 1500))

            manager.protocolConfiguration = proto
            manager.localizedDescription = "OpenP2P IKEv2"
            manager.isEnabled = true
            manager.isOnDemandEnabled = false

            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
            self.manager = manager
            try manager.connection.startVPNTunnel()
            status = manager.connection.status
            Log.app.info("IKEv2 connect requested for \(settings.server, privacy: .public)")
        } catch {
            lastError = IKEv2Controller.describe(error)
            Log.app.error("IKEv2 connect failed: \(self.lastError ?? "", privacy: .public)")
        }
    }

    /// NEVPNError codes are opaque; map the three that actually happen here.
    static func describe(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == NEVPNErrorDomain {
            switch ns.code {
            case NEVPNError.configurationInvalid.rawValue:
                return L10n.s("VPN 配置无效（NEVPNError 1）：签名缺少 com.apple.developer.networking.vpn.api (allow-vpn)",
                              "Invalid VPN configuration (NEVPNError 1): the signature lacks allow-vpn")
            case NEVPNError.configurationDisabled.rawValue:
                return L10n.s("VPN 配置被禁用（NEVPNError 2）：在系统设置 → VPN 里允许该配置，或重新安装 App",
                              "VPN configuration disabled (NEVPNError 2)")
            case NEVPNError.connectionFailed.rawValue:
                return L10n.s("连接失败（NEVPNError 3）：网关未响应，检查服务器地址与 UDP 500/4500",
                              "Connection failed (NEVPNError 3): gateway did not answer")
            default:
                break
            }
        }
        return "\(ns.domain) \(ns.code): \(ns.localizedDescription)"
    }

    func disconnect() async {
        manager?.connection.stopVPNTunnel()
        status = manager?.connection.status ?? .disconnected
    }
}
