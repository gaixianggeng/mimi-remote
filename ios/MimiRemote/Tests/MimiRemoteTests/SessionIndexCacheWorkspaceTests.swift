import Foundation
import XCTest
@testable import MimiRemote

extension SessionIndexDiskCacheTests {
    func testNetworkRecoveryRearmsPreviewQueueWhenWorkspacePageConfirmsIdleSession() async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "queue-recovery")
        let workspace = AgentWorkspace(id: "root", name: "Root", path: "/tmp/root")
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([workspace], profileID: profileID)
        let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let id = "queued"
        XCTAssertTrue(cache.save(profileID: profileID, records: [
            makeCachedRecord(id: id, projectID: workspace.id, status: "running", recencyAt: Date())
        ], capturedAt: Date()))
        let disk = FileQueuedTurnStore(directoryURL: makeTempDirectory())
        let waiting = QueuedTurnEntry(
            sessionID: id, projectID: workspace.id, payload: CodexAppServerTurnPayload(prompt: "next"),
            clientMessageID: "queued-next", intent: .standard, expectedTurnID: "prior"
        )
        try disk.save(.init(profileID: app.notificationRoutingProfileID, queuesBySessionID: [id: [waiting]]))
        var live = cachedWorkspaceRow(id, in: workspace)
        live.canAcceptDirectInput = true
        let socket = MockWebSocketClient()
        let client = MockSessionStoreClient(
            projects: [workspace.project], sessions: [], workspaceSessions: [workspace.id: [live]],
            sessionResponses: [id: SessionResponse(session: live)]
        )
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, queuedTurnStore: disk,
            clientFactory: { client }, webSocketFactory: { socket },
            networkPathStatusSource: TestNetworkPathStatusSource(initialStatus: .satisfied),
            sessionIndexDiskCache: cache, sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        store.reloadRecentWorkspaces()
        store.setSelectedProjectID(workspace.id)
        XCTAssertTrue(store.isCachedPreviewSession(id))
        XCTAssertNil(store.selectedSessionID)
        XCTAssertEqual(store.queuedTurns(sessionID: id).first?.expectedTurnID, "prior")

        // 按真实恢复入口执行。页面确认后既不手动对账，也不打开目标会话。
        await store.recoverAfterNetworkBecameAvailable(
            pathGeneration: store.networkPathGeneration, hostScope: app.activeHostScope
        )
        await store.sessionIndexDiskCachePersistTask?.value
        XCTAssertEqual(client.requestedWorkspaceIDs, [workspace.id])
        XCTAssertFalse(store.isCachedPreviewSession(id))
        XCTAssertTrue(try XCTUnwrap(store.sessionsByID[id]).allowsDirectInput)
        for _ in 0..<100 where socket.connectedSessionIDs.isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        guard socket.connectedSessionIDs == [id] else {
            return XCTFail("联机页已确认同一目录的空闲会话，后台队列仍未恢复订阅")
        }
        socket.emitStatus(.connected)
        try await waitForSentTurnCount(1, socket: socket)
        XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), [waiting.clientMessageID])
    }

    func testColdReplayKeepsDirectoryScopeAndWaitsForLiveInputCapability() async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "directory")
        let workspace = AgentWorkspace(id: "root", name: "Root", path: "/tmp/root")
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([workspace], profileID: profileID)
        let disk = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        func makeStore() -> SessionStore {
            SessionStore(
                appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
                recentWorkspaceStore: recent, clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
                sessionIndexDiskCache: disk, sessionIndexDiskCacheDebounceNanoseconds: 0
            )
        }
        let store = makeStore()
        store.reloadRecentWorkspaces()
        var locked = makeSession(id: "locked", projectID: workspace.id, title: "Locked", status: "history", source: "codex")
        locked.canAcceptDirectInput = false
        var missing = makeSession(id: "gone", projectID: workspace.id, title: "Gone", status: "history", source: "codex")
        missing.cwdMissing = true
        let external = AgentSession(
            id: "external", projectID: workspace.id, project: workspace.name, dir: "/tmp/other",
            title: "Other", status: "history", source: "codex", resumeID: nil, createdAt: nil, updatedAt: nil
        )
        let directory = try XCTUnwrap(store.workspacesByID[workspace.id])
        XCTAssertTrue(store.recordWorkspaceDirectorySessionPage(
            [locked, missing], in: directory, runtimeProvider: "codex", replacing: true
        ))
        let ids: Set<SessionID> = [locked.id, missing.id, external.id]
        store.commitControlledGlobalSessions(
            [SessionsPage(sessions: [locked, missing, external])], ids: ids, revokedSessionIDs: [],
            settledControlledGlobalIDs: ids, hostScope: app.activeHostScope, generation: app.connectionGeneration
        )
        await store.sessionIndexDiskCachePersistTask?.value
        let offline = makeStore()
        let rows = offline.directoryScopedSessions(workspaceID: workspace.id, runtimeProvider: "codex")
        XCTAssertEqual(Set(rows.map(\.id)), [locked.id, missing.id])
        XCTAssertFalse(try XCTUnwrap(offline.sessionsByID[locked.id]).allowsDirectInput)
        XCTAssertFalse(try XCTUnwrap(offline.sessionsByID[missing.id]).allowsDirectInput)
        locked.canAcceptDirectInput = nil
        offline.mergeSessionPage([locked])
        XCTAssertTrue(try XCTUnwrap(offline.sessionsByID[locked.id]).allowsDirectInput)
        await offline.sessionIndexDiskCachePersistTask?.value
    }

    func testFreshSearchCanOpenEarlierSessionAfterWorkspaceRecovers() async throws {
        try await checkSearchAfterWorkspaceRecovery(revokeAfterSearch: false)
    }

    func testSearchInvalidatedBeforeTapPreservesLocalDraft() async throws {
        try await checkSearchAfterWorkspaceRecovery(revokeAfterSearch: true)
    }

    func testRemovedRemoteOnlySearchHitCannotPresentAnEmptyDetail() async throws {
        try await checkSearchAfterWorkspaceRecovery(revokeAfterSearch: true, remoteOnly: true)
    }

    private func checkSearchAfterWorkspaceRecovery(revokeAfterSearch: Bool, remoteOnly: Bool = false) async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "search-after-restore")
        let workspace = AgentWorkspace(id: "root", name: "Root", path: "/tmp/root")
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([workspace], profileID: profileID)
        let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let older = cachedWorkspaceRow("older", in: workspace)
        XCTAssertTrue(cache.save(profileID: profileID, records: [
            makeCachedRecord(id: remoteOnly ? "another" : older.id, projectID: workspace.id, recencyAt: Date())
        ], capturedAt: Date()))
        let first = (0..<SessionStore.initialSessionPageLimit).map { cachedWorkspaceRow("head-\($0)", in: workspace) }
        let client = MockSessionStoreClient(
            projects: [workspace.project], sessions: [],
            workspacePages: [workspace.id: SessionsPage(sessions: first, nextCursor: "more", hasMore: true)],
            sessionResponses: [older.id: SessionResponse(session: older)],
            threadSearchHandler: { _, _, _ in
                ThreadSearchPage(results: [ThreadSearchResult(session: older, snippet: "needle")])
            }
        )
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { client }, webSocketFactory: { MockWebSocketClient() },
            sessionSearchDebounceNanoseconds: 0, sessionIndexDiskCache: cache, sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        store.reloadRecentWorkspaces()
        store.setSelectedProjectID(workspace.id)
        XCTAssertEqual(store.isCachedPreviewSession(older.id), !remoteOnly)
        store.markWorkspaceUnavailable(workspace.id)
        XCTAssertNil(store.sessionsByID[older.id])
        await store.refreshSelectedProjectSessions()
        XCTAssertFalse(store.unavailableWorkspaceIDs.contains(workspace.id))
        XCTAssertNil(store.sessionsByID[older.id])
        XCTAssertTrue(store.createLocalDraftSession(
            projectID: workspace.id, runtimeProvider: "codex", ifCurrent: store.reserveSelectionIntent()
        ))
        let draft = try XCTUnwrap(store.selectedSession)
        XCTAssertTrue(draft.isLocalDraft)

        // 搜索确实在工作区恢复以后发出，命中的是本次查询返回的会话，未复用失效预览。
        store.sessionSearchQuery = "needle"
        await store.sessionSearchTask?.value
        let hit = try XCTUnwrap(store.sessionLibrarySessions.first { $0.id == older.id })
        XCTAssertNil(hit.sessionIndexPreviewOrigin)
        if revokeAfterSearch {
            let original = WorkbenchNavigationState(route: .sessions)
            let attempt = try XCTUnwrap(WorkbenchSessionOpen(
                effect: .selectSession(hit.id), preferred: hit, navigation: original, store: store
            ))
            store.markWorkspaceUnavailable(workspace.id)
            store.clearWorkspaceUnavailable(workspace.id)
            XCTAssertFalse(store.sessionLibrarySessions.contains { $0.id == hit.id })
            XCTAssertNil(store.remoteSessionSearchSnippetByID[hit.id])
            var missing = false
            var presented = false
            await attempt.perform(in: store, navigation: original, missing: { missing = true }) {
                presented = true
            }
            XCTAssertTrue(missing)
            XCTAssertFalse(presented)
            if !remoteOnly {
                let opened = await store.selectSession(hit)
                XCTAssertFalse(opened)
            }
            XCTAssertEqual(store.selectedSession?.id, draft.id)
            XCTAssertNotNil(store.sessionsByID[draft.id])
            XCTAssertNil(store.sessionsByID[older.id])
            return
        }
        let opened = await store.selectSession(hit)
        if store.selectedSession == nil {
            XCTAssertNotNil(store.sessionsByID[draft.id], "目标没有进入索引时不能先丢弃原草稿")
        }
        XCTAssertTrue(opened)
        XCTAssertEqual(store.selectedSession?.id, older.id)
        XCTAssertEqual(store.selectedSession?.projectID, workspace.id)
        await store.sessionIndexDiskCachePersistTask?.value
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
                    makeCachedRecord(id: "s-valid", projectID: w1.id, recencyAt: now),
                    makeCachedRecord(id: "s-gone", projectID: w2.id, recencyAt: now.addingTimeInterval(-30))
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

    func testNotificationDirectReadRejectsStaleWorkspaceAndHostReplies() async throws {
        enum Change: CaseIterable {
            case denied, deniedBeforeFallback, host, unrelated, worktreeDenied, siblingDenied
            case nestedDenied, forgotten
        }
        for change in Change.allCases {
            let (app, profileID) = try await makeConfiguredAppStore(profileID: "notificationRead")
            let initialHost = app.activeHostScope
            let now = Date()
            let root = AgentWorkspace(id: "root", name: "Root", path: "/work/root", lastOpenedAt: now)
            let feature = AgentWorkspace(
                id: "ws_feature", name: "Feature",
                path: change == .nestedDenied ? root.path + "/feature" : "/trees/feature",
                rootProjectID: root.id, rootProjectName: root.name, rootProjectPath: root.path, lastOpenedAt: now
            )
            let other = AgentWorkspace(
                id: "ws_other", name: "Other", path: "/trees/other",
                rootProjectID: root.id, rootProjectName: root.name, rootProjectPath: root.path, lastOpenedAt: now
            )
            // 通知与响应都标根项目，只有直读返回的 cwd 才能区分两棵工作树。
            let inWorktree = [Change.worktreeDenied, .siblingDenied, .nestedDenied, .forgotten].contains(change)
            let destination = inWorktree ? feature : root
            let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
            recent.save([root, feature, other], profileID: profileID)
            let disk = SessionIndexDiskCache(directoryURL: makeTempDirectory())
            let target = AgentSession(
                id: "target", projectID: root.id, project: root.name, dir: destination.path, title: "Target",
                status: "history", source: "claude", runtimeProvider: "claude", resumeID: "target", createdAt: nil, updatedAt: now
            )
            weak var subject: SessionStore?
            var first = true
            let client = MockSessionStoreClient(
                projects: [root.project, feature.project, other.project], sessions: [], workspaceSessions: [root.id: [target]],
                sessionHandler: { _, _ in
                    guard first else { return SessionResponse(session: target) }
                    first = false
                    let store = try XCTUnwrap(subject)
                    switch change {
                    case .denied, .deniedBeforeFallback, .worktreeDenied, .nestedDenied:
                        await store.refreshSelectedProjectSessions()
                        if change == .deniedBeforeFallback { throw AgentAPIError.server(status: 404, message: "missing") }
                    case .host:
                        // 同一档案重新连接，旧响应即使档案和安装身份相同也不能跨代写入。
                        let changed = try await store.commitPreparedConnection(PreparedConnectionSettings(
                            endpoint: "http://localhost:8799", token: UUID().uuidString,
                            profileTarget: .existingProfile(id: profileID), installationID: initialHost.installationID
                        ))
                        XCTAssertTrue(changed)
                    case .forgotten:
                        store.forgetWorkspace(feature.project)
                    case .unrelated, .siblingDenied:
                        store.markWorkspaceUnavailable(other.id)
                    }
                    return SessionResponse(session: target)
                },
                resolveResults: [destination.path: .failure(AgentAPIError.server(status: 403, message: "denied"))],
                runtimeChannelAvailability: ["codex": true, "claude": true]
            )
            client.workspacePageHandler = { _, runtime in
                guard runtime == "claude" else { throw URLError(.timedOut) }
                return SessionsPage(sessions: [target])
            }
            let store = SessionStore(
                appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
                recentWorkspaceStore: recent, clientFactory: { client }, sessionListNow: { now },
                sessionIndexDiskCache: disk, sessionIndexDiskCacheDebounceNanoseconds: 0
            )
            subject = store
            store.reloadRecentWorkspaces()
            store.setSelectedProjectID(destination.id)
            let route = SessionNotificationRoute.current(
                profileID: profileID, projectID: root.id, sessionID: target.id, runtimeProvider: "claude"
            )
            let result = try await store.refreshSessionForNotification(route)
            await store.sessionIndexDiskCachePersistTask?.value
            XCTAssertEqual(client.requestedSessionIDs, [target.id])
            XCTAssertFalse(client.requestedWorkspaceRuntimes.contains("claude"))
            XCTAssertFalse(store.pendingSessionListReads.allObjects.contains { $0.invalidatedWorkspaces != nil })
            if change == .unrelated || change == .siblingDenied {
                guard case .found = result else { return XCTFail("无关目录失效不应取消直读") }
                XCTAssertTrue(store.unavailableWorkspaceIDs.contains(other.id))
            } else {
                XCTAssertEqual(result, .missing, "\(change)")
                XCTAssertNil(store.sessionsByID[target.id])
                XCTAssertNil(store.sessionIndexConfirmedAtByID[target.id])
                XCTAssertNil(disk.load(profileID: profileID, now: now))
                if change == .forgotten {
                    XCTAssertNil(store.workspacesByID[feature.id])
                    continue
                }
                if change == .host {
                    XCTAssertEqual(app.activeHostScope.profileID, profileID)
                    XCTAssertEqual(app.activeHostScope.installationID, initialHost.installationID)
                    XCTAssertNotEqual(app.activeHostScope.generation, initialHost.generation)
                    continue
                }
                XCTAssertEqual(client.requestedResolvePaths, [destination.path])
                XCTAssertTrue(store.unavailableWorkspaceIDs.contains(destination.id))
                let retry = try await store.refreshSessionForNotification(route)
                guard case .found = retry else { return XCTFail("下一次明确请求应能重新确认目录") }
                XCTAssertEqual(client.requestedSessionIDs, [target.id, target.id])
                await store.sessionIndexDiskCachePersistTask?.value
            }
            XCTAssertFalse(store.unavailableWorkspaceIDs.contains(destination.id))
            XCTAssertEqual(store.sessionsByID[target.id]?.projectID, destination.id)
            XCTAssertEqual(disk.load(profileID: profileID, now: now)?.sessions.map(\.id), [target.id])
        }
    }

    func testCurrentNotificationStillHandlesCredentialFailureAfterWorkspaceBecomesUnavailable() async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "current-notification")
        let workspace = AgentWorkspace(id: "root", name: "Root", path: "/tmp/root")
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([workspace], profileID: profileID)
        let scope = app.activeHostScope
        let fingerprint = try XCTUnwrap(app.authenticatedCredentialFingerprint)
        weak var subject: SessionStore?
        let client = MockSessionStoreClient(
            projects: [workspace.project], sessions: [], sessionHandler: { _, _ in
                let store = try XCTUnwrap(subject)
                store.markWorkspaceUnavailable(workspace.id)
                throw AgentAPIError.credentialsInvalid(status: 401, credentialFingerprint: fingerprint)
            }
        )
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { client }, webSocketFactory: { MockWebSocketClient() },
            sessionIndexDiskCache: SessionIndexDiskCache(directoryURL: makeTempDirectory())
        )
        subject = store
        store.reloadRecentWorkspaces()
        let route = SessionNotificationRoute.current(
            profileID: profileID, projectID: workspace.id, sessionID: "notice", runtimeProvider: "codex"
        )
        _ = await store.openSessionFromNotification(route)
        XCTAssertEqual(app.activeHostScope, scope)
        XCTAssertEqual(client.requestedSessionIDs, [route.sessionID])
        XCTAssertTrue(client.requestedWorkspaceIDs.isEmpty)
        XCTAssertNil(store.sessionsByID[route.sessionID])
        XCTAssertTrue(app.requiresRePairing)
        XCTAssertEqual(store.connectionTermination, .credentialsInvalid)
    }

    func testUnavailableWorkspaceRejectsLateNotificationListFallback() async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "notificationList")
        let now = Date()
        let root = AgentWorkspace(id: "root", name: "Root", path: "/work/root", lastOpenedAt: now)
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([root], profileID: profileID)
        let disk = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let target = AgentSession(
            id: "target", projectID: root.id, project: root.name, dir: root.path, title: "Target",
            status: "history", source: "claude", runtimeProvider: "claude", resumeID: "target", createdAt: nil, updatedAt: now
        )
        let client = MockSessionStoreClient(
            projects: [root.project], sessions: [], workspaceSessions: [root.id: [target]],
            sessionHandler: { _, _ in throw AgentAPIError.server(status: 404, message: "missing") },
            resolveResults: [root.path: .failure(AgentAPIError.server(status: 403, message: "denied"))],
            runtimeChannelAvailability: ["codex": true, "claude": true]
        )
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { client }, sessionListNow: { now },
            sessionIndexDiskCache: disk, sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        store.reloadRecentWorkspaces()
        store.setSelectedProjectID(root.id)
        let route = SessionNotificationRoute.current(
            profileID: profileID, projectID: root.id, sessionID: target.id, runtimeProvider: "claude"
        )
        client.workspacePageHandler = { [weak store] _, runtime in
            guard runtime == "claude" else { throw URLError(.timedOut) }
            await store?.refreshSelectedProjectSessions()
            return SessionsPage(sessions: [target])
        }
        let result = try await store.refreshSessionForNotification(route)
        await store.sessionIndexDiskCachePersistTask?.value
        XCTAssertEqual(client.requestedSessionIDs, [target.id])
        XCTAssertEqual(client.requestedWorkspaceRuntimes, ["claude", "codex"])
        XCTAssertEqual(client.requestedResolvePaths, [root.path])
        XCTAssertEqual(result, .missing)
        XCTAssertTrue(store.unavailableWorkspaceIDs.contains(root.id))
        XCTAssertNil(store.sessionsByID[target.id])
        XCTAssertNil(disk.load(profileID: profileID, now: now))

        client.workspacePageHandler = nil
        _ = try await store.refreshSessionForNotification(route)
        await store.sessionIndexDiskCachePersistTask?.value
        XCTAssertFalse(store.unavailableWorkspaceIDs.contains(root.id))
        XCTAssertEqual(disk.load(profileID: profileID, now: now)?.sessions.map(\.id), [target.id])
    }

    func testUnavailableWorkspaceCannotReplayRecentOrCooldownPage() async throws {
        for cooldown in [false, true] {
            let (app, profileID) = try await makeConfiguredAppStore(profileID: "recent")
            var now = Date()
            let root = AgentWorkspace(id: "root", name: "Root", path: "/work/root", lastOpenedAt: now)
            let other = AgentWorkspace(id: "other", name: "Other", path: "/work/other", lastOpenedAt: now)
            let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
            recent.save([root, other], profileID: profileID)
            let disk = SessionIndexDiskCache(directoryURL: makeTempDirectory())
            let old = cachedWorkspaceRow("old", in: root)
            let valid = cachedWorkspaceRow("valid", in: other)
            let client = MockSessionStoreClient(
                projects: [root.project, other.project], sessions: [],
                workspaceSessions: [root.id: [old], other.id: [valid]],
                resolveResults: [root.path: .failure(AgentAPIError.server(status: 403, message: "denied"))]
            )
            let store = SessionStore(
                appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
                recentWorkspaceStore: recent, clientFactory: { client },
                sessionListNow: { now }, sessionListSleep: { _ in now = now.addingTimeInterval(1) },
                sessionIndexDiskCache: disk, sessionIndexDiskCacheDebounceNanoseconds: 0
            )
            store.reloadRecentWorkspaces()
            await store.refreshSessions(forProjectID: other.id, showLoading: false)
            await store.refreshSessions(forProjectID: root.id, showLoading: false)
            await store.sessionIndexDiskCachePersistTask?.value
            XCTAssertEqual(disk.load(profileID: profileID, now: now)?.sessions.count, 2)

            client.workspacePageHandler = { _, _ in throw URLError(.timedOut) }
            await store.refreshSelectedProjectSessions()
            XCTAssertEqual(client.requestedResolvePaths, [root.path])
            XCTAssertTrue(store.unavailableWorkspaceIDs.contains(root.id))
            XCTAssertEqual(disk.load(profileID: profileID, now: now)?.sessions.map(\.id), [valid.id])
            if cooldown {
                now = now.addingTimeInterval(3)
                store.sessionListCooldownUntilByBudgetKey[store.sessionListBudgetKey(for: root)] = now.addingTimeInterval(1)
            } else {
                await store.refreshSessions(forProjectID: other.id, showLoading: false, activatesProject: false)
            }
            await store.refreshSelectedProjectSessions(showLoading: false)
            await store.sessionIndexDiskCachePersistTask?.value
            XCTAssertEqual(client.requestedWorkspaceIDs, [other.id, root.id, root.id, root.id])
            XCTAssertTrue(store.unavailableWorkspaceIDs.contains(root.id))
            XCTAssertNil(store.sessionIndexConfirmedAtByID[old.id])
            XCTAssertEqual(disk.load(profileID: profileID, now: now)?.sessions.map(\.id), [valid.id])
        }
    }

    func testUnavailableWorkspaceRejectsAnotherRuntimeInFlightAndCachedPage() async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "runtimes")
        let now = Date()
        let root = AgentWorkspace(id: "root", name: "Root", path: "/work/root", lastOpenedAt: now)
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([root], profileID: profileID)
        let disk = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let old = AgentSession(
            id: "old", projectID: root.id, project: root.name, dir: root.path, title: "Old",
            status: "history", source: "claude", runtimeProvider: "claude", resumeID: "old", createdAt: nil, updatedAt: now
        )
        let client = MockSessionStoreClient(
            projects: [root.project], sessions: [], workspaceSessions: [root.id: [old]],
            resolveResults: [root.path: .failure(AgentAPIError.server(status: 403, message: "denied"))]
        )
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { client }, sessionListNow: { now },
            sessionIndexDiskCache: disk, sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        store.reloadRecentWorkspaces()
        await store.refreshSessions(forProjectID: root.id, showLoading: false, recoveryRuntime: "claude")
        await store.sessionIndexDiskCachePersistTask?.value
        XCTAssertEqual(disk.load(profileID: profileID, now: now)?.sessions.map(\.id), [old.id])

        // Claude 仍在等待时，Codex 精确刷新先确认了目录不可用。
        client.workspacePageHandler = { [weak store] _, runtime in
            guard runtime == "claude" else { throw URLError(.timedOut) }
            await store?.refreshSelectedProjectSessions()
            return SessionsPage(sessions: [old])
        }
        await store.refreshSessions(forProjectID: root.id, consistency: .authoritative, recoveryRuntime: "claude")
        await store.sessionIndexDiskCachePersistTask?.value
        XCTAssertEqual(client.requestedResolvePaths, [root.path])
        XCTAssertTrue(store.unavailableWorkspaceIDs.contains(root.id))
        XCTAssertNil(store.sessionIndexConfirmedAtByID[old.id])
        XCTAssertNil(disk.load(profileID: profileID, now: now))

        client.runtimeChannelAvailability = ["claude": true]
        client.workspacePageHandler = nil
        await store.refreshSelectedProjectSessions(showLoading: false)
        await store.sessionIndexDiskCachePersistTask?.value
        XCTAssertEqual(client.requestedWorkspaceRuntimes, ["claude", "claude", "codex", "claude"])
        XCTAssertFalse(store.unavailableWorkspaceIDs.contains(root.id))
        XCTAssertEqual(disk.load(profileID: profileID, now: now)?.sessions.map(\.id), [old.id])
    }

    func testUnavailableWorkspaceDropsLateHarnessPageAndKeepsLastSuccessfulDirectory() async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "nativeDirectory")
        let now = Date()
        let root = AgentWorkspace(id: "root", name: "Root", path: "/work/root", lastOpenedAt: now)
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([root], profileID: profileID)
        let disk = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let runtime = SessionStore.nativeHarnessRuntimeProvider
        func page(_ id: String) throws -> SessionsPage {
            try HarnessSessionDirectoryDecoding.sessionsPage(
                from: .object(["items": .array([.object(["sessionId": .string(id), "cwd": .string(root.path)])])]),
                runtimeProvider: runtime, workspace: root
            )
        }
        let previous = try page("previous")
        let late = try page("late")
        let fresh = try page("fresh")
        let client = MockSessionStoreClient(
            projects: [root.project], sessions: [], workspacePages: [root.id: previous],
            resolveResults: [root.path: .failure(AgentAPIError.server(status: 403, message: "denied"))],
            runtimeChannelAvailability: ["codex": true, runtime: true]
        )
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { client }, sessionListNow: { now },
            sessionIndexDiskCache: disk, sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        store.reloadRecentWorkspaces()
        store.setSelectedProjectID(root.id)
        store.availableRuntimeProviders.insert(runtime)
        await store.refreshNativeHarnessDirectory(workspace: root, hostScope: app.activeHostScope)
        let directory = try XCTUnwrap(store.nativeHarnessDirectory)
        await store.sessionIndexDiskCachePersistTask?.value
        XCTAssertEqual(disk.load(profileID: profileID, now: now)?.sessions.map(\.id), ["previous"])

        client.workspacePageHandler = { [weak store] _, provider in
            guard provider == runtime else { throw URLError(.timedOut) }
            await store?.refreshSelectedProjectSessions()
            return late
        }
        store.notifyNativeHarnessDirectoryMayHaveChanged()
        await directory.waitForInFlightRequest()
        await store.sessionIndexDiskCachePersistTask?.value
        XCTAssertEqual(client.requestedResolvePaths, [root.path])
        XCTAssertEqual(directory.state, .loaded)
        XCTAssertEqual(directory.sessions.map(\.id), ["previous"])
        XCTAssertTrue(store.unavailableWorkspaceIDs.contains(root.id))
        XCTAssertNil(store.sessionsByID["late"])
        XCTAssertNil(disk.load(profileID: profileID, now: now))

        client.workspacePageHandler = { _, _ in fresh }
        store.notifyNativeHarnessDirectoryMayHaveChanged()
        await directory.waitForInFlightRequest()
        await store.sessionIndexDiskCachePersistTask?.value
        XCTAssertEqual(directory.sessions.map(\.id), ["fresh"])
        XCTAssertFalse(store.unavailableWorkspaceIDs.contains(root.id))
        XCTAssertEqual(disk.load(profileID: profileID, now: now)?.sessions.map(\.id), ["fresh"])
    }

    func testGlobalPageDuringScrollCannotReviveARevokedPreview() async throws {
        try await checkRevokedPreviewDuringGlobalDiscovery(deferForScroll: true)
    }

    func testInFlightGlobalDiscoveryCannotReviveARevokedPreview() async throws {
        try await checkRevokedPreviewDuringGlobalDiscovery(deferForScroll: false)
    }

    private func checkRevokedPreviewDuringGlobalDiscovery(deferForScroll: Bool) async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "late-global")
        let now = Date()
        let stale = AgentWorkspace(id: "old", name: "Old", path: "/work/old", lastOpenedAt: now)
        let other = AgentWorkspace(id: "new", name: "New", path: "/work/new", lastOpenedAt: now)
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([stale, other], profileID: profileID)
        let disk = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        var incoming = cachedWorkspaceRow("stale", in: stale)
        incoming.canAcceptDirectInput = true
        let live = cachedWorkspaceRow("live", in: other)
        let page = SessionsPage(sessions: [incoming, live])
        let ids: Set<SessionID> = [incoming.id, live.id]
        XCTAssertTrue(disk.save(profileID: profileID, records: [
            makeCachedRecord(id: incoming.id, projectID: stale.id, recencyAt: now)
        ], capturedAt: now))
        var duringRequest: (() -> Void)?
        let client = MockSessionStoreClient(
            projects: [stale.project, other.project], sessions: [],
            controlledGlobalSessionsHandler: { _, _ in
                duringRequest?()
                return page
            }
        )
        client.workspacePageHandler = { _, _ in throw URLError(.timedOut) }
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { client }, sessionListNow: { now }, sessionListSleep: { _ in },
            sessionIndexDiskCache: disk, sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        store.reloadRecentWorkspaces()
        XCTAssertTrue(store.isCachedPreviewSession(incoming.id))
        store.commitSelection(projectID: stale.id, sessionID: incoming.id, reason: .userOpen)
        var revoked = false
        func revoke() {
            store.markWorkspaceUnavailable(stale.id)
            store.clearWorkspaceUnavailable(stale.id)
            XCTAssertEqual(store.selectedSession?.isUnavailableSessionPreview, true)
            revoked = true
        }
        if deferForScroll {
            store.setWorkspaceHorizontalScrollActive(true)
            store.commitOrDeferControlledGlobalSessions(
                [page], ids: ids, revokedSessionIDs: [], settledControlledGlobalIDs: ids,
                hostScope: app.activeHostScope, generation: app.connectionGeneration
            )
            XCTAssertEqual(store.deferredSessionLibraryCommits.count, 1)
            revoke()
            store.setWorkspaceHorizontalScrollActive(false)
        } else {
            duringRequest = revoke
            await store.refreshSessionLibraryIndex(authoritative: true)
            duringRequest = nil
        }
        XCTAssertTrue(revoked)
        XCTAssertNotNil(store.sessionsByID[live.id], "同页的其他目录仍需更新")
        XCTAssertEqual(store.controlledGlobalSessionIDs, [live.id])
        XCTAssertEqual(store.selectedSession?.isUnavailableSessionPreview, true)
        XCTAssertFalse(store.canControlSession(store.selectedSession))
        XCTAssertNil(store.sessionIndexConfirmedAtByID[incoming.id])
        XCTAssertTrue(store.isCachedPreviewSession(incoming.id))

        // 重新发起的真实发现仍可重新确认，不把临时失效变成永久拒绝。
        await store.refreshSessionLibraryIndex(authoritative: true)
        XCTAssertEqual(store.controlledGlobalSessionIDs, ids)
        XCTAssertFalse(store.isCachedPreviewSession(incoming.id))
        XCTAssertEqual(store.selectedSession?.isUnavailableSessionPreview, false)
    }

    func testDeferredGlobalDiscoveryKeepsExternalRowScopedWhenOldPageIsSuperseded() async throws {
        try await checkDeferredGlobalScope(forgetChild: false)
    }

    func testDeferredGlobalDiscoveryCannotReattachForgottenChildToRoot() async throws {
        try await checkDeferredGlobalScope(forgetChild: true)
    }

    private func checkDeferredGlobalScope(forgetChild: Bool) async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "global-scope")
        let now = Date()
        let root = AgentWorkspace(id: "root", name: "Root", path: "/work/root", lastOpenedAt: now)
        let child = AgentWorkspace(id: "child", name: "Child", path: "/work/root/child", lastOpenedAt: now)
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([root, child], profileID: profileID)
        let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let id = "external"
        if forgetChild {
            XCTAssertTrue(cache.save(profileID: profileID, records: [
                makeCachedRecord(id: id, projectID: child.id, recencyAt: now)
            ], capturedAt: now))
        }
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
            sessionIndexDiskCache: cache, sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        store.reloadRecentWorkspaces()
        let row = AgentSession(
            id: id, projectID: root.id, project: root.name, dir: forgetChild ? child.path : "/elsewhere/tree",
            title: "Other tree", status: "idle", source: "codex", resumeID: id, createdAt: nil, updatedAt: now
        )
        func deliver() {
            store.commitOrDeferControlledGlobalSessions(
                [SessionsPage(sessions: [row])], ids: [id], revokedSessionIDs: [],
                settledControlledGlobalIDs: [id], hostScope: app.activeHostScope, generation: app.connectionGeneration
            )
        }
        if forgetChild {
            XCTAssertTrue(store.isCachedPreviewSession(id))
        } else {
            deliver()
            XCTAssertTrue(store.controlledGlobalSessionIDs.contains(id))
            XCTAssertTrue(store.directoryScopedSessions(workspaceID: root.id, runtimeProvider: "codex").isEmpty)
        }
        store.setWorkspaceHorizontalScrollActive(true)
        deliver()
        if forgetChild {
            store.forgetWorkspace(child.project)
            XCTAssertNil(store.sessionsByID[id])
        } else {
            store.markWorkspaceUnavailable(root.id)
            store.clearWorkspaceUnavailable(root.id)
        }
        store.setWorkspaceHorizontalScrollActive(false)
        XCTAssertEqual(store.controlledGlobalSessionIDs.contains(id), !forgetChild)
        XCTAssertTrue(store.directoryScopedSessions(workspaceID: root.id, runtimeProvider: "codex").isEmpty)
        if forgetChild {
            XCTAssertNil(store.sessionsByID[id])
            deliver()
            XCTAssertTrue(store.controlledGlobalSessionIDs.contains(id))
        }
    }

    func testGlobalRevocationCannotReplayOldDirectoryPage() async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "revoked")
        let now = Date()
        let root = AgentWorkspace(id: "root", name: "Root", path: "/work/root", lastOpenedAt: now)
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([root], profileID: profileID)
        let disk = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let old = cachedWorkspaceRow("old", in: root)
        let fresh = cachedWorkspaceRow("fresh", in: root)
        var global = [old]
        let client = MockSessionStoreClient(
            projects: [root.project], sessions: [], workspaceSessions: [root.id: [old]],
            controlledGlobalSessionsHandler: { _, _ in SessionsPage(sessions: global) }
        )
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { client }, sessionListNow: { now }, sessionListSleep: { _ in },
            sessionIndexDiskCache: disk, sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        store.reloadRecentWorkspaces()
        await store.refreshSessions(forProjectID: root.id, showLoading: false)
        await store.refreshSessionLibraryIndex()
        await store.sessionIndexDiskCachePersistTask?.value
        XCTAssertTrue(store.controlledGlobalSessionIDs.contains(old.id))
        XCTAssertEqual(disk.load(profileID: profileID, now: now)?.sessions.map(\.id), [old.id])

        global = []
        client.workspacePageHandler = { _, _ in throw URLError(.timedOut) }
        await store.refreshSessionLibraryIndex(authoritative: true)
        await store.sessionIndexDiskCachePersistTask?.value
        XCTAssertNil(store.sessionsByID[old.id])
        XCTAssertNil(disk.load(profileID: profileID, now: now))

        client.workspacePageHandler = { _, _ in SessionsPage(sessions: [fresh]) }
        await store.refreshSelectedProjectSessions(showLoading: false)
        await store.sessionIndexDiskCachePersistTask?.value
        XCTAssertNil(store.sessionsByID[old.id])
        XCTAssertEqual(disk.load(profileID: profileID, now: now)?.sessions.map(\.id), [fresh.id])
    }

    func testUnavailableWorkspaceCannotSeedRecoveryFromEarlierPartialPage() async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "partial")
        let now = Date()
        let root = AgentWorkspace(id: "root", name: "Root", path: "/work/root", lastOpenedAt: now)
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([root], profileID: profileID)
        let disk = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let old = cachedWorkspaceRow("old", in: root)
        let fresh = cachedWorkspaceRow("fresh", in: root)
        let retry = SessionListMeta(rawPageDisposition: "same_page_retry", retryReason: "git_ownership_pending")
        let client = MockSessionStoreClient(
            projects: [root.project], sessions: [],
            workspacePages: [root.id: SessionsPage(sessions: [old], nextCursor: "resume", hasMore: true)],
            cursorPages: ["resume": SessionsPage(sessions: [], nextCursor: "resume", hasMore: true, listMeta: retry)],
            resolveResults: [root.path: .failure(AgentAPIError.server(status: 403, message: "denied"))]
        )
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { client }, sessionListNow: { now },
            sessionIndexDiskCache: disk, sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        store.reloadRecentWorkspaces()
        await store.refreshSessions(forProjectID: root.id, consistency: .authoritative)
        await store.sessionIndexDiskCachePersistTask?.value
        XCTAssertEqual(disk.load(profileID: profileID, now: now)?.sessions.map(\.id), [old.id])

        client.workspacePageHandler = { _, _ in throw URLError(.timedOut) }
        await store.refreshSelectedProjectSessions()
        XCTAssertTrue(store.unavailableWorkspaceIDs.contains(root.id))
        XCTAssertNil(disk.load(profileID: profileID, now: now))

        client.workspacePageHandler = { _, _ in SessionsPage(sessions: [fresh]) }
        await store.refreshSelectedProjectSessions()
        await store.sessionIndexDiskCachePersistTask?.value
        XCTAssertEqual(client.requestedWorkspaceCursors, [nil, "resume", "resume", nil])
        XCTAssertNil(store.sessionIndexConfirmedAtByID[old.id])
        XCTAssertEqual(disk.load(profileID: profileID, now: now)?.sessions.map(\.id), [fresh.id])
    }

    func testUnavailableWorkspaceRejectsLateDirectRuntimePages() async throws {
        for fromLibrary in [true, false] {
            let (app, profileID) = try await makeConfiguredAppStore(profileID: "direct")
            let root = AgentWorkspace(id: "root", name: "Root", path: "/work/root", lastOpenedAt: Date())
            let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
            recent.save([root], profileID: profileID)
            let disk = SessionIndexDiskCache(directoryURL: makeTempDirectory())
            let old = AgentSession(
                id: "late", projectID: root.id, project: root.name, dir: root.path, title: "Late",
                status: "history", source: "claude", runtimeProvider: "claude", resumeID: "late", createdAt: nil, updatedAt: nil
            )
            let client = MockSessionStoreClient(
                projects: [root.project], sessions: [],
                resolveResults: [root.path: .failure(AgentAPIError.server(status: 403, message: "denied"))],
                runtimeChannelAvailability: ["codex": true, "claude": true]
            )
            let store = SessionStore(
                appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
                recentWorkspaceStore: recent, clientFactory: { client }, sessionListSleep: { _ in },
                sessionIndexDiskCache: disk, sessionIndexDiskCacheDebounceNanoseconds: 0
            )
            store.reloadRecentWorkspaces()
            store.setSelectedProjectID(root.id)
            client.workspacePageHandler = { [weak store, weak client] _, runtime in
                guard runtime == "claude" else { throw URLError(.timedOut) }
                client?.workspacePageHandler = { _, nextRuntime in
                    guard nextRuntime == "claude" else { throw URLError(.timedOut) }
                    return SessionsPage(sessions: [])
                }
                await store?.refreshSelectedProjectSessions()
                return SessionsPage(sessions: [old], nextCursor: "forbidden-next", hasMore: true)
            }
            if fromLibrary {
                await store.refreshSessionLibraryIndex(authoritative: true)
            } else {
                do {
                    _ = try await store.workspaceRuntimeSessionsPage(
                        projectID: root.id, runtimeProvider: "claude", cursor: nil, limit: 20
                    )
                    XCTFail("目录失效后的迟到首屏不应交付")
                } catch is CancellationError {}
            }
            await store.sessionIndexDiskCachePersistTask?.value
            XCTAssertEqual(client.requestedResolvePaths, [root.path])
            XCTAssertTrue(store.unavailableWorkspaceIDs.contains(root.id))
            XCTAssertNil(store.sessionsByID[old.id])
            XCTAssertNil(disk.load(profileID: profileID, now: Date()))
            XCTAssertFalse(client.requestedWorkspaceCursors.contains("forbidden-next"))
        }
    }

    func testUnavailableWorkspaceRejectsLateRuntimeContinuationRetry() async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "continuation")
        let now = Date()
        let root = AgentWorkspace(id: "root", name: "Root", path: "/work/root", lastOpenedAt: now)
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([root], profileID: profileID)
        let disk = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        func row(_ id: String) -> AgentSession {
            AgentSession(
                id: id, projectID: root.id, project: root.name, dir: root.path, title: id,
                status: "history", source: "claude", runtimeProvider: "claude", resumeID: id, createdAt: nil, updatedAt: now
            )
        }
        let head = row("head")
        let late = row("late")
        let retry = SessionListMeta(rawPageDisposition: "same_page_retry", retryReason: "git_ownership_pending")
        let client = MockSessionStoreClient(
            projects: [root.project], sessions: [],
            workspacePages: [root.id: SessionsPage(sessions: [head], nextCursor: "older", hasMore: true)],
            cursorPages: ["older": SessionsPage(sessions: [], nextCursor: "retry", hasMore: true, listMeta: retry)],
            resolveResults: [root.path: .failure(AgentAPIError.server(status: 403, message: "denied"))],
            runtimeChannelAvailability: ["codex": true, "claude": true]
        )
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { client }, sessionListNow: { now },
            sessionIndexDiskCache: disk, sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        store.reloadRecentWorkspaces()
        store.setSelectedProjectID(root.id)
        let first = try await store.workspaceRuntimeSessionsPage(
            projectID: root.id, runtimeProvider: "claude", cursor: nil, limit: SessionStore.initialSessionPageLimit
        )
        await store.sessionIndexDiskCachePersistTask?.value
        XCTAssertEqual(disk.load(profileID: profileID, now: now)?.sessions.map(\.id), [head.id])
        XCTAssertEqual(first.nextCursor, "retry")

        client.workspacePageHandler = { [weak store] _, runtime in
            guard runtime == "claude" else { throw URLError(.timedOut) }
            await store?.refreshSelectedProjectSessions()
            return SessionsPage(sessions: [late])
        }
        do {
            _ = try await store.workspaceRuntimeSessionsPage(
                projectID: root.id, runtimeProvider: "claude", cursor: first.nextCursor,
                limit: SessionStore.expandedSessionPageLimit, excludingListableSessionIDs: Set(first.sessions.map(\.id))
            )
            XCTFail("目录失效后的旧续页不能交付")
        } catch is CancellationError {}
        await store.sessionIndexDiskCachePersistTask?.value
        XCTAssertEqual(client.requestedWorkspaceCursors, [nil, "older", "retry", nil])
        XCTAssertEqual(client.requestedResolvePaths, [root.path])
        XCTAssertTrue(store.unavailableWorkspaceIDs.contains(root.id))
        XCTAssertNil(store.sessionsByID[late.id])
        XCTAssertNil(disk.load(profileID: profileID, now: now))
    }

    func testLoadMoreCannotRestoreSessionRevokedByConcurrentGlobalRefresh() async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "loadMore")
        let now = Date()
        let root = AgentWorkspace(id: "root", name: "Root", path: "/work/root", lastOpenedAt: now)
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([root], profileID: profileID)
        let disk = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let head = cachedWorkspaceRow("head", in: root)
        let old = cachedWorkspaceRow("old", in: root)
        var global = [old]
        let client = MockSessionStoreClient(
            projects: [root.project], sessions: [],
            workspacePages: [root.id: SessionsPage(sessions: [head], nextCursor: "older", hasMore: true)],
            controlledGlobalSessionsHandler: { _, _ in SessionsPage(sessions: global) }
        )
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { client }, sessionListNow: { now }, sessionListSleep: { _ in },
            sessionIndexDiskCache: disk, sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        store.reloadRecentWorkspaces()
        await store.refreshSessions(forProjectID: root.id, showLoading: false)
        await store.refreshSessionLibraryIndex()
        XCTAssertTrue(store.controlledGlobalSessionIDs.contains(old.id))
        XCTAssertEqual(store.sessionPageCursorByProjectID[root.id], "older")

        global = []
        client.workspacePageHandler = { [weak store, weak client] _, _ in
            client?.workspacePageHandler = nil
            await store?.refreshSessionLibraryIndex()
            return SessionsPage(sessions: [old])
        }
        await store.loadMoreSessions(projectID: root.id)
        await store.sessionIndexDiskCachePersistTask?.value
        XCTAssertEqual(client.requestedWorkspaceCursors, [nil, "older"])
        XCTAssertEqual(client.requestedControlledGlobalCursors.count, 2)
        XCTAssertFalse(store.controlledGlobalSessionIDs.contains(old.id))
        XCTAssertNil(store.sessionsByID[old.id])
        XCTAssertEqual(store.sessionPageCursorByProjectID[root.id], "older")
        XCTAssertEqual(disk.load(profileID: profileID, now: now)?.sessions.map(\.id), [head.id])
    }

    func testIdenticalAuthoritativeRestartDoesNotCancelRuntimeContinuation() async throws {
        let root = AgentWorkspace(id: "root", name: "Root", path: "/work/root")
        let head = (0..<SessionStore.initialSessionPageLimit).map { cachedWorkspaceRow("head-\($0)", in: root) }
        let older = cachedWorkspaceRow("older", in: root)
        let client = MockSessionStoreClient(
            projects: [root.project], sessions: [],
            workspacePages: [root.id: SessionsPage(sessions: head, nextCursor: "more", hasMore: true)]
        )
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: RecentWorkspaceStore(defaults: makeIsolatedDefaults()), clientFactory: { client }
        )
        store.projects = [root.project]
        try await store.refreshWorkspaceSessions(projectID: root.id)
        client.workspacePageHandler = { [weak store, weak client] _, _ in
            client?.workspacePageHandler = nil
            try await store?.refreshWorkspaceSessions(projectID: root.id)
            return SessionsPage(sessions: [older])
        }
        let page = try await store.workspaceRuntimeSessionsPage(
            projectID: root.id, runtimeProvider: "codex", cursor: "more",
            limit: SessionStore.expandedSessionPageLimit, excludingListableSessionIDs: Set(head.map(\.id))
        )
        XCTAssertEqual(client.requestedWorkspaceCursors, [nil, "more", nil])
        XCTAssertEqual(page.sessions.map(\.id), [older.id])
        XCTAssertNotNil(store.sessionsByID[older.id])
    }

    private enum BeforeDirectory {
        case unrelated, creation, global
    }

    func testNotificationWithoutDirectoryOpensButWaitsForDirectoryPageBeforeCaching() async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "notificationNoDirectory")
        let root = AgentWorkspace(id: "root", name: "Root", path: "/work/root", lastOpenedAt: Date())
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([root], profileID: profileID)
        let disk = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let target = AgentSession(
            id: "target", projectID: root.id, project: root.name, dir: "", title: "Target",
            status: "history", source: "codex", resumeID: "target", createdAt: nil, updatedAt: Date()
        )
        let client = MockSessionStoreClient(
            projects: [root.project], sessions: [], workspaceSessions: [root.id: [target]],
            sessionResponses: [target.id: SessionResponse(session: target)]
        )
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { client }, webSocketFactory: { MockWebSocketClient() },
            sessionIndexDiskCache: disk, sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        store.reloadRecentWorkspaces()
        let route = SessionNotificationRoute.current(
            profileID: profileID, projectID: root.id, sessionID: target.id, runtimeProvider: "codex"
        )
        let opened = await store.openSessionFromNotification(route)
        XCTAssertEqual(opened, .opened)
        XCTAssertEqual(store.selectedSessionID, target.id)
        XCTAssertEqual(store.selectedSession?.dir, root.path)
        XCTAssertTrue(client.requestedWorkspaceIDs.isEmpty)
        await store.sessionIndexDiskCachePersistTask?.value
        await store.persistSessionIndexSnapshotNow()
        XCTAssertNil(disk.load(profileID: profileID))

        // 直读之后的订阅快照也没有 cwd，工作区路径仍然只是展示用的推断值。
        let lease = HostSessionLease(hostScope: app.activeHostScope, sessionID: target.id)
        await store.applyRuntimeEvent(.session(target), lease: lease, sendsNotification: false)
        XCTAssertEqual(store.selectedSession?.dir, root.path)
        await store.persistSessionIndexSnapshotNow()
        XCTAssertNil(disk.load(profileID: profileID))

        // 重连与刷新历史的点读都会先投影到工作区。补齐的显示目录仍不是后端确认。
        var active = try XCTUnwrap(store.selectedSession)
        active.status = "running"
        await store.reconcileSessionStateAfterHistoryRefresh(active, selection: store.currentSelectionLease())
        XCTAssertTrue(try XCTUnwrap(store.selectedSession).hasInferredNotificationDirectory)
        await store.persistSessionIndexSnapshotNow()
        XCTAssertNil(disk.load(profileID: profileID))
        let refreshed = await store.refreshSessionSnapshotBeforeReconnect(
            sessionID: target.id, reconnectGeneration: store.webSocketReconnectGeneration
        )
        XCTAssertEqual(refreshed?.id, target.id)
        XCTAssertTrue(try XCTUnwrap(store.selectedSession).hasInferredNotificationDirectory)
        await store.persistSessionIndexSnapshotNow()
        XCTAssertNil(disk.load(profileID: profileID))

        // 即使上游行仍然缺少 cwd，按工作区精确查询返回该 ID 也足以确认归属。
        await store.refreshSelectedProjectSessions()
        await store.sessionIndexDiskCachePersistTask?.value
        XCTAssertEqual(client.requestedWorkspaceIDs, [root.id])
        XCTAssertEqual(disk.load(profileID: profileID)?.sessions.map(\.id), [target.id])
    }

    func testClaudeReconnectCanReconfirmInvalidPreviewViaNewWorkspacePageAndFreshSubscription() async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "claude-reconnect")
        let workspace = AgentWorkspace(id: "root", name: "Root", path: "/tmp/root")
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([workspace], profileID: profileID)
        let live = AgentSession(
            id: "claude-item", projectID: workspace.id, project: workspace.name, dir: workspace.path,
            title: "Live", status: "history", source: "claude", runtimeProvider: "claude",
            resumeID: "claude-item", createdAt: Date(), updatedAt: Date(), canAcceptDirectInput: true
        )
        let disk = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        XCTAssertTrue(disk.save(profileID: profileID, sessions: [live]))
        let client = MockSessionStoreClient(
            projects: [workspace.project], sessions: [], workspaceSessions: [workspace.id: [live]],
            sessionResponses: [live.id: SessionResponse(session: live)],
            runtimeChannelAvailability: ["claude": true]
        )
        let socket = MockWebSocketClient()
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { client }, webSocketFactory: { socket },
            sessionIndexDiskCache: disk, sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        store.commitSelection(projectID: workspace.id, sessionID: live.id, reason: .userOpen)
        XCTAssertTrue(store.isCachedPreviewSession(live.id))
        store.markWorkspaceUnavailable(workspace.id)
        store.clearWorkspaceUnavailable(workspace.id)
        XCTAssertTrue(try XCTUnwrap(store.selectedSession).isUnavailableSessionPreview)
        // 这次 thread/list 在失效后发起，明确返回了同一主机、运行时、目录下的目标行。
        let refreshed = await store.refreshSessionSnapshotBeforeReconnect(
            sessionID: live.id, reconnectGeneration: store.webSocketReconnectGeneration
        )
        XCTAssertEqual(client.requestedWorkspaceIDs, [workspace.id])
        XCTAssertEqual(client.requestedWorkspaceRuntimes, ["claude"])
        XCTAssertEqual(client.requestedSessionIDs, [live.id])
        store.connectWebSocket(try XCTUnwrap(refreshed), isReconnectAttempt: true, allowNonRunning: true)
        XCTAssertEqual(socket.connectedSessionIDs, [live.id])
        await store.applyRuntimeEvent(
            .session(live), lease: HostSessionLease(hostScope: app.activeHostScope, sessionID: live.id),
            sendsNotification: false
        )
        let selected = try XCTUnwrap(store.selectedSession)
        XCTAssertEqual(selected.title, live.title)
        XCTAssertTrue(selected.allowsDirectInput)
        XCTAssertFalse(selected.isUnavailableSessionPreview)
        XCTAssertFalse(store.isCachedPreviewSession(live.id))
        await store.sessionIndexDiskCachePersistTask?.value
    }

    func testDirectNotificationOnlyCachesMatchingOrDirectoryConfirmedRows() async throws {
        try await verifyWarmDirectoryAlias(beforeDirectory: .unrelated)
    }

    func testCreationDoesNotReplaceWarmDirectoryEvidence() async throws {
        try await verifyWarmDirectoryAlias(beforeDirectory: .creation)
    }

    func testGlobalDiscoveryDoesNotRevokeOrExtendWarmDirectoryEvidence() async throws {
        try await verifyWarmDirectoryAlias(beforeDirectory: .global)
    }

    private func verifyWarmDirectoryAlias(beforeDirectory: BeforeDirectory) async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "notification")
        let root = AgentWorkspace(id: "root", name: "Root", path: "/work/root", lastOpenedAt: Date())
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([root], profileID: profileID)
        let disk = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        func makeStore() -> SessionStore {
            SessionStore(
                appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
                recentWorkspaceStore: recent, clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
                sessionIndexDiskCache: disk, sessionIndexDiskCacheDebounceNanoseconds: 0
            )
        }
        let store = makeStore()
        store.reloadRecentWorkspaces()
        store.projects = [root.project]
        let workspace = try XCTUnwrap(store.workspacesByID[root.id])
        func receive(_ id: String, dir: String) throws -> AgentSession {
            let raw = AgentSession(
                id: id, projectID: root.id, project: root.name, dir: dir, title: id, status: "history",
                source: "codex", resumeID: nil, createdAt: nil, updatedAt: nil
            )
            let route = SessionNotificationRoute.current(
                profileID: profileID, projectID: root.id, sessionID: id, runtimeProvider: "codex"
            )
            let row = try XCTUnwrap(store.integrateNotificationReadSession(raw, route: route, workspace: workspace))
            XCTAssertEqual(row.dir, dir)
            XCTAssertEqual(row.projectID, root.id)
            return row
        }

        let local = try receive("local", dir: root.path)
        let child = try receive("child", dir: root.path + "/sub")
        let external = try receive("worktree", dir: "/trees/fix")
        let alias = try receive("alias", dir: "/alias/root")
        XCTAssertTrue(store.controlledGlobalSessionIDs.isEmpty)
        XCTAssertEqual(store.sessions.count, 4)
        // 通知返回的实际目录不能在重启时被改写成根目录。精确目录查询仍可确认符号链接。
        await store.sessionIndexDiskCachePersistTask?.value
        XCTAssertEqual(makeStore().sessions.map(\.id), [local.id])
        XCTAssertTrue(store.recordWorkspaceDirectorySessionPage(
            [local, alias], in: workspace, runtimeProvider: "codex", replacing: true
        ))
        store.mergeSessionPage([alias])
        await store.sessionIndexDiskCachePersistTask?.value
        let restored = makeStore()
        XCTAssertEqual(Set(restored.sessions.map(\.id)), [local.id, alias.id])
        XCTAssertNil(restored.sessionsByID[child.id])
        XCTAssertNil(restored.sessionsByID[external.id])
        XCTAssertTrue(restored.cachedPreviewSessionIDs.contains(alias.id))

        _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
            endpoint: "http://localhost:8787", token: UUID().uuidString,
            profileTarget: .newProfile(id: "other", displayName: "Other"), installationID: "other"
        ))
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while store.hostWarmSnapshotCache.snapshot(for: profileID) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(store.hostWarmSnapshotCache.snapshot(for: profileID))
        _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
            endpoint: "http://localhost:8787", token: UUID().uuidString,
            profileTarget: .existingProfile(id: profileID), installationID: "install-" + profileID
        ))
        XCTAssertTrue(store.controlledGlobalSessionIDs.isSuperset(of: [child.id, external.id]))
        XCTAssertEqual(store.sessionsByID[alias.id]?.dir, alias.dir)
        XCTAssertTrue(store.workspaceDirectorySessionIDsByKey.isEmpty)
        let confirmation = try XCTUnwrap(store.sessionIndexConfirmedAtByID[alias.id])
        let created = cachedWorkspaceRow("created", in: workspace)
        var expected: Set<SessionID> = [local.id]
        switch beforeDirectory {
        case .unrelated:
            store.mergeSessionPage([local])
        case .creation:
            store.recordWorkspaceCreatedSession(created, in: workspace, runtimeProvider: "codex")
            store.mergeSessionPage([created])
            expected.insert(created.id)
        case .global:
            store.commitControlledGlobalSessions(
                [SessionsPage(sessions: [alias])], ids: [alias.id], revokedSessionIDs: [],
                settledControlledGlobalIDs: [child.id, external.id, alias.id],
                hostScope: app.activeHostScope, generation: app.connectionGeneration
            )
            XCTAssertTrue(store.controlledGlobalSessionIDs.contains(alias.id))
            XCTAssertNil(store.workspaceForDirectoryScopedSession(alias))
        }
        await store.sessionIndexDiskCachePersistTask?.value
        XCTAssertEqual(Set(makeStore().sessions.map(\.id)), expected.union([alias.id]))
        let savedAlias = disk.load(profileID: profileID, now: Date())?.sessions.first { $0.id == alias.id }
        XCTAssertEqual(savedAlias?.lastConfirmedAt, confirmation)
        // 新建已登记的 ID 与空页合并后集合可以原样不变，真实目录结果仍须撤销旧依据。
        let changed = store.recordWorkspaceDirectorySessionPage(
            [], in: workspace, runtimeProvider: "codex", replacing: true
        )
        XCTAssertEqual(changed, beforeDirectory != .creation)
        store.workspaceDirectorySessionIDsByKey = [:]
        await store.persistSessionIndexSnapshotNow()
        XCTAssertEqual(Set(makeStore().sessions.map(\.id)), expected)
    }

    private enum NextAction {
        case list, tap, notification, live, foreignPush, lateSnapshot, foreignSnapshot, lateRow, pointRead, afterExit
    }

    func testInvalidSelectedPreviewStaysReadOnlyWithoutReenteringListsOrDisk() async throws {
        for next in [NextAction.list, .tap, .notification] {
            try await invalidateSelectedPreview(next: next)
        }
    }

    func testForeignPushCannotReopenOrPersistInvalidSelectedPreview() async throws {
        try await invalidateSelectedPreview(next: .foreignPush)
    }

    func testSubscribedSessionCannotRestoreInvalidSelectedPreviewAfterDirectoryRetry() async throws {
        try await invalidateSelectedPreview(next: .lateSnapshot)
    }

    func testSubscribedSessionInAnotherDirectoryCannotTakeOverInvalidPreview() async throws {
        try await invalidateSelectedPreview(next: .foreignSnapshot)
    }

    func testSubscribedRowCannotRestoreInvalidSelectedPreview() async throws {
        try await invalidateSelectedPreview(next: .lateRow)
    }

    func testUnverifiedPointReadCannotEnableInputOnInvalidPreview() async throws {
        try await invalidateSelectedPreview(next: .pointRead)
    }

    func testDrainingLateSnapshotDoesNotReinsertDepartedPreview() async throws {
        try await invalidateSelectedPreview(next: .afterExit)
    }

    func testARealPageCanReplaceInvalidSelectedPreview() async throws {
        try await invalidateSelectedPreview(next: .live)
    }

    func testWorkspaceRevocationKeepsSelectedPreviewReadOnlyAfterReconnectPointRead() async throws {
        try await invalidateSelectedPreview(next: .pointRead, pointReadBeforeRevocation: true)
    }

    func testQueuedSubmissionDoesNotReuseStaleAbilityAfterAReadOnlyReplacement() async throws {
        try await invalidateSelectedPreview(next: .live, pointReadBeforeRevocation: true)
    }

    private func invalidateSelectedPreview(next: NextAction, pointReadBeforeRevocation: Bool = false) async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "selected")
        let stale = AgentWorkspace(id: "old", name: "Old", path: "/work/old", lastOpenedAt: Date())
        let other = AgentWorkspace(id: "new", name: "New", path: "/work/new", lastOpenedAt: Date())
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([stale, other], profileID: profileID)
        let disk = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let now = Date()
        XCTAssertTrue(disk.save(
            profileID: profileID, records: [makeCachedRecord(id: "preview", projectID: stale.id, recencyAt: now)],
            capturedAt: now
        ))
        var writable = cachedWorkspaceRow("preview", in: stale)
        writable.canAcceptDirectInput = true
        let client = MockSessionStoreClient(
            projects: [], sessions: [],
            sessionResponses: pointReadBeforeRevocation ? [writable.id: SessionResponse(session: writable)] : [:]
        )
        let socket = MockWebSocketClient()
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { client }, webSocketFactory: { socket },
            sessionIndexDiskCache: disk, sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        let preview = try XCTUnwrap(store.sessionsByID["preview"])
        let live = cachedWorkspaceRow("live", in: other)
        store.mergeSessionPage([live])
        if next == .foreignPush {
            let moved = AgentWorkspace(id: stale.id, name: stale.name, path: "/work/moved", lastOpenedAt: now)
            let renamed = AgentWorkspace(id: other.id, name: other.name, path: stale.path, lastOpenedAt: now)
            for foreign in [moved, renamed] {
                store.applyLiveSessionIndexUpdate(cachedWorkspaceRow(preview.id, in: foreign))
                XCTAssertTrue(store.isCachedPreviewSession(preview.id))
                XCTAssertEqual(store.sessionsByID[preview.id], preview)
            }
        }
        store.commitSelection(projectID: stale.id, sessionID: preview.id, reason: .userOpen)
        XCTAssertEqual(store.sessionLibrarySessions.count, 2)
        XCTAssertEqual(store.directoryScopedSessions(workspaceID: stale.id, runtimeProvider: "codex").count, 1)
        let intent = store.reserveSelectionIntent()
        let subscribed = [NextAction.lateSnapshot, .foreignSnapshot, .lateRow, .afterExit].contains(next)
        if subscribed { store.connectedSessionID = preview.id }
        let lease = HostSessionLease(hostScope: app.activeHostScope, sessionID: preview.id)
        if pointReadBeforeRevocation {
            let response = await store.refreshSessionSnapshotBeforeReconnect(
                sessionID: preview.id, reconnectGeneration: store.webSocketReconnectGeneration
            )
            XCTAssertEqual(response?.id, preview.id)
            XCTAssertTrue(store.isCachedPreviewSession(preview.id))
        }
        let prior = store.captureTurnSubmissionContext()
        store.markWorkspaceUnavailable(stale.id)
        XCTAssertFalse(store.canControlSession(store.selectedSession))
        XCTAssertFalse(store.canSendInSelectedSession)
        if pointReadBeforeRevocation {
            let earlier = try XCTUnwrap(prior.session)
            XCTAssertTrue(earlier.canAcceptDirectInput == true)
            XCTAssertTrue(store.isProtocolReadOnlySession(earlier))
            let submitted = await store.sendTurn(CodexAppServerTurnPayload(prompt: "later"), submissionContext: prior)
            XCTAssertFalse(submitted)
            XCTAssertTrue(socket.sentTurns.isEmpty)
            XCTAssertTrue(store.queuedTurns(sessionID: preview.id).isEmpty)
            XCTAssertTrue(client.createPayloads.isEmpty)
        }
        XCTAssertTrue(store.isSelectionLeaseCurrent(intent))
        XCTAssertEqual(store.selectedSessionID, preview.id)
        XCTAssertFalse(try XCTUnwrap(store.selectedSession).allowsDirectInput)
        XCTAssertFalse(store.isShowingCachedSessionIndex)
        XCTAssertNil(store.sessionIndexConfirmedAtByID[preview.id])
        XCTAssertEqual(store.sessionLibrarySessions.map(\.id), [live.id])
        XCTAssertTrue(store.directoryScopedSessions(workspaceID: stale.id, runtimeProvider: "codex").isEmpty)
        // 下一次 resolve 超时会解除不可用标记，但不构成新会话确认。
        store.clearWorkspaceUnavailable(stale.id)
        XCTAssertNil(store.sessionForExplicitSelection(preview))
        XCTAssertFalse(store.isShowingCachedSessionIndex)
        store.cancelPendingSessionIndexDiskCachePersist()
        await store.persistSessionIndexSnapshotNow()
        XCTAssertEqual(disk.load(profileID: profileID, now: Date())?.sessions.map(\.id), [live.id])
        switch next {
        case .foreignPush, .lateSnapshot, .foreignSnapshot, .lateRow, .pointRead:
            let foreign = next == .foreignSnapshot || next == .foreignPush
            var incoming = cachedWorkspaceRow(preview.id, in: foreign ? other : stale)
            incoming.canAcceptDirectInput = true
            if subscribed {
                XCTAssertEqual(store.connectedSessionID, preview.id)
                let event: AgentEvent
                if next == .lateRow {
                    let row = try JSONDecoder().decode(DataFlowSessionRow.self, from: JSONSerialization.data(
                        withJSONObject: ["id": preview.id, "project_id": stale.id, "project_path": stale.path]
                    ))
                    event = .sessionRow(row, AgentEventMetadata(
                        seq: 1, sessionID: preview.id, turnID: nil, itemID: nil, messageID: nil,
                        clientMessageID: nil, revision: nil, createdAt: nil
                    ))
                } else {
                    event = .session(incoming)
                }
                await store.applyRuntimeEvent(event, lease: lease, sendsNotification: false)
            } else if next == .pointRead {
                store.upsert(incoming)
            } else {
                store.applyLiveSessionIndexUpdate(incoming)
                // 仅推送状态也无法重新确认已撤销的目录，需等待有效的联机会话行。
                store.applyLiveSessionIndexUpdate(cachedWorkspaceRow(preview.id, in: stale))
            }
            await store.sessionIndexDiskCachePersistTask?.value
            XCTAssertTrue(store.isCachedPreviewSession(preview.id))
            XCTAssertFalse(store.canSendInSelectedSession)
            XCTAssertTrue(try XCTUnwrap(store.selectedSession).isUnavailableSessionPreview)
            XCTAssertFalse(try XCTUnwrap(store.selectedSession).allowsDirectInput)
            XCTAssertNil(store.sessionIndexConfirmedAtByID[preview.id])
            XCTAssertEqual(store.sessionLibrarySessions.map(\.id), [live.id])
            XCTAssertNil(store.sessionForExplicitSelection(preview))
            XCTAssertEqual(disk.load(profileID: profileID, now: Date())?.sessions.map(\.id), [live.id])
            store.returnToSessionList()
        case .live:
            if pointReadBeforeRevocation {
                var readOnly = writable
                readOnly.canAcceptDirectInput = false
                store.mergeSessionPage([readOnly])
                XCTAssertFalse(store.isCachedPreviewSession(preview.id))
                XCTAssertFalse(store.canSendInSelectedSession)
                let sent = await store.sendTurn(CodexAppServerTurnPayload(prompt: "new"), submissionContext: prior)
                XCTAssertFalse(sent)
                XCTAssertTrue(client.createPayloads.isEmpty)
                XCTAssertTrue(socket.sentTurns.isEmpty)
            }
            store.mergeSessionPage([cachedWorkspaceRow(preview.id, in: stale)])
            XCTAssertFalse(store.isCachedPreviewSession(preview.id))
            XCTAssertEqual(store.sessionLibrarySessions.count, 2)
            XCTAssertNotNil(store.sessionForExplicitSelection(preview))
            store.returnToSessionList()
            XCTAssertNotNil(store.sessionsByID[preview.id])
            await store.sessionIndexDiskCachePersistTask?.value
            XCTAssertEqual(disk.load(profileID: profileID, now: Date())?.sessions.count, 2)
            return
        case .afterExit:
            let delayed = cachedWorkspaceRow(preview.id, in: stale)
            store.returnToSessionList()
            XCTAssertNil(store.sessionsByID[preview.id])
            await store.applyRuntimeEventBatch([.session(delayed)], lease: lease)
            XCTAssertNil(store.sessionsByID[preview.id])
            store.mergeSessionPage([delayed])
            XCTAssertNotNil(store.sessionsByID[preview.id])
            XCTAssertNotNil(store.sessionIndexConfirmedAtByID[preview.id])
            return
        case .list:
            store.returnToSessionList()
            XCTAssertNil(store.selectedSession)
        case .tap, .notification:
            let reason: SessionSelectionCommit.Reason = next == .tap ? .userOpen : .notification
            XCTAssertFalse(store.notificationIntentSuperseded(since: intent, target: live.id))
            XCTAssertNotNil(store.commitSelection(projectID: other.id, sessionID: live.id, reason: reason, ifCurrent: intent))
            XCTAssertEqual(store.selectedSessionID, live.id)
        }
        XCTAssertNil(store.sessionsByID[preview.id])
        XCTAssertFalse(store.isCachedPreviewSession(preview.id))
        XCTAssertEqual(store.sessionLibrarySessions.map(\.id), [live.id])
    }

    func testUnavailableDirectoryForgetsLiveConfirmationUntilNewPageArrives() async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "live")
        let stale = AgentWorkspace(id: "stale", name: "Stale", path: "/work/old", lastOpenedAt: Date())
        let other = AgentWorkspace(id: "other", name: "Other", path: "/work/other", lastOpenedAt: Date())
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([stale, other], profileID: profileID)
        let disk = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
            sessionIndexDiskCache: disk, sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        store.reloadRecentWorkspaces()
        let old = cachedWorkspaceRow("old", in: stale)
        let valid = cachedWorkspaceRow("valid", in: other)
        store.mergeSessionPage([old, valid])
        await store.sessionIndexDiskCachePersistTask?.value
        XCTAssertEqual(disk.load(profileID: profileID, now: Date())?.sessions.count, 2)
        store.markWorkspaceUnavailable(stale.id)
        store.clearWorkspaceUnavailable(stale.id)
        store.applyLiveSessionIndexUpdate(cachedWorkspaceRow(old.id, in: other))
        XCTAssertNil(store.sessionIndexConfirmedAtByID[old.id])
        store.applyLiveSessionIndexUpdate(old)
        XCTAssertNil(store.sessionIndexConfirmedAtByID[old.id])
        store.mergeSessionPage([valid])
        await store.sessionIndexDiskCachePersistTask?.value
        XCTAssertNotNil(store.sessionsByID[old.id])
        XCTAssertNil(store.sessionIndexConfirmedAtByID[old.id])
        XCTAssertEqual(disk.load(profileID: profileID, now: Date())?.sessions.map(\.id), [valid.id])
        store.mergeSessionPage([old])
        await store.sessionIndexDiskCachePersistTask?.value
        XCTAssertEqual(disk.load(profileID: profileID, now: Date())?.sessions.count, 2)
    }

    private enum DirectoryChange {
        case host, page, path
    }

    func testOldDirectoryFailureCannotPruneAnotherHostsPreview() async throws {
        try await applyLateDirectoryFailure(whileChanging: .host)
    }

    func testOldDirectoryFailureCannotPruneNewerPageOrReplacedPath() async throws {
        for change in [DirectoryChange.page, .path] {
            try await applyLateDirectoryFailure(whileChanging: change)
        }
    }

    private func applyLateDirectoryFailure(whileChanging change: DirectoryChange) async throws {
        let (app, original) = try await makeConfiguredAppStore(profileID: "original")
        let workspace = AgentWorkspace(id: "shared", name: "Workspace", path: "/work/root", lastOpenedAt: Date())
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        let disk = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let target = change == .host ? "other" : original
        recent.save([workspace], profileID: original)
        recent.save([workspace], profileID: target)
        XCTAssertTrue(disk.save(
            profileID: target, records: [makeCachedRecord(id: "kept", projectID: workspace.id, recencyAt: Date())],
            capturedAt: Date()
        ))
        weak var subject: SessionStore?
        var resolved = false
        let client = MockSessionStoreClient(
            projects: [workspace.project], sessions: [],
            workspaceSessionsError: [workspace.id: URLError(.timedOut)],
            resolveWorkspaceHandler: { _ in
                let store = try XCTUnwrap(subject)
                switch change {
                case .host:
                    _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
                        endpoint: "http://localhost:8787", token: UUID().uuidString,
                        profileTarget: .newProfile(id: target, displayName: "Other"), installationID: "other"
                    ))
                case .page:
                    let request = store.beginSessionFirstPageRequest(projectID: workspace.id, consistency: .authoritative)
                    store.finishSessionFirstPageRequest(projectID: workspace.id, token: request)
                case .path:
                    store.recentWorkspaces = [AgentWorkspace(
                        id: workspace.id, name: "Moved", path: "/work/moved", lastOpenedAt: Date()
                    )]
                }
                store.commitSelection(projectID: workspace.id, sessionID: "kept", reason: .userOpen)
                XCTAssertTrue(store.isCachedPreviewSession("kept"))
                resolved = true
                throw AgentAPIError.server(status: 403, message: "old directory")
            }
        )
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { client }, sessionListSleep: { _ in },
            sessionIndexDiskCache: disk
        )
        subject = store
        store.reloadRecentWorkspaces()
        await store.refreshSessions(forProjectID: workspace.id, showLoading: false, consistency: .authoritative)
        XCTAssertTrue(resolved)
        XCTAssertEqual(app.activeHostScope.profileID, target)
        XCTAssertFalse(store.unavailableWorkspaceIDs.contains(workspace.id))
        XCTAssertEqual(store.selectedSessionID, "kept")
        XCTAssertTrue(store.isCachedPreviewSession("kept"))
        XCTAssertEqual(disk.load(profileID: target, now: Date())?.sessions.map(\.id), ["kept"])
    }

    private func cachedWorkspaceRow(_ id: SessionID, in workspace: AgentWorkspace) -> AgentSession {
        AgentSession(
            id: id, projectID: workspace.id, project: workspace.name, dir: workspace.path,
            title: id, status: "history", source: "codex", resumeID: id, createdAt: nil, updatedAt: nil
        )
    }
}

extension SessionIndexDiskCacheTests {
    func testBackgroundDuringHorizontalScrollExcludesDeferredGlobalRevocationFromDisk() async throws {
        let (store, profileID) = try await makeStoreWithDeferredGlobalRevocation()
        store.suspendForBackground()
        XCTAssertEqual(store.sessionIndexDiskCache.load(profileID: profileID)?.sessions.map(\.id), ["kept"])
        XCTAssertNotNil(store.sessionsByID["revoked"])
        await store.persistSessionIndexSnapshotNow()
        XCTAssertEqual(store.sessionIndexDiskCache.load(profileID: profileID)?.sessions.map(\.id), ["kept"])
        store.setWorkspaceHorizontalScrollActive(false)
        XCTAssertNil(store.sessionsByID["revoked"])
        await store.sessionIndexDiskCachePersistTask?.value
    }

    func testMixedHostRoundTripKeepsLiveSelectionAndOnlyRehydratesUnconfirmedWorkspaceAsPreview() async throws {
        let (app, host) = try await makeConfiguredAppStore(profileID: "mixed-a")
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let captured = now.addingTimeInterval(-300)
        let x = AgentWorkspace(id: "work-x", name: "X", path: "/work/x", lastOpenedAt: now)
        let y = AgentWorkspace(id: "work-y", name: "Y", path: "/work/y", lastOpenedAt: captured)
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([x, y], profileID: host)
        let disk = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        XCTAssertTrue(disk.save(profileID: host, records: [
            makeCachedRecord(id: "live-x", projectID: x.id, recencyAt: captured),
            makeCachedRecord(id: "waiting-y", projectID: y.id, status: "running", recencyAt: captured)
        ], capturedAt: captured))
        let live = cachedWorkspaceRow("live-x", in: x)
        let client = MockSessionStoreClient(
            projects: [x.project, y.project], sessions: [],
            workspaceSessionsError: [y.id: URLError(.timedOut)]
        )
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { client }, webSocketFactory: { MockWebSocketClient() },
            sessionListNow: { now },
            sessionIndexDiskCache: disk, sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        XCTAssertEqual(store.cachedPreviewSessionIDs, ["live-x", "waiting-y"])
        store.reloadRecentWorkspaces()
        let current = try XCTUnwrap(store.workspacesByID[x.id])
        store.setSelectedProjectID(current.id)
        XCTAssertTrue(store.applyWorkspaceSessionFirstPage(
            workspace: current, page: SessionsPage(sessions: [live], nextCursor: "older-x", hasMore: true),
            consistency: .authoritative
        ))
        let timeout = await store.sessionLibraryPage(workspace: y, consistency: .authoritative)
        XCTAssertNil(timeout.page)
        store.commitSelection(projectID: x.id, sessionID: live.id, reason: .userOpen)
        await store.sessionIndexDiskCachePersistTask?.value
        XCTAssertEqual(store.selectedSessionID, live.id)
        XCTAssertEqual(store.sessionPageCursorByProjectID[x.id], "older-x")
        XCTAssertEqual(store.cachedPreviewSessionIDs, ["waiting-y"])
        XCTAssertEqual(store.sessionsByID[live.id]?.title, live.title)

        _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
            endpoint: "http://localhost:8788", token: UUID().uuidString,
            profileTarget: .newProfile(id: "mixed-b", displayName: "B"), installationID: "install-mixed-b"
        ))
        XCTAssertNil(store.sessionsByID[live.id])
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while store.hostWarmSnapshotCache.snapshot(for: host) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(store.hostWarmSnapshotCache.snapshot(for: host)?.sessions.map(\.id), [live.id])
        _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
            endpoint: "http://localhost:8787", token: UUID().uuidString,
            profileTarget: .existingProfile(id: host), installationID: "install-mixed-a"
        ))
        XCTAssertEqual(store.selectedProjectID, x.id)
        XCTAssertEqual(store.selectedSessionID, live.id)
        XCTAssertEqual(store.sessionsByID[live.id]?.title, live.title)
        XCTAssertEqual(store.sessionPageCursorByProjectID[x.id], "older-x")
        XCTAssertEqual(store.sessionHasMoreByProjectID[x.id], true)
        XCTAssertEqual(store.cachedPreviewSessionIDs, ["waiting-y"])
        XCTAssertEqual(store.sessionIndexConfirmedAtByID["waiting-y"], captured)
        XCTAssertNil(store.historyCompletionObservedAtBySessionID["waiting-y"])
    }

    func testHostSwitchDuringHorizontalScrollExcludesDeferredGlobalRevocationFromWarmAndDiskSnapshots() async throws {
        let (store, profileID) = try await makeStoreWithDeferredGlobalRevocation()
        _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
            endpoint: "http://localhost:8787", token: UUID().uuidString,
            profileTarget: .newProfile(id: "other", displayName: "Other"), installationID: "other"
        ))
        XCTAssertEqual(store.sessionIndexDiskCache.load(profileID: profileID)?.sessions.map(\.id), ["kept"])
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while store.hostWarmSnapshotCache.snapshot(for: profileID) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let snapshot = try XCTUnwrap(store.hostWarmSnapshotCache.snapshot(for: profileID))
        XCTAssertEqual(snapshot.sessions.map(\.id), ["kept"])
        XCTAssertNil(snapshot.selectedSessionID)
        _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
            endpoint: "http://localhost:8787", token: UUID().uuidString,
            profileTarget: .existingProfile(id: profileID), installationID: "install-" + profileID
        ))
        XCTAssertEqual(store.sessions.map(\.id), ["kept"])
        XCTAssertNil(store.selectedSessionID)
    }

    private func makeStoreWithDeferredGlobalRevocation() async throws -> (SessionStore, String) {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "swipe")
        let root = AgentWorkspace(id: "root", name: "Root", path: "/work/root", lastOpenedAt: Date())
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([root], profileID: profileID)
        let disk = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
            sessionIndexDiskCache: disk, sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        store.reloadRecentWorkspaces()
        let workspace = try XCTUnwrap(store.workspacesByID[root.id])
        let rows = ["kept", "revoked"].map { cachedWorkspaceRow($0, in: workspace) }
        XCTAssertTrue(store.recordWorkspaceDirectorySessionPage(
            rows, in: workspace, runtimeProvider: "codex", replacing: true
        ))
        let ids = Set(rows.map(\.id))
        store.commitControlledGlobalSessions(
            [SessionsPage(sessions: rows)], ids: ids, revokedSessionIDs: [], settledControlledGlobalIDs: ids,
            hostScope: app.activeHostScope, generation: app.connectionGeneration
        )
        await store.sessionIndexDiskCachePersistTask?.value
        XCTAssertEqual(disk.load(profileID: profileID)?.sessions.count, 2)
        store.commitSelection(projectID: workspace.id, sessionID: "revoked", reason: .userOpen)
        store.setWorkspaceHorizontalScrollActive(true)
        // 两行都失去全局资格，但本轮目录仍确认 kept，只有 revoked 需要从快照移除。
        store.commitOrDeferControlledGlobalSessions(
            [], ids: [], revokedSessionIDs: ["revoked"], settledControlledGlobalIDs: [],
            hostScope: app.activeHostScope, generation: app.connectionGeneration
        )
        XCTAssertEqual(store.deferredSessionLibraryCommits.count, 1)
        XCTAssertEqual(Set(store.sessions.map(\.id)), ids)
        return (store, profileID)
    }
}

extension SessionIndexDiskCacheTests {
    func testDeferredRevocationAfterWarmReturnPrunesPreviousSnapshotsBeforeFirstLivePage() async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "warm-swipe")
        _ = try await app.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://localhost:8787", token: UUID().uuidString,
            profileTarget: .newProfile(id: "other", displayName: "Other"), installationID: "other"
        ))
        let root = AgentWorkspace(id: "root", name: "Root", path: "/work/root", lastOpenedAt: Date())
        let alias = AgentWorkspace(id: root.id, name: root.name, path: "/alias/root")
        let kept = cachedWorkspaceRow("kept", in: root)
        let revoked = cachedWorkspaceRow("revoked", in: alias)
        let disk = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        XCTAssertTrue(disk.save(profileID: profileID, sessions: [kept, revoked]))
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: RecentWorkspaceStore(defaults: makeIsolatedDefaults()),
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
            sessionIndexDiskCache: disk, sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        // 暖切回时别名仍可离线回放，实时目录尚未确认，当前仅保留全局发现资格。
        await store.hostWarmSnapshotCache.store(HostWarmSnapshot(
            profileID: profileID, projects: [root.project], recentWorkspaces: [root], sidebarProjects: [],
            sessions: [kept, revoked], globalOnlySessionIDs: [revoked.id], offlineAliasSessionIDs: [revoked.id],
            selectedProjectID: root.id, selectedSessionID: nil, selectedProjectCursor: nil,
            selectedProjectHasMore: false, blockingTaskCount: 0, capturedAt: Date()
        ))
        _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
            endpoint: "http://localhost:8787", token: UUID().uuidString,
            profileTarget: .existingProfile(id: profileID), installationID: "install-" + profileID
        ))
        XCTAssertFalse(store.hasObservedLiveSessionIndexForActiveScope)
        XCTAssertTrue(store.controlledGlobalSessionIDs.contains(revoked.id))
        XCTAssertNotNil(store.sessionIndexConfirmedAtByID[revoked.id])
        store.setWorkspaceHorizontalScrollActive(true)
        store.commitOrDeferControlledGlobalSessions(
            [], ids: [], revokedSessionIDs: [revoked.id], settledControlledGlobalIDs: [],
            hostScope: app.activeHostScope, generation: app.connectionGeneration
        )
        store.suspendForBackground()
        XCTAssertEqual(disk.load(profileID: profileID)?.sessions.map(\.id), [kept.id])
        XCTAssertNil(store.hostWarmSnapshotCache.snapshot(for: profileID)?.sessions.first { $0.id == revoked.id })
        XCTAssertNotNil(store.sessionsByID[revoked.id])
        store.mergeSessionPage([kept])
        await store.sessionIndexDiskCachePersistTask?.value
        XCTAssertEqual(disk.load(profileID: profileID)?.sessions.map(\.id), [kept.id])
    }
}

extension SessionIndexDiskCacheTests {
    func testLateWorkspaceContinuationCannotRestoreGlobalRevocationAcrossHorizontalScroll() async throws {
        for settlesBeforeReply in [false, true] {
            let (app, profileID) = try await makeConfiguredAppStore(profileID: "swipe-page")
            let root = AgentWorkspace(id: "root", name: "Root", path: "/work/root", lastOpenedAt: Date())
            let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
            recent.save([root], profileID: profileID)
            let rows = (0..<SessionStore.initialSessionPageLimit).map { cachedWorkspaceRow("kept-\($0)", in: root) }
            let old = cachedWorkspaceRow("old", in: root)
            var global = [old]
            let client = MockSessionStoreClient(
                projects: [root.project], sessions: [],
                workspacePages: [root.id: SessionsPage(sessions: rows, nextCursor: "next", hasMore: true)],
                controlledGlobalSessionsHandler: { _, _ in SessionsPage(sessions: global) }
            )
            let disk = SessionIndexDiskCache(directoryURL: makeTempDirectory())
            let store = SessionStore(
                appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
                recentWorkspaceStore: recent, clientFactory: { client },
                sessionIndexDiskCache: disk, sessionIndexDiskCacheDebounceNanoseconds: 0
            )
            store.reloadRecentWorkspaces()
            store.setSelectedProjectID(root.id)
            let first = try await store.workspaceRuntimeSessionsPage(
                projectID: root.id, runtimeProvider: "codex", cursor: nil, limit: SessionStore.initialSessionPageLimit
            )
            let cursor = try XCTUnwrap(first.nextCursor)
            await store.refreshSessionLibraryIndex()
            XCTAssertTrue(store.controlledGlobalSessionIDs.contains(old.id))
            XCTAssertNil(store.workspaceForDirectoryScopedSession(old))

            // 续页已发出，当前目录复用首屏。让全局遍历先完成，固定旧响应在停稳前或停稳后到达。
            global = []
            store.setWorkspaceHorizontalScrollActive(true)
            client.workspacePageHandler = { [weak store, weak client] _, _ in
                client?.workspacePageHandler = nil
                let store = try XCTUnwrap(store)
                await store.refreshSessionLibraryIndex()
                await MainActor.run {
                    XCTAssertTrue(store.deferredSessionLibraryCommits.contains { commit in
                        guard case let .controlledGlobal(_, _, revoked, _, _, _, _) = commit else { return false }
                        return revoked.contains(old.id)
                    })
                    XCTAssertNotNil(store.sessionsByID[old.id])
                    if settlesBeforeReply {
                        store.setWorkspaceHorizontalScrollActive(false)
                        XCTAssertNil(store.sessionsByID[old.id])
                    }
                }
                return SessionsPage(sessions: [old])
            }
            do {
                let page = try await store.workspaceRuntimeSessionsPage(
                    projectID: root.id, runtimeProvider: "codex", cursor: cursor,
                    limit: SessionStore.expandedSessionPageLimit, excludingListableSessionIDs: Set(first.sessions.map(\.id))
                )
                if settlesBeforeReply { XCTAssertFalse(page.sessions.contains { $0.id == old.id }) }
            } catch is CancellationError {}
            XCTAssertEqual(client.requestedWorkspaceCursors, [nil, cursor])
            if !settlesBeforeReply {
                await store.persistSessionIndexSnapshotNow()
                XCTAssertFalse(try XCTUnwrap(disk.load(profileID: profileID)).sessions.contains { $0.id == old.id })
                store.setWorkspaceHorizontalScrollActive(false)
            }
            await store.sessionIndexDiskCachePersistTask?.value
            XCTAssertNil(store.sessionsByID[old.id])
            XCTAssertNil(store.sessionIndexConfirmedAtByID[old.id])
            let saved = try XCTUnwrap(disk.load(profileID: profileID))
            XCTAssertEqual(Set(saved.sessions.map(\.id)), Set(rows.map(\.id)))
        }
    }
}

extension SessionIndexDiskCacheTests {
    /// 首屏只确认 head。old 来自全局发现，下一次遍历撤销它，目录首屏和游标保持不变。
    private func makeGlobalRevocationFixture(
        rootLabel: Bool = false,
        onCooldown: (() -> Void)? = nil
    ) async throws -> (SessionStore, MockSessionStoreClient, AgentWorkspace, AgentSession) {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "global-page")
        var now = Date()
        let worktree = AgentWorkspace(
            id: "ws_feature", name: "Feature", path: "/work/feature",
            rootProjectID: "root", rootProjectName: "Root", rootProjectPath: "/work/root", lastOpenedAt: now
        )
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([worktree], profileID: profileID)
        let head = cachedWorkspaceRow("head", in: worktree)
        let old = AgentSession(
            id: "old", projectID: rootLabel ? "root" : worktree.id, project: rootLabel ? "Root" : worktree.name,
            dir: worktree.path, title: "Old", status: "history", source: "codex", runtimeProvider: "codex",
            resumeID: "old", createdAt: nil, updatedAt: now
        )
        var global = [old]
        let client = MockSessionStoreClient(
            projects: [worktree.project], sessions: [],
            workspacePages: [worktree.id: SessionsPage(sessions: [head], nextCursor: "next", hasMore: true)],
            sessionHandler: { _, _ in throw AgentAPIError.server(status: 404, message: "missing") },
            controlledGlobalSessionsHandler: { _, _ in SessionsPage(sessions: global) }
        )
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { client }, sessionListNow: { now },
            sessionListSleep: { _ in
                now = now.addingTimeInterval(2)
                onCooldown?()
            },
            sessionIndexDiskCache: SessionIndexDiskCache(directoryURL: makeTempDirectory()),
            sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        store.reloadRecentWorkspaces()
        await store.refreshSessions(forProjectID: worktree.id, showLoading: false)
        await store.refreshSessionLibraryIndex()
        XCTAssertEqual(store.sessionsByID[old.id]?.projectID, old.projectID)
        XCTAssertTrue(store.controlledGlobalSessionIDs.contains(old.id))
        XCTAssertNil(store.workspaceForDirectoryScopedSession(old))
        XCTAssertEqual(store.sessionPageCursorByProjectID[worktree.id], "next")
        global = []
        return (store, client, worktree, old)
    }

    private func persistedWorkspaceSessionIDs(_ store: SessionStore) async throws -> Set<SessionID> {
        await store.sessionIndexDiskCachePersistTask?.value
        let snapshot = try XCTUnwrap(store.sessionIndexDiskCache.load(profileID: store.appStore.activeHostScope.profileID))
        return Set(snapshot.sessions.map(\.id))
    }

    func testGlobalRevocationPreservesUnrelatedContinuationAndRetryCursor() async throws {
        enum Reply: CaseIterable { case older, exhausted, retry }
        for reply in Reply.allCases {
            let (store, client, workspace, old) = try await makeGlobalRevocationFixture()
            let retry = SessionListMeta(rawPageDisposition: "same_page_retry", retryReason: "git_ownership_pending")
            let rows = reply == .older ? [cachedWorkspaceRow("older", in: workspace)] : []
            let response = SessionsPage(
                sessions: rows, nextCursor: reply == .retry ? "retry" : nil,
                hasMore: reply == .retry, listMeta: reply == .retry ? retry : nil
            )
            client.workspacePageHandler = { [weak store] _, _ in
                await store?.refreshSessionLibraryIndex()
                return response
            }
            let page = try await store.workspaceRuntimeSessionsPage(
                projectID: workspace.id, runtimeProvider: "codex", cursor: "next",
                limit: SessionStore.expandedSessionPageLimit, excludingListableSessionIDs: ["head"]
            )
            XCTAssertEqual(page.sessions.map(\.id), rows.map(\.id))
            XCTAssertEqual(page.hasMore, response.hasMore)
            XCTAssertEqual(page.nextCursor, response.nextCursor)
            XCTAssertEqual(page.listMeta, response.listMeta)
            XCTAssertEqual(page.observedAdvancedPageCount, reply == .retry ? 0 : 1)
            XCTAssertEqual(client.requestedWorkspaceCursors, [nil, "next"])
            XCTAssertNil(store.sessionsByID[old.id])
            let saved = try await persistedWorkspaceSessionIDs(store)
            XCTAssertEqual(saved, Set(["head"] + rows.map(\.id)))
        }
    }

    func testRootLabeledGlobalRevocationRejectsOldWorktreePageButAllowsReauthorization() async throws {
        let (store, client, workspace, old) = try await makeGlobalRevocationFixture(rootLabel: true)
        XCTAssertNotEqual(old.projectID, workspace.id)
        client.workspacePageHandler = { [weak store] _, _ in
            await store?.refreshSessionLibraryIndex()
            return SessionsPage(sessions: [old])
        }
        await store.loadMoreSessions(projectID: workspace.id)
        XCTAssertNil(store.sessionsByID[old.id])
        XCTAssertEqual(store.sessionPageCursorByProjectID[workspace.id], "next")
        let before = try await persistedWorkspaceSessionIDs(store)
        XCTAssertEqual(before, ["head"])

        client.workspacePageHandler = { _, _ in SessionsPage(sessions: [old]) }
        await store.loadMoreSessions(projectID: workspace.id)
        XCTAssertEqual(client.requestedWorkspaceCursors, [nil, "next", "next"])
        XCTAssertEqual(store.sessionsByID[old.id]?.projectID, workspace.id)
        XCTAssertNil(store.sessionPageCursorByProjectID[workspace.id])
        let after = try await persistedWorkspaceSessionIDs(store)
        XCTAssertEqual(after, ["head", old.id])
    }

    func testGlobalRevocationLeavesUnrelatedNotificationFallbackUsable() async throws {
        let (store, client, workspace, old) = try await makeGlobalRevocationFixture()
        let target = cachedWorkspaceRow("target", in: workspace)
        client.workspacePageHandler = { [weak store] _, _ in
            await store?.refreshSessionLibraryIndex()
            return SessionsPage(sessions: [target])
        }
        let route = SessionNotificationRoute.current(
            profileID: store.appStore.activeHostScope.profileID, projectID: workspace.id,
            sessionID: target.id, runtimeProvider: "codex"
        )
        let result = try await store.refreshSessionForNotification(route)
        guard case let .found(row) = result else { return XCTFail("撤销无关行后仍应能从列表打开通知目标") }
        XCTAssertEqual(row.id, target.id)
        XCTAssertEqual(client.requestedSessionIDs, [target.id])
        XCTAssertEqual(client.requestedWorkspaceCursors, [nil, nil])
        XCTAssertNil(store.sessionsByID[old.id])
        let saved = try await persistedWorkspaceSessionIDs(store)
        XCTAssertEqual(saved, ["head", target.id])
    }

    // 此时目录 RPC 正在等待闸门。仅交付另一条全局遍历的结算，避免再发整库查询加入同一请求。
    private func settleGlobalRevocation(_ id: SessionID, in store: SessionStore) {
        store.commitOrDeferControlledGlobalSessions(
            [], ids: [], revokedSessionIDs: [id], settledControlledGlobalIDs: [],
            hostScope: store.appStore.activeHostScope, generation: store.appStore.connectionGeneration
        )
    }

    func testRevokedDirectorySeedCannotReappearThroughGlobalRediscovery() async throws {
        let (store, client, workspace, old) = try await makeGlobalRevocationFixture()
        let head = cachedWorkspaceRow("head", in: workspace)
        let retry = SessionListMeta(rawPageDisposition: "same_page_retry", retryReason: "git_ownership_pending")
        var first = true
        client.workspacePageHandler = { _, _ in
            if first {
                first = false
                return SessionsPage(sessions: [head, old], nextCursor: "resume", hasMore: true)
            }
            return SessionsPage(sessions: [], nextCursor: "resume", hasMore: true, listMeta: retry)
        }
        _ = try await store.workspaceRuntimeSessionsPage(
            projectID: workspace.id, runtimeProvider: "codex", cursor: nil, limit: 20, restartFromFirst: true
        )
        XCTAssertEqual(client.requestedWorkspaceCursors, [nil, nil, "resume"])
        let before = try await persistedWorkspaceSessionIDs(store)
        XCTAssertEqual(before, [head.id, old.id])
        settleGlobalRevocation(old.id, in: store)
        store.commitOrDeferControlledGlobalSessions(
            [SessionsPage(sessions: [old])], ids: [old.id], revokedSessionIDs: [],
            settledControlledGlobalIDs: [old.id],
            hostScope: store.appStore.activeHostScope, generation: store.appStore.connectionGeneration
        )
        XCTAssertNotNil(store.sessionsByID[old.id])
        XCTAssertNil(store.workspaceForDirectoryScopedSession(old))
        let globalOnly = try await persistedWorkspaceSessionIDs(store)
        XCTAssertEqual(globalOnly, [head.id])

        // 服务端只结束续页，并未在目录中重新确认 old。保留其它种子和原游标。
        client.workspacePageHandler = { _, _ in SessionsPage(sessions: []) }
        let page = try await store.workspaceRuntimeSessionsPage(
            projectID: workspace.id, runtimeProvider: "codex", cursor: nil, limit: 20
        )
        XCTAssertEqual(client.requestedWorkspaceCursors, [nil, nil, "resume", "resume"])
        XCTAssertEqual(page.sessions.map(\.id), [head.id])
        XCTAssertNil(store.workspaceForDirectoryScopedSession(old))
        let after = try await persistedWorkspaceSessionIDs(store)
        XCTAssertEqual(after, [head.id])
    }

    func testFirstPageStartedAfterCooldownCanConfirmRevokedRowAgain() async throws {
        try await assertReauthorizationAfterCooldown(excluding: [])
    }

    func testDirectFirstPageStartedAfterCooldownCanConfirmRevokedRowAgain() async throws {
        try await assertReauthorizationAfterCooldown(excluding: ["head"])
    }

    private func assertReauthorizationAfterCooldown(excluding excluded: Set<SessionID>) async throws {
        var duringCooldown: (() -> Void)?
        let (store, client, workspace, old) = try await makeGlobalRevocationFixture { duringCooldown?() }
        let key = store.sessionListBudgetKey(for: workspace)
        store.sessionListCooldownUntilByBudgetKey[key] = store.sessionListNow().addingTimeInterval(1)
        var waited = 0
        duringCooldown = { [weak store] in
            guard let store else { return }
            waited += 1
            XCTAssertEqual(client.requestedWorkspaceCursors, [nil])
            self.settleGlobalRevocation(old.id, in: store)
            XCTAssertNil(store.sessionsByID[old.id])
        }
        client.workspacePageHandler = { _, _ in SessionsPage(sessions: [old]) }
        let result = try await store.workspaceRuntimeSessionsPage(
            projectID: workspace.id, runtimeProvider: "codex", cursor: nil, limit: 20,
            excludingListableSessionIDs: excluded
        )
        XCTAssertEqual(waited, 1)
        XCTAssertEqual(result.sessions.map(\.id), [old.id])
        XCTAssertEqual(client.requestedWorkspaceCursors, [nil, nil])
        let saved = try await persistedWorkspaceSessionIDs(store)
        XCTAssertTrue(saved.contains(old.id))
    }

    func testCooldownBetweenSubpagesCannotRenewAlreadyFetchedRows() async throws {
        for excludeHead in [false, true] {
            var duringCooldown: (() -> Void)?
            let (store, client, workspace, old) = try await makeGlobalRevocationFixture { duringCooldown?() }
            var waited = 0
            duringCooldown = { [weak store] in
                guard let store else { return }
                waited += 1
                self.settleGlobalRevocation(old.id, in: store)
            }
            var first = true
            client.workspacePageHandler = { [weak store] _, _ in
                guard let store, first else { return SessionsPage(sessions: []) }
                first = false
                let key = store.sessionListBudgetKey(for: workspace)
                store.sessionListCooldownUntilByBudgetKey[key] = store.sessionListNow().addingTimeInterval(1)
                return SessionsPage(sessions: [old], nextCursor: "later", hasMore: true)
            }
            do {
                _ = try await store.workspaceRuntimeSessionsPage(
                    projectID: workspace.id, runtimeProvider: "codex", cursor: nil, limit: 20,
                    excludingListableSessionIDs: excludeHead ? ["head"] : []
                )
                XCTFail("续页等待结束不能让撤权前已拿到的记录重新生效")
            } catch is CancellationError {}
            XCTAssertEqual(waited, 1)
            XCTAssertNil(store.sessionsByID[old.id])
            let after = try await persistedWorkspaceSessionIDs(store)
            XCTAssertEqual(after, ["head"])
        }
    }

    func testDirectPageQueuedBeforeRevocationCanConfirmRowOnceItStarts() async throws {
        let (store, client, workspace, old) = try await makeGlobalRevocationFixture()
        let gate = PreparedConnectionGate()
        client.workspacePageHandler = { _, _ in
            await gate.wait()
            return SessionsPage(sessions: [old])
        }
        func firstPage() async throws -> SessionsPage {
            try await store.workspaceRuntimeSessionsPage(
                projectID: workspace.id, runtimeProvider: "codex", cursor: nil, limit: 20,
                excludingListableSessionIDs: ["head"]
            )
        }
        let previous = Task { try await firstPage() }
        await gate.waitUntilStarted()
        var entered = false
        let fresh = Task { @MainActor in
            entered = true
            return try await firstPage()
        }
        for _ in 0..<100 where !entered { await Task.yield() }
        XCTAssertTrue(entered)
        XCTAssertEqual(client.requestedWorkspaceCursors, [nil, nil])
        settleGlobalRevocation(old.id, in: store)
        client.workspacePageHandler = { _, _ in SessionsPage(sessions: [old]) }
        await gate.release()
        do {
            _ = try await previous.value
            XCTFail("撤权前发出的请求不能恢复旧行")
        } catch is CancellationError {}
        let result = try await fresh.value
        XCTAssertEqual(result.sessions.map(\.id), [old.id])
        XCTAssertEqual(client.requestedWorkspaceCursors, [nil, nil, nil])
        let saved = try await persistedWorkspaceSessionIDs(store)
        XCTAssertTrue(saved.contains(old.id))
    }

    func testGlobalRevocationRejectsLateFirstPageForOwnerAndBothWaiterSizes() async throws {
        let (store, client, workspace, old) = try await makeGlobalRevocationFixture()
        let gate = PreparedConnectionGate()
        client.workspacePageHandler = { _, _ in
            await gate.wait()
            return SessionsPage(sessions: [old])
        }
        func firstPage(_ limit: Int) async throws -> SessionsPage {
            try await store.workspaceRuntimeSessionsPage(
                projectID: workspace.id, runtimeProvider: "codex", cursor: nil, limit: limit
            )
        }
        let owner = Task { try await firstPage(20) }
        await gate.waitUntilStarted()
        client.workspacePageHandler = { _, _ in SessionsPage(sessions: [old]) }
        var started = Set<Int>()
        let waiters = [20, 8].map { limit in
            Task { @MainActor in
                started.insert(limit)
                return try await firstPage(limit)
            }
        }
        for _ in 0..<100 where started.count < waiters.count { await Task.yield() }
        XCTAssertEqual(started.count, waiters.count)
        settleGlobalRevocation(old.id, in: store)
        XCTAssertEqual(client.requestedWorkspaceLimits, [20, 20])
        await gate.release()
        for request in [owner] + waiters {
            do {
                let page = try await request.value
                XCTAssertFalse(page.sessions.contains { $0.id == old.id })
            } catch is CancellationError {}
        }
        XCTAssertNil(store.sessionsByID[old.id])
        let before = try await persistedWorkspaceSessionIDs(store)
        XCTAssertEqual(before, ["head"])

        // 固定时钟，旧页若被写入短缓存，下次查询会少发一次请求。
        let fresh = try await firstPage(8)
        XCTAssertEqual(client.requestedWorkspaceLimits, [20, 20, 8])
        XCTAssertEqual(fresh.sessions.map(\.id), [old.id])
        let after = try await persistedWorkspaceSessionIDs(store)
        XCTAssertTrue(after.contains(old.id))
    }

    func testPostRevocationFirstPageBypassesBlockedEmptyOrUnrelatedResponse() async throws {
        let scenarios = [(20, 20, true), (20, 20, false), (20, 8, true), (20, 8, false), (8, 20, true)]
        for (inFlightLimit, limit, empty) in scenarios {
            let (store, client, workspace, old) = try await makeGlobalRevocationFixture()
            let gate = PreparedConnectionGate()
            let prior = empty ? [] : [cachedWorkspaceRow("kept", in: workspace)]
            client.workspacePageHandler = { _, _ in
                await gate.wait()
                return SessionsPage(sessions: prior)
            }
            let owner = Task {
                try await store.workspaceRuntimeSessionsPage(
                    projectID: workspace.id, runtimeProvider: "codex", cursor: nil, limit: inFlightLimit
                )
            }
            await gate.waitUntilStarted()
            settleGlobalRevocation(old.id, in: store)
            XCTAssertNil(store.sessionsByID[old.id])
            client.workspacePageHandler = { _, _ in SessionsPage(sessions: [old]) }

            // 旧 RPC 尚未结束，新请求应先等它排空，再实发一次，不能命中旧结果或短缓存。
            var started = false
            let incoming = Task { @MainActor in
                started = true
                return try await store.workspaceRuntimeSessionsPage(
                    projectID: workspace.id, runtimeProvider: "codex", cursor: nil, limit: limit
                )
            }
            for _ in 0..<100 where !started { await Task.yield() }
            XCTAssertTrue(started)
            for _ in 0..<30 where client.requestedWorkspaceLimits.count == 2 { await Task.yield() }
            XCTAssertEqual(client.requestedWorkspaceLimits, [20, inFlightLimit])
            await gate.release()
            let previous = await owner.result
            let fresh = try await incoming.value
            XCTAssertEqual(try previous.get().sessions.map(\.id), prior.map(\.id))
            XCTAssertEqual(fresh.sessions.map(\.id), [old.id])
            XCTAssertEqual(client.requestedWorkspaceLimits, [20, inFlightLimit, limit])
            let saved = try await persistedWorkspaceSessionIDs(store)
            XCTAssertTrue(saved.contains(old.id))
        }
    }
}

extension SessionIndexDiskCacheTests {
    func testPreviewQueueKeepsBindingWhenDetailFails() async throws {
        try await checkPreviewQueue(.timeout)
    }

    func testPreviewQueueBindsLiveTurnWithoutConfirmingDirectory() async throws {
        try await checkPreviewQueue(.active)
    }

    func testPreviewQueueWaitsForLiveIndexEvenAfterIdleDetail() async throws {
        try await checkPreviewQueue(.idle)
    }

    func testPreviewQueueRejectsDetailAfterDirectoryRevocation() async throws {
        try await checkPreviewQueue(.directoryRevoked)
    }

    func testPreviewQueueRejectsDetailAfterCredentialRevocation() async throws {
        try await checkPreviewQueue(.accessRevoked)
    }

    private enum PreviewQueueDetail { case timeout, active, idle, directoryRevoked, accessRevoked }

    func testPreviewQueueWaitsWhenConfirmedIndexReportsMissingDirectory() async throws {
        try await checkPreviewQueue(.idle, missingWhenConfirmed: true)
    }

    func testPreviewQueueResumesOnNextListWithoutManualReconciliation() async throws {
        try await checkPreviewQueue(.idle, missingWhenConfirmed: true, automaticRecovery: .page)
    }

    func testPreviewQueueResumesOnNextPushWithoutManualReconciliation() async throws {
        try await checkPreviewQueue(.idle, missingWhenConfirmed: true, automaticRecovery: .push)
    }

    private enum QueueRecoveryEvent { case page, push }

    private func checkPreviewQueue(
        _ detail: PreviewQueueDetail, missingWhenConfirmed: Bool = false, automaticRecovery: QueueRecoveryEvent? = nil
    ) async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "preview-queue")
        let workspace = AgentWorkspace(id: "root", name: "Root", path: "/tmp/root", lastOpenedAt: Date())
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([workspace], profileID: profileID)
        let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let id = "preview"
        XCTAssertTrue(cache.save(profileID: profileID, records: [
            makeCachedRecord(id: id, projectID: workspace.id, status: "running", recencyAt: Date())
        ], capturedAt: Date()))
        let disk = FileQueuedTurnStore(directoryURL: makeTempDirectory())
        let queueProfile = app.notificationRoutingProfileID
        let waiting = QueuedTurnEntry(
            sessionID: id, projectID: workspace.id, payload: CodexAppServerTurnPayload(prompt: "next"),
            clientMessageID: "queued", intent: .standard, expectedTurnID: "prior"
        )
        try disk.save(.init(profileID: queueProfile, queuesBySessionID: [id: [waiting]]))
        let live = cachedWorkspaceRow(id, in: workspace)
        var active = live
        active.status = "running"
        active.activeTurnID = "current"
        weak var subject: SessionStore?
        let client = MockSessionStoreClient(projects: [workspace.project], sessions: [], sessionHandler: { _, _ in
            let store = try XCTUnwrap(subject)
            switch detail {
            case .timeout: throw URLError(.timedOut)
            case .idle: return SessionResponse(session: live)
            case .active: break
            case .directoryRevoked:
                store.commitSelection(projectID: workspace.id, sessionID: id, reason: .userOpen)
                store.markWorkspaceUnavailable(workspace.id)
                store.clearWorkspaceUnavailable(workspace.id)
            case .accessRevoked:
                app.markCredentialsInvalid()
            }
            return SessionResponse(session: active)
        })
        let socket = MockWebSocketClient()
        if detail == .idle { socket.turnDeliveryMode = .sharedServerQueue }
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, queuedTurnStore: disk,
            clientFactory: { client }, webSocketFactory: { socket },
            sessionIndexDiskCache: cache, sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        subject = store
        let preview = try XCTUnwrap(store.sessionsByID[id])
        XCTAssertTrue(store.isCachedPreviewSession(id))
        XCTAssertEqual(preview.status, SessionStatus.idle.rawValue)
        XCTAssertFalse(preview.allowsDirectInput)
        store.queuedSessionSockets[id] = socket
        store.queuedSessionReadyIDs.insert(id)
        await store.reconcilePersistedQueuedTurns()
        // 连接就绪也会尝试派发，共享队列不依赖本地 expectedTurnID。
        store.dispatchNextQueuedRunningTurnIfIdle(sessionID: id)
        XCTAssertEqual(client.requestedSessionIDs, [id])
        XCTAssertTrue(socket.sentTurns.isEmpty)
        let expected = detail == .active ? "current" : "prior"
        let persisted = try disk.load(profileID: queueProfile).queuesBySessionID[id]
        for queue in [store.queuedTurns(sessionID: id), persisted ?? []] {
            XCTAssertEqual(queue.map(\.dispatchState), [.waiting])
            XCTAssertEqual(queue.first?.expectedTurnID, expected)
        }
        if detail == .accessRevoked {
            XCTAssertTrue(app.requiresRePairing)
            XCTAssertNil(store.sessionsByID[id])
            return
        }
        XCTAssertTrue(store.isCachedPreviewSession(id))
        XCTAssertFalse(try XCTUnwrap(store.sessionsByID[id]).allowsDirectInput)
        if detail == .directoryRevoked {
            XCTAssertTrue(try XCTUnwrap(store.sessionsByID[id]).isUnavailableSessionPreview)
            XCTAssertNil(store.sessionIndexConfirmedAtByID[id])
            return
        }
        if missingWhenConfirmed {
            var missing = live
            missing.cwdMissing = true
            store.mergeSessionPage([missing])
            await store.reconcilePersistedQueuedTurns()
            await Task.yield()
            store.dispatchNextQueuedRunningTurnIfIdle(sessionID: id)
            XCTAssertTrue(socket.sentTurns.isEmpty)
            XCTAssertEqual(store.queuedTurns(sessionID: id).first?.dispatchState, .waiting)
        }
        if let automaticRecovery {
            switch automaticRecovery {
            case .page: store.mergeSessionPage([live])
            case .push: store.applyLiveSessionIndexUpdate(live)
            }
            try await waitForSentTurnCount(1, socket: socket)
            store.mergeSessionPage([live])
            await Task.yield()
            XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), [waiting.clientMessageID])
            XCTAssertTrue(store.queuedPreviewRecoveryIDs.isEmpty)
            return
        }
        store.mergeSessionPage([live])
        XCTAssertFalse(store.isCachedPreviewSession(id))
        // 这一分支模拟正常首屏在索引确认后也会同步发起一次对账。
        await store.reconcilePersistedQueuedTurns()
        await Task.yield()
        XCTAssertTrue(store.queuedPreviewRecoveryIDs.isEmpty)
        XCTAssertEqual(client.requestedSessionIDs, [id])
        XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), [waiting.clientMessageID])
        await store.sessionIndexDiskCachePersistTask?.value
    }
}

extension SessionIndexDiskCacheTests {
    func testHostLimitSurvivesMissingCorruptAndReplacedManifests() throws {
        let directory = makeTempDirectory()
        let cache = SessionIndexDiskCache(directoryURL: directory, configuration: .init(maxRetainedHosts: 1))
        let manifest = directory.appendingPathComponent(SessionIndexDiskCache.manifestFileName)
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let rows = [makeCachedRecord(id: "row", projectID: "ws", recencyAt: now)]
        var previous = String(repeating: "x", count: 160)
        XCTAssertTrue(cache.save(profileID: previous, records: rows, capturedAt: now))
        let original = try Data(contentsOf: manifest)
        let replacements: [Data?] = [nil, Data("{".utf8), Data(repeating: 0x20, count: 128 * 1_024), original]

        for (index, replacement) in replacements.enumerated() {
            if let replacement {
                try replacement.write(to: manifest, options: .atomic)
            } else {
                try FileManager.default.removeItem(at: manifest)
            }
            let id = "next-\(index)"
            let date = now.addingTimeInterval(TimeInterval(index + 1))
            XCTAssertTrue(cache.save(profileID: id, records: rows, capturedAt: date))
            XCTAssertFalse(FileManager.default.fileExists(atPath: cache.snapshotFileURL(for: previous).path))
            XCTAssertNotNil(cache.load(profileID: id, now: date))
            previous = id
        }
    }

    func testColdReadReconcilesInterruptedHostAdditionAndPreservesKnownLRU() throws {
        let directory = makeTempDirectory()
        let config = SessionIndexDiskCache.Configuration(maxRetainedHosts: 2)
        let cache = SessionIndexDiskCache(directoryURL: directory, configuration: config)
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let rows = [makeCachedRecord(id: "row", projectID: "ws", recencyAt: now)]
        XCTAssertTrue(cache.save(profileID: "a", records: rows, capturedAt: now))
        XCTAssertTrue(cache.save(profileID: "b", records: rows, capturedAt: now.addingTimeInterval(1)))
        XCTAssertNotNil(cache.load(profileID: "a", now: now.addingTimeInterval(2)))

        // 复现写完 C 的原子快照、尚未裁剪及替换 A/B 清单时进程退出。
        let staged = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        XCTAssertTrue(staged.save(profileID: "c", records: rows, capturedAt: now.addingTimeInterval(3)))
        try FileManager.default.copyItem(at: staged.snapshotFileURL(for: "c"), to: cache.snapshotFileURL(for: "c"))

        let restarted = SessionIndexDiskCache(directoryURL: directory, configuration: config)
        XCTAssertNotNil(restarted.load(profileID: "c", now: now.addingTimeInterval(4)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: restarted.snapshotFileURL(for: "b").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: restarted.snapshotFileURL(for: "a").path))
        XCTAssertTrue(restarted.save(profileID: "d", records: rows, capturedAt: now.addingTimeInterval(5)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: restarted.snapshotFileURL(for: "a").path))
        XCTAssertNotNil(restarted.load(profileID: "c", now: now.addingTimeInterval(6)))
        XCTAssertNotNil(restarted.load(profileID: "d", now: now.addingTimeInterval(6)))
    }

    func testFailedManifestWriteIsReconciledEvenIfOldManifestReturns() throws {
        let directory = makeTempDirectory()
        let cache = SessionIndexDiskCache(directoryURL: directory, configuration: .init(maxRetainedHosts: 1))
        let manifest = directory.appendingPathComponent(SessionIndexDiskCache.manifestFileName)
        let oldManifest = directory.appendingPathComponent("original")
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let rows = [makeCachedRecord(id: "row", projectID: "ws", recencyAt: now)]
        XCTAssertTrue(cache.save(profileID: "a", records: rows, capturedAt: now))
        try FileManager.default.moveItem(at: manifest, to: oldManifest)
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: false)
        XCTAssertTrue(cache.save(profileID: "b", records: rows, capturedAt: now.addingTimeInterval(1)))
        try FileManager.default.removeItem(at: manifest)
        try FileManager.default.moveItem(at: oldManifest, to: manifest)

        XCTAssertTrue(cache.save(profileID: "c", records: rows, capturedAt: now.addingTimeInterval(2)))
        for id in ["a", "b"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: cache.snapshotFileURL(for: id).path))
        }
        XCTAssertNotNil(cache.load(profileID: "c", now: now.addingTimeInterval(3)))
    }

    func testReconciliationIgnoresUntrustedPathsAndFilesWithoutMatchingSnapshotOwnership() throws {
        let directory = makeTempDirectory()
        let cache = SessionIndexDiskCache(directoryURL: directory, configuration: .init(maxRetainedHosts: 1))
        let manifest = directory.appendingPathComponent(SessionIndexDiskCache.manifestFileName)
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let rows = [makeCachedRecord(id: "row", projectID: "ws", recencyAt: now)]
        XCTAssertTrue(cache.save(profileID: "old", records: rows, capturedAt: now))
        let unrelated = directory.appendingPathComponent("unrelated.json")
        let mismatched = cache.snapshotFileURL(for: "wrong-owner")
        let folder = cache.snapshotFileURL(for: "folder")
        let link = cache.snapshotFileURL(for: "link")
        let original = try Data(contentsOf: cache.snapshotFileURL(for: "old"))
        try original.write(to: unrelated)
        try original.write(to: mismatched)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: unrelated)
        var entries: [String: Any] = [:]
        for file in [unrelated, mismatched, folder, link] {
            let key = file.deletingPathExtension().lastPathComponent
            entries[key] = ["fileName": file.lastPathComponent, "lastAccessedAt": 0, "capturedAt": 0]
        }
        try JSONSerialization.data(withJSONObject: [
            "schemaVersion": SessionIndexDiskCacheSnapshot.currentSchemaVersion, "hostsByKey": entries
        ]).write(to: manifest, options: .atomic)

        XCTAssertTrue(cache.save(profileID: "new", records: rows, capturedAt: now.addingTimeInterval(1)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.snapshotFileURL(for: "old").path))
        XCTAssertEqual(try Data(contentsOf: unrelated), original)
        XCTAssertEqual(try Data(contentsOf: mismatched), original)
        XCTAssertTrue(try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true)
        XCTAssertTrue(try link.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true)
    }

    func testInterruptedHostReplacementRecoversFreshCaptureBeforeNewEviction() throws {
        let directory = makeTempDirectory()
        let config = SessionIndexDiskCache.Configuration(maxRetainedHosts: 2)
        let original = SessionIndexDiskCache(directoryURL: directory, configuration: config)
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let rows = [makeCachedRecord(id: "row", projectID: "ws", recencyAt: now)]
        XCTAssertTrue(original.save(profileID: "a", records: rows, capturedAt: now))
        XCTAssertTrue(original.save(profileID: "b", records: rows, capturedAt: now.addingTimeInterval(1)))

        let staged = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let replacement = now.addingTimeInterval(2)
        XCTAssertTrue(staged.save(profileID: "a", records: rows, capturedAt: replacement))
        let data = try Data(contentsOf: staged.snapshotFileURL(for: "a"))
        try data.write(to: original.snapshotFileURL(for: "a"), options: .atomic)

        let restarted = SessionIndexDiskCache(directoryURL: directory, configuration: config)
        let date = now.addingTimeInterval(3)
        XCTAssertTrue(restarted.save(profileID: "c", records: rows, capturedAt: date))
        XCTAssertEqual(restarted.load(profileID: "a", now: date)?.capturedAt, replacement)
        XCTAssertNil(restarted.load(profileID: "b", now: date))
        XCTAssertNotNil(restarted.load(profileID: "c", now: date))
    }

    func testHealthyHostReadsAndWritesDoNotRepeatedlyScanDirectory() throws {
        final class CountingFileManager: FileManager {
            private(set) var scans = 0

            override func contentsOfDirectory(
                at url: URL, includingPropertiesForKeys keys: [URLResourceKey]?,
                options mask: DirectoryEnumerationOptions = []
            ) throws -> [URL] {
                scans += 1
                return try super.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: mask)
            }
        }

        let files = CountingFileManager()
        let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory(), fileManager: files)
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let rows = [makeCachedRecord(id: "row", projectID: "ws", recencyAt: now)]
        for _ in 0..<5 {
            XCTAssertNil(cache.load(profileID: "absent", now: now))
        }
        XCTAssertTrue(cache.save(profileID: "a", records: rows, capturedAt: now))
        XCTAssertLessThanOrEqual(files.scans, 1)
        let initialScans = files.scans
        for index in 1...5 {
            let date = now.addingTimeInterval(TimeInterval(index))
            XCTAssertTrue(cache.save(profileID: "b", records: rows, capturedAt: date))
            XCTAssertNotNil(cache.load(profileID: "a", now: date))
            XCTAssertNil(cache.load(profileID: "absent", now: date))
        }
        XCTAssertEqual(files.scans, initialScans)
    }
}
