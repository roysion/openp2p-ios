import Foundation
import OpenP2PGo

/// The single adapter between Swift and the gomobile-bound Go framework.
///
/// The framework exposes exactly three functions (see `gosrc/iosapi`):
///
///     IosapiCall(_ request: String) -> String
///     IosapiReadPacket(_ timeoutMs: Int) -> Data?
///     IosapiWritePacket(_ data: Data) -> Bool
///
/// (gobind emits plain C functions for package-level Go functions, not ObjC
/// class methods -- verified against the generated Iosapi.objc.h.)
///
/// If a future gomobile release renames a selector, this file is the only
/// place that needs to change.
final class GoBridge {
    static let shared = GoBridge()

    private let control = DispatchQueue(label: "cn.openp2p.ios.gobridge.control")
    private let packets = DispatchQueue(label: "cn.openp2p.ios.gobridge.packets")
    private(set) var lastError: String?
    private var didStart = false

    private init() {}

    var isRunning: Bool { didStart }

    // MARK: - Lifecycle

    func start(config: TunnelConfig) throws {
        guard !didStart else { return }
        let args: [String: Any] = [
            "baseDir": config.baseDir,
            "token": config.token,
            "nodeName": config.nodeName,
            "shareBandwidth": config.shareBandwidth,
            "logLevel": config.logLevel,
        ]
        guard callVoid("run", args) else {
            throw NSError(domain: "openp2p", code: 10,
                          userInfo: [NSLocalizedDescriptionKey: lastError ?? "core start failed"])
        }
        didStart = true
        Log.tunnel.info("go core started for profile \(config.profileID.uuidString, privacy: .public)")
    }

    func stop() {
        guard didStart else { return }
        _ = callVoid("stop")
        didStart = false
        Log.tunnel.info("go core stopped")
    }

    // MARK: - Snapshots

    func state() -> (running: Bool, online: Bool, error: String) {
        guard let object = call("state") as? [String: Any] else {
            return (false, false, lastError ?? "state unavailable")
        }
        return (object["running"] as? Bool ?? false,
                object["online"] as? Bool ?? false,
                object["error"] as? String ?? "")
    }

    func status() -> StatusSnapshot {
        decode(StatusSnapshot.self, from: call("status")) ?? .empty
    }

    func apps() -> [ForwardRuntime] {
        decode([ForwardRuntime].self, from: call("apps")) ?? []
    }

    // MARK: - Port forwards

    func addApp(_ app: ForwardApp) throws {
        guard let data = try? JSONEncoder().encode(app),
              let json = String(data: data, encoding: .utf8) else {
            throw NSError(domain: "openp2p", code: 11,
                          userInfo: [NSLocalizedDescriptionKey: "app encode failed"])
        }
        guard callVoid("addApp", ["app": json]) else {
            throw NSError(domain: "openp2p", code: 12,
                          userInfo: [NSLocalizedDescriptionKey: lastError ?? "add app failed"])
        }
    }

    func deleteApp(protocolName: String, srcPort: Int) {
        _ = callVoid("deleteApp", ["protocol": protocolName, "srcPort": srcPort])
    }

    func setEnabled(protocolName: String, srcPort: Int, enabled: Bool) {
        _ = callVoid("setEnabled", ["protocol": protocolName,
                                    "srcPort": srcPort,
                                    "enabled": enabled])
    }

    // MARK: - Settings

    func setNodeName(_ name: String) throws {
        guard callVoid("setNodeName", ["name": name]) else {
            throw NSError(domain: "openp2p", code: 13,
                          userInfo: [NSLocalizedDescriptionKey: lastError ?? "rename failed"])
        }
    }

    func setShareBandwidth(_ mbps: Int) throws {
        guard callVoid("setShareBandwidth", ["mbps": mbps]) else {
            throw NSError(domain: "openp2p", code: 14,
                          userInfo: [NSLocalizedDescriptionKey: lastError ?? "bandwidth update failed"])
        }
    }

    func setServer(host: String, port: Int) throws {
        guard callVoid("setServer", ["host": host, "port": port]) else {
            throw NSError(domain: "openp2p", code: 15,
                          userInfo: [NSLocalizedDescriptionKey: lastError ?? "server update failed"])
        }
    }

    /// Enables/disables the client-side ULA -> IPv4 translation inside the core.
    func setIPv6Translation(enabled: Bool, prefix: String, localIPv4: String) throws {
        guard callVoid("setIPv6Translate",
                       ["enabled": enabled, "prefix": prefix, "localIPv4": localIPv4]) else {
            throw NSError(domain: "openp2p", code: 16,
                          userInfo: [NSLocalizedDescriptionKey: lastError ?? "ipv6 translation failed"])
        }
    }

    func version() -> String {
        (call("version") as? String) ?? ""
    }

    func logTail(maxBytes: Int = 96 * 1024) -> String {
        (call("log", ["maxBytes": maxBytes]) as? String) ?? ""
    }

    /// Full data-path state as JSON: membership apps, live tunnels, and the
    /// overlay route tree exactly as the router holds it.
    func diagJSON() -> String {
        (call("diag") as? String) ?? ""
    }

    /// Asks the Go runtime to return freed spans to the OS. Cheap enough to call
    /// on a status tick, and the only lever available against a jetsam kill: the
    /// extension is killed on footprint, and Go holds released memory mapped.
    @discardableResult
    func freeOSMemory() -> Bool {
        callVoid("freeOSMemory")
    }

    // MARK: - Tunnel data path

    /// Blocks up to `timeoutMs` for the SDWAN membership push.
    /// Empty string means "nothing yet, call again".
    func waitSDWANConfig(timeoutMs: Int) -> String {
        (call("sdwanConfig", ["timeoutMs": timeoutMs]) as? String) ?? ""
    }

    /// One IP packet the core wants written into the tunnel. Blocks up to the
    /// timeout; nil on timeout so the pump can check for shutdown.
    func readPacket(timeoutMs: Int) -> Data? {
        let data = IosapiReadPacket(timeoutMs)
        guard let data, !data.isEmpty else { return nil }
        return data
    }

    /// Hand one packet read from the tunnel to the core.
    func writePacket(_ data: Data) -> Bool {
        IosapiWritePacket(data)
    }

    func runOnPacketQueue(_ block: @escaping () -> Void) {
        packets.async(execute: block)
    }

    func runOnControlQueue(_ block: @escaping () -> Void) {
        control.async(execute: block)
    }

    // MARK: - JSON envelope

    /// Returns the `result` payload of a successful command, or nil on error.
    private func callResult(_ op: String, _ args: [String: Any] = [:]) -> (ok: Bool, value: Any?) {
        let request: [String: Any] = ["op": op, "args": args]
        guard let data = try? JSONSerialization.data(withJSONObject: request) else {
            lastError = "request encode failed"
            return (false, nil)
        }
        let raw = IosapiCall(String(decoding: data, as: UTF8.self))
        guard let replyData = raw.data(using: .utf8),
              let reply = try? JSONSerialization.jsonObject(with: replyData) as? [String: Any] else {
            lastError = "bad reply: \(raw)"
            return (false, nil)
        }
        guard reply["ok"] as? Bool == true else {
            lastError = reply["error"] as? String ?? "unknown error"
            return (false, nil)
        }
        lastError = nil
        // A command like "run" replies {"ok":true} with no result at all; that is
        // success, not failure. Treating a missing "result" as an error is what
        // made the UI report "core start failed" while the core was actually up.
        return (true, reply["result"])
    }

    private func call(_ op: String, _ args: [String: Any] = [:]) -> Any? {
        callResult(op, args).value
    }

    private func callVoid(_ op: String, _ args: [String: Any] = [:]) -> Bool {
        callResult(op, args).ok
    }

    private func decode<T: Decodable>(_ type: T.Type, from object: Any?) -> T? {
        guard let object else { return nil }
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
