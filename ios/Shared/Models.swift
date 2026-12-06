import Foundation

/// Shared, Codable description of one openp2p account/network binding.
///
/// A profile maps 1:1 to a token plus node name. Everything the Go core needs
/// to log in lives here; the token is the only secret and it is stored in the
/// App Group container, never in UserDefaults.
struct Profile: Codable, Identifiable, Hashable {
    var id: UUID
    var name: String
    var nodeName: String
    var token: String
    var serverHost: String
    var serverPort: Int
    var shareBandwidth: Int
    var logLevel: Int

    static let defaultServerHost = "api.openp2p.cn"
    static let defaultServerPort = 27183

    init(id: UUID = UUID(),
         name: String,
         nodeName: String,
         token: String,
         serverHost: String = Profile.defaultServerHost,
         serverPort: Int = Profile.defaultServerPort,
         shareBandwidth: Int = 10,
         logLevel: Int = 1) {
        self.id = id
        self.name = name
        self.nodeName = nodeName
        self.token = token
        self.serverHost = serverHost
        self.serverPort = serverPort
        self.shareBandwidth = shareBandwidth
        self.logLevel = logLevel
    }

    var isConfigured: Bool {
        !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && nodeName.count >= Profile.minNodeNameLength
    }

    static let minNodeNameLength = 8

    /// Node names are unique identifiers inside a user's P2P network and are
    /// computed into a crc64 ID, so keep them to a safe readable alphabet.
    static func sanitizedNodeName(_ raw: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        let mapped = raw.map { allowed.contains($0) ? $0 : "-" }
        var name = String(mapped)
        while name.contains("--") { name = name.replacingOccurrences(of: "--", with: "-") }
        if name.count < minNodeNameLength {
            name += "-ios"
        }
        if name.count > 31 {
            name = String(name.prefix(31))
        }
        return name
    }

    /// A sane default node name for this device, e.g. `iPhone-15-Pro-ios`.
    static func suggestedNodeName() -> String {
        let host = Host.current().localizedName ?? "iPhone"
        return sanitizedNodeName(host)
    }

    func jsonDictionary() -> [String: Any] {
        [
            "id": id.uuidString,
            "name": name,
            "nodeName": nodeName,
            "token": token,
            "serverHost": serverHost,
            "serverPort": serverPort,
            "shareBandwidth": shareBandwidth,
            "logLevel": logLevel,
        ]
    }
}

/// A port forward as edited in the app and stored in the Go core.
struct ForwardApp: Codable, Identifiable, Hashable {
    var appName: String
    var peerNode: String
    var protocolName: String     // "tcp" | "udp"
    var srcPort: Int
    var dstHost: String
    var dstPort: Int
    var whitelist: String
    var enabled: Bool
    var forceRelay: Bool

    var id: String { "\(protocolName)-\(srcPort)" }

    init(appName: String = "",
         peerNode: String,
         protocolName: String = "tcp",
         srcPort: Int,
         dstHost: String = "127.0.0.1",
         dstPort: Int,
         whitelist: String = "127.0.0.1",
         enabled: Bool = true,
         forceRelay: Bool = false) {
        self.appName = appName
        self.peerNode = peerNode
        self.protocolName = protocolName
        self.srcPort = srcPort
        self.dstHost = dstHost
        self.dstPort = dstPort
        self.whitelist = whitelist
        self.enabled = enabled
        self.forceRelay = forceRelay
    }

    var displayName: String {
        appName.isEmpty ? "\(peerNode):\(dstPort)" : appName
    }

    /// The JSON shape the Go core accepts in `AddApp`.
    func coreJSON() -> [String: Any] {
        [
            "AppName": appName,
            "Protocol": protocolName,
            "SrcPort": srcPort,
            "PeerNode": peerNode,
            "DstHost": dstHost,
            "DstPort": dstPort,
            "Whitelist": whitelist,
            "ForceRelay": forceRelay ? 1 : 0,
            "Enabled": enabled ? 1 : 0,
        ]
    }
}

/// Live state of a forward, decoded from the core's `AppsJSON`.
struct ForwardRuntime: Codable, Hashable, Identifiable {
    var appName: String
    var protocolName: String
    var srcPort: Int
    var peerNode: String
    var dstHost: String
    var dstPort: Int
    var whitelist: String
    var enabled: Bool
    var forceRelay: Bool
    var relayNode: String
    var linkMode: String
    var relayMode: String
    var active: Bool
    var error: String
    var connectTime: String
    var retryTime: String
    var peerNatType: Int
    var peerIP: String

    var id: String { "\(protocolName)-\(srcPort)" }
    var isRelayed: Bool { relayMode == "private" || relayMode == "public" }
    var linkModeLabel: String {
        switch linkMode {
        case "udppunch": return "UDP 打洞"
        case "tcppunch": return "TCP 打洞"
        case "ipv4": return "IPv4 直连"
        case "ipv6", "tcp6", "udp6": return "IPv6 直连"
        case "tcp4", "udp4": return "IPv4 直连"
        case "intranet": return "内网直连"
        default: return linkMode.isEmpty ? "未连接" : linkMode
        }
    }

    enum CodingKeys: String, CodingKey {
        case appName
        case protocolName = "protocol"
        case srcPort, peerNode, dstHost, dstPort
        case whitelist, enabled, forceRelay, relayNode, linkMode, relayMode
        case active, error, connectTime, retryTime, peerNatType, peerIP
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        appName = (try? c.decode(String.self, forKey: .appName)) ?? ""
        protocolName = (try? c.decode(String.self, forKey: .protocolName)) ?? "tcp"
        srcPort = (try? c.decode(Int.self, forKey: .srcPort)) ?? 0
        peerNode = (try? c.decode(String.self, forKey: .peerNode)) ?? ""
        dstHost = (try? c.decode(String.self, forKey: .dstHost)) ?? ""
        dstPort = (try? c.decode(Int.self, forKey: .dstPort)) ?? 0
        whitelist = (try? c.decode(String.self, forKey: .whitelist)) ?? ""
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? true
        forceRelay = (try? c.decode(Bool.self, forKey: .forceRelay)) ?? false
        relayNode = (try? c.decode(String.self, forKey: .relayNode)) ?? ""
        linkMode = (try? c.decode(String.self, forKey: .linkMode)) ?? ""
        relayMode = (try? c.decode(String.self, forKey: .relayMode)) ?? ""
        active = (try? c.decode(Bool.self, forKey: .active)) ?? false
        error = (try? c.decode(String.self, forKey: .error)) ?? ""
        connectTime = (try? c.decode(String.self, forKey: .connectTime)) ?? ""
        retryTime = (try? c.decode(String.self, forKey: .retryTime)) ?? ""
        peerNatType = (try? c.decode(Int.self, forKey: .peerNatType)) ?? 0
        peerIP = (try? c.decode(String.self, forKey: .peerIP)) ?? ""
    }

    /// Used for offline rows decoded straight from the core's `config.json`.
    init(appName: String,
         protocolName: String,
         srcPort: Int,
         peerNode: String,
         dstHost: String,
         dstPort: Int,
         whitelist: String = "127.0.0.1",
         enabled: Bool = true,
         forceRelay: Bool = false) {
        self.appName = appName
        self.protocolName = protocolName
        self.srcPort = srcPort
        self.peerNode = peerNode
        self.dstHost = dstHost
        self.dstPort = dstPort
        self.whitelist = whitelist
        self.enabled = enabled
        self.forceRelay = forceRelay
        self.relayNode = ""
        self.linkMode = ""
        self.relayMode = ""
        self.active = false
        self.error = ""
        self.connectTime = ""
        self.retryTime = ""
        self.peerNatType = 0
        self.peerIP = ""
    }
}

/// Peer inside the SDWAN membership list.
struct Peer: Codable, Hashable, Identifiable {
    var name: String
    var ip: String
    var resource: String?
    var isSelf: Bool

    var id: String { name }

    var resources: [String] {
        (resource ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    enum CodingKeys: String, CodingKey {
        case name, ip, resource
        case isSelf = "self"
    }
}

/// Full snapshot returned by the extension (`StatusJSON`).
struct StatusSnapshot: Codable, Hashable {
    var version: String
    var node: String
    var user: String
    var tokenSet: Bool
    var natType: Int
    var publicIP: String
    var ipv6: String
    var lanIP: String
    var shareBandwidth: Int
    var online: Bool
    var netName: String
    var gateway: String
    var virtualIP: String
    var mtu: Int
    var mode: String
    var tunnelNum: Int
    var nodes: [Peer]

    static let empty = StatusSnapshot(
        version: "", node: "", user: "", tokenSet: false, natType: 0,
        publicIP: "", ipv6: "", lanIP: "", shareBandwidth: 0, online: false,
        netName: "", gateway: "", virtualIP: "", mtu: 0, mode: "",
        tunnelNum: 0, nodes: [])

    var natTypeLabel: String {
        switch natType {
        case 0: return "公网 IP"
        case 1: return "Cone NAT"
        case 2: return "Symmetric NAT"
        default: return "未知"
        }
    }

    var peers: [Peer] { nodes.filter { !$0.isSelf } }
    var me: Peer? { nodes.first { $0.isSelf } }

    /// Networks reachable through this node, i.e. everything that should be
    /// routed into the tunnel besides the virtual subnet itself.
    var routedResources: [String] {
        nodes.flatMap { $0.resources }
    }
}

/// What the app writes into the tunnel provider configuration.
struct TunnelConfig: Codable, Hashable {
    var profileID: UUID
    var baseDir: String
    var token: String
    var nodeName: String
    var serverHost: String
    var serverPort: Int
    var shareBandwidth: Int
    var logLevel: Int
    /// Keep the tunnel interface up even when no SDWAN membership exists, so
    /// loopback port forwards keep working. Interface routes stay empty.
    var portForwardOnlyFallback: Bool = true
}
