import Foundation
import SwiftUI
import XCTest
@testable import MimiRemote

@MainActor
final class SessionIndexDiskCacheTests: XCTestCase, HostedAccessibilityQuerying {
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
        XCTAssertEqual(record.status, SessionStatus.idle.rawValue)
        XCTAssertTrue(record.wasActiveAtCapture)
        XCTAssertEqual(record.parentSessionID, "parent-root-1")
        XCTAssertEqual(record.sessionOrigin, "cli")
        XCTAssertTrue(record.isPinned)
        let workspace = AgentWorkspace(id: "ws-alpha", name: "Remembered", path: "/work/remembered")
        let replay = record.hydratedSession(in: workspace)
        XCTAssertEqual(replay.project, workspace.name)
        XCTAssertEqual(replay.dir, workspace.path)
        XCTAssertNil(replay.gitBranchName)
        XCTAssertNil(replay.preview)
        XCTAssertFalse(replay.title.isEmpty)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(rawJSON.utf8)) as? [String: Any])
        let rows = try XCTUnwrap(payload["sessions"] as? [[String: Any]])
        XCTAssertEqual(Set(try XCTUnwrap(rows.first).keys), [
            "id", "projectID", "status", "runtimeProvider", "createdAt", "updatedAt", "recencyAt",
            "parentSessionID", "sessionOrigin", "isPinned", "wasActiveAtCapture"
        ])
    }

    func testNoMessageFallbackAddressOrPathInDiskMetadata() throws {
        let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let firstLine = "这是普通用户消息的第一行"
        let prompt = firstLine + "\n请检查 http://gateway.example.invalid:8080 和 192.0.2.8"
        let rows = [firstLine, prompt, "直接来自输入框的普通提问"].enumerated().map { index, title in
            AgentSession(
                id: "safe-\(index)", projectID: "ws-demo", project: "gateway.example.invalid",
                dir: "ssh://[2001:db8::1]/private/source", title: title, status: "history",
                source: "gateway.example.invalid", runtimeProvider: "codex", resumeID: "opaque-\(index)",
                createdAt: now, updatedAt: now, preview: index == 2 ? nil : prompt,
                spawnedFromThreadID: "192.0.2.8", sessionOrigin: "gateway.example.invalid",
                context: SessionContextSnapshot(git: SessionContextGitInfo(branch: "private-branch"))
            )
        }
        XCTAssertTrue(cache.save(profileID: "host", sessions: rows, capturedAt: now))
        let data = try String(contentsOf: cache.snapshotFileURL(for: "host"), encoding: .utf8)
        for text in [firstLine, "普通提问", "gateway", "192.0.2.8", "2001:db8", "private", "opaque"] {
            XCTAssertFalse(data.contains(text))
        }
        let loaded = try XCTUnwrap(cache.load(profileID: "host", now: now))
        XCTAssertEqual(loaded.sessions.count, rows.count)
        XCTAssertTrue(loaded.sessions.allSatisfy { $0.parentSessionID == nil && $0.sessionOrigin == nil })
        for invalid in ["/private/source", "192.0.2.8", "[2001:db8::1]", "https://host.example.invalid"] {
            XCTAssertFalse(cache.save(profileID: invalid, sessions: rows, capturedAt: now))
            for (id, projectID, runtime) in [(invalid, "ws", "codex"), ("safe", invalid, "codex"), ("safe", "ws", invalid)] {
                let unsafe = makeSession(
                    id: id, projectID: projectID, title: "Example", status: "history", source: runtime
                )
                XCTAssertNil(CachedSessionIndexRecord(session: unsafe, isPinned: false))
            }
        }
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
                status: rawStatus,
                runtimeProvider: "codex",
                createdAt: now.addingTimeInterval(-600),
                updatedAt: now,
                recencyAt: now,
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
                    makeCachedRecord(id: "s1", projectID: workspace.id, status: "running", recencyAt: capturedAt),
                    makeCachedRecord(id: "s2-ghost", projectID: workspace.id, status: "completed", recencyAt: capturedAt.addingTimeInterval(-10))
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
        // 只有完整的权威目录能确认未命中预览是否真的已删除。
        await store.refreshSessionLibraryIndex(authoritative: true)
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
        store.clearCachedPreviewMarkers(for: Set(store.sessions.map(\.id)))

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
                records: [makeCachedRecord(id: "a-cached-1", projectID: workspaceA.id, status: "running", recencyAt: now)],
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

    func testWarmHostRoundTripPreservesOnlyValidDiskConfirmationsWhenAnotherWorkspaceTimesOut() async throws {
        for emptyFirstPage in [true, false] {
            let (app, profileID) = try await makeConfiguredAppStore(profileID: "warm-a")
            let capturedAt = Date(timeIntervalSince1970: 1_750_000_000)
            var now = capturedAt
            let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
            let x = AgentWorkspace(id: "ws-x", name: "X", path: "/work/x", lastOpenedAt: now)
            let y = AgentWorkspace(id: "ws-y", name: "Y", path: "/work/y", lastOpenedAt: now)
            let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
            recent.save([x, y], profileID: profileID)
            let rowX = makeSession(
                id: "x", projectID: x.id, title: "X", status: "history", source: "codex", updatedAt: now
            )
            let rowY = makeSession(
                id: "y", projectID: y.id, title: "Warm Y", status: "history", source: "codex", updatedAt: now
            )
            let client = MockSessionStoreClient(
                projects: [x.project, y.project], sessions: [],
                workspacePages: [x.id: SessionsPage(sessions: emptyFirstPage ? [] : [rowX])],
                workspaceSessionsError: [y.id: URLError(.timedOut)]
            )
            let store = SessionStore(
                appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
                recentWorkspaceStore: recent, clientFactory: { client },
                sessionListNow: { now }, sessionIndexDiskCache: cache, sessionIndexDiskCacheDebounceNanoseconds: 0
            )
            store.reloadRecentWorkspaces()
            store.recordWorkspaceDirectorySessionPage([rowX], in: x, runtimeProvider: "codex", replacing: true)
            store.recordWorkspaceDirectorySessionPage([rowY], in: y, runtimeProvider: "codex", replacing: true)
            store.mergeSessionPage([rowX, rowY])
            await store.sessionIndexDiskCachePersistTask?.value
            XCTAssertEqual(cache.load(profileID: profileID, now: now)?.sessions.count, 2)
            // 暖快照还可包含没有联机确认的行，该行不能获得切回时刻作为确认时间。
            store.mergeSessionPage([
                makeSession(id: "unconfirmed", projectID: y.id, title: "Local", status: "history", source: "codex")
            ], isLivePage: false)
            _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
                endpoint: "http://127.0.0.1:8788", token: "test-token-warm-b",
                profileTarget: .newProfile(id: "warm-b", displayName: "B"), installationID: "install-warm-b"
            ))
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while store.hostWarmSnapshotCache.snapshot(for: profileID) == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertNotNil(store.hostWarmSnapshotCache.snapshot(for: profileID))
            now = now.addingTimeInterval(300)
            _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
                endpoint: "http://127.0.0.1:8787", token: "test-token-warm-a",
                profileTarget: .existingProfile(id: profileID), installationID: "install-warm-a"
            ))
            XCTAssertEqual(store.sessionsByID[rowY.id]?.title, "Warm Y")
            XCTAssertTrue(store.cachedPreviewSessionIDs.isEmpty)
            XCTAssertEqual(store.sessionIndexConfirmedAtByID[rowY.id], capturedAt)
            XCTAssertNil(store.sessionIndexConfirmedAtByID["unconfirmed"])
            await store.refreshSessions(forProjectID: x.id, showLoading: false, consistency: .authoritative)
            let timeout = await store.sessionLibraryPage(workspace: y, consistency: .authoritative)
            XCTAssertNil(timeout.page)
            await store.sessionIndexDiskCachePersistTask?.value
            let saved = try XCTUnwrap(cache.load(profileID: profileID, now: now))
            XCTAssertEqual(saved.capturedAt, now)
            XCTAssertEqual(Set(saved.sessions.map(\.id)), emptyFirstPage ? ["y"] : ["x", "y"])
            XCTAssertEqual(saved.sessions.first { $0.id == "y" }?.lastConfirmedAt, capturedAt)
            XCTAssertEqual(saved.sessions.first { $0.id == "x" }?.lastConfirmedAt, emptyFirstPage ? nil : now)
            let expired = cache.load(profileID: profileID, now: capturedAt.addingTimeInterval(cache.configuration.ttl + 1))
            XCTAssertEqual(expired?.sessions.map(\.id) ?? [], emptyFirstPage ? [] : ["x"])
            XCTAssertNil(cache.load(profileID: "warm-b", now: now))
        }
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
        XCTAssertNil(store.sessionsByID["revoked-1"])
        XCTAssertNil(cache.load(profileID: profileID, now: now))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.snapshotFileURL(for: profileID).path))

        _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
            endpoint: "http://127.0.0.1:8788",
            token: "fixture-other",
            profileTarget: .newProfile(id: "other", displayName: "Other"),
            installationID: "other-install"
        ))
        _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
            endpoint: "http://127.0.0.1:8787",
            token: "fixture-renewed",
            profileTarget: .existingProfile(id: profileID),
            installationID: "install-\(profileID)"
        ))
        XCTAssertNil(store.sessionsByID["revoked-1"])
        XCTAssertNil(cache.load(profileID: profileID, now: now))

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
                        status: SessionStatus.running.rawValue,
                        recencyAt: capturedAt
                    ),
                    makeCachedRecord(
                        id: "s-slow-1",
                        projectID: slowWorkspace.id,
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
                    makeCachedRecord(id: "s-other", projectID: otherWorkspace.id, recencyAt: capturedAt),
                    makeCachedRecord(id: "s-priority", projectID: priorityWorkspace.id, recencyAt: capturedAt),
                    makeCachedRecord(id: "s-slow", projectID: slowWorkspace.id, recencyAt: capturedAt),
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
                    makeCachedRecord(id: "s-ok", projectID: okWorkspace.id, recencyAt: capturedAt),
                    makeCachedRecord(id: "s-fail", projectID: failingWorkspace.id, recencyAt: capturedAt),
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

        await store.sessionIndexDiskCachePersistTask?.value
        let saved = try XCTUnwrap(cache.load(profileID: profileID, now: now))
        XCTAssertEqual(saved.sessions.first { $0.id == "s-fail" }?.lastConfirmedAt, capturedAt)
        XCTAssertEqual(saved.sessions.first { $0.id == "s-ok" }?.lastConfirmedAt, now)
        let afterStaleExpiry = capturedAt.addingTimeInterval(cache.configuration.ttl + 1)
        XCTAssertEqual(cache.load(profileID: profileID, now: afterStaleExpiry)?.sessions.map(\.id), ["s-ok"])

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

    func testLivePagesReplaceCachedRecencyAndDropGhostsWithoutObservingFalseCompletion() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let corrected = now.addingTimeInterval(-120)
        let workspace = AgentWorkspace(id: "ws", name: "Demo", path: "/work/demo", lastOpenedAt: now)
        for useLibraryMerge in [true, false] {
            let (app, profileID) = try await makeConfiguredAppStore(profileID: "recency")
            let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
            let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
            recent.save([workspace], profileID: profileID)
            let readStates = SessionHistoryReadStateStore(defaults: makeIsolatedDefaults())
            var running = SessionHistoryReadState()
            running.observedRunning = true
            running.pendingTurnID = "in-progress"
            readStates.save(["kept": running], profileID: profileID)
            XCTAssertTrue(cache.save(profileID: profileID, records: [
                makeCachedRecord(id: "kept", projectID: workspace.id, status: "running", recencyAt: now),
                makeCachedRecord(id: "deleted", projectID: workspace.id, recencyAt: now)
            ], capturedAt: now))
            let store = SessionStore(
                appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
                recentWorkspaceStore: recent, sessionHistoryReadStateStore: readStates,
                clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
                sessionListNow: { now }, sessionIndexDiskCache: cache, sessionIndexDiskCacheDebounceNanoseconds: 0
            )
            let live = makeSession(
                id: "kept", projectID: workspace.id, title: "In progress", status: "running",
                source: "codex", runtimeProvider: "codex", activeTurnID: "in-progress",
                updatedAt: now, recencyAt: corrected
            )
            let page = SessionsPage(sessions: [live])
            XCTAssertTrue(store.isShowingCachedSessionIndex)
            if useLibraryMerge {
                store.mergeSessionLibraryPages(
                    [(workspace, page, nil, nil)], generation: app.connectionGeneration, consistency: .authoritative
                )
            } else {
                XCTAssertTrue(store.applyWorkspaceSessionFirstPage(
                    workspace: workspace, page: page, consistency: .authoritative
                ))
            }
            XCTAssertTrue(store.settledInitialSessionLibraryProfileIDs.contains(profileID))
            XCTAssertTrue(store.cachedPreviewSessionIDs.isEmpty)
            XCTAssertNil(store.sessionsByID["deleted"])
            XCTAssertEqual(store.sessionsByID[live.id]?.recencyAt, corrected)
            XCTAssertTrue(store.sessionsByID[live.id]?.isRunning == true)
            XCTAssertNil(store.historyReadStateBySessionID[live.id]?.latestCompletion)
            XCTAssertFalse(store.unreadHistorySessionIDs.contains(live.id))
            await store.sessionIndexDiskCachePersistTask?.value
            XCTAssertEqual(cache.load(profileID: profileID, now: now)?.sessions.first?.recencyAt, corrected)
        }
    }

    func testSparseFirstPagesAndContinuationTimeoutKeepOfflineRowsUntilTrustedEnd() async throws {
        enum Path: CaseIterable { case workspace, library, batch }
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let capturedAt = now.addingTimeInterval(-600)
        let workspace = AgentWorkspace(id: "ws", name: "Demo", path: "/work/demo", lastOpenedAt: now)
        for path in Path.allCases {
            let (app, profileID) = try await makeConfiguredAppStore(profileID: "paged")
            let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
            let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
            recent.save([workspace], profileID: profileID)
            XCTAssertTrue(cache.save(profileID: profileID, records: [
                makeCachedRecord(id: "hit", projectID: workspace.id, recencyAt: capturedAt),
                makeCachedRecord(id: "unseen", projectID: workspace.id, recencyAt: capturedAt)
            ], capturedAt: capturedAt))
            let client = MockSessionStoreClient(
                projects: [workspace.project], sessions: [], workspaceSessionsError: [workspace.id: URLError(.timedOut)]
            )
            let store = SessionStore(
                appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
                recentWorkspaceStore: recent, clientFactory: { client },
                sessionListNow: { now }, sessionIndexDiskCache: cache, sessionIndexDiskCacheDebounceNanoseconds: 0
            )
            func commit(_ page: SessionsPage, _ consistency: SessionListConsistency, cursor: String? = nil) {
                switch path {
                case .workspace:
                    XCTAssertTrue(store.applyWorkspaceSessionFirstPage(
                        workspace: workspace, page: page, consistency: consistency, requestedCursor: cursor,
                        restartsFromFirst: cursor == nil
                    ))
                case .library:
                    store.mergeSessionLibraryPages(
                        [(workspace, page, cursor, nil)], generation: app.connectionGeneration,
                        consistency: consistency, restartsFromFirst: cursor == nil
                    )
                case .batch:
                    let entry = SessionLibraryDirectoryBatchEntry(
                        workspace: workspace, runtimeProvider: "codex", page: page,
                        requestedCursor: cursor, requestLineage: nil
                    )
                    store.commitSessionLibraryDirectoryBatch(
                        [entry], hostScope: app.activeHostScope, generation: app.connectionGeneration,
                        consistency: consistency, restartsFromFirst: cursor == nil, settlement: nil
                    )
                }
            }
            commit(SessionsPage(sessions: []), .fastIndexed)
            XCTAssertEqual(store.cachedPreviewSessionIDs, ["hit", "unseen"])
            for meta in [SessionListMeta(complete: false), SessionListMeta(rawPageDisposition: "same_page_retry")] {
                commit(SessionsPage(sessions: [], listMeta: meta), .authoritative)
                XCTAssertEqual(store.cachedPreviewSessionIDs, ["hit", "unseen"])
            }
            commit(SessionsPage(sessions: [], nextCursor: "first", hasMore: true), .authoritative)
            XCTAssertEqual(store.cachedPreviewSessionIDs, ["hit", "unseen"])
            let hit = makeSession(
                id: "hit", projectID: workspace.id, title: "Live", status: "history", source: "codex", updatedAt: now
            )
            commit(SessionsPage(sessions: [hit], nextCursor: "second", hasMore: true), .authoritative, cursor: "first")
            XCTAssertEqual(store.cachedPreviewSessionIDs, ["unseen"])
            XCTAssertEqual(store.sessionsByID[hit.id]?.title, "Live")
            let failure = await store.sessionLibraryPage(workspace: workspace, consistency: .authoritative)
            XCTAssertNil(failure.page)
            XCTAssertEqual(client.requestedWorkspaceCursors.last ?? nil, "second")
            await store.sessionIndexDiskCachePersistTask?.value
            XCTAssertTrue(store.isShowingCachedSessionIndex)
            XCTAssertEqual(store.cachedSessionIndexCapturedAt, capturedAt)
            let disk = try XCTUnwrap(cache.load(profileID: profileID, now: now))
            XCTAssertEqual(disk.sessions.first { $0.id == "hit" }?.lastConfirmedAt, now)
            XCTAssertEqual(disk.sessions.first { $0.id == "unseen" }?.lastConfirmedAt, capturedAt)
            let offline = SessionStore(
                appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
                recentWorkspaceStore: recent, clientFactory: { client }, sessionListNow: { now },
                sessionIndexDiskCache: cache
            )
            XCTAssertEqual(offline.cachedPreviewSessionIDs, ["hit", "unseen"])
            commit(SessionsPage(sessions: [hit]), .authoritative, cursor: "second")
            XCTAssertFalse(store.isShowingCachedSessionIndex)
            XCTAssertEqual(store.sessions.map(\.id), ["hit"])
            await store.sessionIndexDiskCachePersistTask?.value
            XCTAssertEqual(cache.load(profileID: profileID, now: now)?.sessions.map(\.id), ["hit"])
        }
    }

    func testIndependentRuntimePagerRetainsOfflinePreviewUntilMatchingEndAndLivePushReplacesPlaceholder() async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "runtime")
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let workspace = AgentWorkspace(id: "ws", name: "Demo", path: "/work/demo", lastOpenedAt: now)
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([workspace], profileID: profileID)
        let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let rows = ["codex", "claude"].map { provider in
            AgentSession(
                id: "row-\(provider)", projectID: workspace.id, project: workspace.name, dir: workspace.path,
                title: "Live \(provider)", status: "history", source: provider, runtimeProvider: provider,
                resumeID: nil, createdAt: now, updatedAt: now, preview: "First line"
            )
        }
        XCTAssertTrue(cache.save(profileID: profileID, sessions: rows, capturedAt: now))
        let client = MockSessionStoreClient(projects: [workspace.project], sessions: [])
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { client }, sessionListNow: { now },
            sessionIndexDiskCache: cache, sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        func scoped() -> [AgentSession] {
            store.directoryScopedSessions(workspaceID: workspace.id, runtimeProvider: "claude")
        }
        func page(_ cursor: String?) async throws -> SessionsPage {
            try await store.workspaceRuntimeSessionsPage(
                projectID: workspace.id, runtimeProvider: "claude", cursor: cursor,
                limit: SessionStore.initialSessionPageLimit, fillsPresentationWindow: false
            )
        }
        let previousIDs = Set(scoped().map(\.id))
        XCTAssertEqual(previousIDs, ["row-claude"])
        client.workspacePageHandler = { _, _ in SessionsPage(sessions: [], nextCursor: "next", hasMore: true) }
        var state = WorkspaceRuntimeSessionPageState()
        let first = try await page(nil)
        state.replace(
            with: first, canonicalSessionIDsBeforeLoad: previousIDs,
            retainingCachedPreviewIDs: store.cachedPreviewSessionIDs
        )
        client.workspacePageHandler = { _, _ in throw URLError(.timedOut) }
        do {
            _ = try await page(first.nextCursor)
            XCTFail("续页应超时")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
        XCTAssertEqual(state.reconciledSessions(with: scoped()).map(\.id), ["row-claude"])
        client.workspacePageHandler = { _, _ in SessionsPage(sessions: []) }
        _ = try await page("unrelated")
        XCTAssertEqual(store.cachedPreviewSessionIDs, ["row-codex", "row-claude"])
        let last = try await page(first.nextCursor)
        state.append(last)
        XCTAssertTrue(state.reconciledSessions(with: scoped()).isEmpty)
        XCTAssertEqual(store.cachedPreviewSessionIDs, ["row-codex"])
        XCTAssertNotEqual(store.sessionsByID[rows[0].id]?.title, rows[0].title)
        store.applyLiveSessionIndexUpdate(rows[0])
        XCTAssertFalse(store.isShowingCachedSessionIndex)
        XCTAssertEqual(store.sessionsByID[rows[0].id]?.title, rows[0].title)
        XCTAssertEqual(store.sessionsByID[rows[0].id]?.preview, rows[0].preview)
        await store.sessionIndexDiskCachePersistTask?.value
        XCTAssertEqual(cache.load(profileID: profileID, now: now)?.sessions.map(\.id), ["row-codex"])
        let encoded = try String(contentsOf: cache.snapshotFileURL(for: profileID), encoding: .utf8)
        XCTAssertFalse(encoded.contains("First line"))
        XCTAssertFalse(encoded.contains("Live codex"))
    }

    func testSubscribedFirstPreviewOpensAfterWarmHostRoundTrip() async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "warm-a")
        let ws = AgentWorkspace(id: "ws", name: "Demo", path: "/tmp/ws")
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([ws], profileID: profileID)
        let disk = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let row = makeSession(
            id: "s-claude", projectID: ws.id, title: "Live", status: "history",
            source: "claude", runtimeProvider: "claude"
        )
        XCTAssertTrue(disk.save(profileID: profileID, sessions: [row]))
        let client = MockSessionStoreClient(
            projects: [ws.project], sessions: [], workspaceSessionsError: [ws.id: URLError(.timedOut)]
        )
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { client },
            sessionIndexDiskCache: disk, sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        let oldPreview = try XCTUnwrap(store.sessionsByID[row.id])
        XCTAssertTrue(store.isCachedPreviewSession(row.id))
        store.selectedSessionID = row.id
        store.connectedSessionID = row.id
        let lease = HostSessionLease(hostScope: app.activeHostScope, sessionID: row.id)
        await store.applyRuntimeEvent(.session(row), lease: lease, sendsNotification: false)
        await store.sessionIndexDiskCachePersistTask?.value
        XCTAssertFalse(store.isCachedPreviewSession(row.id))
        XCTAssertEqual(store.sessionsByID[row.id]?.title, row.title)
        store.selectedSessionID = nil

        _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
            endpoint: "http://localhost:8788", token: UUID().uuidString,
            profileTarget: .newProfile(id: "warm-b", displayName: "B"), installationID: "install-warm-b"
        ))
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while store.hostWarmSnapshotCache.snapshot(for: profileID) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(store.hostWarmSnapshotCache.snapshot(for: profileID))
        _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
            endpoint: "http://localhost:8787", token: UUID().uuidString,
            profileTarget: .existingProfile(id: profileID), installationID: "install-warm-a"
        ))
        let current = try XCTUnwrap(store.sessionsByID[row.id])
        XCTAssertEqual(current.title, row.title)
        XCTAssertFalse(store.isCachedPreviewSession(row.id))
        XCTAssertNil(store.sessionForExplicitSelection(oldPreview), "切机前的延迟点击仍须拒绝")
        XCTAssertEqual(store.sessionForExplicitSelection(current)?.id, row.id, "切回后新点击必须能打开已确认的行")
    }

    func testSubscribedSnapshotConfirmsPreviewWithoutSharedReceiptSupport() async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "subscribed")
        let workspace = AgentWorkspace(id: "ws", name: "Demo", path: "/tmp/ws")
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([workspace], profileID: profileID)
        let disk = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let rows = ["claude", "agy", "codex"].map { provider in
            makeSession(
                id: "s-\(provider)", projectID: workspace.id, title: "Live", status: "running",
                source: provider, runtimeProvider: provider, activeTurnID: "active"
            )
        }
        XCTAssertTrue(disk.save(profileID: profileID, sessions: rows))
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
            sessionIndexDiskCache: disk, sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        for row in rows {
            store.selectedSessionID = row.id
            store.connectedSessionID = row.id
            let lease = HostSessionLease(hostScope: app.activeHostScope, sessionID: row.id)
            await store.applyRuntimeEvent(.session(row), lease: lease, sendsNotification: false, isCurrentTransport: { false })
            XCTAssertTrue(store.isCachedPreviewSession(row.id))
            await store.applyRuntimeEvent(.session(row), lease: lease, sendsNotification: false)
            XCTAssertFalse(store.isCachedPreviewSession(row.id))
            XCTAssertEqual(store.sessionsByID[row.id]?.title, row.title)
            XCTAssertEqual(store.historyReadStateBySessionID[row.id]?.observedRunning, true)
        }
        await store.sessionIndexDiskCachePersistTask?.value
    }

    func testLiveCodexRowBeforeListEnablesDesktopProbeAndReceiptForCachedPreview() async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "live-codex")
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let workspace = AgentWorkspace(id: "ws", name: "Demo", path: "/tmp/ws", lastOpenedAt: now)
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([workspace], profileID: profileID)
        let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let cached = makeCachedRecord(id: "held", projectID: workspace.id, status: "history", recencyAt: now)
        XCTAssertTrue(cache.save(profileID: profileID, records: [cached], capturedAt: now))
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent,
            sessionHistoryReadStateStore: SessionHistoryReadStateStore(defaults: makeIsolatedDefaults()),
            clientFactory: { MockSessionStoreClient(projects: [workspace.project], sessions: []) },
            sessionListNow: { now }, sessionIndexDiskCache: cache, sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        XCTAssertTrue(store.isCachedPreviewSession(cached.id))
        XCTAssertNil(store.sessionsByID[cached.id]?.codexStateConnection)
        store.desktopStatusRows.show(cached.id)

        // 横向翻页可暂缓列表提交，运行时刷新额度时已能通过 .session 推送同一行。
        let connection = UUID()
        var live = makeSession(
            id: cached.id, projectID: workspace.id, title: "Live", status: "history",
            source: "codex", runtimeProvider: "codex", resumeID: cached.id, updatedAt: now
        )
        live.codexStateConnection = connection
        live.writerHeldElsewhere = true
        live.desktopTurn = .unknown
        app.sessionIndexObserver?(live)
        XCTAssertFalse(store.isCachedPreviewSession(cached.id))
        let row = try XCTUnwrap(store.sessionsByID[cached.id])
        XCTAssertTrue(row.isWriterHeldElsewhere)
        XCTAssertEqual(row.codexStateConnection, connection)
        XCTAssertEqual(row.desktopTurn, .unknown)
        XCTAssertEqual(store.desktopProbes(now: now, activeConnection: connection).map(\.id), [cached.id])

        let receipt = try XCTUnwrap(CodexReadReceipt(.object([
            "revision": .string("v2"), "firstUnread": .object(["type": .string("threadStart")])
        ]), connectionID: connection, observed: 2))
        app.codexReceiptObserver?(cached.id, receipt)
        XCTAssertEqual(store.sessionsByID[cached.id]?.codexReceipt, receipt)
        XCTAssertTrue(store.unreadHistorySessionIDs.contains(cached.id))
        await store.sessionIndexDiskCachePersistTask?.value
    }

    func testDiskPayloadExcludesLocalEchoOptimisticThreadsAndSensitiveFreeText() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "projection")
        let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let workspace = AgentWorkspace(id: "ws", name: "Demo", path: "/work/demo", lastOpenedAt: now)
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([workspace], profileID: profileID)
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
            sessionListNow: { now }, sessionIndexDiskCache: cache, sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        store.reloadRecentWorkspaces()
        let live = makeSession(
            id: "live", projectID: workspace.id, title: "Review\npassword=fixture-title", status: "history",
            source: "codex", preview: "Summary\nCookie: fixture-preview", updatedAt: now
        )
        let noPreview = makeSession(
            id: "empty", projectID: workspace.id, title: "Empty", status: "history", source: "codex", updatedAt: now
        )
        let placeholder = store.makeOptimisticSession(
            id: "local:ws:placeholder", projectID: workspace.id, prompt: "unsent-placeholder", runtimeProvider: "codex"
        )
        XCTAssertNil(CachedSessionIndexRecord(session: placeholder, isPinned: false))
        store.recordWorkspaceDirectorySessionPage([live, noPreview], in: workspace, runtimeProvider: "codex", replacing: true)
        store.mergeSessionPage([live, noPreview])
        store.upsert(placeholder)
        for id in [live.id, noPreview.id] {
            store.setSessionListProjection(
                sessionID: id, preview: "unsent-user-input", source: .localUser, clientMessageID: nil
            )
            store.setSessionListProjection(
                sessionID: id, preview: "unsent-assistant-output", source: .localAssistant, clientMessageID: nil
            )
        }
        await store.sessionIndexDiskCachePersistTask?.value
        let snapshot = try XCTUnwrap(cache.load(profileID: profileID, now: now))
        XCTAssertEqual(Set(snapshot.sessions.map(\.id)), [live.id, noPreview.id])
        let encoded = try String(contentsOf: cache.snapshotFileURL(for: profileID), encoding: .utf8)
        for fragment in ["unsent-", "fixture-title", "fixture-preview", "local:ws:", "Review", "Summary", "Empty"] {
            XCTAssertFalse(encoded.contains(fragment))
        }
    }

    func testArchiveFailureDuringWritePreservesCachedIdentityAndCommittedPin() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "archive")
        let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let workspace = AgentWorkspace(id: "ws", name: "Demo", path: "/work/demo", lastOpenedAt: now)
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([workspace], profileID: profileID)
        let cached = makeCachedRecord(id: "preview", projectID: workspace.id, recencyAt: now)
        XCTAssertTrue(cache.save(profileID: profileID, records: [cached], capturedAt: now))
        let live = makeSession(id: "confirmed", projectID: workspace.id, title: "Confirmed", status: "history", source: "codex")
        let started = expectation(description: "已确认可写的会话发起远端归档")
        let gate = InitialLibrarySleepGate()
        let client = MockSessionStoreClient(projects: [], sessions: [], sessionArchiveHandler: { id, archived in
            guard id == live.id, archived else {
                XCTFail("只读预览不能向网关提交归档")
                throw URLError(.badURL)
            }
            started.fulfill()
            await gate.wait(0)
            throw URLError(.timedOut)
        })
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, sessionListPreferenceStore: SessionListPreferenceStore(defaults: makeIsolatedDefaults()),
            clientFactory: { client }, sessionListNow: { now }, sessionIndexDiskCache: cache,
            sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        let preview = try XCTUnwrap(store.sessionsByID[cached.id])
        store.toggleSessionPinned(preview)
        let blocked = await store.setSessionArchivedRemote(preview, archived: true)
        XCTAssertFalse(blocked)
        store.recordWorkspaceDirectorySessionPage([live], in: workspace, runtimeProvider: "codex", replacing: true)
        store.mergeSessionPage([live])
        store.toggleSessionPinned(live)
        let archive = Task { await store.setSessionArchivedRemote(live, archived: true) }
        await fulfillment(of: [started], timeout: 4)
        store.mergeSessionPage([
            makeSession(id: "other", projectID: workspace.id, title: "Live", status: "history", source: "codex")
        ])
        await store.sessionIndexDiskCachePersistTask?.value
        XCTAssertEqual(cache.load(profileID: profileID, now: now)?.sessions.first { $0.id == cached.id }?.isPinned, true)
        XCTAssertEqual(cache.load(profileID: profileID, now: now)?.sessions.first { $0.id == live.id }?.isPinned, true)
        await gate.release()
        let result = await archive.value
        XCTAssertFalse(result)
        XCTAssertTrue(store.isShowingCachedSessionIndex)
        XCTAssertTrue(store.isCachedPreviewSession(cached.id))
        XCTAssertTrue(store.isSessionPinned(cached.id))
        XCTAssertFalse(store.isSessionArchived(cached.id))
        XCTAssertTrue(store.isSessionPinned(live.id))
        XCTAssertFalse(store.isSessionArchived(live.id))
    }

    func testPartialRemovalPreservesNewestQueuedSnapshotAndRemoveAllInvalidatesWrites() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let old = makeCachedRecord(id: "keep", projectID: "kept", recencyAt: now.addingTimeInterval(-60))
        let latest = makeCachedRecord(id: old.id, projectID: old.projectID, recencyAt: now)
        let forgotten = makeCachedRecord(id: "remove", projectID: "gone", recencyAt: now)
        XCTAssertTrue(cache.save(profileID: "host", records: [old, forgotten], capturedAt: now))
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        cache.enqueueBackgroundSave(profileID: "barrier", records: []) {
            if gate.wait(timeout: .now() + 10) == .timedOut { XCTFail("未释放写盘队列") }
        }
        let completed = expectation(description: "旧主机在途请求已退出")
        cache.enqueueBackgroundSave(profileID: "host", records: [latest, forgotten], capturedAt: now) {
            completed.fulfill()
        }
        XCTAssertEqual(cache.load(profileID: "host", now: now)?.sessions.first { $0.id == old.id }, latest)
        cache.removeWorkspace(projectID: forgotten.projectID, profileID: "host", now: now)
        XCTAssertEqual(cache.load(profileID: "host", now: now)?.sessions, [latest])
        let cleared = expectation(description: "重置后在途请求已退出")
        cache.enqueueBackgroundSave(profileID: "other", records: [old], capturedAt: now) {
            cleared.fulfill()
        }
        cache.removeAll()
        gate.signal()
        await fulfillment(of: [completed, cleared], timeout: 3)
        XCTAssertNil(cache.load(profileID: "host", now: now))
        XCTAssertNil(cache.load(profileID: "other", now: now))
    }

    func testSwitchAndBindUnboundTargetDoesNotRestoreItsOldIndex() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let app = makeIsolatedAppStore()
        let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        for id in ["target", "source"] {
            _ = try await app.commitConnectionSettings(PreparedConnectionSettings(
                endpoint: id == "target" ? "http://127.0.0.1:8787" : "http://127.0.0.1:8788",
                token: "fixture-\(id)", profileTarget: .newProfile(id: id, displayName: id),
                installationID: id == "target" ? nil : "current"
            ))
        }
        let workspace = AgentWorkspace(id: "ws", name: "Demo", path: "/work/demo", lastOpenedAt: now)
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([workspace], profileID: "target")
        let row = makeCachedRecord(id: "old", projectID: workspace.id, recencyAt: now)
        XCTAssertTrue(cache.save(profileID: "target", records: [row], capturedAt: now))
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
            sessionListNow: { now }, sessionIndexDiskCache: cache
        )
        _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
            endpoint: "http://127.0.0.1:8787", token: "fixture-new",
            profileTarget: .existingProfile(id: "target"), installationID: "new-install"
        ))
        XCTAssertTrue(store.sessions.isEmpty)
        XCTAssertFalse(store.isShowingCachedSessionIndex)
        XCTAssertNil(cache.load(profileID: "target", now: now))
    }

    func testSignOutCancelsDebouncedWriteAndIgnoresLateResume() async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "sign-out")
        let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let workspace = AgentWorkspace(id: "ws", name: "Demo", path: "/work/demo", lastOpenedAt: now)
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([workspace], profileID: profileID)
        let record = makeCachedRecord(id: "before-sign-out", projectID: workspace.id, recencyAt: now)
        XCTAssertTrue(cache.save(profileID: profileID, records: [record], capturedAt: now))
        let gate = InitialLibrarySleepGate()
        let started = expectation(description: "已登记防抖写入")
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
            sessionListNow: { now }, sessionIndexDiskCache: cache,
            sessionIndexDiskCacheSleep: { delay in
                started.fulfill()
                await gate.wait(delay)
            }
        )
        // 实时推送与降级后的预览完全同值，仍应建立联机水位并调度写盘。
        XCTAssertNil(store.historyReadStateBySessionID[record.id]?.latestCompletion)
        store.applyLiveSessionIndexUpdate(try XCTUnwrap(store.sessionsByID[record.id]))
        XCTAssertNotNil(store.historyReadStateBySessionID[record.id]?.latestCompletion)
        XCTAssertFalse(store.isShowingCachedSessionIndex)
        let task = try XCTUnwrap(store.sessionIndexDiskCachePersistTask)
        await fulfillment(of: [started], timeout: 3)
        do {
            try await store.clearCurrentConnectionProfile()
        } catch {
            await gate.release()
            throw error
        }
        XCTAssertTrue(task.isCancelled)
        XCTAssertNil(store.sessionIndexDiskCachePersistTask)
        await gate.release()
        await task.value
        XCTAssertTrue(store.sessions.isEmpty)
        XCTAssertTrue(store.cachedPreviewSessionIDs.isEmpty)
        XCTAssertNil(cache.load(profileID: profileID, now: now))
    }

    func testEphemeralProfileNeverHydratesOrWritesSessionIndex() async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "temporary")
        app.ephemeralLocalProfileID = profileID
        let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let workspace = AgentWorkspace(id: "ws", name: "Demo", path: "/work/demo", lastOpenedAt: now)
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([workspace], profileID: profileID)
        let record = makeCachedRecord(id: "old", projectID: workspace.id, recencyAt: now)
        XCTAssertTrue(cache.save(profileID: profileID, records: [record], capturedAt: now))
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
            sessionListNow: { now }, sessionIndexDiskCache: cache, sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        XCTAssertTrue(store.sessions.isEmpty)
        cache.remove(profileID: profileID)
        store.reloadRecentWorkspaces()
        store.mergeSessionPage([record.hydratedSession(in: workspace)])
        XCTAssertNil(store.sessionIndexDiskCachePersistTask)
        await store.persistSessionIndexSnapshotNow()
        XCTAssertNil(cache.load(profileID: profileID, now: now))
    }

    func testOnlyIndistinguishableCachedRowsReceiveStableNumbersWithinVisibleList() throws {
        let minute = Date(timeIntervalSince1970: 1_750_000_020)
        let workspace = AgentWorkspace(id: "project", name: "Demo", path: "/work/project")
        let secondWorkspace = AgentWorkspace(id: "other", name: "Demo", path: "/work/other")
        func row(_ id: String, in project: AgentWorkspace, runtime: String = "codex", offset: TimeInterval = 0) throws -> AgentSession {
            let source = makeSession(
                id: id, projectID: project.id, title: "Private", status: "history",
                source: runtime, runtimeProvider: runtime, updatedAt: minute.addingTimeInterval(offset)
            )
            let record = try XCTUnwrap(CachedSessionIndexRecord(session: source, isPinned: false))
            return record.hydratedSession(in: project)
        }
        let first = try row("private-a", in: workspace, offset: 20)
        let second = try row("private-b", in: workspace)
        let live = try row("private-online", in: workspace)
        let other = try row("private-workspace", in: secondWorkspace)
        let claude = try row("private-assistant", in: workspace, runtime: "claude")
        let later = try row("private-later", in: workspace, offset: 120)
        var named = try row("private-named", in: workspace)
        named.title = "Readable"
        var alsoNamed = try row("private-also-named", in: workspace)
        alsoNamed.title = named.title
        let rows = [second, other, first, live, claude, named, alsoNamed, later]
        let previewIDs = Set(rows.map(\.id)).subtracting([live.id])
        func overrides(_ visible: [AgentSession]) -> [SessionID: String] {
            SessionListPresentation.cachedPreviewTitles(in: visible, previewIDs: previewIDs)
        }
        let titles = overrides(rows)
        XCTAssertEqual(Set(titles.keys), [first.id, second.id])
        XCTAssertEqual(overrides(Array(rows.reversed())), titles)
        XCTAssertEqual(overrides([first, second, first]), titles)
        XCTAssertTrue(overrides([first, first, other, live, claude, later]).isEmpty)
        XCTAssertTrue(try XCTUnwrap(titles[first.id]).hasPrefix(L10n.text("ui.session") + " 1 "))
        XCTAssertTrue(try XCTUnwrap(titles[second.id]).hasPrefix(L10n.text("ui.session") + " 2 "))
        XCTAssertTrue(titles.values.allSatisfy { !$0.contains("private-") })
        for wide in [false, true] {
            let projected = SessionListPresentation.sessionLibraryTitles(
                visibleSessions: rows, workspaces: [workspace, secondWorkspace],
                selectedWorkspaceID: "all", usesWideIPadRow: wide, cachedPreviewSessionIDs: previewIDs
            )
            XCTAssertEqual(projected.titles[first.id], titles[first.id])
            XCTAssertEqual(projected.titles[second.id], titles[second.id])
            XCTAssertEqual(projected.titles[live.id], wide ? nil : SessionListPresentation.titleDisplayText(for: live))
            XCTAssertEqual(projected.titles[named.id], wide ? nil : named.title)
        }
    }

    func testDelayedPreviewSelectionCannotReplaceLiveRowOrReadUnseenReply() async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "tap")
        let workspace = AgentWorkspace(id: "ws", name: "Demo", path: "/tmp/ws")
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([workspace], profileID: profileID)
        let disk = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        var live = makeSession(
            id: "reply", projectID: workspace.id, title: "Live", status: "history", source: "codex", runtimeProvider: "codex"
        )
        XCTAssertTrue(disk.save(profileID: profileID, sessions: [live]))
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
            webSocketFactory: { MockWebSocketClient() }, sessionIndexDiskCache: disk
        )
        defer { store.cancelPendingSessionIndexDiskCachePersist() }
        let preview = try XCTUnwrap(store.directoryScopedSessions(workspaceID: workspace.id, runtimeProvider: "codex").first)
        var prior = SessionHistoryReadState()
        prior.latestCompletion = SessionCompletionVersion(session: live)
        store.historyReadStateBySessionID[live.id] = prior
        live.codexStateConnection = UUID()
        // 磁盘恢复使用规范路径，实时页可保留 Mac 系统目录的原始别名。
        XCTAssertNotEqual(preview.dir, live.dir)
        XCTAssertTrue(store.matchesSessionIndexDirectory(live.dir, preview.dir))
        XCTAssertFalse(store.matchesSessionIndexDirectory(live.dir + "/linked/..", preview.dir))
        store.applyLiveSessionIndexUpdate(live)
        XCTAssertTrue(store.unreadHistorySessionIDs.contains(live.id))
        let opened = await store.selectSession(preview)
        XCTAssertTrue(opened)
        XCTAssertEqual(store.sessionsByID[live.id]?.title, live.title)
        XCTAssertNil(store.historyReadStateBySessionID[live.id]?.readCompletion)
        store.sessions = []
        let reopened = await store.selectSession(preview)
        XCTAssertFalse(reopened)
        XCTAssertNil(store.sessionsByID[live.id])
    }

    func testPreviewNumbersRetireInLibraryAndWorkspaceEvenWhenOnlyConfirmationChanges() async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "numbering")
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let workspace = AgentWorkspace(id: "ws", name: "Demo", path: "/work/demo", lastOpenedAt: now)
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([workspace], profileID: profileID)
        let disk = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let records = ["first", "second"].map { makeCachedRecord(id: $0, projectID: workspace.id, recencyAt: now) }
        XCTAssertTrue(disk.save(profileID: profileID, records: records, capturedAt: now))
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
            sessionListNow: { now }, sessionIndexDiskCache: disk, sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        let library = SessionListProjectionCache()
        let detail = WorkspaceDetailGroupingCache()
        func libraryTitles() -> [SessionID: String] {
            library.snapshot(
                sessionStore: store, selectedWorkspaceID: "all", selectedStatus: .all,
                usesWideIPadRow: true, visibleSessionID: nil, coordinatorMembership: nil,
                now: now, calendar: .current
            ).displayTitles
        }
        func workspaceTitles() -> [SessionID: String] {
            detail.snapshot(
                recentSessions: store.sessions, pinnedSessionIDs: [], unreadHistorySessionIDs: [],
                attentionNow: now, boundaryNow: now, calendar: .current, timeZone: .current,
                cachedPreviewSessionIDs: store.cachedPreviewSessionIDs
            ).cachedPreviewTitles
        }
        let original = store.sessions
        let titles = libraryTitles()
        XCTAssertEqual(titles.count, 2)
        XCTAssertEqual(workspaceTitles(), titles)
        XCTAssertEqual(libraryTitles(), titles)
        XCTAssertEqual(workspaceTitles(), titles)
        store.applyLiveSessionIndexUpdate(try XCTUnwrap(store.sessionsByID["first"]))
        XCTAssertEqual(store.sessions, original)
        XCTAssertEqual(store.cachedPreviewSessionIDs, ["second"])
        XCTAssertTrue(libraryTitles().isEmpty)
        XCTAssertTrue(workspaceTitles().isEmpty)
        await store.sessionIndexDiskCachePersistTask?.value
        let data = try String(contentsOf: disk.snapshotFileURL(for: profileID), encoding: .utf8)
        XCTAssertFalse(data.contains("ordinal"))
        XCTAssertFalse(data.contains("title"))
    }

    func testIdleRowLosesAwaitingSyncOnIndividualConfirmationWithoutModelChange() async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "preview-status")
        let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let workspace = AgentWorkspace(id: "demo", name: "Sample", path: "/work/demo", lastOpenedAt: now)
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([workspace], profileID: profileID)
        let records = ["waiting_for_input", "running", "failed", "completed", "history"].map {
            makeCachedRecord(id: $0, projectID: workspace.id, status: $0, recencyAt: now)
        }
        XCTAssertTrue(cache.save(profileID: profileID, records: records, capturedAt: now))
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
            sessionListNow: { now }, sessionIndexDiskCache: cache, sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        func status(_ row: AgentSession) -> AgentSessionDisplayStatus {
            SessionRowActionState(session: row, sessionStore: store).displayStatus()
        }

        let waiting = try XCTUnwrap(store.sessionsByID["waiting_for_input"])
        let running = try XCTUnwrap(store.sessionsByID["running"])
        let pending = L10n.text("ui.turn_progress_sync")
        XCTAssertEqual(waiting.status, SessionStatus.idle.rawValue)
        XCTAssertEqual(status(waiting).title, pending)
        XCTAssertFalse(status(waiting).showsSpinner)
        let pill = SessionIndexRow.compactStatusPillSpec(for: waiting, status: status(waiting))
        XCTAssertEqual(pill.title, pending)
        XCTAssertEqual(pill.accessibilityLabel, pending)
        XCTAssertEqual(pill.tone, .neutral)
        for id in ["failed", "completed", "history"] {
            let row = try XCTUnwrap(store.sessionsByID[id])
            XCTAssertEqual(status(row), row.displayStatus(foregroundActivity: nil))
        }

        store.sessionSearchQuery = pending
        XCTAssertEqual(Set(store.sessionLibrarySessions.map(\.id)), [waiting.id, running.id])
        XCTAssertFalse(store.sessionMatchesSearch(waiting, query: SessionStore.normalizedSearchText(L10n.text("ui.free"))))
        // 只改变确认集合，不替换行对象。另一条预览仍在等待，不能只看整页的同步状态。
        store.commitLiveSessionIndex(store.sessions, liveIDs: [waiting.id])
        XCTAssertEqual(store.sessionLibrarySessions.map(\.id), [running.id])
        store.sessionSearchQuery = ""
        XCTAssertEqual(status(waiting).title, L10n.text("ui.free"))
        XCTAssertEqual(status(running).title, pending)
        await store.sessionIndexDiskCachePersistTask?.value
    }

    func testRenderedSessionListKeepsOfflineRowsUntilLiveFirstPage() async throws {
        for compact in [false, true] {
            try await renderCachedListTransition(compact: compact)
        }
    }

    private func renderCachedListTransition(compact: Bool) async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "ui-demo")
        let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let capturedAt = now.addingTimeInterval(-600)
        let workspace = AgentWorkspace(id: "demo", name: "Sample", path: "/work/demo", lastOpenedAt: now)
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([workspace], profileID: profileID)
        let preview = makeCachedRecord(
            id: "cached", projectID: workspace.id,
            status: "running", recencyAt: capturedAt
        )
        let duplicate = makeCachedRecord(id: "cached-twin", projectID: workspace.id, recencyAt: capturedAt)
        XCTAssertTrue(cache.save(profileID: profileID, records: [duplicate, preview], capturedAt: capturedAt))
        let live = makeSession(
            id: preview.id, projectID: workspace.id, title: "准备发布检查", status: "running",
            source: "codex", runtimeProvider: "codex", preview: "正在核对测试结果", updatedAt: now
        )
        let client = MockSessionStoreClient(
            projects: [workspace.project], sessions: [],
            workspacePages: [workspace.id: SessionsPage(sessions: [live])]
        )
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { client },
            networkPathStatusSource: StaticNetworkPathStatusSource(.unsatisfied),
            sessionListNow: { now }, sessionIndexDiskCache: cache, sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        // 屏蔽视图首次出现时的自动轮询，显式控制网络恢复和首屏请求之间的窗口。
        store.lastSessionLibraryIndexRefreshAt = now
        let theme = ThemeStore(defaults: makeIsolatedDefaults())
        let root = NavigationStack {
            SessionListView(isPhone: compact, prefersTableDensity: !compact, usesCompactNavigation: compact)
        }
        .environmentObject(app)
        .environmentObject(store)
        .environmentObject(theme)
        .environmentObject(store.workspaceAppearanceStore)
        .environment(\.accessibilityEnabled, true)
        .environment(\.compactSingleCanvasEmbedded, compact)
        .environment(\.workbenchHasBottomTabBar, compact)
        .environment(\.colorScheme, compact ? .dark : .light)
        let host = UIHostingController(rootView: root)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let size = compact ? CGSize(width: 390, height: 780) : CGSize(width: 840, height: 620)
        window.frame = CGRect(origin: .zero, size: size)
        window.overrideUserInterfaceStyle = compact ? .dark : .light
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }

        let rootView = try XCTUnwrap(host.view)
        // 宽屏的 SwiftUI List 使用 UICollectionView。检查可见行，同时保留复用池的证据，
        // 防止已经撤下的条幅或重复 ID 的旧行被宿主全树查询命中。
        func listCells(in view: UIView, visible: Bool) -> [UIView] {
            if let collection = view as? UICollectionView {
                if visible { return collection.visibleCells.filter { !$0.isHidden && $0.alpha > 0.01 } }
                return collection.subviews.compactMap { $0 as? UICollectionViewCell }.filter {
                    !collection.visibleCells.contains($0)
                }
            }
            return view.subviews.flatMap { listCells(in: $0, visible: visible) }
        }
        func matches(_ id: String, in roots: [UIView]) -> [NSObject] {
            roots.compactMap { findAccessibilityElement(identifier: id, in: $0) }
        }
        func capture(_ state: String, labels: [SessionID: String], banner: String?) async throws {
            let pending = L10n.text("ui.turn_progress_sync")
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(3))
            let bannerID = "sessions.cacheStatusBanner"
            let twinID = "sessions.row.\(duplicate.id)"
            var readySince: ContinuousClock.Instant?
            var ready = false
            var details = ""
            repeat {
                try await Task.sleep(for: .milliseconds(40))
                host.view.layoutIfNeeded()
                let roots = compact ? [rootView] : listCells(in: rootView, visible: true)
                let strips = matches(bannerID, in: roots)
                let hasExpectedRows = labels.allSatisfy { id, expected in
                    let rows = matches("sessions.row.\(id)", in: roots)
                    guard rows.count == 1, let label = rows[0].accessibilityLabel,
                          label.contains(expected) else { return false }
                    guard id == preview.id else { return true }
                    let spoken = label + " " + (rows[0].accessibilityValue ?? "")
                    if banner == nil {
                        return spoken.contains(live.displayStatusText) && !spoken.contains(pending)
                    }
                    return spoken.contains(pending) && !spoken.contains(L10n.text("ui.free"))
                }
                let hasExpectedBanner = banner.map { expected in
                    strips.count == 1 && strips[0].accessibilityLabel?.contains(expected) == true
                } ?? strips.isEmpty
                let noStaleRow = labels[duplicate.id] != nil || matches(twinID, in: roots).isEmpty
                let modelMatches = SessionIndexCacheBannerModel.resolve(appStore: app, sessionStore: store)?.text == banner
                details = "roots=\(roots.count) rows=\(hasExpectedRows) banner=\(hasExpectedBanner) model=\(modelMatches) twin=\(noStaleRow)"
                if hasExpectedRows && hasExpectedBanner && modelMatches && noStaleRow {
                    readySince = readySince ?? clock.now
                } else {
                    readySince = nil
                }
                // 组间切换的弹簧响应为 0.34 秒。可访问性树先于画面稳定，不能在首个匹配帧截图。
                ready = readySince.map { $0.duration(to: clock.now) >= .milliseconds(500) } ?? false
            } while !ready && clock.now < deadline
            if !compact, banner == nil {
                let retained = listCells(in: host.view, visible: false)
                let hostHasBanner = findAccessibilityElement(identifier: bannerID, in: host.view) != nil
                let recycledBanners = matches(bannerID, in: retained).count
                XCTAssertFalse(hostHasBanner && recycledBanners == 0, "宿主仍有无法归入复用池的缓存提示")
                let report = XCTAttachment(string: "hostBanner=\(hostHasBanner), recycledBanners=\(recycledBanners), \(details)")
                report.name = "wide-live-accessibility"
                report.lifetime = .keepAlways
                add(report)
            }
            let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = "session-index-\(compact ? "compact" : "wide")-\(state)"
            attachment.lifetime = .keepAlways
            add(attachment)
            XCTAssertTrue(ready, "列表行或缓存提示不正确 \(compact ? "compact" : "wide") \(state) \(details)")
            XCTAssertNil(findAccessibilityElement(identifier: "sessions.loading", in: host.view))
        }

        let offline = try XCTUnwrap(SessionIndexCacheBannerModel.resolve(appStore: app, sessionStore: store))
        XCTAssertFalse(offline.isSyncing)
        let labels = [
            preview.id: L10n.text("ui.session") + " 1 ",
            duplicate.id: L10n.text("ui.session") + " 2 "
        ]
        try await capture("offline", labels: labels, banner: offline.text)
        store.networkReachabilityStatus = .satisfied
        let warmup = store.beginConnectionWarmUp()
        try await capture("syncing", labels: labels, banner: L10n.text("ui.session_cache_syncing"))
        await store.refreshSessions(forProjectID: workspace.id, showLoading: false, consistency: .authoritative)
        store.endConnectionWarmUp(warmup)
        try await capture("live", labels: [live.id: live.title], banner: nil)
        XCTAssertNil(store.sessionsByID[duplicate.id])
        XCTAssertEqual(store.sessionsByID[preview.id]?.title, live.title)
        await store.sessionIndexDiskCachePersistTask?.value
    }

    // MARK: - Helpers

    func makeTempDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionIndexDiskCacheTests.\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func makeIsolatedDefaults() -> UserDefaults {
        let suiteName = "SessionIndexDiskCacheTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        return defaults
    }

    func makeConfiguredAppStore(profileID: String) async throws -> (AppStore, String) {
        let appStore = makeIsolatedAppStore()
        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://127.0.0.1:8787",
            token: "test-token-\(profileID)",
            profileTarget: .newProfile(id: profileID, displayName: "Host \(profileID)"),
            installationID: "install-\(profileID)"
        ))
        return (appStore, profileID)
    }

    func makeCachedRecord(
        id: String,
        projectID: String,
        status: String = SessionStatus.completed.rawValue,
        recencyAt: Date
    ) -> CachedSessionIndexRecord {
        CachedSessionIndexRecord(
            id: id,
            projectID: projectID,
            status: CachedSessionIndexRecord.downgradedStatus(from: status, wasActive: false),
            runtimeProvider: "codex",
            createdAt: recencyAt.addingTimeInterval(-300),
            updatedAt: recencyAt,
            recencyAt: recencyAt,
            parentSessionID: nil,
            sessionOrigin: nil,
            isPinned: false,
            wasActiveAtCapture: status == SessionStatus.running.rawValue
        )
    }
}
