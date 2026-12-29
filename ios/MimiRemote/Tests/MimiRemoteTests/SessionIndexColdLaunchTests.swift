import Foundation
import XCTest
@testable import MimiRemote

/// 默认每个用例独立运行。需要验证进程重启时，给两次独立的 XCTest 启动传入同一个
/// TEST_RUNNER_MIMI_INDEX_RELAUNCH_ID（新 UUID），先执行写入用例，再执行渲染用例。
/// 两次都必须产生跨进程附件。读取阶段不补写缺失的档案、工作区、已读状态或索引。
private struct ColdLaunchStorage {
    private static let processMarker = UUID().uuidString
    private let suite: String
    let directory: URL
    let separateLaunch: Bool

    init(compact: Bool) throws {
        let request = ProcessInfo.processInfo.environment["MIMI_INDEX_RELAUNCH_ID"]
        let run = try request.map { try XCTUnwrap(UUID(uuidString: $0), "跨进程测试需要有效的运行编号") } ?? UUID()
        separateLaunch = request != nil
        suite = "SessionIndexColdLaunch.\(run.uuidString).\(compact ? "compact" : "wide")"
        let root = try XCTUnwrap(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
        directory = root.appendingPathComponent(suite, isDirectory: true)
    }

    func defaults() throws -> UserDefaults {
        try XCTUnwrap(UserDefaults(suiteName: suite), "无法打开本轮独立偏好域")
    }

    @MainActor
    func markSeeded(_ settings: UserDefaults) async throws {
        settings.set(Self.processMarker, forKey: "seedProcess")
        guard separateLaunch else { return }
        // 同进程读取会命中偏好缓存。即使 synchronize 返回 true，测试宿主立刻退出
        // 仍可能只留下空域。跨进程走查只核对本轮临时域，不修改系统管理的文件。
        let expected = try XCTUnwrap(settings.persistentDomain(forName: suite))
        XCTAssertTrue(settings.synchronize(), "退出测试宿主前未能提交偏好设置")
        let library = try XCTUnwrap(FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first)
        let url = library.appendingPathComponent("Preferences/\(suite).plist")
        // 只在测试预置阶段等待偏好服务的异步写入。恢复进程和首屏不等待也不重试。
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        repeat {
            if let data = try? Data(contentsOf: url),
               let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? NSDictionary,
               values.isEqual(to: expected) {
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < deadline
        XCTFail("预置阶段结束前，独立偏好域尚未完整落盘")
    }

    func requireSeed() throws {
        let marker = try XCTUnwrap(try defaults().string(forKey: "seedProcess"), "恢复阶段缺少本轮预置完成标记")
        if separateLaunch {
            XCTAssertNotEqual(marker, Self.processMarker, "恢复阶段必须重新启动测试宿主")
        }
    }

    func cleanUp() throws {
        try defaults().removePersistentDomain(forName: suite)
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }
}

extension SessionIndexDiskCacheTests {
    private static var sampleWorkspace: AgentWorkspace {
        AgentWorkspace(id: "demo", name: "Sample", path: "/tmp/demo", lastOpenedAt: coldLaunchTime)
    }

    private static var coldLaunchTime: Date { Date(timeIntervalSince1970: 1_750_000_000) }

    /// 第一阶段必须走联机合并、防抖和后台写入。仅观察界面或读取同一个缓存对象，
    /// 都可能把还在 pendingSnapshots 中的内存值当作已经完成的持久化。
    func testColdLaunchPersistsBothHostsBeforeRelaunch() async throws {
        for compact in [false, true] {
            let storage = try ColdLaunchStorage(compact: compact)
            if !storage.separateLaunch {
                addTeardownBlock { try storage.cleanUp() }
            }
            try await seedColdLaunch(storage)
            if storage.separateLaunch, testRun?.failureCount == 0 {
                recordColdLaunchPhase("seed", compact: compact)
            }
        }
    }

    private func seedColdLaunch(_ storage: ColdLaunchStorage) async throws {
        let settings = try storage.defaults()
        guard settings.string(forKey: "seedProcess") == nil,
              !FileManager.default.fileExists(atPath: storage.directory.path) else {
            XCTFail("本轮测试需要新的偏好域和缓存目录")
            throw CocoaError(.fileWriteFileExists)
        }
        let app = AppStore(defaults: settings, tokenStore: TokenStore(keychain: TestKeychainOperations()))
        for host in ["qa-b", "qa-a"] {
            _ = try await app.commitConnectionSettings(PreparedConnectionSettings(
                endpoint: "https://\(host).invalid",
                token: UUID().uuidString,
                profileTarget: .newProfile(id: host, displayName: host),
                installationID: "sample-\(host)"
            ))
        }
        XCTAssertEqual(app.notificationRoutingProfileID, "qa-a")
        let workspace = Self.sampleWorkspace
        let recent = RecentWorkspaceStore(defaults: settings)
        let other = AgentWorkspace(id: workspace.id, name: "Other", path: "/work/other")
        recent.save([other], profileID: "qa-b")
        recent.save([workspace], profileID: "qa-a")
        let captured = Self.coldLaunchTime.addingTimeInterval(-600)
        let cache = SessionIndexDiskCache(directoryURL: storage.directory)
        let waiting = AgentSession(
            id: "secondary", projectID: other.id, project: other.name, dir: other.path, title: "Other",
            status: SessionStatus.waitingForInput.rawValue, source: "codex", runtimeProvider: "codex",
            resumeID: nil, createdAt: captured, updatedAt: captured
        )
        XCTAssertTrue(cache.save(profileID: "qa-b", sessions: [waiting], capturedAt: captured))
        let rows = ["cached", "cached-twin"].map { id in
            AgentSession(
                id: id, projectID: workspace.id, project: workspace.name, dir: workspace.path,
                title: "OmittedTitle", status: id == "cached" ? "running" : "completed",
                source: "codex", runtimeProvider: "codex", resumeID: nil,
                createdAt: captured, updatedAt: captured, recencyAt: captured,
                preview: "OmittedPreview", activeTurnID: id == "cached" ? "old-turn" : nil
            )
        }
        let client = MockSessionStoreClient(
            projects: [workspace.project], sessions: [],
            workspacePages: [workspace.id: SessionsPage(sessions: rows)]
        )
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, sessionHistoryReadStateStore: SessionHistoryReadStateStore(defaults: settings),
            clientFactory: { client }, networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied),
            sessionListNow: { captured }, sessionIndexDiskCache: cache
        )
        store.reloadRecentWorkspaces()
        await store.refreshSessions(forProjectID: workspace.id, showLoading: false, consistency: .authoritative)
        XCTAssertEqual(Set(store.sessions.map(\.id)), ["cached", "cached-twin"], "未收到首个联机页")
        let write = try XCTUnwrap(store.sessionIndexDiskCachePersistTask, "联机页未安排索引写入")
        await write.value
        XCTAssertFalse(write.isCancelled, "首屏写入被后续任务取消")
        try verifyColdLaunchInputs(storage)
        guard testRun?.failureCount == 0 else { return }
        try await storage.markSeeded(settings)
    }

    private func verifyColdLaunchInputs(_ storage: ColdLaunchStorage) throws {
        let settings = try storage.defaults()
        let recent = RecentWorkspaceStore(defaults: settings)
        let workspace = Self.sampleWorkspace
        XCTAssertEqual(recent.load(profileID: "qa-a").map(\.id), [workspace.id], "A 的工作区未持久化")
        XCTAssertEqual(recent.load(profileID: "qa-b").map(\.path), ["/work/other"], "B 的同名工作区被覆盖")
        let states = SessionHistoryReadStateStore(defaults: settings).load(
            profileID: "qa-a", legacyEndpoint: "", profiles: []
        )
        XCTAssertEqual(states["cached"]?.observedRunning, true, "缺少运行中的已读水位")
        XCTAssertEqual(states["cached"]?.pendingTurnID, "old-turn", "丢失原回合")
        let disk = SessionIndexDiskCache(directoryURL: storage.directory)
        let primary = try XCTUnwrap(disk.load(profileID: "qa-a", now: Self.coldLaunchTime), "无法重新读取 A 的索引")
        XCTAssertEqual(Set(primary.sessions.map(\.id)), ["cached", "cached-twin"])
        let active = try XCTUnwrap(primary.sessions.first { $0.id == "cached" })
        XCTAssertTrue(active.wasActiveAtCapture)
        XCTAssertEqual(active.status, SessionStatus.idle.rawValue)
        let secondary = try XCTUnwrap(disk.load(profileID: "qa-b", now: Self.coldLaunchTime), "无法重新读取 B 的索引")
        XCTAssertEqual(secondary.sessions.map(\.id), ["secondary"])
        XCTAssertEqual(secondary.sessions.first?.status, SessionStatus.idle.rawValue)
        XCTAssertEqual(secondary.sessions.first?.wasActiveAtCapture, true)
    }

    func testRenderedSessionListKeepsOfflineRowsUntilLiveFirstPage() async throws {
        // 先登记两个测试域的清理，任一布局抛错也不会留下另一份合成索引。
        let fixtures = try [false, true].map { compact in
            let storage = try ColdLaunchStorage(compact: compact)
            addTeardownBlock { try storage.cleanUp() }
            return (compact, storage)
        }
        for (compact, storage) in fixtures {
            let (store, live) = try await restoreColdLaunchList(storage)
            try await renderCachedListTransition(compact: compact, store: store, live: live)
            if storage.separateLaunch, testRun?.failureCount == 0 {
                recordColdLaunchPhase("restore", compact: compact)
            }
        }
    }

    private func restoreColdLaunchList(_ storage: ColdLaunchStorage) async throws -> (SessionStore, AgentSession) {
        if !storage.separateLaunch {
            try await seedColdLaunch(storage)
        }
        try storage.requireSeed()
        try verifyColdLaunchInputs(storage)
        let settings = try storage.defaults()
        let keys = TokenStore(keychain: TestKeychainOperations())
        for host in ["qa-a", "qa-b"] {
            try keys.save(UUID().uuidString, profileID: host)
        }
        let app = AppStore(defaults: settings, tokenStore: keys)
        XCTAssertEqual(app.activeConnectionProfile?.id, "qa-a", "缺少已保存的主机档案")
        XCTAssertEqual(app.activeHostScope.installationID, "sample-qa-a")
        XCTAssertFalse(app.requiresRePairing)
        let workspace = Self.sampleWorkspace
        let now = Self.coldLaunchTime
        let live = AgentSession(
            id: "cached", projectID: workspace.id, project: workspace.name, dir: workspace.path,
            title: "准备发布检查", status: "running", source: "codex", runtimeProvider: "codex",
            resumeID: nil, createdAt: now, updatedAt: now, preview: "正在核对测试结果",
            activeTurnID: "live-turn", canAcceptDirectInput: true
        )
        let client = MockSessionStoreClient(
            projects: [workspace.project], sessions: [],
            workspaceSessionsError: [workspace.id: URLError(.notConnectedToInternet)]
        )
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: RecentWorkspaceStore(defaults: settings),
            sessionHistoryReadStateStore: SessionHistoryReadStateStore(defaults: settings),
            clientFactory: { client }, networkPathStatusSource: StaticNetworkPathStatusSource(.unsatisfied),
            sessionListNow: { now }, sessionIndexDiskCache: SessionIndexDiskCache(directoryURL: storage.directory),
            sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        XCTAssertTrue(store.isNetworkUnavailable)
        XCTAssertEqual(store.recentWorkspaces.map(\.path), [WorkspacePathIdentity.normalizedPath(workspace.path)])
        XCTAssertEqual(Set(store.sessionsByID.keys), ["cached", "cached-twin"], "其他电脑的行不能进入当前索引")
        XCTAssertEqual(store.cachedPreviewSessionIDs, ["cached", "cached-twin"])
        XCTAssertTrue(store.isShowingCachedSessionIndex)
        XCTAssertEqual(store.historyReadStateBySessionID[live.id]?.pendingTurnID, "old-turn")
        XCTAssertEqual(store.historyReadStateBySessionID[live.id]?.observedRunning, true)
        XCTAssertNil(store.historyCompletionObservedAtBySessionID[live.id])
        XCTAssertFalse(store.unreadHistorySessionIDs.contains(live.id))
        let directory = try XCTUnwrap(store.workspacesByID[workspace.id])
        XCTAssertTrue(store.matchesSessionIndexDirectory(workspace.path, directory.path))
        XCTAssertFalse(store.matchesSessionIndexDirectory(workspace.path + "/linked/..", directory.path))
        XCTAssertFalse(store.unavailableWorkspaceIDs.contains(workspace.id))
        let rows = store.directoryScopedSessions(workspaceID: workspace.id, runtimeProvider: "codex")
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(Set(rows.map(\.id)), ["cached", "cached-twin"])
        for row in rows {
            XCTAssertEqual(row.dir, directory.path)
            XCTAssertEqual(store.sessionIndexDirectoryEvidence(for: row, in: directory, host: app.activeHostScope), .local)
            XCTAssertEqual(row.sessionIndexPreviewOrigin, store.sessionIndexPreviewOrigin)
            XCTAssertEqual(row.status, row.id == live.id ? "idle" : "completed")
            XCTAssertFalse(row.isRunning)
            XCTAssertFalse(row.displayStatus(foregroundActivity: nil).showsSpinner)
            XCTAssertEqual(row.canAcceptDirectInput, false)
            XCTAssertFalse(row.allowsDirectInput)
            XCTAssertNil(row.activeTurnID)
            XCTAssertNil(row.pendingApproval)
            XCTAssertNil(row.pendingUserInput)
            XCTAssertNil(row.preview)
            XCTAssertNotEqual(row.title, "OmittedTitle")
            XCTAssertTrue(store.conversationStore.messages(for: row.id).isEmpty)
            try verifyColdLaunchReference(row, store: store)
        }
        return (store, live)
    }

    /// 先收到真实的目录请求，再截取同步状态。离线阶段的客户端不能返回成功页。
    func refreshColdLaunchList(
        _ store: SessionStore, live: AgentSession, captureWhileWaiting: () async throws -> Void
    ) async throws {
        let client = try XCTUnwrap(try store.clientFactory() as? MockSessionStoreClient)
        let requested = expectation(description: "网络恢复后发出首屏请求")
        let response = InitialLibrarySleepGate()
        client.workspacePageHandler = { workspace, _ in
            XCTAssertEqual(workspace.id, live.projectID)
            requested.fulfill()
            await response.wait(0)
            return SessionsPage(sessions: [live])
        }
        store.networkReachabilityStatus = .satisfied
        let refresh = Task {
            await store.refreshSessions(forProjectID: live.projectID, showLoading: true, consistency: .authoritative)
        }
        await fulfillment(of: [requested], timeout: 5)
        do {
            XCTAssertTrue(store.isLoading)
            XCTAssertTrue(store.isShowingCachedSessionIndex)
            XCTAssertEqual(store.cachedPreviewSessionIDs, ["cached", "cached-twin"])
            try await captureWhileWaiting()
        } catch {
            await response.release()
            await refresh.value
            throw error
        }
        await response.release()
        await refresh.value
    }

    private func verifyColdLaunchReference(_ row: AgentSession, store: SessionStore) throws {
        let app = store.appStore
        let snapshot = SessionRestoreSnapshot(profileID: "qa-a", endpoint: app.endpoint, session: row)
        let saved = try JSONEncoder().encode(snapshot).base64EncodedString()
        let route = WorkbenchRestorationRoute.session(id: row.id, source: .sessions)
        let restored = try XCTUnwrap(route.restoreSnapshot(
            from: saved, currentProfileID: "qa-a", currentEndpoint: app.endpoint
        ))
        XCTAssertTrue(restored.endpoint.isEmpty)
        XCTAssertEqual(restored.requiresCurrentIndexEntry, true)
        XCTAssertNil(restored.session.sessionIndexPreviewOrigin)
        XCTAssertTrue(restored.session.dir.isEmpty)
        XCTAssertTrue(restored.session.project.isEmpty)
        XCTAssertTrue(restored.session.title.isEmpty)
        XCTAssertFalse(restored.session.allowsDirectInput)
        XCTAssertNil(route.restoreSnapshot(from: saved, currentProfileID: "qa-b", currentEndpoint: app.endpoint))
        let current = try XCTUnwrap(store.currentSessionMatchingPreview(restored.session))
        XCTAssertEqual(current.id, row.id)
        XCTAssertEqual(current.dir, row.dir)
        XCTAssertFalse(current.allowsDirectInput)
    }

    func testColdLaunchRejectsForeignWorkspaceEvenWhenBothIndexFilesExist() async throws {
        let (app, profile) = try await makeConfiguredAppStore(profileID: "qa-a")
        let workspace = Self.sampleWorkspace
        let now = Self.coldLaunchTime
        let location = makeTempDirectory()
        let disk = SessionIndexDiskCache(directoryURL: location)
        let settings = makeIsolatedDefaults()
        let recent = RecentWorkspaceStore(defaults: settings)
        recent.save([workspace], profileID: "qa-b")
        for host in [profile, "qa-b"] {
            let row = makeCachedRecord(id: host, projectID: workspace.id, status: "running", recencyAt: now)
            XCTAssertTrue(disk.save(profileID: host, records: [row], capturedAt: now))
        }

        func start() -> SessionStore {
            SessionStore(
                appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
                recentWorkspaceStore: RecentWorkspaceStore(defaults: settings),
                sessionHistoryReadStateStore: SessionHistoryReadStateStore(defaults: settings),
                clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
                networkPathStatusSource: StaticNetworkPathStatusSource(.unsatisfied),
                sessionListNow: { now }, sessionIndexDiskCache: SessionIndexDiskCache(directoryURL: location)
            )
        }

        let missing = start()
        XCTAssertTrue(missing.sessions.isEmpty, "不能用其他主机的同 ID 工作区恢复")
        XCTAssertFalse(missing.isShowingCachedSessionIndex)
        XCTAssertNotNil(disk.load(profileID: profile, now: now))
        recent.save([workspace], profileID: profile)
        let restored = start()
        XCTAssertEqual(restored.cachedPreviewSessionIDs, [profile], "已读水位缺失不应阻止列表回放")
        XCTAssertNil(restored.historyReadStateBySessionID[profile])
        XCTAssertFalse(restored.unreadHistorySessionIDs.contains(profile))
        XCTAssertNil(restored.historyCompletionObservedAtBySessionID[profile])
    }

    private func recordColdLaunchPhase(_ phase: String, compact: Bool) {
        let summary = phase == "seed"
            ? "后台写入已完成，已核对独立偏好域落盘、两个档案的索引与工作区，以及主机 A 的已读水位。"
            : "已核对写入标记来自另一进程，当前主机离线恢复两条只读记录，未混入第二台电脑。"
        let receipt = XCTAttachment(string: summary)
        receipt.name = "session-index-relaunch-\(phase)-\(compact ? "compact" : "wide")"
        receipt.lifetime = .keepAlways
        add(receipt)
    }
}
