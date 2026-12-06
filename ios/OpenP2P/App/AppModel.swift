import Foundation
import NetworkExtension
import Combine
import SwiftUI

/// Single source of truth for the UI.
///
/// The extension is the authority on live state; this model polls its status
/// file, sends commands over the provider message channel and keeps an offline
/// view of the core's `config.json` so the app is useful before connecting.
@MainActor
final class AppModel: ObservableObject {

    @Published private(set) var profiles: [Profile] = []
    @Published private(set) var activeProfile: Profile?
    @Published private(set) var snapshot: StatusSnapshot = .empty
    @Published private(set) var apps: [ForwardRuntime] = []
    @Published private(set) var logText: String = ""
    @Published var toast: String?

    let tunnel = TunnelController()
    private let store = ProfileStore()
    private var pollTask: Task<Void, Never>?
    private var statusCancellable: AnyCancellable?

    init() {
        store.load()
        profiles = store.profiles
        activeProfile = store.active
        statusCancellable = tunnel.$status
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                Task { await self.refreshApps() }
            }
        Task { await bootstrap() }
        startPolling()
    }

    deinit { pollTask?.cancel() }

    // MARK: - Lifecycle

    private func bootstrap() async {
        await tunnel.refresh()
        await refreshApps()
        if let profile = activeProfile, profile.isConfigured, tunnel.isConnected {
            await refreshStatusFromProvider()
        }
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.tick()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    private func tick() async {
        // Fast path: the extension writes a snapshot file every 2s.
        if let profile = activeProfile {
            if let snap = AppGroup.read(StatusSnapshot.self, from: AppGroup.statusURL(profile.id)) {
                if snap != snapshot { snapshot = snap }
            }
        }
        // Slow path: ask the extension directly for port-forward state.
        if tunnel.isConnected {
            await refreshApps()
        }
    }

    // MARK: - Profiles

    func saveProfile(_ profile: Profile) {
        store.upsert(profile)
        profiles = store.profiles
        if store.activeID == profile.id { activeProfile = profile }
        Task {
            if tunnel.isConnected {
                try? await tunnel.updateConfiguration(profile: profile)
            }
        }
    }

    func addProfile(named name: String) {
        var profile = ProfileStore.bootstrapProfile()
        profile.name = name.isEmpty ? L10n.s("新配置", "New profile") : name
        // Two devices must not share a node name inside one account.
        var candidate = profile.nodeName
        var suffix = 2
        while profiles.contains(where: { $0.nodeName == candidate }) {
            candidate = Profile.sanitizedNodeName("\(profile.nodeName)-\(suffix)")
            suffix += 1
        }
        profile.nodeName = candidate
        store.upsert(profile)
        profiles = store.profiles
    }

    func deleteProfile(_ profile: Profile) {
        store.delete(profile.id)
        profiles = store.profiles
        activeProfile = store.active
        if tunnel.isConnected { Task { await tunnel.disconnect() } }
        snapshot = .empty
        apps = []
    }

    func activate(_ profile: Profile) {
        store.setActive(profile.id)
        activeProfile = profile
        profiles = store.profiles
        Task {
            if tunnel.isConnected {
                await tunnel.disconnect()
                await tunnel.connect(profile: profile)
            }
        }
    }

    // MARK: - Tunnel

    func connect() async {
        guard let profile = activeProfile else { return }
        await tunnel.connect(profile: profile)
        if let error = tunnel.lastError { show(error) }
    }

    func disconnect() async {
        await tunnel.disconnect()
    }

    var isConnected: Bool { tunnel.isConnected }
    var statusLabel: String { tunnel.statusLabel }

    // MARK: - Port forwards

    private func refreshApps() async {
        if tunnel.isConnected,
           let data = await tunnel.send(action: "apps"),
           let list = try? JSONDecoder().decode([ForwardRuntime].self, from: data) {
            apps = list
            return
        }
        apps = offlineApps()
    }

    /// Read the core's own config.json when the tunnel is stopped, so the list
    /// is not empty and edits can be staged.
    private func offlineApps() -> [ForwardRuntime] {
        guard let profile = activeProfile else { return [] }
        let url = AppGroup.profileDirectory(profile.id).appendingPathComponent("config.json")
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawApps = root["apps"] as? [[String: Any]] else { return [] }
        return rawApps.compactMap { dict in
            guard let srcPort = dict["SrcPort"] as? Int,
                  let peer = dict["PeerNode"] as? String else { return nil }
            let enabled = (dict["Enabled"] as? Int ?? 1) != 0
            return ForwardRuntime(appName: dict["AppName"] as? String ?? "",
                                  protocolName: dict["Protocol"] as? String ?? "tcp",
                                  srcPort: srcPort,
                                  peerNode: peer,
                                  dstHost: dict["DstHost"] as? String ?? "127.0.0.1",
                                  dstPort: dict["DstPort"] as? Int ?? srcPort,
                                  whitelist: dict["Whitelist"] as? String ?? "127.0.0.1",
                                  enabled: enabled,
                                  forceRelay: (dict["ForceRelay"] as? Int ?? 0) != 0)
        }
    }

    func addApp(_ app: ForwardApp) async {
        guard let profile = activeProfile else { return }
        if tunnel.isConnected {
            let payload = ["json": Self.encode(app)]
            if let data = await tunnel.send(action: "addApp", payload: payload),
               let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let error = reply["error"] as? String {
                show(error)
                return
            }
            show(L10n.s("已添加端口转发", "Forward added"))
            await refreshApps()
        } else {
            queue(.init(action: "addApp", payload: ["json": Self.encode(app)]), profile: profile)
            show(L10n.s("已保存，连接后生效", "Saved — applies on connect"))
            apps = offlineApps()
        }
    }

    func updateApp(old: ForwardApp, new: ForwardApp) async {
        await deleteApp(ForwardApp(appName: old.appName,
                                   peerNode: old.peerNode,
                                   protocolName: old.protocolName,
                                   srcPort: old.srcPort,
                                   dstHost: old.dstHost,
                                   dstPort: old.dstPort,
                                   whitelist: old.whitelist,
                                   enabled: old.enabled,
                                   forceRelay: old.forceRelay), silent: true)
        await addApp(new)
    }

    func deleteApp(_ app: ForwardRuntime, silent: Bool = false) async {
        guard let profile = activeProfile else { return }
        if tunnel.isConnected {
            _ = await tunnel.send(action: "deleteApp",
                                  payload: ["protocol": app.protocolName, "srcPort": "\(app.srcPort)"])
            await refreshApps()
        } else {
            queue(.init(action: "deleteApp",
                        payload: ["protocol": app.protocolName, "srcPort": "\(app.srcPort)"]),
                  profile: profile)
            apps = offlineApps()
        }
        if !silent { show(L10n.s("已删除", "Deleted")) }
    }

    func toggleApp(_ app: ForwardRuntime, enabled: Bool) async {
        guard let profile = activeProfile else { return }
        let payload = ["protocol": app.protocolName,
                       "srcPort": "\(app.srcPort)",
                       "enabled": enabled ? "1" : "0"]
        if tunnel.isConnected {
            _ = await tunnel.send(action: "setEnabled", payload: payload)
            await refreshApps()
        } else {
            queue(.init(action: "setEnabled", payload: payload), profile: profile)
        }
        show(enabled ? L10n.s("已启用", "Enabled") : L10n.s("已停用", "Disabled"))
    }

    private func queue(_ command: QueuedCommand, profile: Profile) {
        CommandQueue.append(command, profileID: profile.id)
    }

    // MARK: - Settings that live in the core

    func applyNodeName(_ name: String) async throws {
        guard let profile = activeProfile else { return }
        let sanitized = Profile.sanitizedNodeName(name)
        guard sanitized.count >= Profile.minNodeNameLength else {
            throw NSError(domain: "openp2p", code: 2,
                          userInfo: [NSLocalizedDescriptionKey:
                                        L10n.s("节点名至少 8 个字符", "Node name needs at least 8 characters")])
        }
        var updated = profile
        updated.nodeName = sanitized
        saveProfile(updated)
        if tunnel.isConnected {
            _ = await tunnel.send(action: "setNodeName", payload: ["name": sanitized])
        }
        show(L10n.s("节点名已更新，重连后生效", "Node name updated — reconnect to apply"))
    }

    func applyShareBandwidth(_ mbps: Int) async {
        guard var profile = activeProfile else { return }
        profile.shareBandwidth = mbps
        saveProfile(profile)
        if tunnel.isConnected {
            _ = await tunnel.send(action: "setShareBandwidth", payload: ["mbps": "\(mbps)"])
        }
    }

    // MARK: - Logs

    func loadLog() async {
        if tunnel.isConnected,
           let data = await tunnel.send(action: "log", payload: ["maxBytes": "98304"]),
           let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let text = reply["log"] as? String {
            logText = text
            return
        }
        guard let profile = activeProfile else { logText = ""; return }
        let url = AppGroup.profileDirectory(profile.id)
            .appendingPathComponent("log", isDirectory: true)
            .appendingPathComponent("openp2p.log")
        guard let handle = try? FileHandle(forReadingFrom: url) else { logText = ""; return }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let limit: UInt64 = 96 * 1024
        let offset = size > limit ? size - limit : 0
        try? handle.seek(toOffset: offset)
        let data = (try? handle.readToEnd()) ?? Data()
        logText = String(decoding: data, as: UTF8.self)
    }

    // MARK: - Helpers

    private func refreshStatusFromProvider() async {
        guard let data = await tunnel.send(action: "status"),
              let snap = try? JSONDecoder().decode(StatusSnapshot.self, from: data) else { return }
        snapshot = snap
    }

    func show(_ message: String) {
        toast = message
        Task {
            try? await Task.sleep(nanoseconds: 2_400_000_000)
            if toast == message { toast = nil }
        }
    }

    static func encode(_ app: ForwardApp) -> String {
        guard let data = try? JSONEncoder().encode(app) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
