import Foundation

/// What this build can actually do.
///
/// The forward-only package has no `PlugIns/*.appex`, so VPN mode cannot work in
/// it at all: `startVPNTunnel` would look for an extension that is not there.
/// The UI must not offer a mode the binary cannot deliver — that is what made the
/// app install a VPN profile and then appear to do nothing.
enum BuildVariant {

    /// True when a Network Extension is embedded in this bundle.
    static let hasTunnelExtension: Bool = {
        guard let plugins = Bundle.main.builtInPlugInsURL,
              let items = try? FileManager.default.contentsOfDirectory(
                at: plugins, includingPropertiesForKeys: nil) else {
            return false
        }
        return items.contains { $0.pathExtension == "appex" }
    }()

    /// Human-readable summary for Settings / diagnostics.
    static var description: String {
        hasTunnelExtension
            ? L10n.s("完整包（含隧道扩展）", "Full build (tunnel extension included)")
            : L10n.s("仅转发包（无扩展）", "Forward-only build (no extension)")
    }
}
