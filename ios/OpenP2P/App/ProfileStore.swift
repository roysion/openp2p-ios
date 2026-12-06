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
        migrateLegacyTokensOnDisk()
        let file = AppGroup.read(File.self, from: url) ?? File()
        if file.profiles.isEmpty {
            let boot = ProfileStore.bootstrapProfile()
            profiles = [boot]
            activeID = boot.id
            save()
            return
        }
        profiles = file.profiles.map { profile in
            var copy = profile
            copy.hasToken = TokenVault.hasToken(for: profile.id)
            return copy
        }
        activeID = file.active ?? file.profiles.first?.id
        save()
    }

    /// Earlier builds stored the token inside `profiles.json` (which `Profile`
    /// no longer decodes). Read the raw JSON once, move any secret into the
    /// Keychain keyed by profile id, and let `save()` rewrite the file without it.
    private func migrateLegacyTokensOnDisk() {
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawProfiles = root["profiles"] as? [[String: Any]] else { return }

        var migrated = 0
        for raw in rawProfiles {
            guard let token = raw["token"] as? String,
                  !token.isEmpty,
                  let idString = raw["id"] as? String,
                  let profileID = UUID(uuidString: idString) else { continue }
            // Never overwrite a token the user already re-entered.
            if TokenVault.hasToken(for: profileID) { continue }
            if (try? TokenVault.save(token, for: profileID, requireBiometrics: false)) != nil {
                migrated += 1
            }
        }
        if migrated > 0 {
            Log.app.info("migrated \(migrated, privacy: .public) legacy token(s) into the keychain")
        }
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
