import SwiftUI
import XCTest
@testable import MimiRemote

/// #653：Mac 端从旧 Rust bridge 换成 SDK 适配器后，Claude 会话的 updatedAt 从文件 mtime
/// 纠正为最后一条真实对话时间（通常往回退）。时间回退不能制造未读；前移和真实续聊仍按原规则。
@MainActor
final class SessionHistoryReadStateTests: XCTestCase {
    private let projectID = "project-backdated"
    private let sessionID = "claude-backdated"
    private var defaults: UserDefaults!
    private var readStateStore: SessionHistoryReadStateStore!
    private var appStore: AppStore!

    override func setUp() {
        super.setUp()
        let suiteName = "SessionHistoryReadStateTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { [defaults] in
            defaults?.removePersistentDomain(forName: suiteName)
        }
        readStateStore = SessionHistoryReadStateStore(defaults: defaults)
        appStore = AppStore(defaults: defaults, tokenStore: TokenStore(keychain: TestKeychainOperations()))
    }

    /// 每次创建都从同一份 UserDefaults 重新加载水位，等价于升级后重启 App。
    private func makeStore() -> SessionStore {
        let project = makeProject(id: projectID)
        return SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            sessionHistoryReadStateStore: readStateStore,
            clientFactory: { MockSessionStoreClient(projects: [project], sessions: []) }
        )
    }

    /// Claude 列表行没有 recencyAt，revision 为 0，完成版本只靠 updatedAt 比较。
    private func claudeSession(updatedAt seconds: TimeInterval, status: SessionStatus = .history) -> AgentSession {
        makeSession(
            id: sessionID, projectID: projectID, title: "旧会话", status: status.rawValue,
            source: "claude", runtimeProvider: "claude", resumeID: sessionID,
            updatedAt: Date(timeIntervalSince1970: seconds)
        )
    }

    private func persistedState() throws -> SessionHistoryReadState {
        let states = readStateStore.load(
            profileID: appStore.notificationRoutingProfileID,
            legacyEndpoint: appStore.endpoint,
            profiles: appStore.connectionProfiles
        )
        return try XCTUnwrap(states[sessionID])
    }

    func testSceneCannotResurrectRemovedPreviewOrCompletePendingTurnOnFailedRestore() async throws {
        try await checkPreviewSceneRestoration(keepIndex: false, online: false)
    }

    func testSceneRestoresOnlyCurrentPreviewAfterAnotherOfflineLaunch() async throws {
        try await checkPreviewSceneRestoration(keepIndex: true, online: false)
    }

    func testSceneCanRestoreConfirmedSessionAfterPreviewWasRemoved() async throws {
        try await checkPreviewSceneRestoration(keepIndex: false, online: true)
    }

    private func checkPreviewSceneRestoration(keepIndex: Bool, online: Bool) async throws {
        let profile = "scene-preview"
        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "https://example.invalid",
            token: "fixture",
            profileTarget: .newProfile(id: profile, displayName: "Demo"),
            installationID: "fixture"
        ))
        let workspace = AgentWorkspace(id: projectID, name: "Scene", path: "/work/scene")
        let recent = RecentWorkspaceStore(defaults: defaults)
        recent.save([workspace], profileID: profile)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let disk = SessionIndexDiskCache(directoryURL: directory)
        defer { disk.removeAll() }
        let live = makeSession(
            id: sessionID, projectID: projectID, title: "Live", status: "running",
            source: "codex", runtimeProvider: "codex", activeTurnID: "pending", updatedAt: Date()
        )
        XCTAssertTrue(disk.save(profileID: profile, sessions: [live]))
        var running = SessionHistoryReadState()
        running.observedRunning = true
        running.pendingTurnID = "pending"
        readStateStore.save([sessionID: running], profileID: profile)
        func launch() -> SessionStore {
            let client = MockSessionStoreClient(
                projects: [], sessions: [],
                workspaceSessions: online ? [projectID: [live]] : [:],
                workspaceSessionsError: online ? [:] : [projectID: URLError(.notConnectedToInternet)]
            )
            let store = SessionStore(
                appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
                recentWorkspaceStore: recent, sessionHistoryReadStateStore: readStateStore,
                clientFactory: { client }, webSocketFactory: { MockWebSocketClient() },
                sessionIndexDiskCache: disk
            )
            store.reloadRecentWorkspaces()
            return store
        }

        let first = launch()
        let preview = try XCTUnwrap(first.sessionsByID[sessionID])
        XCTAssertNotNil(preview.sessionIndexPreviewOrigin)
        let snapshot = SessionRestoreSnapshot(profileID: profile, endpoint: appStore.endpoint, session: preview)
        let saved = try JSONEncoder().encode(snapshot).base64EncodedString()
        let route = WorkbenchRestorationRoute.session(id: sessionID, source: .sessions)
        let decoded = try XCTUnwrap(route.restoreSnapshot(
            from: saved, currentProfileID: profile, currentEndpoint: appStore.endpoint
        ))
        XCTAssertTrue(decoded.endpoint.isEmpty)
        XCTAssertTrue(decoded.session.dir.isEmpty)
        XCTAssertTrue(decoded.session.project.isEmpty)
        XCTAssertTrue(decoded.session.title.isEmpty)
        XCTAssertFalse(decoded.session.allowsDirectInput)
        XCTAssertNil(decoded.session.sessionIndexPreviewOrigin)
        XCTAssertNil(route.restoreSnapshot(
            from: saved, currentProfileID: "another", currentEndpoint: appStore.endpoint
        ))
        if !keepIndex { disk.remove(profileID: profile) }
        let next = launch()
        defer { next.cancelPendingSessionIndexDiskCachePersist() }
        XCTAssertEqual(next.isCachedPreviewSession(sessionID), keepIndex)
        let restored = await next.resolveSessionForRestore(decoded)
        if online {
            XCTAssertEqual(restored?.title, live.title)
            XCTAssertFalse(next.isCachedPreviewSession(sessionID))
        } else if keepIndex {
            XCTAssertNotEqual(preview.sessionIndexPreviewOrigin, restored?.sessionIndexPreviewOrigin)
            XCTAssertEqual(restored?.sessionIndexPreviewOrigin, next.sessionIndexPreviewOrigin)
            XCTAssertTrue(next.isCachedPreviewSession(sessionID))
        } else {
            XCTAssertNil(restored)
            XCTAssertNil(next.sessionsByID[sessionID])
        }
        XCTAssertEqual(next.historyReadStateBySessionID[sessionID]?.observedRunning, true)
        XCTAssertEqual(next.historyReadStateBySessionID[sessionID]?.pendingTurnID, "pending")
        XCTAssertNil(next.historyReadStateBySessionID[sessionID]?.latestCompletion)
    }

    func testBackdatedActivityAfterUpgradeKeepsReadAndLaterContinuationStillMarksUnread() throws {
        // 旧 bridge：桌面端续期把 mtime 改成 2000，列表首次见到时建立已读基线。
        let legacyStore = makeStore()
        legacyStore.sessions = [claudeSession(updatedAt: 2_000)]
        XCTAssertFalse(legacyStore.isHistorySessionUnread(claudeSession(updatedAt: 2_000)))

        // 升级到 SDK 适配器并重启：时间纠正回最后一条真实对话 1000。
        let upgradedStore = makeStore()
        let corrected = claudeSession(updatedAt: 1_000)
        upgradedStore.sessions = [corrected]
        XCTAssertFalse(upgradedStore.isHistorySessionUnread(corrected), "时间往回纠正不能产生一次性未读")
        XCTAssertEqual(try persistedState().latestCompletion?.updatedAt, Date(timeIntervalSince1970: 1_000))
        XCTAssertNil(upgradedStore.historyCompletionObservedAtBySessionID[sessionID], "纠正时间不是刚完成")

        // 只 touch 或追加元数据：适配器给出的时间不变，仍是已读。
        upgradedStore.sessions = [claudeSession(updatedAt: 1_000)]
        XCTAssertFalse(upgradedStore.isHistorySessionUnread(corrected))

        // 水位已换成纠正后的时间：之后的真实续聊即使仍早于旧 mtime，也要标未读。
        let continued = claudeSession(updatedAt: 1_500)
        upgradedStore.sessions = [continued]
        XCTAssertTrue(upgradedStore.isHistorySessionUnread(continued), "纠正后的时间前移代表新对话")
    }

    func testForwardActivityStillMarksUnread() {
        let store = makeStore()
        store.sessions = [claudeSession(updatedAt: 1_000)]
        XCTAssertFalse(store.isHistorySessionUnread(claudeSession(updatedAt: 1_000)))

        let forward = claudeSession(updatedAt: 1_200)
        store.sessions = [forward]
        XCTAssertTrue(store.isHistorySessionUnread(forward))
    }

    func testObservedCompletionWithEarlierTimeStillMarksUnread() {
        let store = makeStore()
        store.sessions = [claudeSession(updatedAt: 2_000)]

        // 观察到一轮真实运行；即使完成时间早于被污染的旧水位，也是新结果。
        store.sessions = [claudeSession(updatedAt: 2_000, status: .running)]
        let completed = claudeSession(updatedAt: 1_500)
        store.sessions = [completed]
        XCTAssertTrue(store.isHistorySessionUnread(completed))
        XCTAssertNotNil(store.historyCompletionObservedAtBySessionID[sessionID])
    }

    func testManualUnreadSurvivesBackdatedActivity() throws {
        let legacyStore = makeStore()
        legacyStore.sessions = [claudeSession(updatedAt: 2_000)]
        legacyStore.markHistorySessionUnread(sessionID)
        XCTAssertTrue(legacyStore.isHistorySessionUnread(claudeSession(updatedAt: 2_000)))

        let upgradedStore = makeStore()
        let corrected = claudeSession(updatedAt: 1_000)
        upgradedStore.sessions = [corrected]
        XCTAssertTrue(upgradedStore.isHistorySessionUnread(corrected), "手动标为未读不能被时间纠正清掉")
        let state = try persistedState()
        XCTAssertEqual(state.manualUnreadCompletion?.updatedAt, Date(timeIntervalSince1970: 1_000))
        XCTAssertNil(state.readCompletion)

        // 选中会话的普通同步也不能覆盖手动未读；显式标为已读后恢复。
        upgradedStore.selectedSessionID = sessionID
        upgradedStore.synchronizeHistoryReadStates()
        XCTAssertTrue(upgradedStore.isHistorySessionUnread(corrected))
        upgradedStore.markHistorySessionRead(sessionID)
        XCTAssertFalse(upgradedStore.isHistorySessionUnread(corrected))
    }

    func testBackdatedActivityComparesWithReadWatermark() {
        // 旧 bridge 下已读停在 mtime 1000（最后一条真实对话是 900），桌面端续期又把 mtime 改成 2000，误标未读。
        let store = makeStore()
        store.sessions = [claudeSession(updatedAt: 1_000)]
        store.sessions = [claudeSession(updatedAt: 2_000)]
        XCTAssertTrue(store.isHistorySessionUnread(claudeSession(updatedAt: 2_000)))

        // 纠正回 900：不晚于已读水位，说明没有用户没看过的内容。
        let corrected = claudeSession(updatedAt: 900)
        store.sessions = [corrected]
        XCTAssertFalse(store.isHistorySessionUnread(corrected), "升级前被 mtime 污染出的未读应随纠正消失")

        // 已读水位停在 900 后有一轮真实对话 1500，随后 mtime 又被改成 2500；纠正回 1500 仍是未读。
        store.sessions = [claudeSession(updatedAt: 1_500)]
        store.sessions = [claudeSession(updatedAt: 2_500)]
        let stillNew = claudeSession(updatedAt: 1_500)
        store.sessions = [stillNew]
        XCTAssertTrue(store.isHistorySessionUnread(stillNew), "晚于已读水位的真实对话不能被纠正吞掉")
    }

    func testNoNewActivityFollowsCompletionSignalPriority() {
        func version(
            turnID: TurnID? = nil, updatedAt: TimeInterval, recencyAt: TimeInterval? = nil,
            revision: ModelRevision? = nil
        ) -> SessionCompletionVersion {
            let session = AgentSession(
                id: sessionID, projectID: projectID, project: projectID, dir: "/tmp", title: "t",
                status: SessionStatus.history.rawValue, source: "codex", resumeID: sessionID,
                createdAt: nil, updatedAt: Date(timeIntervalSince1970: updatedAt),
                recencyAt: recencyAt.map { Date(timeIntervalSince1970: $0) },
                revision: revision
            )
            return SessionCompletionVersion(session: session, completedTurnID: turnID)
        }

        XCTAssertTrue(version(updatedAt: 10).hasNoNewActivity(since: version(updatedAt: 20)))
        XCTAssertFalse(version(updatedAt: 30).hasNoNewActivity(since: version(updatedAt: 20)))
        XCTAssertFalse(
            version(turnID: "turn-new", updatedAt: 10).hasNoNewActivity(since: version(updatedAt: 20)),
            "观察到的新 turn 总是新结果"
        )
        XCTAssertTrue(
            version(updatedAt: 90, recencyAt: 10).hasNoNewActivity(since: version(updatedAt: 20, recencyAt: 20)),
            "共有 recencyAt 时只按 recencyAt 判断，updatedAt 前移不算新活动"
        )
        XCTAssertFalse(
            version(updatedAt: 10, recencyAt: 10, revision: 3)
                .hasNoNewActivity(since: version(updatedAt: 20, recencyAt: 20, revision: 2)),
            "序号推进说明有新内容"
        )
        XCTAssertFalse(
            version(updatedAt: 10, revision: 1).hasNoNewActivity(since: version(updatedAt: 20, revision: 2)),
            "共有序号且没有 recencyAt 时由序号决定，不按时间判断"
        )
    }
}

// Codex 手动未读必须保护当前停留，列表中的操作不应锁住之后打开的会话。
extension CodexSessionStateTests {
    func testManualEditSubmittedBeforeOpeningDoesNotLockNewVisitWhenAckArrivesFirst() async throws {
        try await checkManualEditAcrossOpening(echoFirst: false)
    }

    func testManualEditSubmittedBeforeOpeningDoesNotLockNewVisitWhenEchoArrivesFirst() async throws {
        try await checkManualEditAcrossOpening(echoFirst: true)
    }

    func testDelayedLocalAckDoesNotUnlockDifferentManualMarkFromThisVisit() async throws {
        try await checkManualEditAcrossOpening(echoFirst: true, otherClient: true)
    }

    private func checkManualEditAcrossOpening(echoFirst: Bool, otherClient: Bool = false) async throws {
        let transport = try await startReceiptGateway()
        let row = try XCTUnwrap(store.sessionsByID["s"])
        let edit = Task { await store.submitReceipt(row, read: false, visibleTurn: nil) }
        let request = try await waitForFakeAppServerRequest(transport, method: "thread/readState/update")
        let beforeRepeat = await transport.sentMessages().count
        await store.submitReceipt(row, read: false, visibleTurn: nil)
        let afterRepeat = await transport.sentMessages().count
        XCTAssertEqual(beforeRepeat, afterRepeat)

        store.commitSelection(projectID: row.projectID, sessionID: row.id, reason: .userOpen)
        let manualMark = #"{"revision":"local","firstUnread":{"type":"threadStart"}}"#
        if echoFirst { try await pushReceipt(manualMark, over: transport) }
        if otherClient {
            try await pushReceipt(#"{"revision":"other","firstUnread":{"type":"threadStart"}}"#, over: transport)
        }
        func target() throws -> VisibleSessionResult {
            let mark = try XCTUnwrap(store.sessionsByID["s"]?.codexReceipt)
            XCTAssertEqual(mark.position, .manual)
            return VisibleSessionResult(
                lease: store.currentSelectionLease(), connectionID: mark.connectionID, receipt: mark,
                local: nil, turnID: "latest", messageID: "reply"
            )
        }
        var waiting: Task<AgentSession?, Never>?
        if echoFirst {
            let visible = try target()
            waiting = Task { await store.visibleSessionReadyToRead(visible) }
            try await Task.sleep(for: .milliseconds(30))
        }
        transportResponse(transport, id: request.id, result: #"{"readState":\#(manualMark)}"#)
        await edit.value
        if !echoFirst { try await pushReceipt(manualMark, over: transport) }
        let ready: AgentSession?
        if let waiting {
            ready = await waiting.value
        } else {
            ready = await store.visibleSessionReadyToRead(try target())
        }
        XCTAssertTrue(store.isHistorySessionUnread(row), "可见性检查本身不写回")
        if otherClient {
            XCTAssertEqual(store.sessionsByID["s"]?.codexReceipt?.revision, "other")
            XCTAssertEqual(store.codexSessionSync.manualUnread["s"], store.currentSelectionLease())
            XCTAssertNil(ready)
        } else {
            XCTAssertNotEqual(store.codexSessionSync.manualUnread["s"], store.currentSelectionLease())
            XCTAssertEqual(ready?.codexReceipt?.revision, "local")
        }
    }

    func testOldBufferedManualPageWithPriorReceiptDoesNotLockNewVisit() async throws {
        let transport = try await startReceiptGateway()
        var row = try XCTUnwrap(store.sessionsByID["s"])
        let mark = try XCTUnwrap(CodexReadReceipt(
            .object(["revision": .string("archived-mark"), "firstUnread": .object(["type": .string("threadStart")])]),
            connectionID: try XCTUnwrap(row.codexStateConnection), observed: DispatchTime.now().uptimeNanoseconds
        ))
        row.codexReceipt = mark
        let owner = deferFirstDirectoryPage(row)
        store.commitSelection(projectID: row.projectID, sessionID: row.id, reason: .userOpen)
        store.setSessionListScrollActive(false, owner: owner)
        try await pushReceipt(#"{"revision":"archived-mark","firstUnread":{"type":"threadStart"}}"#, over: transport)
        let visible = VisibleSessionResult(
            lease: store.currentSelectionLease(), connectionID: mark.connectionID, receipt: mark,
            local: nil, turnID: "latest", messageID: "reply"
        )
        let ready = await store.visibleSessionReadyToRead(visible)
        XCTAssertEqual(ready?.id, row.id)
    }

    func testInFlightSnapshotThatFirstSeesAnotherClientsManualMarkDuringVisitIsProtected() async throws {
        _ = try await startReceiptGateway()
        var row = try XCTUnwrap(store.sessionsByID["s"])
        let requestStarted = DispatchTime.now().uptimeNanoseconds
        store.commitSelection(projectID: row.projectID, sessionID: row.id, reason: .userOpen)
        row.codexReceipt = try XCTUnwrap(CodexReadReceipt(
            .object(["revision": .string("remote"), "firstUnread": .object(["type": .string("threadStart")])]),
            connectionID: try XCTUnwrap(row.codexStateConnection), observed: requestStarted
        ))
        store.upsert(row)
        XCTAssertEqual(store.codexSessionSync.manualUnread["s"], store.currentSelectionLease())
        XCTAssertTrue(store.unreadHistorySessionIDs.contains("s"))
    }

    func testSameManualMarkAcrossWorkspacePagesKeepsFirstProjectionAndLastRequest() async throws {
        try await checkRepeatedManualPage(.same)
    }

    func testSameFirstManualMarkSurvivesSparseAndRepeatedWorkspacePages() async throws {
        try await checkRepeatedManualPage(.noPriorWithSparsePage)
    }

    func testDifferentManualMarkOnNextWorkspacePageProtectsCurrentVisit() async throws {
        try await checkRepeatedManualPage(.differentMark)
    }

    func testInterveningWorkspaceReadRestartsManualMarkProtection() async throws {
        try await checkRepeatedManualPage(.interveningPage)
    }

    func testInterveningCommittedReadRestartsManualMarkProtection() async throws {
        try await checkRepeatedManualPage(.interveningCommit)
    }

    func testLaterManualNotificationWinsOverRepeatedWorkspacePage() async throws {
        try await checkRepeatedManualPage(.newerPush)
    }

    func testRepeatedManualRevisionOnNewWorkspaceConnectionStartsNewProtection() async throws {
        try await checkRepeatedManualPage(.reconnected)
    }

    private enum RepeatedManualPage {
        case same, noPriorWithSparsePage, differentMark, interveningPage, interveningCommit, newerPush, reconnected
    }

    private func pageReceipt(
        _ revision: String, on connection: UUID, unread: Bool = true,
        observed: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) throws -> CodexReadReceipt {
        try XCTUnwrap(CodexReadReceipt(
            .object([
                "revision": .string(revision),
                "firstUnread": unread ? .object(["type": .string("threadStart")]) : .null
            ]),
            connectionID: connection, observed: observed
        ))
    }

    private func checkRepeatedManualPage(_ scenario: RepeatedManualPage) async throws {
        let workspace = AgentWorkspace(project: makeProject(id: "work"))
        let connection = UUID()
        var existing = makeSession(
            id: "same-thread", projectID: workspace.id, title: "回执补页", status: "history",
            source: "codex", runtimeProvider: "codex", resumeID: "same-thread"
        )
        existing.codexStateConnection = connection
        if scenario != .noPriorWithSparsePage {
            existing.codexReceipt = try pageReceipt("before", on: connection, unread: false)
        }
        store.recentWorkspaces = [workspace]
        store.upsert(existing)
        let seed = existing
        let first = try pageReceipt("manual", on: connection)
        let client = MockSessionStoreClient(projects: [workspace.project], sessions: [])
        client.workspacePageHandler = { [weak self, weak client] _, _ in
            guard let self, let client else { throw CancellationError() }
            return try await MainActor.run {
                var row = seed
                let pageNumber = client.requestedWorkspaceCursors.count
                if pageNumber == 1 {
                    row.codexReceipt = first
                    return SessionsPage(sessions: [row], nextCursor: "again", hasMore: true)
                }
                if pageNumber == 2 {
                    // 首次投影已在本次打开之前，Store 中此时仍是旧行。
                    self.store.commitSelection(projectID: seed.projectID, sessionID: seed.id, reason: .userOpen)
                    switch scenario {
                    case .noPriorWithSparsePage:
                        row.codexReceipt = nil
                        return SessionsPage(sessions: [row], nextCursor: "last", hasMore: true)
                    case .interveningPage:
                        row.codexReceipt = try self.pageReceipt("between", on: connection, unread: false)
                        return SessionsPage(sessions: [row], nextCursor: "last", hasMore: true)
                    case .interveningCommit:
                        let changed = try self.pageReceipt("between", on: connection, unread: false)
                        self.store.acceptReceipt(changed, for: seed.id, source: .notification)
                    default:
                        break
                    }
                }
                let finalConnection = scenario == .reconnected ? UUID() : connection
                row.codexStateConnection = finalConnection
                let version = scenario == .differentMark ? "other" : "manual"
                row.codexReceipt = try self.pageReceipt(version, on: finalConnection)
                if scenario == .newerPush {
                    let mark = try self.pageReceipt("push", on: connection)
                    self.store.acceptReceipt(mark, for: seed.id, source: .notification)
                }
                return SessionsPage(sessions: [row])
            }
        }

        let page = try await store.sessionListPageFillingPresentationWindow(
            client: client, workspace: workspace, runtimeProvider: "codex", cursor: nil, limit: 3,
            consistency: .fastIndexed, source: .workspaceLoadMore, expectedHostScope: store.appStore.activeHostScope,
            excludingListableSessionIDs: [seed.id]
        )
        let threePages = scenario == .noPriorWithSparsePage || scenario == .interveningPage
        XCTAssertEqual(client.requestedWorkspaceCursors.count, threePages ? 3 : 2)
        let last = try XCTUnwrap(page.sessions.first?.codexReceipt)
        XCTAssertLessThan(first.projectedAt, store.sessionVisitStartedAt)
        XCTAssertGreaterThanOrEqual(last.observed, store.sessionVisitStartedAt)

        store.mergeFastIndexedSessionPagePreservingAuthoritativeFields(
            store.sessions(page, in: workspace), workspace: workspace, runtimeProvider: "codex"
        )
        let mark = try XCTUnwrap(store.sessionsByID[seed.id]?.codexReceipt)
        if scenario == .newerPush {
            XCTAssertEqual(mark.revision, "push")
            XCTAssertGreaterThan(mark.observed, last.observed)
        } else {
            XCTAssertEqual(mark, last, "必须沿用后页的回执及请求时间")
        }
        XCTAssertEqual(store.codexSessionSync.receiptOrder[seed.id]?.newest, mark.observed)
        let stale = try pageReceipt("stale", on: connection, unread: false, observed: first.observed + 1)
        store.acceptReceipt(stale, for: seed.id)
        XCTAssertEqual(store.sessionsByID[seed.id]?.codexReceipt, mark, "两页间启动的迟到请求不能清掉未读")
        let lease = store.currentSelectionLease()
        let visible = VisibleSessionResult(
            lease: lease, connectionID: mark.connectionID, receipt: mark, local: nil,
            turnID: "latest", messageID: "reply"
        )
        let ready = await store.visibleSessionReadyToRead(visible)
        if scenario == .same || scenario == .noPriorWithSparsePage {
            XCTAssertNotEqual(store.codexSessionSync.manualUnread[seed.id], lease)
            XCTAssertEqual(ready?.codexReceipt, mark)
        } else {
            XCTAssertEqual(store.codexSessionSync.manualUnread[seed.id], lease)
            XCTAssertNil(ready)
        }
    }
}

extension SessionHistoryReadStateTests {
    func testVisibleSecondReplyConfirmsLocalCompletionWithoutReopeningOrScrolling() async throws {
        try await checkVisibleSecondReply(leaveEarly: false)
    }

    func testLeavingVisibleReplyBeforeDwellDoesNotAcknowledgeIt() async throws {
        try await checkVisibleSecondReply(leaveEarly: true)
    }

    private func checkVisibleSecondReply(leaveEarly: Bool) async throws {
        let store = makeStore()
        let id = "local"
        var session = makeSession(id: id, projectID: projectID, title: "本机会话", status: "history",
                                  source: "codex", runtimeProvider: "codex", resumeID: id)
        session.writerHeldElsewhere = true
        session.codexStateConnection = UUID()
        store.upsert(session)
        func complete(_ turn: String) {
            store.updateSession(id) { $0.desktopTurn = .running(turn) }
            store.updateSession(id) { $0.desktopTurn = .ended(turn) }
        }
        func append(_ turn: String) -> String {
            let reply = ConversationMessage(
                stableID: "reply-" + turn, turnID: turn, role: .assistant, content: "回复 " + turn,
                sendStatus: .confirmed, turnLifecycle: .completed
            )
            store.conversationStore.append(reply, sessionID: id)
            return ConversationTimelineItem.message(reply).id
        }
        complete("one")
        let old = append("one")
        complete("two")
        _ = store.commitSelection(projectID: nil, sessionID: id, reason: .userOpen)
        XCTAssertEqual(store.historyReadStateBySessionID[id]?.latestCompletion?.turnID, "two")
        let timeline = ConversationTimelineView(layout: ConversationLayout(
            containerWidth: 800, horizontalSizeClass: .regular
        ))
        .frame(width: 800, height: 240)
        .environmentObject(store)
        .environmentObject(store.conversationStore)
        .environmentObject(ThemeStore(defaults: defaults))
        .environment(\.phoneConversationDetailIsActive, true)
        .environment(\.scenePhase, .active)
        let host = UIHostingController(rootView: timeline)
        weak var observed: ConversationTimelineScrollController?
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let previous = ConversationTimelineView.testingRowObserver
        ConversationTimelineView.testingRowObserver = { _, controller in observed = controller }
        defer {
            ConversationTimelineView.testingRowObserver = previous
            window.isHidden = true
            store.returnToSessionList()
        }
        window.rootViewController = host
        window.makeKeyAndVisible()
        func waitForRow(_ row: String) async throws {
            for _ in 0..<100 {
                if observed?.visibleTailRows.contains(row) == true { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("挂载后没有采到回复")
        }
        try await waitForRow(old)
        let controller = try XCTUnwrap(observed)
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertTrue(store.unreadHistorySessionIDs.contains(id), "第一轮不能确认第二轮")

        let latest = append("two")
        try await waitForRow(latest)
        XCTAssertTrue(controller.isReadable)
        XCTAssertEqual(controller.mode, .followingTail)
        XCTAssertTrue(controller.isTailVisible)
        XCTAssertNil(store.sessionsByID[id]?.codexReceipt)
        if leaveEarly {
            // 选择不变，只移走时间线，验证离屏后不会由残留计时器写回。
            window.rootViewController = nil
            try await Task.sleep(for: .milliseconds(550))
            XCTAssertEqual(store.selectedSessionID, id)
            XCTAssertTrue(store.unreadHistorySessionIDs.contains(id))
            XCTAssertNotEqual(store.historyReadStateBySessionID[id]?.readCompletion?.turnID, "two")
            return
        }
        for _ in 0..<100 {
            if !store.unreadHistorySessionIDs.contains(id) { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(store.historyReadStateBySessionID[id]?.readCompletion?.turnID, "two")
        XCTAssertFalse(store.unreadHistorySessionIDs.contains(id))
    }
}

extension SessionHistoryReadStateTests {
    func testReplayedSameSecondDesktopEndDoesNotClearLaterUnreadWhileHeld() throws {
        try checkSameSecondReplay(held: true)
    }

    func testReplayedSameSecondDesktopEndDoesNotClearLaterUnreadAtRelease() throws {
        try checkSameSecondReplay(held: false)
    }

    private func checkSameSecondReplay(held: Bool) throws {
        let store = makeStore()
        let id = "desktop"
        var row = makeSession(id: id, projectID: projectID, title: "同秒完成", status: "history",
                              source: "codex", runtimeProvider: "codex", resumeID: id)
        row.writerHeldElsewhere = true
        row.codexStateConnection = UUID()
        store.upsert(row)
        store.desktopStatusRows.show(id)
        func finish(_ turn: String, held: Bool = true) throws {
            let probe = try XCTUnwrap(store.desktopProbes(now: store.sessionListNow()).first)
            store.applyDesktopProbe(probe, result: .object([
                "writerHeldElsewhere": .bool(held),
                "data": .array([.object([
                    "id": .string(turn), "status": .string("completed"), "completedAt": .int(1000)
                ])])
            ]))
        }
        try finish("one")
        XCTAssertEqual(store.historyReadStateBySessionID[id]?.readCompletion?.turnID, "one")
        try finish("two")
        try finish("three")
        try finish("three")
        XCTAssertEqual(store.historyReadStateBySessionID[id]?.latestCompletion?.turnID, "three")
        XCTAssertTrue(store.unreadHistorySessionIDs.contains(id))

        try finish("one", held: held)

        XCTAssertEqual(store.sessionsByID[id]?.writerHeldElsewhere, held)
        XCTAssertEqual(store.sessionsByID[id]?.desktopTurn, held ? .ended("three") : nil)
        XCTAssertEqual(store.historyReadStateBySessionID[id]?.latestCompletion?.turnID, "three")
        XCTAssertTrue(store.unreadHistorySessionIDs.contains(id))
    }
}

// 从缓存切到实时行时，补页、推送先后到达都不能直接消掉较新回合的未读。
extension CodexSessionStateTests {
    func testQueuedFillReplayCannotOvertakeLivePreviewConfirmation() async throws {
        try await checkQueuedReplay(newerTurn: false)
    }

    func testQueuedReplayNeedsConfirmationWhenNewerTurnOvertakesPage() async throws {
        try await checkQueuedReplay(newerTurn: true)
    }

    func testQueuedReplayAfterScrollStillWaitsForConfirmationOfNewerTurn() async throws {
        try await checkQueuedReplay(newerTurn: true, replayAfterScroll: true)
    }

    func testLatePageCanRecoverOnlyRecognizedSameConnectionRevisions() throws {
        let connection = UUID()
        let mark = try pageReceipt("mark", on: connection, observed: 2)
        let newer = try pageReceipt("newer", on: connection, observed: 5)
        let replay = try pageReceipt("previous", on: connection, unread: false, observed: 6)
        var order = CodexReceiptOrder()
        XCTAssertTrue(order.accept(mark, after: nil, from: .snapshot))
        XCTAssertTrue(order.accept(newer, after: mark, from: .notification))

        var foreign = order
        let other = try pageReceipt("mark", on: UUID(), observed: 2)
        XCTAssertFalse(foreign.accept(other, after: newer, from: .snapshot, pageReplaced: ["previous"]))
        XCTAssertTrue(foreign.accept(replay, after: newer, from: .notification))
        var unknown = order
        let unseen = try pageReceipt("unseen", on: connection, observed: 2)
        XCTAssertFalse(unknown.accept(unseen, after: newer, from: .snapshot, pageReplaced: ["previous"]))
        XCTAssertTrue(unknown.accept(replay, after: newer, from: .notification))

        XCTAssertFalse(order.accept(mark, after: newer, from: .snapshot, pageReplaced: ["previous"]))
        XCTAssertEqual(order.newest, 5)
        XCTAssertEqual(order.snapshotFloor, 0)
        XCTAssertNil(order.pendingConfirmation)
        XCTAssertFalse(order.accept(replay, after: newer, from: .notification))
        XCTAssertTrue(order.pendingConfirmation?.sameVersion(as: replay) == true)
        let confirmed = try pageReceipt("previous", on: connection, unread: false, observed: 7)
        XCTAssertTrue(order.accept(confirmed, after: newer, from: .snapshot))
        XCTAssertNil(order.pendingConfirmation)
    }

    func testLatePageCannotEvictRecentVersionsOrReplacePendingCheck() throws {
        let connection = UUID()
        var order = CodexReceiptOrder()
        var current = try pageReceipt("0", on: connection, observed: 1)
        XCTAssertTrue(order.accept(current, after: nil, from: .snapshot))
        for index in 1...8 {
            let next = try pageReceipt(String(index), on: connection, observed: UInt64(index + 1))
            XCTAssertTrue(order.accept(next, after: current, from: .snapshot))
            current = next
        }
        let pending = try pageReceipt("4", on: connection, unread: false, observed: 10)
        XCTAssertFalse(order.accept(pending, after: current, from: .notification))
        let late = try pageReceipt("7", on: connection, observed: 2)
        XCTAssertFalse(order.accept(late, after: current, from: .snapshot, pageReplaced: ["earlier"]))
        XCTAssertEqual(order.newest, 9)
        XCTAssertEqual(order.snapshotFloor, 10)
        XCTAssertTrue(order.pendingConfirmation?.sameVersion(as: pending) == true)
        let oldest = try pageReceipt("0", on: connection, unread: false, observed: 11)
        XCTAssertFalse(order.accept(oldest, after: current, from: .notification))
        XCTAssertTrue(order.pendingConfirmation?.sameVersion(as: oldest) == true)
    }
}

extension SessionHistoryReadStateTests {
    func testReadStateStoreFollowsAnotherWriterRemovalAndReset() throws {
        let other = SessionHistoryReadStateStore(defaults: defaults)
        func read(_ profileID: String) -> [SessionID: SessionHistoryReadState] {
            SessionHistoryReadStateStore(defaults: defaults).load(
                profileID: profileID, legacyEndpoint: "", profiles: []
            )
        }
        var first = SessionHistoryReadState()
        first.observedRunning = true
        var second = SessionHistoryReadState()
        second.pendingTurnID = "other-turn"
        readStateStore.save(["same": first], profileID: "first")
        other.save(["same": second], profileID: "second")
        first.pendingTurnID = "updated-turn"
        readStateStore.save(["same": first], profileID: "first")
        XCTAssertEqual(read("first")["same"], first)
        XCTAssertEqual(read("second")["same"], second)
        other.remove(profileID: "second")
        readStateStore.save(["same": first], profileID: "first")
        XCTAssertTrue(read("second").isEmpty)
        defaults.removeObject(forKey: readStateStore.key)
        readStateStore.save(["same": second], profileID: "second")
        XCTAssertTrue(read("first").isEmpty)
        XCTAssertEqual(read("second")["same"], second)
    }

    func testReadStateStorePreservesUnreadableBytesUntilRecovery() throws {
        let damaged = Data(#"{"byProfileID":{"other":"#.utf8)
        let key = readStateStore.key
        var state = SessionHistoryReadState()
        state.observedRunning = true
        readStateStore.save(["row": state], profileID: "first")
        defaults.set(damaged, forKey: key)
        let result = readStateStore.load(profileID: "first", legacyEndpoint: "", profiles: [])
        XCTAssertTrue(result.isEmpty)
        readStateStore.save(["row": state], profileID: "first")
        readStateStore.remove(profileID: "first")
        XCTAssertEqual(defaults.data(forKey: key), damaged)
        defaults.set("unexpected value", forKey: key)
        readStateStore.save(["row": state], profileID: "first")
        XCTAssertEqual(defaults.string(forKey: key), "unexpected value")
        defaults.removeObject(forKey: key)
        readStateStore.save(["row": state], profileID: "first")
        XCTAssertEqual(
            SessionHistoryReadStateStore(defaults: defaults).load(
                profileID: "first", legacyEndpoint: "", profiles: []
            )["row"], state
        )
    }

    func testReadStateStoreKeepsUniqueLegacyMigrationAcrossRepeatedSaves() throws {
        let endpoint = "https://offline.invalid"
        let first = ConnectionProfile(id: "first", displayName: "A", endpoint: endpoint, lastSuccessfulAt: nil)
        let second = ConnectionProfile(id: "second", displayName: "B", endpoint: endpoint, lastSuccessfulAt: nil)
        var storage = SessionHistoryReadStateStore.Storage()
        var state = SessionHistoryReadState()
        state.pendingTurnID = "prior"
        storage.byEndpoint[AgentAPIClient.normalizedEndpoint(endpoint)] = ["shared": state]
        defaults.set(try JSONEncoder().encode(storage), forKey: readStateStore.key)
        let ambiguous = readStateStore.load(profileID: first.id, legacyEndpoint: endpoint, profiles: [first, second])
        XCTAssertTrue(ambiguous.isEmpty)
        let migrated = readStateStore.load(profileID: first.id, legacyEndpoint: endpoint, profiles: [first])
        XCTAssertEqual(migrated["shared"], state)
        state.pendingTurnID = "next"
        readStateStore.save(["shared": state], profileID: first.id)
        readStateStore.remove(profileID: first.id)
        let fresh = SessionHistoryReadStateStore(defaults: defaults)
        XCTAssertTrue(fresh.load(profileID: second.id, legacyEndpoint: endpoint, profiles: [second]).isEmpty)
    }
}
