import Combine
import Foundation
import UIKit

/// 主 App 是两份缓存的唯一写入端。会话更新、切换来源和关闭提醒共用一条队列。
@MainActor
final class NotificationTitleCacheWriter: ObservableObject {
    private typealias Cache = NotificationTitleCache

    /// 只给后台队列传必要的档案元数据，绝不读取非活动电脑的配对凭据。
    private struct Source: Equatable {
        let id: String
        let installation: String
        let name: String

        init?(_ profile: ConnectionProfile) {
            guard let installation = profile.installationID?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !installation.isEmpty else { return nil }
            id = profile.id
            self.installation = installation
            name = profile.displayName
        }
    }

    private struct Row {
        struct Identity: Equatable {
            let id: String
            let resumeID: String?
            let runtime: String
            let title: String
            let project: String
            let running: Bool
        }
        let identity: Identity
        let updatedAt: Date

        init?(_ session: AgentSession) {
            // 首条消息发送中的乐观占位也没有远端身份，标题可能只是用户输入的前缀。
            guard !session.isLocalDraft, session.source != "local" || session.resumeID != nil else { return nil }
            let runtime = CodexAppServerSessionRuntime.normalizedRuntimeProvider(session.runtimeProvider)
            guard LockScreenApprovalNotification.Runtime(rawValue: runtime) != nil else { return nil }
            identity = Identity(
                id: session.id,
                resumeID: session.resumeID,
                runtime: runtime,
                title: session.title,
                project: session.project,
                running: session.isRunning
            )
            // 与 ISO 8601 持久化的秒级精度保持一致，避免同一时间反复重写。
            let date = session.updatedAt ?? session.recencyAt ?? session.createdAt ?? .distantPast
            updatedAt = Date(timeIntervalSince1970: floor(date.timeIntervalSince1970))
        }
    }

    private struct Snapshot {
        let sources: [Source]
        let activeID: String?
        let rows: [Row]
        let refresh: UInt64

        /// 流式输出常常只更新了时间。首次取得远端标识、改名、终态与权限变化必须立即写。
        func canThrottle(after previous: Snapshot) -> Bool {
            refresh == previous.refresh && sources == previous.sources && activeID == previous.activeID
                && rows.elementsEqual(previous.rows) { $0.identity == $1.identity }
        }
    }

    private struct Changes {
        var entries: [String: Cache.Entry] = [:]
        var conflicts = Set<String>()
        var running = Set<String>()

        init(rows: [Row], profileTag: String, hostName: String) {
            var seen = Set<String>()
            for row in rows {
                let item = row.identity
                let entry = Cache.Entry(
                    title: item.title,
                    project: item.project,
                    runtime: item.runtime,
                    hostName: hostName,
                    updatedAt: row.updatedAt
                )
                for tag in NotificationSessionTag.messageTags(id: item.id, resumeID: item.resumeID) {
                    let key = NotificationSessionTag.cacheKey(
                        profileTag: profileTag,
                        runtime: item.runtime,
                        sessionTag: tag
                    )
                    guard seen.insert(key).inserted else {
                        conflicts.insert(key)
                        entries.removeValue(forKey: key)
                        continue
                    }
                    if !entry.title.isEmpty { entries[key] = entry }
                    if item.running { running.insert(key) }
                }
            }
        }
    }

    /// 只从 queue 访问。输入在队列内精简为 Row，节流期间不持有完整会话。
    private final class Worker: @unchecked Sendable {
        let queue: DispatchQueue
        private let fileURL: URL?
        private var previous: Snapshot?
        private var pending: Snapshot?
        private var lastWritten: Cache?
        private var prioritized = Set<String>()
        private var lastRecorded: String?

        init(fileURL: URL?, queue: DispatchQueue) {
            self.fileURL = fileURL
            self.queue = queue
        }

        private func record(_ outcome: String, reason: String) {
            let key = outcome + "|" + reason
            guard key != lastRecorded else { return }
            lastRecorded = key
            NotificationRouteDiagnostics.record(
                stage: NotificationRouteDiagnostics.Stage.titleCache,
                outcome: outcome,
                reason: reason
            )
        }

        func clear() {
            pending = nil
            previous = nil
            prioritized = []
            lastWritten = nil
            Cache.clear(fileURL: fileURL)
            record("cleared", reason: "disabled_or_unregistered")
        }

        func receive(_ input: Snapshot, interval: TimeInterval) {
            if interval > 0, let previous, input.canThrottle(after: previous) {
                if pending == nil {
                    queue.asyncAfter(deadline: .now() + interval) { [weak self] in self?.flushPending() }
                }
                pending = input
                return
            }
            pending = nil
            synchronize(input)
        }

        func flushPending() {
            guard let pending else { return }
            self.pending = nil
            synchronize(pending)
        }

        private func synchronize(_ input: Snapshot) {
            guard let fileURL else {
                record("unavailable", reason: "no_app_group_container")
                return
            }
            previous = input
            let groups = Dictionary(grouping: input.sources) {
                NotificationSessionTag.profileTag(installationID: $0.installation)
            }
            let unique = groups.compactMapValues { $0.count == 1 ? $0.first : nil }
            let sources = Cache.Sources(names: unique.mapValues(\.name))
            let sourceSnapshot = Cache.Sources.load(fileURL: fileURL)
            let disk = (try? Data(contentsOf: fileURL)).flatMap(Cache.decode)
            var merged = disk?.entries ?? lastWritten?.entries ?? Cache.legacyEntries(fileURL: fileURL, sources: sources)
            merged = merged.filter {
                guard let tag = $0.key.split(separator: ":").first else { return false }
                return unique[String(tag)] != nil
            }
            if let (tag, host) = unique.first(where: { $0.value.id == input.activeID }) {
                let fresh = Changes(rows: input.rows, profileTag: tag, hostName: host.name)
                for key in fresh.conflicts { merged.removeValue(forKey: key) }
                // 本次可能只有一页或刚切换后尚未加载，不以列表缺席作为删除依据。
                merged.merge(fresh.entries) { _, new in new }
                prioritized.subtract(fresh.entries.keys)
                prioritized.formUnion(fresh.running)
            }
            let entries = Cache.capped(merged, prioritized: prioritized)
            prioritized.formIntersection(entries.keys)
            let next = Cache(profileCount: sources.names.count, entries: entries)
            do {
                // 先发布可见来源集合。被移除的来源即使还在旧标题文件中也不会命中。
                if sources != sourceSnapshot { try sources.write(fileURL: fileURL) }
                if next != disk {
                    try Cache.write(entries: entries, profileCount: next.profileCount, fileURL: fileURL)
                }
                lastWritten = next
                let legacy = fileURL.deletingLastPathComponent().appendingPathComponent(Cache.legacyFileName)
                if FileManager.default.fileExists(atPath: legacy.path) {
                    try FileManager.default.removeItem(at: legacy)
                }
                record("written", reason: "sources=\(sources.names.count),entries=\(entries.count)")
            } catch {
                previous = nil
                record("failed", reason: "io_\((error as NSError).code)")
            }
        }
    }

    nonisolated private static let shared = Worker(
        fileURL: Cache.defaultFileURL,
        queue: DispatchQueue(label: "com.gaixianggeng.mimi.notification-title-cache", qos: .utility)
    )
    private let worker: Worker
    private let interval: TimeInterval
    private var cancellable: AnyCancellable?
    private var knownSources: [String: Source] = [:]
    private var cleared = false

    init() {
        worker = Self.shared
        interval = 1
    }

    init(
        fileURL: URL?,
        debounceInterval: TimeInterval = 1,
        queue: DispatchQueue = DispatchQueue(label: "com.gaixianggeng.mimi.notification-title-cache", qos: .utility)
    ) {
        worker = Worker(fileURL: fileURL, queue: queue)
        interval = debounceInterval
    }

    nonisolated static func clear() {
        let worker = shared
        worker.queue.async { worker.clear() }
    }

    func attach(
        sessionStore: SessionStore,
        appStore: AppStore,
        lockScreenApprovalStore: LockScreenApprovalStore
    ) {
        // @Published 在 willSet 发布，只使用管道内的值。新档案先于新会话发布时仅更新来源。
        let coherence = NotificationTitleCacheCoherenceBox()
        let context = appStore.$connectionProfiles.combineLatest(appStore.$activeConnectionProfileID)
            .map { profiles, activeID in
                let installation = profiles.first { $0.id == activeID }?.installationID
                return (profiles, activeID, coherence.profileDidPublish(installation))
            }
        let authorization = lockScreenApprovalStore.$notificationsEnabled
            .combineLatest(lockScreenApprovalStore.$notificationProfileIDs)
        let refresh = sessionStore.$selectedSessionID.removeDuplicates().map { _ in () }
            .merge(
                with: NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification).map { _ in () },
                NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification).map { _ in () }
            )
            .scan(UInt64(0)) { revision, _ in revision &+ 1 }
        cancellable = Publishers.CombineLatest4(
            sessionStore.$sessions.map { sessions in (sessions, coherence.sessionsDidPublish()) },
            context,
            authorization,
            refresh
        )
        .sink { [weak self] sessionsState, profileState, authorization, refresh in
            let current = NotificationTitleCacheCoherence.isCoherent(
                sessionsGeneration: sessionsState.1,
                requiredGeneration: profileState.2
            )
            self?.synchronize(
                sessions: current ? sessionsState.0 : [],
                profiles: profileState.0,
                activeProfileID: current ? profileState.1 : nil,
                isEnabled: authorization.0,
                registeredIDs: authorization.1,
                refresh: refresh
            )
        }
    }

    func synchronize(
        sessions: [AgentSession],
        profiles: [ConnectionProfile],
        activeProfileID: String?,
        isEnabled: Bool,
        registeredIDs: Set<String>? = nil,
        refresh: UInt64 = 0
    ) {
        let worker = worker
        let interval = interval
        let registered = registeredIDs ?? Set(profiles.compactMap(Source.init).map(\.id))
        guard isEnabled, !registered.isEmpty else {
            knownSources.removeAll()
            guard !cleared else { return }
            cleared = true
            worker.queue.async { worker.clear() }
            return
        }
        cleared = false
        // 列表恢复期间可能暂缺档案。只根据登记状态移除来源，缺席时保留上次已核实的名称，
        // 不把未知归属的会话写进去。
        knownSources = knownSources.filter { registered.contains($0.key) }
        let available = profiles.filter { registered.contains($0.id) }.compactMap(Source.init)
        for source in available { knownSources[source.id] = source }
        guard !knownSources.isEmpty else { return }
        let sources = knownSources.values.sorted { $0.id < $1.id }
        let active = available.contains { $0.id == activeProfileID }
        worker.queue.async {
            worker.receive(
                Snapshot(
                    sources: sources,
                    activeID: activeProfileID,
                    rows: active ? sessions.compactMap(Row.init) : [],
                    refresh: refresh
                ),
                interval: interval
            )
        }
    }

    func waitForPendingWrites() {
        worker.queue.sync { worker.flushPending() }
    }

    nonisolated static func entries(
        sessions: [AgentSession],
        profileTag: String,
        hostName: String
    ) -> [String: NotificationTitleCache.Entry] {
        Changes(rows: sessions.compactMap(Row.init), profileTag: profileTag, hostName: hostName).entries
    }
}

/// 会话列表与活动档案的一致性。每次会话发布编一个号；活动档案变化后，只有编号不小于
/// 「变化时刻的下一个编号」的会话才属于新档案。首次档案发布视为与当前会话一致，
/// 因为启动时两者来自同一份持久化状态。
struct NotificationTitleCacheCoherence: Equatable {
    private(set) var sessionsGeneration: UInt64 = 0
    private(set) var requiredGeneration: UInt64 = 0
    private var profileID: String?
    private var hasProfile = false

    mutating func sessionsDidPublish() -> UInt64 {
        sessionsGeneration &+= 1
        return sessionsGeneration
    }

    mutating func profileDidPublish(_ id: String?) -> UInt64 {
        defer {
            hasProfile = true
            profileID = id
        }
        guard hasProfile else {
            requiredGeneration = 0
            return requiredGeneration
        }
        if id != profileID {
            requiredGeneration = sessionsGeneration &+ 1
        }
        return requiredGeneration
    }

    static func isCoherent(sessionsGeneration: UInt64, requiredGeneration: UInt64) -> Bool {
        sessionsGeneration >= requiredGeneration
    }
}

/// Combine 的 map 闭包不受主线程隔离约束；这些发布实际都在主线程，这里再加锁兜底。
final class NotificationTitleCacheCoherenceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var state = NotificationTitleCacheCoherence()

    func sessionsDidPublish() -> UInt64 {
        lock.withLock { state.sessionsDidPublish() }
    }

    func profileDidPublish(_ id: String?) -> UInt64 {
        lock.withLock { state.profileDidPublish(id) }
    }
}
