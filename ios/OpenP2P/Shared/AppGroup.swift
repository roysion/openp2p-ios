import Foundation
import os

/// App Group plumbing shared by the SwiftUI app and the tunnel extension.
///
/// Layout inside the group container:
///
///     profiles.json                     active + saved profiles (app writes)
///     active-profile                    UUID of the profile in use
///     status/<profileID>.json           status snapshot written by extension
///     commands/<profileID>.json         queued commands for a stopped tunnel
///     <profileID>/config.json           the Go core's own config (truth for apps)
///     <profileID>/log/openp2p.log       core log
enum AppGroup {
    /// Both values come from the build settings in ios/Config/Signing.xcconfig
    /// (injected into Info.plist), so a purchased signing bundle only needs a
    /// rebuild with different APP_GROUP_ID / EXT_BUNDLE_ID -- no code change.
    static let identifier: String = {
        Bundle.main.object(forInfoDictionaryKey: "AppGroupIdentifier") as? String
            ?? "group.cn.openp2p.ios"
    }()

    static let tunnelBundleIdentifier: String = {
        Bundle.main.object(forInfoDictionaryKey: "TunnelBundleIdentifier") as? String
            ?? "cn.openp2p.ios.tunnel"
    }()

    static var container: URL {
        guard let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier) else {
            // Falling back to Documents keeps unit tests and previews usable;
            // a real build always resolves the container.
            return URL(fileURLWithPath: NSTemporaryDirectory())
        }
        return url
    }

    /// False when the group container could not be resolved, which means the
    /// entitlement is missing or the identifier it carries does not match the
    /// profile. That is fatal for the extension: it would be handed a
    /// `baseDir` path inside the *app's* private data container and could never
    /// create it. Both sides record the answer so the reason is visible.
    static var hasContainer: Bool {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier) != nil
    }

    static func profileDirectory(_ profileID: UUID) -> URL {
        let dir = container.appendingPathComponent(profileID.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func statusURL(_ profileID: UUID) -> URL {
        let dir = container.appendingPathComponent("status", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(profileID.uuidString).json")
    }

    static func commandsURL(_ profileID: UUID) -> URL {
        let dir = container.appendingPathComponent("commands", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(profileID.uuidString).json")
    }

    /// Where the extension records the routes it actually put into effect.
    ///
    /// iOS gives a third-party extension no way to read the kernel routing
    /// table, so this file is the closest thing to "is my route in effect":
    /// it is written from the exact object handed to
    /// `setTunnelNetworkSettings`, after the system accepted it. A route missing
    /// here was never requested; a route present here but not working is a
    /// problem on the far side of the tunnel.
    static func routeConfigURL(_ profileID: UUID) -> URL {
        let dir = container.appendingPathComponent("status", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(profileID.uuidString).routes.json")
    }

    static var activeProfileURL: URL { container.appendingPathComponent("active-profile") }

    static func write<T: Encodable>(_ value: T, to url: URL) {
        do {
            let data = try JSONEncoder().encode(value)
            try data.write(to: url, options: .atomic)
        } catch {
            Log.app.error("write \(url.lastPathComponent) failed: \(error.localizedDescription)")
        }
    }

    static func read<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    static func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}

/// The route table the extension last applied, as handed to the system.
struct RouteSnapshot: Codable {
    var appliedAt: String
    var tag: String
    var virtualIPv4: String
    var mtu: Int
    var included: [String]
    var excluded: [String]
    /// Networks this device already owned, which decided the subtraction.
    var localNets: [String]
    /// Resources dropped because they collided with one of `localNets`.
    var skipped: [String]
}

/// Small logging shim so the app and the extension share one prefix format.
enum Log {
    static let app = Logger(subsystem: "cn.openp2p.ios", category: "app")
    static let tunnel = Logger(subsystem: "cn.openp2p.ios", category: "tunnel")
}

/// A command queued for the extension while the tunnel is stopped.
struct QueuedCommand: Codable {
    var action: String            // addApp | deleteApp | setEnabled | setStatus
    var payload: [String: String] // flat string payload keeps the queue trivial
}

enum CommandQueue {
    static func load(_ profileID: UUID) -> [QueuedCommand] {
        AppGroup.read([QueuedCommand].self, from: AppGroup.commandsURL(profileID)) ?? []
    }

    static func append(_ command: QueuedCommand, profileID: UUID) {
        var all = load(profileID)
        all.append(command)
        AppGroup.write(all, to: AppGroup.commandsURL(profileID))
    }

    static func clear(_ profileID: UUID) {
        AppGroup.remove(AppGroup.commandsURL(profileID))
    }
}
