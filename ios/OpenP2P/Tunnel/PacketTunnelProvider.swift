import Foundation
import NetworkExtension
import os

/// The network extension that hosts the openp2p Go core on iOS.
///
/// Responsibilities:
///  * boot the core with the profile's token,
///  * translate the SDWAN membership push into `NEPacketTunnelNetworkSettings`,
///  * pump packets between `NEPacketTunnelFlow` and the Go core,
///  * publish a status snapshot for the app to render,
///  * accept control commands from the app while running.
///
/// The Go core keeps its own `config.json` in the profile directory, so port
/// forwards survive a tunnel restart without the app pushing them back.
final class PacketTunnelProvider: NEPacketTunnelProvider {

    private let bridge = GoBridge.shared
    private var tunnelConfig: TunnelConfig?

    private var running = false
    private let flowToGoQueue = DispatchQueue(label: "cn.openp2p.ios.pump.flow2go", qos: .userInitiated)
    private let goToFlowQueue = DispatchQueue(label: "cn.openp2p.ios.pump.go2flow", qos: .userInitiated)
    private let configQueue = DispatchQueue(label: "cn.openp2p.ios.config", qos: .utility)
    // Booting the core plus waiting for the first membership push both block.
    // `startTunnel` arrives on the main thread and the system expects the
    // network settings to be configured promptly, so the whole boot runs here
    // and only the two system callbacks hop back.
    private let bootQueue = DispatchQueue(label: "cn.openp2p.ios.boot", qos: .userInitiated)
    // Settings are applied on their own serial queue: the membership watch loop
    // blocks on a Go channel, so dispatching back onto configQueue would deadlock.
    private let settingsQueue = DispatchQueue(label: "cn.openp2p.ios.settings", qos: .utility)
    private let statusQueue = DispatchQueue(label: "cn.openp2p.ios.status", qos: .utility)

    private var lastAppliedSignature = ""
    /// The name the core actually registered under, filled in from the first
    /// status reply. The server can append a suffix when the profile's name is
    /// taken, and `TunnelNetworking.build` matches the SDWAN membership by name
    /// - so the name used to build the interface has to be the registered one,
    /// not the one typed into the profile.
    private var registeredNodeName = ""
    /// The most recent SDWAN push, kept so a name that arrives late can be
    /// re-applied instead of waiting for the server to resend.
    private var lastPush: String?
    private var currentRoutes: [String] = []
    private var currentMTU = 1420
    private var currentIPv6: String?
    private var currentIPv6Prefix: String?
    private var currentIPv4: String?
    private var networkSettingsApplied = false
    /// Last error the Go core reported, so a change is logged once instead of
    /// every two seconds.
    private var lastCoreError = ""

    // Packet counters for the two pumps.
    //
    // The core counts the bytes that cross the tun boundary, but nothing counted
    // whether the pumps themselves ran. That made two completely different
    // failures produce the same trace: "the system never handed us a packet"
    // and "the core had nothing to send" both looked like an idle tunnel. The
    // heartbeat now prints both sides, so the next report says which one it is.
    private var flowRxPackets = 0
    private var flowRxBytes = 0
    private var pumpTxPackets = 0
    private var pumpTxBytes = 0

    /// Above this footprint the extension is working on borrowed time: jetsam
    /// kills it with no callback and no crash report, which is what a "VPN turned
    /// itself off" looks like from the outside.
    private static let memoryPressureBytes: UInt64 = 40 * 1_048_576

    // MARK: - Tunnel lifecycle

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        let raw = startConfiguration(options)
        let containerOK = AppGroup.hasContainer
        TunnelDiagnostics.log("ext", "startTunnel enter appGroup=\(containerOK ? "ok" : "NIL") "
                              + "group=\(AppGroup.identifier) rawKeys=\(raw.keys.sorted().joined(separator: ","))",
                              profileID: nil)
        guard containerOK else {
            let text = "App Group \(AppGroup.identifier) 不可用：扩展拿不到共享容器，核心无法创建数据目录"
            TunnelDiagnostics.log("ext", "FATAL \(text)", profileID: nil)
            TunnelDiagnostics.recordFailure(text, profileID: nil)
            completionHandler(NEPacketTunnelProviderConfigError.missingConfiguration)
            return
        }

        guard let config = PacketTunnelProvider.decodeConfig(raw) else {
            let text = "隧道配置解码失败（providerConfiguration 缺 config 字段或字段不完整）"
            TunnelDiagnostics.log("ext", "FATAL \(text)", profileID: nil)
            TunnelDiagnostics.recordFailure(text, profileID: nil)
            completionHandler(NEPacketTunnelProviderConfigError.missingConfiguration)
            return
        }

        tunnelConfig = config
        running = true
        // A previous run's verdict must never survive into this attempt.
        TunnelDiagnostics.clearFailure(profileID: config.profileID)
        TunnelDiagnostics.log("ext", "profile=\(config.profileID.uuidString) node=\(config.nodeName) "
                              + "server=\(config.serverHost):\(config.serverPort) baseDir=\(config.baseDir) "
                              + "version=\(Self.bundleVersion) mem=\(TaskMemory.summary())",
                              profileID: config.profileID)

        bootQueue.async { [weak self] in
            guard let self else { completionHandler(nil); return }
            self.bringUpInterface(config: config, completionHandler: completionHandler)
        }
    }

    private func startConfiguration(_ options: [String: NSObject]?) -> [String: Any] {
        if let providerConfig = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration {
            return providerConfig
        }
        if let options {
            var flat: [String: Any] = [:]
            for (key, value) in options { flat[key] = value }
            return flat
        }
        return [:]
    }

    /// Runs off the main thread.
    ///
    /// Order matters: the interface goes up first and `completionHandler` fires
    /// as soon as the system answers, then the core boots in the background.
    /// Doing it the other way round put a multi-second block in front of the
    /// callback, which is the shape of a start the system cancels.
    private func bringUpInterface(config: TunnelConfig,
                                  completionHandler: @escaping (Error?) -> Void) {
        let profileID = config.profileID
        TunnelDiagnostics.log("ext", "configuring the interface (mem=\(TaskMemory.summary()))", profileID: profileID)

        // Empty push = the route-less fallback interface. The membership loop
        // upgrades it to the real SDWAN routes as soon as the push arrives, so
        // there is no reason to wait for it here.
        applySettings(push: "") { [weak self] error in
            guard let self else { completionHandler(nil); return }
            if let error {
                let text = "隧道接口配置失败: \(TunnelDiagnostics.describe(error))"
                TunnelDiagnostics.log("ext", "FATAL \(text)", profileID: profileID)
                TunnelDiagnostics.recordFailure(text, profileID: profileID)
                Log.tunnel.error("interface settings failed: \(error.localizedDescription, privacy: .public)")
                self.running = false
                completionHandler(error)
                return
            }
            TunnelDiagnostics.log("ext", "interface up (base, routes=\(self.currentRoutes.count) "
                                  + "mtu=\(self.currentMTU) mem=\(TaskMemory.summary()))",
                                  profileID: profileID)
            self.startPumps()
            self.startLoops()
            // Hand control back before the core boots: the tunnel is a usable
            // interface from here on, and the app can talk to the provider.
            completionHandler(nil)
            self.startCore(config: config)
        }
    }

    /// Boots the Go core. Called after `completionHandler`, so a slow or failing
    /// core can no longer hold up the tunnel start.
    private func startCore(config: TunnelConfig) {
        let profileID = config.profileID
        TunnelDiagnostics.log("ext", "booting core mem=\(TaskMemory.summary())", profileID: profileID)

        do {
            try bridge.start(config: config)
        } catch {
            let text = "Go 核心启动失败: \(TunnelDiagnostics.describe(error))"
            TunnelDiagnostics.log("ext", "FATAL \(text)", profileID: profileID)
            TunnelDiagnostics.recordFailure(text, profileID: profileID)
            Log.tunnel.error("go core start failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        TunnelDiagnostics.log("ext", "core spawned, login continues in the background "
                              + "(mem=\(TaskMemory.summary()))", profileID: profileID)

        if config.serverHost != Profile.defaultServerHost || config.serverPort != Profile.defaultServerPort {
            do {
                try bridge.setServer(host: config.serverHost, port: config.serverPort)
            } catch {
                TunnelDiagnostics.log("ext", "setServer failed: \(TunnelDiagnostics.describe(error))",
                                      profileID: profileID)
            }
        }

        applyQueuedCommands(profileID: profileID)
        applyIPv6TranslationIfNeeded()
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        Log.tunnel.info("stopTunnel reason=\(reason.rawValue, privacy: .public)")
        let profileID = tunnelConfig?.profileID
        TunnelDiagnostics.log("ext", "stopTunnel reason=\(reason.rawValue) (\(Self.reasonLabel(reason)))",
                              profileID: profileID)
        // A system-initiated teardown is the one failure the app can never see
        // any other way: no callback carries it, the status just goes grey.
        // 1 = userInitiated, 12 = userLogoff, 13 = userSwitch. Compared by raw
        // value because the SDK's Swift surface does not expose every case name.
        if ![1, 12, 13].contains(reason.rawValue) {
            TunnelDiagnostics.recordFailure("隧道被系统停止: \(Self.reasonLabel(reason)) (reason=\(reason.rawValue))",
                                            profileID: profileID)
        }
        running = false
        bridge.stop()
        publishStatus()
        completionHandler()
    }

    private static var bundleVersion: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "\(short)(\(build))"
    }

    /// `NEProviderStopReason` has no printable form, and the number alone means
    /// nothing when it comes back in a bug report. Switching on `rawValue` keeps
    /// this compiling across SDKs instead of depending on a case that a given
    /// Xcode version may not have declared yet.
    private static func reasonLabel(_ reason: NEProviderStopReason) -> String {
        switch reason.rawValue {
        case 0: return "none"
        case 1: return "用户主动断开"
        case 2: return "providerFailed（扩展自己报告失败）"
        case 3: return "无网络"
        case 4: return "网络不可恢复地切换"
        case 5: return "配置被禁用"
        case 6: return "认证被取消"
        case 7: return "配置无效"
        case 8: return "空闲超时"
        case 9: return "配置被停用"
        case 10: return "配置被移除"
        case 11: return "被同一标识的新实例取代"
        case 12: return "用户注销"
        case 13: return "用户切换"
        case 14: return "底层连接建立失败"
        case 15: return "系统休眠"
        case 16: return "App 更新"
        default: return "未知"
        }
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        let reply = handle(command: messageData)
        completionHandler?(reply)
    }

    override func sleep(completionHandler: @escaping () -> Void) {
        // The OS may kill the extension while the device sleeps; keep the core
        // running so the websocket re-establishes on wake.
        completionHandler()
    }

    override func wake() {
        publishStatus()
    }

    // MARK: - Configuration

    private static func decodeConfig(_ raw: [String: Any]) -> TunnelConfig? {
        if let jsonString = raw["config"] as? String,
           let data = jsonString.data(using: .utf8),
           let config = try? JSONDecoder().decode(TunnelConfig.self, from: data) {
            return config
        }
        // Tolerate the flat dictionary form as a fallback.
        guard let id = raw["profileID"] as? String, let uuid = UUID(uuidString: id),
              let nodeName = raw["nodeName"] as? String,
              let token = raw["token"] as? String,
              let baseDir = raw["baseDir"] as? String else { return nil }
        return TunnelConfig(profileID: uuid,
                            baseDir: baseDir,
                            token: token,
                            nodeName: nodeName,
                            serverHost: raw["serverHost"] as? String ?? Profile.defaultServerHost,
                            serverPort: raw["serverPort"] as? Int ?? Profile.defaultServerPort,
                            shareBandwidth: raw["shareBandwidth"] as? Int ?? 10,
                            logLevel: raw["logLevel"] as? Int ?? 1,
                            ipv6Translation: raw["ipv6Translation"] as? Bool)
    }

    /// Apply an SDWAN push to the tunnel interface. Runs on `settingsQueue`.
    private func applySettings(push: String, completion: @escaping (Error?) -> Void) {
        settingsQueue.async { [weak self] in
            guard let self, self.running else { completion(nil); return }
            // Prefer the name the core actually registered under: the server may
            // append a suffix when the profile's name is already taken, and the
            // SDWAN membership is matched by name.
            let nodeName = self.registeredNodeName.isEmpty
                ? (self.tunnelConfig?.nodeName ?? "")
                : self.registeredNodeName
            let profileID = self.tunnelConfig?.profileID

            if push.isEmpty {
                guard !self.networkSettingsApplied else { completion(nil); return }
                self.setSettingsWithFallback(TunnelNetworking.fallbackSettings(mtu: self.currentMTU),
                                             tag: "fallback",
                                             profileID: profileID) { error in
                    if error == nil {
                        // The route-less interface is a real state, not a
                        // placeholder: record it so an export taken before the
                        // membership lands says "no routes yet" instead of
                        // showing nothing at all.
                        self.recordRoutes(tag: "fallback",
                                          virtualIPv4: self.currentIPv4 ?? "",
                                          mtu: self.currentMTU,
                                          included: [],
                                          excluded: [])
                    }
                    completion(error)
                }
                return
            }

            do {
                let result = try TunnelNetworking.build(json: push, nodeName: nodeName)
                let signature = "\(result.virtualIPv4)|\(result.includedRoutes.joined(separator: ","))|\(result.config.mtu ?? 1420)"
                guard signature != self.lastAppliedSignature else { completion(nil); return }

                self.setSettingsWithFallback(result.settings, tag: "sdwan", profileID: profileID) { error in
                    if error == nil {
                        self.lastAppliedSignature = signature
                        self.currentRoutes = result.includedRoutes
                        self.currentMTU = result.config.mtu ?? self.currentMTU
                        self.currentIPv6 = result.virtualIPv6
                        self.currentIPv6Prefix = result.virtualIPv6Prefix
                        self.currentIPv4 = result.virtualIPv4
                        // NAT46 needs the ULA prefix and the virtual address,
                        // which only exist once a real membership has been
                        // applied - so it is enabled here, not at boot.
                        self.applyIPv6TranslationIfNeeded()
                        // The one line that answers "why does nothing enter the
                        // tunnel". `routes=` on its own cannot tell a route the
                        // membership never sent from one this device subtracted
                        // because it already owns that network; `local=` and
                        // `skipped=` can.
                        TunnelDiagnostics.log("ext",
                            "routes applied: in=[\(result.includedRoutes.joined(separator: ","))]"
                            + " out=[\(result.excludedRoutes.joined(separator: ","))]"
                            + " local=[\(result.localNets.joined(separator: ","))]"
                            + " skipped=[\(result.skippedResources.joined(separator: ","))]",
                            profileID: profileID)
                        if !result.skippedResources.isEmpty {
                            // A resource that overlaps the phone's own LAN is
                            // reachable on the physical interface and will never
                            // show up in flow= or tun=. Say so once, by name, so
                            // "peer hosts answer but the core is idle" stops
                            // being mistaken for a broken tunnel.
                            TunnelDiagnostics.log("ext",
                                "\(result.skippedResources.count) peer resource(s) left on the physical interface"
                                + " because this device already has that network: "
                                + result.skippedResources.joined(separator: ","),
                                profileID: profileID)
                        }
                        self.recordRoutes(tag: "sdwan",
                                          virtualIPv4: result.virtualIPv4,
                                          mtu: result.config.mtu ?? self.currentMTU,
                                          included: result.includedRoutes,
                                          excluded: result.excludedRoutes,
                                          localNets: result.localNets,
                                          skipped: result.skippedResources)
                        Log.tunnel.info("tunnel up virtualIP=\(result.virtualIPv4, privacy: .public) routes=\(result.includedRoutes.joined(separator: ","), privacy: .public)")
                    }
                    completion(error)
                }
            } catch {
                // A name mismatch is the failure that looks exactly like "the
                // tunnel connects but carries nothing": the interface comes up
                // as the route-less fallback, so no traffic ever enters it.
                // Record both the name used and the names the server actually
                // sent, so the next report is self-explanatory.
                let detail = TunnelDiagnostics.describe(error)
                let text = "SDWAN 配置失败: \(detail) | 匹配节点=\(nodeName) | \(TunnelNetworking.summary(of: push))"
                TunnelDiagnostics.log("ext", text, profileID: profileID)
                Log.tunnel.error("build settings failed: \(error.localizedDescription, privacy: .public)")
                // A stale or malformed push must not leave the extension without
                // an interface: fall back once, then keep going.
                if !self.networkSettingsApplied {
                    self.setSettingsWithFallback(TunnelNetworking.fallbackSettings(mtu: self.currentMTU),
                                                 tag: "fallback-after-bad-push",
                                                 profileID: profileID) { fallbackError in
                        completion(fallbackError ?? error)
                    }
                } else {
                    completion(error)
                }
            }
        }
    }

    /// Persists the route table this extension just put into effect.
    ///
    /// Written after `setTunnelNetworkSettings` succeeded, so every entry below
    /// is something the system accepted. An export that shows a member's subnet
    /// missing here proves the route was never requested - which is a different
    /// fault from a route that is present and still does not work.
    private func recordRoutes(tag: String,
                              virtualIPv4: String,
                              mtu: Int,
                              included: [String],
                              excluded: [String],
                              localNets: [String] = [],
                              skipped: [String] = []) {
        guard let profileID = tunnelConfig?.profileID else { return }
        let snapshot = RouteSnapshot(appliedAt: ISO8601DateFormatter().string(from: Date()),
                                     tag: tag,
                                     virtualIPv4: virtualIPv4,
                                     mtu: mtu,
                                     included: included,
                                     excluded: excluded,
                                     localNets: localNets,
                                     skipped: skipped)
        AppGroup.write(snapshot, to: AppGroup.routeConfigURL(profileID))
    }

    /// Applies one settings object, and on rejection retries with the minimal
    /// interface. A single unusable route or DNS entry must not cost the whole
    /// tunnel: the untried combinations are exactly what produced a silent
    /// `.disconnected` before, with the reason buried in the system console.
    private func setSettingsWithFallback(_ settings: NEPacketTunnelNetworkSettings,
                                         tag: String,
                                         profileID: UUID?,
                                         completion: @escaping (Error?) -> Void) {
        setTunnelNetworkSettings(settings) { [weak self] error in
            guard let self else { completion(nil); return }
            guard let error else {
                self.networkSettingsApplied = true
                TunnelDiagnostics.log("ext", "settings accepted (\(tag))", profileID: profileID)
                completion(nil)
                return
            }

            TunnelDiagnostics.log("ext", "settings rejected (\(tag)): \(TunnelDiagnostics.describe(error))"
                                  + "; retrying with the minimal interface",
                                  profileID: profileID)
            self.setTunnelNetworkSettings(TunnelNetworking.minimalSettings(mtu: self.currentMTU)) { retryError in
                if let retryError {
                    TunnelDiagnostics.log("ext", "minimal interface rejected too: "
                                          + TunnelDiagnostics.describe(retryError),
                                          profileID: profileID)
                    completion(error)
                    return
                }
                self.networkSettingsApplied = true
                self.lastAppliedSignature = "minimal"
                TunnelDiagnostics.log("ext", "settings accepted (minimal)", profileID: profileID)
                completion(nil)
            }
        }
    }

    // MARK: - Pumps

    private func startPumps() {
        readFromTunnel()
        writeToTunnel()
    }

    /// Tunnel -> core.
    private func readFromTunnel() {
        guard running else { return }
        packetFlow.readPackets { [weak self] packets, _ in
            guard let self, self.running else { return }
            autoreleasepool {
                for packet in packets where !packet.isEmpty {
                    self.flowRxPackets += 1
                    self.flowRxBytes += packet.count
                    _ = self.bridge.writePacket(packet)
                }
            }
            self.readFromTunnel()
        }
    }

    /// Core -> tunnel.
    private func writeToTunnel() {
        goToFlowQueue.async { [weak self] in
            guard let self else { return }
            var written = 0
            var starved = 0
            while self.running {
                autoreleasepool {
                    // A 400 ms timeout is the normal case: the core only has a
                    // packet when a peer sent one. The guard returns from this
                    // iteration, not from the pump, and the counter is what tells
                    // "no traffic" apart from "the pump died".
                    guard let packet = self.bridge.readPacket(timeoutMs: 400), !packet.isEmpty else {
                        starved += 1
                        return
                    }
                    written += 1
                    self.pumpTxPackets += 1
                    self.pumpTxBytes += packet.count
                    let proto: Int32 = packet.first.map { $0 >> 4 == 4 ? AF_INET : AF_INET6 } ?? AF_INET
                    self.packetFlow.writePackets([packet], withProtocols: [NSNumber(value: proto)])
                }
            }
            TunnelDiagnostics.log("ext", "write pump ended after \(written) packets "
                                  + "(\(starved) idle timeouts)", profileID: self.tunnelConfig?.profileID)
        }
    }

    // MARK: - Background loops

    private func startLoops() {
        let profileID = tunnelConfig?.profileID
        // Membership refreshes: block on the Go side, re-apply on change.
        configQueue.async { [weak self] in
            while let self, self.running {
                let push = self.bridge.waitSDWANConfig(timeoutMs: 3000)
                if !push.isEmpty {
                    TunnelDiagnostics.log("ext", "membership push: \(push.count) bytes", profileID: profileID)
                    self.lastPush = push
                    self.applySettings(push: push) { _ in }
                }
            }
            TunnelDiagnostics.log("ext", "membership loop exited", profileID: profileID)
        }
        // Status snapshot for the app UI, plus a heartbeat for the first 30
        // seconds. The heartbeat is how a dead extension is told apart from a
        // stuck one: if the trace simply stops, the process was killed; if the
        // beats keep coming, the code is alive and stuck somewhere specific.
        statusQueue.async { [weak self] in
            var beat = 0
            while let self, self.running {
                self.publishStatus()
                beat += 1
                // Verbose for the first thirty seconds, then one line every
                // thirty for as long as the tunnel runs.
                //
                // This used to stop at beat 15. That made every counter in it a
                // measurement of the startup window - taken before any peer
                // tunnel exists and before anyone pings - so flow= and tun= read
                // 0/0 in every report regardless of whether traffic was flowing.
                // Four rounds of diagnosis treated that zero as evidence.
                let verbose = beat <= 15
                if verbose || beat % 15 == 0 {
                    // Returning freed spans to the OS is the only lever against a
                    // jetsam kill from Go: the runtime keeps released memory
                    // mapped, and the limit is on footprint, not on live heap.
                    var pressure = ""
                    if let usage = TaskMemory.current(), usage.residentBytes > Self.memoryPressureBytes {
                        let before = usage.residentBytes
                        _ = self.bridge.freeOSMemory()
                        let after = TaskMemory.current()?.residentBytes ?? 0
                        pressure = " pressure=\(before / 1_048_576)->\(after / 1_048_576)MB"
                    }
                    let snapshot = self.bridge.status()
                    TunnelDiagnostics.log("ext", "hb \(beat)\(verbose ? "" : " tick") "
                                          + "mem=\(TaskMemory.summary()) "
                                          + "settings=\(self.networkSettingsApplied ? "up" : "down")"
                                          + " flow=rx\(self.flowRxPackets)/tx\(self.pumpTxPackets)"
                                          + " tun=\(snapshot.tunRxBytes)/\(snapshot.tunTxBytes)"
                                          + " apps=\(snapshot.sdwanAppsLive)/\(snapshot.sdwanApps)"
                                          + pressure,
                                          profileID: profileID)
                }
                Thread.sleep(forTimeInterval: 2)
            }
            TunnelDiagnostics.log("ext", "status loop exited", profileID: profileID)
        }
    }

    /// Turns NAT46 on when the profile asked for it. Safe to call repeatedly.
    private func applyIPv6TranslationIfNeeded() {
        guard let tunnelConfig, tunnelConfig.ipv6Translation == true else { return }
        guard let prefix = currentIPv6Prefix, let local = currentIPv4 else {
            Log.tunnel.info("nat46 requested but the tunnel has no ULA/virtual IP yet")
            return
        }
        do {
            try bridge.setIPv6Translation(enabled: true, prefix: prefix, localIPv4: local)
            Log.tunnel.info("nat46 enabled \(prefix, privacy: .public) local=\(local, privacy: .public)")
        } catch {
            Log.tunnel.error("nat46 enable failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func publishStatus() {
        guard let tunnelConfig else { return }
        let state = bridge.state()
        if !state.running || !state.error.isEmpty {
            let current = "running=\(state.running) online=\(state.online) error=\(state.error)"
            if current != lastCoreError {
                lastCoreError = current
                TunnelDiagnostics.log("core", current, profileID: tunnelConfig.profileID)
                if !state.running && !state.error.isEmpty {
                    TunnelDiagnostics.recordFailure("核心未在线: \(state.error)", profileID: tunnelConfig.profileID)
                }
            }
        } else if !lastCoreError.isEmpty {
            lastCoreError = ""
            // The core came back on its own (a stale heartbeat, a re-login):
            // the recorded reason no longer describes this tunnel.
            TunnelDiagnostics.clearFailure(profileID: tunnelConfig.profileID)
            TunnelDiagnostics.log("core", "online", profileID: tunnelConfig.profileID)
        }
        var snapshot = bridge.status()
        if !snapshot.node.isEmpty, snapshot.node != registeredNodeName {
            registeredNodeName = snapshot.node
            TunnelDiagnostics.log("ext", "registered as \(snapshot.node)", profileID: tunnelConfig.profileID)
            // The name this run builds its routes from just changed, so the
            // membership we already have may now match. Re-apply it rather than
            // waiting for the server to push again.
            if let push = lastPush, !push.isEmpty {
                TunnelDiagnostics.log("ext", "re-applying the last push for \(snapshot.node)",
                                      profileID: tunnelConfig.profileID)
                applySettings(push: push) { _ in }
            }
        }
        // The core reports the node name it logged in with; before the first
        // status reply the app still needs something to render.
        if snapshot.node.isEmpty { snapshot.node = tunnelConfig.nodeName }
        snapshot.virtualIPv6 = currentIPv6
        AppGroup.write(snapshot, to: AppGroup.statusURL(tunnelConfig.profileID))
    }

    // MARK: - App commands

    private func applyQueuedCommands(profileID: UUID) {
        let queued = CommandQueue.load(profileID)
        guard !queued.isEmpty else { return }
        Log.tunnel.info("applying \(queued.count, privacy: .public) queued commands")
        for command in queued {
            _ = perform(command: command)
        }
        CommandQueue.clear(profileID)
    }

    private func handle(command data: Data) -> Data? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let action = object["action"] as? String else {
            return errorReply("bad command")
        }
        let payload: [String: String] = (object["payload"] as? [String: String]) ?? [:]

        switch action {
        case "status":
            return jsonData(bridge.status())
        case "apps":
            return jsonData(bridge.apps())
        case "log":
            let limit = Int(payload["maxBytes"] ?? "") ?? 96 * 1024
            return errorlessReply(["log": bridge.logTail(maxBytes: limit)])
        case "diag":
            return errorlessReply(["diag": bridge.diagJSON()])
        case "addApp":
            guard let raw = payload["json"], let app = PacketTunnelProvider.decodeForward(raw) else {
                return errorReply("bad app payload")
            }
            do {
                try bridge.addApp(app)
                return errorlessReply(["ok": "1"])
            } catch {
                return errorReply(error.localizedDescription)
            }
        case "deleteApp":
            bridge.deleteApp(protocolName: payload["protocol"] ?? "tcp",
                             srcPort: Int(payload["srcPort"] ?? "") ?? 0)
            return errorlessReply(["ok": "1"])
        case "setEnabled":
            bridge.setEnabled(protocolName: payload["protocol"] ?? "tcp",
                              srcPort: Int(payload["srcPort"] ?? "") ?? 0,
                              enabled: (payload["enabled"] ?? "1") == "1")
            return errorlessReply(["ok": "1"])
        case "setNodeName":
            do {
                try bridge.setNodeName(payload["name"] ?? "")
                return errorlessReply(["ok": "1"])
            } catch {
                return errorReply(error.localizedDescription)
            }
        case "setIPv6Translate":
            let enabled = (payload["enabled"] ?? "0") == "1"
            guard let prefix = currentIPv6Prefix, let local = currentIPv4 else {
                return errorReply("隧道尚未拿到 ULA / 虚拟 IP")
            }
            do {
                try bridge.setIPv6Translation(enabled: enabled, prefix: prefix, localIPv4: local)
                return errorlessReply(["ok": "1"])
            } catch {
                return errorReply(error.localizedDescription)
            }
        case "setShareBandwidth":
            do {
                try bridge.setShareBandwidth(Int(payload["mbps"] ?? "") ?? 0)
                return errorlessReply(["ok": "1"])
            } catch {
                return errorReply(error.localizedDescription)
            }
        default:
            return errorReply("unknown action")
        }
    }

    private func perform(command: QueuedCommand) -> Data? {
        let object: [String: Any] = ["action": command.action, "payload": command.payload]
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return handle(command: data)
    }

    private static func decodeForward(_ raw: String) -> ForwardApp? {
        guard let data = raw.data(using: .utf8) else { return nil }
        if let app = try? JSONDecoder().decode(ForwardApp.self, from: data) { return app }
        // Accept the core's own key style as well.
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func str(_ key: String) -> String? { obj[key] as? String }
        func int(_ key: String) -> Int? { obj[key] as? Int }
        guard let peer = str("peerNode") ?? str("PeerNode"),
              let srcPort = int("srcPort") ?? int("SrcPort") else { return nil }
        return ForwardApp(appName: str("appName") ?? str("AppName") ?? "",
                          peerNode: peer,
                          protocolName: str("protocol") ?? str("Protocol") ?? "tcp",
                          srcPort: srcPort,
                          dstHost: str("dstHost") ?? str("DstHost") ?? "127.0.0.1",
                          dstPort: int("dstPort") ?? int("DstPort") ?? srcPort,
                          whitelist: str("whitelist") ?? str("Whitelist") ?? "127.0.0.1",
                          enabled: (obj["enabled"] as? Bool) ?? true,
                          forceRelay: (obj["forceRelay"] as? Bool) ?? false)
    }

    private func jsonData<T: Encodable>(_ value: T) -> Data? {
        try? JSONEncoder().encode(value)
    }

    private func errorlessReply(_ fields: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: fields)
    }

    private func errorReply(_ message: String) -> Data? {
        try? JSONSerialization.data(withJSONObject: ["error": message])
    }
}

enum NEPacketTunnelProviderConfigError: LocalizedError {
    case missingConfiguration

    var errorDescription: String? {
        switch self {
        case .missingConfiguration: return "缺少隧道配置，请在 App 内重新连接"
        }
    }
}
