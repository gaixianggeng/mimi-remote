import Foundation
import XCTest
@testable import MimiRemote

@MainActor
final class SessionIndexDiskCacheTests: XCTestCase {
    private var temporaryDirectories: [URL] = []

    override func tearDown() {
        for directory in temporaryDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        temporaryDirectories.removeAll()
        super.tearDown()
    }

    // MARK: - Disk Cache Core Behavior

    func testRoundTripAtomicWritePrivacyBoundaryAndSanitization() throws {
        let directory = makeTempDirectory()
        let cache = SessionIndexDiskCache(directoryURL: directory)
        let capturedAt = Date(timeIntervalSince1970: 1_750_000_000)
        let createdAt = Date(timeIntervalSince1970: 1_749_990_000)
        let updatedAt = Date(timeIntervalSince1970: 1_749_999_000)
        let recencyAt = Date(timeIntervalSince1970: 1_749_999_500)

        let longPreview = """
        # Files mentioned by the user:
        ## secret.env: /Users/secretuser/private/secret.env
        ## My request:
        Inspect /Users/secretuser/work/repo and \(String(repeating: "summary ", count: 40))
        """
        let richSession = AgentSession(
            id: "sess-rich-1",
            projectID: "ws-alpha",
            project: "Alpha Repo",
            dir: "/work/alpha",
            title: "  Fix   startup\n\tcache   ",
            status: SessionStatus.waitingForApproval.rawValue,
            source: "codex",
            runtimeProvider: "codex",
            resumeID: "sess-rich-1",
            createdAt: createdAt,
            updatedAt: updatedAt,
            recencyAt: recencyAt,
            preview: longPreview,
            activeTurnID: "secret-active-turn-id",
            lastSeq: 99,
            revision: 7,
            usage: UsageSummary(inputTokens: 123, outputTokens: 456, totalTokens: 579, costUSD: 0.12),
            rateLimit: RateLimitSummary(
                limitName: "Codex",
                planType: "pro",
                primaryUsedPercent: 50,
                secondaryUsedPercent: 20,
                primaryResetsAt: nil,
                secondaryResetsAt: nil,
                primaryWindowDurationMins: 300,
                secondaryWindowDurationMins: 10_080,
                hasCredits: false,
                creditsUnlimited: false,
                creditBalance: nil
            ),
            pendingApproval: ApprovalSummary(
                id: "approval-secret-1",
                title: "Run shell command",
                body: "SECRET_APPROVAL_PAYLOAD_TOKEN=abc123",
                kind: "command",
                count: 1
            ),
            pendingUserInput: AgentUserInputRequest(
                id: "input-secret-1",
                threadID: "sess-rich-1",
                turnID: "secret-active-turn-id",
                itemID: "item-1",
                questions: []
            ),
            goal: ThreadGoal(
                threadID: "sess-rich-1",
                objective: "SECRET_GOAL_OBJECTIVE",
                status: .active
            ),
            appServerSessionID: "secret-appserver-session-id",
            parentThreadID: nil,
            isSubagent: false,
            canAcceptDirectInput: false,
            claudeOwner: ClaudeSessionOwner(
                entrypoint: "cli",
                kind: "terminal",
                status: "running",
                pid: 4242,
                statusUpdatedAt: updatedAt,
                waitingKind: .permission
            ),
            writerHeldElsewhere: true,
            spawnedFromThreadID: "parent-root-1",
            sessionOrigin: "cli",
            context: SessionContextSnapshot(git: SessionContextGitInfo(branch: "feat/swr-cache"))
        )

        let draft = AgentSession(
            id: "local:draft-1",
            projectID: "ws-alpha",
            project: "Alpha Repo",
            dir: "/work/alpha",
            title: "Local Draft",
            status: "draft",
            source: "local",
            resumeID: nil,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
        let subagent = AgentSession(
            id: "sess-subagent-1",
            projectID: "ws-alpha",
            project: "Alpha Repo",
            dir: "/work/alpha",
            title: "Subagent",
            status: SessionStatus.completed.rawValue,
            source: "codex",
            resumeID: "sess-subagent-1",
            createdAt: createdAt,
            updatedAt: updatedAt,
            parentThreadID: "sess-rich-1",
            isSubagent: true
        )

        XCTAssertTrue(
            cache.save(
                profileID: "profile-alpha",
                sessions: [richSession, draft, subagent],
                pinnedSessionIDs: [richSession.id],
                capturedAt: capturedAt
            )
        )

        let fileURL = cache.snapshotFileURL(for: "profile-alpha")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        let resourceValues = try fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(resourceValues.isExcludedFromBackup, true)

        let rawJSON = try String(contentsOf: fileURL, encoding: .utf8)
        for forbidden in [
            "secret-active-turn-id",
            "SECRET_APPROVAL_PAYLOAD_TOKEN",
            "approval-secret-1",
            "input-secret-1",
            "SECRET_GOAL_OBJECTIVE",
            "secret-appserver-session-id",
            "secretuser",
            "Files mentioned by the user",
            "pending_approval",
            "pending_user_input",
            "active_turn_id",
            "claude_owner",
            "rate_limit"
        ] {
            XCTAssertFalse(rawJSON.contains(forbidden), "Persisted disk cache must never contain \(forbidden)")
        }

        let loaded = try XCTUnwrap(cache.load(profileID: "profile-alpha", now: capturedAt.addingTimeInterval(60)))
        XCTAssertEqual(loaded.schemaVersion, SessionIndexDiskCacheSnapshot.currentSchemaVersion)
        XCTAssertEqual(loaded.profileID, "profile-alpha")
        XCTAssertEqual(loaded.capturedAt, capturedAt)
        XCTAssertEqual(loaded.sessions.count, 1, "Local drafts and subagents must be excluded")

        let record = try XCTUnwrap(loaded.sessions.first)
        XCTAssertEqual(record.id, "sess-rich-1")
        XCTAssertEqual(record.projectID, "ws-alpha")
        XCTAssertEqual(record.title, "Fix startup cache")
        XCTAssertEqual(record.status, SessionStatus.idle.rawValue)
        XCTAssertTrue(record.wasActiveAtCapture)
        XCTAssertEqual(record.branch, "feat/swr-cache")
        XCTAssertEqual(record.parentSessionID, "parent-root-1")
        XCTAssertEqual(record.sessionOrigin, "cli")
        XCTAssertTrue(record.isPinned)
        let preview = try XCTUnwrap(record.preview)
        XCTAssertLessThanOrEqual(preview.count, CachedSessionIndexRecord.maxPreviewLength)
        XCTAssertTrue(preview.contains("~/work/repo"))
        XCTAssertFalse(preview.contains("/Users/secretuser"))
    }

    func testSchemaVersionMismatchCorruptionAndProfileMismatchCleanlyDiscardAndRebuild() throws {
        let directory = makeTempDirectory()
        let cache = SessionIndexDiskCache(directoryURL: directory)
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let fileURL = cache.snapshotFileURL(for: "profile-v")

        // 1. Unsupported schema version
        let wrongVersion = SessionIndexDiskCacheSnapshot(
            schemaVersion: SessionIndexDiskCacheSnapshot.currentSchemaVersion + 1,
            profileID: "profile-v",
            capturedAt: now,
            sessions: [makeCachedRecord(id: "old-schema", projectID: "ws-1", recencyAt: now)]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        try encoder.encode(wrongVersion).write(to: fileURL, options: .atomic)
        XCTAssertNil(cache.load(profileID: "profile-v", now: now))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))

        // 2. Corrupt JSON
        try Data("{not-valid-json".utf8).write(to: fileURL, options: .atomic)
        XCTAssertNil(cache.load(profileID: "profile-v", now: now))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))

        // 3. Profile ownership mismatch inside file
        let wrongOwner = SessionIndexDiskCacheSnapshot(
            schemaVersion: SessionIndexDiskCacheSnapshot.currentSchemaVersion,
            profileID: "profile-other",
            capturedAt: now,
            sessions: [makeCachedRecord(id: "other-owner", projectID: "ws-1", recencyAt: now)]
        )
        try encoder.encode(wrongOwner).write(to: fileURL, options: .atomic)
        XCTAssertNil(cache.load(profileID: "profile-v", now: now))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))

        // 4. Clean rebuild after discard
        XCTAssertTrue(
            cache.save(
                profileID: "profile-v",
                records: [makeCachedRecord(id: "rebuilt-1", projectID: "ws-1", recencyAt: now)],
                capturedAt: now
            )
        )
        XCTAssertEqual(cache.load(profileID: "profile-v", now: now)?.sessions.map(\.id), ["rebuilt-1"])
    }

    func testTTLExpiryDiscardsExpiredSnapshot() {
        let directory = makeTempDirectory()
        let ttl: TimeInterval = 7 * 24 * 60 * 60
        let cache = SessionIndexDiskCache(
            directoryURL: directory,
            configuration: .init(ttl: ttl)
        )
        let capturedAt = Date(timeIntervalSince1970: 1_750_000_000)

        XCTAssertTrue(
            cache.save(
                profileID: "profile-ttl",
                records: [makeCachedRecord(id: "ttl-1", projectID: "ws-1", recencyAt: capturedAt)],
                capturedAt: capturedAt
            )
        )

        XCTAssertNotNil(cache.load(profileID: "profile-ttl", now: capturedAt.addingTimeInterval(ttl - 1)))
        XCTAssertNil(cache.load(profileID: "profile-ttl", now: capturedAt.addingTimeInterval(ttl + 1)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.snapshotFileURL(for: "profile-ttl").path))
    }

    func testEntryCapByteCapAndMultiHostLRUEviction() throws {
        let directory = makeTempDirectory()
        let now = Date(timeIntervalSince1970: 1_750_000_000)

        // 1. Per-host entry cap keeps most recent sessions
        let entryCapCache = SessionIndexDiskCache(
            directoryURL: directory.appendingPathComponent("entry-cap", isDirectory: true),
            configuration: .init(maxSessionsPerHost: 5)
        )
        let twelveRecords = (1...12).map { index in
            makeCachedRecord(
                id: "sess-\(index)",
                projectID: "ws-1",
                recencyAt: now.addingTimeInterval(TimeInterval(index * 60))
            )
        }
        XCTAssertTrue(entryCapCache.save(profileID: "host-a", records: twelveRecords, capturedAt: now))
        let loadedEntryCap = try XCTUnwrap(entryCapCache.load(profileID: "host-a", now: now))
        XCTAssertEqual(loadedEntryCap.sessions.map(\.id), ["sess-12", "sess-11", "sess-10", "sess-9", "sess-8"])

        // 2. Per-host byte cap trims oldest entries until encoded payload fits strictly within budget
        let byteLimit = 1_400
        let byteCapCache = SessionIndexDiskCache(
            directoryURL: directory.appendingPathComponent("byte-cap", isDirectory: true),
            configuration: .init(maxSessionsPerHost: 50, maxBytesPerHost: byteLimit)
        )
        let bulkyRecords = (1...15).map { index in
            makeCachedRecord(
                id: "bulky-\(index)",
                projectID: "ws-1",
                title: "Session \(index) " + String(repeating: "T", count: 80),
                preview: String(repeating: "P", count: 120),
                recencyAt: now.addingTimeInterval(TimeInterval(index * 100))
            )
        }
        XCTAssertTrue(byteCapCache.save(profileID: "host-bytes", records: bulkyRecords, capturedAt: now))
        let fileURL = byteCapCache.snapshotFileURL(for: "host-bytes")
        let fileSize = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int
        )
        XCTAssertLessThanOrEqual(fileSize, byteLimit)
        let loadedByteCap = try XCTUnwrap(byteCapCache.load(profileID: "host-bytes", now: now))
        XCTAssertFalse(loadedByteCap.sessions.isEmpty)
        XCTAssertLessThan(loadedByteCap.sessions.count, bulkyRecords.count)
        XCTAssertEqual(loadedByteCap.sessions.first?.id, "bulky-15", "Most recent session must survive byte trimming")

        // 3. Multi-host LRU eviction (cap = 3)
        let lruCache = SessionIndexDiskCache(
            directoryURL: directory.appendingPathComponent("lru", isDirectory: true),
            configuration: .init(maxRetainedHosts: 3)
        )
        XCTAssertTrue(lruCache.save(profileID: "host-1", records: [makeCachedRecord(id: "s1", projectID: "ws", recencyAt: now)], capturedAt: now, now: now.addingTimeInterval(1)))
        XCTAssertTrue(lruCache.save(profileID: "host-2", records: [makeCachedRecord(id: "s2", projectID: "ws", recencyAt: now)], capturedAt: now, now: now.addingTimeInterval(2)))
        XCTAssertTrue(lruCache.save(profileID: "host-3", records: [makeCachedRecord(id: "s3", projectID: "ws", recencyAt: now)], capturedAt: now, now: now.addingTimeInterval(3)))

        // Touch host-1 so host-2 becomes least recently used
        XCTAssertNotNil(lruCache.load(profileID: "host-1", now: now.addingTimeInterval(4)))

        // Adding host-4 evicts host-2
        XCTAssertTrue(lruCache.save(profileID: "host-4", records: [makeCachedRecord(id: "s4", projectID: "ws", recencyAt: now)], capturedAt: now, now: now.addingTimeInterval(5)))

        XCTAssertNotNil(lruCache.load(profileID: "host-1", now: now.addingTimeInterval(6)))
        XCTAssertNil(lruCache.load(profileID: "host-2", now: now.addingTimeInterval(6)), "LRU victim host-2 must be evicted")
        XCTAssertFalse(FileManager.default.fileExists(atPath: lruCache.snapshotFileURL(for: "host-2").path))
        XCTAssertNotNil(lruCache.load(profileID: "host-3", now: now.addingTimeInterval(6)))
        XCTAssertNotNil(lruCache.load(profileID: "host-4", now: now.addingTimeInterval(6)))
    }

    func testStaleRunningAndWaitingStatesAreConservativelyDowngradedOnHydration() {
        let workspace = AgentWorkspace(id: "ws-1", name: "Repo", path: "/work/repo", lastOpenedAt: Date())
        let now = Date(timeIntervalSince1970: 1_750_000_000)

        let activeStatuses = [
            SessionStatus.running.rawValue,
            "in_progress",
            SessionStatus.waitingForApproval.rawValue,
            SessionStatus.waitingForInput.rawValue,
            "waiting",
            "pending",
            "draft",
            "unknown_future_active_status"
        ]

        for rawStatus in activeStatuses {
            let record = CachedSessionIndexRecord(
                id: "stale-\(rawStatus)",
                projectID: workspace.id,
                project: workspace.name,
                dir: workspace.path,
                title: "Stale \(rawStatus)",
                preview: "Preview",
                status: rawStatus,
                source: "codex",
                runtimeProvider: "codex",
                createdAt: now.addingTimeInterval(-600),
                updatedAt: now,
                recencyAt: now,
                branch: "main",
                parentSessionID: nil,
                sessionOrigin: nil,
                isPinned: false,
                wasActiveAtCapture: true
            )
            let hydrated = record.hydratedSession(in: workspace)
            XCTAssertEqual(hydrated.status, SessionStatus.idle.rawValue, "Status \(rawStatus) must downgrade to idle")
            XCTAssertFalse(hydrated.isRunning, "Hydrated \(rawStatus) must not report isRunning")
            XCTAssertEqual(hydrated.activityState, .idle)
            XCTAssertNil(hydrated.activeTurnID)
            XCTAssertNil(hydrated.pendingApproval)
            XCTAssertNil(hydrated.pendingUserInput)
            XCTAssertNil(hydrated.claudeOwner)
            XCTAssertNil(hydrated.writerHeldElsewhere)
            XCTAssertFalse(hydrated.displayStatus(foregroundActivity: nil).showsSpinner)
        }

        // Safe terminal statuses are preserved without spinners or interactive prompts
        for terminalStatus in [
            SessionStatus.idle.rawValue,
            SessionStatus.completed.rawValue,
            SessionStatus.history.rawValue,
            SessionStatus.closed.rawValue,
            SessionStatus.failed.rawValue
        ] {
            let record = makeCachedRecord(id: "term-\(terminalStatus)", projectID: workspace.id, status: terminalStatus, recencyAt: now)
            let hydrated = record.hydratedSession(in: workspace)
            XCTAssertEqual(hydrated.status, terminalStatus)
            XCTAssertFalse(hydrated.isRunning)
            XCTAssertFalse(hydrated.displayStatus(foregroundActivity: nil).showsSpinner)
        }
    }

    // MARK: - SessionStore Cold-Start, Weak-Network SWR & Lifecycle Integration

    func testColdStartHydrationDoesNotFakeJustCompletedAndSurvivesWeakNetworkTimeout() async throws {
        let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let capturedAt = now.addingTimeInterval(-300)
        let workspace = AgentWorkspace(id: "ws-cold", name: "Mimi", path: "/work/mimi", lastOpenedAt: capturedAt)
        let (appStore, profileID) = try await makeConfiguredAppStore(profileID: "mac-cold")

        let workspaceDefaults = makeIsolatedDefaults()
        let recentStore = RecentWorkspaceStore(defaults: workspaceDefaults)
        recentStore.save([workspace], profileID: appStore.notificationRoutingProfileID)

        // Simulate a session that was observed running right before the app was killed
        let readStateDefaults = makeIsolatedDefaults()
        let readStateStore = SessionHistoryReadStateStore(defaults: readStateDefaults)
        var runningReadState = SessionHistoryReadState()
        runningReadState.observedRunning = true
        runningReadState.pendingTurnID = "turn-before-kill"
        readStateStore.save(["sess-was-running": runningReadState], profileID: appStore.notificationRoutingProfileID)

        let runningBeforeKill = AgentSession(
            id: "sess-was-running",
            projectID: workspace.id,
            project: workspace.name,
            dir: workspace.path,
            title: "Build release",
            status: SessionStatus.running.rawValue,
            source: "codex",
            runtimeProvider: "codex",
            resumeID: "sess-was-running",
            createdAt: capturedAt.addingTimeInterval(-600),
            updatedAt: capturedAt,
            recencyAt: capturedAt,
            preview: "Running tests",
            activeTurnID: "turn-before-kill"
        )
        let historyBeforeKill = AgentSession(
            id: "sess-history",
            projectID: workspace.id,
            project: workspace.name,
            dir: workspace.path,
            title: "Review PR",
            status: SessionStatus.completed.rawValue,
            source: "claude",
            runtimeProvider: "claude",
            resumeID: "sess-history",
            createdAt: capturedAt.addingTimeInterval(-1200),
            updatedAt: capturedAt.addingTimeInterval(-60),
            recencyAt: capturedAt.addingTimeInterval(-60),
            preview: "All checks passed"
        )
        XCTAssertTrue(
            cache.save(
                profileID: profileID,
                sessions: [runningBeforeKill, historyBeforeKill],
                capturedAt: capturedAt
            )
        )

        let failingClient = MockSessionStoreClient(
            projects: [workspace.project],
            sessions: [],
            workspaceSessionsError: [workspace.id: URLError(.timedOut)]
        )
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            recentWorkspaceStore: recentStore,
            sessionHistoryReadStateStore: readStateStore,
            clientFactory: { failingClient },
            sessionListNow: { now },
            sessionIndexDiskCache: cache,
            sessionIndexDiskCacheDebounceNanoseconds: 0
        )

        // Cold-start hydration populates workspaces & downgraded sessions immediately
        XCTAssertEqual(store.recentWorkspaces.map(\.id), [workspace.id])
        XCTAssertTrue(store.isShowingCachedSessionIndex)
        XCTAssertEqual(store.cachedSessionIndexCapturedAt, capturedAt)
        XCTAssertEqual(store.cachedPreviewSessionIDs, ["sess-was-running", "sess-history"])
        let hydratedRunning = try XCTUnwrap(store.sessionsByID["sess-was-running"])
        XCTAssertEqual(hydratedRunning.status, SessionStatus.idle.rawValue)
        XCTAssertFalse(hydratedRunning.isRunning)
        XCTAssertNil(hydratedRunning.activeTurnID)
        XCTAssertTrue(store.openedWorkspaceSessionLibrarySessions.contains { $0.id == "sess-was-running" })

        // Critical #1687 check: downgraded cached session must NOT fake a running -> completed transition
        XCTAssertNil(store.historyCompletionObservedAtBySessionID["sess-was-running"])
        XCTAssertFalse(store.unreadHistorySessionIDs.contains("sess-was-running"))
        XCTAssertEqual(store.historyReadStateBySessionID["sess-was-running"]?.observedRunning, true)

        // Simulate weak-network warm-up followed by timeout failure
        let warmUpToken = store.beginConnectionWarmUp()
        appStore.connectionStatus = .failed("Request timed out")
        XCTAssertEqual(
            SessionListPresentationState.resolve(
                hasVisibleSessions: !store.openedWorkspaceSessionLibrarySessions.isEmpty,
                hasOpenedWorkspace: !store.sidebarProjects.isEmpty,
                isLoading: store.isLoading,
                isSearching: false,
                isFiltering: false,
                isNetworkUnavailable: false,
                errorMessage: store.errorMessage,
                connectionStatus: appStore.connectionStatus,
                hasLoadedWorkspaceCatalog: false,
                isEstablishingConnection: store.isEstablishingConnection,
                awaitsInitialSessionLibrary: false
            ),
            .content
        )
        let syncingBanner = SessionIndexCacheBannerModel.resolve(
            isShowingCachedSessionIndex: store.isShowingCachedSessionIndex,
            capturedAt: store.cachedSessionIndexCapturedAt,
            isSyncing: store.isEstablishingConnection,
            isNetworkUnavailable: false,
            now: now
        )
        XCTAssertEqual(syncingBanner?.isSyncing, true)
        XCTAssertEqual(syncingBanner?.text, L10n.text("ui.session_cache_syncing"))

        store.endConnectionWarmUp(warmUpToken)
        // Even after warm-up ends in failure, cached sessions remain visible (no blank error screen)
        XCTAssertEqual(
            SessionListPresentationState.resolve(
                hasVisibleSessions: !store.openedWorkspaceSessionLibrarySessions.isEmpty,
                hasOpenedWorkspace: !store.sidebarProjects.isEmpty,
                isLoading: false,
                isSearching: false,
                isFiltering: false,
                isNetworkUnavailable: false,
                errorMessage: "Request timed out",
                connectionStatus: .failed("Request timed out"),
                hasLoadedWorkspaceCatalog: false,
                isEstablishingConnection: false,
                awaitsInitialSessionLibrary: false
            ),
            .content
        )
        let staleBanner = SessionIndexCacheBannerModel.resolve(
            isShowingCachedSessionIndex: store.isShowingCachedSessionIndex,
            capturedAt: store.cachedSessionIndexCapturedAt,
            isSyncing: false,
            isNetworkUnavailable: false,
            now: now
        )
        XCTAssertEqual(staleBanner?.isSyncing, false)
        XCTAssertNotNil(staleBanner?.text)

        // Offline/failed cold start must not extend disk cache capturedAt
        XCTAssertEqual(cache.load(profileID: profileID, now: now)?.capturedAt, capturedAt)
    }

    func testLiveRefreshReplacesCachedPreviewPrunesGhostsAndDebouncesDiskPersist() async throws {
        let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        var now = Date(timeIntervalSince1970: 1_750_000_000)
        let capturedAt = now.addingTimeInterval(-600)
        let workspace = AgentWorkspace(id: "ws-live", name: "App", path: "/work/app", lastOpenedAt: capturedAt)
        let (appStore, profileID) = try await makeConfiguredAppStore(profileID: "mac-live")

        let workspaceDefaults = makeIsolatedDefaults()
        let recentStore = RecentWorkspaceStore(defaults: workspaceDefaults)
        recentStore.save([workspace], profileID: appStore.notificationRoutingProfileID)

        // Pre-populate disk cache with S1 (was running) + S2 (deleted on server while offline)
        XCTAssertTrue(
            cache.save(
                profileID: profileID,
                records: [
                    makeCachedRecord(id: "s1", projectID: workspace.id, title: "Old Title", status: "running", recencyAt: capturedAt),
                    makeCachedRecord(id: "s2-ghost", projectID: workspace.id, title: "Deleted Remote", status: "completed", recencyAt: capturedAt.addingTimeInterval(-10))
                ],
                capturedAt: capturedAt
            )
        )

        let liveS1 = AgentSession(
            id: "s1",
            projectID: workspace.id,
            project: workspace.name,
            dir: workspace.path,
            title: "Updated Live Title",
            status: SessionStatus.running.rawValue,
            source: "codex",
            runtimeProvider: "codex",
            resumeID: "s1",
            createdAt: capturedAt.addingTimeInterval(-100),
            updatedAt: now,
            recencyAt: now,
            preview: "Live progress",
            activeTurnID: "turn-live-1"
        )
        let liveS3 = AgentSession(
            id: "s3-new",
            projectID: workspace.id,
            project: workspace.name,
            dir: workspace.path,
            title: "Brand New Session",
            status: SessionStatus.completed.rawValue,
            source: "codex",
            runtimeProvider: "codex",
            resumeID: "s3-new",
            createdAt: now.addingTimeInterval(-30),
            updatedAt: now,
            recencyAt: now,
            preview: "Fresh result"
        )

        let client = MockSessionStoreClient(
            projects: [workspace.project],
            sessions: [],
            workspacePages: [workspace.id: SessionsPage(sessions: [liveS1, liveS3])]
        )
        var debounceDelays: [UInt64] = []
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            recentWorkspaceStore: recentStore,
            clientFactory: { client },
            sessionListNow: { now },
            sessionIndexDiskCache: cache,
            sessionIndexDiskCacheDebounceNanoseconds: 1_500_000_000,
            sessionIndexDiskCacheSleep: { delay in
                debounceDelays.append(delay)
            }
        )

        XCTAssertTrue(store.isShowingCachedSessionIndex)
        XCTAssertEqual(Set(store.sessions.map(\.id)), ["s1", "s2-ghost"])

        // Live refresh replaces cached preview, restores real running state, and prunes ghost row
        now = now.addingTimeInterval(30)
        await store.refreshAll(autoAttach: false)
        // `refreshAll` with no selected project defers the multi-workspace fetch to `refreshSessionLibraryIndexIfStale`.
        await store.refreshSessionLibraryIndex(authoritative: false)
        if let persistTask = store.sessionIndexDiskCachePersistTask {
            await persistTask.value
        }

        XCTAssertFalse(store.isShowingCachedSessionIndex)
        XCTAssertTrue(store.cachedPreviewSessionIDs.isEmpty)
        XCTAssertNil(store.cachedSessionIndexCapturedAt)
        XCTAssertEqual(Set(store.sessions.map(\.id)), ["s1", "s3-new"])
        XCTAssertNil(store.sessionsByID["s2-ghost"], "Ghost cached row absent from live first page must be pruned")
        XCTAssertEqual(store.sessionsByID["s1"]?.title, "Updated Live Title")
        XCTAssertEqual(store.sessionsByID["s1"]?.activeTurnID, "turn-live-1")
        XCTAssertTrue(store.sessionsByID["s1"]?.isRunning == true)

        XCTAssertFalse(debounceDelays.isEmpty)
        XCTAssertTrue(debounceDelays.allSatisfy { $0 == 1_500_000_000 })

        let persisted = try XCTUnwrap(cache.load(profileID: profileID, now: now.addingTimeInterval(1)))
        XCTAssertEqual(Set(persisted.sessions.map(\.id)), ["s1", "s3-new"])
        XCTAssertEqual(persisted.sessions.first(where: { $0.id == "s1" })?.status, SessionStatus.idle.rawValue)
        XCTAssertEqual(persisted.sessions.first(where: { $0.id == "s1" })?.wasActiveAtCapture, true)
    }

    func testInFlightSaveKeepsSuccessorAndCannotRestoreForgottenWorkspace() async throws {
        let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let (appStore, profileID) = try await makeConfiguredAppStore(profileID: "mac-persist")
        let now = Date()
        let workspace = AgentWorkspace(id: "ws", name: "Demo", path: "/work/demo", lastOpenedAt: now)
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([workspace], profileID: appStore.notificationRoutingProfileID)
        let record = makeCachedRecord(id: "cached", projectID: workspace.id, recencyAt: now)
        XCTAssertTrue(cache.save(profileID: profileID, records: [record], capturedAt: now))
        var captured: XCTestExpectation?
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            recentWorkspaceStore: recent,
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
            sessionListNow: {
                captured?.fulfill()
                captured = nil
                return now
            },
            sessionIndexDiskCache: cache,
            sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        XCTAssertEqual(store.sessions.map(\.id), [record.id])
        store.markLiveSessionsArrived(store.sessions)

        // 在两次写入前分别挡住串行 I/O 队列，精确控制完成顺序，不阻塞 MainActor。
        func blockWrites() -> DispatchSemaphore {
            let gate = DispatchSemaphore(value: 0)
            cache.enqueueBackgroundSave(profileID: "barrier", records: []) {
                if gate.wait(timeout: .now() + 10) == .timedOut { XCTFail("缓存写入未释放") }
            }
            return gate
        }
        func scheduleSave() async throws -> Task<Void, Never> {
            let snapshot = expectation(description: "已采集待存储的会话列表")
            captured = snapshot
            store.scheduleSessionIndexDiskCachePersist()
            let task = try XCTUnwrap(store.sessionIndexDiskCachePersistTask)
            await fulfillment(of: [snapshot], timeout: 3)
            XCTAssertEqual(store.sessionIndexDiskCachePersistTask, task)
            return task
        }

        let firstGate = blockWrites()
        defer { firstGate.signal() }
        let first = try await scheduleSave()
        let secondGate = blockWrites()
        defer { secondGate.signal() }
        let second = try await scheduleSave()
        XCTAssertTrue(first.isCancelled)
        firstGate.signal()
        await first.value
        XCTAssertEqual(store.sessionIndexDiskCachePersistTask, second)

        store.removeWorkspaceFromSessionIndexDiskCache(projectID: workspace.id)
        secondGate.signal()
        await second.value
        XCTAssertNil(store.sessionIndexDiskCachePersistTask)
        XCTAssertNil(cache.load(profileID: profileID, now: now))
    }

    func testHostSwitchHydratesFromDiskCacheWhenWarmSnapshotAbsentAndWipesOnInstallationChange() async throws {
        let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let appStore = makeIsolatedAppStore()

        // Create Mac A (initially unbound installation) and Mac B
        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://127.0.0.1:8787",
            token: "token-a",
            profileTarget: .newProfile(id: "mac-a", displayName: "Mac A"),
            installationID: nil
        ))
        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://127.0.0.1:8788",
            token: "token-b",
            profileTarget: .newProfile(id: "mac-b", displayName: "Mac B"),
            installationID: "install-b"
        ))

        let workspaceA = AgentWorkspace(id: "ws-a", name: "Repo A", path: "/work/a", lastOpenedAt: now)
        let workspaceDefaults = makeIsolatedDefaults()
        let recentStore = RecentWorkspaceStore(defaults: workspaceDefaults)
        recentStore.save([workspaceA], profileID: "mac-a")

        XCTAssertTrue(
            cache.save(
                profileID: "mac-a",
                records: [makeCachedRecord(id: "a-cached-1", projectID: workspaceA.id, title: "Mac A Cached", status: "running", recencyAt: now)],
                capturedAt: now
            )
        )

        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            recentWorkspaceStore: recentStore,
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
            sessionListNow: { now },
            sessionIndexDiskCache: cache,
            sessionIndexDiskCacheDebounceNanoseconds: 0
        )

        // Currently on Mac B with no cache
        XCTAssertFalse(store.isShowingCachedSessionIndex)
        XCTAssertTrue(store.sessions.isEmpty)

        // Switch to Mac A (no HostWarmSnapshot in memory -> hydrates from SessionIndexDiskCache)
        _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
            endpoint: "http://127.0.0.1:8787",
            token: "token-a",
            profileTarget: .existingProfile(id: "mac-a"),
            installationID: nil
        ))
        XCTAssertTrue(store.isShowingCachedSessionIndex)
        XCTAssertEqual(store.sessions.map(\.id), ["a-cached-1"])
        XCTAssertEqual(store.sessions.first?.status, SessionStatus.idle.rawValue)

        // Re-pair same profileID "mac-a" onto a newly bound installation -> must wipe disk cache and NOT hydrate old rows
        _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
            endpoint: "http://127.0.0.1:8799",
            token: "token-a-repaired",
            profileTarget: .existingProfile(id: "mac-a"),
            installationID: "install-a-new-computer"
        ))
        XCTAssertFalse(store.isShowingCachedSessionIndex)
        XCTAssertTrue(store.sessions.isEmpty)
        XCTAssertNil(cache.load(profileID: "mac-a", now: now))
    }

    func testDebugWorkbenchSeedIsNeverPersistedToDiskCache() async throws {
        let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let (appStore, profileID) = try await makeConfiguredAppStore(profileID: "mac-debug")

        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
            sessionIndexDiskCache: cache,
            sessionIndexDiskCacheDebounceNanoseconds: 0
        )

#if DEBUG
        store.applyDebugWorkbenchUISeedIfNeeded()
        XCTAssertFalse(store.sessions.isEmpty)
        XCTAssertFalse(store.isShowingCachedSessionIndex)

        store.hasObservedLiveSessionIndexForActiveScope = true
        store.scheduleSessionIndexDiskCachePersist()
        if let task = store.sessionIndexDiskCachePersistTask {
            await task.value
        }
        await store.persistSessionIndexSnapshotNow(for: profileID)

        // Every debug seed session has source == "debug" so CachedSessionIndexRecord rejects them too
        XCTAssertNil(cache.load(profileID: profileID))
#endif
    }

    func testCleanupOnProfileDeletionSignOutCredentialsInvalidWorkspaceRemovalAndArchive() async throws {
        let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let appStore = makeIsolatedAppStore()

        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://127.0.0.1:8787",
            token: "token-1",
            profileTarget: .newProfile(id: "mac-1", displayName: "Mac 1"),
            installationID: "inst-1"
        ))
        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://127.0.0.1:8788",
            token: "token-2",
            profileTarget: .newProfile(id: "mac-2", displayName: "Mac 2"),
            installationID: "inst-2"
        ))

        let ws1 = AgentWorkspace(id: "ws-keep", name: "Keep", path: "/work/keep", lastOpenedAt: now)
        let ws2 = AgentWorkspace(id: "ws-forget", name: "Forget", path: "/work/forget", lastOpenedAt: now)
        let workspaceDefaults = makeIsolatedDefaults()
        let recentStore = RecentWorkspaceStore(defaults: workspaceDefaults)
        recentStore.save([ws1, ws2], profileID: "mac-2")

        let prefDefaults = makeIsolatedDefaults()
        let prefStore = SessionListPreferenceStore(defaults: prefDefaults)
        prefStore.save(
            SessionListPreferences(pinnedSessionIDs: [], archivedSessionIDs: ["already-archived"]),
            profileID: "mac-2"
        )

        // Seed disk caches for both mac-1 and mac-2 (including an archived session & a deleted workspace session)
        XCTAssertTrue(cache.save(profileID: "mac-1", records: [makeCachedRecord(id: "m1-s1", projectID: "ws-m1", recencyAt: now)], capturedAt: now))
        XCTAssertTrue(
            cache.save(
                profileID: "mac-2",
                records: [
                    makeCachedRecord(id: "keep-1", projectID: ws1.id, recencyAt: now),
                    makeCachedRecord(id: "keep-archive-later", projectID: ws1.id, recencyAt: now.addingTimeInterval(-10)),
                    makeCachedRecord(id: "already-archived", projectID: ws1.id, recencyAt: now.addingTimeInterval(-20)),
                    makeCachedRecord(id: "forget-ws-1", projectID: ws2.id, recencyAt: now.addingTimeInterval(-30)),
                    makeCachedRecord(id: "deleted-ws-ghost", projectID: "ws-deleted-earlier", recencyAt: now.addingTimeInterval(-40))
                ],
                capturedAt: now
            )
        )

        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            recentWorkspaceStore: recentStore,
            sessionListPreferenceStore: prefStore,
            clientFactory: { MockSessionStoreClient(projects: [ws1.project, ws2.project], sessions: []) },
            sessionListNow: { now },
            sessionIndexDiskCache: cache,
            sessionIndexDiskCacheDebounceNanoseconds: 0
        )

        // 1. Hydration must NEVER resurrect archived sessions or deleted workspace sessions
        XCTAssertEqual(Set(store.sessions.map(\.id)), ["keep-1", "keep-archive-later", "forget-ws-1"])
        XCTAssertNil(store.sessionsByID["already-archived"])
        XCTAssertNil(store.sessionsByID["deleted-ws-ghost"])

        // 2. Forgetting a workspace immediately removes its sessions from disk cache
        store.forgetWorkspace(ws2.project)
        XCTAssertNil(store.sessionsByID["forget-ws-1"])
        let afterForget = try XCTUnwrap(cache.load(profileID: "mac-2", now: now))
        XCTAssertFalse(afterForget.sessions.contains { $0.projectID == ws2.id })

        // 3. Archiving a session immediately removes it from disk cache
        let archiveTarget = try XCTUnwrap(store.sessionsByID["keep-archive-later"])
        store.toggleSessionArchived(archiveTarget)
        let afterArchive = try XCTUnwrap(cache.load(profileID: "mac-2", now: now))
        XCTAssertFalse(afterArchive.sessions.contains { $0.id == "keep-archive-later" })
        XCTAssertTrue(afterArchive.sessions.contains { $0.id == "keep-1" })

        // 4. Deleting non-active profile removes ONLY that profile's disk cache
        try await store.deleteConnectionProfile(id: "mac-1")
        XCTAssertNil(cache.load(profileID: "mac-1", now: now))
        XCTAssertNotNil(cache.load(profileID: "mac-2", now: now))

        // 5. Credential invalidation wipes active profile's disk cache immediately
        store.terminateConnection(.credentialsInvalid)
        XCTAssertNil(cache.load(profileID: "mac-2", now: now))

        // 6. Clearing current profile (sign-out / forget host) wipes disk cache
        XCTAssertTrue(cache.save(profileID: "mac-2", records: [makeCachedRecord(id: "re-seeded", projectID: ws1.id, recencyAt: now)], capturedAt: now))
        try await store.clearCurrentConnectionProfile()
        XCTAssertNil(cache.load(profileID: "mac-2", now: now))
    }

    func testOfflineCachedHostSwitchRoundTripDoesNotPromoteCachedPreviewIntoWarmSnapshot() async throws {
        let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let capturedAt = now.addingTimeInterval(-180)
        let appStore = makeIsolatedAppStore()

        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://127.0.0.1:8788",
            token: "token-b",
            profileTarget: .newProfile(id: "mac-b", displayName: "Mac B"),
            installationID: "inst-b"
        ))
        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://127.0.0.1:8787",
            token: "token-a",
            profileTarget: .newProfile(id: "mac-a", displayName: "Mac A"),
            installationID: "inst-a"
        ))

        let workspaceA = AgentWorkspace(id: "ws-a", name: "Repo A", path: "/work/a", lastOpenedAt: capturedAt)
        let workspaceDefaults = makeIsolatedDefaults()
        let recentStore = RecentWorkspaceStore(defaults: workspaceDefaults)
        recentStore.save([workspaceA], profileID: "mac-a")

        let readStateDefaults = makeIsolatedDefaults()
        let readStateStore = SessionHistoryReadStateStore(defaults: readStateDefaults)
        var runningState = SessionHistoryReadState()
        runningState.observedRunning = true
        runningState.pendingTurnID = "turn-a-running"
        readStateStore.save(["sess-a-running": runningState], profileID: "mac-a")

        XCTAssertTrue(
            cache.save(
                profileID: "mac-a",
                records: [
                    makeCachedRecord(
                        id: "sess-a-running",
                        projectID: workspaceA.id,
                        title: "Offline Running Task",
                        status: SessionStatus.running.rawValue,
                        recencyAt: capturedAt
                    )
                ],
                capturedAt: capturedAt
            )
        )

        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            recentWorkspaceStore: recentStore,
            sessionHistoryReadStateStore: readStateStore,
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
            sessionListNow: { now },
            sessionIndexDiskCache: cache,
            sessionIndexDiskCacheDebounceNanoseconds: 0
        )

        // Mac A starts offline with cached preview hydrated and #1687 read state protected
        XCTAssertTrue(store.isShowingCachedSessionIndex)
        XCTAssertEqual(store.cachedPreviewSessionIDs, ["sess-a-running"])
        XCTAssertNil(store.historyCompletionObservedAtBySessionID["sess-a-running"])

        // Switch Mac A (offline cached) -> Mac B
        _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
            endpoint: "http://127.0.0.1:8788",
            token: "token-b",
            profileTarget: .existingProfile(id: "mac-b"),
            installationID: "inst-b"
        ))
        for _ in 0..<10 { await Task.yield() }
        XCTAssertNil(
            store.hostWarmSnapshotCache.snapshot(for: "mac-a"),
            "Un-synced cached previews must never be promoted into HostWarmSnapshotCache"
        )

        // Switch back Mac B -> Mac A: must hydrate from disk cache with full preview & #1687 protection intact
        _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
            endpoint: "http://127.0.0.1:8787",
            token: "token-a",
            profileTarget: .existingProfile(id: "mac-a"),
            installationID: "inst-a"
        ))
        XCTAssertTrue(store.isShowingCachedSessionIndex)
        XCTAssertEqual(store.cachedPreviewSessionIDs, ["sess-a-running"])
        XCTAssertEqual(store.cachedSessionIndexCapturedAt, capturedAt)
        XCTAssertEqual(store.sessionsByID["sess-a-running"]?.status, SessionStatus.idle.rawValue)
        XCTAssertNil(store.historyCompletionObservedAtBySessionID["sess-a-running"])
        XCTAssertFalse(store.unreadHistorySessionIDs.contains("sess-a-running"))
        XCTAssertEqual(store.historyReadStateBySessionID["sess-a-running"]?.observedRunning, true)
    }

    func testDirectAppStoreMarkCredentialsInvalidImmediatelyWipesDiskCache() async throws {
        let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let workspace = AgentWorkspace(id: "ws-auth", name: "AuthRepo", path: "/work/auth", lastOpenedAt: now)
        let (appStore, profileID) = try await makeConfiguredAppStore(profileID: "mac-preflight-401")

        let workspaceDefaults = makeIsolatedDefaults()
        let recentStore = RecentWorkspaceStore(defaults: workspaceDefaults)
        recentStore.save([workspace], profileID: appStore.notificationRoutingProfileID)

        XCTAssertTrue(
            cache.save(
                profileID: profileID,
                records: [makeCachedRecord(id: "revoked-1", projectID: workspace.id, recencyAt: now)],
                capturedAt: now
            )
        )

        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            recentWorkspaceStore: recentStore,
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
            sessionListNow: { now },
            sessionIndexDiskCache: cache,
            sessionIndexDiskCacheDebounceNanoseconds: 0
        )

        XCTAssertTrue(store.isShowingCachedSessionIndex)
        XCTAssertNotNil(cache.load(profileID: profileID, now: now))

        // Direct AppStore.markCredentialsInvalid() (e.g. 401/403 during preflightConnection) must wipe disk cache immediately
        appStore.markCredentialsInvalid()

        XCTAssertFalse(store.isShowingCachedSessionIndex)
        XCTAssertTrue(store.cachedPreviewSessionIDs.isEmpty)
        XCTAssertNil(cache.load(profileID: profileID, now: now))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.snapshotFileURL(for: profileID).path))

        // Simulated cold relaunch with clean in-memory termination must not resurrect wiped cache
        let (relaunchedApp, _) = try await makeConfiguredAppStore(profileID: profileID)
        let relaunchedStore = SessionStore(
            appStore: relaunchedApp,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            recentWorkspaceStore: recentStore,
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
            sessionListNow: { now },
            sessionIndexDiskCache: cache,
            sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        XCTAssertTrue(relaunchedStore.sessions.isEmpty)
        XCTAssertFalse(relaunchedStore.isShowingCachedSessionIndex)
    }

    func testUnavailableWorkspacePrunesCachedPreviewRowsDiskCacheAndClearsBanner() async throws {
        let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let w1 = AgentWorkspace(id: "ws-valid", name: "Valid", path: "/work/valid", lastOpenedAt: now)
        let w2 = AgentWorkspace(id: "ws-gone", name: "Gone", path: "/work/gone", lastOpenedAt: now.addingTimeInterval(-60))
        let (appStore, profileID) = try await makeConfiguredAppStore(profileID: "mac-unavail")

        let workspaceDefaults = makeIsolatedDefaults()
        let recentStore = RecentWorkspaceStore(defaults: workspaceDefaults)
        recentStore.save([w1, w2], profileID: appStore.notificationRoutingProfileID)

        XCTAssertTrue(
            cache.save(
                profileID: profileID,
                records: [
                    makeCachedRecord(id: "s-valid", projectID: w1.id, title: "Valid Session", recencyAt: now),
                    makeCachedRecord(id: "s-gone", projectID: w2.id, title: "Gone Workspace Session", recencyAt: now.addingTimeInterval(-30))
                ],
                capturedAt: now
            )
        )

        let liveValid = AgentSession(
            id: "s-valid",
            projectID: w1.id,
            project: w1.name,
            dir: w1.path,
            title: "Valid Session Live",
            status: SessionStatus.completed.rawValue,
            source: "codex",
            runtimeProvider: "codex",
            resumeID: "s-valid",
            createdAt: now.addingTimeInterval(-300),
            updatedAt: now,
            recencyAt: now
        )
        let client = MockSessionStoreClient(
            projects: [w1.project, w2.project],
            sessions: [],
            workspacePages: [w1.id: SessionsPage(sessions: [liveValid])]
        )
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            recentWorkspaceStore: recentStore,
            clientFactory: { client },
            sessionListNow: { now },
            sessionIndexDiskCache: cache,
            sessionIndexDiskCacheDebounceNanoseconds: 0
        )

        XCTAssertTrue(store.isShowingCachedSessionIndex)
        XCTAssertEqual(store.cachedPreviewSessionIDs, ["s-valid", "s-gone"])

        // W1 syncs live; W2 still has cached preview row so banner remains visible
        await store.refreshSessions(forProjectID: w1.id, showLoading: false)
        XCTAssertTrue(store.isShowingCachedSessionIndex)
        XCTAssertEqual(store.cachedPreviewSessionIDs, ["s-gone"])

        // W2 is determined unavailable on host -> stale cached rows & disk entry pruned, banner clears cleanly
        store.markWorkspaceUnavailable(w2.id)
        XCTAssertFalse(store.isShowingCachedSessionIndex)
        XCTAssertTrue(store.cachedPreviewSessionIDs.isEmpty)
        XCTAssertNil(store.cachedSessionIndexCapturedAt)
        XCTAssertNil(store.sessionsByID["s-gone"])
        XCTAssertNotNil(store.sessionsByID["s-valid"])

        let persisted = try XCTUnwrap(cache.load(profileID: profileID, now: now))
        XCTAssertFalse(persisted.sessions.contains { $0.projectID == w2.id })
    }

    func testCacheStatusBannerLocalizationInChineseAndEnglish() {
        XCTAssertEqual(
            L10n.text("ui.session_cache_syncing", language: .simplifiedChinese),
            "显示上次缓存 · 正在同步"
        )
        XCTAssertEqual(
            L10n.text("ui.session_cache_syncing", language: .english),
            "Showing cached list · Syncing"
        )
        XCTAssertEqual(
            L10n.formatTemplate(
                L10n.text("ui.session_cache_last_synced_at", language: .simplifiedChinese),
                arguments: ["14:30"]
            ),
            "显示上次缓存 · 上次同步于 14:30"
        )
        XCTAssertEqual(
            L10n.formatTemplate(
                L10n.text("ui.session_cache_last_synced_at", language: .english),
                arguments: ["14:30"]
            ),
            "Showing cached list · Last synced 14:30"
        )
        XCTAssertEqual(
            L10n.text("ui.session_cache_showing", language: .simplifiedChinese),
            "显示上次缓存"
        )
        XCTAssertEqual(
            L10n.text("ui.session_cache_showing", language: .english),
            "Showing cached list"
        )
    }

    func testFirstUsableLivePageFastFlushesWhileCachedPreviewsAreLoadedAndKeepsSyncingBanner() async throws {
        let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let capturedAt = now.addingTimeInterval(-120)
        let fastWorkspace = AgentWorkspace(id: "ws-fast", name: "FastRepo", path: "/work/fast", lastOpenedAt: now)
        let slowWorkspace = AgentWorkspace(id: "ws-slow", name: "SlowRepo", path: "/work/slow", lastOpenedAt: now.addingTimeInterval(-60))
        let (appStore, profileID) = try await makeConfiguredAppStore(profileID: "mac-fast-flush")
        appStore.connectionStatus = .connected("OK")

        let workspaceDefaults = makeIsolatedDefaults()
        let recentStore = RecentWorkspaceStore(defaults: workspaceDefaults)
        recentStore.save([fastWorkspace, slowWorkspace], profileID: appStore.notificationRoutingProfileID)

        XCTAssertTrue(
            cache.save(
                profileID: profileID,
                records: [
                    makeCachedRecord(
                        id: "s-fast-running",
                        projectID: fastWorkspace.id,
                        title: "Cached Active Session",
                        status: SessionStatus.running.rawValue,
                        recencyAt: capturedAt
                    ),
                    makeCachedRecord(
                        id: "s-slow-1",
                        projectID: slowWorkspace.id,
                        title: "Cached Slow Session",
                        status: SessionStatus.completed.rawValue,
                        recencyAt: capturedAt.addingTimeInterval(-30)
                    ),
                ],
                capturedAt: capturedAt
            )
        )

        let liveFastRunning = AgentSession(
            id: "s-fast-running",
            projectID: fastWorkspace.id,
            project: fastWorkspace.name,
            dir: fastWorkspace.path,
            title: "Live Active Session",
            status: SessionStatus.running.rawValue,
            source: "codex",
            runtimeProvider: "codex",
            resumeID: "s-fast-running",
            createdAt: capturedAt.addingTimeInterval(-300),
            updatedAt: now,
            recencyAt: now
        )
        let liveFastNew = AgentSession(
            id: "s-fast-new",
            projectID: fastWorkspace.id,
            project: fastWorkspace.name,
            dir: fastWorkspace.path,
            title: "New Live Session",
            status: SessionStatus.completed.rawValue,
            source: "codex",
            runtimeProvider: "codex",
            resumeID: "s-fast-new",
            createdAt: now.addingTimeInterval(-30),
            updatedAt: now,
            recencyAt: now
        )
        let liveSlow = AgentSession(
            id: "s-slow-1",
            projectID: slowWorkspace.id,
            project: slowWorkspace.name,
            dir: slowWorkspace.path,
            title: "Live Slow Session",
            status: SessionStatus.completed.rawValue,
            source: "codex",
            runtimeProvider: "codex",
            resumeID: "s-slow-1",
            createdAt: capturedAt.addingTimeInterval(-300),
            updatedAt: now,
            recencyAt: now
        )

        let slowGate = InitialLibrarySleepGate()
        let timeoutGate = InitialLibrarySleepGate()
        let client = MockSessionStoreClient(
            projects: [fastWorkspace.project, slowWorkspace.project],
            sessions: [],
            controlledGlobalSessionsByRuntimeHandler: { _, _, _ in SessionsPage(sessions: []) }
        )
        client.workspacePageHandler = { workspace, _ in
            if workspace.id == slowWorkspace.id {
                await slowGate.wait(0)
                return SessionsPage(sessions: [liveSlow])
            }
            return SessionsPage(sessions: [liveFastRunning, liveFastNew])
        }

        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            recentWorkspaceStore: recentStore,
            clientFactory: { client },
            sessionListNow: { now },
            sessionListSleep: { await timeoutGate.wait($0) },
            sessionIndexDiskCache: cache,
            sessionIndexDiskCacheDebounceNanoseconds: 0
        )

        XCTAssertTrue(store.isShowingCachedSessionIndex)
        XCTAssertFalse(store.isLoading)
        XCTAssertFalse(store.isEstablishingConnection)
        XCTAssertFalse(store.isRefreshingSessionLibraryIndex)
        XCTAssertEqual(store.sessionsByID["s-fast-running"]?.status, SessionStatus.idle.rawValue)

        let refreshTask = Task { await store.refreshSessionLibraryIndex() }
        await slowGate.waitUntilStarted()

        // Defect 1: first usable live page must flush immediately while slow workspace is still pending.
        XCTAssertEqual(store.sessionsByID["s-fast-running"]?.status, SessionStatus.running.rawValue)
        XCTAssertEqual(store.sessionsByID["s-fast-running"]?.title, "Live Active Session")
        XCTAssertNotNil(store.sessionsByID["s-fast-new"])
        XCTAssertEqual(store.cachedPreviewSessionIDs, ["s-slow-1"])
        XCTAssertTrue(store.settledInitialSessionLibraryProfileIDs.contains(profileID))

        // Defect 2: background library sync must keep the cache banner in syncing state even after
        // `isLoading` and warm-up have already cleared and `appStore.connectionStatus == .connected`.
        XCTAssertTrue(store.isRefreshingSessionLibraryIndex)
        XCTAssertTrue(store.isShowingCachedSessionIndex)
        let inFlightBanner = try XCTUnwrap(
            SessionIndexCacheBannerModel.resolve(appStore: appStore, sessionStore: store, now: now)
        )
        XCTAssertTrue(inFlightBanner.isSyncing)
        XCTAssertEqual(inFlightBanner.text, L10n.text("ui.session_cache_syncing"))

        await slowGate.release()
        await refreshTask.value
        await timeoutGate.release()

        XCTAssertFalse(store.isRefreshingSessionLibraryIndex)
        XCTAssertTrue(store.cachedPreviewSessionIDs.isEmpty)
        XCTAssertFalse(store.isShowingCachedSessionIndex)
        XCTAssertEqual(store.sessionsByID["s-slow-1"]?.title, "Live Slow Session")
        XCTAssertNil(SessionIndexCacheBannerModel.resolve(appStore: appStore, sessionStore: store, now: now))
    }

    func testPriorityWorkspaceFastFlushesCachedPreviewsEvenWhenAnotherWorkspaceHasLiveRows() async throws {
        let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let capturedAt = now.addingTimeInterval(-90)
        let otherWorkspace = AgentWorkspace(id: "ws-other", name: "Other", path: "/work/other", lastOpenedAt: now)
        let priorityWorkspace = AgentWorkspace(id: "ws-priority", name: "Priority", path: "/work/priority", lastOpenedAt: now.addingTimeInterval(-20))
        let slowWorkspace = AgentWorkspace(id: "ws-slow-tail", name: "SlowTail", path: "/work/slow-tail", lastOpenedAt: now.addingTimeInterval(-40))
        let (appStore, profileID) = try await makeConfiguredAppStore(profileID: "mac-priority-flush")

        let workspaceDefaults = makeIsolatedDefaults()
        let recentStore = RecentWorkspaceStore(defaults: workspaceDefaults)
        recentStore.save([otherWorkspace, priorityWorkspace, slowWorkspace], profileID: appStore.notificationRoutingProfileID)

        XCTAssertTrue(
            cache.save(
                profileID: profileID,
                records: [
                    makeCachedRecord(id: "s-other", projectID: otherWorkspace.id, title: "Other Cached", recencyAt: capturedAt),
                    makeCachedRecord(id: "s-priority", projectID: priorityWorkspace.id, title: "Priority Cached", recencyAt: capturedAt),
                    makeCachedRecord(id: "s-slow", projectID: slowWorkspace.id, title: "Slow Cached", recencyAt: capturedAt),
                ],
                capturedAt: capturedAt
            )
        )

        let liveOther = AgentSession(
            id: "s-other",
            projectID: otherWorkspace.id,
            project: otherWorkspace.name,
            dir: otherWorkspace.path,
            title: "Other Live",
            status: SessionStatus.completed.rawValue,
            source: "codex",
            runtimeProvider: "codex",
            resumeID: "s-other",
            createdAt: capturedAt.addingTimeInterval(-300),
            updatedAt: now,
            recencyAt: now
        )
        let livePriority = AgentSession(
            id: "s-priority",
            projectID: priorityWorkspace.id,
            project: priorityWorkspace.name,
            dir: priorityWorkspace.path,
            title: "Priority Live",
            status: SessionStatus.running.rawValue,
            source: "codex",
            runtimeProvider: "codex",
            resumeID: "s-priority",
            createdAt: capturedAt.addingTimeInterval(-300),
            updatedAt: now,
            recencyAt: now
        )
        let liveSlow = AgentSession(
            id: "s-slow",
            projectID: slowWorkspace.id,
            project: slowWorkspace.name,
            dir: slowWorkspace.path,
            title: "Slow Live",
            status: SessionStatus.completed.rawValue,
            source: "codex",
            runtimeProvider: "codex",
            resumeID: "s-slow",
            createdAt: capturedAt.addingTimeInterval(-300),
            updatedAt: now,
            recencyAt: now
        )

        let slowGate = InitialLibrarySleepGate()
        let timeoutGate = InitialLibrarySleepGate()
        let client = MockSessionStoreClient(
            projects: [otherWorkspace.project, priorityWorkspace.project, slowWorkspace.project],
            sessions: [],
            workspacePages: [otherWorkspace.id: SessionsPage(sessions: [liveOther])],
            controlledGlobalSessionsByRuntimeHandler: { _, _, _ in SessionsPage(sessions: []) }
        )
        client.workspacePageHandler = { workspace, _ in
            if workspace.id == priorityWorkspace.id {
                return SessionsPage(sessions: [livePriority])
            }
            if workspace.id == slowWorkspace.id {
                await slowGate.wait(0)
                return SessionsPage(sessions: [liveSlow])
            }
            return SessionsPage(sessions: [liveOther])
        }

        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            recentWorkspaceStore: recentStore,
            clientFactory: { client },
            sessionListNow: { now },
            sessionListSleep: { await timeoutGate.wait($0) },
            sessionIndexDiskCache: cache,
            sessionIndexDiskCacheDebounceNanoseconds: 0
        )

        // Pre-populate live data for `otherWorkspace` only; `priorityWorkspace` still only holds cached previews.
        await store.refreshSessions(forProjectID: otherWorkspace.id, showLoading: false)
        XCTAssertEqual(store.cachedPreviewSessionIDs, ["s-priority", "s-slow"])

        store.sessionLibraryPriorityScope = store.workspaceDirectoryScopeKey(for: priorityWorkspace, runtimeProvider: "codex")
        let refreshTask = Task { await store.refreshSessionLibraryIndex() }
        await slowGate.waitUntilStarted()

        // Priority workspace's cached previews must NOT block its first live page fast flush.
        XCTAssertEqual(store.sessionsByID["s-priority"]?.title, "Priority Live")
        XCTAssertEqual(store.sessionsByID["s-priority"]?.status, SessionStatus.running.rawValue)
        XCTAssertFalse(store.cachedPreviewSessionIDs.contains("s-priority"))
        XCTAssertEqual(store.cachedPreviewSessionIDs, ["s-slow"])

        await slowGate.release()
        await refreshTask.value
        await timeoutGate.release()
        XCTAssertTrue(store.cachedPreviewSessionIDs.isEmpty)
    }

    func testRefreshingSessionLibraryIndexResetsOnPartialFailureAndClearConnectionData() async throws {
        let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let capturedAt = now.addingTimeInterval(-300)
        let okWorkspace = AgentWorkspace(id: "ws-ok", name: "OkRepo", path: "/work/ok", lastOpenedAt: now)
        let failingWorkspace = AgentWorkspace(id: "ws-fail", name: "FailRepo", path: "/work/fail", lastOpenedAt: now.addingTimeInterval(-60))
        let (appStore, profileID) = try await makeConfiguredAppStore(profileID: "mac-partial-sync")
        appStore.connectionStatus = .connected("OK")

        let workspaceDefaults = makeIsolatedDefaults()
        let recentStore = RecentWorkspaceStore(defaults: workspaceDefaults)
        recentStore.save([okWorkspace, failingWorkspace], profileID: appStore.notificationRoutingProfileID)

        XCTAssertTrue(
            cache.save(
                profileID: profileID,
                records: [
                    makeCachedRecord(id: "s-ok", projectID: okWorkspace.id, title: "OK Cached", recencyAt: capturedAt),
                    makeCachedRecord(id: "s-fail", projectID: failingWorkspace.id, title: "Fail Cached", recencyAt: capturedAt),
                ],
                capturedAt: capturedAt
            )
        )

        let liveOK = AgentSession(
            id: "s-ok",
            projectID: okWorkspace.id,
            project: okWorkspace.name,
            dir: okWorkspace.path,
            title: "OK Live",
            status: SessionStatus.completed.rawValue,
            source: "codex",
            runtimeProvider: "codex",
            resumeID: "s-ok",
            createdAt: capturedAt.addingTimeInterval(-300),
            updatedAt: now,
            recencyAt: now
        )
        let timeoutGate = InitialLibrarySleepGate()
        let partialClient = MockSessionStoreClient(
            projects: [okWorkspace.project, failingWorkspace.project],
            sessions: [],
            workspacePages: [okWorkspace.id: SessionsPage(sessions: [liveOK])],
            workspaceSessionsError: [failingWorkspace.id: URLError(.timedOut)],
            controlledGlobalSessionsByRuntimeHandler: { _, _, _ in SessionsPage(sessions: []) }
        )

        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            recentWorkspaceStore: recentStore,
            clientFactory: { partialClient },
            sessionListNow: { now },
            sessionListSleep: { await timeoutGate.wait($0) },
            sessionIndexDiskCache: cache,
            sessionIndexDiskCacheDebounceNanoseconds: 0
        )

        await store.refreshSessionLibraryIndex()

        // After refresh job retires with remaining cached rows, banner transitions truthfully to timestamp.
        XCTAssertFalse(store.isRefreshingSessionLibraryIndex)
        XCTAssertEqual(store.cachedPreviewSessionIDs, ["s-fail"])
        XCTAssertTrue(store.isShowingCachedSessionIndex)
        let afterFailureBanner = try XCTUnwrap(
            SessionIndexCacheBannerModel.resolve(appStore: appStore, sessionStore: store, now: now)
        )
        XCTAssertFalse(afterFailureBanner.isSyncing)
        XCTAssertNotEqual(afterFailureBanner.text, L10n.text("ui.session_cache_syncing"))

        // Verify cancel/reset clears `isRefreshingSessionLibraryIndex` immediately.
        let hangGate = InitialLibrarySleepGate()
        let hangingClient = MockSessionStoreClient(
            projects: [okWorkspace.project],
            sessions: [],
            controlledGlobalSessionsByRuntimeHandler: { _, _, _ in SessionsPage(sessions: []) }
        )
        hangingClient.workspacePageHandler = { _, _ in
            await hangGate.wait(0)
            return SessionsPage(sessions: [])
        }
        let resetStore = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            recentWorkspaceStore: recentStore,
            clientFactory: { hangingClient },
            sessionListNow: { now },
            sessionListSleep: { await timeoutGate.wait($0) },
            sessionIndexDiskCache: cache,
            sessionIndexDiskCacheDebounceNanoseconds: 0
        )

        let hangingTask = Task { await resetStore.refreshSessionLibraryIndex() }
        await hangGate.waitUntilStarted()
        XCTAssertTrue(resetStore.isRefreshingSessionLibraryIndex)

        resetStore.clearConnectionData()
        XCTAssertFalse(resetStore.isRefreshingSessionLibraryIndex)

        await hangGate.release()
        await hangingTask.value
        await timeoutGate.release()
        XCTAssertFalse(resetStore.isRefreshingSessionLibraryIndex)
    }

    // MARK: - Helpers

    private func makeTempDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionIndexDiskCacheTests.\(UUID().uuidString)", isDirectory: true)
        temporaryDirectories.append(url)
        return url
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suiteName = "SessionIndexDiskCacheTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        return defaults
    }

    private func makeConfiguredAppStore(profileID: String) async throws -> (AppStore, String) {
        let appStore = makeIsolatedAppStore()
        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://127.0.0.1:8787",
            token: "test-token-\(profileID)",
            profileTarget: .newProfile(id: profileID, displayName: "Host \(profileID)"),
            installationID: "install-\(profileID)"
        ))
        return (appStore, profileID)
    }

    private func makeCachedRecord(
        id: String,
        projectID: String,
        title: String = "Session",
        preview: String? = "Preview",
        status: String = SessionStatus.completed.rawValue,
        recencyAt: Date
    ) -> CachedSessionIndexRecord {
        CachedSessionIndexRecord(
            id: id,
            projectID: projectID,
            project: "Project",
            dir: "/work/project",
            title: title,
            preview: preview,
            status: status,
            source: "codex",
            runtimeProvider: "codex",
            createdAt: recencyAt.addingTimeInterval(-300),
            updatedAt: recencyAt,
            recencyAt: recencyAt,
            branch: "main",
            parentSessionID: nil,
            sessionOrigin: nil,
            isPinned: false,
            wasActiveAtCapture: status == SessionStatus.running.rawValue
        )
    }
}
