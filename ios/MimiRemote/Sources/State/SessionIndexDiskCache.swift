import CryptoKit
import Foundation

/// 磁盘缓存中单条会话的最小列表渲染快照。
///
/// 严格守住隐私与状态真实性边界：
/// - 仅保存会话列表渲染必需的非敏感精简字段；
/// - 绝不落盘凭据、Token、Endpoint、聊天正文、附件、审批载荷、待输入请求或活跃 Turn ID；
/// - 落盘与回放双端均把运行中 / 等待中状态保守降级为 `idle`，绝不伪造实时思考中或耗时。
struct CachedSessionIndexRecord: Codable, Equatable, Sendable {
    // title 可能来自首条消息或其首行，preview 是正文。不要在这个类型中添加自由文本、
    // 分支名或远端路径。工作区名称和目录由当前档案已经记住的工作区提供。
    let id: SessionID
    let projectID: String
    let status: String
    let runtimeProvider: String
    let createdAt: Date?
    let updatedAt: Date?
    let recencyAt: Date?
    let parentSessionID: String?
    let sessionOrigin: String?
    let isPinned: Bool
    let wasActiveAtCapture: Bool
    // 部分工作区刷新成功时，不给超时工作区的旧行续期。缺省值沿用快照时间。
    var lastConfirmedAt: Date?

    static func isOpaqueID(_ value: String) -> Bool {
        // 只接受协议标识符。服务端有时以 cwd 兜底 projectID，不能把路径或地址当作 ID。
        !value.isEmpty && value.utf8.count <= 160 && value.utf8.allSatisfy { byte in
            switch byte {
            case 48...57, 65...90, 97...122, 45, 95: true
            default: false
            }
        }
    }

    static func canCache(_ session: AgentSession) -> Bool {
        isOpaqueID(session.id) && isOpaqueID(session.projectID)
            && session.source != "local" && session.source != "debug"
            && !session.isSubagentThread
            && RuntimeFeatureSupport.isKnownRuntimeProvider(session.runtimeProvider ?? session.source)
    }

    var isSafeRecord: Bool {
        Self.isOpaqueID(id) && Self.isOpaqueID(projectID)
            && Self.isSafePersistedTerminalStatus(status)
            && RuntimeFeatureSupport.knownRuntimeProviderSet.contains(runtimeProvider)
            && (parentSessionID.map(Self.isOpaqueID) ?? true)
            && (sessionOrigin == nil || sessionOrigin == "cli" || sessionOrigin == "other")
    }

    var orderingDate: Date {
        recencyAt ?? updatedAt ?? createdAt ?? .distantPast
    }

    /// 将磁盘记录安全回放为列表展示用的轻量 `AgentSession`。
    /// 即使磁盘记录本身包含旧版或手动写入的 running / waiting 状态，回放时也强制降级为 `idle`
    /// 并清空一切活跃回合、审批卡、输入请求与外部持有状态，对齐 #1687 真实性边界。
    func hydratedSession(in workspace: AgentWorkspace) -> AgentSession {
        let title: String
        if let timestamp = createdAt ?? updatedAt ?? recencyAt {
            title = L10n.text("ui.session") + " · " + timestamp.formatted(date: .abbreviated, time: .shortened)
        } else {
            title = L10n.text("ui.unnamed_session")
        }
        return AgentSession(
            id: id,
            projectID: workspace.id,
            project: workspace.name,
            dir: workspace.path,
            title: title,
            status: Self.downgradedStatus(from: status, wasActive: wasActiveAtCapture),
            source: runtimeProvider,
            runtimeProvider: runtimeProvider,
            harnessModelSelection: nil,
            resumeID: id,
            createdAt: createdAt,
            updatedAt: updatedAt,
            recencyAt: recencyAt,
            preview: nil,
            activeTurnID: nil,
            lastSeq: nil,
            revision: nil,
            usage: nil,
            rateLimit: nil,
            pendingApproval: nil,
            pendingUserInput: nil,
            goal: nil,
            appServerSessionID: nil,
            parentThreadID: nil,
            isSubagent: false,
            agentNickname: nil,
            agentRole: nil,
            canAcceptDirectInput: nil,
            claudeOwner: nil,
            writerHeldElsewhere: nil,
            externalSyncState: nil,
            spawnedFromThreadID: Self.normalizedOptionalID(parentSessionID, excluding: id),
            sessionOrigin: sessionOrigin,
            cwdMissing: nil,
            context: nil
        )
    }

    static func isActiveOrWaiting(session: AgentSession) -> Bool {
        if session.isRunning
            || session.activityState.isRunning
            || session.activityState.needsYou
            || session.activeTurnID != nil
            || session.pendingApproval != nil
            || session.pendingUserInput != nil
            || session.claudeOwner?.isBusy == true
            || session.claudeOwner?.waitingReason != nil {
            return true
        }
        return !isSafePersistedTerminalStatus(session.status)
    }

    static func downgradedStatus(from rawStatus: String, wasActive: Bool) -> String {
        guard !wasActive else {
            return SessionStatus.idle.rawValue
        }
        let normalized = rawStatus.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case SessionStatus.idle.rawValue,
             SessionStatus.completed.rawValue,
             SessionStatus.history.rawValue,
             SessionStatus.closed.rawValue,
             SessionStatus.failed.rawValue:
            return normalized
        default:
            // running / in_progress / waiting_for_approval / waiting_for_input / draft / unknown
            // 一律保守降级为空闲态，绝不把过期缓存伪装成仍在运行或等待交互。
            return SessionStatus.idle.rawValue
        }
    }

    private static func isSafePersistedTerminalStatus(_ rawStatus: String) -> Bool {
        switch rawStatus.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case SessionStatus.idle.rawValue,
             SessionStatus.completed.rawValue,
             SessionStatus.history.rawValue,
             SessionStatus.closed.rawValue,
             SessionStatus.failed.rawValue:
            return true
        default:
            return false
        }
    }

    private static func normalizedOptionalID(_ raw: String?, excluding selfID: String) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              isOpaqueID(trimmed),
              trimmed != selfID else {
            return nil
        }
        return trimmed
    }
}

extension CachedSessionIndexRecord {
    init?(session: AgentSession, isPinned: Bool) {
        guard Self.canCache(session) else { return nil }
        let wasActive = Self.isActiveOrWaiting(session: session)
        let origin = session.sessionOrigin?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.init(
            id: session.id,
            projectID: session.projectID,
            status: Self.downgradedStatus(from: session.status, wasActive: wasActive),
            runtimeProvider: CodexAppServerSessionRuntime.normalizedRuntimeProvider(session.runtimeProvider ?? session.source),
            createdAt: session.createdAt,
            updatedAt: session.updatedAt,
            recencyAt: session.recencyAt,
            parentSessionID: Self.normalizedOptionalID(session.spawnedFromThreadID, excluding: session.id),
            sessionOrigin: origin == "cli" || origin == "other" ? origin : nil,
            isPinned: isPinned,
            wasActiveAtCapture: wasActive
        )
    }
}

struct SessionIndexDiskCacheSnapshot: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 2

    let schemaVersion: Int
    let profileID: String
    let capturedAt: Date
    let sessions: [CachedSessionIndexRecord]

    init(
        schemaVersion: Int = Self.currentSchemaVersion,
        profileID: String,
        capturedAt: Date,
        sessions: [CachedSessionIndexRecord]
    ) {
        self.schemaVersion = schemaVersion
        self.profileID = profileID
        self.capturedAt = capturedAt
        self.sessions = sessions
    }
}

/// 按 `profileID` 隔离的轻量本地会话索引磁盘缓存（Stale-While-Revalidate）。
///
/// - 预算约束：每主机条数上限（默认 150）、每主机字节上限（默认 512 KiB）、最多保留 5 台主机（LRU）、7 天 TTL 与显式 schemaVersion 校验。
/// - 安全与并发：原子落盘 + iOS 首次解锁后文件保护 + 排除 iCloud 备份；通过单调 profile 代次防止后台写与删除/清理竞态复活旧缓存。
final class SessionIndexDiskCache: @unchecked Sendable {
    struct Configuration: Equatable, Sendable {
        var maxSessionsPerHost: Int
        var maxBytesPerHost: Int
        var maxRetainedHosts: Int
        var ttl: TimeInterval

        static let `default` = Configuration(
            maxSessionsPerHost: 150,
            maxBytesPerHost: 512 * 1_024,
            maxRetainedHosts: 5,
            ttl: 7 * 24 * 60 * 60
        )

        init(
            maxSessionsPerHost: Int = 150,
            maxBytesPerHost: Int = 512 * 1_024,
            maxRetainedHosts: Int = 5,
            ttl: TimeInterval = 7 * 24 * 60 * 60
        ) {
            self.maxSessionsPerHost = max(1, maxSessionsPerHost)
            self.maxBytesPerHost = max(256, maxBytesPerHost)
            self.maxRetainedHosts = max(1, maxRetainedHosts)
            self.ttl = max(1, ttl)
        }
    }

    private struct ManifestEntry: Codable, Equatable {
        let fileName: String
        var lastAccessedAt: Date
        var capturedAt: Date
    }

    private struct Manifest: Codable, Equatable {
        var schemaVersion: Int = SessionIndexDiskCacheSnapshot.currentSchemaVersion
        var hostsByKey: [String: ManifestEntry] = [:]
    }

    static let manifestFileName = "manifest.json"

    let directoryURL: URL
    let configuration: Configuration

    private let fileManager: FileManager
    private let lock = NSLock()
    private let ioQueue = DispatchQueue(
        label: "com.gaixianggeng.mimi.session-index-disk-cache",
        qos: .utility
    )
    private var mutationGenerationByProfileKey: [String: UInt64] = [:]
    // 局部删除必须作用在已登记的最新快照上，否则会把其它工作区一并退回上次落盘的版本。
    private var pendingSnapshots: [String: SessionIndexDiskCacheSnapshot] = [:]

    init(
        directoryURL: URL? = nil,
        configuration: Configuration = .default,
        fileManager: FileManager = .default
    ) {
        self.configuration = configuration
        self.fileManager = fileManager
        if let directoryURL {
            self.directoryURL = directoryURL
        } else {
            let base = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? fileManager.temporaryDirectory
            self.directoryURL = base
                .appendingPathComponent("MimiRemote", isDirectory: true)
                .appendingPathComponent("SessionIndexCache", isDirectory: true)
                // 保持原目录，读取时才能按 schemaVersion 清除旧的宽字段快照。
                .appendingPathComponent("v1", isDirectory: true)
        }
    }

    func snapshotFileURL(for profileID: String) -> URL {
        directoryURL.appendingPathComponent(Self.profileFileName(for: profileID), isDirectory: false)
    }

    /// 同步读取指定主机的有效快照；遇到损坏、版本不匹配、归属不符或 TTL 过期时自动清理并返 nil。
    func load(profileID: String, now: Date = Date()) -> SessionIndexDiskCacheSnapshot? {
        guard let normalizedProfileID = Self.normalizedProfileID(profileID) else {
            return nil
        }
        let profileKey = Self.profileKeyHash(for: normalizedProfileID)
        return withLock {
            // A → B → A 可能早于后台写盘。已登记的空页也优先于磁盘旧数据。
            if let pending = pendingSnapshots[profileKey] {
                return validSnapshot(pending, profileID: normalizedProfileID, now: now)
            }
            guard let snapshot = readSnapshotLocked(profileID: normalizedProfileID, profileKey: profileKey, now: now) else {
                deleteSnapshotLocked(profileKey: profileKey)
                return nil
            }

            var manifest = loadManifestLocked()
            manifest.hostsByKey[profileKey] = ManifestEntry(
                fileName: "\(profileKey).json",
                lastAccessedAt: now,
                capturedAt: snapshot.capturedAt
            )
            saveManifestLocked(manifest)
            return snapshot
        }
    }

    /// 同步裁剪并原子落盘指定主机的轻量会话快照。
    @discardableResult
    func save(
        profileID: String,
        records: [CachedSessionIndexRecord],
        capturedAt: Date = Date(),
        now: Date? = nil
    ) -> Bool {
        guard let normalizedProfileID = Self.normalizedProfileID(profileID) else {
            return false
        }
        let effectiveNow = now ?? capturedAt
        let profileKey = Self.profileKeyHash(for: normalizedProfileID)
        let (generation, boundedRecords) = registerWrite(
            profileKey: profileKey, profileID: normalizedProfileID, records: records, capturedAt: capturedAt
        )
        let encoded = encodeFittingByteBudget(
            profileID: normalizedProfileID,
            records: boundedRecords,
            capturedAt: capturedAt
        )
        return withLock {
            return commitEncodedSnapshotLocked(
                encoded: encoded,
                profileKey: profileKey,
                capturedAt: capturedAt,
                now: effectiveNow,
                expectedGeneration: generation
            )
        }
    }

    /// 便捷入口：直接从 `AgentSession` 数组构建最小字段快照并落盘。
    @discardableResult
    func save(
        profileID: String,
        sessions: [AgentSession],
        pinnedSessionIDs: Set<SessionID> = [],
        archivedSessionIDs: Set<SessionID> = [],
        capturedAt: Date = Date(),
        now: Date? = nil
    ) -> Bool {
        let records = sessions.compactMap { session -> CachedSessionIndexRecord? in
            guard !archivedSessionIDs.contains(session.id) else { return nil }
            return CachedSessionIndexRecord(
                session: session,
                isPinned: pinnedSessionIDs.contains(session.id)
            )
        }
        return save(profileID: profileID, records: records, capturedAt: capturedAt, now: now)
    }

    /// 同步领取单调写代次并把编码与原子落盘投递到后台串行队列，不阻塞 MainActor；
    /// 若落盘前同主机发生删除、工作区移除或更新写入，自动丢弃过时任务，杜绝异步竞态复活。
    func enqueueBackgroundSave(
        profileID: String,
        records: [CachedSessionIndexRecord],
        capturedAt: Date = Date(),
        now: Date? = nil,
        completion: (@Sendable () -> Void)? = nil
    ) {
        guard let normalizedProfileID = Self.normalizedProfileID(profileID) else {
            completion?()
            return
        }
        let effectiveNow = now ?? capturedAt
        let profileKey = Self.profileKeyHash(for: normalizedProfileID)
        let (expectedGeneration, boundedRecords) = registerWrite(
            profileKey: profileKey, profileID: normalizedProfileID, records: records, capturedAt: capturedAt
        )
        ioQueue.async {
            defer { completion?() }
            let stillCurrent = self.withLock {
                self.mutationGenerationByProfileKey[profileKey] == expectedGeneration
            }
            guard stillCurrent else { return }
            let encoded = self.encodeFittingByteBudget(
                profileID: normalizedProfileID,
                records: boundedRecords,
                capturedAt: capturedAt
            )
            self.withLock {
                _ = self.commitEncodedSnapshotLocked(
                    encoded: encoded,
                    profileKey: profileKey,
                    capturedAt: capturedAt,
                    now: effectiveNow,
                    expectedGeneration: expectedGeneration
                )
            }
        }
    }

    /// 在 MainActor 采集快照后同步领取写入代次，避免迟于删除或新快照入队。
    /// 仅等待串行队列的完成回调，编码和原子写盘仍在后台执行。
    @MainActor
    func saveInBackground(
        profileID: String,
        records: [CachedSessionIndexRecord],
        capturedAt: Date = Date(),
        now: Date? = nil
    ) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            enqueueBackgroundSave(
                profileID: profileID,
                records: records,
                capturedAt: capturedAt,
                now: now
            ) {
                continuation.resume()
            }
        }
    }

    /// 立即删除指定主机的磁盘缓存并递增代次，阻断一切在途后台写回。
    func remove(profileID: String) {
        guard let normalizedProfileID = Self.normalizedProfileID(profileID) else {
            return
        }
        let profileKey = Self.profileKeyHash(for: normalizedProfileID)
        withLock {
            _ = nextMutationGenerationLocked(for: profileKey)
            pendingSnapshots[profileKey] = nil
            deleteSnapshotLocked(profileKey: profileKey)
        }
    }

    /// 忘记或删除工作区时立即从该主机的磁盘缓存中移除对应工作区会话。
    func removeWorkspace(projectID: String, profileID: String, now: Date = Date()) {
        let trimmedProjectID = projectID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedProjectID.isEmpty else { return }
        mutateExistingSnapshot(profileID: profileID, now: now) { records in
            records.filter { $0.projectID != trimmedProjectID }
        }
    }

    /// 归档或撤权会话时立即从该主机的磁盘缓存中移除对应条目。
    func removeSessions(ids: Set<SessionID>, profileID: String, now: Date = Date()) {
        guard !ids.isEmpty else { return }
        mutateExistingSnapshot(profileID: profileID, now: now) { records in
            records.filter { !ids.contains($0.id) }
        }
    }

    /// 清空全部缓存文件（用于测试或重设）。
    func removeAll() {
        withLock {
            for key in Array(mutationGenerationByProfileKey.keys) {
                mutationGenerationByProfileKey[key] = (mutationGenerationByProfileKey[key] ?? 0) &+ 1
            }
            pendingSnapshots.removeAll()
            try? fileManager.removeItem(at: directoryURL)
        }
    }

    // MARK: - Internal Implementation

    private func registerWrite(
        profileKey: String, profileID: String, records: [CachedSessionIndexRecord], capturedAt: Date
    ) -> (UInt64, [CachedSessionIndexRecord]) {
        withLock {
            let generation = nextMutationGenerationLocked(for: profileKey)
            let bounded = Self.boundedRecords(records, limit: configuration.maxSessionsPerHost)
            pendingSnapshots[profileKey] = SessionIndexDiskCacheSnapshot(
                profileID: profileID, capturedAt: capturedAt, sessions: bounded
            )
            return (generation, bounded)
        }
    }

    private func readSnapshotLocked(
        profileID: String, profileKey: String, now: Date
    ) -> SessionIndexDiskCacheSnapshot? {
        let url = directoryURL.appendingPathComponent("\(profileKey).json", isDirectory: false)
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              data.count <= configuration.maxBytesPerHost,
              let snapshot = try? Self.makeDecoder().decode(SessionIndexDiskCacheSnapshot.self, from: data)
        else { return nil }
        return validSnapshot(snapshot, profileID: profileID, now: now)
    }

    private func validSnapshot(
        _ snapshot: SessionIndexDiskCacheSnapshot, profileID: String, now: Date
    ) -> SessionIndexDiskCacheSnapshot? {
        guard snapshot.schemaVersion == SessionIndexDiskCacheSnapshot.currentSchemaVersion,
              snapshot.profileID == profileID,
              !isExpired(capturedAt: snapshot.capturedAt, now: now)
        else { return nil }

        let records = snapshot.sessions.filter {
            $0.isSafeRecord && !isExpired(capturedAt: $0.lastConfirmedAt ?? snapshot.capturedAt, now: now)
        }
        guard !records.isEmpty else { return nil }
        return SessionIndexDiskCacheSnapshot(
            profileID: profileID, capturedAt: snapshot.capturedAt,
            sessions: Array(records.prefix(configuration.maxSessionsPerHost))
        )
    }

    private func mutateExistingSnapshot(
        profileID: String,
        now: Date,
        transform: ([CachedSessionIndexRecord]) -> [CachedSessionIndexRecord]
    ) {
        guard let normalizedProfileID = Self.normalizedProfileID(profileID) else {
            return
        }
        let profileKey = Self.profileKeyHash(for: normalizedProfileID)
        withLock {
            let generation = nextMutationGenerationLocked(for: profileKey)
            let pending = pendingSnapshots.removeValue(forKey: profileKey)
            let current: SessionIndexDiskCacheSnapshot?
            if let pending {
                current = validSnapshot(pending, profileID: normalizedProfileID, now: now)
            } else {
                current = readSnapshotLocked(profileID: normalizedProfileID, profileKey: profileKey, now: now)
            }
            guard let snapshot = current else {
                deleteSnapshotLocked(profileKey: profileKey)
                return
            }
            let updated = transform(snapshot.sessions)
            guard pending != nil || updated != snapshot.sessions else { return }
            if updated.isEmpty {
                deleteSnapshotLocked(profileKey: profileKey)
                return
            }
            let encoded = encodeFittingByteBudget(
                profileID: normalizedProfileID,
                records: updated,
                capturedAt: snapshot.capturedAt
            )
            if !commitEncodedSnapshotLocked(
                encoded: encoded,
                profileKey: profileKey,
                capturedAt: snapshot.capturedAt,
                now: now,
                expectedGeneration: generation
            ) {
                // 撤销后的裁剪写入失败，不能继续回放仍含已删除项的旧文件。
                deleteSnapshotLocked(profileKey: profileKey)
            }
        }
    }

    private func commitEncodedSnapshotLocked(
        encoded: Data?,
        profileKey: String,
        capturedAt: Date,
        now: Date,
        expectedGeneration: UInt64
    ) -> Bool {
        guard mutationGenerationByProfileKey[profileKey] == expectedGeneration else {
            return false
        }
        pendingSnapshots[profileKey] = nil
        guard let encoded else {
            deleteSnapshotLocked(profileKey: profileKey)
            return false
        }
        guard ensureDirectoryLocked() else {
            return false
        }
        let fileURL = directoryURL.appendingPathComponent("\(profileKey).json", isDirectory: false)
        guard writeProtectedAtomicallyLocked(encoded, to: fileURL) else {
            return false
        }

        var manifest = loadManifestLocked()
        manifest.hostsByKey[profileKey] = ManifestEntry(
            fileName: "\(profileKey).json",
            lastAccessedAt: now,
            capturedAt: capturedAt
        )
        pruneAndEvictManifestLocked(&manifest, now: now)
        saveManifestLocked(manifest)
        return true
    }

    private func deleteSnapshotLocked(profileKey: String) {
        let fileURL = directoryURL.appendingPathComponent("\(profileKey).json", isDirectory: false)
        if fileManager.fileExists(atPath: fileURL.path) {
            try? fileManager.removeItem(at: fileURL)
        }
        removeManifestEntryLocked(profileKey: profileKey)
    }

    private func removeManifestEntryLocked(profileKey: String) {
        var manifest = loadManifestLocked()
        guard manifest.hostsByKey.removeValue(forKey: profileKey) != nil else {
            return
        }
        saveManifestLocked(manifest)
    }

    private func pruneAndEvictManifestLocked(_ manifest: inout Manifest, now: Date) {
        let expiredKeys = manifest.hostsByKey.compactMap { key, entry -> String? in
            isExpired(capturedAt: entry.capturedAt, now: now) ? key : nil
        }
        for key in expiredKeys {
            if let entry = manifest.hostsByKey.removeValue(forKey: key) {
                try? fileManager.removeItem(at: directoryURL.appendingPathComponent(entry.fileName, isDirectory: false))
            }
        }

        while manifest.hostsByKey.count > configuration.maxRetainedHosts {
            guard let victim = manifest.hostsByKey.min(by: { lhs, rhs in
                if lhs.value.lastAccessedAt != rhs.value.lastAccessedAt {
                    return lhs.value.lastAccessedAt < rhs.value.lastAccessedAt
                }
                return lhs.key < rhs.key
            }) else {
                break
            }
            manifest.hostsByKey.removeValue(forKey: victim.key)
            try? fileManager.removeItem(at: directoryURL.appendingPathComponent(victim.value.fileName, isDirectory: false))
        }
    }

    private func loadManifestLocked() -> Manifest {
        let url = directoryURL.appendingPathComponent(Self.manifestFileName, isDirectory: false)
        guard let data = try? Data(contentsOf: url),
              let manifest = try? Self.makeDecoder().decode(Manifest.self, from: data),
              manifest.schemaVersion == SessionIndexDiskCacheSnapshot.currentSchemaVersion
        else {
            return Manifest()
        }
        return manifest
    }

    private func saveManifestLocked(_ manifest: Manifest) {
        guard ensureDirectoryLocked(),
              let data = try? Self.makeEncoder().encode(manifest) else {
            return
        }
        let url = directoryURL.appendingPathComponent(Self.manifestFileName, isDirectory: false)
        _ = writeProtectedAtomicallyLocked(data, to: url)
    }

    private func ensureDirectoryLocked() -> Bool {
        do {
            try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutableURL = directoryURL
            try? mutableURL.setResourceValues(values)
            return true
        } catch {
            return false
        }
    }

    private func writeProtectedAtomicallyLocked(_ data: Data, to url: URL) -> Bool {
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS) && !targetEnvironment(macCatalyst)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        do {
            try data.write(to: url, options: options)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutableURL = url
            try? mutableURL.setResourceValues(values)
            return true
        } catch {
            return false
        }
    }

    /// 二分裁剪最旧记录，确保最终落盘字节严格不超过 `maxBytesPerHost`。
    private func encodeFittingByteBudget(
        profileID: String,
        records: [CachedSessionIndexRecord],
        capturedAt: Date
    ) -> Data? {
        guard !records.isEmpty else {
            return nil
        }
        let encoder = Self.makeEncoder()
        let fullSnapshot = SessionIndexDiskCacheSnapshot(
            profileID: profileID,
            capturedAt: capturedAt,
            sessions: records
        )
        if let fullData = try? encoder.encode(fullSnapshot),
           fullData.count <= configuration.maxBytesPerHost {
            return fullData
        }

        var low = 1
        var high = records.count - 1
        var bestData: Data?
        while low <= high {
            let mid = (low + high) / 2
            let candidate = SessionIndexDiskCacheSnapshot(
                profileID: profileID,
                capturedAt: capturedAt,
                sessions: Array(records.prefix(mid))
            )
            if let data = try? encoder.encode(candidate),
               data.count <= configuration.maxBytesPerHost {
                bestData = data
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return bestData
    }

    private func isExpired(capturedAt: Date, now: Date) -> Bool {
        now.timeIntervalSince(capturedAt) > configuration.ttl
    }

    private func nextMutationGenerationLocked(for profileKey: String) -> UInt64 {
        let next = (mutationGenerationByProfileKey[profileKey] ?? 0) &+ 1
        mutationGenerationByProfileKey[profileKey] = next
        return next
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private static func boundedRecords(
        _ records: [CachedSessionIndexRecord],
        limit: Int
    ) -> [CachedSessionIndexRecord] {
        var seen = Set<SessionID>()
        let sorted = records
            .sorted { lhs, rhs in
                if lhs.orderingDate != rhs.orderingDate {
                    return lhs.orderingDate > rhs.orderingDate
                }
                return lhs.id < rhs.id
            }
            .filter { $0.isSafeRecord && seen.insert($0.id).inserted }
        return Array(sorted.prefix(max(1, limit)))
    }

    private static func normalizedProfileID(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return CachedSessionIndexRecord.isOpaqueID(trimmed) ? trimmed : nil
    }

    static func profileFileName(for profileID: String) -> String {
        let normalized = normalizedProfileID(profileID) ?? profileID
        return "\(profileKeyHash(for: normalized)).json"
    }

    static func profileKeyHash(for profileID: String) -> String {
        let digest = SHA256.hash(data: Data(profileID.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }
}
