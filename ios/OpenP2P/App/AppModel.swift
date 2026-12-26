import Foundation
import NetworkExtension
import Combine
import SwiftUI
import LocalAuthentication

/// Single source of truth for the UI.
///
/// The extension is the authority on live state; this model polls its status
/// file, derives traffic rates from the core's monotonic byte counters, sends
/// commands over the provider message channel, and keeps an offline view of the
/// core's `config.json` so the app is useful before connecting.
@MainActor
final class AppModel: ObservableObject {

    struct TrafficSample: Identifiable, Equatable {
        let id = UUID()
        var up: Double      // bytes per second, app -> network
        var down: Double    // bytes per second, network -> app
    }

    @Published private(set) var profiles: [Profile] = []
    @Published private(set) var activeProfile: Profile?
    @Published private(set) var snapshot: StatusSnapshot = .empty
    @Published private(set) var apps: [ForwardRuntime] = []
    @Published private(set) var logText: String = ""
    @Published private(set) var upRate: Double = 0
    @Published private(set) var downRate: Double = 0
    @Published private(set) var trafficHistory: [TrafficSample] = []

    /// How the core runs on this device.
    /// - vpn: inside the Network Extension (needs a profile for the appex)
    /// - forward: inside the app process, port forwarding only, no profile needed
    ///
    /// The system-IKEv2 mode that used to sit here is gone: it required
    /// `com.apple.developer.networking.vpn.api` (allow-vpn), which a purchased
    /// signing bundle can't be trusted to carry, and a signature without it dies
    /// with NEVPNError 1 within seconds.
    enum RunMode: String, CaseIterable, Identifiable {
        case vpn
        case forward

        var id: String { rawValue }

        var title: String {
            switch self {
            case .vpn: return L10n.s("扩展组网（真 P2P）", "Extension tunnel (true P2P)")
            case .forward: return L10n.s("仅转发（无 VPN 权限）", "Forward-only (no VPN)")
            }
        }

        var detail: String {
            switch self {
            case .vpn:
                return L10n.s("核心跑在 Network Extension 里，真 P2P 组网，后台常驻",
                              "Core in the Network Extension, true P2P, runs in background; needs two profiles")
            case .forward:
                return L10n.s("核心跑在 App 内，只能做端口转发，App 进入后台会暂停",
                              "Core runs in the app; forwards only, pauses in background")
            }
        }
    }

    @Published var runMode: RunMode {
        didSet { UserDefaults.standard.set(runMode.rawValue, forKey: AppModel.runModeKey) }
    }

    @Published var biometricsRequired: Bool {
        didSet { UserDefaults.standard.set(biometricsRequired, forKey: AppModel.biometricsKey) }
    }
    @Published var toast: String?
    /// True while a start is in flight, so the button cannot fire twice.
    @Published private(set) var connecting = false
    /// False until the first profile load finishes; RootView shows a light
    /// launch screen meanwhile instead of blocking the first frame.
    @Published private(set) var ready = false
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var cancellables: Set<AnyCancellable> = []
    /// On-demand rule set, mirrored from the App Group so the UI can edit it.
    @Published private(set) var onDemand: OnDemandConfig = OnDemandConfig.load()

    let tunnel = TunnelController()
    private let forwardCore = ForwardCore()
    /// GitHub release polling plus the IPA download. The dashboard card and the
    /// version row in Settings both drive it.
    let update = UpdateCenter()

    /// Set when a download lands. `RootView` presents the share sheet from this,
    /// so the sheet is not tied to a card's position in the scroll view.
    @Published var shareItem: ShareItem?

    struct ShareItem: Identifiable {
        let id = UUID()
        let url: URL
    }

    /// Forwards the user wants, persisted independently of the core. The core
    /// refuses to write config.json before it has a token, so anything added
    /// while it is stopped would otherwise be lost.
    @Published private(set) var desiredForwards: [ForwardApp] = []
    private let store = ProfileStore()
    private var pollTask: Task<Void, Never>?
    private var statusCancellable: AnyCancellable?

    private static let biometricsKey = "security.requireBiometrics"
    private static let runModeKey = "core.runMode"
    private static let historyLength = 60          // 60 samples x 2s = 2 minutes
    private var lastCounters: (rx: Int64, tx: Int64, uptime: Int64)?

    init() {
        // A build without the extension can only run in forward mode; picking
        // VPN there means "install a VPN profile that can never start".
        let storedMode = RunMode(rawValue: UserDefaults.standard.string(forKey: AppModel.runModeKey) ?? "") ?? .vpn
        let allowed: [RunMode] = BuildVariant.hasTunnelExtension ? RunMode.allCases : [.forward]
        runMode = allowed.contains(storedMode) ? storedMode : .forward
        biometricsRequired = UserDefaults.standard.bool(forKey: AppModel.biometricsKey)
        statusCancellable = tunnel.$status
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                Task { await self.refreshApps() }
            }
        // A finished download goes straight to the share sheet: the next stop is
        // the user's signing tool, so there is no reason to make them tap again.
        update.$phase
            .receive(on: RunLoop.main)
            .sink { [weak self] phase in
                guard let self else { return }
                if case .downloaded(let url) = phase {
                    self.shareItem = ShareItem(url: url)
                }
            }
            .store(in: &cancellables)
        // Republish every update state change through the model the views
        // actually observe. `update` is its own ObservableObject and no view
        // subscribes to it directly - the cards read `model.update.phase` - so
        // without this line a phase change only became visible when some
        // unrelated @Published value happened to refresh the screen. Progress
        // for a fast download (7.5 MB finishes well inside the one-second
        // polling tick) never appeared at all: it went 0% -> finished with
        // nothing drawn in between.
        update.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.beginBackgroundGrace() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.endBackgroundGrace() }
            .store(in: &cancellables)

        Task { await bootstrap() }
        startPolling()
    }

    deinit { pollTask?.cancel() }

    // MARK: - Lifecycle

    private func bootstrap() async {
        // Heavy work happens here, after the first frame is on screen.
        store.load()
        profiles = store.profiles
        activeProfile = store.active
        loadDesiredForwards()
        onDemand = OnDemandConfig.load()
        if !BuildVariant.hasTunnelExtension, runMode == .vpn {
            runMode = .forward
        }
        ready = true

        if BuildVariant.hasTunnelExtension {
            await tunnel.refresh(profileID: store.active?.id)
        }
        await refreshApps()
        // Deliberately after `ready`: a slow or blocked network must never hold
        // up the first usable frame.
        Task { await update.check() }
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
        if runMode == .forward {
            if forwardCore.isRunning {
                let snap = forwardCore.status()
                if snap != snapshot { apply(snapshot: snap) }
                if forwardCore.isOnline, apps.count < desiredForwards.count {
                    await applyDesiredForwards()   // core came up after the list was saved
                }
                await refreshApps()
            }
            return
        }
        if let profile = activeProfile,
           let snap = AppGroup.read(StatusSnapshot.self, from: AppGroup.statusURL(profile.id)) {
            if snap != snapshot { apply(snapshot: snap) }
        }
        // The extension's own verdict is a file, not a callback: poll it on the
        // same two-second tick the status snapshot uses.
        tunnel.refreshFailure(profileID: activeProfile?.id)
        if BuildVariant.hasTunnelExtension, tunnel.isConnected {
            await refreshApps()
        }
    }

    /// Stores the snapshot and turns the monotonic counters into a rate.
    private func apply(snapshot new: StatusSnapshot) {
        snapshot = new
        let counters = (rx: new.totalRxBytes, tx: new.totalTxBytes, uptime: new.uptimeMs)
        defer { lastCounters = counters }
        guard let previous = lastCounters, counters.uptime > previous.uptime else { return }

        let seconds = Double(counters.uptime - previous.uptime) / 1000.0
        guard seconds > 0.05 else { return }
        let rx = Double(counters.rx - previous.rx) / seconds
        let tx = Double(counters.tx - previous.tx) / seconds

        // Smooth a little so the number does not flicker every 2s window.
        upRate = upRate * 0.4 + max(0, rx) * 0.6
        downRate = downRate * 0.4 + max(0, tx) * 0.6
        trafficHistory.append(TrafficSample(up: upRate, down: downRate))
        if trafficHistory.count > Self.historyLength {
            trafficHistory.removeFirst(trafficHistory.count - Self.historyLength)
        }
    }

    private func resetRates() {
        upRate = 0
        downRate = 0
        lastCounters = nil
        trafficHistory.removeAll()
    }

    // MARK: - Profiles

    /// Saves a profile. `token` is optional: pass a new secret to rotate the
    /// Keychain item, or nil to keep the existing one.
    func saveProfile(_ profile: Profile, token: String? = nil) {
        var stored = profile
        if let token, !token.isEmpty {
            do {
                try TokenVault.save(token, for: profile.id, requireBiometrics: biometricsRequired)
                stored.hasToken = true
            } catch {
                show(error.localizedDescription)
                stored.hasToken = TokenVault.hasToken(for: profile.id)
            }
        } else {
            stored.hasToken = TokenVault.hasToken(for: profile.id)
        }
        stored.token = ""
        store.upsert(stored)
        profiles = store.profiles
        if store.activeID == stored.id { activeProfile = stored }
        Task {
            if tunnel.isConnected, let secret = try? currentToken(for: stored) {
                try? await tunnel.updateConfiguration(profile: stored, token: secret)
            }
        }
    }

    func addProfile(named name: String) {
        var profile = ProfileStore.bootstrapProfile()
        profile.name = name.isEmpty ? L10n.s("新配置", "New profile") : name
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
        resetRates()
    }

    func activate(_ profile: Profile) {
        store.setActive(profile.id)
        activeProfile = profile
        profiles = store.profiles
        loadDesiredForwards()
        resetRates()
        Task {
            if tunnel.isConnected {
                await tunnel.disconnect()
                await connect()
            }
        }
    }

    // MARK: - Desired forwards (forward mode)

    private var desiredForwardURL: URL? {
        activeProfile.map { AppGroup.container.appendingPathComponent("forward-apps-\($0.id.uuidString).json") }
    }

    private func loadDesiredForwards() {
        guard let url = desiredForwardURL,
              let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([ForwardApp].self, from: data) else {
            desiredForwards = []
            return
        }
        desiredForwards = list
    }

    private func saveDesiredForwards() {
        guard let url = desiredForwardURL,
              let data = try? JSONEncoder().encode(desiredForwards) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// Pushes the persisted list into a freshly started core.
    func applyDesiredForwards() async {
        guard runMode == .forward, forwardCore.isRunning else { return }
        for app in desiredForwards where app.enabled {
            try? forwardCore.addApp(app)
        }
        await refreshApps()
        if !desiredForwards.isEmpty {
            show(L10n.s("已恢复 \(desiredForwards.count) 条转发规则", "Restored \(desiredForwards.count) forward(s)"))
        }
    }

    /// Reads the token for a profile. Prompts for biometrics when the item is
    /// ACL-protected and no authenticated context was supplied.
    func currentToken(for profile: Profile, context: LAContext? = nil) throws -> String {
        try TokenVault.load(for: profile.id,
                            prompt: L10n.s("验证身份以使用 Token", "Authenticate to unlock the token"),
                            context: context)
    }

    /// Used by the setup screen to reveal a stored token behind Face ID.
    func revealToken() async -> String? {
        guard let profile = activeProfile else { return nil }
        if biometricsRequired || TokenVault.biometricsAvailable {
            switch await TokenVault.authenticate(reason: L10n.s("验证身份以查看 Token", "Authenticate to reveal the token")) {
            case .failure(let error):
                show(error.localizedDescription)
                return nil
            case .success(let context):
                return try? currentToken(for: profile, context: context)
            }
        }
        return try? currentToken(for: profile)
    }

    /// Switching the requirement re-seals the existing token with (or without)
    /// the biometric ACL, so the setting is never cosmetic.
    func setBiometricRequirement(_ enabled: Bool) async {
        guard let profile = activeProfile else {
            biometricsRequired = enabled
            return
        }
        guard TokenVault.biometricsAvailable else {
            show(L10n.s("本设备未启用 Face ID / Touch ID", "Biometrics are not enabled on this device"))
            return
        }
        var context: LAContext?
        switch await TokenVault.authenticate(reason: L10n.s("验证身份以修改保护方式", "Authenticate to change protection")) {
        case .failure(let error):
            show(error.localizedDescription)
            return
        case .success(let ctx):
            context = ctx
        }
        guard let token = try? currentToken(for: profile, context: context) else {
            show(L10n.s("无法读取 Token", "Could not read the token"))
            return
        }
        do {
            try TokenVault.save(token, for: profile.id, requireBiometrics: enabled)
            biometricsRequired = enabled
            show(enabled ? L10n.s("已开启 Face ID 保护", "Biometric protection on")
                         : L10n.s("已关闭 Face ID 保护", "Biometric protection off"))
        } catch {
            show(error.localizedDescription)
        }
    }

    // MARK: - Tunnel

    func connect() async {
        guard let profile = activeProfile, !connecting else { return }
        connecting = true
        defer { connecting = false }

        var context: LAContext?
        if biometricsRequired {
            switch await TokenVault.authenticate(reason: L10n.s("验证身份后连接", "Authenticate to connect")) {
            case .failure(let error):
                show(error.localizedDescription)
                return
            case .success(let ctx):
                context = ctx
            }
        }

        do {
            let token = try currentToken(for: profile, context: context)
            if runMode == .forward {
                try forwardCore.start(config: AppModel.forwardConfig(profile: profile, token: token))
                await applyDesiredForwards()
                await refreshApps()
                show(L10n.s("仅转发已启动，保持 App 在前台", "Forwarding started — keep the app open"))
            } else {
                await tunnel.connect(profile: profile, token: token)
                if let error = tunnel.lastError { show(error) }
            }
        } catch {
            show(error.localizedDescription)
        }
    }

    /// Forward-only mode runs in this process, and iOS suspends the app right
    /// after it goes to the background. A background task buys roughly 30 extra
    /// seconds, which keeps a short app switch from dropping the tunnel.
    private func beginBackgroundGrace() {
        guard runMode == .forward, forwardCore.isRunning, backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "openp2p-forward") { [weak self] in
            self?.endBackgroundGrace()
        }
    }

    private func endBackgroundGrace() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    func disconnect() async {
        switch runMode {
        case .forward:
            forwardCore.stop()
            apps = offlineApps()
        case .vpn:
            await tunnel.disconnect()
            // A deliberate disconnect is not a failure, and leaving the last
            // reason on screen would make the next start look broken already.
            TunnelDiagnostics.clearFailure(profileID: activeProfile?.id)
            tunnel.refreshFailure(profileID: activeProfile?.id)
        }
        resetRates()
    }

    /// Switches how the core runs. Stops whatever is running first, because the
    /// two modes must never host the core at the same time.
    func setRunMode(_ mode: RunMode) async {
        guard mode != runMode else { return }
        await disconnect()
        await tunnel.disconnect()
        forwardCore.stop()
        runMode = mode
        snapshot = .empty
        apps = offlineApps()
        show(mode == .forward
             ? L10n.s("已切换到仅转发模式", "Switched to forward-only mode")
             : L10n.s("已切换到 VPN 模式", "Switched to VPN mode"))
    }

    /// TunnelConfig for the in-app core: same profile directory as the extension
    /// so the forward list is shared between the two modes.
    static func forwardConfig(profile: Profile, token: String) -> TunnelConfig {
        TunnelConfig(profileID: profile.id,
                     baseDir: AppGroup.profileDirectory(profile.id).path,
                     token: token,
                     nodeName: profile.nodeName,
                     serverHost: profile.serverHost,
                     serverPort: profile.serverPort,
                     shareBandwidth: profile.shareBandwidth,
                     logLevel: profile.logLevel,
                     ipv6Translation: nil,
                     portForwardOnlyFallback: true)
    }

    var isConnected: Bool {
        switch runMode {
        case .forward: return forwardCore.isOnline
        case .vpn: return tunnel.isConnected
        }
    }

    var statusLabel: String {
        if runMode == .forward {
            if forwardCore.isOnline { return L10n.s("仅转发运行中", "Forwarding") }
            let error = forwardCore.stateError
            return error.isEmpty ? L10n.s("未连接", "Disconnected")
                                 : L10n.s("登录失败", "Login failed")
        }
        // A plain "未连接" is what made a failed start look like a tap the phone
        // ignored. When the extension left a reason behind, say so.
        if tunnel.status == .disconnected, tunnelFailure != nil {
            return L10n.s("连接失败", "Failed")
        }
        return tunnel.statusLabel
    }

    /// Why the last VPN attempt did not stay up, or nil when nothing failed.
    var tunnelFailure: String? {
        guard runMode == .vpn else { return nil }
        return tunnel.lastFailure ?? tunnel.lastError
    }

    // MARK: - Port forwards

    private func refreshApps() async {
        if runMode == .forward {
            apps = forwardCore.isRunning ? forwardCore.apps() : offlineApps()
            return
        }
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
        if runMode == .forward {
            return desiredForwards.map { app in
                ForwardRuntime(appName: app.appName,
                               protocolName: app.protocolName,
                               srcPort: app.srcPort,
                               peerNode: app.peerNode,
                               dstHost: app.dstHost,
                               dstPort: app.dstPort,
                               whitelist: app.whitelist,
                               enabled: app.enabled,
                               forceRelay: app.forceRelay)
            }
        }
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
        if runMode == .forward {
            if let index = desiredForwards.firstIndex(where: { $0.id == app.id }) {
                desiredForwards[index] = app
            } else {
                desiredForwards.append(app)
            }
            saveDesiredForwards()
            if forwardCore.isRunning {
                do { try forwardCore.addApp(app) } catch { show(error.localizedDescription) }
            } else {
                show(L10n.s("已保存，开启连接后生效", "Saved — applies on connect"))
            }
            await refreshApps()
            return
        }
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

    /// Editing a forward is delete-then-add: the core keys apps by
    /// (protocol, srcPort), so a changed port or protocol is a new identity.
    func updateApp(old: ForwardApp, new: ForwardApp) async {
        await deleteForward(protocolName: old.protocolName, srcPort: old.srcPort, silent: true)
        await addApp(new)
    }

    func deleteApp(_ app: ForwardRuntime, silent: Bool = false) async {
        await deleteForward(protocolName: app.protocolName, srcPort: app.srcPort, silent: silent)
    }

    func deleteForward(protocolName: String, srcPort: Int, silent: Bool) async {
        guard let profile = activeProfile else { return }
        let payload = ["protocol": protocolName, "srcPort": "\(srcPort)"]
        if runMode == .forward {
            let key = "\(protocolName)-\(srcPort)"
            desiredForwards.removeAll { $0.id == key }
            saveDesiredForwards()
            forwardCore.deleteApp(protocolName: protocolName, srcPort: srcPort)
            await refreshApps()
            if !silent { show(L10n.s("已删除", "Deleted")) }
            return
        }
        if tunnel.isConnected {
            _ = await tunnel.send(action: "deleteApp", payload: payload)
            await refreshApps()
        } else {
            queue(.init(action: "deleteApp", payload: payload), profile: profile)
            apps = offlineApps()
        }
        if !silent { show(L10n.s("已删除", "Deleted")) }
    }

    func toggleApp(_ app: ForwardRuntime, enabled: Bool) async {
        guard let profile = activeProfile else { return }
        let payload = ["protocol": app.protocolName,
                       "srcPort": "\(app.srcPort)",
                       "enabled": enabled ? "1" : "0"]
        if runMode == .forward {
            if let index = desiredForwards.firstIndex(where: { $0.id == app.id }) {
                desiredForwards[index].enabled = enabled
                saveDesiredForwards()
            }
            forwardCore.setEnabled(protocolName: app.protocolName, srcPort: app.srcPort, enabled: enabled)
            await refreshApps()
            show(enabled ? L10n.s("已启用", "Enabled") : L10n.s("已停用", "Disabled"))
            return
        }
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

    /// Toggles the client-side IPv6 -> IPv4 translation for the active profile.
    func setIPv6Translation(_ enabled: Bool) async {
        guard var profile = activeProfile else { return }
        profile.ipv6Translation = enabled
        saveProfile(profile)
        if tunnel.isConnected {
            _ = await tunnel.send(action: "setIPv6Translate", payload: ["enabled": enabled ? "1" : "0"])
        }
        show(enabled ? L10n.s("已开启 IPv6 转换（实验）", "IPv6 translation on (experimental)")
                     : L10n.s("已关闭 IPv6 转换", "IPv6 translation off"))
    }

    /// Persists and applies on-demand rules; no tunnel restart is required.
    func updateOnDemand(_ config: OnDemandConfig) async {
        config.save()
        onDemand = config
        await tunnel.applyOnDemandRules()
        show(config.isEnabled ? L10n.s("自动连接规则已生效", "On-demand rules applied")
                              : L10n.s("自动连接已关闭", "On-demand disabled"))
    }

    func applyShareBandwidth(_ mbps: Int) async {
        guard var profile = activeProfile else { return }
        profile.shareBandwidth = mbps
        saveProfile(profile)
        if tunnel.isConnected {
            _ = await tunnel.send(action: "setShareBandwidth", payload: ["mbps": "\(mbps)"])
        }
    }

    // MARK: - Updates

    /// Manual check, driven by tapping the version row in Settings. Reports the
    /// outcomes the dashboard card cannot show: already current, or a failure.
    func checkForUpdate() async {
        await update.check()
        switch update.phase {
        case .upToDate(let version):
            show(L10n.s("已是最新版本 \(version)", "Already up to date (\(version))"))
        case .failed(let message):
            show(message)
        case .available(let release):
            show(L10n.s("发现新版本 \(release.version)", "Version \(release.version) is available"))
        default:
            break
        }
    }

    func downloadUpdate(_ release: UpdateCenter.Release) {
        update.download(release)
    }

    /// The share sheet closed. The file stays in the temporary directory so the
    /// card can offer it again without downloading twice.
    func shareSheetDismissed() {
        shareItem = nil
    }

    // MARK: - Logs

    func loadLog() async {
        let profileID = activeProfile?.id
        // The extension trace comes first: when the core never boots there is no
        // core log at all, and the reason only exists here.
        let trace = TunnelDiagnostics.tail(profileID: profileID, maxBytes: 48 * 1024)
        let header = L10n.s("── 隧道诊断（App + 扩展）──", "── tunnel diagnostics (app + extension) ──")
        let prefix = trace.isEmpty ? "" : header + "\n" + trace + "\n"

        if runMode == .forward, forwardCore.isRunning {
            logText = prefix + forwardCore.logTail()
            return
        }
        if tunnel.isConnected,
           let data = await tunnel.send(action: "log", payload: ["maxBytes": "98304"]),
           let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let text = reply["log"] as? String {
            logText = prefix + text
            return
        }
        guard let profile = activeProfile else { logText = prefix; return }
        let url = AppGroup.profileDirectory(profile.id)
            .appendingPathComponent("log", isDirectory: true)
            .appendingPathComponent("openp2p.log")
        guard let handle = try? FileHandle(forReadingFrom: url) else { logText = prefix; return }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let limit: UInt64 = 96 * 1024
        let offset = size > limit ? size - limit : 0
        try? handle.seek(toOffset: offset)
        let data = (try? handle.readToEnd()) ?? Data()
        logText = prefix + String(decoding: data, as: UTF8.self)
    }

    /// Writes the current log to a .txt file and returns its URL for sharing.
    func exportLogFile() async -> URL? {
        await loadLog()
        guard !logText.isEmpty else { return nil }
        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let name = "openp2p-log-\(stamp).txt"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        do {
            try logText.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            show(error.localizedDescription)
            return nil
        }
    }

    /// Empties every log the diagnostics screen reads: the extension trace, the
    /// core log and its rotated backup, and the last-failure note.
    ///
    /// The core log is truncated in place rather than replaced. It is held open
    /// for append by whichever process owns the core - the extension in VPN
    /// mode, this app in forward mode - and an atomic rewrite would swap the
    /// inode out from under that descriptor, so every later line would go
    /// somewhere no reader can open. Truncating resets the end-of-file and the
    /// append writes land at 0 again.
    func clearLogs() async {
        let profileID = activeProfile?.id

        if let profileID {
            let logDirectory = AppGroup.profileDirectory(profileID)
                .appendingPathComponent("log", isDirectory: true)
            let live = logDirectory.appendingPathComponent("openp2p.log")
            if let handle = try? FileHandle(forWritingTo: live) {
                try? handle.truncate(atOffset: 0)
                try? handle.close()
            }
            try? FileManager.default.removeItem(at: logDirectory
                .appendingPathComponent("openp2p.log.0"))
        }

        // The shared trace covers failures that happen before the extension knows
        // which profile it is running, so it has to go as well.
        TunnelDiagnostics.clear(profileID: profileID)
        TunnelDiagnostics.clear(profileID: nil)
        TunnelDiagnostics.clearFailure(profileID: profileID)

        // Belt and braces: the core also drops its own rotated backup, which
        // matters when its working directory is not the App Group container.
        if tunnel.isConnected {
            _ = await tunnel.send(action: "clearLog")
        }

        logText = ""
        show(L10n.s("日志已清空", "Logs cleared"))
    }

    /// Builds one self-contained text report and returns its URL for sharing.
    ///
    /// Five sections, each answering a question the others cannot:
    ///   • the core document says which member has an app and which route the
    ///     router actually holds - "no app", "no tunnel" and "no route" are
    ///     separate fields there;
    ///   • interfaces and the kernel routing table say what the system granted,
    ///     which is how a route the OS refused is told apart from one we never
    ///     asked for;
    ///   • the extension trace holds the route arithmetic
    ///     (`in=/out=/local=/skipped=`) and the pump counters;
    ///   • the core log holds what the protocol did about it.
    ///
    /// Collected in process order so a reader can follow it top to bottom.
    func exportDiagnostics() async -> URL? {
        let profileID = activeProfile?.id
        var parts: [String] = []
        let stamp = ISO8601DateFormatter().string(from: Date())

        parts.append("=== openp2p iOS diagnostics ===")
        parts.append("generated   : \(stamp)")
        parts.append("app version : \(UpdateCenter.currentVersion) (\(UpdateCenter.currentBuild))")
        parts.append("run mode    : \(runMode == .vpn ? "network-extension" : "forward-only")")
        parts.append("tunnel      : \(tunnel.isConnected ? "connected" : "stopped")")
        if let profile = activeProfile {
            parts.append("profile     : \(profile.id.uuidString)")
            parts.append("node name   : \(profile.nodeName)")
            parts.append("server      : \(profile.serverHost):\(profile.serverPort)")
        }
        parts.append("device      : \(UIDevice.current.model) / iOS \(UIDevice.current.systemVersion)")

        parts.append("")
        parts.append("=== 1. core state (Go) ===")
        if tunnel.isConnected,
           let data = await tunnel.send(action: "diag"),
           let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let text = reply["diag"] as? String, !text.isEmpty {
            parts.append(prettyJSON(text))
        } else if runMode == .forward, forwardCore.isRunning {
            parts.append("forward-only mode: the core runs in this process, "
                         + "network-extension state is unavailable")
        } else {
            parts.append("core state unavailable: the tunnel is not running")
        }

        parts.append("")
        parts.append("=== 2. local interfaces ===")
        parts.append(TunnelXray.renderInterfaces())

        parts.append("")
        parts.append("=== 3. routes in effect (written by the extension) ===")
        parts.append(TunnelXray.renderAppliedRoutes(profileID: profileID))

        parts.append("")
        parts.append("=== 4. extension trace (app + extension) ===")
        let trace = TunnelDiagnostics.tail(profileID: profileID, maxBytes: 96 * 1024)
        parts.append(trace.isEmpty ? "(empty)" : trace)

        parts.append("")
        parts.append("=== 5. core log tail ===")
        if tunnel.isConnected,
           let data = await tunnel.send(action: "log", payload: ["maxBytes": "196608"]),
           let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let text = reply["log"] as? String, !text.isEmpty {
            parts.append(text)
        } else {
            parts.append("(unavailable: the tunnel is not running)")
        }

        let name = "openp2p-diag-\(stamp.replacingOccurrences(of: ":", with: "-")).txt"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        do {
            try parts.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            show(error.localizedDescription)
            return nil
        }
    }

    /// Re-indents the core's single-line JSON. A report is read by a person
    /// first; the raw document is one very long line and nothing in it is
    /// findable by eye.
    private func prettyJSON(_ text: String) -> String {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let pretty = try? JSONSerialization.data(withJSONObject: object,
                                                       options: [.prettyPrinted, .sortedKeys]),
              let rendered = String(data: pretty, encoding: .utf8) else {
            return text
        }
        return rendered
    }

    // MARK: - Helpers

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

    /// Human-readable bytes/sec, e.g. "1.2 MB/s".
    static func formatRate(_ bytesPerSecond: Double) -> String {
        let units = ["B/s", "KB/s", "MB/s", "GB/s"]
        var value = max(0, bytesPerSecond)
        var unit = 0
        while value >= 1024, unit < units.count - 1 {
            value /= 1024
            unit += 1
        }
        let digits = value < 10 ? 1 : 0
        return String(format: "%.\(digits)f", value) + " " + units[unit]
    }

    /// Human-readable totals, e.g. "128 MB".
    static func formatBytes(_ bytes: Int64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var value = Double(max(0, bytes))
        var unit = 0
        while value >= 1024, unit < units.count - 1 {
            value /= 1024
            unit += 1
        }
        let format = value < 10 ? "%.1f" : "%.0f"
        return String(format: format, value) + " " + units[unit]
    }
}
