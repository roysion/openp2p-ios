import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Shared, Codable description of one openp2p account/network binding.
///
/// A profile maps 1:1 to a token plus node name. The token itself is **not**
/// part of this struct's persisted form any more: it lives in the Keychain
/// (`TokenVault`) and only travels in memory / inside the tunnel provider
/// configuration. `hasToken` records whether a secret exists.
struct Profile: Codable, Identifiable, Hashable {
    var id: UUID
    var name: String
    var nodeName: String
    var token: String
    var hasToken: Bool
    var serverHost: String
    var serverPort: Int
    var shareBandwidth: Int
    var logLevel: Int
    /// Client-side IPv6 -> IPv4 translation (see docs/ARCHITECTURE.md). Off by
    /// default: openp2p peer traffic is IPv4, and this only makes the ULA
    /// addresses usable.
    var ipv6Translation: Bool = false

    static let defaultServerHost = "api.openp2p.cn"
    static let defaultServerPort = 27183

    init(id: UUID = UUID(),
         name: String,
         nodeName: String,
         token: String = "",
         serverHost: String = Profile.defaultServerHost,
         serverPort: Int = Profile.defaultServerPort,
         shareBandwidth: Int = 10,
         logLevel: Int = 1) {
        self.id = id
        self.name = name
        self.nodeName = nodeName
        self.token = token
        self.hasToken = !token.isEmpty
        self.serverHost = serverHost
        self.serverPort = serverPort
        self.shareBandwidth = shareBandwidth
        self.logLevel = logLevel
    }

    enum CodingKeys: String, CodingKey {
        case id, name, nodeName, hasToken, serverHost, serverPort, shareBandwidth, logLevel, ipv6Translation
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        name = (try? c.decode(String.self, forKey: .name)) ?? "device"
        nodeName = (try? c.decode(String.self, forKey: .nodeName)) ?? Profile.suggestedNodeName()
        hasToken = (try? c.decode(Bool.self, forKey: .hasToken)) ?? false
        serverHost = (try? c.decode(String.self, forKey: .serverHost)) ?? Profile.defaultServerHost
        serverPort = (try? c.decode(Int.self, forKey: .serverPort)) ?? Profile.defaultServerPort
        shareBandwidth = (try? c.decode(Int.self, forKey: .shareBandwidth)) ?? 10
        logLevel = (try? c.decode(Int.self, forKey: .logLevel)) ?? 1
        ipv6Translation = (try? c.decode(Bool.self, forKey: .ipv6Translation)) ?? false
        token = ""
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(nodeName, forKey: .nodeName)
        try c.encode(hasToken, forKey: .hasToken)
        try c.encode(serverHost, forKey: .serverHost)
        try c.encode(serverPort, forKey: .serverPort)
        try c.encode(shareBandwidth, forKey: .shareBandwidth)
        try c.encode(logLevel, forKey: .logLevel)
        try c.encode(ipv6Translation, forKey: .ipv6Translation)
    }

    /// Configured means "a token exists in the Keychain for this profile".
    var isConfigured: Bool {
        hasToken && nodeName.count >= Profile.minNodeNameLength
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

    /// A sane default node name for this device.
    ///
    /// `ProcessInfo.hostName` is useless on iOS (it returns "localhost", which
    /// also collides between devices in the same account), so prefer the device
    /// name and fall back to a random-but-stable suffix when the name sanitises
    /// down to something too short.
    static func suggestedNodeName() -> String {
        var candidate = ProcessInfo.processInfo.hostName
        #if canImport(UIKit)
        let deviceName = UIDevice.current.name
        if !deviceName.isEmpty { candidate = deviceName }
        #endif
        if candidate.isEmpty || candidate == "localhost" {
            candidate = "iPhone"
        }
        var name = sanitizedNodeName(candidate)
        if name.count < minNodeNameLength {
            name = sanitizedNodeName(candidate + "-ios-device")
        }
        return name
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

    // Traffic counters, filled by the Go core (`bandwidth.go`).
    var tunRxBytes: Int64 = 0
    var tunTxBytes: Int64 = 0
    var fwdRxBytes: Int64 = 0
    var fwdTxBytes: Int64 = 0
    var uptimeMs: Int64 = 0

    /// SDWAN membership apps the core holds, and how many of them have at least
    /// one live tunnel. `sdwanApps > 0 && sdwanAppsLive == 0` is the exact state
    /// where routes are installed and every packet dies in `WriteNodeDataMP`
    /// with an error nothing else in the trace records.
    var sdwanApps: Int = 0
    var sdwanAppsLive: Int = 0

    /// Assigned by the extension: the ULA address of this node inside the
    /// tunnel (openp2p's SDWAN is IPv4-only, so this is the client-side IPv6
    /// addressing layer).
    var virtualIPv6: String?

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

    /// Combined uplink/downlink byte totals (tunnel + port forwards).
    var totalRxBytes: Int64 { tunRxBytes + fwdRxBytes }
    var totalTxBytes: Int64 { tunTxBytes + fwdTxBytes }

    /// Networks reachable through this node, i.e. everything that should be
    /// routed into the tunnel besides the virtual subnet itself.
    var routedResources: [String] {
        nodes.flatMap { $0.resources }
    }

    enum CodingKeys: String, CodingKey {
        case version, node, user, tokenSet, natType, publicIP, ipv6, lanIP
        case shareBandwidth, online, netName, gateway, virtualIP, mtu, mode
        case tunnelNum, nodes
        case tunRxBytes, tunTxBytes, fwdRxBytes, fwdTxBytes, uptimeMs
        case sdwanApps, sdwanAppsLive
        case virtualIPv6
    }

    /// Lenient decoding: a snapshot written by an older build (or a partially
    /// filled one) must never blank the UI, so every field falls back.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = (try? c.decode(String.self, forKey: .version)) ?? ""
        node = (try? c.decode(String.self, forKey: .node)) ?? ""
        user = (try? c.decode(String.self, forKey: .user)) ?? ""
        tokenSet = (try? c.decode(Bool.self, forKey: .tokenSet)) ?? false
        natType = (try? c.decode(Int.self, forKey: .natType)) ?? 0
        publicIP = (try? c.decode(String.self, forKey: .publicIP)) ?? ""
        ipv6 = (try? c.decode(String.self, forKey: .ipv6)) ?? ""
        lanIP = (try? c.decode(String.self, forKey: .lanIP)) ?? ""
        shareBandwidth = (try? c.decode(Int.self, forKey: .shareBandwidth)) ?? 0
        online = (try? c.decode(Bool.self, forKey: .online)) ?? false
        netName = (try? c.decode(String.self, forKey: .netName)) ?? ""
        gateway = (try? c.decode(String.self, forKey: .gateway)) ?? ""
        virtualIP = (try? c.decode(String.self, forKey: .virtualIP)) ?? ""
        mtu = (try? c.decode(Int.self, forKey: .mtu)) ?? 0
        mode = (try? c.decode(String.self, forKey: .mode)) ?? ""
        tunnelNum = (try? c.decode(Int.self, forKey: .tunnelNum)) ?? 0
        nodes = (try? c.decode([Peer].self, forKey: .nodes)) ?? []
        tunRxBytes = (try? c.decode(Int64.self, forKey: .tunRxBytes)) ?? 0
        tunTxBytes = (try? c.decode(Int64.self, forKey: .tunTxBytes)) ?? 0
        fwdRxBytes = (try? c.decode(Int64.self, forKey: .fwdRxBytes)) ?? 0
        fwdTxBytes = (try? c.decode(Int64.self, forKey: .fwdTxBytes)) ?? 0
        uptimeMs = (try? c.decode(Int64.self, forKey: .uptimeMs)) ?? 0
        sdwanApps = (try? c.decode(Int.self, forKey: .sdwanApps)) ?? 0
        sdwanAppsLive = (try? c.decode(Int.self, forKey: .sdwanAppsLive)) ?? 0
        virtualIPv6 = try? c.decodeIfPresent(String.self, forKey: .virtualIPv6)
    }

    init(version: String, node: String, user: String, tokenSet: Bool, natType: Int,
         publicIP: String, ipv6: String, lanIP: String, shareBandwidth: Int,
         online: Bool, netName: String, gateway: String, virtualIP: String,
         mtu: Int, mode: String, tunnelNum: Int, nodes: [Peer]) {
        self.version = version
        self.node = node
        self.user = user
        self.tokenSet = tokenSet
        self.natType = natType
        self.publicIP = publicIP
        self.ipv6 = ipv6
        self.lanIP = lanIP
        self.shareBandwidth = shareBandwidth
        self.online = online
        self.netName = netName
        self.gateway = gateway
        self.virtualIP = virtualIP
        self.mtu = mtu
        self.mode = mode
        self.tunnelNum = tunnelNum
        self.nodes = nodes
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
    /// Client-side NAT46: turn the ULA addresses into usable IPv4 peers.
    var ipv6Translation: Bool?
    /// Keep the tunnel interface up even when no SDWAN membership exists, so
    /// loopback port forwards keep working. Interface routes stay empty.
    var portForwardOnlyFallback: Bool = true

    /// Lenient like every other persisted model here. Synthesized decoding
    /// demands every non-optional key, and `portForwardOnlyFallback` is exactly
    /// the kind of field an older or newer build may not have written - a missing
    /// key there would abort the whole tunnel start with a generic
    /// "missing configuration" that names nothing.
    enum CodingKeys: String, CodingKey {
        case profileID, baseDir, token, nodeName, serverHost, serverPort
        case shareBandwidth, logLevel, ipv6Translation, portForwardOnlyFallback
    }

    init(profileID: UUID, baseDir: String, token: String, nodeName: String,
         serverHost: String, serverPort: Int, shareBandwidth: Int, logLevel: Int,
         ipv6Translation: Bool?, portForwardOnlyFallback: Bool = true) {
        self.profileID = profileID
        self.baseDir = baseDir
        self.token = token
        self.nodeName = nodeName
        self.serverHost = serverHost
        self.serverPort = serverPort
        self.shareBandwidth = shareBandwidth
        self.logLevel = logLevel
        self.ipv6Translation = ipv6Translation
        self.portForwardOnlyFallback = portForwardOnlyFallback
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // `profileID` and `baseDir` are the two fields nothing can be defaulted:
        // without them there is no directory to boot the core in.
        profileID = try c.decode(UUID.self, forKey: .profileID)
        baseDir = try c.decode(String.self, forKey: .baseDir)
        token = (try? c.decode(String.self, forKey: .token)) ?? ""
        nodeName = (try? c.decode(String.self, forKey: .nodeName)) ?? ""
        serverHost = (try? c.decode(String.self, forKey: .serverHost)) ?? Profile.defaultServerHost
        serverPort = (try? c.decode(Int.self, forKey: .serverPort)) ?? Profile.defaultServerPort
        shareBandwidth = (try? c.decode(Int.self, forKey: .shareBandwidth)) ?? 10
        logLevel = (try? c.decode(Int.self, forKey: .logLevel)) ?? 1
        ipv6Translation = try? c.decodeIfPresent(Bool.self, forKey: .ipv6Translation)
        portForwardOnlyFallback = (try? c.decode(Bool.self, forKey: .portForwardOnlyFallback)) ?? true
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(profileID, forKey: .profileID)
        try c.encode(baseDir, forKey: .baseDir)
        try c.encode(token, forKey: .token)
        try c.encode(nodeName, forKey: .nodeName)
        try c.encode(serverHost, forKey: .serverHost)
        try c.encode(serverPort, forKey: .serverPort)
        try c.encode(shareBandwidth, forKey: .shareBandwidth)
        try c.encode(logLevel, forKey: .logLevel)
        try c.encodeIfPresent(ipv6Translation, forKey: .ipv6Translation)
        try c.encode(portForwardOnlyFallback, forKey: .portForwardOnlyFallback)
    }
}
