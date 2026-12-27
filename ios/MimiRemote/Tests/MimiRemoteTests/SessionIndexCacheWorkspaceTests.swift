import Foundation
import XCTest
@testable import MimiRemote

extension SessionIndexDiskCacheTests {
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

    private enum BeforeDirectory {
        case unrelated, creation, global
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
        case list, tap, notification, live, foreignPush
    }

    func testInvalidSelectedPreviewStaysReadOnlyWithoutReenteringListsOrDisk() async throws {
        for next in [NextAction.list, .tap, .notification] {
            try await invalidateSelectedPreview(next: next)
        }
    }

    func testForeignPushCannotReopenOrPersistInvalidSelectedPreview() async throws {
        try await invalidateSelectedPreview(next: .foreignPush)
    }

    func testARealPageCanReplaceInvalidSelectedPreview() async throws {
        try await invalidateSelectedPreview(next: .live)
    }

    private func invalidateSelectedPreview(next: NextAction) async throws {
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
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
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
        store.markWorkspaceUnavailable(stale.id)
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
        case .foreignPush:
            var incoming = cachedWorkspaceRow(preview.id, in: other)
            incoming.canAcceptDirectInput = true
            store.applyLiveSessionIndexUpdate(incoming)
            // 仅推送状态也无法重新确认已撤销的目录，需等待有效的联机会话行。
            store.applyLiveSessionIndexUpdate(cachedWorkspaceRow(preview.id, in: stale))
            await store.sessionIndexDiskCachePersistTask?.value
            XCTAssertTrue(store.isCachedPreviewSession(preview.id))
            XCTAssertTrue(try XCTUnwrap(store.selectedSession).isUnavailableSessionPreview)
            XCTAssertFalse(try XCTUnwrap(store.selectedSession).allowsDirectInput)
            XCTAssertNil(store.sessionIndexConfirmedAtByID[preview.id])
            XCTAssertEqual(store.sessionLibrarySessions.map(\.id), [live.id])
            XCTAssertNil(store.sessionForExplicitSelection(preview))
            XCTAssertEqual(disk.load(profileID: profileID, now: Date())?.sessions.map(\.id), [live.id])
            store.returnToSessionList()
        case .live:
            store.mergeSessionPage([cachedWorkspaceRow(preview.id, in: stale)])
            XCTAssertFalse(store.isCachedPreviewSession(preview.id))
            XCTAssertEqual(store.sessionLibrarySessions.count, 2)
            XCTAssertNotNil(store.sessionForExplicitSelection(preview))
            store.returnToSessionList()
            XCTAssertNotNil(store.sessionsByID[preview.id])
            await store.sessionIndexDiskCachePersistTask?.value
            XCTAssertEqual(disk.load(profileID: profileID, now: Date())?.sessions.count, 2)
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
