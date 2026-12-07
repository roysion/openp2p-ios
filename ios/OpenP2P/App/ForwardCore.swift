import Foundation
import OpenP2PGo

/// Runs the openp2p core inside the app process, used by "forward-only" mode.
///
/// Why this exists: a provisioning profile with a single explicit App ID cannot
/// sign the Network Extension target, and without the extension there is no tun
/// device — so SDWAN routing is impossible. Port forwarding, however, only needs
/// `listen(127.0.0.1:<port>)`, which any app may do. This host therefore runs
/// the same core with the tun disabled and exposes the forwarding half.
///
/// Limitations, stated plainly:
///  * no SDWAN membership (no virtual IP, no peer subnets)
///  * forwarding stops when iOS suspends the app (there is no background mode
///    for a listening socket)
final class ForwardCore {

    private let queue = DispatchQueue(label: "cn.openp2p.ios.forwardcore")
    private(set) var isRunning = false
    private(set) var lastError: String?

    /// Mirrors the core's own view: logged in and heartbeat fresh.
    var isOnline: Bool {
        guard isRunning, let state = stateObject() else { return false }
        return state["online"] as? Bool ?? false
    }

    var stateError: String {
        stateObject()?["error"] as? String ?? ""
    }

    private func stateObject() -> [String: Any]? {
        call("state") as? [String: Any]
    }

    // MARK: - Lifecycle

    func start(config: TunnelConfig) throws {
        guard !isRunning else { return }

        // The core must not build a tun it cannot service.
        _ = call("setTunless", ["disabled": true])

        guard callVoid("run", [
            "baseDir": config.baseDir,
            "token": config.token,
            "shareBandwidth": config.shareBandwidth,
            "logLevel": config.logLevel,
        ]) else {
            throw NSError(domain: "openp2p", code: 20,
                          userInfo: [NSLocalizedDescriptionKey: lastError ?? "core start failed"])
        }
        isRunning = true
        Log.app.info("forward-only core started")
    }

    func stop() {
        guard isRunning else { return }
        _ = callVoid("stop")
        isRunning = false
        Log.app.info("forward-only core stopped")
    }

    // MARK: - Snapshots

    func status() -> StatusSnapshot {
        decode(StatusSnapshot.self, from: call("status")) ?? .empty
    }

    func apps() -> [ForwardRuntime] {
        decode([ForwardRuntime].self, from: call("apps")) ?? []
    }

    // MARK: - Forwards

    func addApp(_ app: ForwardApp) throws {
        guard let data = try? JSONEncoder().encode(app),
              let json = String(data: data, encoding: .utf8) else {
            throw NSError(domain: "openp2p", code: 21,
                          userInfo: [NSLocalizedDescriptionKey: "app encode failed"])
        }
        guard callVoid("addApp", ["app": json]) else {
            throw NSError(domain: "openp2p", code: 22,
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

    func logTail(maxBytes: Int = 96 * 1024) -> String {
        (call("log", ["maxBytes": maxBytes]) as? String) ?? ""
    }

    // MARK: - JSON envelope (same protocol as the tunnel bridge)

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
