import Foundation

/// Persists profiles in the App Group container so the tunnel extension can
/// read the same directory tree the app writes.
final class ProfileStore {
    struct File: Codable {
        var profiles: [Profile] = []
        var active: UUID?
    }

    private let url = AppGroup.container.appendingPathComponent("profiles.json")
    private(set) var profiles: [Profile] = []
    private(set) var activeID: UUID?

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
        profiles = file.profiles
        activeID = file.active ?? file.profiles.first?.id
    }

    func save() {
        var file = File()
        file.profiles = profiles
        file.active = activeID
        AppGroup.write(file, to: url)
    }

    func upsert(_ profile: Profile) {
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[index] = profile
        } else {
            profiles.append(profile)
        }
        if activeID == nil { activeID = profile.id }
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
        try? FileManager.default.removeItem(at: AppGroup.profileDirectory(id))
        AppGroup.remove(AppGroup.statusURL(id))
        AppGroup.remove(AppGroup.commandsURL(id))
        save()
    }

    func setActive(_ id: UUID) {
        activeID = id
        save()
    }

    /// A fresh profile gets a readable, unique-ish node name derived from the
    /// device hostname, which is what the console displays as the device.
    static func bootstrapProfile() -> Profile {
        Profile(name: L10n.s("我的设备", "My device"),
                nodeName: Profile.suggestedNodeName(),
                token: "")
    }
}
