import Foundation
import NetworkExtension

/// On-demand rules: start the tunnel automatically when the device joins a
/// trusted Wi-Fi, and keep it off on cellular (or the other way round).
///
/// Stored in the App Group so the decision survives reinstalls of the profile
/// and can be inspected by the extension's logs. Rules are applied to the
/// `NETunnelProviderManager`, which is why this type lives in the app target.
struct OnDemandConfig: Codable, Hashable {

    enum Mode: String, Codable, CaseIterable, Identifiable {
        case off
        case wifiOnly
        case wifiList
        case notCellular

        var id: String { rawValue }

        var title: String {
            switch self {
            case .off: return L10n.s("关闭", "Off")
            case .wifiOnly: return L10n.s("Wi-Fi 上自动连接", "Auto-connect on Wi-Fi")
            case .wifiList: return L10n.s("指定 Wi-Fi 自动连接", "Auto-connect on listed Wi-Fi")
            case .notCellular: return L10n.s("蜂窝网下断开", "Off on cellular")
            }
        }

        var detail: String {
            switch self {
            case .off: return L10n.s("只手动开关隧道", "Tunnel is manual only")
            case .wifiOnly: return L10n.s("连上任意 Wi-Fi 就启动", "Starts whenever Wi-Fi is available")
            case .wifiList: return L10n.s("只在这些 Wi-Fi 下启动（区分大小写）",
                                          "Starts only on these networks (case sensitive)")
            case .notCellular: return L10n.s("蜂窝网下自动停止，回到 Wi-Fi 再启动",
                                             "Stops on cellular, resumes on Wi-Fi")
            }
        }
    }

    var mode: Mode = .off
    var ssids: [String] = []

    static let storageURL = AppGroup.container.appendingPathComponent("ondemand.json")

    static func load() -> OnDemandConfig {
        AppGroup.read(OnDemandConfig.self, from: storageURL) ?? OnDemandConfig()
    }

    func save() {
        AppGroup.write(self, to: OnDemandConfig.storageURL)
    }

    var isEnabled: Bool { mode != .off }

    /// Rules are evaluated in order, first match wins.
    func rules() -> [NEOnDemandRule] {
        switch mode {
        case .off:
            return []

        case .wifiOnly:
            let rule = NEOnDemandRuleConnect()
            rule.interfaceTypeMatch = .wiFi
            return [rule]

        case .wifiList:
            let cleaned = ssids
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !cleaned.isEmpty else {
                // An empty list would mean "never connect", which is never what
                // the user wants; fall back to any Wi-Fi.
                let rule = NEOnDemandRuleConnect()
                rule.interfaceTypeMatch = .wiFi
                return [rule]
            }
            let rule = NEOnDemandRuleConnect()
            rule.interfaceTypeMatch = .wiFi
            rule.ssidMatch = cleaned
            return [rule]

        case .notCellular:
            let stop = NEOnDemandRuleDisconnect()
            stop.interfaceTypeMatch = .cellular
            let start = NEOnDemandRuleConnect()
            start.interfaceTypeMatch = .any
            return [stop, start]
        }
    }
}
