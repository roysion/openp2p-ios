import Foundation
import NetworkExtension
import os

/// The network extension that hosts the openp2p Go core on iOS.
///
/// Responsibilities:
///  * boot the core with the profile's token,
///  * translate the SDWAN membership push into `NEPacketTunnelNetworkSettings`,
///  * pump packets between `NEPacketTunnelFlow` and the Go core,
///  * publish a status snapshot for the app to render,
///  * accept control commands from the app while running.
///
/// The Go core keeps its own `config.json` in the profile directory, so port
/// forwards survive a tunnel restart without the app pushing them back.
final class PacketTunnelProvider: NEPacketTunnelProvider {

    private let bridge = GoBridge.shared
    private var tunnelConfig: TunnelConfig?

    private var running = false
    private let flowToGoQueue = DispatchQueue(label: "cn.openp2p.ios.pump.flow2go", qos: .userInitiated)
    private let goToFlowQueue = DispatchQueue(label: "cn.openp2p.ios.pump.go2flow", qos: .userInitiated)
    private let configQueue = DispatchQueue(label: "cn.openp2p.ios.config", qos: .utility)
    // Settings are applied on their own serial queue: the membership watch loop
    // blocks on a Go channel, so dispatching back onto configQueue would deadlock.
    private let settingsQueue = DispatchQueue(label: "cn.openp2p.ios.settings", qos: .utility)
    private let statusQueue = DispatchQueue(label: "cn.openp2p.ios.status", qos: .utility)

    private var lastAppliedSignature = ""
    private var currentRoutes: [String] = []
    private var currentMTU = 1420
    private var currentIPv6: String?
    private var currentIPv6Prefix: String?
    private var currentIPv4: String?
    private var networkSettingsApplied = false

    // MARK: - Tunnel lifecycle

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        let raw: [String: Any]
        if let providerConfig = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration {
            raw = providerConfig
        } else if let options {
            raw = (options as? [String: Any]) ?? [:]
        } else {
            raw = [:]
        }

        guard let config = PacketTunnelProvider.decodeConfig(raw) else {
            completionHandler(NEPacketTunnelProviderConfigError.missingConfiguration)
            return
        }
        tunnelConfig = config
        running = true
        Log.tunnel.info("startTunnel profile=\(config.profileID.uuidString, privacy: .public) node=\(config.nodeName, privacy: .public)")

        do {
            try bridge.start(config: config)
        } catch {
            running = false
            Log.tunnel.error("go core start failed: \(error.localizedDescription, privacy: .public)")
            completionHandler(error)
            return
        }

        if config.serverHost != Profile.defaultServerHost || config.serverPort != Profile.defaultServerPort {
            try? bridge.setServer(host: config.serverHost, port: config.serverPort)
        }

        applyQueuedCommands(profileID: config.profileID)

        // Bring the interface up. If the account has an SDWAN membership the
        // first push usually lands within a second; otherwise fall back to a
        // route-less interface so loopback port forwards still work.
        let firstPush = bridge.waitSDWANConfig(timeoutMs: 6000)
        applySettings(push: firstPush) { [weak self] error in
            guard let self else { return }
            if let error {
                Log.tunnel.error("initial tunnel settings failed: \(error.localizedDescription, privacy: .public)")
            }
            self.applyIPv6TranslationIfNeeded()
            self.startPumps()
            self.startLoops()
            completionHandler(nil)
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        Log.tunnel.info("stopTunnel reason=\(reason.rawValue, privacy: .public)")
        running = false
        bridge.stop()
        publishStatus()
        completionHandler()
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        let reply = handle(command: messageData)
        completionHandler?(reply)
    }

    override func sleep(completionHandler: @escaping () -> Void) {
        // The OS may kill the extension while the device sleeps; keep the core
        // running so the websocket re-establishes on wake.
        completionHandler()
    }

    override func wake() {
        publishStatus()
    }

    // MARK: - Configuration

    private static func decodeConfig(_ raw: [String: Any]) -> TunnelConfig? {
        if let jsonString = raw["config"] as? String,
           let data = jsonString.data(using: .utf8),
           let config = try? JSONDecoder().decode(TunnelConfig.self, from: data) {
            return config
        }
        // Tolerate the flat dictionary form as a fallback.
        guard let id = raw["profileID"] as? String, let uuid = UUID(uuidString: id),
              let nodeName = raw["nodeName"] as? String,
              let token = raw["token"] as? String,
              let baseDir = raw["baseDir"] as? String else { return nil }
        return TunnelConfig(profileID: uuid,
                            baseDir: baseDir,
                            token: token,
                            nodeName: nodeName,
                            serverHost: raw["serverHost"] as? String ?? Profile.defaultServerHost,
                            serverPort: raw["serverPort"] as? Int ?? Profile.defaultServerPort,
                            shareBandwidth: raw["shareBandwidth"] as? Int ?? 10,
                            logLevel: raw["logLevel"] as? Int ?? 1,
                            ipv6Translation: raw["ipv6Translation"] as? Bool)
    }

    /// Apply an SDWAN push to the tunnel interface. Runs on `settingsQueue`.
    private func applySettings(push: String, completion: @escaping (Error?) -> Void) {
        settingsQueue.async { [weak self] in
            guard let self, self.running else { completion(nil); return }
            let nodeName = self.tunnelConfig?.nodeName ?? ""

            if push.isEmpty {
                guard !self.networkSettingsApplied else { completion(nil); return }
                let fallback = TunnelNetworking.fallbackSettings(mtu: self.currentMTU)
                self.setTunnelNetworkSettings(fallback) { error in
                    if error == nil {
                        self.networkSettingsApplied = true
                        self.lastAppliedSignature = "fallback"
                    }
                    completion(error)
                }
                return
            }

            do {
                let result = try TunnelNetworking.build(json: push, nodeName: nodeName)
                let signature = "\(result.virtualIPv4)|\(result.includedRoutes.joined(separator: ","))|\(result.config.mtu ?? 1420)"
                guard signature != self.lastAppliedSignature else { completion(nil); return }

                self.setTunnelNetworkSettings(result.settings) { error in
                    if error == nil {
                        self.lastAppliedSignature = signature
                        self.currentRoutes = result.includedRoutes
                        self.currentMTU = result.config.mtu ?? self.currentMTU
                        self.currentIPv6 = result.virtualIPv6
                        self.currentIPv6Prefix = result.virtualIPv6Prefix
                        self.currentIPv4 = result.virtualIPv4
                        self.networkSettingsApplied = true
                        Log.tunnel.info("tunnel up virtualIP=\(result.virtualIPv4, privacy: .public) routes=\(result.includedRoutes.joined(separator: ","), privacy: .public)")
                    }
                    completion(error)
                }
            } catch {
                Log.tunnel.error("build settings failed: \(error.localizedDescription, privacy: .public)")
                // A stale or malformed push must not leave the extension without
                // an interface: fall back once, then keep going.
                if !self.networkSettingsApplied {
                    self.setTunnelNetworkSettings(TunnelNetworking.fallbackSettings(mtu: self.currentMTU)) { fallbackError in
                        self.networkSettingsApplied = fallbackError == nil
                        completion(fallbackError ?? error)
                    }
                } else {
                    completion(error)
                }
            }
        }
    }

    // MARK: - Pumps

    private func startPumps() {
        readFromTunnel()
        writeToTunnel()
    }

    /// Tunnel -> core.
    private func readFromTunnel() {
        guard running else { return }
        packetFlow.readPackets { [weak self] packets, _ in
            guard let self, self.running else { return }
            autoreleasepool {
                for packet in packets where !packet.isEmpty {
                    _ = self.bridge.writePacket(packet)
                }
            }
            self.readFromTunnel()
        }
    }

    /// Core -> tunnel.
    private func writeToTunnel() {
        goToFlowQueue.async { [weak self] in
            guard let self else { return }
            while self.running {
                autoreleasepool {
                    guard let packet = self.bridge.readPacket(timeoutMs: 400), !packet.isEmpty else { return }
                    let proto: Int32 = packet.first.map { $0 >> 4 == 4 ? AF_INET : AF_INET6 } ?? AF_INET
                    self.packetFlow.writePackets([packet], withProtocols: [NSNumber(value: proto)])
                }
            }
        }
    }

    // MARK: - Background loops

    private func startLoops() {
        // Membership refreshes: block on the Go side, re-apply on change.
        configQueue.async { [weak self] in
            while let self, self.running {
                let push = self.bridge.waitSDWANConfig(timeoutMs: 3000)
                if !push.isEmpty {
                    self.applySettings(push: push) { _ in }
                }
            }
        }
        // Status snapshot for the app UI.
        statusQueue.async { [weak self] in
            while let self, self.running {
                self.publishStatus()
                Thread.sleep(forTimeInterval: 2)
            }
        }
    }

    /// Turns NAT46 on when the profile asked for it. Safe to call repeatedly.
    private func applyIPv6TranslationIfNeeded() {
        guard let tunnelConfig, tunnelConfig.ipv6Translation == true else { return }
        guard let prefix = currentIPv6Prefix, let local = currentIPv4 else {
            Log.tunnel.info("nat46 requested but the tunnel has no ULA/virtual IP yet")
            return
        }
        do {
            try bridge.setIPv6Translation(enabled: true, prefix: prefix, localIPv4: local)
            Log.tunnel.info("nat46 enabled \(prefix, privacy: .public) local=\(local, privacy: .public)")
        } catch {
            Log.tunnel.error("nat46 enable failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func publishStatus() {
        guard let tunnelConfig else { return }
        var snapshot = bridge.status()
        // The core reports the node name it logged in with; before the first
        // status reply the app still needs something to render.
        if snapshot.node.isEmpty { snapshot.node = tunnelConfig.nodeName }
        snapshot.virtualIPv6 = currentIPv6
        AppGroup.write(snapshot, to: AppGroup.statusURL(tunnelConfig.profileID))
    }

    // MARK: - App commands

    private func applyQueuedCommands(profileID: UUID) {
        let queued = CommandQueue.load(profileID)
        guard !queued.isEmpty else { return }
        Log.tunnel.info("applying \(queued.count, privacy: .public) queued commands")
        for command in queued {
            _ = perform(command: command)
        }
        CommandQueue.clear(profileID)
    }

    private func handle(command data: Data) -> Data? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let action = object["action"] as? String else {
            return errorReply("bad command")
        }
        let payload: [String: String] = (object["payload"] as? [String: String]) ?? [:]

        switch action {
        case "status":
            return jsonData(bridge.status())
        case "apps":
            return jsonData(bridge.apps())
        case "log":
            let limit = Int(payload["maxBytes"] ?? "") ?? 96 * 1024
            return errorlessReply(["log": bridge.logTail(maxBytes: limit)])
        case "addApp":
            guard let raw = payload["json"], let app = PacketTunnelProvider.decodeForward(raw) else {
                return errorReply("bad app payload")
            }
            do {
                try bridge.addApp(app)
                return errorlessReply(["ok": "1"])
            } catch {
                return errorReply(error.localizedDescription)
            }
        case "deleteApp":
            bridge.deleteApp(protocolName: payload["protocol"] ?? "tcp",
                             srcPort: Int(payload["srcPort"] ?? "") ?? 0)
            return errorlessReply(["ok": "1"])
        case "setEnabled":
            bridge.setEnabled(protocolName: payload["protocol"] ?? "tcp",
                              srcPort: Int(payload["srcPort"] ?? "") ?? 0,
                              enabled: (payload["enabled"] ?? "1") == "1")
            return errorlessReply(["ok": "1"])
        case "setNodeName":
            do {
                try bridge.setNodeName(payload["name"] ?? "")
                return errorlessReply(["ok": "1"])
            } catch {
                return errorReply(error.localizedDescription)
            }
        case "setIPv6Translate":
            let enabled = (payload["enabled"] ?? "0") == "1"
            guard let prefix = currentIPv6Prefix, let local = currentIPv4 else {
                return errorReply("隧道尚未拿到 ULA / 虚拟 IP")
            }
            do {
                try bridge.setIPv6Translation(enabled: enabled, prefix: prefix, localIPv4: local)
                return errorlessReply(["ok": "1"])
            } catch {
                return errorReply(error.localizedDescription)
            }
        case "setShareBandwidth":
            do {
                try bridge.setShareBandwidth(Int(payload["mbps"] ?? "") ?? 0)
                return errorlessReply(["ok": "1"])
            } catch {
                return errorReply(error.localizedDescription)
            }
        default:
            return errorReply("unknown action")
        }
    }

    private func perform(command: QueuedCommand) -> Data? {
        let object: [String: Any] = ["action": command.action, "payload": command.payload]
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return handle(command: data)
    }

    private static func decodeForward(_ raw: String) -> ForwardApp? {
        guard let data = raw.data(using: .utf8) else { return nil }
        if let app = try? JSONDecoder().decode(ForwardApp.self, from: data) { return app }
        // Accept the core's own key style as well.
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func str(_ key: String) -> String? { obj[key] as? String }
        func int(_ key: String) -> Int? { obj[key] as? Int }
        guard let peer = str("peerNode") ?? str("PeerNode"),
              let srcPort = int("srcPort") ?? int("SrcPort") else { return nil }
        return ForwardApp(appName: str("appName") ?? str("AppName") ?? "",
                          peerNode: peer,
                          protocolName: str("protocol") ?? str("Protocol") ?? "tcp",
                          srcPort: srcPort,
                          dstHost: str("dstHost") ?? str("DstHost") ?? "127.0.0.1",
                          dstPort: int("dstPort") ?? int("DstPort") ?? srcPort,
                          whitelist: str("whitelist") ?? str("Whitelist") ?? "127.0.0.1",
                          enabled: (obj["enabled"] as? Bool) ?? true,
                          forceRelay: (obj["forceRelay"] as? Bool) ?? false)
    }

    private func jsonData<T: Encodable>(_ value: T) -> Data? {
        try? JSONEncoder().encode(value)
    }

    private func errorlessReply(_ fields: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: fields)
    }

    private func errorReply(_ message: String) -> Data? {
        try? JSONSerialization.data(withJSONObject: ["error": message])
    }
}

enum NEPacketTunnelProviderConfigError: LocalizedError {
    case missingConfiguration

    var errorDescription: String? {
        switch self {
        case .missingConfiguration: return "缺少隧道配置，请在 App 内重新连接"
        }
    }
}
