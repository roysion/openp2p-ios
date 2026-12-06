import Foundation
import LocalAuthentication
import Security

/// Token storage: Keychain, this device only, optionally sealed behind
/// biometrics.
///
/// Threat model, stated plainly:
///  * The token never touches `profiles.json` (an App Group file any process in
///    the group could read).
///  * With "require Face ID" on, the item is protected by
///    `SecAccessControl(.biometryCurrentSet)`: even the app cannot read it back
///    without a successful biometric evaluation, and enrolling a new face
///    invalidates the stored item by design.
///  * With the toggle off, the item is still Keychain-resident and only
///    readable after the first unlock following a reboot.
///  * The tunnel extension never reads this store. The token reaches it inside
///    `NETunnelProviderProtocol.providerConfiguration`, written by the app after
///    the biometric gate has passed.
enum TokenVault {

    enum VaultError: LocalizedError {
        case keychain(OSStatus)
        case notFound
        case biometricsUnavailable
        case cancelled

        var errorDescription: String? {
            switch self {
            case .keychain(let status):
                let message = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
                return "钥匙串错误: \(message)"
            case .notFound: return "没有找到 Token，请重新填写"
            case .biometricsUnavailable: return "本设备未启用 Face ID / Touch ID"
            case .cancelled: return "已取消验证"
            }
        }
    }

    private static let service = "cn.openp2p.ios.token"

    // MARK: - Biometrics

    static var biometricsAvailable: Bool {
        let context = LAContext()
        var error: NSError?
        return context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
    }

    static var biometryLabel: String {
        let context = LAContext()
        var error: NSError?
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
        switch context.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        default: return "生物识别"
        }
    }

    /// Presents the system biometric prompt and hands back the authenticated
    /// context. Reusing that context in `load(...)` is what avoids a second
    /// prompt for an ACL-protected item.
    static func authenticate(reason: String) async -> Result<LAContext, VaultError> {
        let context = LAContext()
        context.localizedCancelTitle = "取消"
        context.localizedFallbackTitle = "使用密码"
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) else {
            return .failure(.biometricsUnavailable)
        }
        do {
            let ok = try await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,
                                                      localizedReason: reason)
            return ok ? .success(context) : .failure(.cancelled)
        } catch {
            return .failure(.cancelled)
        }
    }

    // MARK: - CRUD

    private static func baseQuery(profileID: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: profileID.uuidString,
        ]
    }

    static func save(_ token: String, for profileID: UUID, requireBiometrics: Bool) throws {
        guard let data = token.data(using: .utf8) else {
            throw VaultError.keychain(errSecParam)
        }
        // Delete first: the protection class is part of the item identity.
        SecItemDelete(baseQuery(profileID: profileID) as CFDictionary)

        var attributes = baseQuery(profileID: profileID)
        attributes[kSecValueData as String] = data

        if requireBiometrics {
            var aclError: Unmanaged<CFError>?
            guard let access = SecAccessControlCreateWithFlags(
                nil,
                kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                .biometryCurrentSet,
                &aclError
            ) else {
                throw VaultError.biometricsUnavailable
            }
            attributes[kSecAttrAccessControl as String] = access
        } else {
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }

        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else { throw VaultError.keychain(status) }
    }

    /// Reads the token back.
    ///
    /// For an ACL-protected item the system prompts on its own; when the caller
    /// already authenticated, pass that context in `context` and no second
    /// prompt appears.
    static func load(for profileID: UUID,
                     prompt: String,
                     context: LAContext? = nil) throws -> String {
        var query = baseQuery(profileID: profileID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        let authContext = context ?? LAContext()
        authContext.localizedReason = prompt
        authContext.localizedCancelTitle = "取消"
        query[kSecUseAuthenticationContext as String] = authContext

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data, let token = String(data: data, encoding: .utf8) else {
                throw VaultError.notFound
            }
            return token
        case errSecItemNotFound:
            throw VaultError.notFound
        case errSecUserCanceled, errSecAuthFailed:
            throw VaultError.cancelled
        default:
            throw VaultError.keychain(status)
        }
    }

    static func delete(for profileID: UUID) {
        SecItemDelete(baseQuery(profileID: profileID) as CFDictionary)
    }

    static func hasToken(for profileID: UUID) -> Bool {
        var query = baseQuery(profileID: profileID)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = false
        // Existence checks must never raise a biometric prompt.
        query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        return status == errSecSuccess || status == errSecInteractionNotAllowed
    }
}
