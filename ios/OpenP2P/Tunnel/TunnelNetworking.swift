import Foundation
import NetworkExtension
import Darwin

/// SDWAN membership as pushed by the control server (`SDWANInfo` in Go).
struct SDWANConfig: Decodable {
    struct Node: Decodable {
        var name: String
        var ip: String
        var resource: String?
    }

    var id: UInt64?
    var name: String?
    var gateway: String?
    var mode: String?
    var centralNode: String?
    var tunnelNum: Int?
    var mtu: Int?
    var nodes: [Node]?

    enum CodingKeys: String, CodingKey {
        case id, name, gateway, mode, centralNode, tunnelNum, mtu
        case nodes = "Nodes"
    }
}

/// Turns an SDWAN push into `NEPacketTunnelNetworkSettings`.
///
/// The tunnel is *split*: only the virtual subnet and the resources advertised
/// by peers are routed into it, so normal internet traffic keeps using the
/// physical interface. That matches what the desktop client does with its
/// per-prefix routes and what the Android VpnService.Builder does.
enum TunnelNetworking {

    /// The names and gateway the server actually sent, for the diagnostics
    /// trace. A `selfNotFound` failure is a name mismatch, and the two sides of
    /// it are otherwise invisible from the phone.
    static func summary(of json: String) -> String {
        guard let data = json.data(using: .utf8),
              let cfg = try? JSONDecoder().decode(SDWANConfig.self, from: data) else {
            return "gateway=? members=(空)"
        }
        let gateway = (cfg.gateway ?? "").isEmpty ? "?" : cfg.gateway!
        let names = (cfg.nodes ?? []).map { $0.name }.joined(separator: ", ")
        return "gateway=\(gateway) members=\(names.isEmpty ? "(空)" : names)"
    }

    struct Result {
        var settings: NEPacketTunnelNetworkSettings
        var config: SDWANConfig
        var virtualIPv4: String
        var virtualIPv6: String?
        var virtualIPv6Prefix: String?
        var includedRoutes: [String]
        var excludedRoutes: [String]
        // The route table is built by subtracting the device's own networks from
        // the membership's, and that subtraction used to be silent. When the
        // phone sits on the same LAN as the peer that advertises the subnet you
        // are trying to reach, the resource is dropped and its traffic leaves on
        // the physical interface instead - which reads as "the tunnel works,
        // some hosts answer" while the core sees zero packets. Carry both lists
        // out so the log can state which side of the subtraction a route fell on.
        var localNets: [String] = []
        var skippedResources: [String] = []
    }

    enum BuildError: LocalizedError {
        case noGateway
        case badGateway(String)
        case selfNotFound(String)
        case noIPv4Address
        case addressOutsideSubnet(String, String)

        var errorDescription: String? {
            switch self {
            case .noGateway: return "服务端未下发 SDWAN 网关"
            case .badGateway(let g): return "网关格式不正确: \(g)"
            case .selfNotFound(let n): return "SDWAN 成员列表中找不到本节点: \(n)"
            case .noIPv4Address: return "无法从网关推导虚拟网段"
            case .addressOutsideSubnet(let ip, let subnet):
                return "本节点虚拟 IP \(ip) 不在网关网段 \(subnet) 内"
            }
        }
    }

    /// Conservative fallback used when the account has no SDWAN membership:
    /// keep an interface with a loopback-only address and no routes, so the
    /// extension stays alive and port forwards keep listening.
    static func fallbackSettings(mtu: Int = 1420) -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        let ipv4 = NEIPv4Settings(addresses: ["10.255.255.2"], subnetMasks: ["255.255.255.252"])
        ipv4.includedRoutes = []
        ipv4.excludedRoutes = [NEIPv4Route.default()]
        settings.ipv4Settings = ipv4
        settings.mtu = NSNumber(value: max(1280, min(mtu, 1500)))
        return settings
    }

    /// The last resort before giving up: one host address and no routes in
    /// either direction. `setTunnelNetworkSettings` accepts this on every iOS
    /// version the client supports, so a rejection here means the problem is the
    /// provider itself (entitlement, extension install, system state) rather
    /// than the route table we built.
    static func minimalSettings(mtu: Int = 1420) -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "10.7.0.1")
        let ipv4 = NEIPv4Settings(addresses: ["10.7.0.2"], subnetMasks: ["255.255.255.255"])
        ipv4.includedRoutes = []
        ipv4.excludedRoutes = []
        settings.ipv4Settings = ipv4
        settings.mtu = NSNumber(value: max(1280, min(mtu, 1420)))
        return settings
    }

    static func build(json: String, nodeName: String, localNets: [CIDR] = LocalNetwork.currentIPv4Networks()) throws -> Result {
        guard let data = json.data(using: .utf8) else {
            throw BuildError.noGateway
        }
        let cfg = try JSONDecoder().decode(SDWANConfig.self, from: data)
        guard let gateway = cfg.gateway, !gateway.isEmpty else {
            throw BuildError.noGateway
        }
        guard let subnet = CIDR(gateway) else {
            throw BuildError.badGateway(gateway)
        }
        let nodes = cfg.nodes ?? []
        guard let me = nodes.first(where: { $0.name == nodeName }) else {
            throw BuildError.selfNotFound(nodeName)
        }
        // The system rejects an interface whose own address sits outside the
        // mask it was given, and reports that as a generic settings failure with
        // no indication of which value was wrong. When the membership hands us an
        // address the gateway mask does not cover, narrow the mask to a /32 for
        // this node instead of failing the whole tunnel - the route table still
        // brings the subnet in, and the interface stays valid.
        let addressOutsideSubnet: Bool
        if let selfAddress = CIDR.parseIPv4(me.ip) {
            addressOutsideSubnet = CIDR(address: selfAddress, prefix: subnet.prefix) != subnet
        } else {
            addressOutsideSubnet = true
        }
        if addressOutsideSubnet {
            TunnelDiagnostics.log("ext", "node address \(me.ip) is outside \(subnet.description)"
                                  + "; using a host mask for the interface", profileID: nil)
        }
        let interfaceMask = addressOutsideSubnet ? "255.255.255.255" : subnet.maskDotted

        let mtu = max(1280, min(cfg.mtu ?? 1420, 1420))
        // `tunnelRemoteAddress` takes a bare address; the server sends "10.2.3.254/24"
        // and passing that straight through makes iOS reject the whole settings object
        // with "Invalid NETunnelNetworkSettings tunnelRemoteAddress" - which reads like
        // a tunnel that connects but carries nothing, because the route-less minimal
        // fallback then takes over.
        let gatewayHost = String(gateway.split(separator: "/")[0])
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: gatewayHost)
        settings.mtu = NSNumber(value: mtu)

        let ipv4 = NEIPv4Settings(addresses: [me.ip], subnetMasks: [interfaceMask])
        var included: [String] = [subnet.description]
        var excluded: [String] = []
        // Every resource dropped by the overlap rule goes here with the network
        // that displaced it and the peer that advertised it. Without that triple
        // a missing route and a deliberately excluded one are the same log line.
        var skipped: [String] = []

        // Every resource a peer advertises is reachable through that peer.
        for node in nodes {
            for raw in (node.resource ?? "").split(separator: ",") {
                let cidrText = raw.trimmingCharacters(in: .whitespaces)
                guard let cidr = CIDR(cidrText) else { continue }
                // Skip resources that overlap a network this device is already
                // attached to; routing them into the tunnel would blackhole
                // them (same rule as the Go core's sdwan.init).
                if let clash = localNets.first(where: { $0.overlaps(cidr) }) {
                    skipped.append("\(cidr.description)~\(clash.description)@\(node.name)")
                    continue
                }
                if !included.contains(cidr.description) { included.append(cidr.description) }
            }
        }

        // The tunnel must not capture the control server itself or the device's
        // own LAN, otherwise login traffic would loop back into the tunnel.
        //
        // The SDWAN subnet is the one exception and must never be excluded. iOS
        // gives excludedRoutes precedence over includedRoutes, so a mobile
        // carrier that hands the phone a 10.0.0.0/8 address subtracts 10.2.3.0/24
        // - the entire overlay - and every member address leaves on the physical
        // interface instead. The interface then logs "up" while flow= and tun=
        // stay at zero for the life of the session. Membership addresses live in
        // the same private space as carrier CGNAT, so this collision is the
        // normal case on cellular, not an edge case.
        for local in localNets {
            if local.overlaps(subnet) {
                skipped.append("local:\(local.description)!\(subnet.description)")
                continue
            }
            if !excluded.contains(local.description) { excluded.append(local.description) }
        }

        ipv4.includedRoutes = included.compactMap { NEIPv4Route(destinationAddress: $0) }
        ipv4.excludedRoutes = excluded.compactMap { NEIPv4Route(destinationAddress: $0) }
        settings.ipv4Settings = ipv4
        settings.dnsSettings = NEDNSSettings(servers: ["223.5.5.5", "119.29.29.29"])

        // IPv6: openp2p's SDWAN membership is IPv4-only, so the client provides
        // its own ULA addressing layer. Assigning a /64 with only that prefix
        // routed into the tunnel keeps IPv6 traffic that is *not* ours on the
        // physical interface (no default v6 route, no leak) while giving apps a
        // stable IPv6 handle for this node.
        let ula = ULA.addressing(network: subnet, virtualIPv4: me.ip)
        if let ula {
            let ipv6 = NEIPv6Settings(addresses: [ula.address],
                                      networkPrefixLengths: [NSNumber(value: 64)])
            ipv6.includedRoutes = [NEIPv6Route(destinationAddress: ula.prefixAddress,
                                              networkPrefixLength: NSNumber(value: 64))]
            settings.ipv6Settings = ipv6
        }

        return Result(settings: settings, config: cfg, virtualIPv4: me.ip,
                      virtualIPv6: ula?.address,
                      virtualIPv6Prefix: ula?.prefix,
                      includedRoutes: included, excludedRoutes: excluded,
                      localNets: localNets.map { $0.description },
                      skippedResources: skipped)
    }

    /// Minimal settings that carry the SDWAN address but no routes yet; used
    /// when we must bring the interface up before the membership arrives.
    static func placeholderSettings(virtualIPv4: String, prefix: Int, mtu: Int) -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "10.255.255.1")
        let ipv4 = NEIPv4Settings(addresses: [virtualIPv4], subnetMasks: [CIDR.maskDotted(prefix: prefix)])
        ipv4.includedRoutes = []
        ipv4.excludedRoutes = [NEIPv4Route.default()]
        settings.ipv4Settings = ipv4
        settings.mtu = NSNumber(value: max(1280, min(mtu, 1420)))
        return settings
    }
}

// MARK: - CIDR helper

struct CIDR: CustomStringConvertible, Equatable {
    let address: UInt32
    let prefix: Int

    init?(_ text: String) {
        let parts = text.split(separator: "/")
        guard parts.count == 2,
              let prefix = Int(parts[1]), prefix >= 0, prefix <= 32,
              let addr = CIDR.parseIPv4(String(parts[0])) else { return nil }
        self.prefix = prefix
        self.address = addr & CIDR.mask(prefix)
    }

    init(address: UInt32, prefix: Int) {
        self.address = address & CIDR.mask(prefix)
        self.prefix = prefix
    }

    var maskDotted: String { CIDR.dotted(CIDR.mask(prefix)) }
    var description: String { "\(CIDR.dotted(address))/\(prefix)" }

    func overlaps(_ other: CIDR) -> Bool {
        let mask = CIDR.mask(min(prefix, other.prefix))
        return (address & mask) == (other.address & mask)
    }

    /// `NEIPv4Route(destinationAddress:)` needs "a.b.c.d/prefix", but the
    /// initializer on iOS only takes a bare address; neighbours are derived by
    /// the system from the tunnel's mask, so we route the network address.
    static func neighbors(of ip: String, prefix: Int) -> [String] { [ip] }

    static func parseIPv4(_ text: String) -> UInt32? {
        let octets = text.split(separator: ".")
        guard octets.count == 4 else { return nil }
        var value: UInt32 = 0
        for octet in octets {
            guard let v = UInt32(octet), v <= 255 else { return nil }
            value = (value << 8) | v
        }
        return value
    }

    static func dotted(_ value: UInt32) -> String {
        "\((value >> 24) & 0xff).\((value >> 16) & 0xff).\((value >> 8) & 0xff).\(value & 0xff)"
    }

    static func mask(_ prefix: Int) -> UInt32 {
        prefix == 0 ? 0 : UInt32.max << (32 - UInt32(prefix))
    }

    static func maskDotted(prefix: Int) -> String { dotted(mask(prefix)) }
}

extension NEIPv4Route {
    /// Convenience initializer accepting "10.2.3.0/24".
    convenience init?(destinationAddress cidr: String) {
        guard let c = CIDR(cidr) else { return nil }
        self.init(destinationAddress: CIDR.dotted(c.address),
                  subnetMask: c.maskDotted)
    }
}

// MARK: - IPv6 ULA addressing

/// Deterministic IPv6 addressing for a SDWAN network.
///
/// openp2p's SDWAN membership carries IPv4 addresses only (the `SDWANInfo`
/// struct in the core has no v6 field), so the client supplies its own ULA
/// layer: one /64 per network derived from the gateway CIDR, with the node's
/// virtual IPv4 in the interface identifier. The same device therefore always
/// gets the same address, and the address is readable as the IPv4 it maps to
/// (`fd1a:2b3c:4d5e::a02:305` for `10.2.3.5`).
enum ULA {
    struct Addressing {
        let address: String        // fdxx:xxxx:xxxx::a02:305
        let prefixAddress: String  // fdxx:xxxx:xxxx::   (NEIPv6Route wants an address)
        let prefix: String         // fdxx:xxxx:xxxx::/64
    }

    static func addressing(network: CIDR, virtualIPv4: String) -> Addressing? {
        guard let v4 = CIDR.parseIPv4(virtualIPv4) else { return nil }
        let hash = fnv1a("openp2p/ula/" + network.description)
        // 0xfd + 40 bits of the network hash
        let group0 = UInt16(0xfd00) | UInt16((hash >> 40) & 0xff)
        let group1 = UInt16((hash >> 24) & 0xffff)
        let group2 = UInt16((hash >> 8) & 0xffff)
        // interface identifier = virtual IPv4, so the address stays guessable
        let group6 = UInt16((v4 >> 16) & 0xffff)
        let group7 = UInt16(v4 & 0xffff)

        let base = String(format: "%x:%x:%x", group0, group1, group2)
        let host = String(format: "%x:%x", group6, group7)
        return Addressing(address: "\(base)::\(host)",
                          prefixAddress: "\(base)::",
                          prefix: "\(base)::/64")
    }

    private static func fnv1a(_ text: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x1000_0000_01b3
        }
        return hash
    }
}

// MARK: - Local networks

enum LocalNetwork {
    /// IPv4 networks the device is currently attached to, used to avoid
    /// stealing routes the phone already has. Loopback is ignored.
    static func currentIPv4Networks() -> [CIDR] {
        var result: [CIDR] = []
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return result }
        defer { freeifaddrs(addrs) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let ptr = cursor {
            defer { cursor = ptr.pointee.ifa_next }
            guard let sa = ptr.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(ptr.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            let name = String(cString: ptr.pointee.ifa_name)
            guard !name.hasPrefix("utun"), !name.hasPrefix("ipsec"), !name.hasPrefix("ppp") else { continue }

            let addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var mask = sockaddr_in()
            if let netmask = ptr.pointee.ifa_netmask {
                mask = netmask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            }
            let addrValue = UInt32(bigEndian: addr.s_addr)
            let maskValue = UInt32(bigEndian: mask.sin_addr.s_addr)
            guard maskValue != 0 else { continue }
            let prefix = UInt32(maskValue).nonzeroBitCount
            result.append(CIDR(address: addrValue, prefix: prefix))
        }
        return result
    }
}
