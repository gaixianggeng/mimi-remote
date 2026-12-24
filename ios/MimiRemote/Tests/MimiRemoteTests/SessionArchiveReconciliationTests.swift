import SwiftUI
import XCTest
@testable import MimiRemote

@MainActor
final class SessionArchiveReconciliationTests: XCTestCase {
    func testWorkspaceRefreshRestoresPersistedArchiveWithoutChangingOtherPreferences() async throws {
        let f = try await fixture()
        let otherWorkspace = AgentWorkspace(project: makeProject(id: "other-workspace"))
        f.store.recentWorkspaces.append(otherWorkspace)
        let hidden = makeSession(id: "still-archived", projectID: f.project.id, title: "仍归档", status: "history", source: "codex")
        let pinned = makeSession(id: "pinned", projectID: f.project.id, title: "置顶", status: "history", source: "codex")
        f.store.toggleSessionArchived(hidden)
        f.store.toggleSessionPinned(pinned)
        f.store.sessionWorkspaceIDs = [f.project.id]
        f.store.saveSessionListPreferences()

        // 重建 Store，验证修复同样适用于已落盘的旧标记，而非只修改当前内存。
        let reloaded = makeStore(appStore: f.appStore, client: f.client, preferences: f.preferences, project: f.project, additionalWorkspace: otherWorkspace)
        XCTAssertEqual(reloaded.sessionWorkspaceIDs, [f.project.id], "刷新前先确认工作区筛选夹具有效")
        let page = try await refresh(reloaded, project: f.project)
        XCTAssertEqual(page.sessions.map(\.id), [f.session.id])
        XCTAssertEqual(reloaded.sessionLibrarySessions.map(\.id), [f.session.id])
        XCTAssertFalse(reloaded.isSessionArchived(f.session.id))
        let saved = f.preferences.load(profileID: f.appStore.notificationRoutingProfileID)
        XCTAssertEqual(saved.archivedSessionIDs, [hidden.id])
        XCTAssertEqual(saved.pinnedSessionIDs, [pinned.id])
        XCTAssertEqual(saved.sessionWorkspaceIDs, [f.project.id])
        let restarted = makeStore(appStore: f.appStore, client: f.client, preferences: f.preferences, project: f.project, additionalWorkspace: otherWorkspace)
        XCTAssertFalse(restarted.isSessionArchived(f.session.id))
        XCTAssertEqual(f.client.workspaceConsistencies, [.authoritative])
    }

    func testRestoredRowCountsTowardPresentationWindowWithoutExtraPage() async throws {
        let f = try await fixture()
        f.client.page = SessionsPage(sessions: [f.session], nextCursor: "next", hasMore: true)
        let page = try await refresh(f.store, project: f.project, limit: 1)
        XCTAssertEqual(page.sessions.map(\.id), [f.session.id])
        XCTAssertEqual(f.client.workspaceConsistencies.count, 1, "恢复后的行应直接计入展示窗口，不能多发补页请求")
        XCTAssertEqual(page.nextCursor, "next")
    }

    func testAuthoritativeLibraryRefreshRestoresGlobalAndDirectoryResults() async throws {
        for globalOnly in [true, false] {
            let f = try await fixture()
            f.client.globalPage = globalOnly ? SessionsPage(sessions: [f.session]) : SessionsPage(sessions: [])
            if globalOnly { f.store.recentWorkspaces = [] }
            await f.store.refreshSessionLibraryIndex(authoritative: true)
            XCTAssertFalse(f.store.isSessionArchived(f.session.id))
            XCTAssertTrue(f.store.sessionLibrarySessions.contains { $0.id == f.session.id })
            XCTAssertFalse(f.preferences.load(profileID: f.appStore.notificationRoutingProfileID).archivedSessionIDs.contains(f.session.id))
        }
    }

    func testWeakListsDoNotClearArchivePreferences() async throws {
        let f = try await fixture()
        let workspace = try XCTUnwrap(f.store.workspacesByID[f.project.id])
        _ = try await f.store.sessionListFirstPage(
            workspace: workspace, limit: 20, reuseRecent: false,
            consistency: .fastIndexed, source: .libraryIndex
        )
        f.client.globalPage = SessionsPage(sessions: [f.session])
        await f.store.refreshSessionLibraryIndex(authoritative: false)
        assertArchived(f)
    }

    func testMissingRowsAndFailedRequestsDoNotRestoreArchives() async throws {
        let f = try await fixture()
        f.client.page = SessionsPage(sessions: [])
        _ = try await refresh(f.store, project: f.project)
        assertArchived(f)
        f.client.pageHandler = { throw MockError.unimplemented }
        do {
            // 手动强制刷新（restartFromFirst: true）绕过 2s 首屏短缓存，验证网络失败必须继续上抛。
            _ = try await refresh(f.store, project: f.project, restartFromFirst: true)
            XCTFail("请求失败必须继续上抛")
        } catch {}
        assertArchived(f)
    }

    func testSharedOldResponseCannotUndoArchiveStartedAfterRequest() async throws {
        let f = try await fixture()
        let gate = ArchiveReconciliationGate<SessionsPage>()
        f.client.pageHandler = { try await gate.response() }
        let first = Task { try await self.refresh(f.store, project: f.project) }
        await gate.waitUntilRequested()
        // 第一条请求仍在途中：本机先恢复再归档，之后第二个刷新加入同一条旧请求。
        let unarchived = await f.store.setSessionArchivedRemote(f.session, archived: false)
        let archived = await f.store.setSessionArchivedRemote(f.session, archived: true)
        XCTAssertTrue(unarchived && archived)
        var secondStarted = false
        let second = Task {
            secondStarted = true
            return try await self.refresh(f.store, project: f.project)
        }
        while !secondStarted { await Task.yield() }
        await gate.resolve(SessionsPage(sessions: [f.session]))
        let firstPage = try await first.value
        let secondPage = try await second.value
        XCTAssertTrue(firstPage.sessions.isEmpty)
        XCTAssertTrue(secondPage.sessions.isEmpty)
        XCTAssertEqual(f.client.workspaceConsistencies.count, 1)
        assertArchived(f)
    }

    func testArchiveAlreadyPendingAtRequestStartRemainsProtectedAfterSuccess() async throws {
        let f = try await fixture(archived: false)
        let archiveGate = ArchiveReconciliationGate<Bool>()
        let pageGate = ArchiveReconciliationGate<SessionsPage>()
        f.client.archiveHandler = { _ = try await archiveGate.response() }
        let archive = Task { await f.store.setSessionArchivedRemote(f.session, archived: true) }
        await archiveGate.waitUntilRequested()
        f.client.pageHandler = { try await pageGate.response() }
        let refreshTask = Task { try await self.refresh(f.store, project: f.project) }
        await pageGate.waitUntilRequested()
        await archiveGate.resolve(true)
        let didArchive = await archive.value
        XCTAssertTrue(didArchive)
        await pageGate.resolve(SessionsPage(sessions: [f.session]))
        let page = try await refreshTask.value
        XCTAssertTrue(page.sessions.isEmpty)
        assertArchived(f)
    }

    func testGlobalResponseCannotUndoNewArchive() async throws {
        let f = try await fixture()
        f.store.recentWorkspaces = []
        let gate = ArchiveReconciliationGate<SessionsPage>()
        f.client.globalHandler = { try await gate.response() }
        let refreshTask = Task { await f.store.refreshSessionLibraryIndex(authoritative: true) }
        await gate.waitUntilRequested()
        _ = await f.store.setSessionArchivedRemote(f.session, archived: false)
        _ = await f.store.setSessionArchivedRemote(f.session, archived: true)
        await gate.resolve(SessionsPage(sessions: [f.session]))
        await refreshTask.value
        assertArchived(f)
    }

    func testLateResponseAfterHostSwitchDoesNotChangeEitherProfile() async throws {
        let f = try await fixture()
        let oldProfileID = f.appStore.notificationRoutingProfileID
        let gate = ArchiveReconciliationGate<SessionsPage>()
        f.client.pageHandler = { try await gate.response() }
        let request = Task { try await self.refresh(f.store, project: f.project) }
        await gate.waitUntilRequested()
        _ = try await f.appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://100.64.0.20:8787", token: "test-token",
            profileTarget: .newProfile(id: "other-mac", displayName: "Other Mac"), installationID: "other-installation"
        ))
        f.preferences.save(SessionListPreferences(archivedSessionIDs: [f.session.id]), profileID: "other-mac")
        f.store.reloadSessionListPreferences()
        await gate.resolve(SessionsPage(sessions: [f.session]))
        do {
            _ = try await request.value
            XCTFail("旧 Host 的刷新必须失效")
        } catch is CancellationError {} catch { XCTFail("非预期错误：\(error)") }
        XCTAssertTrue(f.preferences.load(profileID: oldProfileID).archivedSessionIDs.contains(f.session.id))
        assertArchived(f)
    }

    private struct Fixture {
        let project: AgentProject
        let session: AgentSession
        let client: ArchiveReconciliationClient
        let appStore: AppStore
        let preferences: SessionListPreferenceStore
        let store: SessionStore
    }

    private func fixture(archived: Bool = true) async throws -> Fixture {
        let project = makeProject(id: "archive-reconciliation")
        let session = makeSession(
            id: "restored-history", projectID: project.id, title: "外部恢复的会话",
            status: "history", source: "codex", runtimeProvider: "codex"
        )
        let client = ArchiveReconciliationClient(project: project, page: SessionsPage(sessions: [session]))
        let appStore = makeIsolatedAppStore()
        let suiteName = "ArchiveReconciliation.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        let preferences = SessionListPreferenceStore(defaults: defaults)
        let store = makeStore(appStore: appStore, client: client, preferences: preferences, project: project)
        store.sessions = [session]
        if archived {
            let didArchive = await store.setSessionArchivedRemote(session, archived: true)
            XCTAssertTrue(didArchive)
        }
        return Fixture(project: project, session: session, client: client, appStore: appStore, preferences: preferences, store: store)
    }

    private func makeStore(
        appStore: AppStore, client: ArchiveReconciliationClient,
        preferences: SessionListPreferenceStore, project: AgentProject,
        additionalWorkspace: AgentWorkspace? = nil
    ) -> SessionStore {
        let store = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
            sessionListPreferenceStore: preferences, clientFactory: { client }
        )
        store.projects = [project]
        // 必须一次提交完整目录集；先设一个再追加，会把已选的单目录暂时归一成全选。
        store.recentWorkspaces = [AgentWorkspace(project: project)] + (additionalWorkspace.map { [$0] } ?? [])
        store.selectedSessionID = nil
        store.reloadSessionListPreferences()
        return store
    }

    private func refresh(
        _ store: SessionStore,
        project: AgentProject,
        limit: Int = 20,
        restartFromFirst: Bool = false
    ) async throws -> SessionsPage {
        try await store.workspaceRuntimeSessionsPage(
            projectID: project.id,
            runtimeProvider: "codex",
            cursor: nil,
            limit: limit,
            restartFromFirst: restartFromFirst
        )
    }

    private func assertArchived(_ f: Fixture, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(f.store.isSessionArchived(f.session.id), file: file, line: line)
        XCTAssertTrue(f.preferences.load(profileID: f.appStore.notificationRoutingProfileID).archivedSessionIDs.contains(f.session.id), file: file, line: line)
        XCTAssertFalse(f.store.sessionLibrarySessions.contains { $0.id == f.session.id }, file: file, line: line)
    }
}

private final class ArchiveReconciliationClient: SessionStoreAPIClient {
    let project: AgentProject
    var page: SessionsPage
    var globalPage = SessionsPage(sessions: [])
    var pageHandler: (() async throws -> SessionsPage)?
    var globalHandler: (() async throws -> SessionsPage)?
    var archiveHandler: (() async throws -> Void)?
    var workspaceConsistencies: [SessionListConsistency] = []

    init(project: AgentProject, page: SessionsPage) {
        self.project = project
        self.page = page
    }

    func projects() async throws -> [AgentProject] { [project] }
    func sessions(projectID: String?, cursor: String?, limit: Int?) async throws -> [AgentSession] { page.sessions }
    func sessionsPage(workspace: AgentWorkspace, cursor: String?, limit: Int?, consistency: SessionListConsistency) async throws -> SessionsPage {
        workspaceConsistencies.append(consistency)
        if let pageHandler { return try await pageHandler() }
        return page
    }
    func controlledGlobalSessionsPage(runtimeProvider: String, cursor: String?, limit: Int?) async throws -> SessionsPage {
        guard runtimeProvider == "codex" else { return SessionsPage(sessions: []) }
        if let globalHandler { return try await globalHandler() }
        return globalPage
    }
    func setSessionArchived(id: String, archived: Bool) async throws { try await archiveHandler?() }
    func session(id: String, afterSeq: EventSequence?) async throws -> SessionResponse { throw MockError.unimplemented }
    func createSession(_ payload: CreateSessionRequest) async throws -> CreateSessionResponse { throw MockError.unimplemented }
    func stopSession(id: String) async throws { throw MockError.unimplemented }
    func messages(sessionID: String, before: String?, limit: Int?) async throws -> [CodexHistoryMessage] { [] }
}

private actor ArchiveReconciliationGate<Value> {
    private var continuation: CheckedContinuation<Value, Error>?
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func response() async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            waiters.forEach { $0.resume() }
            waiters.removeAll()
        }
    }

    func waitUntilRequested() async {
        guard continuation == nil else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func resolve(_ value: Value) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}

@MainActor
extension SessionArchiveReconciliationTests {
    private func makeSharedActionsStore(
        project: AgentProject,
        sessions: [AgentSession],
        client: ArchiveReconciliationClient? = nil,
        reminderScheduler: FakeSessionReminderScheduler = FakeSessionReminderScheduler()
    ) throws -> (store: SessionStore, client: ArchiveReconciliationClient, scheduler: FakeSessionReminderScheduler) {
        let appStore = makeIsolatedAppStore()
        let suiteName = "SessionRowSharedActions.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        let preferences = SessionListPreferenceStore(defaults: defaults)
        let readStateStore = SessionHistoryReadStateStore(defaults: defaults)
        let resolvedClient = client ?? ArchiveReconciliationClient(
            project: project,
            page: SessionsPage(sessions: sessions)
        )
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            sessionListPreferenceStore: preferences,
            sessionHistoryReadStateStore: readStateStore,
            sessionReminderStore: makeSessionReminderStore(),
            sessionReminderScheduler: reminderScheduler,
            clientFactory: { resolvedClient }
        )
        store.projects = [project]
        store.recentWorkspaces = [AgentWorkspace(project: project)]
        store.sessions = sessions
        store.selectedSessionID = nil
        store.reloadSessionListPreferences()
        return (store, resolvedClient, reminderScheduler)
    }

    func testSharedRowActionSnapshotCapturesCapabilitiesAndVoiceOverActions() throws {
        let project = makeProject(id: "shared-actions-project")
        let codexSession = makeSession(
            id: "codex-row",
            projectID: project.id,
            title: "Codex 行",
            status: "history",
            source: "codex",
            runtimeProvider: "codex"
        )
        let deepSeekSession = makeSession(
            id: "deepseek-row",
            projectID: project.id,
            title: "DeepSeek 行",
            status: "history",
            source: "deepseek",
            runtimeProvider: "deepseek"
        )
        let (store, _, _) = try makeSharedActionsStore(
            project: project,
            sessions: [codexSession, deepSeekSession]
        )
        store.toggleSessionPinned(codexSession)
        store.markHistorySessionUnread(codexSession.id)

        let codexState = SessionRowActionState(session: codexSession, sessionStore: store)
        XCTAssertTrue(codexState.isPinned)
        XCTAssertFalse(codexState.isArchived)
        XCTAssertTrue(codexState.isUnread)
        XCTAssertTrue(codexState.canChangePinState)
        XCTAssertTrue(codexState.canChangeReadState)
        XCTAssertTrue(codexState.supportsArchive)
        XCTAssertTrue(codexState.canChangeArchiveState)
        XCTAssertEqual(
            codexState.accessibilityActions,
            [
                SessionRowAccessibilityAction(
                    title: codexState.pinTitle,
                    isDisabled: false,
                    action: .togglePinned(codexSession)
                ),
                SessionRowAccessibilityAction(
                    title: codexState.readTitle,
                    isDisabled: false,
                    action: .toggleReadState(codexSession)
                ),
                SessionRowAccessibilityAction(
                    title: codexState.archiveTitle,
                    isDisabled: false,
                    action: .toggleArchived(codexSession)
                ),
            ]
        )

        let deepSeekState = SessionRowActionState(session: deepSeekSession, sessionStore: store)
        XCTAssertFalse(deepSeekState.supportsArchive)
        XCTAssertFalse(deepSeekState.canChangeArchiveState)
        XCTAssertEqual(
            deepSeekState.accessibilityActions.map(\.action),
            [.togglePinned(deepSeekSession), .toggleReadState(deepSeekSession)]
        )

        let archivedSnapshot = SessionRowActionState(
            session: codexSession,
            isPinned: false,
            isArchived: true,
            canChangeReadState: true
        )
        XCTAssertFalse(archivedSnapshot.canChangePinState)
        XCTAssertEqual(archivedSnapshot.accessibilityActions.first?.isDisabled, true)
    }

    func testSharedRowActionDispatcherRoutesSheetAndMutatesTargetSessionOnly() async throws {
        let project = makeProject(id: "shared-dispatch-project")
        let rowA = makeSession(
            id: "row-a",
            projectID: project.id,
            title: "会话 A",
            status: "history",
            source: "codex",
            runtimeProvider: "codex"
        )
        let rowB = makeSession(
            id: "row-b",
            projectID: project.id,
            title: "会话 B",
            status: "history",
            source: "codex",
            runtimeProvider: "codex"
        )
        let archiveGate = ArchiveReconciliationGate<Void>()
        let client = ArchiveReconciliationClient(
            project: project,
            page: SessionsPage(sessions: [rowA, rowB])
        )
        client.archiveHandler = {
            try await archiveGate.response()
        }
        let (store, _, scheduler) = try makeSharedActionsStore(
            project: project,
            sessions: [rowA, rowB],
            client: client
        )

        var sharedPresentation: SessionActionPresentation?
        let dispatch: (SessionRowAction) -> Void = { action in
            SessionRowActionDispatcher.perform(action, in: store) { destination in
                sharedPresentation = destination
            }
        }

        // 1. 共享 Sheet 精准绑定目标行归属（Rename -> rowA, Review -> rowB）
        let hostScope = store.appStore.activeHostScope
        let rename = SessionActionPresentation.rename(rowA, hostScope: hostScope)
        dispatch(.presentSheet(rename))
        XCTAssertEqual(sharedPresentation, rename)
        XCTAssertEqual(sharedPresentation?.id, .rename(HostSessionLease(hostScope: hostScope, sessionID: rowA.id)))

        let review = SessionActionPresentation.review(rowB, hostScope: hostScope)
        dispatch(.presentSheet(review))
        XCTAssertEqual(sharedPresentation, review)
        XCTAssertEqual(sharedPresentation?.id, .review(HostSessionLease(hostScope: hostScope, sessionID: rowB.id)))

        // 2. 置顶仅作用于目标行
        dispatch(.togglePinned(rowA))
        XCTAssertTrue(store.isSessionPinned(rowA.id))
        XCTAssertFalse(store.isSessionPinned(rowB.id))
        dispatch(.togglePinned(rowA))
        XCTAssertFalse(store.isSessionPinned(rowA.id))

        // 3. 已读/未读仅作用于目标行
        dispatch(.toggleReadState(rowB))
        XCTAssertTrue(store.isHistorySessionUnread(rowB))
        XCTAssertFalse(store.isHistorySessionUnread(rowA))
        dispatch(.toggleReadState(rowB))
        XCTAssertFalse(store.isHistorySessionUnread(rowB))

        // 4. 提醒创建与清除仅作用于目标行
        dispatch(.scheduleReminder(rowA, after: 30 * 60))
        for _ in 0..<50 {
            if store.sessionReminder(for: rowA.id) != nil && !scheduler.scheduled.isEmpty {
                break
            }
            await Task.yield()
        }
        XCTAssertEqual(store.sessionReminder(for: rowA.id)?.sessionID, rowA.id)
        XCTAssertNil(store.sessionReminder(for: rowB.id))
        XCTAssertEqual(scheduler.scheduled.map(\.sessionID), [rowA.id])

        dispatch(.clearReminder(rowA))
        XCTAssertNil(store.sessionReminder(for: rowA.id))

        // 5. 异步归档仅作用于目标行且在途期间保持 pending 守卫
        dispatch(.toggleArchived(rowA))
        await archiveGate.waitUntilRequested()
        let pendingSnapshot = SessionRowActionState(session: rowA, sessionStore: store)
        XCTAssertTrue(pendingSnapshot.isArchiveMutationPending)
        XCTAssertFalse(pendingSnapshot.canChangeArchiveState)
        XCTAssertFalse(pendingSnapshot.canChangePinState)
        await archiveGate.resolve(())
        for _ in 0..<50 {
            if store.isSessionArchived(rowA.id) { break }
            await Task.yield()
        }
        XCTAssertTrue(store.isSessionArchived(rowA.id))
        XCTAssertFalse(store.isSessionArchived(rowB.id))
    }

    func testSharedRowModifiersDoNotRetainEnvironmentSessionStoreOrPerRowSheet() {
        let session = makeSession(
            id: "mirror-row",
            projectID: "mirror-project",
            title: "结构守卫",
            status: "history",
            source: "codex",
            runtimeProvider: "codex"
        )
        let state = SessionRowActionState(session: session)
        let hostScope = HostScope(profileID: "mirror-profile", installationID: "mirror-installation", generation: 1)
        let rowModifier = SessionRowSharedActionsModifier(state: state, hostScope: hostScope, onAction: { _ in })
        let menuBody = SessionActionMenuBody(state: state, hostScope: hostScope, onAction: { _ in })
        let tokens = ThemeStore().tokens(for: .light)
        let swipeModifier = SessionRowSharedSwipeActionsModifier(
            state: state,
            tokens: tokens,
            onAction: { _ in }
        )

        for subject in [rowModifier as Any, menuBody as Any, swipeModifier as Any] {
            let childTypeNames = Mirror(reflecting: subject).children.map {
                String(describing: type(of: $0.value))
            }
            XCTAssertFalse(
                childTypeNames.contains { $0.contains("EnvironmentObject<SessionStore>") },
                "行级共享动作修饰符不得再订阅 @EnvironmentObject SessionStore: \(childTypeNames)"
            )
            XCTAssertFalse(
                childTypeNames.contains { $0.contains("EnvironmentObject<ThemeStore>") },
                "行级共享动作修饰符不得订阅 @EnvironmentObject ThemeStore: \(childTypeNames)"
            )
            XCTAssertFalse(
                childTypeNames.contains { $0.contains("State<Optional<SessionActionPresentation>>") },
                "行级共享动作修饰符不得再持有每行独立 @State SessionActionPresentation: \(childTypeNames)"
            )
        }

        let rowModifierChildTypes = Mirror(reflecting: rowModifier).children.map {
            String(describing: type(of: $0.value))
        }
        XCTAssertFalse(
            rowModifierChildTypes.contains { $0.contains("Environment<") },
            "SessionRowSharedActionsModifier 应把色系读取延迟到长按 preview 卡片内，避免每行额外环境订阅: \(rowModifierChildTypes)"
        )
    }

    func testContextMenuPreviewStyleResolvesDistinctLightAndDarkElevationAndClampsWidth() {
        let lightStyle = SessionRowContextMenuPreviewStyle.resolve(colorScheme: .light)
        let darkStyle = SessionRowContextMenuPreviewStyle.resolve(colorScheme: .dark)

        XCTAssertEqual(SessionRowContextMenuPreviewStyle.cornerRadius, 16)
        XCTAssertEqual(SessionRowContextMenuPreviewStyle.horizontalPadding, 16)
        XCTAssertEqual(SessionRowContextMenuPreviewStyle.verticalPadding, 14)
        XCTAssertEqual(SessionRowContextMenuPreviewStyle.minHeight, 56)
        XCTAssertNotEqual(lightStyle, darkStyle)
        XCTAssertNotEqual(lightStyle.backgroundColor, darkStyle.backgroundColor)
        XCTAssertNotEqual(lightStyle.borderColor, darkStyle.borderColor)
        XCTAssertNotEqual(lightStyle.primaryTextColor, darkStyle.primaryTextColor)
        XCTAssertGreaterThan(lightStyle.borderWidth, 0)
        XCTAssertGreaterThan(darkStyle.borderWidth, 0)

        let gruvboxLight = SessionRowContextMenuPreviewStyle.resolve(
            colorScheme: .light,
            preset: .gruvbox
        )
        let increasedLight = SessionRowContextMenuPreviewStyle.resolve(
            colorScheme: .light,
            preset: .codex,
            colorSchemeContrast: .increased
        )
        XCTAssertNotEqual(lightStyle.backgroundColor, gruvboxLight.backgroundColor)
        XCTAssertGreaterThan(increasedLight.borderWidth, lightStyle.borderWidth)
        XCTAssertNotEqual(increasedLight.borderColor, lightStyle.borderColor)

        XCTAssertEqual(SessionRowContextMenuPreviewStyle.resolvedPreviewWidth(windowWidth: 260), 280)
        XCTAssertEqual(SessionRowContextMenuPreviewStyle.resolvedPreviewWidth(windowWidth: 320), 288)
        XCTAssertEqual(SessionRowContextMenuPreviewStyle.resolvedPreviewWidth(windowWidth: 393), 361)
        XCTAssertEqual(SessionRowContextMenuPreviewStyle.resolvedPreviewWidth(windowWidth: 430), 398)
        XCTAssertEqual(SessionRowContextMenuPreviewStyle.resolvedPreviewWidth(windowWidth: 1024), 420)
        XCTAssertEqual(SessionRowContextMenuPreviewStyle.resolvedPreviewWidth(windowWidth: nil), 350)
        XCTAssertEqual(SessionRowContextMenuPreviewStyle.resolvedPreviewWidth(windowWidth: 0), 350)
        XCTAssertEqual(SessionRowContextMenuPreviewStyle.resolvedPreviewWidth(windowWidth: -20), 350)
        XCTAssertEqual(SessionRowContextMenuPreviewStyle.resolvedPreviewWidth(windowWidth: .nan), 350)
        XCTAssertEqual(SessionRowContextMenuPreviewStyle.resolvedPreviewWidth(windowWidth: .infinity), 350)
    }

    func testContextMenuPreviewCardRendersNonEmptyContentAndPreservesSessionTitle() {
        let session = makeSession(
            id: "preview-card-row",
            projectID: "mimi-remote",
            title: "Design Review And Compact Polish",
            status: "history",
            source: "codex",
            runtimeProvider: "codex",
            updatedAt: Date(timeIntervalSince1970: 1_785_105_600)
        )
        let state = SessionRowActionState(
            session: session,
            isPinned: true,
            isUnread: true
        )

        XCTAssertEqual(
            SessionRowContextMenuPreviewCard.displayedTitle(for: session),
            "Design Review And Compact Polish"
        )
        XCTAssertEqual(
            SessionRowContextMenuPreviewCard.displayedSubtitle(for: session),
            session.project
        )

        let cardWidth: CGFloat = 361
        let previewCard = SessionRowContextMenuPreviewCard(
            state: state,
            previewWidth: cardWidth,
            currentDate: { Date(timeIntervalSince1970: 1_785_109_200) }
        )

        let childTypeNames = Mirror(reflecting: previewCard).children.map {
            String(describing: type(of: $0.value))
        }
        XCTAssertFalse(
            childTypeNames.contains { $0.contains("EnvironmentObject<") },
            "抬升预览卡不得依赖任何 @EnvironmentObject，确保独立 UIHostingController 中安全渲染: \(childTypeNames)"
        )

        let controller = UIHostingController(rootView: previewCard)
        let fittingSize = controller.sizeThatFits(
            in: CGSize(width: cardWidth, height: UIView.layoutFittingCompressedSize.height)
        )
        XCTAssertGreaterThanOrEqual(fittingSize.width, cardWidth - 1)
        XCTAssertGreaterThanOrEqual(
            fittingSize.height,
            48,
            "长按预览卡必须渲染真实会话内容并满足最小高度，不能退化为空灰条: \(fittingSize)"
        )

        // 验证多行长标题能自然撑高，并检查深色模式同样无空条退化。
        let longTitleSession = makeSession(
            id: "preview-card-long",
            projectID: "mimi-remote",
            title: "这是一条非常长的会话标题用于验证在独立 UIHostingController 中能够正常换行显示而不会塌陷成空条",
            status: "running",
            source: "claude",
            runtimeProvider: "claude",
            updatedAt: Date(timeIntervalSince1970: 1_785_105_600)
        )
        let darkController = UIHostingController(
            rootView: SessionRowContextMenuPreviewCard(
                state: SessionRowActionState(session: longTitleSession),
                previewWidth: cardWidth,
                currentDate: { Date(timeIntervalSince1970: 1_785_109_200) }
            )
            .environment(\.colorScheme, .dark)
        )
        let darkFittingSize = darkController.sizeThatFits(
            in: CGSize(width: cardWidth, height: UIView.layoutFittingCompressedSize.height)
        )
        XCTAssertGreaterThanOrEqual(darkFittingSize.height, fittingSize.height)
        XCTAssertGreaterThanOrEqual(darkFittingSize.height, 64)
    }

    func testSharedSwipeActionsModifierDefaultsAndAllowsDisablingTrailingSwipe() {
        let session = makeSession(
            id: "swipe-row",
            projectID: "swipe-project",
            title: "滑动契约",
            status: "history",
            source: "codex",
            runtimeProvider: "codex"
        )
        let state = SessionRowActionState(session: session)
        let hostScope = HostScope(profileID: "swipe-profile", installationID: "swipe-installation", generation: 1)
        let tokens = ThemeStore().tokens(for: .light)

        let defaultModifier = SessionRowSharedSwipeActionsModifier(
            state: state,
            tokens: tokens,
            onAction: { _ in }
        )
        XCTAssertTrue(defaultModifier.allowsTrailingSwipeActions)

        let leadingOnlyModifier = SessionRowSharedSwipeActionsModifier(
            state: state,
            tokens: tokens,
            allowsTrailingSwipeActions: false,
            onAction: { _ in }
        )
        XCTAssertFalse(leadingOnlyModifier.allowsTrailingSwipeActions)

        let hostView = List {
            Text(session.title)
                .sessionRowActions(state: state, hostScope: hostScope, onAction: { _ in })
                .sessionRowSwipeActions(state: state, tokens: tokens, onAction: { _ in })

            Text(session.title)
                .sessionRowActions(state: state, hostScope: hostScope, onAction: { _ in })
                .sessionRowSwipeActions(
                    state: state,
                    tokens: tokens,
                    allowsTrailingSwipeActions: false,
                    onAction: { _ in }
                )
        }
        .environment(\.horizontalSizeClass, .compact)

        let controller = UIHostingController(rootView: hostView)
        controller.view.frame = CGRect(x: 0, y: 0, width: 393, height: 300)
        controller.view.layoutIfNeeded()
        XCTAssertEqual(controller.view.bounds.width, 393)
    }

    func testSessionLibrarySessionsCacheHitsAndInvalidatesAcrossAllInputs() async throws {
        let project = makeProject(id: "library-cache-project")
        let s1 = makeSession(
            id: "lib-s1",
            projectID: project.id,
            title: "第一条库会话",
            status: "history",
            source: "codex",
            runtimeProvider: "codex",
            updatedAt: Date(timeIntervalSince1970: 3_000)
        )
        let s2 = makeSession(
            id: "lib-s2",
            projectID: project.id,
            title: "第二条库会话",
            status: "history",
            source: "codex",
            runtimeProvider: "codex",
            updatedAt: Date(timeIntervalSince1970: 2_000)
        )
        let (store, _, _) = try makeSharedActionsStore(project: project, sessions: [s1, s2])

        // 1. 相同输入连续访问 sessionLibrarySessions 与 openedWorkspaceSessionLibrarySessions 命中缓存
        let first = store.sessionLibrarySessions
        let second = store.sessionLibrarySessions
        XCTAssertEqual(first.map(\.id), ["lib-s1", "lib-s2"])
        XCTAssertEqual(second, first)
        XCTAssertEqual(store.workspaceProjectionCacheMetrics.sessionLibraryMissCount, 1)
        XCTAssertEqual(store.workspaceProjectionCacheMetrics.sessionLibraryHitCount, 1)

        let opened1 = store.openedWorkspaceSessionLibrarySessions
        let opened2 = store.openedWorkspaceSessionLibrarySessions
        XCTAssertEqual(opened1.map(\.id), ["lib-s1", "lib-s2"])
        XCTAssertEqual(opened2, opened1)
        XCTAssertEqual(store.workspaceProjectionCacheMetrics.openedWorkspaceSessionLibraryMissCount, 1)
        XCTAssertEqual(store.workspaceProjectionCacheMetrics.openedWorkspaceSessionLibraryHitCount, 1)

        // 2. 原地修改 sessions（CoW）必须失效缓存并反映新标题
        store.sessions[0].title = "第一条已更新"
        XCTAssertEqual(store.sessionLibrarySessions.first?.title, "第一条已更新")
        XCTAssertEqual(store.workspaceProjectionCacheMetrics.sessionLibraryMissCount, 2)

        // 3. 置顶变更必须失效缓存并置顶重排
        store.toggleSessionPinned(s2)
        XCTAssertEqual(store.sessionLibrarySessions.map(\.id), ["lib-s2", "lib-s1"])
        XCTAssertEqual(store.workspaceProjectionCacheMetrics.sessionLibraryMissCount, 3)

        // 4. 归档与选中变更必须失效缓存
        store.archivedSessionIDs.insert(s1.id)
        XCTAssertEqual(store.sessionLibrarySessions.map(\.id), ["lib-s2"])
        XCTAssertEqual(store.workspaceProjectionCacheMetrics.sessionLibraryMissCount, 4)

        store.selectedSessionID = s1.id
        XCTAssertEqual(store.sessionLibrarySessions.map(\.id), ["lib-s2", "lib-s1"])
        XCTAssertEqual(store.workspaceProjectionCacheMetrics.sessionLibraryMissCount, 5)

        // 5. 搜索词与远端搜索结果变更必须失效缓存
        store.sessionSearchQuery = "第一条"
        XCTAssertEqual(store.sessionLibrarySessions.map(\.id), ["lib-s1"])
        XCTAssertEqual(store.workspaceProjectionCacheMetrics.sessionLibraryMissCount, 6)

        let remoteMatch = makeSession(
            id: "lib-remote",
            projectID: project.id,
            title: "远端命中",
            status: "history",
            source: "codex",
            runtimeProvider: "codex",
            updatedAt: Date(timeIntervalSince1970: 4_000)
        )
        store.remoteSessionSearchResults = [remoteMatch]
        XCTAssertTrue(store.sessionLibrarySessions.contains { $0.id == remoteMatch.id })
        XCTAssertEqual(store.workspaceProjectionCacheMetrics.sessionLibraryMissCount, 7)

        // 6. hostScope 切换必须失效缓存
        let previousScope = store.appStore.activeHostScope
        _ = try await store.appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://100.64.0.22:8787",
            token: "token-lib-host-b",
            profileTarget: .newProfile(id: "lib-host-b", displayName: "Lib Host B"),
            installationID: "lib-inst-b"
        ))
        XCTAssertNotEqual(store.appStore.activeHostScope, previousScope)
        _ = store.sessionLibrarySessions
        XCTAssertEqual(store.workspaceProjectionCacheMetrics.sessionLibraryMissCount, 8)
    }

    func testSessionListProjectionCacheHitsAndInvalidatesAcrossAllInputsAnd12hBoundary() async throws {
        let project = makeProject(id: "list-cache-project")
        let baseDate = Date(timeIntervalSince1970: 1_785_110_400) // UTC 整点，同一自然日内留出 12h 余量
        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(secondsFromGMT: 0)!

        let runningSession = makeSession(
            id: "list-running",
            projectID: project.id,
            title: "运行中",
            status: SessionStatus.running.rawValue,
            source: "codex",
            runtimeProvider: "codex",
            updatedAt: baseDate.addingTimeInterval(600)
        )
        let failedSession = makeSession(
            id: "list-failed",
            projectID: project.id,
            title: "12h 临界失败",
            status: SessionStatus.failed.rawValue,
            source: "codex",
            runtimeProvider: "codex",
            updatedAt: baseDate
        )
        let historySession = makeSession(
            id: "list-history",
            projectID: project.id,
            title: "普通历史",
            status: SessionStatus.completed.rawValue,
            source: "codex",
            runtimeProvider: "codex",
            updatedAt: baseDate.addingTimeInterval(-3_600)
        )
        let (store, _, _) = try makeSharedActionsStore(
            project: project,
            sessions: [runningSession, failedSession, historySession]
        )

        let cache = SessionListProjectionCache()
        let beforeExpiry = baseDate.addingTimeInterval(11 * 3_600)

        let snap1 = cache.snapshot(
            sessionStore: store,
            selectedWorkspaceID: "all",
            selectedStatus: .all,
            usesWideIPadRow: false,
            visibleSessionID: nil,
            coordinatorMembership: nil,
            now: beforeExpiry,
            calendar: utcCalendar
        )
        let snap2 = cache.snapshot(
            sessionStore: store,
            selectedWorkspaceID: "all",
            selectedStatus: .all,
            usesWideIPadRow: false,
            visibleSessionID: nil,
            coordinatorMembership: nil,
            now: beforeExpiry.addingTimeInterval(60),
            calendar: utcCalendar
        )
        XCTAssertEqual(snap1.visibleSessions.map(\.id), snap2.visibleSessions.map(\.id))
        XCTAssertEqual(snap1.lifecycleRevision, snap2.lifecycleRevision)
        XCTAssertFalse(snap1.displayedMembership.activeIDs.isEmpty)
        XCTAssertEqual(snap1.displayedMembership, snap1.lifecycleInput.membership, "初次登记分组时无需动画重排")
        XCTAssertEqual(cache.missCount, 1)
        XCTAssertEqual(cache.hitCount, 1)

        // 布局宽度变化触发重算，但 lifecycleInput 未变，lifecycleRevision 不应递增
        let wideSnap = cache.snapshot(
            sessionStore: store,
            selectedWorkspaceID: "all",
            selectedStatus: .all,
            usesWideIPadRow: true,
            visibleSessionID: nil,
            coordinatorMembership: nil,
            now: beforeExpiry.addingTimeInterval(60),
            calendar: utcCalendar
        )
        XCTAssertEqual(cache.missCount, 2)
        XCTAssertEqual(wideSnap.lifecycleRevision, snap1.lifecycleRevision)

        // 滚动期冻结 membership 变化必须失效缓存
        let frozenMembership = SessionListMembership(sessions: [historySession])
        let frozenSnap = cache.snapshot(
            sessionStore: store,
            selectedWorkspaceID: "all",
            selectedStatus: .all,
            usesWideIPadRow: true,
            visibleSessionID: nil,
            coordinatorMembership: frozenMembership,
            now: beforeExpiry.addingTimeInterval(60),
            calendar: utcCalendar
        )
        XCTAssertEqual(cache.missCount, 3)
        XCTAssertEqual(frozenSnap.familyPartition.active.count, 0)
        XCTAssertEqual(frozenSnap.displayedMembership, frozenMembership)
        XCTAssertNotEqual(frozenSnap.displayedMembership, frozenSnap.lifecycleInput.membership)

        // 未读集合与前台活跃态变更必须失效缓存，且活跃态变化会推进 lifecycleRevision
        store.markHistorySessionUnread(historySession.id)
        XCTAssertTrue(store.unreadHistorySessionIDs.contains(historySession.id))
        _ = cache.snapshot(
            sessionStore: store,
            selectedWorkspaceID: "all",
            selectedStatus: .all,
            usesWideIPadRow: true,
            visibleSessionID: nil,
            coordinatorMembership: nil,
            now: beforeExpiry.addingTimeInterval(60),
            calendar: utcCalendar
        )
        XCTAssertEqual(cache.missCount, 4)

        store.foregroundActivityBySessionID[runningSession.id] = .receivingAssistant
        let activitySnap = cache.snapshot(
            sessionStore: store,
            selectedWorkspaceID: "all",
            selectedStatus: .all,
            usesWideIPadRow: true,
            visibleSessionID: nil,
            coordinatorMembership: nil,
            now: beforeExpiry.addingTimeInterval(60),
            calendar: utcCalendar
        )
        XCTAssertEqual(cache.missCount, 5)
        XCTAssertEqual(
            activitySnap.lifecycleRevision,
            wideSnap.lifecycleRevision,
            "已处于 running 态的会话附加前台活动不改变 lifecycleInput 时，不应触发额外 lifecycleRevision 递增"
        )

        // 真正改变 lifecycleInput（visibleSessionID 变化）必须触发缓存失效并推进 lifecycleRevision
        let visibleSnap = cache.snapshot(
            sessionStore: store,
            selectedWorkspaceID: "all",
            selectedStatus: .all,
            usesWideIPadRow: true,
            visibleSessionID: runningSession.id,
            coordinatorMembership: nil,
            now: beforeExpiry.addingTimeInterval(60),
            calendar: utcCalendar
        )
        XCTAssertEqual(cache.missCount, 6)
        XCTAssertGreaterThan(visibleSnap.lifecycleRevision, activitySnap.lifecycleRevision)

        // .needsAttention 12h 失败到期边界：窗口内命中缓存，跨过 12h 立即失效并剔除已过期失败会话
        let attnBefore1 = cache.snapshot(
            sessionStore: store,
            selectedWorkspaceID: "all",
            selectedStatus: .needsAttention,
            usesWideIPadRow: false,
            visibleSessionID: nil,
            coordinatorMembership: nil,
            now: beforeExpiry,
            calendar: utcCalendar
        )
        let attnBefore2 = cache.snapshot(
            sessionStore: store,
            selectedWorkspaceID: "all",
            selectedStatus: .needsAttention,
            usesWideIPadRow: false,
            visibleSessionID: nil,
            coordinatorMembership: nil,
            now: beforeExpiry.addingTimeInterval(120),
            calendar: utcCalendar
        )
        XCTAssertEqual(attnBefore1.visibleSessions.map(\.id), [failedSession.id])
        XCTAssertEqual(attnBefore2.visibleSessions.map(\.id), [failedSession.id])
        XCTAssertEqual(cache.missCount, 7)
        XCTAssertEqual(cache.hitCount, 2)

        let afterExpiry = baseDate.addingTimeInterval(12 * 3_600 + 1)
        let attnAfter = cache.snapshot(
            sessionStore: store,
            selectedWorkspaceID: "all",
            selectedStatus: .needsAttention,
            usesWideIPadRow: false,
            visibleSessionID: nil,
            coordinatorMembership: nil,
            now: afterExpiry,
            calendar: utcCalendar
        )
        XCTAssertTrue(attnAfter.visibleSessions.isEmpty, "跨过 12h 窗口后失败会话必须离开待处理筛选")
        XCTAssertEqual(cache.missCount, 8)

        // 自然日跨越 / 时区桶变化必须失效缓存并更新历史日期分组
        let nextDay = baseDate.addingTimeInterval(36 * 3_600)
        let nextDaySnap = cache.snapshot(
            sessionStore: store,
            selectedWorkspaceID: "all",
            selectedStatus: .all,
            usesWideIPadRow: false,
            visibleSessionID: nil,
            coordinatorMembership: nil,
            now: nextDay,
            calendar: utcCalendar
        )
        XCTAssertEqual(cache.missCount, 9)
        XCTAssertFalse(nextDaySnap.familyPartition.historyGroups.contains { $0.bucket == .today })

        var shanghaiCalendar = Calendar(identifier: .gregorian)
        shanghaiCalendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        _ = cache.snapshot(
            sessionStore: store,
            selectedWorkspaceID: "all",
            selectedStatus: .all,
            usesWideIPadRow: false,
            visibleSessionID: nil,
            coordinatorMembership: nil,
            now: nextDay,
            calendar: shanghaiCalendar
        )
        XCTAssertEqual(cache.missCount, 10)
    }

    func testSessionListUsesNonPublishingVisibilityBoxAndReferenceProjectionCache() {
        let box = SessionListNativeDirectoryVisibilityBox()
        XCTAssertFalse(box.isVisible)
        box.isVisible = true
        XCTAssertTrue(box.isVisible)

        let listView = SessionListView()
        let childDescriptions = Mirror(reflecting: listView).children.map {
            "\($0.label ?? ""): \(type(of: $0.value))"
        }
        XCTAssertTrue(
            childDescriptions.contains { $0.contains("SessionListNativeDirectoryVisibilityBox") },
            "SessionListView 应通过非发布引用盒子保存原生目录可见态: \(childDescriptions)"
        )
        XCTAssertTrue(
            childDescriptions.contains { $0.contains("SessionListProjectionCache") },
            "SessionListView 应持有引用型 SessionListProjectionCache 守住元数据预算: \(childDescriptions)"
        )
        XCTAssertFalse(
            childDescriptions.contains { $0.contains("isNativeDirectoryListVisible") },
            "不得再保留驱动 body 重算的 @State isNativeDirectoryListVisible: \(childDescriptions)"
        )
    }

    func testSessionListProjectionCacheAllStatusInvalidatesAt12hBoundaryRestoresPinnedAndFreezesDuringScroll() async throws {
        let project = makeProject(id: "all-attention-cache")
        let baseDate = Date(timeIntervalSince1970: 1_785_110_400)
        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(secondsFromGMT: 0)!

        let approval = makeSession(
            id: "attn-approval",
            projectID: project.id,
            title: "等待审批",
            status: SessionStatus.waitingForApproval.rawValue,
            source: "codex",
            runtimeProvider: "codex",
            updatedAt: baseDate.addingTimeInterval(300)
        )
        let pinnedFailed = makeSession(
            id: "attn-pinned-failed",
            projectID: project.id,
            title: "置顶的近期失败",
            status: SessionStatus.failed.rawValue,
            source: "codex",
            runtimeProvider: "codex",
            updatedAt: baseDate
        )
        let running = makeSession(
            id: "attn-running",
            projectID: project.id,
            title: "执行中",
            status: SessionStatus.running.rawValue,
            source: "codex",
            runtimeProvider: "codex",
            updatedAt: baseDate.addingTimeInterval(600)
        )
        let history = makeSession(
            id: "attn-history",
            projectID: project.id,
            title: "历史",
            status: SessionStatus.completed.rawValue,
            source: "codex",
            runtimeProvider: "codex",
            updatedAt: baseDate.addingTimeInterval(-3_600)
        )
        let (store, _, _) = try makeSharedActionsStore(
            project: project,
            sessions: [approval, pinnedFailed, running, history]
        )
        store.pinnedSessionIDs = [pinnedFailed.id]

        let cache = SessionListProjectionCache()
        let beforeExpiry = baseDate.addingTimeInterval(11 * 3_600)
        let snapBefore1 = cache.snapshot(
            sessionStore: store,
            selectedWorkspaceID: "all",
            selectedStatus: .all,
            usesWideIPadRow: false,
            visibleSessionID: nil,
            coordinatorMembership: nil,
            now: beforeExpiry,
            calendar: utcCalendar
        )
        let snapBefore2 = cache.snapshot(
            sessionStore: store,
            selectedWorkspaceID: "all",
            selectedStatus: .all,
            usesWideIPadRow: false,
            visibleSessionID: nil,
            coordinatorMembership: nil,
            now: beforeExpiry.addingTimeInterval(120),
            calendar: utcCalendar
        )
        XCTAssertEqual(cache.missCount, 1)
        XCTAssertEqual(cache.hitCount, 1, ".all 视图在 12h 失败窗口内必须命中投影缓存")
        // sessionLibrarySessions 采用置顶优先 + 时间倒序，已置顶的待处理会话排在非置顶前。
        XCTAssertEqual(snapBefore1.familyPartition.attention.map(\.root.id), [pinnedFailed.id, approval.id])
        XCTAssertEqual(snapBefore1.familyPartition.active.map(\.root.id), [running.id])
        XCTAssertTrue(snapBefore1.familyPartition.pinned.isEmpty, "在「待你处理」里的置顶失败会话不应重复出现在「已置顶」")
        XCTAssertEqual(
            snapBefore1.nextAttentionExpiry,
            baseDate.addingTimeInterval(SessionAttentionPolicy.failedAttentionWindow)
        )
        XCTAssertEqual(snapBefore2.lifecycleRevision, snapBefore1.lifecycleRevision)

        // 跨过 12h 到期边界：.all 视图也必须自动失效缓存，把失败会话移回「已置顶」并推进 lifecycleRevision。
        let afterExpiry = baseDate.addingTimeInterval(SessionAttentionPolicy.failedAttentionWindow + 1)
        let snapAfter = cache.snapshot(
            sessionStore: store,
            selectedWorkspaceID: "all",
            selectedStatus: .all,
            usesWideIPadRow: false,
            visibleSessionID: nil,
            coordinatorMembership: nil,
            now: afterExpiry,
            calendar: utcCalendar
        )
        XCTAssertEqual(cache.missCount, 2)
        XCTAssertEqual(snapAfter.familyPartition.attention.map(\.root.id), [approval.id])
        XCTAssertEqual(snapAfter.familyPartition.pinned.map(\.root.id), [pinnedFailed.id])
        XCTAssertNil(snapAfter.nextAttentionExpiry)
        XCTAssertGreaterThan(snapAfter.lifecycleRevision, snapBefore1.lifecycleRevision)

        // 滚动期传入冻结 membership 时，即使已过 12h 到期边界，当前展示仍保持原分组不跳动，同时 lifecycleInput 已携带最新分组待 idle 落地。
        let frozenSnap = cache.snapshot(
            sessionStore: store,
            selectedWorkspaceID: "all",
            selectedStatus: .all,
            usesWideIPadRow: false,
            visibleSessionID: nil,
            coordinatorMembership: snapBefore1.displayedMembership,
            now: afterExpiry,
            calendar: utcCalendar
        )
        XCTAssertEqual(frozenSnap.familyPartition.attention.map(\.root.id), [pinnedFailed.id, approval.id])
        XCTAssertEqual(frozenSnap.lifecycleInput.membership.attentionIDs, [approval.id])
    }

    func testSessionListProjectionCacheExposesCompactDisambiguationSubtitlesWithoutAffectingWideIPad() async throws {
        let projectA = AgentProject(id: "proj-a", name: "mimi-remote", path: "/tmp/work/mimi-remote")
        let projectB = AgentProject(id: "proj-b", name: "poster-studio", path: "/tmp/work/poster-studio")
        let baseDate = Date(timeIntervalSince1970: 1_785_110_400)
        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(secondsFromGMT: 0)!

        let sessionA = AgentSession(
            id: "dup-a",
            projectID: projectA.id,
            project: projectA.name,
            dir: projectA.path,
            title: "修复构建",
            status: SessionStatus.history.rawValue,
            source: "codex",
            runtimeProvider: "codex",
            resumeID: "dup-a",
            createdAt: baseDate,
            updatedAt: baseDate,
            recencyAt: baseDate
        )
        let sessionB = AgentSession(
            id: "dup-b",
            projectID: projectB.id,
            project: projectB.name,
            dir: projectB.path,
            title: "修复构建",
            status: SessionStatus.history.rawValue,
            source: "claude",
            runtimeProvider: "claude",
            resumeID: "dup-b",
            createdAt: baseDate,
            updatedAt: baseDate,
            recencyAt: baseDate
        )
        let (store, _, _) = try makeSharedActionsStore(
            project: projectA,
            sessions: [sessionA, sessionB]
        )
        store.projects = [projectA, projectB]
        store.recentWorkspaces = [
            AgentWorkspace(project: projectA, lastOpenedAt: baseDate),
            AgentWorkspace(project: projectB, lastOpenedAt: baseDate)
        ]

        let cache = SessionListProjectionCache()
        let compactSnap = cache.snapshot(
            sessionStore: store,
            selectedWorkspaceID: "all",
            selectedStatus: .all,
            usesWideIPadRow: false,
            visibleSessionID: nil,
            coordinatorMembership: nil,
            now: baseDate,
            calendar: utcCalendar
        )
        XCTAssertEqual(
            compactSnap.disambiguationSubtitles,
            [
                sessionA.id: "mimi-remote · \(L10n.text("ui.runtime_default"))",
                sessionB.id: "poster-studio · \(L10n.text("ui.runtime_optional"))"
            ]
        )
        XCTAssertTrue(compactSnap.projectLabels.isEmpty)
        XCTAssertEqual(compactSnap.displayTitles, [sessionA.id: "修复构建", sessionB.id: "修复构建"])

        let wideSnap = cache.snapshot(
            sessionStore: store,
            selectedWorkspaceID: "all",
            selectedStatus: .all,
            usesWideIPadRow: true,
            visibleSessionID: nil,
            coordinatorMembership: nil,
            now: baseDate,
            calendar: utcCalendar
        )
        XCTAssertTrue(wideSnap.displayTitles.isEmpty, "宽列无需提前清洗整库标题")
        XCTAssertTrue(wideSnap.disambiguationSubtitles.isEmpty, "iPad 宽列已有摘要与项目右轨，不应叠加紧凑消歧副标题")
        XCTAssertEqual(wideSnap.projectLabels, [projectA.id: "mimi-remote", projectB.id: "poster-studio"])
    }
}
