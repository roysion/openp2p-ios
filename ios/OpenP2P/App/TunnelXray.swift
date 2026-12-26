import Darwin
import Foundation

/// Local network and routing snapshot, collected in the app process.
///
/// The extension reports what it *configured*; this reports what the kernel
/// *has*. The two disagree in exactly the cases that are hard to see from a log:
/// a route the system refused, an interface without an address, a tunnel that
/// came up on the wrong family. Everything here only reads state, and every
/// failure is reported as text rather than dropped - on a shipping device the
/// `sysctl` call for the routing table is the one most likely to be denied, and
/// "denied" is itself a useful answer.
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

    /// One four-byte address rendered in dotted order.
    ///
    /// `sin_addr` is stored in network byte order, so the in-memory bytes are
    /// already the octets in the order they are printed; reading the field as a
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

    // MARK: - IPv4 routing table

    struct Route {
        var destination: String
        var gateway: String
        var netmask: String
        var flags: String
        var interfaceIndex: Int
    }

    static func routeFlagsText(_ raw: Int32) -> String {
        var parts: [String] = []
        if raw & RTF_UP != 0 { parts.append("UP") }
        if raw & RTF_GATEWAY != 0 { parts.append("GATEWAY") }
        if raw & RTF_HOST != 0 { parts.append("HOST") }
        if raw & RTF_REJECT != 0 { parts.append("REJECT") }
        if raw & RTF_DYNAMIC != 0 { parts.append("DYNAMIC") }
        if raw & RTF_MODIFIED != 0 { parts.append("MODIFIED") }
        if raw & RTF_STATIC != 0 { parts.append("STATIC") }
        if raw & RTF_BLACKHOLE != 0 { parts.append("BLACKHOLE") }
        // RTF_IFSCOPE is not exported by every SDK; the documented value is
        // stable, so name it here rather than risk a missing-symbol build error.
        let rtfIfScope: Int32 = 0x1000000
        if raw & rtfIfScope != 0 { parts.append("IFSCOPE") }
        return parts.isEmpty ? "-" : parts.joined(separator: "|")
    }

    /// Reads `NET_RT_DUMP` for AF_INET.
    ///
    /// Returns the rows plus a non-nil reason when the read itself failed, so a
    /// sandbox or entitlement denial is distinguishable from an empty table.
    static func routesV4() -> (routes: [Route], error: String?) {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_DUMP, 0]
        var needed = 0
        errno = 0
        if sysctl(&mib, u_int(mib.count), nil, &needed, nil, 0) < 0 {
            return ([], "sysctl(NET_RT_DUMP) size probe failed: errno \(errno) (\(errnoText()))")
        }
        guard needed > 0 else {
            return ([], "sysctl(NET_RT_DUMP) reported an empty table")
        }

        var buffer = [UInt8](repeating: 0, count: needed)
        var readFailure: Int32 = 0
        buffer.withUnsafeMutableBytes { raw in
            var length = needed
            errno = 0
            if sysctl(&mib, u_int(mib.count), raw.baseAddress, &length, nil, 0) < 0 {
                readFailure = errno
            } else {
                needed = length
            }
        }
        if readFailure != 0 {
            return ([], "sysctl(NET_RT_DUMP) read failed: errno \(readFailure)")
        }

        var routes: [Route] = []
        let headerSize = MemoryLayout<rt_msghdr>.size
        buffer.withUnsafeBytes { raw in
            var offset = 0
            while offset + headerSize <= needed {
                let header = raw.loadUnaligned(fromByteOffset: offset, as: rt_msghdr.self)
                let messageLength = Int(header.rtm_msglen)
                guard messageLength > headerSize, offset + messageLength <= needed else { break }
                let messageEnd = offset + messageLength
                var cursor = offset + headerSize

                // Walk every sockaddr in the message in bit order, including the
                // ones this reader ignores. Skipping one would desynchronise the
                // cursor and attribute the next entry's gateway to this one.
                func takeIPv4Address() -> String? {
                    guard cursor + 2 <= messageEnd else { return nil }
                    let addressLength = Int(raw.loadUnaligned(fromByteOffset: cursor, as: UInt8.self))
                    let family = Int32(raw.loadUnaligned(fromByteOffset: cursor + 1, as: UInt8.self))
                    guard addressLength > 0, cursor + addressLength <= messageEnd else {
                        cursor = messageEnd
                        return nil
                    }
                    defer { cursor += addressLength }
                    guard family == AF_INET, addressLength >= MemoryLayout<sockaddr_in>.size else {
                        return nil
                    }
                    let sockaddr = raw.loadUnaligned(fromByteOffset: cursor, as: sockaddr_in.self)
                    return dotted(sockaddr.sin_addr)
                }

                var destination = ""
                var gateway = ""
                var netmask = ""
                let present = header.rtm_addrs
                for bit in 0..<8 {
                    guard present & (Int32(1) << Int32(bit)) != 0 else { continue }
                    let text = takeIPv4Address()
                    switch bit {
                    case 0: destination = text ?? ""
                    case 1: gateway = text ?? ""
                    case 2: netmask = text ?? ""
                    default: break
                    }
                }

                // An entry without a destination is kernel bookkeeping, not a
                // route a packet can ever match.
                if !destination.isEmpty {
                    routes.append(Route(destination: destination,
                                        gateway: gateway,
                                        netmask: netmask,
                                        flags: routeFlagsText(header.rtm_flags),
                                        interfaceIndex: Int(header.rtm_index)))
                }
                offset = messageEnd
            }
        }
        return (routes, nil)
    }

    private static func errnoText() -> String {
        guard let text = strerror(errno) else { return "unknown" }
        return String(cString: text)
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

    static func renderRoutes() -> String {
        let (rows, error) = routesV4()
        if let error {
            return "routing table unavailable: \(error)"
        }
        guard !rows.isEmpty else { return "routing table read returned no IPv4 entries" }
        var out = [pad("destination", 20) + pad("gateway", 17) + pad("netmask", 17)
                   + pad("ifindex", 9) + "flags"]
        for row in rows {
            out.append(pad(row.destination, 20)
                       + pad(row.gateway.isEmpty ? "-" : row.gateway, 17)
                       + pad(row.netmask.isEmpty ? "-" : row.netmask, 17)
                       + pad(String(row.interfaceIndex), 9)
                       + row.flags)
        }
        return out.joined(separator: "\n")
    }
}
