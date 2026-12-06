import Foundation

/// Persists profiles in the App Group container so the tunnel extension can
/// read the same directory tree the app writes.
///
/// The token is **not** part of this file: it lives in the Keychain
/// (`TokenVault`), keyed by profile id. `Profile.hasToken` only records
/// whether a secret exists, which lets the UI render state without decrypting
/// anything.
final class ProfileStore {
    struct File: Codable {
        var profiles: [Profile] = []
        var active: UUID?
    }

    private let url = AppGroup.container.appendingPathComponent("profiles.json")
    private(set) var profiles: [Profile] = []
    private(set) var activeID: UUID?

    /// Token handed over by the Go core's `run` call; never persisted here.
    var active: Profile? {
        guard let activeID else { return profiles.first }
        return profiles.first { $0.id == activeID } ?? profiles.first
    }

    func load() {
        let file = AppGroup.read(File.self, from: url) ?? File()
        if file.profiles.isEmpty {
            let boot = ProfileStore.bootstrapProfile()
            profiles = [boot]
            activeID = boot.id
            save()
            return
        }
        profiles = migrateLegacyTokens(file.profiles)
        activeID = file.active ?? file.profiles.first?.id
        save()
    }

    /// Earlier builds stored the token in `profiles.json`. Move any such token
    /// into the Keychain and strip it from the file.
    private func migrateLegacyTokens(_ legacy: [Profile]) -> [Profile] {
        var migrated: [Profile] = []
        var changed = false
        for var profile in legacy {
            if !profile.token.isEmpty {
                if (try? TokenVault.save(profile.token,
                                         for: profile.id,
                                         requireBiometrics: false)) != nil {
                    profile.hasToken = true
                    changed = true
                }
                profile.token = ""
            }
            if !profile.hasToken {
                profile.hasToken = TokenVault.hasToken(for: profile.id)
            }
            migrated.append(profile)
        }
        if changed {
            Log.app.info("migrated \(legacy.count, privacy: .public) legacy token(s) into the keychain")
        }
        return migrated
    }

    func save() {
        var file = File()
        file.profiles = profiles.map { profile in
            var copy = profile
            copy.token = ""   // never write the secret to disk
            return copy
        }
        file.active = activeID
        AppGroup.write(file, to: url)
    }

    func upsert(_ profile: Profile) {
        var stored = profile
        stored.token = ""
        stored.hasToken = TokenVault.hasToken(for: profile.id)
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[index] = stored
        } else {
            profiles.append(stored)
        }
        if activeID == nil { activeID = stored.id }
        save()
    }

    func delete(_ id: UUID) {
        profiles.removeAll { $0.id == id }
        if activeID == id { activeID = profiles.first?.id }
        if profiles.isEmpty {
            let boot = ProfileStore.bootstrapProfile()
            profiles = [boot]
            activeID = boot.id
        }
        TokenVault.delete(for: id)
        try? FileManager.default.removeItem(at: AppGroup.profileDirectory(id))
        AppGroup.remove(AppGroup.statusURL(id))
        AppGroup.remove(AppGroup.commandsURL(id))
        save()
    }

    func setActive(_ id: UUID) {
        activeID = id
        save()
    }

    func token(for profile: Profile, prompt: String) throws -> String {
        try TokenVault.load(for: profile.id, prompt: prompt)
    }

    /// A fresh profile gets a readable, unique-ish node name derived from the
    /// device hostname, which is what the console displays as the device.
    static func bootstrapProfile() -> Profile {
        Profile(name: L10n.s("我的设备", "My device"),
                nodeName: Profile.suggestedNodeName())
    }
}
