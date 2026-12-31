import Foundation

/// App 与通知扩展之间共享的「短标签 → 会话标题」缓存。
///
/// 隐私边界：推送 Provider 只发枚举与摘要，永远拿不到标题、项目名或主机名。
/// 这些文案只在设备上由 App 写进 App Group 容器，再由通知扩展在展示前读出来
/// 改写通知。文件里只存摘要键加标题 / 项目 / 主机 / 运行时，绝不存 thread id、
/// prompt 或工作目录路径。
///
/// 这个文件同时编译进通知扩展，只允许依赖 Foundation。
struct NotificationTitleCache: Codable, Equatable {
    static let schemaVersion = 2
    static let appGroupID = "group.com.gaixianggeng.mimi"
    static let fileName = "notification-titles-v2.json"
    static let legacyFileName = "notification-titles-v1.json"
    static let sourcesFileName = "notification-sources-v2.json"
    /// 在全部来源间共享预算。
    static let maxEntries = 400

    struct Entry: Codable, Equatable {
        static let titleLimit = 120
        static let projectLimit = 64
        static let hostNameLimit = 48

        let title: String
        let project: String
        /// "codex" / "claude" / "deepseek"。扩展改写时以推送里的 runtime 为准，这里仅作兜底。
        let runtime: String
        /// 兼容旧版 Live Activity；通知扩展优先从独立来源索引读取最新名称。
        let hostName: String
        let updatedAt: Date

        init(title: String, project: String, runtime: String, hostName: String, updatedAt: Date) {
            self.title = Self.sanitized(title, limit: Self.titleLimit)
            self.project = Self.sanitized(project, limit: Self.projectLimit)
            self.runtime = Self.sanitized(runtime, limit: 16).lowercased()
            self.hostName = Self.sanitized(hostName, limit: Self.hostNameLimit)
            self.updatedAt = updatedAt
        }

        /// 通知只有一行标题；换行与首尾空白进了系统 UI 只会显示成空洞。
        static func sanitized(_ value: String, limit: Int) -> String {
            let flattened = value
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return String(flattened.prefix(limit))
        }
    }

    let schemaVersion: Int
    /// 有接收资格的来源数。
    let profileCount: Int
    /// 键为来源、运行时与会话标签。
    let entries: [String: Entry]

    static let empty = NotificationTitleCache(profileCount: 0, entries: [:])

    init(profileCount: Int, entries: [String: Entry]) {
        self.schemaVersion = Self.schemaVersion
        self.profileCount = max(0, profileCount)
        self.entries = entries
    }

    var showsHostName: Bool { profileCount > 1 }

    /// App Group 容器里的缓存路径。容器不可用（例如 entitlement 缺失）时为 nil，
    /// 所有读写都静默降级，通知回退到 Provider 的通用文案。
    static var defaultFileURL: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupID)?
            .appendingPathComponent(fileName, isDirectory: false)
    }

    // MARK: - 读取

    /// 缺文件、损坏或未来版本一律当作空缓存；扩展只有几秒预算，不做任何修复。
    static func load(fileURL: URL? = defaultFileURL) -> NotificationTitleCache {
        guard let fileURL, let data = try? Data(contentsOf: fileURL) else { return .empty }
        return decode(data) ?? .empty
    }

    static func decode(_ data: Data) -> NotificationTitleCache? {
        try? makeDecoder().decode(NotificationTitleCache.self, from: data)
    }

    /// 分开读取两份索引。来源被撤销后，孤立的标题文件不能让扩展继续显示会话名。
    struct Sources: Codable, Equatable {
        let schemaVersion: Int
        let names: [String: String]

        init(names: [String: String]) {
            schemaVersion = NotificationTitleCache.schemaVersion
            self.names = names.mapValues { Entry.sanitized($0, limit: Entry.hostNameLimit) }
        }

        static func load(fileURL: URL) -> Sources? {
            let file = fileURL.deletingLastPathComponent().appendingPathComponent(sourcesFileName)
            guard let data = try? Data(contentsOf: file),
                  let index = try? makeDecoder().decode(Self.self, from: data),
                  index.schemaVersion == NotificationTitleCache.schemaVersion else { return nil }
            return index
        }

        func write(fileURL: URL) throws {
            let file = fileURL.deletingLastPathComponent().appendingPathComponent(sourcesFileName)
            try NotificationTitleCache.atomicWrite(try makeEncoder().encode(self), to: file)
        }
    }

    struct Lookup {
        enum Outcome: String, Codable, CaseIterable {
            case hit, sourceMissing, sourceCorrupt, sourceUnknown
            case titleMissing, titleCorrupt, titleUnknown, unavailable, timeout
        }

        let outcome: Outcome
        var hostName: String?
        var showsHostName = false
        var entry: Entry?
    }

    /// 扩展只写固定枚举计数。只用于诊断标题缺失，不据此推断设备展示次数。
    enum Statistics {
        private static let lock = NSLock()

        static func record(_ outcome: Lookup.Outcome, fileURL: URL? = defaultFileURL) {
            guard let fileURL else { return }
            lock.withLock {
                var values = counts(fileURL: fileURL)
                values[outcome, default: 0] = min(values[outcome, default: 0] + 1, 1_000_000)
                let file = fileURL.deletingLastPathComponent().appendingPathComponent("notification-lookup-counts.json")
                try? atomicWrite(try JSONEncoder().encode(values), to: file)
            }
        }

        static func counts(fileURL: URL? = defaultFileURL) -> [Lookup.Outcome: Int] {
            guard let file = fileURL?.deletingLastPathComponent().appendingPathComponent("notification-lookup-counts.json"),
                  let data = try? Data(contentsOf: file),
                  let counts = try? JSONDecoder().decode([Lookup.Outcome: Int].self, from: data) else { return [:] }
            return counts.filter { (0...1_000_000).contains($0.value) }
        }
    }

    static func lookup(
        profileTag: String,
        runtime: String,
        sessionTag: String,
        fileURL: URL? = defaultFileURL
    ) -> Lookup {
        guard let fileURL else { return Lookup(outcome: .unavailable) }
        guard let sources = Sources.load(fileURL: fileURL) else {
            let file = fileURL.deletingLastPathComponent().appendingPathComponent(sourcesFileName)
            return Lookup(outcome: FileManager.default.fileExists(atPath: file.path) ? .sourceCorrupt : .sourceMissing)
        }
        guard let name = sources.names[profileTag.lowercased()] else { return Lookup(outcome: .sourceUnknown) }
        guard let data = try? Data(contentsOf: fileURL) else { return Lookup(outcome: .titleMissing, hostName: name) }
        guard let cache = decode(data) else { return Lookup(outcome: .titleCorrupt, hostName: name) }
        let entry = cache.entry(profileTag: profileTag, runtime: runtime, sessionTag: sessionTag)
        return Lookup(
            outcome: entry == nil ? .titleUnknown : .hit,
            hostName: name,
            showsHostName: sources.names.count > 1,
            entry: entry
        )
    }

    /// 16 位标签精确匹配，4 位审批标签只在同一来源和运行时内唯一时才返回。
    func entry(profileTag: String, runtime: String, sessionTag: String) -> Entry? {
        let tag = sessionTag.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let profile = profileTag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !profile.isEmpty, !runtime.isEmpty else { return nil }
        let key = NotificationSessionTag.cacheKey(profileTag: profile, runtime: runtime, sessionTag: tag)
        switch tag.count {
        case 16:
            guard let entry = entries[key], entry.runtime == runtime else { return nil }
            return entry
        case 4:
            var match: Entry?
            for (keyPath, value) in entries where keyPath.hasPrefix(key) && value.runtime == runtime {
                if match != nil { return nil }
                match = value
            }
            return match
        default:
            return nil
        }
    }

    /// v1 使用「来源:会话」键。只接受已验证来源及已知运行时，大小写归一后冲突的键全部忽略。
    static func legacyEntries(fileURL: URL, sources: Sources) -> [String: Entry] {
        struct Legacy: Decodable {
            let schemaVersion: Int
            let entries: [String: Entry]
        }
        let legacyURL = fileURL.deletingLastPathComponent().appendingPathComponent(legacyFileName)
        guard let data = try? Data(contentsOf: legacyURL),
              let old = try? makeDecoder().decode(Legacy.self, from: data),
              old.schemaVersion == 1 else { return [:] }
        var result: [String: Entry] = [:]
        var seen = Set<String>()
        for (rawKey, entry) in old.entries {
            let parts = rawKey.components(separatedBy: ":")
            guard parts.count == 2, parts.allSatisfy({ $0.count == 16 && $0.allSatisfy(\.isHexDigit) }),
                  sources.names[parts[0].lowercased()] != nil,
                  ["codex", "claude", "deepseek"].contains(entry.runtime) else { continue }
            let key = NotificationSessionTag.cacheKey(profileTag: parts[0], runtime: entry.runtime, sessionTag: parts[1])
            result[key] = seen.insert(key).inserted ? entry : nil
        }
        return result
    }

    // MARK: - 写入

    /// 先写临时文件再原子替换：扩展可能在任意时刻读取，绝不能看到写了一半的 JSON。
    /// 条目超过 `maxEntries` 时只保留 `updatedAt` 最新的一批。
    static func write(
        entries: [String: Entry],
        profileCount: Int = 1,
        fileURL: URL? = defaultFileURL
    ) throws {
        guard let fileURL else { return }
        let cache = NotificationTitleCache(profileCount: profileCount, entries: capped(entries))
        try atomicWrite(try makeEncoder().encode(cache), to: fileURL)
    }

    static func atomicWrite(_ data: Data, to fileURL: URL) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS) && !targetEnvironment(macCatalyst)
        // 推送常在锁屏时到达；文件保护必须允许首次解锁后的读取，否则扩展打不开缓存。
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try data.write(to: fileURL, options: options)
    }

    static func clear(fileURL: URL? = defaultFileURL) {
        guard let fileURL else { return }
        let directory = fileURL.deletingLastPathComponent()
        for file in [directory.appendingPathComponent(sourcesFileName), fileURL, directory.appendingPathComponent(legacyFileName)] {
            try? FileManager.default.removeItem(at: file)
        }
    }

    static func capped(
        _ entries: [String: Entry],
        limit: Int = maxEntries,
        prioritized: Set<String> = []
    ) -> [String: Entry] {
        guard entries.count > limit else { return entries }
        // 时间相同时按键排序，保证淘汰结果可复现。
        let kept = entries.sorted { lhs, rhs in
            if prioritized.contains(lhs.key) != prioritized.contains(rhs.key) {
                return prioritized.contains(lhs.key)
            }
            if lhs.value.updatedAt != rhs.value.updatedAt {
                return lhs.value.updatedAt > rhs.value.updatedAt
            }
            return lhs.key < rhs.key
        }.prefix(limit)
        return Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }

    // MARK: - Codable

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case profileCount
        case entries
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let version = try values.decode(Int.self, forKey: .schemaVersion)
        guard version == Self.schemaVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .schemaVersion,
                in: values,
                debugDescription: "Unsupported notification title cache schema"
            )
        }
        self.init(
            profileCount: try values.decodeIfPresent(Int.self, forKey: .profileCount) ?? 0,
            entries: try values.decode([String: Entry].self, forKey: .entries)
        )
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
