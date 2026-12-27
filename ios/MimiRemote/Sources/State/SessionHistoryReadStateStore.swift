import Foundation

/// 已读水位按连接 Profile 隔离，避免不同 Mac 上碰巧相同的 thread ID 串读。
/// UserDefaults 只保存每个会话的几个标量水位，不引入数据库或服务端协议。
@MainActor
final class SessionHistoryReadStateStore {
    typealias Storage = ProfileScopedStorage<[SessionID: SessionHistoryReadState]>

    let defaults: UserDefaults
    let key: String

    // Compare the actual bytes on each access. Separate windows or another
    // store may update, migrate or remove a profile between two local saves.
    // Keep at most one small snapshot and never extend the on-disk format.
    private static let reuseByteLimit = 1_024 * 1_024
    private var lastWrite: (bytes: Data, storage: Storage)?

    init(defaults: UserDefaults = .standard, key: String = "agentd.sessionHistoryReadStates") {
        self.defaults = defaults
        self.key = key
    }

    func load(
        profileID: String,
        legacyEndpoint: String,
        profiles: [ConnectionProfile]
    ) -> [SessionID: SessionHistoryReadState] {
        guard var storage = storage() else { return [:] }
        let didMigrate = storage.migrateLegacyValueIfUnique(
            profileID: profileID,
            endpoint: legacyEndpoint,
            profiles: profiles
        )
        if didMigrate {
            persist(storage)
        }
        guard let profileKey = ProfileScopedPersistence.normalizedProfileID(profileID) else {
            return profiles.isEmpty
                ? storage.byEndpoint[AgentAPIClient.normalizedEndpoint(legacyEndpoint)] ?? [:]
                : [:]
        }
        if let value = storage.byProfileID[profileKey] {
            return value
        }
        if profiles.isEmpty {
            return storage.byEndpoint[AgentAPIClient.normalizedEndpoint(legacyEndpoint)] ?? [:]
        }
        return [:]
    }

    func save(_ states: [SessionID: SessionHistoryReadState], profileID: String) {
        guard let profileKey = ProfileScopedPersistence.normalizedProfileID(profileID) else {
            return
        }
        guard var storage = storage() else { return }
        storage.byProfileID[profileKey] = states
        persist(storage)
    }

    func remove(profileID: String) {
        guard let profileKey = ProfileScopedPersistence.normalizedProfileID(profileID) else {
            return
        }
        guard var storage = storage(), storage.byProfileID.removeValue(forKey: profileKey) != nil else {
            return
        }
        persist(storage)
    }

    private func storage() -> Storage? {
        guard let object = defaults.object(forKey: key) else {
            lastWrite = nil
            return Storage()
        }
        // An unreadable value is not an empty store: replacing it could also
        // erase the read markers for all other hosts.
        guard let data = object as? Data else {
            lastWrite = nil
            return nil
        }
        if let lastWrite, lastWrite.bytes == data { return lastWrite.storage }
        lastWrite = nil
        return try? JSONDecoder().decode(Storage.self, from: data)
    }

    private func persist(_ storage: Storage) {
        guard let data = try? JSONEncoder().encode(storage) else {
            return
        }
        defaults.set(data, forKey: key)
        lastWrite = data.count <= Self.reuseByteLimit ? (data, storage) : nil
    }
}
