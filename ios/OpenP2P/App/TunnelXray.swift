import Darwin
import Foundation

/// Local network and effective-route snapshot, collected in the app process.
///
/// Two sections, and the split matters:
///
///   • **interfaces** come from `getifaddrs`, which is public API and returns
///     what the kernel actually has - whether the utun exists, what address it
///     carries, whether it is up.
///   • **routes** come from the extension's own record of what it handed to
///     `setTunnelNetworkSettings` and had accepted. iOS exposes no way for a
///     third-party extension to read the kernel routing table: `NET_RT_DUMP`
///     needs `<net/route.h>` types and a privilege the sandbox does not grant,
///     so asking for it would either fail to build or fail to run. Reporting the
///     applied table is the honest substitute, and for the question that
///     matters - "is this peer's subnet in the tunnel" - it is the better answer
///     anyway, because it distinguishes "never requested" from "requested and
///     rejected" from "requested, in effect".
enum TunnelXray {

    // MARK: - Interfaces

    struct Iface {
        var name: String
        var family: String
        var address: String
        var netmask: String
        var flags: String
    }

    static func flagsText(_ raw: Int32) -> String {
        var parts: [String] = []
        if raw & IFF_UP != 0 { parts.append("up") }
        if raw & IFF_RUNNING != 0 { parts.append("running") }
        if raw & IFF_LOOPBACK != 0 { parts.append("loopback") }
        if raw & IFF_POINTOPOINT != 0 { parts.append("p2p") }
        if raw & IFF_BROADCAST != 0 { parts.append("broadcast") }
        if raw & IFF_MULTICAST != 0 { parts.append("multicast") }
        return parts.isEmpty ? "-" : parts.joined(separator: "|")
    }

    /// One four-byte address in dotted order.
    ///
    /// `sin_addr` is stored in network byte order, so the in-memory bytes are
    /// already the octets in the order they are printed. Reading the field as a
    /// `UInt32` instead would reverse them on an ARM host.
    private static func dotted(_ storage: in_addr) -> String {
        withUnsafeBytes(of: storage) { raw -> String in
            let b = Array(raw.prefix(4))
            return "\(b[0]).\(b[1]).\(b[2]).\(b[3])"
        }
    }

    static func interfaces() -> [Iface] {
        var rows: [Iface] = []
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return rows }
        defer { freeifaddrs(addrs) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let ptr = cursor {
            defer { cursor = ptr.pointee.ifa_next }
            guard let sa = ptr.pointee.ifa_addr else { continue }
            let family = sa.pointee.sa_family
            guard family == UInt8(AF_INET) || family == UInt8(AF_INET6) else { continue }

            let name = String(cString: ptr.pointee.ifa_name)
            let flags = flagsText(Int32(ptr.pointee.ifa_flags))
            var address = ""
            var netmask = ""

            if family == UInt8(AF_INET) {
                let sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                address = dotted(sin.sin_addr)
                if let maskPtr = ptr.pointee.ifa_netmask {
                    let mask = maskPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                    let maskText = dotted(mask.sin_addr)
                    let prefix = withUnsafeBytes(of: mask.sin_addr) { raw -> Int in
                        raw.prefix(4).reduce(0) { $0 + $1.nonzeroBitCount }
                    }
                    netmask = "\(maskText)/\(prefix)"
                }
            } else {
                let sin6 = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                var addr = sin6.sin6_addr
                var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                if inet_ntop(AF_INET6, &addr, &text, socklen_t(INET6_ADDRSTRLEN)) != nil {
                    address = String(cString: text)
                }
                if let maskPtr = ptr.pointee.ifa_netmask {
                    let mask = maskPtr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                    var m = mask.sin6_addr
                    var mtext = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                    if inet_ntop(AF_INET6, &m, &mtext, socklen_t(INET6_ADDRSTRLEN)) != nil {
                        netmask = String(cString: mtext)
                    }
                }
            }

            rows.append(Iface(name: name,
                              family: family == UInt8(AF_INET) ? "inet" : "inet6",
                              address: address,
                              netmask: netmask,
                              flags: flags))
        }
        return rows
    }

    // MARK: - Rendering

    private static func pad(_ text: String, _ width: Int) -> String {
        if text.count >= width { return text }
        return text + String(repeating: " ", count: width - text.count)
    }

    static func renderInterfaces() -> String {
        let rows = interfaces()
        guard !rows.isEmpty else { return "(no IPv4/IPv6 interface reported)" }
        var out = [pad("name", 14) + pad("family", 8) + pad("address", 40)
                   + pad("netmask", 34) + "flags"]
        for row in rows {
            out.append(pad(row.name, 14) + pad(row.family, 8) + pad(row.address, 40)
                       + pad(row.netmask, 34) + row.flags)
        }
        return out.joined(separator: "\n")
    }

    /// Renders the route table the extension last applied, or says why there is
    /// none. The absence is itself the finding: it means the membership never
    /// reached the extension, so no peer subnet was ever routed.
    static func renderAppliedRoutes(profileID: UUID?) -> String {
        guard let profileID else { return "(no active profile)" }
        let url = AppGroup.routeConfigURL(profileID)
        guard let snapshot = AppGroup.read(RouteSnapshot.self, from: url) else {
            return "no route snapshot recorded - the extension has not applied a "
                 + "tunnel configuration for this profile since it last started"
        }
        var out: [String] = []
        out.append("applied at : \(snapshot.appliedAt)")
        out.append("settings   : \(snapshot.tag)")
        out.append("virtual IP : \(snapshot.virtualIPv4.isEmpty ? "-" : snapshot.virtualIPv4)")
        out.append("mtu        : \(snapshot.mtu)")
        out.append("included   : \(snapshot.included.isEmpty ? "(none)" : snapshot.included.joined(separator: ", "))")
        out.append("excluded   : \(snapshot.excluded.isEmpty ? "(none)" : snapshot.excluded.joined(separator: ", "))")
        out.append("local nets : \(snapshot.localNets.isEmpty ? "(none)" : snapshot.localNets.joined(separator: ", "))")
        out.append("skipped    : \(snapshot.skipped.isEmpty ? "(none)" : snapshot.skipped.joined(separator: ", "))")
        if snapshot.tag == "fallback" || snapshot.tag == "minimal" {
            out.append("")
            out.append("NOTE: this is the route-less interface. `included` is empty because the")
            out.append("      SDWAN membership has not been applied yet, so nothing is routed")
            out.append("      into the tunnel and the core cannot receive peer traffic.")
        }
        return out.joined(separator: "\n")
    }
}
