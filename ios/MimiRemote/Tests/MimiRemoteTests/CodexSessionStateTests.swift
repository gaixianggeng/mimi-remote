import SwiftUI
import XCTest
@testable import MimiRemote

@MainActor
final class CodexSessionStateTests: XCTestCase {
    private let connection = UUID()
    private let now = Date(timeIntervalSince1970: 1_000)
    private var defaults: UserDefaults!
    private var app: AppStore!
    private(set) var store: SessionStore!

    override func setUp() {
        super.setUp()
        let suite = "CodexSessionStateTests.\(UUID())"
        defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { [defaults] in defaults?.removePersistentDomain(forName: suite) }
        app = AppStore(
            defaults: defaults, tokenStore: TokenStore(keychain: TestKeychainOperations()),
            prefersLocalConnection: false, routeProbe: { _, _, _ in throw MockError.unimplemented }
        )
        store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            sessionHistoryReadStateStore: SessionHistoryReadStateStore(defaults: defaults),
            clientFactory: { MockSessionStoreClient(projects: [makeProject(id: "work")], sessions: []) }
        )
    }

    private func receipt(_ version: String, _ stamp: UInt64, first: CodexAppServerJSONValue = .null) -> CodexReadReceipt {
        CodexReadReceipt(.object(["revision": .string(version), "firstUnread": first]),
                         connectionID: connection, observed: stamp)!
    }

    private var manual: CodexAppServerJSONValue { .object(["type": .string("threadStart")]) }
    private var unread: CodexAppServerJSONValue {
        .object(["type": .string("turn"), "turnId": .string("early")])
    }

    private func session(_ receipt: CodexReadReceipt?, held: Bool = false, id: String = "s") -> AgentSession {
        var row = makeSession(id: id, projectID: "work", title: "示例任务", status: "history",
                              source: "codex", runtimeProvider: "codex", resumeID: id)
        row.writerHeldElsewhere = held
        row.codexStateConnection = connection
        row.codexReceipt = receipt
        return row
    }

    func testDesktopBoundaryRequiresLockAndExplicitTimestampAndRenewsSilentTurn() {
        func latest(_ end: CodexAppServerJSONValue?, held: Bool = true, start: Int64 = 990) -> CodexAppServerJSONValue {
            var turn: [String: CodexAppServerJSONValue] = [
                "id": .string("t"), "status": .string("interrupted"), "startedAt": .int(start)
            ]
            turn["completedAt"] = end
            return .object(["writerHeldElsewhere": .bool(held), "data": .array([.object(turn)])])
        }
        XCTAssertEqual(CodexDesktopTurn.evidence(latest(.null), previous: nil, now: now), .running("t"))
        XCTAssertEqual(CodexDesktopTurn.evidence(latest(nil), previous: .running("t"), now: now), .unknown)
        XCTAssertEqual(CodexDesktopTurn.evidence(latest(.null, held: false), previous: .running("t"), now: now), .unknown)
        XCTAssertEqual(CodexDesktopTurn.evidence(latest(.null, start: 100), previous: nil, now: now), .unknown)
        XCTAssertEqual(CodexDesktopTurn.evidence(latest(.null, start: 100), previous: .running("t"), now: now), .running("t"))
        XCTAssertEqual(CodexDesktopTurn.evidence(latest(.null, start: 100), previous: .unknown, now: now, observedProgress: true), .running("t"))
        XCTAssertEqual(CodexDesktopTurn.evidence(latest(.null, held: false), previous: .unknown, now: now, observedProgress: true), .unknown)
        XCTAssertEqual(CodexDesktopTurn.evidence(latest(.int(999)), previous: .running("t"), now: now), .ended("t"))
        XCTAssertNotEqual(CodexDesktopTurn.evidence(latest(.null), previous: .ended("t"), now: now), .running("t"))
    }

    func testOldOpenTurnNeedsProgressOnTheSameConnectionAndTurn() throws {
        func observed(_ id: String, _ date: Date, _ time: Date, on other: UUID? = nil) throws -> DesktopTurnSample {
            var row = session(nil, held: true)
            row.updatedAt = date
            row.codexStateConnection = other ?? connection
            return try XCTUnwrap(DesktopTurnSample(.object([
                "writerHeldElsewhere": .bool(true),
                "data": .array([.object([
                    "id": .string(id), "status": .string("interrupted"), "completedAt": .null
                ])])
            ]), session: row, now: time))
        }
        let early = now.addingTimeInterval(-15)
        let first = try observed("t", early, early)
        let progress = try observed("t", now, now)
        XCTAssertTrue(progress.advanced(since: first))
        XCTAssertFalse(progress.advanced(since: nil))
        XCTAssertFalse(try observed("t", early, now).advanced(since: first))
        XCTAssertFalse(try observed("other", now, now).advanced(since: first))
        XCTAssertFalse(try observed("t", now, now, on: UUID()).advanced(since: first))
        XCTAssertFalse(try observed("t", now, now.addingTimeInterval(60)).advanced(since: first))
    }

    func testRapidReturnWaitsForPriorEditWithoutAcknowledgingANewerResult() async throws {
        store.upsert(session(receipt("v", 1, first: unread)))
        store.selectedSessionID = "s"
        let target = VisibleSessionResult(
            lease: store.currentSelectionLease(), connectionID: connection,
            receipt: store.sessionsByID["s"]?.codexReceipt, local: nil, turnID: "latest", messageID: "m"
        )
        store.codexSessionSync.pendingEdits.insert("s")
        let wait = Task { await store.visibleSessionReadyToRead(target) }
        try await Task.sleep(for: .milliseconds(30))
        store.codexSessionSync.pendingEdits.remove("s")
        let result = await wait.value
        XCTAssertEqual(result?.id, "s")
        store.codexSessionSync.pendingEdits.insert("s")
        let stale = Task { await store.visibleSessionReadyToRead(target) }
        try await Task.sleep(for: .milliseconds(30))
        store.acceptReceipt(receipt("newer", 2, first: unread), for: "s")
        store.codexSessionSync.pendingEdits.remove("s")
        let invalidated = await stale.value
        XCTAssertNil(invalidated)
        XCTAssertTrue(store.unreadHistorySessionIDs.contains("s"))
        store.selectedSessionID = "other"
        store.selectedSessionID = "s"
        let previousVisit = await store.visibleSessionReadyToRead(target)
        XCTAssertNil(previousVisit)
    }

    func testReceiptBeforeCompletionIsHiddenDuringWorkAndRevealedWhileStillHeld() throws {
        store.upsert(session(receipt("a", 1), held: true))
        store.updateSession("s") { $0.desktopTurn = .running("t") }
        store.acceptReceipt(receipt("b", 2, first: unread), for: "s")
        let running = try XCTUnwrap(store.sessionsByID["s"])
        XCTAssertEqual(running.activityState, .running(.external))
        XCTAssertEqual(WorkspaceSessionGroup.of(running), .running)
        XCTAssertFalse(running.isRunning)
        XCTAssertNil(running.activeTurnID)
        XCTAssertFalse(store.isHistorySessionUnread(running))
        store.upsert(session(nil, held: true))
        XCTAssertEqual(store.sessionsByID["s"]?.desktopTurn, .running("t"))
        store.updateSession("s") { $0.desktopTurn = .ended("t") }
        let done = try XCTUnwrap(store.sessionsByID["s"])
        XCTAssertEqual(WorkspaceSessionGroup.of(done), .recent)
        XCTAssertTrue(store.isHistorySessionUnread(done))
        XCTAssertNotNil(store.historyCompletionObservedAtBySessionID["s"])
        store.markHistorySessionRead("s")
        XCTAssertTrue(store.isHistorySessionUnread(done))
    }

    func testExpiredEvidenceAndWriterExitCannotAnnounceCompletion() {
        store.upsert(session(nil, held: true))
        store.updateSession("s") { $0.desktopTurn = .running("t") }
        store.codexSessionSync.lastSuccess["s"] = now
        store.expireDesktopEvidence(now: now.addingTimeInterval(11))
        XCTAssertEqual(store.sessionsByID["s"]?.desktopTurn, .unknown)
        store.upsert(session(nil))
        XCTAssertNil(store.historyCompletionObservedAtBySessionID["s"])
    }

    func testExpiringDesktopEvidenceDoesNotRevealAnEarlyReceiptForTheOpenTurn() throws {
        store.upsert(session(receipt("read", 1), held: true))
        store.updateSession("s") { $0.desktopTurn = .running("early") }
        store.acceptReceipt(receipt("new", 2, first: unread), for: "s")
        store.codexSessionSync.lastSuccess["s"] = now
        store.expireDesktopEvidence(now: now.addingTimeInterval(11))

        let waiting = try XCTUnwrap(store.sessionsByID["s"])
        XCTAssertEqual(waiting.desktopTurn, .unknown)
        XCTAssertEqual(waiting.codexReceipt?.position, .turn("early"))
        XCTAssertFalse(store.isHistorySessionUnread(waiting))
        XCTAssertFalse(store.canChangeHistoryReadState(waiting))
        XCTAssertNil(store.historyCompletionObservedAtBySessionID["s"])

        store.updateSession("s") { $0.desktopTurn = .ended("early") }
        XCTAssertTrue(store.unreadHistorySessionIDs.contains("s"))
        XCTAssertNotNil(store.historyCompletionObservedAtBySessionID["s"])
    }

    func testExpiredDesktopTurnDoesNotHideManualOrEarlierUnreadMarks() {
        store.upsert(session(receipt("earlier", 1, first: unread), held: true))
        store.updateSession("s") { $0.desktopTurn = .running("later") }
        store.codexSessionSync.lastSuccess["s"] = now
        store.expireDesktopEvidence(now: now.addingTimeInterval(11))
        XCTAssertTrue(store.unreadHistorySessionIDs.contains("s"))
        store.acceptReceipt(receipt("manual", 2, first: manual), for: "s")
        XCTAssertTrue(store.unreadHistorySessionIDs.contains("s"))
        store.acceptReceipt(receipt("read", 3), for: "s")
        XCTAssertFalse(store.unreadHistorySessionIDs.contains("s"))
    }

    func testLocalFallbackTracksConfirmedDesktopTurnAcrossTimestampOnlyRefreshes() {
        var row = session(nil, held: true)
        row.updatedAt = now
        row.recencyAt = now
        store.upsert(row)
        store.updateSession("s") { $0.desktopTurn = .ended("first") }
        XCTAssertFalse(store.unreadHistorySessionIDs.contains("s"))

        row.updatedAt = now.addingTimeInterval(15)
        row.recencyAt = row.updatedAt
        store.upsert(row)
        XCTAssertEqual(store.sessionsByID["s"]?.desktopTurn, .ended("first"))
        XCTAssertFalse(store.unreadHistorySessionIDs.contains("s"))

        // 两次探测之间完成了另一轮。即使时间戳相同，明确的新终态也要亮点。
        store.updateSession("s") { $0.desktopTurn = .ended("second") }
        XCTAssertTrue(store.unreadHistorySessionIDs.contains("s"))
        store.markHistorySessionRead("s")
        store.upsert(row)
        XCTAssertFalse(store.unreadHistorySessionIDs.contains("s"))
    }

    func testReconfirmedDesktopEndDoesNotBecomeUnreadWhenWriterReleases() throws {
        func result(held: Bool) -> CodexAppServerJSONValue {
            .object([
                "writerHeldElsewhere": .bool(held),
                "data": .array([.object([
                    "id": .string("first"), "status": .string("completed"),
                    "startedAt": .int(990), "completedAt": .int(999)
                ])])
            ])
        }
        var row = session(nil, held: true)
        row.updatedAt = now
        store.upsert(row)
        store.desktopStatusRows.show(row.id)
        let initial = try XCTUnwrap(store.desktopProbes(now: now, activeConnection: connection).first)
        store.applyDesktopProbe(initial, result: result(held: true))
        XCTAssertEqual(store.historyReadStateBySessionID[row.id]?.readCompletion?.turnID, "first")

        // 稀疏列表只有 updatedAt 前移。后发的探测和释放时的最新回合均明确为原终态。
        row.updatedAt = now.addingTimeInterval(15)
        store.upsert(row)
        let recheck = try XCTUnwrap(store.desktopProbes(now: now.addingTimeInterval(16), activeConnection: connection).first)
        XCTAssertEqual(recheck.previous, .ended("first"))
        store.applyDesktopProbe(recheck, result: result(held: true))
        XCTAssertFalse(store.unreadHistorySessionIDs.contains(row.id))

        let release = try XCTUnwrap(store.desktopProbes(now: now.addingTimeInterval(32), activeConnection: connection).first)
        store.applyDesktopProbe(release, result: result(held: false))
        let released = try XCTUnwrap(store.sessionsByID[row.id])
        XCTAssertEqual(released.writerHeldElsewhere, false)
        XCTAssertNil(released.desktopTurn)
        XCTAssertNil(released.codexReceipt)
        XCTAssertNil(store.historyCompletionObservedAtBySessionID[row.id])
        XCTAssertFalse(store.isHistorySessionUnread(released), "同一条已读结果不应因释放占用而重新亮点")
    }

    func testReleaseProbePreservesManualUnreadAndCannotConsumeUnconfirmedActivity() throws {
        enum Scenario: CaseIterable { case manual, staleProbe, otherTurn, missingEnd, newTranscript }
        for scenario in Scenario.allCases {
            let id = String(describing: scenario)
            var row = session(nil, held: true, id: id)
            row.updatedAt = now
            store.upsert(row)
            store.updateSession(id) { $0.desktopTurn = .ended("first") }
            store.desktopStatusRows.show(id)
            if scenario == .manual { store.markHistorySessionUnread(id) }
            row.updatedAt = now.addingTimeInterval(15)
            if scenario == .newTranscript {
                row.externalSyncState = ExternalSessionSyncState(
                    activity: .busy, transcriptRevision: "v1:500:2",
                    transcriptUpdatedAt: row.updatedAt, lastSyncReason: .transcriptGrowth
                )
            }
            store.upsert(row)
            let probe = try XCTUnwrap(store.desktopProbes(now: now.addingTimeInterval(16)).first { $0.id == id })
            if scenario == .staleProbe {
                row.updatedAt = now.addingTimeInterval(30)
                store.upsert(row)
            }
            store.applyDesktopProbe(probe, result: .object([
                "writerHeldElsewhere": .bool(false),
                "data": .array([.object([
                    "id": .string(scenario == .otherTurn ? "second" : "first"),
                    "status": .string("completed"),
                    "completedAt": scenario == .missingEnd ? .null : .int(999)
                ])])
            ]))
            let released = try XCTUnwrap(store.sessionsByID[id])
            XCTAssertEqual(released.writerHeldElsewhere, false, id)
            XCTAssertTrue(store.isHistorySessionUnread(released), id)
            if scenario == .manual {
                XCTAssertEqual(store.historyReadStateBySessionID[id]?.manualUnreadCompletion?.turnID, "first")
            }
        }
    }

    func testRetainedEndDoesNotConsumeNextResultBeforeWriterRelease() {
        var row = session(nil, held: true)
        row.updatedAt = now
        row.recencyAt = now
        store.upsert(row)
        store.updateSession("s") { $0.desktopTurn = .ended("first") }

        row.updatedAt = now.addingTimeInterval(15)
        row.recencyAt = row.updatedAt
        row.externalSyncState = ExternalSessionSyncState(
            activity: .busy,
            transcriptRevision: "v1:500:2",
            transcriptUpdatedAt: row.updatedAt,
            lastSyncReason: .transcriptGrowth
        )
        store.upsert(row)
        XCTAssertFalse(store.unreadHistorySessionIDs.contains("s"))
        XCTAssertEqual(store.historyReadStateBySessionID["s"]?.latestCompletion?.recencyAt, now)

        row.writerHeldElsewhere = false
        row.externalSyncState = nil
        store.upsert(row)
        XCTAssertTrue(store.unreadHistorySessionIDs.contains("s"))
        XCTAssertNil(store.historyCompletionObservedAtBySessionID["s"])
    }

    /// 只替换传输，保留实际列表、AppStore 观察者、写入确认和批量复核的时间戳。
    func startReceiptGateway() async throws -> FakeCodexAppServerTransport {
        let (transport, row) = try await firstReceiptPage(pool: FakeCodexAppServerTransportPool(), withReceipt: true)
        store.upsert(row)
        XCTAssertEqual(store.sessionsByID["s"]?.codexReceipt?.revision, "z")
        return transport
    }

    private func firstReceiptPage(
        pool: FakeCodexAppServerTransportPool, withReceipt: Bool
    ) async throws -> (FakeCodexAppServerTransport, AgentSession) {
        let project = makeProject(id: "work")
        let endpoint = "https://receipts.example.test"
        let credential = UUID().uuidString
        let target = PreparedConnectionProfileTarget.newProfile(id: "fixture", displayName: "Fixture")
        let bundle = AppServerRuntimeBundle(
            endpoint: endpoint, token: credential,
            preparedConfig: makeDirectAppServerConfig(project: project, allowedMethods: [
                "initialize", "initialized", "thread/list", "thread/read", "thread/turns/list", "thread/readState/update"
            ]),
            transportFactory: { pool.make() }
        )
        let lease = PreparedHostLease(
            endpoint: endpoint, installationID: "fixture", profileTarget: target,
            profileRevision: nil, tokenFingerprint: connectionCredentialFingerprint(credential)
        )
        try await app.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: endpoint, activeEndpoint: endpoint, token: credential,
            profileTarget: target, installationID: "fixture",
            hostContext: PreparedHostContext(lease: lease, runtimeBundle: bundle, expiresAt: Date().addingTimeInterval(60))
        ))
        addTeardownBlock { await bundle.shutdownForHostSwitch() }
        let state = withReceipt ? #"{"revision":"z","firstUnread":null}"# : nil
        let (transport, result) = try await openReceiptConnection(bundle.codex, pool: pool, index: 0, state: state)
        return (transport, try XCTUnwrap(result.sessions.first))
    }

    private func openReceiptConnection(
        _ runtime: CodexAppServerSessionRuntime, pool: FakeCodexAppServerTransportPool, index: Int, state: String?
    ) async throws -> (FakeCodexAppServerTransport, SessionsPage) {
        let page = Task { try await runtime.sessionsPage(projectID: "work", cursor: nil, limit: 20) }
        let transport = try await waitForFakeAppServerTransport(in: pool, index: index)
        let initialize = try await waitForFakeAppServerRequest(transport, method: "initialize")
        transportResponse(transport, id: initialize.id, result: #"{"userAgent":"fake-codex","platformFamily":"macos"}"#)
        let list = try await waitForFakeAppServerRequest(transport, method: "thread/list")
        transportResponse(transport, id: list.id, result: receiptPage(state: state))
        return (transport, try await page.value)
    }

    private func receiptPage(state: String?) -> String {
        let row = appServerThreadJSON(
            id: "s", cwd: makeProject(id: "work").path, source: "appServer", updatedAt: 1_780_500_000
        )
        guard let state else { return #"{"data":[\#(row)],"nextCursor":null}"# }
        return #"{"data":[\#(row)],"nextCursor":null,"readStates":{"s":\#(state)}}"#
    }

    func testDeferredDirectoryPageCannotRetireReconnectedReceipt() async throws {
        try await checkDeferredDirectoryPage(withPriorReceipt: true)
    }

    func testDeferredFirstPageWithoutReceiptCannotRetireReconnectedReceipt() async throws {
        try await checkDeferredDirectoryPage(withPriorReceipt: false)
    }

    private func checkDeferredDirectoryPage(withPriorReceipt: Bool) async throws {
        let pool = FakeCodexAppServerTransportPool()
        let (oldTransport, prior) = try await firstReceiptPage(pool: pool, withReceipt: withPriorReceipt)
        let runtime = try XCTUnwrap(app.activeRuntimeBundle?.codex)
        let workspace = AgentWorkspace(project: makeProject(id: "work"))
        store.recentWorkspaces = [workspace]
        let scope = app.activeHostScope
        let generation = app.connectionGeneration
        let lineage = store.currentSessionListRequestLineage(workspace: workspace, hostScope: scope)
        if withPriorReceipt {
            store.upsert(prior)
            XCTAssertEqual(store.sessionsByID["s"]?.codexReceipt?.revision, "z")
        } else {
            // 旧连接的首个列表页尚未入库，不能依赖这条会话已经记住旧连接。
            XCTAssertNil(store.sessionsByID["s"])
            XCTAssertNotNil(prior.codexStateConnection)
            XCTAssertNil(prior.codexReceipt)
        }
        let owner = UUID()
        store.setSessionListScrollActive(true, owner: owner)
        store.commitOrDeferSessionLibraryDirectoryBatch(
            [SessionLibraryDirectoryBatchEntry(
                workspace: workspace, runtimeProvider: "codex",
                page: SessionsPage(sessions: [prior]), requestedCursor: nil, requestLineage: lineage
            )],
            hostScope: scope, generation: generation, consistency: .fastIndexed, restartsFromFirst: false,
            settlement: .completedDirectoryPhase
        )
        XCTAssertEqual(store.deferredSessionLibraryCommits.count, 1)

        oldTransport.failReceive()
        try await waitForRuntimeConnectionToBecomeUnavailable(runtime)
        let (active, page) = try await openReceiptConnection(
            runtime, pool: pool, index: 1, state: #"{"revision":"a","firstUnread":{"type":"threadStart"}}"#
        )
        let mark = try XCTUnwrap(page.sessions.first?.codexReceipt)
        XCTAssertNotEqual(mark.connectionID, prior.codexStateConnection)
        if withPriorReceipt {
            XCTAssertGreaterThan(mark.observed, try XCTUnwrap(prior.codexReceipt?.observed))
        }
        XCTAssertEqual(app.activeHostScope, scope)
        XCTAssertEqual(app.connectionGeneration, generation)
        XCTAssertTrue(store.applyWorkspaceSessionFirstPage(
            workspace: workspace, page: page, consistency: .fastIndexed, requestLineage: lineage
        ))
        XCTAssertEqual(store.sessionsByID["s"]?.codexReceipt, mark)
        store.setSessionListScrollActive(false, owner: owner)
        XCTAssertTrue(store.deferredSessionLibraryCommits.isEmpty)
        XCTAssertEqual(store.sessionsByID["s"]?.codexStateConnection, mark.connectionID)
        XCTAssertEqual(store.sessionsByID["s"]?.codexReceipt, mark)
        XCTAssertTrue(store.unreadHistorySessionIDs.contains("s"))
        try await pushReceipt(#"{"revision":"current","firstUnread":null}"#, over: active)
        XCTAssertEqual(store.sessionsByID["s"]?.codexReceipt?.revision, "current")
        XCTAssertFalse(store.unreadHistorySessionIDs.contains("s"))
    }

    func deferFirstDirectoryPage(_ first: AgentSession) -> UUID {
        let workspace = AgentWorkspace(project: makeProject(id: "work"))
        store.recentWorkspaces = [workspace]
        let scope = app.activeHostScope
        let lineage = store.currentSessionListRequestLineage(workspace: workspace, hostScope: scope)
        let owner = UUID()
        store.setSessionListScrollActive(true, owner: owner)
        store.commitOrDeferSessionLibraryDirectoryBatch(
            [SessionLibraryDirectoryBatchEntry(
                workspace: workspace, runtimeProvider: "codex", page: SessionsPage(sessions: [first]),
                requestedCursor: nil, requestLineage: lineage
            )],
            hostScope: scope, generation: app.connectionGeneration, consistency: .fastIndexed,
            restartsFromFirst: false, settlement: .completedDirectoryPhase
        )
        XCTAssertEqual(store.deferredSessionLibraryCommits.count, 1)
        return owner
    }

    private func showCachedReceiptPreview(_ first: AgentSession) throws -> AgentWorkspace {
        let workspace = AgentWorkspace(project: makeProject(id: "work"))
        store.recentWorkspaces = [workspace]
        let seed = store.session(first, in: workspace)
        XCTAssertTrue(store.sessionIndexDiskCache.save(
            profileID: app.activeHostScope.profileID, sessions: [seed], capturedAt: store.sessionListNow()
        ))
        store.hydrateSessionIndexFromDiskCacheIfNeeded()
        let preview = try XCTUnwrap(store.sessionsByID[first.id])
        XCTAssertTrue(store.isCachedPreviewSession(first.id))
        XCTAssertNil(preview.codexStateConnection)
        XCTAssertNil(preview.codexReceipt)
        return workspace
    }

    func testSelectingAPreviewCannotReadAResultBeforeLiveContentArrives() async throws {
        let (_, first) = try await firstReceiptPage(pool: FakeCodexAppServerTransportPool(), withReceipt: false)
        var prior = SessionHistoryReadState()
        prior.latestCompletion = SessionCompletionVersion(session: first)
        store.historyReadStateBySessionID[first.id] = prior
        _ = try showCachedReceiptPreview(first)
        let preview = try XCTUnwrap(store.sessionsByID[first.id])
        store.selectedSessionID = first.id
        XCTAssertTrue(store.isHistorySessionUnread(preview))
        XCTAssertFalse(store.readsHistoryOnSelection(preview))
        app.sessionIndexObserver?(first)
        XCTAssertNil(store.historyReadStateBySessionID[first.id]?.readCompletion)
        XCTAssertTrue(store.unreadHistorySessionIDs.contains(first.id))
        store.cancelPendingSessionIndexDiskCachePersist()
    }

    func testNotificationCannotReadCachedCompletionUntilLiveRowConfirmsIt() async throws {
        let (_, first) = try await firstReceiptPage(pool: FakeCodexAppServerTransportPool(), withReceipt: false)
        var prior = SessionHistoryReadState()
        prior.latestCompletion = SessionCompletionVersion(session: first, completedTurnID: "seen")
        store.historyReadStateBySessionID[first.id] = prior
        let workspace = try showCachedReceiptPreview(first)
        defer { store.cancelPendingSessionIndexDiskCachePersist() }
        let lease = try XCTUnwrap(store.commitSelection(
            projectID: workspace.id, sessionID: first.id, reason: .notification
        ))
        let reply = CodexHistoryMessage(
            id: "answer", role: "assistant", content: "旧回复", createdAt: now, turnID: "seen", itemID: "reply",
            sendStatus: .confirmed, turnLifecycle: .completed
        )
        store.conversationStore.replaceHistorySnapshot([reply], sessionID: first.id)
        let source = store.conversationStore.timelineSource(for: first.id)
        let visible = try XCTUnwrap(source.messages.last)
        let replyID = try XCTUnwrap(visible.stableID)
        store.deferredNotificationRead = (lease, replyID)
        func target() throws -> VisibleSessionResult {
            let row = try XCTUnwrap(store.sessionsByID[first.id])
            let completion = try XCTUnwrap(store.historyReadStateBySessionID[first.id]?.latestCompletion)
            return VisibleSessionResult(
                lease: lease, connectionID: row.codexStateConnection, receipt: nil,
                local: .init(completion: completion, revision: source.revision, replyID: replyID),
                turnID: "seen", messageID: ConversationTimelineItem.message(visible).id
            )
        }

        let previewTarget = try target()
        XCTAssertNil(previewTarget.connectionID)
        await store.acknowledgeVisibleResult(previewTarget) { true }
        XCTAssertTrue(store.unreadHistorySessionIDs.contains(first.id))
        XCTAssertEqual(store.deferredNotificationRead?.lease, lease)

        app.sessionIndexObserver?(first)
        XCTAssertFalse(store.isCachedPreviewSession(first.id))
        await store.acknowledgeVisibleResult(previewTarget) { true }
        XCTAssertTrue(store.unreadHistorySessionIDs.contains(first.id))
        await store.acknowledgeVisibleResult(try target()) { true }
        XCTAssertFalse(store.unreadHistorySessionIDs.contains(first.id))
        XCTAssertNil(store.deferredNotificationRead)
    }

    func testLiveTimestampWithoutRecencySupersedesCachedReadVersion() async throws {
        let (_, first) = try await firstReceiptPage(pool: FakeCodexAppServerTransportPool(), withReceipt: false)
        var cached = first
        let liveTime = try XCTUnwrap(first.updatedAt)
        cached.updatedAt = liveTime.addingTimeInterval(-60)
        cached.recencyAt = cached.updatedAt
        var prior = SessionHistoryReadState()
        prior.latestCompletion = SessionCompletionVersion(session: cached)
        prior.readCompletion = prior.latestCompletion
        store.historyReadStateBySessionID[cached.id] = prior
        _ = try showCachedReceiptPreview(cached)
        XCTAssertFalse(store.unreadHistorySessionIDs.contains(first.id))
        var live = first
        live.recencyAt = nil
        app.sessionIndexObserver?(live)
        let state = try XCTUnwrap(store.historyReadStateBySessionID[first.id])
        XCTAssertEqual(state.latestCompletion, SessionCompletionVersion(session: live))
        XCTAssertTrue(state.isUnread)
        XCTAssertNil(state.completionObservedAt)
        store.cancelPendingSessionIndexDiskCachePersist()
    }

    func testLiveSnapshotBeforeDeferredDirectoryBindsOnlyTheVisibleReceiptVersion() async throws {
        let (transport, first) = try await firstReceiptPage(pool: FakeCodexAppServerTransportPool(), withReceipt: true)
        let runtime = try XCTUnwrap(app.activeRuntimeBundle?.codex)
        let original = try XCTUnwrap(first.codexReceipt)
        _ = try showCachedReceiptPreview(first)
        let owner = deferFirstDirectoryPage(first)
        let receive = try XCTUnwrap(app.sessionIndexObserver)
        let delivered = expectation(description: "收到当前连接的实时行")
        app.sessionIndexObserver = { row in
            receive(row)
            if row.id == first.id { delivered.fulfill() }
        }
        defer { app.sessionIndexObserver = receive }
        await runtime.emit(.session(first))
        await fulfillment(of: [delivered], timeout: 4)
        XCTAssertFalse(store.isCachedPreviewSession(first.id))
        let live = try XCTUnwrap(store.sessionsByID[first.id])
        XCTAssertEqual(live.codexStateConnection, original.connectionID)
        XCTAssertEqual(live.codexStateConnectionCreatedAt, try XCTUnwrap(first.codexStateConnectionCreatedAt))
        XCTAssertEqual(live.codexReceipt, original)

        store.selectedSessionID = first.id
        try await pushReceipt(#"{"revision":"shown","firstUnread":{"type":"turn","turnId":"one"}}"#, over: transport)
        let shown = try XCTUnwrap(store.sessionsByID[first.id]?.codexReceipt)
        XCTAssertEqual(shown.revision, "shown")
        let target = VisibleSessionResult(
            lease: store.currentSelectionLease(), connectionID: original.connectionID,
            receipt: shown, local: nil, turnID: "one", messageID: "visible"
        )
        let ready = await store.visibleSessionReadyToRead(target)
        XCTAssertEqual(ready?.codexReceipt, shown)
        store.acceptReceipt(receipt("foreign", .max), for: first.id)
        XCTAssertEqual(store.sessionsByID[first.id]?.codexReceipt, shown)

        try await pushReceipt(#"{"revision":"later","firstUnread":{"type":"turn","turnId":"two"}}"#, over: transport)
        store.setSessionListScrollActive(false, owner: owner)
        XCTAssertTrue(store.deferredSessionLibraryCommits.isEmpty)
        XCTAssertEqual(store.sessionsByID[first.id]?.codexReceipt?.revision, "later")
        let stale = await store.visibleSessionReadyToRead(target)
        XCTAssertNil(stale)
        XCTAssertTrue(store.unreadHistorySessionIDs.contains(first.id))
        store.cancelPendingSessionIndexDiskCachePersist()
    }

    func testQueuedFillReplayCannotOvertakeLivePreviewConfirmation() async throws {
        let (transport, first) = try await firstReceiptPage(pool: FakeCodexAppServerTransportPool(), withReceipt: true)
        let workspace = try showCachedReceiptPreview(first)
        defer { store.cancelPendingSessionIndexDiskCachePersist() }
        let runtime = try XCTUnwrap(app.activeRuntimeBundle?.codex)
        let count = await transport.sentMessages().count
        let request = Task { try await runtime.sessionsPage(projectID: workspace.id, cursor: nil, limit: 20) }
        let list = try await waitForFakeAppServerRequest(transport, method: "thread/list", after: count)
        let mark = #"{"revision":"mark","firstUnread":{"type":"threadStart"}}"#
        transportResponse(transport, id: list.id, result: receiptPage(state: mark))
        let second = try await request.value
        let duplicate = try XCTUnwrap(second.sessions.first)
        let client = MockSessionStoreClient(
            projects: [workspace.project], sessions: [],
            workspacePages: [workspace.id: SessionsPage(sessions: [first], nextCursor: "next", hasMore: true)],
            cursorPages: ["next": second]
        )
        let page = try await store.sessionListPageFillingPresentationWindow(
            client: client, workspace: workspace, runtimeProvider: "codex", cursor: nil, limit: 2,
            consistency: .authoritative, source: .libraryIndex, expectedHostScope: app.activeHostScope
        )
        XCTAssertEqual(page.sessions.first?.codexPageReplacedRevisions, ["z"])
        store.setWorkspaceHorizontalScrollActive(true)
        store.commitOrDeferSessionLibraryDirectoryBatch(
            [SessionLibraryDirectoryBatchEntry(
                workspace: workspace, runtimeProvider: "codex", page: page, requestedCursor: nil, requestLineage: nil
            )],
            hostScope: app.activeHostScope, generation: app.connectionGeneration, consistency: .authoritative,
            restartsFromFirst: true, settlement: .firstUsablePage
        )
        XCTAssertTrue(store.isCachedPreviewSession(first.id))
        let replay = #"{"revision":"z","firstUnread":null}"#
        try await pushReceipt(replay, over: transport)
        // 额度等更新来自 Runtime 的单页快照，尚未携带 Store 补页时合并的替换记录。
        XCTAssertTrue(duplicate.codexPageReplacedRevisions.isEmpty)
        let receive = try XCTUnwrap(app.sessionIndexObserver)
        let delivered = expectation(description: "同连接实时行先于停滚到达")
        app.sessionIndexObserver = { row in
            receive(row)
            if row.id == first.id { delivered.fulfill() }
        }
        defer { app.sessionIndexObserver = receive }
        await runtime.emit(.session(duplicate))
        await fulfillment(of: [delivered], timeout: 4)
        XCTAssertFalse(store.isCachedPreviewSession(first.id))
        XCTAssertEqual(store.sessionsByID[first.id]?.codexReceipt?.position, .manual)
        try await pushReceipt(replay, over: transport)
        XCTAssertTrue(store.unreadHistorySessionIDs.contains(first.id))
        store.setWorkspaceHorizontalScrollActive(false)
        XCTAssertTrue(store.codexSessionSync.deferredNotices.isEmpty)
        XCTAssertEqual(store.sessionsByID[first.id]?.codexReceipt?.position, .manual)
        let pending = try XCTUnwrap(store.codexSessionSync.receiptOrder[first.id]?.pendingConfirmation)
        XCTAssertEqual(pending.revision, "z")
        store.desktopStatusRows.show(first.id)
        try await checkReceipt(over: transport, result: receiptPage(state: replay))
        XCTAssertFalse(store.unreadHistorySessionIDs.contains(first.id))
    }

    func testDeferredDirectoryDuplicateKeepsReceiptWhenReplacingCachedPreview() async throws {
        let (transport, first) = try await firstReceiptPage(pool: FakeCodexAppServerTransportPool(), withReceipt: true)
        let workspace = try showCachedReceiptPreview(first)
        var duplicate = first
        duplicate.title = "后页标题"
        duplicate.codexReceipt = nil
        store.setWorkspaceHorizontalScrollActive(true)
        store.commitOrDeferSessionLibraryDirectoryBatch(
            [SessionLibraryDirectoryBatchEntry(
                workspace: workspace, runtimeProvider: "codex", page: SessionsPage(sessions: [first, duplicate]),
                requestedCursor: nil, requestLineage: nil
            )],
            hostScope: app.activeHostScope, generation: app.connectionGeneration,
            consistency: .authoritative, restartsFromFirst: true, settlement: .completedDirectoryPhase
        )
        try await pushReceipt(#"{"revision":"newer","firstUnread":{"type":"threadStart"}}"#, over: transport)
        XCTAssertTrue(store.isCachedPreviewSession(first.id))
        XCTAssertNil(store.sessionsByID[first.id]?.codexReceipt)
        XCTAssertEqual(store.codexSessionSync.deferredNotices.count, 1)
        store.setWorkspaceHorizontalScrollActive(false)

        let result = try XCTUnwrap(store.sessionsByID[first.id])
        XCTAssertEqual(store.sessions.map(\.id), [first.id])
        XCTAssertFalse(store.isCachedPreviewSession(first.id))
        XCTAssertEqual(result.title, duplicate.title)
        XCTAssertEqual(result.codexReceipt?.revision, "newer")
        XCTAssertTrue(store.isHistorySessionUnread(result))
        XCTAssertTrue(store.codexSessionSync.deferredNotices.isEmpty)
        store.cancelPendingSessionIndexDiskCachePersist()
    }

    func testSwitchDoesNotApplyQueuedPageOrReceiptToMatchingCachedThreadOnAnotherHost() async throws {
        let (transport, first) = try await firstReceiptPage(pool: FakeCodexAppServerTransportPool(), withReceipt: true)
        let old = try XCTUnwrap(first.codexReceipt)
        let previous = app.activeHostScope
        let generation = app.connectionGeneration
        let workspace = try showCachedReceiptPreview(first)
        let owner = deferFirstDirectoryPage(first)
        try await pushReceipt(#"{"revision":"queued","firstUnread":{"type":"threadStart"}}"#, over: transport)
        XCTAssertEqual(store.codexSessionSync.deferredNotices.count, 1)

        let target = "another"
        store.recentWorkspaceStore.save([workspace], profileID: target)
        var running = session(receipt("local", 1, first: manual), held: true, id: first.id)
        running.desktopTurn = .running("old-turn")
        XCTAssertTrue(store.sessionIndexDiskCache.save(profileID: target, sessions: [running]))
        _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
            endpoint: "https://another.example.test", token: UUID().uuidString,
            profileTarget: .newProfile(id: target, displayName: "Another"), installationID: "another-installation"
        ))
        XCTAssertEqual(app.activeHostScope.profileID, target)
        XCTAssertNotEqual(app.connectionGeneration, generation)
        store.setSessionListScrollActive(false, owner: owner)
        XCTAssertTrue(store.deferredSessionLibraryCommits.isEmpty)
        XCTAssertTrue(store.codexSessionSync.deferredNotices.isEmpty)
        store.commitSessionLibraryDirectoryBatch(
            [SessionLibraryDirectoryBatchEntry(
                workspace: workspace, runtimeProvider: "codex", page: SessionsPage(sessions: [first]),
                requestedCursor: nil, requestLineage: nil
            )],
            hostScope: previous, generation: generation, consistency: .authoritative,
            restartsFromFirst: true, settlement: .completedDirectoryPhase
        )
        let preview = try XCTUnwrap(store.sessionsByID[first.id])
        XCTAssertTrue(store.isCachedPreviewSession(first.id))
        XCTAssertNil(preview.codexStateConnection)
        XCTAssertNil(preview.codexReceipt)
        XCTAssertNil(preview.desktopTurn)
        XCTAssertFalse(preview.isRunning)
        XCTAssertFalse(store.isHistorySessionUnread(preview))

        let current = receipt("current", 2, first: manual)
        app.sessionIndexObserver?(session(current, held: true, id: first.id))
        app.codexReceiptObserver?(first.id, old)
        let live = try XCTUnwrap(store.sessionsByID[first.id])
        XCTAssertEqual(live.codexStateConnection, current.connectionID)
        XCTAssertEqual(live.codexReceipt, current)
        XCTAssertEqual(live.desktopTurn, .unknown)
        XCTAssertNil(store.historyCompletionObservedAtBySessionID[first.id])
        store.cancelPendingSessionIndexDiskCachePersist()
    }

    func testRevokedCachedPreviewCannotReturnWithDeferredPageOrLateReceipt() async throws {
        let (transport, first) = try await firstReceiptPage(pool: FakeCodexAppServerTransportPool(), withReceipt: true)
        _ = try showCachedReceiptPreview(first)
        let owner = deferFirstDirectoryPage(first)
        try await pushReceipt(#"{"revision":"queued","firstUnread":{"type":"threadStart"}}"#, over: transport)
        XCTAssertEqual(store.codexSessionSync.deferredNotices.count, 1)
        let profile = app.activeHostScope.profileID
        app.markCredentialsInvalid()
        XCTAssertTrue(store.deferredSessionLibraryCommits.isEmpty)
        XCTAssertTrue(store.codexSessionSync.deferredNotices.isEmpty)
        store.setSessionListScrollActive(false, owner: owner)
        XCTAssertNil(store.sessionsByID[first.id])
        store.mergeSessionPage([first])
        try await pushReceipt(#"{"revision":"late","firstUnread":{"type":"threadStart"}}"#, over: transport)
        XCTAssertNil(store.sessionsByID[first.id])
        XCTAssertFalse(store.unreadHistorySessionIDs.contains(first.id))
        XCTAssertNil(store.sessionIndexDiskCache.load(profileID: profile))
    }

    func testReplacementPageDeduplicatesCachedRowsWithoutDroppingFirstReceipt() async throws {
        let (_, first) = try await firstReceiptPage(pool: FakeCodexAppServerTransportPool(), withReceipt: true)
        let workspace = try showCachedReceiptPreview(first)
        var duplicate = first
        duplicate.codexReceipt = nil
        duplicate.title = "最后一行"
        XCTAssertTrue(store.applyWorkspaceSessionFirstPage(
            workspace: workspace, page: SessionsPage(sessions: [first, duplicate]), consistency: .authoritative
        ))
        let current = try XCTUnwrap(store.sessionsByID[first.id])
        XCTAssertEqual(store.sessions.map(\.id), [first.id])
        XCTAssertEqual(current.title, duplicate.title)
        XCTAssertEqual(current.codexReceipt, try XCTUnwrap(first.codexReceipt))
        XCTAssertFalse(store.isCachedPreviewSession(first.id))
        store.cancelPendingSessionIndexDiskCachePersist()
    }

    func testSubscribedSnapshotReplacesPreviewBeforeTheDirectoryArrives() async throws {
        let (transport, first) = try await firstReceiptPage(pool: FakeCodexAppServerTransportPool(), withReceipt: true)
        _ = try showCachedReceiptPreview(first)
        let preview = try XCTUnwrap(store.sessionsByID[first.id])
        _ = store.sessionForExplicitSelection(preview)
        XCTAssertTrue(store.isCachedPreviewSession(first.id), "选择时的本地回填没有联机证据")
        store.selectedSessionID = first.id
        store.connectedSessionID = first.id
        app.sessionIndexObserver?(first)
        XCTAssertTrue(store.isCachedPreviewSession(first.id), "已订阅的行只由详情事件提交")
        let lease = HostSessionLease(hostScope: app.activeHostScope, sessionID: first.id)
        #if DEBUG
        let before = store.historyReadSyncCountForTesting
        #endif
        await store.applyRuntimeEvent(.session(first), lease: lease, sendsNotification: false)
        #if DEBUG
        XCTAssertEqual(store.historyReadSyncCountForTesting, before + 1)
        #endif
        XCTAssertFalse(store.isCachedPreviewSession(first.id))
        XCTAssertFalse(store.isShowingCachedSessionIndex)
        XCTAssertEqual(store.sessionsByID[first.id]?.codexReceipt, try XCTUnwrap(first.codexReceipt))
        try await pushReceipt(#"{"revision":"current","firstUnread":{"type":"threadStart"}}"#, over: transport)
        XCTAssertTrue(store.unreadHistorySessionIDs.contains(first.id))
        store.cancelPendingSessionIndexDiskCachePersist()
    }

    func testPushBeforeDeferredFirstDirectoryPageSurvivesCommit() async throws {
        let (transport, first) = try await firstReceiptPage(pool: FakeCodexAppServerTransportPool(), withReceipt: false)
        let active = try XCTUnwrap(first.codexStateConnection)
        XCTAssertNil(first.codexReceipt)
        let owner = deferFirstDirectoryPage(first)
        try await pushReceipt(#"{"revision":"new","firstUnread":{"type":"threadStart"}}"#, over: transport)
        XCTAssertNil(store.sessionsByID["s"], "推送本身不能创建列表行")

        store.setSessionListScrollActive(false, owner: owner)
        XCTAssertTrue(store.deferredSessionLibraryCommits.isEmpty)
        let row = try XCTUnwrap(store.sessionsByID["s"])
        XCTAssertEqual(row.codexStateConnection, active)
        XCTAssertEqual(row.codexReceipt?.connectionID, active)
        XCTAssertEqual(row.codexReceipt?.revision, "new")
        XCTAssertTrue(store.isHistorySessionUnread(row))
    }

    func testDeferredProjectPollPreservesPushWhenCountingPaginatedRows() async throws {
        let (transport, first) = try await firstReceiptPage(pool: FakeCodexAppServerTransportPool(), withReceipt: true)
        let workspace = AgentWorkspace(project: makeProject(id: "work"))
        let page = SessionsPage(sessions: [first], nextCursor: "next", hasMore: true)
        let client = MockSessionStoreClient(
            projects: [workspace.project], sessions: [], workspacePages: [workspace.id: page]
        )
        store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(), clientFactory: { client }
        )
        store.recentWorkspaces = [workspace]
        store.setSelectedProjectID(workspace.id)
        store.upsert(session(nil, id: "existing"))
        let owner = UUID()
        store.setSessionListScrollActive(true, owner: owner)
        await store.refreshSessions(forProjectID: workspace.id, showLoading: false, isBackgroundPoll: true)
        XCTAssertEqual(store.deferredSessionLibraryCommits.count, 1)
        try await pushReceipt(#"{"revision":"new","firstUnread":{"type":"turn","turnId":"latest"}}"#, over: transport)
        XCTAssertNil(store.sessionsByID["s"])

        // 有下一页时先统计首屏行数，再合并页面。计数不应先取走未入库行的通知。
        store.setSessionListScrollActive(false, owner: owner)
        let row = try XCTUnwrap(store.sessionsByID["s"])
        XCTAssertEqual(row.codexReceipt?.position, .turn("latest"))
        XCTAssertTrue(store.isHistorySessionUnread(row))
        XCTAssertTrue(store.codexSessionSync.deferredNotices.isEmpty)
    }

    func testDiscardedPageScanDoesNotConsumePendingDirectoryReceipt() async throws {
        let (transport, first) = try await firstReceiptPage(pool: FakeCodexAppServerTransportPool(), withReceipt: false)
        let owner = deferFirstDirectoryPage(first)
        try await pushReceipt(#"{"revision":"new","firstUnread":{"type":"threadStart"}}"#, over: transport)

        // 另一条分页链只收集相同会话，尚未提交就失效。原有目录页仍应能消费推送。
        let workspace = try XCTUnwrap(store.recentWorkspaces.first)
        let client = MockSessionStoreClient(
            projects: [workspace.project], sessions: [], workspacePages: [workspace.id: SessionsPage(sessions: [first])]
        )
        let scanned = try await store.sessionListPageFillingPresentationWindow(
            client: client, workspace: workspace, runtimeProvider: "codex", cursor: nil, limit: 1,
            consistency: .authoritative, source: .selectedProject, expectedHostScope: app.activeHostScope
        )
        XCTAssertEqual(scanned.sessions.map(\.id), ["s"])
        XCTAssertNil(store.sessionsByID["s"])
        store.setSessionListScrollActive(false, owner: owner)
        let row = try XCTUnwrap(store.sessionsByID["s"])
        XCTAssertEqual(row.codexReceipt?.position, .manual)
        XCTAssertTrue(store.isHistorySessionUnread(row))
    }

    func testCachedWorkspacePagePublishesPendingReceiptInStoreAndResult() async throws {
        let (transport, first) = try await firstReceiptPage(pool: FakeCodexAppServerTransportPool(), withReceipt: true)
        let workspace = AgentWorkspace(project: makeProject(id: "work"))
        let client = MockSessionStoreClient(
            projects: [workspace.project], sessions: [], workspacePages: [workspace.id: SessionsPage(sessions: [first])]
        )
        let clock = now
        store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, sessionListNow: { clock }
        )
        store.recentWorkspaces = [workspace]
        _ = try await store.sessionListFirstPage(
            workspace: workspace, limit: 1, reuseRecent: false, consistency: .authoritative,
            source: .workspaceForeground, runtimeProvider: "codex"
        )
        let owner = deferFirstDirectoryPage(first)
        try await pushReceipt(#"{"revision":"new","firstUnread":{"type":"threadStart"}}"#, over: transport)

        let page = try await store.workspaceRuntimeSessionsPage(
            projectID: workspace.id, runtimeProvider: "codex", cursor: nil, limit: 1
        )
        XCTAssertEqual(client.requestedWorkspaceIDs, [workspace.id])
        XCTAssertEqual(page.sessions.first?.codexReceipt?.position, .manual)
        XCTAssertEqual(store.sessionsByID["s"]?.codexReceipt, page.sessions.first?.codexReceipt)
        store.setSessionListScrollActive(false, owner: owner)
        XCTAssertTrue(store.unreadHistorySessionIDs.contains("s"))
    }

    func testRetiredConnectionCannotDeliverDeferredNotice() async throws {
        let pool = FakeCodexAppServerTransportPool()
        let (initial, first) = try await firstReceiptPage(pool: pool, withReceipt: false)
        let runtime = try XCTUnwrap(app.activeRuntimeBundle?.codex)
        let owner = deferFirstDirectoryPage(first)
        try await pushReceipt(#"{"revision":"old","firstUnread":{"type":"threadStart"}}"#, over: initial)
        initial.failReceive()
        try await waitForRuntimeConnectionToBecomeUnavailable(runtime)
        let (active, page) = try await openReceiptConnection(runtime, pool: pool, index: 1, state: nil)
        store.setSessionListScrollActive(false, owner: owner)
        XCTAssertNil(store.sessionsByID["s"]?.codexReceipt, "旧连接退役后不能再消费暂存推送")
        store.upsert(try XCTUnwrap(page.sessions.first))
        XCTAssertNil(store.sessionsByID["s"]?.codexReceipt)
        try await pushReceipt(#"{"revision":"current","firstUnread":null}"#, over: active)
        XCTAssertEqual(store.sessionsByID["s"]?.codexReceipt?.revision, "current")
    }

    func testDiscardedDirectoryPageDropsNoticeAndUnknownPushCannotSeedRow() async throws {
        let (transport, first) = try await firstReceiptPage(pool: FakeCodexAppServerTransportPool(), withReceipt: false)
        let owner = deferFirstDirectoryPage(first)
        try await pushReceipt(#"{"revision":"discarded","firstUnread":{"type":"threadStart"}}"#, over: transport)
        var other = session(nil, id: "other")
        other.copyCodexConnection(from: first)
        let notice = try XCTUnwrap(CodexReadReceipt(
            .object(["revision": .string("unknown"), "firstUnread": manual]),
            connectionID: try XCTUnwrap(first.codexStateConnection), observed: DispatchTime.now().uptimeNanoseconds
        ))
        app.codexReceiptObserver?("other", notice)
        store.upsert(other)
        XCTAssertNil(store.sessionsByID["other"]?.codexReceipt)
        store.recentWorkspaces = []
        store.setSessionListScrollActive(false, owner: owner)
        XCTAssertNil(store.sessionsByID["s"])
        store.upsert(first)
        XCTAssertNil(store.sessionsByID["s"]?.codexReceipt)
    }

    func testNewerListSnapshotWinsOverDeferredNotice() async throws {
        let (transport, first) = try await firstReceiptPage(pool: FakeCodexAppServerTransportPool(), withReceipt: false)
        let owner = deferFirstDirectoryPage(first)
        try await pushReceipt(#"{"revision":"old","firstUnread":{"type":"threadStart"}}"#, over: transport)
        let runtime = try XCTUnwrap(app.activeRuntimeBundle?.codex)
        let count = await transport.sentMessages().count
        let refresh = Task { try await runtime.sessionsPage(projectID: "work", cursor: nil, limit: 20) }
        let list = try await waitForFakeAppServerRequest(transport, method: "thread/list", after: count)
        transportResponse(transport, id: list.id, result: receiptPage(state: #"{"revision":"fresh","firstUnread":null}"#))
        let page = try await refresh.value
        store.upsert(try XCTUnwrap(page.sessions.first))
        store.setSessionListScrollActive(false, owner: owner)
        XCTAssertEqual(store.sessionsByID["s"]?.codexReceipt?.revision, "fresh")
        XCTAssertFalse(store.unreadHistorySessionIDs.contains("s"))
    }

    func testWarmRestoredReceiptRemainsRefreshableAfterReconnectWithoutReceipt() throws {
        let mark = receipt("old", 1, first: manual)
        // 切回主机时直接恢复会话数组，不会同时恢复连接的回执顺序表。
        store.sessions = [session(mark)]
        store.desktopStatusRows.show("s")
        let active = UUID()
        var fresh = session(nil)
        fresh.codexStateConnection = active
        store.upsert(fresh)

        let row = try XCTUnwrap(store.sessionsByID["s"])
        XCTAssertEqual(row.codexStateConnection, active)
        XCTAssertEqual(row.codexReceipt, mark)
        XCTAssertFalse(store.canChangeHistoryReadState(row))
        XCTAssertTrue(store.staleVisibleReceiptBatch(
            activeConnection: active, uptime: mark.observed + 34_000_000_000
        ).isEmpty)
        XCTAssertEqual(store.staleVisibleReceiptBatch(
            activeConnection: active, uptime: mark.observed + 36_000_000_000
        ), ["s"])
    }

    func testReconnectWithoutReceiptAcceptsCurrentPushAfterTwoHandovers() async throws {
        let pool = FakeCodexAppServerTransportPool()
        let (initial, firstPage) = try await firstReceiptPage(pool: pool, withReceipt: false)
        let runtime = try XCTUnwrap(app.activeRuntimeBundle?.codex)
        store.upsert(firstPage)
        try await pushReceipt(#"{"revision":"mark","firstUnread":{"type":"threadStart"}}"#, over: initial)
        let mark = try XCTUnwrap(store.sessionsByID["s"]?.codexReceipt)

        var active = initial
        for index in 1...2 {
            active.failReceive()
            try await waitForRuntimeConnectionToBecomeUnavailable(runtime)
            let (next, page) = try await openReceiptConnection(runtime, pool: pool, index: index, state: nil)
            let fresh = try XCTUnwrap(page.sessions.first)
            let prior = try XCTUnwrap(store.sessionsByID["s"])
            XCTAssertNil(fresh.codexReceipt)
            XCTAssertNotEqual(fresh.codexStateConnection, prior.codexStateConnection)
            store.upsert(store.preservingScannedContent(prior, refreshing: fresh))
            let current = try XCTUnwrap(store.sessionsByID["s"])
            XCTAssertEqual(current.codexStateConnection, fresh.codexStateConnection)
            XCTAssertEqual(current.codexReceipt, mark)
            XCTAssertFalse(store.canChangeHistoryReadState(current))
            active = next
        }

        // 连接 C 也没带回执。仅记住刚退役的 B 无法识别迟到的 A。
        let currentID = await runtime.activeStateConnectionID
        store.upsert(firstPage)
        XCTAssertEqual(store.sessionsByID["s"]?.codexStateConnection, currentID)
        try await pushReceipt(#"{"revision":"current","firstUnread":null}"#, over: active)
        XCTAssertEqual(store.sessionsByID["s"]?.codexReceipt?.revision, "current")
        XCTAssertFalse(store.unreadHistorySessionIDs.contains("s"))
    }

    func testSameConnectionWithoutReceiptKeepsScannedRowUnchanged() async throws {
        let pool = FakeCodexAppServerTransportPool()
        let (transport, first) = try await firstReceiptPage(pool: pool, withReceipt: false)
        let runtime = try XCTUnwrap(app.activeRuntimeBundle?.codex)
        let count = await transport.sentMessages().count
        let refresh = Task { try await runtime.sessionsPage(projectID: "work", cursor: nil, limit: 20) }
        let list = try await waitForFakeAppServerRequest(transport, method: "thread/list", after: count)
        transportResponse(transport, id: list.id, result: receiptPage(state: nil))
        let page = try await refresh.value
        let row = try XCTUnwrap(page.sessions.first)
        XCTAssertEqual(store.preservingScannedContent(first, refreshing: row), first)
    }

    func testLateReceiptOnReplacedConnectionPreservesCurrentOrder() throws {
        // The delayed page can be the first page ever seen from its connection.
        let oldPage = session(receipt("z", 1))
        let active = UUID()
        func fresh(_ version: String, _ stamp: UInt64, _ first: CodexAppServerJSONValue) -> CodexReadReceipt {
            CodexReadReceipt(.object(["revision": .string(version), "firstUnread": first]),
                             connectionID: active, observed: stamp)!
        }
        var current = session(fresh("start", 3, .null))
        current.codexStateConnection = active
        store.upsert(current)
        let notify = try XCTUnwrap(app.codexReceiptObserver)
        notify("s", fresh("a", 4, manual))
        store.upsert(oldPage)
        XCTAssertEqual(store.sessionsByID["s"]?.codexStateConnection, active)
        XCTAssertEqual(store.codexSessionSync.receiptOrder["s"]?.newest, 4)
        notify("s", fresh("start", 5, .null))
        XCTAssertTrue(store.unreadHistorySessionIDs.contains("s"))
        notify("s", fresh("b", 6, .null))
        XCTAssertEqual(store.sessionsByID["s"]?.codexReceipt?.revision, "b")
    }

    func testMissingReceiptFromRetiredConnectionCannotDisplaceNewConnection() throws {
        let missing = session(nil)
        store.upsert(session(receipt("prior", 1)))
        let next = UUID()
        var current = session(CodexReadReceipt(
            .object(["revision": .string("a"), "firstUnread": manual]), connectionID: next, observed: 4
        ))
        current.codexStateConnection = next
        store.upsert(current)
        store.upsert(missing)
        XCTAssertEqual(store.sessionsByID["s"]?.codexStateConnection, next)
        XCTAssertEqual(store.sessionsByID["s"]?.codexReceipt?.position, .manual)
        var reconnected = session(nil)
        reconnected.codexStateConnection = UUID()
        store.upsert(reconnected)
        let saved = try XCTUnwrap(store.sessionsByID["s"])
        XCTAssertEqual(saved.codexStateConnection, reconnected.codexStateConnection)
        XCTAssertEqual(saved.codexReceipt?.position, .manual)
        XCTAssertFalse(store.canChangeHistoryReadState(saved))
    }

    func pushReceipt(_ state: String, over transport: FakeCodexAppServerTransport) async throws {
        let receive = try XCTUnwrap(app.codexReceiptObserver)
        let delivered = expectation(description: "receipt delivered to the active store")
        app.codexReceiptObserver = { id, receipt in
            receive(id, receipt)
            delivered.fulfill()
        }
        defer { app.codexReceiptObserver = receive }
        transport.enqueue(#"{"method":"thread/readState/changed","params":{"threadId":"s","readState":\#(state)}}"#)
        await fulfillment(of: [delivered], timeout: 4)
    }

    func testRepeatedNotificationDoesNotSuppressInFlightEditOrLetOlderPageWin() async throws {
        let transport = try await startReceiptGateway()
        let current = try XCTUnwrap(store.sessionsByID["s"])
        let seen = try XCTUnwrap(current.codexReceipt)
        let edit = Task { await store.submitReceipt(current, read: false, visibleTurn: nil) }
        let update = try await waitForFakeAppServerRequest(transport, method: "thread/readState/update")
        XCTAssertEqual(update.params?["expectedRevision"], .string("z"))
        let pageStamp = DispatchTime.now().uptimeNanoseconds
        try await pushReceipt(#"{"revision":"z","firstUnread":null}"#, over: transport)
        XCTAssertEqual(store.codexSessionSync.receiptOrder["s"]?.newest, seen.observed)
        transportResponse(transport, id: update.id, result: #"{"readState":{"revision":"a","firstUnread":{"type":"threadStart"}}}"#)
        await edit.value
        XCTAssertTrue(store.unreadHistorySessionIDs.contains("s"))
        var oldPage = current
        oldPage.codexReceipt = CodexReadReceipt(
            .object(["revision": .string("z")]), connectionID: seen.connectionID, observed: pageStamp
        )
        store.upsert(oldPage)
        XCTAssertEqual(store.sessionsByID["s"]?.codexReceipt?.revision, "a")
    }

    func testReplayedReadDoesNotClearNewManualMarkBeforeConfirmation() async throws {
        let transport = try await startReceiptGateway()
        store.selectedSessionID = "s"
        try await pushReceipt(#"{"revision":"a","firstUnread":{"type":"threadStart"}}"#, over: transport)
        let mark = try XCTUnwrap(store.sessionsByID["s"]?.codexReceipt)
        XCTAssertEqual(mark.position, .manual)
        let messages = await transport.sentMessages().count
        try await pushReceipt(#"{"revision":"z","firstUnread":null}"#, over: transport)
        XCTAssertEqual(store.sessionsByID["s"]?.codexReceipt, mark)
        XCTAssertTrue(store.unreadHistorySessionIDs.contains("s"))
        XCTAssertEqual(store.codexSessionSync.manualUnread["s"], store.currentSelectionLease())
        let after = await transport.sentMessages().count
        XCTAssertEqual(after, messages)
        try await checkReceipt(
            over: transport, result: receiptPage(state: #"{"revision":"z","firstUnread":null}"#),
            during: { try await self.pushReceipt(#"{"revision":"z","firstUnread":null}"#, over: transport) }
        )
        XCTAssertEqual(store.sessionsByID["s"]?.codexReceipt?.revision, "z", "权威复核允许真正的撤销")
        XCTAssertFalse(store.unreadHistorySessionIDs.contains("s"))
        XCTAssertNil(store.codexSessionSync.manualUnread["s"])
    }

    func testDifferentNoticeDuringReceiptCheckRequiresNewerSnapshot() async throws {
        let transport = try await startReceiptGateway()
        store.selectedSessionID = "s"
        let earlier = #"{"revision":"b","firstUnread":{"type":"turn","turnId":"early"}}"#
        let read = #"{"revision":"z","firstUnread":null}"#
        try await pushReceipt(earlier, over: transport)
        try await pushReceipt(#"{"revision":"a","firstUnread":{"type":"threadStart"}}"#, over: transport)
        let mark = try XCTUnwrap(store.sessionsByID["s"]?.codexReceipt)
        try await pushReceipt(read, over: transport)

        // 这次查询只能复核 z，不能证明查询发出后又收到的 b 也已过期。
        try await checkReceipt(
            over: transport, result: receiptPage(state: read),
            during: { try await self.pushReceipt(earlier, over: transport) }
        )
        XCTAssertEqual(store.sessionsByID["s"]?.codexReceipt, mark)
        XCTAssertTrue(store.unreadHistorySessionIDs.contains("s"))
        XCTAssertEqual(store.codexSessionSync.manualUnread["s"], store.currentSelectionLease())
        let pending = store.staleVisibleReceiptBatch(
            activeConnection: mark.connectionID, uptime: DispatchTime.now().uptimeNanoseconds
        )
        XCTAssertEqual(pending, ["s"])
        guard !pending.isEmpty else { return }
        store.codexSessionSync.lastBatch = .distantPast
        try await checkReceipt(over: transport, result: receiptPage(state: earlier))
        XCTAssertEqual(store.sessionsByID["s"]?.codexReceipt?.position, .turn("early"))
        XCTAssertNil(store.codexSessionSync.manualUnread["s"])
    }

    private func checkReceipt(
        over transport: FakeCodexAppServerTransport, result: String?, during: () async throws -> Void = {}
    ) async throws {
        let bundle = try XCTUnwrap(app.activeRuntimeBundle)
        let active = try XCTUnwrap(store.sessionsByID["s"]?.codexStateConnection)
        let count = await transport.sentMessages().count
        let refresh = Task {
            await store.refreshStaleVisibleReceipts(bundle: bundle, scope: app.activeHostScope, activeConnection: active)
        }
        let request = try await waitForFakeAppServerRequest(transport, method: "thread/list", after: count)
        XCTAssertEqual(request.params?["includedThreadIds"], .array([.string("s")]))
        XCTAssertEqual(request.params?["useStateDbOnly"], .bool(true))
        try await during()
        if let result {
            transportResponse(transport, id: request.id, result: result)
        } else {
            transportErrorResponse(transport, id: request.id, code: -32603, message: "fixture failure")
        }
        await refresh.value
        let after = await transport.sentMessages().count
        XCTAssertEqual(after, count + 1, "复核只读，不重发用户操作")
    }

    func testRealChangeDuringEditStillWinsOverLateAcknowledgement() async throws {
        let transport = try await startReceiptGateway()
        let current = try XCTUnwrap(store.sessionsByID["s"])
        let edit = Task { await store.submitReceipt(current, read: false, visibleTurn: nil) }
        let update = try await waitForFakeAppServerRequest(transport, method: "thread/readState/update")
        try await pushReceipt(#"{"revision":"fresh","firstUnread":{"type":"turn","turnId":"latest"}}"#, over: transport)
        transportResponse(transport, id: update.id, result: #"{"readState":{"revision":"a","firstUnread":{"type":"threadStart"}}}"#)
        await edit.value
        XCTAssertEqual(store.sessionsByID["s"]?.codexReceipt?.position, .turn("latest"))
    }

    func testSuspiciousReceiptRecheckIsBoundedAndNonDestructive() async throws {
        let transport = try await startReceiptGateway()
        store.desktopStatusRows.show("s")
        try await pushReceipt(#"{"revision":"a","firstUnread":{"type":"threadStart"}}"#, over: transport)
        let mark = try XCTUnwrap(store.sessionsByID["s"]?.codexReceipt)
        let active = mark.connectionID
        let bundle = try XCTUnwrap(app.activeRuntimeBundle)
        func candidates() -> [String] {
            store.staleVisibleReceiptBatch(activeConnection: active, uptime: DispatchTime.now().uptimeNanoseconds)
        }
        XCTAssertTrue(candidates().isEmpty)
        try await pushReceipt(#"{"revision":"a","firstUnread":null}"#, over: transport)
        XCTAssertEqual(candidates(), ["s"])
        try await checkReceipt(over: transport, result: #"{"data":[],"readStates":{}}"#)
        XCTAssertEqual(store.sessionsByID["s"]?.codexReceipt, mark)
        XCTAssertTrue(candidates().isEmpty)
        try await pushReceipt(#"{"revision":"z","firstUnread":null}"#, over: transport)
        let count = await transport.sentMessages().count
        await store.refreshStaleVisibleReceipts(bundle: bundle, scope: app.activeHostScope, activeConnection: active)
        let after = await transport.sentMessages().count
        XCTAssertEqual(after, count, "同一个 15 秒窗口内不重复请求")
        XCTAssertEqual(candidates(), ["s"])
        store.codexSessionSync.lastBatch = .distantPast
        try await checkReceipt(over: transport, result: nil)
        XCTAssertTrue(candidates().isEmpty)
        XCTAssertEqual(store.sessionsByID["s"]?.codexReceipt, mark)
        XCTAssertEqual(store.staleVisibleReceiptBatch(activeConnection: active, uptime: mark.observed + 36_000_000_000), ["s"])
    }

    func testReplayedUnreadIsScopedToTheCurrentConnectionAndRecentRevisions() throws {
        let notify = try XCTUnwrap(app.codexReceiptObserver)
        store.upsert(session(receipt("prior", 1, first: manual)))
        notify("s", receipt("new", 2))
        notify("s", receipt("prior", 3, first: manual))
        XCTAssertFalse(store.unreadHistorySessionIDs.contains("s"))
        let next = UUID()
        func current(_ revision: String, _ stamp: UInt64, _ first: CodexAppServerJSONValue) -> CodexReadReceipt {
            CodexReadReceipt(.object(["revision": .string(revision), "firstUnread": first]),
                             connectionID: next, observed: stamp)!
        }
        var reconnected = session(current("fresh", 4, .null))
        reconnected.codexStateConnection = next
        store.upsert(reconnected)
        notify("s", current("prior", 5, manual))
        notify("s", receipt("retired", 6))
        XCTAssertTrue(store.unreadHistorySessionIDs.contains("s"))
        for index in 1...9 {
            notify("s", current("r\(index)", UInt64(index + 6), .null))
        }
        notify("s", current("r1", 16, manual))
        XCTAssertFalse(store.unreadHistorySessionIDs.contains("s"))
        notify("s", current("prior", 17, manual))
        XCTAssertTrue(store.unreadHistorySessionIDs.contains("s"), "旧版本不永久屏蔽")
    }

    func testLatePageDoesNotUndoPushAndMissingEntryDoesNotClearMark() {
        store.upsert(session(receipt("z", 1)))
        store.acceptReceipt(receipt("a", 4, first: unread), for: "s")
        store.upsert(session(receipt("y", 3)))
        store.upsert(session(nil))
        XCTAssertEqual(store.sessionsByID["s"]?.codexReceipt?.position, .turn("early"))
        XCTAssertTrue(store.unreadHistorySessionIDs.contains("s"))
        store.acceptReceipt(receipt("a", 7, first: unread), for: "s")
        store.upsert(session(receipt("x", 6)))
        XCTAssertTrue(store.unreadHistorySessionIDs.contains("s"))
        store.acceptReceipt(receipt("b", 8), for: "s")
        XCTAssertFalse(store.unreadHistorySessionIDs.contains("s"))
    }

    func testDifferentConnectionCannotEditOrReplaceSavedMark() throws {
        store.upsert(session(receipt("a", 1, first: manual)))
        var fresh = session(nil)
        fresh.codexStateConnection = UUID()
        store.upsert(fresh)
        store.acceptReceipt(receipt("b", 3), for: "s")
        let current = try XCTUnwrap(store.sessionsByID["s"])
        XCTAssertTrue(store.isHistorySessionUnread(current))
        XCTAssertFalse(store.canChangeHistoryReadState(current))
    }

    func testManualUnreadIsProtectedOnlyForCurrentVisitAndCurrentMark() {
        store.upsert(session(receipt("a", 1)))
        store.selectedSessionID = "s"
        store.acceptReceipt(receipt("b", 2, first: manual), for: "s")
        XCTAssertEqual(store.codexSessionSync.manualUnread["s"], store.currentSelectionLease())
        XCTAssertTrue(store.unreadHistorySessionIDs.contains("s"))
        let pending = store.reserveSelectionIntent()
        XCTAssertEqual(store.codexSessionSync.manualUnread["s"], pending, "预留导航不结束本次阅读")
        store.commitSelection(projectID: nil, sessionID: "s", reason: .userOpen)
        XCTAssertNotEqual(store.codexSessionSync.manualUnread["s"], store.currentSelectionLease())
        store.acceptReceipt(receipt("c", 3), for: "s")
        store.acceptReceipt(receipt("d", 4, first: unread), for: "s")
        XCTAssertNil(store.codexSessionSync.manualUnread["s"])
        XCTAssertTrue(store.unreadHistorySessionIDs.contains("s"))
    }

    func testFirstManualReceiptPushedDuringVisitIsProtectedUntilReopening() async throws {
        try await checkFirstManualReceiptDuringVisit(snapshotFirst: false)
    }

    func testFirstManualSnapshotDuringVisitIsProtectedWhenPushRepeatsIt() async throws {
        try await checkFirstManualReceiptDuringVisit(snapshotFirst: true)
    }

    func testFirstManualSnapshotRequestedBeforeVisitCanBeReadDespiteLaterEcho() async throws {
        let (transport, row) = try await firstReceiptPage(pool: FakeCodexAppServerTransportPool(), withReceipt: false)
        var snapshot = row
        let mark = try XCTUnwrap(CodexReadReceipt(
            .object(["revision": .string("manual"), "firstUnread": manual]),
            connectionID: try XCTUnwrap(row.codexStateConnection), observed: DispatchTime.now().uptimeNanoseconds
        ))
        snapshot.codexReceipt = mark
        store.upsert(row)
        store.commitSelection(projectID: nil, sessionID: row.id, reason: .userOpen)
        store.upsert(snapshot)
        try await pushReceipt(#"{"revision":"manual","firstUnread":{"type":"threadStart"}}"#, over: transport)

        let visible = VisibleSessionResult(
            lease: store.currentSelectionLease(), connectionID: mark.connectionID,
            receipt: mark, local: nil, turnID: "latest", messageID: "reply"
        )
        let ready = await store.visibleSessionReadyToRead(visible)
        XCTAssertEqual(ready?.id, row.id)
    }

    private func checkFirstManualReceiptDuringVisit(snapshotFirst: Bool) async throws {
        let (transport, row) = try await firstReceiptPage(pool: FakeCodexAppServerTransportPool(), withReceipt: false)
        store.upsert(row)
        store.selectedSessionID = row.id
        XCTAssertNil(store.sessionsByID[row.id]?.codexReceipt)

        if snapshotFirst {
            var refreshed = row
            refreshed.codexReceipt = try XCTUnwrap(CodexReadReceipt(
                .object(["revision": .string("manual"), "firstUnread": manual]),
                connectionID: try XCTUnwrap(row.codexStateConnection), observed: DispatchTime.now().uptimeNanoseconds
            ))
            store.upsert(refreshed)
        }
        try await pushReceipt(#"{"revision":"manual","firstUnread":{"type":"threadStart"}}"#, over: transport)

        let mark = try XCTUnwrap(store.sessionsByID[row.id]?.codexReceipt)
        XCTAssertEqual(mark.position, .manual)
        XCTAssertTrue(store.unreadHistorySessionIDs.contains(row.id))
        func visibleReply() -> VisibleSessionResult {
            VisibleSessionResult(
                lease: store.currentSelectionLease(), connectionID: mark.connectionID,
                receipt: mark, local: nil, turnID: "latest", messageID: "reply"
            )
        }
        let duringVisit = await store.visibleSessionReadyToRead(visibleReply())
        XCTAssertNil(duringVisit, "正文仍可见也不应立即冲掉本次停留期间收到的手动未读")

        store.commitSelection(projectID: nil, sessionID: nil, reason: .userOpen)
        store.commitSelection(projectID: nil, sessionID: row.id, reason: .userOpen)
        let reopened = await store.visibleSessionReadyToRead(visibleReply())
        XCTAssertEqual(reopened?.id, row.id)
    }

    func testUnknownReceiptShapesAreNotRead() {
        for first in [CodexAppServerJSONValue.object(["type": .string("turn")]), .object(["type": .string("future")])] {
            XCTAssertNil(CodexReadReceipt(.object(["revision": .string("v"), "firstUnread": first]),
                                          connectionID: connection, observed: 1))
        }
        XCTAssertNil(CodexReadReceipt(.null, connectionID: connection, observed: 1))
    }

    func testSharedMarkUsesDisplayedRevisionAndLatestVisibleTurn() async throws {
        let project = makeProject(id: "work")
        let transport = FakeCodexAppServerTransport()
        let runtime = CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1:8787", token: "", transportFactory: { transport },
            configProvider: {
                makeDirectAppServerConfig(project: project, allowedMethods: [
                    "initialize", "initialized", "thread/list", "thread/read", "thread/turns/list", "thread/readState/update"
                ])
            }
        )
        let pageTask = Task { try await runtime.sessionsPage(projectID: project.id, cursor: nil, limit: 20) }
        let initialize = try await waitForFakeAppServerRequest(transport, method: "initialize")
        transportResponse(transport, id: initialize.id, result: #"{"userAgent":"fake-codex","platformFamily":"macos"}"#)
        let list = try await waitForFakeAppServerRequest(transport, method: "thread/list")
        let row = appServerThreadJSON(id: "s", cwd: project.path, source: "appServer", updatedAt: 1_780_500_000)
        transportResponse(transport, id: list.id, result: #"{"data":[\#(row)],"nextCursor":null,"readStates":{"s":{"revision":"opaque","firstUnread":{"type":"turn","turnId":"early"}}}}"#)
        let page = try await pageTask.value
        let seen = try XCTUnwrap(page.sessions.first?.codexReceipt)
        let activeConnectionID = await runtime.activeStateConnectionID
        XCTAssertEqual(activeConnectionID, seen.connectionID)
        XCTAssertEqual(seen.position, .turn("early"))
        let edit = Task { try await runtime.editReceipt(id: "s", seen: seen, read: true, visibleTurn: "latest") }
        let probe = try await waitForFakeAppServerRequest(transport, method: "thread/turns/list")
        XCTAssertEqual(probe.params?["mimiStatusProbe"], .bool(true))
        transportResponse(transport, id: probe.id, result: #"{"data":[{"id":"latest","status":"completed","completedAt":999}]}"#)
        let update = try await waitForFakeAppServerRequest(transport, method: "thread/readState/update")
        XCTAssertEqual(update.params?["expectedRevision"], .string("opaque"))
        XCTAssertEqual(update.params?["operation"]?["type"], .string("read"))
        transportResponse(transport, id: update.id, result: #"{"readState":{"revision":"next","firstUnread":null}}"#)
        let applied = try await edit.value
        XCTAssertFalse(applied.unread)

        let count = await transport.sentMessages().count
        let refresh = Task { try await runtime.refreshVisibleReceipts(["s"], on: seen.connectionID) }
        let batch = try await waitForFakeAppServerRequest(transport, method: "thread/list", after: count)
        XCTAssertEqual(batch.params?["includedThreadIds"], .array([.string("s")]))
        XCTAssertEqual(batch.params?["mimiAppServerOnly"], .bool(true))
        transportResponse(transport, id: batch.id, result: #"{"data":[],"readStates":{"s":{"revision":"r","firstUnread":{"type":"threadStart"}},"unexpected":{"revision":"bad"}}}"#)
        let values = try await refresh.value
        XCTAssertEqual(values.count, 1)
        XCTAssertEqual(values["s"]?.position, .manual)

        let beforeOpen = await transport.sentMessages().count
        let delayed = Task { try await runtime.editReceipt(id: "s", seen: seen, read: true, visibleTurn: "pending") }
        let initial = try await waitForFakeAppServerRequest(transport, method: "thread/turns/list", after: beforeOpen)
        transportResponse(transport, id: initial.id, result: #"{"data":[{"id":"pending","status":"interrupted","completedAt":null}]}"#)
        let recheck = try await waitForFakeAppServerRequest(transport, method: "thread/turns/list", after: beforeOpen + 1)
        transportResponse(transport, id: recheck.id, result: #"{"data":[{"id":"pending","status":"completed","completedAt":1000}]}"#)
        let delayedWrite = try await waitForFakeAppServerRequest(transport, method: "thread/readState/update", after: beforeOpen)
        XCTAssertEqual(delayedWrite.params?["expectedRevision"], .string("opaque"))
        transportResponse(transport, id: delayedWrite.id, result: #"{"readState":{"revision":"applied","firstUnread":null}}"#)
        let delayedResult = try await delayed.value
        XCTAssertFalse(delayedResult.unread)
        let afterDelayed = await transport.sentMessages().count
        XCTAssertEqual(afterDelayed, beforeOpen + 3)

        let beforeStale = await transport.sentMessages().count
        let stale = Task { try await runtime.editReceipt(id: "s", seen: seen, read: true, visibleTurn: "early") }
        let latest = try await waitForFakeAppServerRequest(transport, method: "thread/turns/list", after: beforeStale)
        transportResponse(transport, id: latest.id, result: #"{"data":[{"id":"latest","status":"completed","completedAt":999}]}"#)
        do {
            _ = try await stale.value
            XCTFail("An older visible reply cannot acknowledge a newer result")
        } catch is CancellationError {}
        let messages = await transport.sentMessages()
        XCTAssertEqual(messages.count, beforeStale + 1)
        await transport.close()
    }

    func testVisibleDesktopChecksDoNotDependOnTranscriptSubscriptions() throws {
        for index in 0..<10 {
            let row = session(nil, held: true, id: "s\(index)")
            store.upsert(row)
            if index < 9 { store.desktopStatusRows.show(row.id) }
        }
        let probes = store.desktopProbes(now: now)
        XCTAssertEqual(probes.count, 8)
        XCTAssertFalse(probes.contains { $0.id == "s9" })
        for probe in probes { store.codexSessionSync.lastCheck[probe.id] = now }
        XCTAssertEqual(store.desktopProbes(now: now).count, 1)
        let first = try XCTUnwrap(probes.first)
        let result: CodexAppServerJSONValue = .object([
            "writerHeldElsewhere": .bool(true),
            "data": .array([.object([
                "id": .string("t"), "status": .string("interrupted"), "completedAt": .null,
                "startedAt": .int(Int64(store.sessionListNow().timeIntervalSince1970))
            ])])
        ])
        store.applyDesktopProbe(first, result: result)
        store.desktopStatusRows.hide(first.id)
        XCTAssertTrue(store.desktopProbes(now: now.addingTimeInterval(5)).contains { $0.id == first.id })
        store.updateSession(first.id) { $0.desktopTurn = .ended("t") }
        store.applyDesktopProbe(first, result: result)
        XCTAssertEqual(store.sessionsByID[first.id]?.desktopTurn, .ended("t"))
    }

    func testMissingWriterObservationDoesNotEndOrRenewRunningTurn() throws {
        store.upsert(session(nil, held: true))
        store.updateSession("s") { $0.desktopTurn = .running("t") }
        store.codexSessionSync.lastSuccess["s"] = now
        let probe = try XCTUnwrap(store.desktopProbes(now: now).first)
        var page = session(nil)
        page.writerHeldElsewhere = nil
        store.upsert(page)
        store.applyDesktopProbe(probe, result: .object(["data": .array([])]))
        XCTAssertEqual(store.sessionsByID["s"]?.desktopTurn, .running("t"))
        XCTAssertEqual(store.codexSessionSync.lastSuccess["s"], now)
        store.expireDesktopEvidence(now: now.addingTimeInterval(11))
        XCTAssertEqual(store.sessionsByID["s"]?.desktopTurn, .unknown)
        XCTAssertNil(store.historyCompletionObservedAtBySessionID["s"])
    }

    func testExplicitWriterReleaseClearsComputerIconImmediately() throws {
        store.upsert(session(nil, held: true))
        store.updateSession("s") { $0.desktopTurn = .running("t") }
        store.codexSessionSync.lastSuccess["s"] = now
        let probe = try XCTUnwrap(store.desktopProbes(now: now).first)
        store.applyDesktopProbe(probe, result: .object(["writerHeldElsewhere": .bool(false)]))
        let released = try XCTUnwrap(store.sessionsByID["s"])
        XCTAssertEqual(released.writerHeldElsewhere, false)
        XCTAssertNil(released.desktopTurn)
        XCTAssertFalse(released.displayStatus(foregroundActivity: nil).staysVisibleInList)
        XCTAssertNil(store.codexSessionSync.lastSuccess["s"])
        XCTAssertNil(store.historyCompletionObservedAtBySessionID["s"])
    }

    func testFastRefreshUpdatesReadStateWithoutReplacingScannedContent() {
        var existing = session(receipt("first", 1))
        existing.title = "完整标题"
        store.upsert(existing)
        let fast = session(receipt("second", 2, first: manual), held: true)
        store.upsert(store.preservingScannedContent(existing, refreshing: fast))
        XCTAssertEqual(store.sessionsByID["s"]?.title, existing.title)
        XCTAssertEqual(store.sessionsByID["s"]?.codexReceipt?.position, .manual)
        XCTAssertEqual(store.sessionsByID["s"]?.desktopTurn, .unknown)
    }

    func testReceiptBatchCannotCreateRowsOrOverwriteMoreRecentChanges() {
        store.upsert(session(receipt("first", 5, first: unread)))
        store.upsert(session(receipt("first", 1), id: "second"))
        store.acceptReceipts([
            "s": receipt("late", 2), "second": receipt("current", 4, first: manual),
            "missing": receipt("not-in-list", 4)
        ])
        XCTAssertEqual(store.sessions.count, 2)
        XCTAssertEqual(store.unreadHistorySessionIDs, ["s", "second"])
        XCTAssertEqual(store.sessionsByID["s"]?.codexReceipt?.revision, "first")
    }

    func testRecommittingIdenticalConnectionDropsUnrenewableDesktopRun() async throws {
        let original = UUID().uuidString
        func settings(_ target: PreparedConnectionProfileTarget) -> PreparedConnectionSettings {
            PreparedConnectionSettings(
                endpoint: "https://fixture.invalid", token: original,
                profileTarget: target, installationID: "fixture-a"
            )
        }
        _ = try await store.commitPreparedConnection(settings(.newProfile(id: "a", displayName: "A")))
        let prior = app.activeHostScope
        let mark = receipt("manual", 1, first: manual)
        store.upsert(session(mark, held: true))
        store.updateSession("s") { $0.desktopTurn = .running("open") }
        let checkedAt = store.sessionListNow()
        store.codexSessionSync.lastSuccess["s"] = checkedAt
        XCTAssertEqual(store.sessionsByID["s"]?.activityState, .running(.external))

        let changed = try await store.commitPreparedConnection(settings(.existingProfile(id: "a")))
        XCTAssertFalse(changed)
        XCTAssertEqual(app.activeHostScope.profileID, prior.profileID)
        XCTAssertNotEqual(app.activeHostScope.generation, prior.generation)
        store.prepareCodexSyncScope()
        store.expireDesktopEvidence(now: checkedAt.addingTimeInterval(12))

        let restored = try XCTUnwrap(store.sessionsByID["s"])
        XCTAssertFalse(restored.isExternallyRunningOnComputer)
        XCTAssertEqual(restored.codexReceipt, mark)
        XCTAssertTrue(store.isHistorySessionUnread(restored))
        XCTAssertNil(store.historyCompletionObservedAtBySessionID["s"])
    }

    func testRetiredConnectionRowsDoNotStarveCurrentConnectionReceiptsOrProbes() {
        let retired = UUID()
        let active = connection
        var oldRow = session(
            CodexReadReceipt(.object(["revision": .string("old"), "firstUnread": .null]),
                             connectionID: retired, observed: 10),
            held: true,
            id: "retained-old"
        )
        oldRow.codexStateConnection = retired
        var currentRow = session(receipt("cur", 50), held: true, id: "current-active")
        currentRow.codexStateConnection = active
        store.upsert(oldRow)
        store.upsert(currentRow)
        store.desktopStatusRows.show("retained-old")
        store.desktopStatusRows.show("current-active")
        let staleUptime: UInt64 = 100_000_000_000

        // 即使旧连接行的 observed 更早，批选也必须跳过旧连接，避免饿死当前连接可见行。
        XCTAssertEqual(
            store.staleVisibleReceiptBatch(activeConnection: active, uptime: staleUptime),
            ["current-active"]
        )
        store.desktopStatusRows.hide("current-active")
        XCTAssertTrue(store.staleVisibleReceiptBatch(activeConnection: active, uptime: staleUptime).isEmpty)

        // 桌面状态探测同样跳过旧连接行，不白占探测名额。
        store.desktopStatusRows.show("current-active")
        let probes = store.desktopProbes(now: now, activeConnection: active)
        XCTAssertEqual(probes.map(\.id), ["current-active"])
    }

    func testExpiredLongSilentTurnReconfirmsOnForegroundReturnWithoutNewOutput() throws {
        // 开始时间超过 5 分钟（startedAt=100 相对 now=1000 已经 900 秒），且期间不再有新输出。
        func oldOpenTurn(_ id: String = "t", held: Bool = true) -> CodexAppServerJSONValue {
            .object([
                "writerHeldElsewhere": .bool(held),
                "data": .array([.object([
                    "id": .string(id),
                    "status": .string("interrupted"),
                    "startedAt": .int(100),
                    "completedAt": .null
                ])])
            ])
        }

        store.upsert(session(nil, held: true))
        store.updateSession("s") { $0.desktopTurn = .running("t") }
        store.codexSessionSync.lastSuccess["s"] = now

        // 退后台超过 11 秒后过期撤下展示态，即使该行已不在视口且未选中，也应保留身份并排一次复核。
        let resumed = now.addingTimeInterval(15)
        store.expireDesktopEvidence(now: resumed)
        XCTAssertEqual(store.sessionsByID["s"]?.desktopTurn, .unknown)
        XCTAssertNil(store.codexSessionSync.lastSuccess["s"])
        XCTAssertEqual(
            store.codexSessionSync.confirmedRunning["s"],
            CodexConfirmedDesktopTurn(connection: connection, turnID: "t")
        )
        let probe = try XCTUnwrap(store.desktopProbes(now: resumed, activeConnection: connection).first)
        XCTAssertEqual(probe.id, "s")
        XCTAssertEqual(probe.previous, .unknown)

        // 同一连接、同一未结束回合仍被桌面持有时，无需新输出即可恢复「进行中」。
        store.applyDesktopProbe(probe, result: oldOpenTurn("t"))
        XCTAssertEqual(store.sessionsByID["s"]?.desktopTurn, .running("t"))
        XCTAssertNotNil(store.codexSessionSync.lastSuccess["s"])

        // 退后台期间该回合完成时，过期后的首次复查应结束运行并清除已确认身份。
        store.codexSessionSync.lastSuccess["s"] = resumed
        let finishedAt = resumed.addingTimeInterval(15)
        store.expireDesktopEvidence(now: finishedAt)
        let completionProbe = try XCTUnwrap(store.desktopProbes(now: finishedAt, activeConnection: connection).first)
        store.applyDesktopProbe(completionProbe, result: .object([
            "writerHeldElsewhere": .bool(true),
            "data": .array([.object([
                "id": .string("t"),
                "status": .string("completed"),
                "startedAt": .int(100),
                "completedAt": .int(1020)
            ])])
        ]))
        XCTAssertEqual(store.sessionsByID["s"]?.desktopTurn, .ended("t"))
        XCTAssertNil(store.codexSessionSync.confirmedRunning["s"])
        XCTAssertNotNil(store.historyCompletionObservedAtBySessionID["s"])

        // 若返回的是另一旧回合，不能沿用原确认身份误判运行中，且应清除原记录。
        store.updateSession("s") { $0.desktopTurn = .running("t") }
        store.codexSessionSync.lastSuccess["s"] = finishedAt
        store.expireDesktopEvidence(now: finishedAt.addingTimeInterval(15))
        let secondProbe = try XCTUnwrap(store.desktopProbes(now: finishedAt.addingTimeInterval(15), activeConnection: connection).first)
        store.applyDesktopProbe(secondProbe, result: oldOpenTurn("other"))
        XCTAssertEqual(store.sessionsByID["s"]?.desktopTurn, .unknown)
        XCTAssertNil(store.codexSessionSync.confirmedRunning["s"])

        // 换连接重连后必须清除旧连接上的已确认身份。
        store.updateSession("s") { $0.desktopTurn = .running("t") }
        store.codexSessionSync.confirmedRunning["s"] = CodexConfirmedDesktopTurn(connection: connection, turnID: "t")
        var reconnected = session(nil, held: true)
        reconnected.codexStateConnection = UUID()
        store.upsert(reconnected)
        XCTAssertNil(store.codexSessionSync.confirmedRunning["s"])
    }

    func testInFlightProbeAcceptsRunningRenewalAcrossTranscriptGrowthButRejectsStaleEnd() throws {
        var row = session(nil, held: true)
        row.externalSyncState = ExternalSessionSyncState(
            activity: .busy,
            transcriptRevision: "v1:100:1",
            transcriptUpdatedAt: now,
            lastSyncReason: .transcriptGrowth
        )
        store.upsert(row)
        store.updateSession("s") { $0.desktopTurn = .running("t") }
        store.codexSessionSync.lastSuccess["s"] = now
        let probe = try XCTUnwrap(store.desktopProbes(now: now.addingTimeInterval(5), activeConnection: connection).first)

        // 探测在途期间本地收到新的 transcript_growth 推进 revision。
        store.updateSession("s") {
            $0.externalSyncState?.transcriptRevision = "v1:200:2"
            $0.externalSyncState?.transcriptUpdatedAt = now.addingTimeInterval(6)
        }

        // 滞后的结束或释放结论必须被忽略，避免新输出已被观测时误退出运行态。
        store.applyDesktopProbe(probe, result: .object([
            "writerHeldElsewhere": .bool(true),
            "data": .array([.object([
                "id": .string("t"),
                "status": .string("completed"),
                "startedAt": .int(990),
                "completedAt": .int(999)
            ])])
        ]))
        XCTAssertEqual(store.sessionsByID["s"]?.desktopTurn, .running("t"))
        store.applyDesktopProbe(probe, result: .object(["writerHeldElsewhere": .bool(false)]))
        XCTAssertEqual(store.sessionsByID["s"]?.writerHeldElsewhere, true)
        XCTAssertEqual(store.sessionsByID["s"]?.desktopTurn, .running("t"))

        // 同一回合仍在运行的续期结论应当接受并刷新 lastSuccess。
        let beforeRenewal = store.codexSessionSync.lastSuccess["s"]
        store.applyDesktopProbe(probe, result: .object([
            "writerHeldElsewhere": .bool(true),
            "data": .array([.object([
                "id": .string("t"),
                "status": .string("interrupted"),
                "startedAt": .int(990),
                "completedAt": .null
            ])])
        ]))
        XCTAssertEqual(store.sessionsByID["s"]?.desktopTurn, .running("t"))
        XCTAssertNotEqual(store.codexSessionSync.lastSuccess["s"], beforeRenewal)
    }

    func testMissingWriterObservationRefreshPreservesExternalSyncState() {
        var row = session(nil, held: true)
        row.externalSyncState = ExternalSessionSyncState(
            activity: .busy,
            transcriptRevision: "v1:100:1",
            transcriptUpdatedAt: now,
            lastSyncReason: .transcriptGrowth
        )
        store.upsert(row)
        store.updateSession("s") { $0.desktopTurn = .running("t") }
        store.codexSessionSync.lastSuccess["s"] = now

        // 列表刷新因 lsof 超时缺少 writerHeldElsewhere 时，应同时兜底保留占用、运行态与 externalSyncState。
        var refresh = session(nil)
        refresh.writerHeldElsewhere = nil
        refresh.externalSyncState = nil
        store.upsert(refresh)
        XCTAssertEqual(store.sessionsByID["s"]?.writerHeldElsewhere, true)
        XCTAssertEqual(store.sessionsByID["s"]?.desktopTurn, .running("t"))
        XCTAssertEqual(store.sessionsByID["s"]?.externalSyncState?.transcriptRevision, "v1:100:1")
    }

    func testDeferredGlobalDuplicateCannotEraseNewerNoticeInSameCommit() async throws {
        let (transport, first) = try await firstReceiptPage(pool: FakeCodexAppServerTransportPool(), withReceipt: true)
        var repeated = first
        repeated.title = "后页标题"
        repeated.codexReceipt = try XCTUnwrap(CodexReadReceipt(
            .object(["revision": .string("z"), "firstUnread": .null]),
            connectionID: try XCTUnwrap(first.codexStateConnection), observed: DispatchTime.now().uptimeNanoseconds
        ))
        // 全局遍历重走首页，两份快照均早于推送，停滚时才共同提交。
        store.setWorkspaceHorizontalScrollActive(true)
        store.commitOrDeferControlledGlobalSessions(
            [SessionsPage(sessions: [first]), SessionsPage(sessions: [repeated])],
            ids: [first.id], revokedSessionIDs: [], settledControlledGlobalIDs: [first.id],
            hostScope: app.activeHostScope, generation: app.connectionGeneration
        )
        try await pushReceipt(#"{"revision":"new","firstUnread":{"type":"threadStart"}}"#, over: transport)
        XCTAssertNil(store.sessionsByID[first.id])
        store.setWorkspaceHorizontalScrollActive(false)

        let row = try XCTUnwrap(store.sessionsByID[first.id])
        XCTAssertEqual(row.title, repeated.title)
        XCTAssertEqual(row.codexReceipt?.position, .manual)
        XCTAssertTrue(store.isHistorySessionUnread(row))
    }

    func testVisibleOlderReplyCannotReadNewDesktopTurnWithNoReceipt() async {
        // 连接支持共享回执，但这一行从未带回执。第一轮仍在屏幕上，第二轮已在列表确认结束。
        store.upsert(session(nil, held: true))
        store.selectedSessionID = "s"
        store.updateSession("s") { $0.desktopTurn = .running("first") }
        store.updateSession("s") { $0.desktopTurn = .ended("first") }
        XCTAssertTrue(store.unreadHistorySessionIDs.contains("s"))
        let visible = VisibleSessionResult(
            lease: store.currentSelectionLease(), connectionID: connection,
            receipt: nil, local: nil, turnID: "first", messageID: "first-reply"
        )
        store.updateSession("s") { $0.desktopTurn = .ended("second") }
        XCTAssertEqual(store.historyReadStateBySessionID["s"]?.latestCompletion?.turnID, "second")

        await store.acknowledgeVisibleResult(visible) { true }

        XCTAssertTrue(store.unreadHistorySessionIDs.contains("s"))
        XCTAssertNotEqual(store.historyReadStateBySessionID["s"]?.readCompletion?.turnID, "second")
    }

    func testPushBetweenWorkspaceDirectoryResponsesReachesAlreadyFetchedRow() async throws {
        let (transport, first) = try await firstReceiptPage(pool: FakeCodexAppServerTransportPool(), withReceipt: false)
        let workspaces = ["work", "other"].map { AgentWorkspace(project: makeProject(id: $0)) }
        let client = MockSessionStoreClient(projects: workspaces.map(\.project), sessions: [])
        store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            sessionHistoryReadStateStore: SessionHistoryReadStateStore(defaults: defaults), clientFactory: { client }
        )
        store.recentWorkspaces = workspaces
        // 已有首屏，不会为第一个工作区提前提交整个批次。
        var seed = session(nil, id: "existing")
        seed.copyCodexConnection(from: first)
        store.upsert(seed)
        client.workspacePageHandler = { [weak self] workspace, _ in
            guard let self else { throw CancellationError() }
            if workspace.id == workspaces[0].id { return SessionsPage(sessions: [first]) }
            try await self.pushReceipt(#"{"revision":"new","firstUnread":{"type":"threadStart"}}"#, over: transport)
            await MainActor.run { XCTAssertNil(self.store.sessionsByID[first.id]) }
            return SessionsPage(sessions: [])
        }

        await store.refreshSessionLibraryIndex()

        XCTAssertEqual(client.requestedWorkspaceIDs, workspaces.map(\.id))
        let row = try XCTUnwrap(store.sessionsByID[first.id])
        XCTAssertEqual(row.codexReceipt?.position, .manual)
        XCTAssertTrue(store.isHistorySessionUnread(row))
    }

    func testPushWhileFetchingThirdGlobalPageReachesSecondPageRow() async throws {
        let (transport, second) = try await firstReceiptPage(pool: FakeCodexAppServerTransportPool(), withReceipt: false)
        var seed = session(nil, id: "existing")
        seed.copyCodexConnection(from: second)
        let initial = SessionsPage(sessions: [seed], nextCursor: "next", hasMore: true)
        let client = MockSessionStoreClient(
            projects: [makeProject(id: "work")], sessions: [],
            controlledGlobalSessionsHandler: { [weak self] cursor, _ in
                guard let self else { throw CancellationError() }
                if cursor == nil { return initial }
                if cursor == "next" { return SessionsPage(sessions: [second], nextCursor: "last", hasMore: true) }
                try await self.pushReceipt(#"{"revision":"new","firstUnread":{"type":"threadStart"}}"#, over: transport)
                await MainActor.run { XCTAssertNil(self.store.sessionsByID[second.id]) }
                return SessionsPage(sessions: [])
            }
        )
        store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            sessionHistoryReadStateStore: SessionHistoryReadStateStore(defaults: defaults), clientFactory: { client }
        )
        store.recentWorkspaces = []

        await store.refreshSessionLibraryIndex()

        XCTAssertEqual(client.requestedControlledGlobalCursors, [nil, "next", "last"])
        let row = try XCTUnwrap(store.sessionsByID[second.id])
        XCTAssertEqual(row.codexReceipt?.position, .manual)
        XCTAssertTrue(store.isHistorySessionUnread(row))
    }

    func testSparseDuplicateInWorkspaceFillKeepsFirstPageReceipt() async throws {
        let workspace = AgentWorkspace(project: makeProject(id: "work"))
        let mark = receipt("unread", 1, first: manual)
        let first = session(mark)
        var repeated = session(nil)
        repeated.title = "后页标题"
        let client = MockSessionStoreClient(
            projects: [workspace.project], sessions: [],
            workspacePages: [workspace.id: SessionsPage(sessions: [first], nextCursor: "next", hasMore: true)],
            cursorPages: ["next": SessionsPage(sessions: [repeated, session(nil, id: "other")])]
        )
        store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            sessionHistoryReadStateStore: SessionHistoryReadStateStore(defaults: defaults), clientFactory: { client }
        )
        store.recentWorkspaces = [workspace]
        let page = try await store.workspaceRuntimeSessionsPage(
            projectID: workspace.id, runtimeProvider: "codex", cursor: nil, limit: 3, preservesWireOrder: true
        )

        XCTAssertEqual(client.requestedWorkspaceCursors, [nil, "next"])
        XCTAssertEqual(page.sessions.map(\.id), [first.id, "other"])
        XCTAssertEqual(page.sessions.first?.title, repeated.title)
        XCTAssertEqual(page.sessions.first?.codexReceipt, mark)
        XCTAssertEqual(store.sessionsByID[first.id]?.codexReceipt, mark)
        XCTAssertTrue(store.unreadHistorySessionIDs.contains(first.id))
    }

    func testWorkspaceFillRechecksReplayOfReceiptReplacedByDuplicateRow() async throws {
        let (transport, first) = try await firstReceiptPage(pool: FakeCodexAppServerTransportPool(), withReceipt: true)
        let workspace = AgentWorkspace(project: makeProject(id: "work"))
        let active = try XCTUnwrap(first.codexStateConnection)
        XCTAssertEqual(first.codexReceipt?.revision, "z")
        var duplicate = first
        duplicate.codexReceipt = try XCTUnwrap(CodexReadReceipt(
            .object(["revision": .string("mark"), "firstUnread": manual]),
            connectionID: active, observed: DispatchTime.now().uptimeNanoseconds
        ))
        let second = SessionsPage(sessions: [duplicate], nextCursor: "last", hasMore: true)
        let client = MockSessionStoreClient(projects: [workspace.project], sessions: [])
        store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            sessionHistoryReadStateStore: SessionHistoryReadStateStore(defaults: defaults), clientFactory: { client }
        )
        store.recentWorkspaces = [workspace]
        client.workspacePageHandler = { [weak client, weak self] _, _ in
            guard let client, let self else { throw CancellationError() }
            switch client.requestedWorkspaceCursors.count {
            case 1:
                return SessionsPage(sessions: [first], nextCursor: "next", hasMore: true)
            case 2:
                return second
            default:
                // 同一行在首两页给出不同回执，第三页还没返回时重新收到最早的已读通知。
                try await self.pushReceipt(#"{"revision":"z","firstUnread":null}"#, over: transport)
                await MainActor.run { XCTAssertNil(self.store.sessionsByID[first.id]) }
                return SessionsPage(sessions: [])
            }
        }

        let page = try await store.workspaceRuntimeSessionsPage(
            projectID: workspace.id, runtimeProvider: "codex", cursor: nil, limit: 3, preservesWireOrder: true
        )
        XCTAssertEqual(client.requestedWorkspaceCursors, [nil, "next", "last"])
        XCTAssertEqual(page.sessions.first?.codexReceipt?.position, .manual)
        XCTAssertEqual(store.sessionsByID[first.id]?.codexReceipt?.position, .manual)
        XCTAssertTrue(store.unreadHistorySessionIDs.contains(first.id))
        let pending = try XCTUnwrap(store.codexSessionSync.receiptOrder[first.id]?.pendingConfirmation)
        XCTAssertEqual(pending.revision, "z")

        store.desktopStatusRows.show(first.id)
        try await checkReceipt(over: transport, result: receiptPage(state: #"{"revision":"z","firstUnread":null}"#))
        XCTAssertFalse(store.unreadHistorySessionIDs.contains(first.id), "权威复核仍可确认用户确实撤销了标记")
    }

    func testPushWhileFetchingNextWorkspacePageReachesFirstPageRow() async throws {
        let (transport, first) = try await firstReceiptPage(pool: FakeCodexAppServerTransportPool(), withReceipt: false)
        let workspace = AgentWorkspace(project: makeProject(id: "work"))
        var other = session(nil, id: "other")
        other.copyCodexConnection(from: first)
        let next = SessionsPage(sessions: [other])
        let client = MockSessionStoreClient(projects: [workspace.project], sessions: [])
        store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            sessionHistoryReadStateStore: SessionHistoryReadStateStore(defaults: defaults), clientFactory: { client }
        )
        store.recentWorkspaces = [workspace]
        client.workspacePageHandler = { [weak client, weak self] _, _ in
            guard let client, let self else { throw CancellationError() }
            if client.requestedWorkspaceCursors.count == 1 {
                return SessionsPage(sessions: [first], nextCursor: "next", hasMore: true)
            }
            // 第一页已返回，第二页仍在途。通知先抵达，同一连接上的第一页行尚未发布。
            try await self.pushReceipt(#"{"revision":"new","firstUnread":{"type":"threadStart"}}"#, over: transport)
            await MainActor.run { XCTAssertNil(self.store.sessionsByID[first.id]) }
            return next
        }
        let page = try await store.workspaceRuntimeSessionsPage(
            projectID: workspace.id, runtimeProvider: "codex", cursor: nil, limit: 2, preservesWireOrder: true
        )

        XCTAssertEqual(client.requestedWorkspaceCursors, [nil, "next"])
        XCTAssertEqual(page.sessions.first?.id, first.id)
        XCTAssertEqual(page.sessions.first?.codexReceipt?.position, .manual)
        XCTAssertEqual(store.sessionsByID[first.id]?.codexReceipt?.position, .manual)
        XCTAssertTrue(store.unreadHistorySessionIDs.contains(first.id))
    }

    func testReturningToWarmHostExpiresOldDesktopRunBeforeListRefresh() async throws {
        let original = UUID().uuidString
        _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
            endpoint: "https://a.example.test", token: original,
            profileTarget: .newProfile(id: "a", displayName: "A"), installationID: "fixture-a"
        ))
        let mark = receipt("manual", 1, first: manual)
        store.upsert(session(mark, held: true))
        store.updateSession("s") { $0.desktopTurn = .running("open") }
        store.codexSessionSync.lastSuccess["s"] = Date()
        XCTAssertEqual(store.sessionsByID["s"]?.activityState, .running(.external))
        XCTAssertFalse(store.unreadHistorySessionIDs.contains("s"))
        _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
            endpoint: "https://b.example.test", token: UUID().uuidString,
            profileTarget: .newProfile(id: "b", displayName: "B"), installationID: "fixture-b"
        ))
        XCTAssertNil(store.sessionsByID["s"])
        // 缓存异步计算大小，等 A 的快照可用再回切。新连接尚未刷新该行。
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while store.hostWarmSnapshotCache.snapshot(for: "a") == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        _ = try XCTUnwrap(store.hostWarmSnapshotCache.snapshot(for: "a"))
        _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
            endpoint: "https://a.example.test", token: original,
            profileTarget: .existingProfile(id: "a"), installationID: "fixture-a"
        ))
        store.prepareCodexSyncScope()
        store.expireDesktopEvidence(now: Date().addingTimeInterval(12))

        let restored = try XCTUnwrap(store.sessionsByID["s"])
        XCTAssertFalse(restored.isExternallyRunningOnComputer)
        XCTAssertEqual(restored.codexReceipt, mark)
        XCTAssertTrue(store.isHistorySessionUnread(restored))
        XCTAssertNil(store.historyCompletionObservedAtBySessionID[restored.id])
    }

    func testReleaseWithNewCompletedTurnDoesNotRequireListTimestampAdvance() throws {
        var row = session(nil, held: true)
        row.updatedAt = now
        store.upsert(row)
        store.updateSession(row.id) { $0.desktopTurn = .ended("first") }
        XCTAssertEqual(store.historyReadStateBySessionID[row.id]?.readCompletion?.turnID, "first")
        store.desktopStatusRows.show(row.id)
        let probe = try XCTUnwrap(store.desktopProbes(now: now.addingTimeInterval(16)).first)
        // 两轮之间没看到运行，列表更新时间尚未前进。释放占用时明确返回另一轮已完成。
        store.applyDesktopProbe(probe, result: .object([
            "writerHeldElsewhere": .bool(false),
            "data": .array([.object([
                "id": .string("second"), "status": .string("completed"),
                "startedAt": .int(1_001), "completedAt": .int(1_015)
            ])])
        ]))

        let released = try XCTUnwrap(store.sessionsByID[row.id])
        XCTAssertEqual(released.writerHeldElsewhere, false)
        XCTAssertTrue(store.isHistorySessionUnread(released))
        XCTAssertNil(store.historyCompletionObservedAtBySessionID[row.id])
    }

    private func applyLatestDesktopTurn(
        _ turn: String, held: Bool = true, finished: Bool = false
    ) throws {
        let date = store.sessionListNow()
        let probe = try XCTUnwrap(store.desktopProbes(now: date, activeConnection: connection).first)
        let seconds = Int64(date.timeIntervalSince1970)
        store.applyDesktopProbe(probe, result: .object([
            "writerHeldElsewhere": .bool(held),
            "data": .array([.object([
                "id": .string(turn), "status": .string(finished ? "completed" : "inProgress"),
                "startedAt": .int(seconds - (turn == "first" ? 60 : 2)),
                "completedAt": finished ? .int(seconds - (turn == "first" ? 30 : 1)) : .null
            ])])
        ]))
    }

    func testDeferredUnlockedPageCannotEndANewerVerifiedDesktopRun() throws {
        let owner = deferFirstDirectoryPage(session(receipt("before", 1)))
        store.upsert(session(receipt("before", 2), held: true))
        store.desktopStatusRows.show("s")
        try applyLatestDesktopTurn("early")
        store.acceptReceipt(receipt("next", 3, first: unread), for: "s", source: .notification)
        XCTAssertEqual(store.sessionsByID["s"]?.desktopTurn, .running("early"))
        XCTAssertFalse(store.unreadHistorySessionIDs.contains("s"))

        store.setSessionListScrollActive(false, owner: owner)

        let row = try XCTUnwrap(store.sessionsByID["s"])
        XCTAssertEqual(row.codexReceipt?.position, .turn("early"))
        XCTAssertEqual(row.writerHeldElsewhere, true)
        XCTAssertEqual(row.desktopTurn, .running("early"))
        XCTAssertFalse(store.isHistorySessionUnread(row))
    }

    func testDeferredUnlockedPageCannotReleaseExpiredDesktopRunAwaitingRecheck() throws {
        let owner = deferFirstDirectoryPage(session(receipt("before", 1)))
        store.upsert(session(receipt("before", 2), held: true))
        store.desktopStatusRows.show("s")
        try applyLatestDesktopTurn("early")
        store.acceptReceipt(receipt("next", 3, first: unread), for: "s", source: .notification)
        let checkedAt = try XCTUnwrap(store.codexSessionSync.lastSuccess["s"])
        store.expireDesktopEvidence(now: checkedAt.addingTimeInterval(11))
        XCTAssertEqual(store.sessionsByID["s"]?.desktopTurn, .unknown)
        store.setSessionListScrollActive(false, owner: owner)

        let waiting = try XCTUnwrap(store.sessionsByID["s"])
        XCTAssertEqual(waiting.writerHeldElsewhere, true)
        XCTAssertEqual(waiting.desktopTurn, .unknown)
        XCTAssertEqual(waiting.codexReceipt?.position, .turn("early"))
        XCTAssertEqual(store.historyReadStateBySessionID["s"]?.pendingTurnID, "early")
        XCTAssertNil(store.codexSessionSync.lastSuccess["s"])
        XCTAssertFalse(store.isHistorySessionUnread(waiting))

        let fresh = receipt("next", DispatchTime.now().uptimeNanoseconds, first: unread)
        store.upsert(session(fresh))
        XCTAssertEqual(store.sessionsByID["s"]?.writerHeldElsewhere, false)
        XCTAssertNil(store.sessionsByID["s"]?.desktopTurn)
        XCTAssertNil(store.historyCompletionObservedAtBySessionID["s"])
    }

    func testUnseenEarlierDesktopEndCannotFinishNewerOpenTurn() throws {
        store.upsert(session(receipt("before", 1), held: true))
        store.desktopStatusRows.show("s")
        try applyLatestDesktopTurn("early")
        store.acceptReceipt(receipt("next", 2, first: unread), for: "s", source: .notification)
        let checkedAt = try XCTUnwrap(store.codexSessionSync.lastSuccess["s"])
        XCTAssertNil(store.historyReadStateBySessionID["s"]?.latestCompletion)

        // 首次遇见的另一轮，服务端完成时间早于当前运行的开始时间。
        try applyLatestDesktopTurn("first", finished: true)

        let row = try XCTUnwrap(store.sessionsByID["s"])
        XCTAssertEqual(row.desktopTurn, .running("early"))
        XCTAssertEqual(store.historyReadStateBySessionID["s"]?.pendingTurnID, "early")
        XCTAssertEqual(store.codexSessionSync.lastSuccess["s"], checkedAt)
        XCTAssertFalse(store.isHistorySessionUnread(row))
        store.expireDesktopEvidence(now: checkedAt.addingTimeInterval(11))
        XCTAssertEqual(store.sessionsByID["s"]?.desktopTurn, .unknown)
        XCTAssertFalse(store.unreadHistorySessionIDs.contains("s"))
    }

    func testEarlierDesktopEndCannotReplaceNewerCompletedTurnWhileHeld() throws {
        try checkEarlierDesktopEndAfterCompletion(held: true)
    }

    func testEarlierDesktopEndCannotReplaceNewerCompletedTurnAtRelease() throws {
        try checkEarlierDesktopEndAfterCompletion(held: false)
    }

    func testDesktopEndOrderingAllowsSameSecondAndResetsOnNewConnection() throws {
        store.upsert(session(nil, held: true))
        store.desktopStatusRows.show("s")
        func finish(_ turn: String, at second: Int64) throws {
            let probe = try XCTUnwrap(store.desktopProbes(now: store.sessionListNow()).first)
            store.applyDesktopProbe(probe, result: .object([
                "writerHeldElsewhere": .bool(true),
                "data": .array([.object([
                    "id": .string(turn), "status": .string("completed"), "completedAt": .int(second)
                ])])
            ]))
        }
        try finish("first", at: 1000)
        try finish("second", at: 1000)
        XCTAssertEqual(store.historyReadStateBySessionID["s"]?.latestCompletion?.turnID, "second")
        XCTAssertTrue(store.unreadHistorySessionIDs.contains("s"))

        var reconnected = session(nil, held: true)
        reconnected.codexStateConnection = UUID()
        store.upsert(reconnected)
        try finish("other", at: 999)
        XCTAssertEqual(store.sessionsByID["s"]?.desktopTurn, .ended("other"))
    }

    private func checkEarlierDesktopEndAfterCompletion(held: Bool) throws {
        store.upsert(session(nil, held: true))
        store.desktopStatusRows.show("s")
        try applyLatestDesktopTurn("early", finished: true)
        XCTAssertEqual(store.historyReadStateBySessionID["s"]?.readCompletion?.turnID, "early")

        try applyLatestDesktopTurn("first", held: held, finished: true)

        let row = try XCTUnwrap(store.sessionsByID["s"])
        XCTAssertEqual(row.writerHeldElsewhere, held)
        XCTAssertEqual(row.desktopTurn, held ? .ended("early") : nil)
        XCTAssertEqual(store.historyReadStateBySessionID["s"]?.latestCompletion?.turnID, "early")
        XCTAssertFalse(store.isHistorySessionUnread(row))
        XCTAssertNil(store.historyCompletionObservedAtBySessionID["s"])
    }

    func testPreviouslyFinishedDesktopTurnCannotEndNewerOpenTurn() throws {
        store.upsert(session(receipt("before", 1), held: true))
        store.desktopStatusRows.show("s")
        try applyLatestDesktopTurn("first", finished: true)
        XCTAssertEqual(store.historyReadStateBySessionID["s"]?.latestCompletion?.turnID, "first")
        try applyLatestDesktopTurn("early")
        store.acceptReceipt(receipt("next", 2, first: unread), for: "s", source: .notification)
        XCTAssertEqual(store.sessionsByID["s"]?.desktopTurn, .running("early"))
        let checkedAt = try XCTUnwrap(store.codexSessionSync.lastSuccess["s"])

        // 同一连接上，历史索引又返回了早在当前运行之前就已确认完成的那一轮。
        try applyLatestDesktopTurn("first", finished: true)

        let row = try XCTUnwrap(store.sessionsByID["s"])
        XCTAssertEqual(row.desktopTurn, .running("early"))
        XCTAssertEqual(store.historyReadStateBySessionID["s"]?.pendingTurnID, "early")
        XCTAssertFalse(store.isHistorySessionUnread(row))
        XCTAssertEqual(store.codexSessionSync.lastSuccess["s"], checkedAt)
        store.expireDesktopEvidence(now: checkedAt.addingTimeInterval(11))
        XCTAssertEqual(store.sessionsByID["s"]?.desktopTurn, .unknown)
        XCTAssertFalse(store.unreadHistorySessionIDs.contains("s"))
    }

    func testPageWithoutReceiptUsesRequestTimeToKeepOnlyNewerDesktopEvidence() throws {
        store.upsert(session(nil, held: true))
        store.desktopStatusRows.show("s")
        try applyLatestDesktopTurn("early")
        let checkedAt = try XCTUnwrap(store.codexSessionSync.lastSuccess["s"])
        let workspace = AgentWorkspace(project: makeProject(id: "work"))
        func mergePage(_ offset: TimeInterval) {
            let page = SessionsPage(sessions: [session(nil)], requestedAt: checkedAt.addingTimeInterval(offset))
            store.mergeSessionPage(store.sessions(page, in: workspace))
        }
        mergePage(-1)
        XCTAssertEqual(store.sessionsByID["s"]?.desktopTurn, .running("early"))
        XCTAssertEqual(store.codexSessionSync.lastSuccess["s"], checkedAt)
        store.expireDesktopEvidence(now: checkedAt.addingTimeInterval(11))
        mergePage(-1)
        XCTAssertEqual(store.sessionsByID["s"]?.desktopTurn, .unknown)
        XCTAssertEqual(store.sessionsByID["s"]?.writerHeldElsewhere, true)
        mergePage(1)
        XCTAssertEqual(store.sessionsByID["s"]?.writerHeldElsewhere, false)
        XCTAssertNil(store.sessionsByID["s"]?.desktopTurn)
        XCTAssertNil(store.historyCompletionObservedAtBySessionID["s"])
    }

    func testObservedDesktopRunFinishesWhenReleaseProbeConfirmsSameTurn() throws {
        var row = session(nil, held: true)
        row.updatedAt = now
        store.upsert(row)
        store.desktopStatusRows.show("s")
        try applyLatestDesktopTurn("early")
        XCTAssertEqual(store.historyReadStateBySessionID["s"]?.pendingTurnID, "early")
        XCTAssertFalse(store.unreadHistorySessionIDs.contains("s"))

        // 占用释放的同时，最新一轮明确完成，探测返回的 ID 与已观察到的运行完全匹配。
        try applyLatestDesktopTurn("early", held: false, finished: true)

        let released = try XCTUnwrap(store.sessionsByID["s"])
        XCTAssertEqual(released.writerHeldElsewhere, false)
        XCTAssertNil(released.desktopTurn)
        XCTAssertEqual(store.historyReadStateBySessionID["s"]?.latestCompletion?.turnID, "early")
        XCTAssertTrue(store.isHistorySessionUnread(released))
        XCTAssertNotNil(store.historyCompletionObservedAtBySessionID["s"])
    }

    func testReleaseCanConfirmExpiredRunButCannotInventCompletionFromInvalidTime() throws {
        store.upsert(session(nil, held: true))
        store.desktopStatusRows.show("s")
        try applyLatestDesktopTurn("early")
        let checkedAt = try XCTUnwrap(store.codexSessionSync.lastSuccess["s"])
        store.expireDesktopEvidence(now: checkedAt.addingTimeInterval(11))
        try applyLatestDesktopTurn("early", held: false, finished: true)
        XCTAssertEqual(store.historyReadStateBySessionID["s"]?.latestCompletion?.turnID, "early")
        XCTAssertNotNil(store.historyCompletionObservedAtBySessionID["s"])
        store.upsert(session(nil, held: true))
        try applyLatestDesktopTurn("later")
        let probe = try XCTUnwrap(store.desktopProbes(now: store.sessionListNow()).first)
        store.applyDesktopProbe(probe, result: .object([
            "writerHeldElsewhere": .bool(false),
            "data": .array([.object([
                "id": .string("later"), "status": .string("completed"),
                "startedAt": .int(100), "completedAt": .int(99)
            ])])
        ]))
        XCTAssertEqual(store.sessionsByID["s"]?.writerHeldElsewhere, false)
        XCTAssertNotEqual(store.historyReadStateBySessionID["s"]?.latestCompletion?.turnID, "later")
        XCTAssertNil(store.historyCompletionObservedAtBySessionID["s"])
    }

    func testOlderVisibleReplyCannotReadLaterTimestampOnlyCompletionWithoutReceipt() async throws {
        var row = session(nil, held: true)
        row.updatedAt = now
        store.upsert(row)
        store.selectedSessionID = "s"
        store.updateSession("s") { $0.desktopTurn = .running("first") }
        store.updateSession("s") { $0.desktopTurn = .ended("first") }
        XCTAssertTrue(store.unreadHistorySessionIDs.contains("s"))
        let first = VisibleSessionResult(
            lease: store.currentSelectionLease(), connectionID: connection,
            receipt: nil, local: nil, turnID: "first", messageID: "first-reply"
        )

        // 列表先于正文出现下一轮，只有时间前移，未提供回合 ID 或官方回执。
        row.writerHeldElsewhere = false
        row.updatedAt = now.addingTimeInterval(30)
        store.upsert(row)
        let latest = try XCTUnwrap(store.historyReadStateBySessionID["s"]?.latestCompletion)
        XCTAssertEqual(latest.updatedAt, row.updatedAt)
        XCTAssertNil(latest.turnID)
        XCTAssertTrue(store.unreadHistorySessionIDs.contains("s"))

        await store.acknowledgeVisibleResult(first) { true }

        XCTAssertTrue(store.unreadHistorySessionIDs.contains("s"))
        XCTAssertNotEqual(store.historyReadStateBySessionID["s"]?.readCompletion, latest)
    }

    func testLocalCodexReadRechecksVisibleReplyWhenOnlyRecencyAdvances() async throws {
        var row = session(nil)
        row.updatedAt = now
        row.recencyAt = now.addingTimeInterval(-60)
        let first = CodexHistoryMessage(
            id: "first", role: "assistant", content: "旧回复", createdAt: now, turnID: "early", itemID: "reply-1",
            sendStatus: .confirmed, turnLifecycle: .completed
        )
        let latest = CodexHistoryMessage(
            id: "latest", role: "assistant", content: "新回复", createdAt: now, turnID: "later", itemID: "reply-2",
            sendStatus: .confirmed, turnLifecycle: .completed
        )
        let client = MockSessionStoreClient(projects: [makeProject(id: "work")], sessions: [row], messagesResult: [first])
        let messages = ConversationStore()
        store = SessionStore(
            appStore: app, conversationStore: messages, logStore: LogStore(),
            sessionHistoryReadStateStore: SessionHistoryReadStateStore(defaults: defaults), clientFactory: { client }
        )
        store.upsert(row)
        store.selectedSessionID = row.id
        let loaded = await store.loadHistory(for: row, quiet: true)
        XCTAssertTrue(loaded)
        XCTAssertFalse(store.isHistorySessionUnread(row))

        // 列表已认出另一轮活动，但两轮的 updatedAt 仍在同一秒。屏幕只保留了旧回复。
        row.recencyAt = now
        store.upsert(row)
        let completion = try XCTUnwrap(store.historyReadStateBySessionID[row.id]?.latestCompletion)
        XCTAssertNil(completion.turnID)
        XCTAssertTrue(store.isHistorySessionUnread(row))
        func target() throws -> VisibleSessionResult {
            let source = messages.timelineSource(for: row.id)
            let reply = try XCTUnwrap(source.messages.last)
            return VisibleSessionResult(
                lease: store.currentSelectionLease(), connectionID: connection, receipt: nil,
                local: .init(completion: completion, revision: source.revision, replyID: try XCTUnwrap(reply.stableID)),
                turnID: try XCTUnwrap(reply.turnID), messageID: ConversationTimelineItem.message(reply).id
            )
        }

        client.messagesPageHandler = { _ in HistoryMessagesPage(messages: [first, latest]) }
        let oldTarget = try target()
        XCTAssertEqual(oldTarget.turnID, "early")
        await store.acknowledgeVisibleResult(oldTarget) { true }
        XCTAssertTrue(store.isHistorySessionUnread(row), "补回新回复后必须等待新的可见目标")
        XCTAssertEqual(client.requestedMessageSessionIDs.count, 2)

        let newTarget = try target()
        XCTAssertEqual(newTarget.turnID, "later")
        await store.acknowledgeVisibleResult(newTarget) { true }
        XCTAssertFalse(store.isHistorySessionUnread(row))
        XCTAssertEqual(client.requestedMessageSessionIDs.count, 2)
    }

    func testLocalCodexReadRequiresCurrentVisibleReplyReturnedByHistory() async throws {
        var row = session(nil)
        let reply = CodexHistoryMessage(
            id: "reply", role: "assistant", content: "正文", createdAt: now, turnID: "early", itemID: "answer",
            sendStatus: .confirmed, turnLifecycle: .completed
        )
        let client = MockSessionStoreClient(projects: [makeProject(id: "work")], sessions: [row], messagesResult: [reply])
        let messages = ConversationStore()
        store = SessionStore(
            appStore: app, conversationStore: messages, logStore: LogStore(),
            sessionHistoryReadStateStore: SessionHistoryReadStateStore(defaults: defaults), clientFactory: { client }
        )
        store.upsert(row)
        store.selectedSessionID = row.id
        await store.loadHistory(for: row, quiet: true)
        let visible = try XCTUnwrap(messages.messages(for: row.id).last)
        let replyID = try XCTUnwrap(visible.stableID)
        func target() throws -> VisibleSessionResult {
            let completion = try XCTUnwrap(store.historyReadStateBySessionID[row.id]?.latestCompletion)
            return VisibleSessionResult(
                lease: store.currentSelectionLease(), connectionID: connection, receipt: nil,
                local: .init(completion: completion, revision: messages.timelineSource(for: row.id).revision, replyID: replyID),
                turnID: "early", messageID: ConversationTimelineItem.message(visible).id
            )
        }
        row.updatedAt = now
        store.upsert(row)
        let older = try target()
        row.updatedAt = now.addingTimeInterval(10)
        store.upsert(row)
        await store.acknowledgeVisibleResult(older) { true }
        XCTAssertTrue(store.isHistorySessionUnread(row))
        XCTAssertEqual(client.requestedMessageSessionIDs.count, 1)

        client.messagesPageHandler = { _ in HistoryMessagesPage(messages: []) }
        await store.acknowledgeVisibleResult(try target()) { true }
        XCTAssertTrue(store.isHistorySessionUnread(row), "空页保留的旧回复不能代读")
        XCTAssertEqual(client.requestedMessageSessionIDs.count, 2)

        client.messagesPageHandler = nil
        let loaded = await store.loadHistory(for: row, quiet: true, force: true)
        XCTAssertTrue(loaded)
        await store.acknowledgeVisibleResult(try target()) { true }
        XCTAssertFalse(store.isHistorySessionUnread(row), "本次首屏确认且已显示的最新回复应能标已读")
    }

    func testExplicitLocalReadReleasesOnlyCurrentVisitMarkAndRespectsLaterMarkDuringRefresh() async throws {
        var row = session(nil)
        let reply = CodexHistoryMessage(
            id: "answer", role: "assistant", content: "新回复", createdAt: now, turnID: "latest", itemID: "reply",
            sendStatus: .confirmed, turnLifecycle: .completed
        )
        let client = MockSessionStoreClient(projects: [makeProject(id: "work")], sessions: [row], messagesResult: [reply])
        let messages = ConversationStore()
        store = SessionStore(
            appStore: app, conversationStore: messages, logStore: LogStore(),
            sessionHistoryReadStateStore: SessionHistoryReadStateStore(defaults: defaults), clientFactory: { client }
        )
        store.upsert(row)
        store.selectedSessionID = row.id
        let lease = store.currentSelectionLease()
        store.markHistorySessionUnread(row.id)
        XCTAssertEqual(store.codexSessionSync.manualUnread[row.id], lease)
        XCTAssertTrue(store.isHistorySessionUnread(row))
        store.markHistorySessionRead(row.id)
        XCTAssertNil(store.codexSessionSync.manualUnread[row.id])
        XCTAssertFalse(store.isHistorySessionUnread(row))

        row.updatedAt = now
        store.upsert(row)
        let loaded = await store.loadHistory(for: row, quiet: true)
        XCTAssertTrue(loaded)
        XCTAssertTrue(store.isHistorySessionUnread(row))
        func target() throws -> VisibleSessionResult {
            let source = messages.timelineSource(for: row.id)
            let visible = try XCTUnwrap(source.messages.last)
            let completion = try XCTUnwrap(store.historyReadStateBySessionID[row.id]?.latestCompletion)
            return VisibleSessionResult(
                lease: lease, connectionID: connection, receipt: nil,
                local: .init(completion: completion, revision: source.revision, replyID: try XCTUnwrap(visible.stableID)),
                turnID: try XCTUnwrap(visible.turnID), messageID: ConversationTimelineItem.message(visible).id
            )
        }
        await store.acknowledgeVisibleResult(try target()) { true }
        XCTAssertFalse(store.isHistorySessionUnread(row), "同一停留期间看到后续结果，应能自动确认")

        // 列表再前进，自动确认正在补查正文。用户先主动读回再标未读，旧请求返回相同回复。
        row.updatedAt = now.addingTimeInterval(10)
        store.upsert(row)
        client.messagesPageHandler = { [weak self] id in
            if let self {
                await MainActor.run {
                    self.store.markHistorySessionRead(id)
                    self.store.markHistorySessionUnread(id)
                }
            }
            return HistoryMessagesPage(messages: [reply])
        }
        await store.acknowledgeVisibleResult(try target()) { true }
        XCTAssertEqual(client.requestedMessageSessionIDs.count, 2)
        XCTAssertEqual(store.currentSelectionLease(), lease)
        XCTAssertEqual(store.codexSessionSync.manualUnread[row.id], lease)
        XCTAssertTrue(store.isHistorySessionUnread(row), "在途补查不能撤销后来手动设置的未读")
        XCTAssertNil(store.historyReadStateBySessionID[row.id]?.readCompletion)
    }

    func testLocalCodexReadCannotUseEarlierReplyWhenLatestTurnHasNoVisibleMessage() async throws {
        var row = session(nil)
        let reply = CodexHistoryMessage(
            id: "reply", role: "assistant", content: "较早的正文", createdAt: now, turnID: "early", itemID: "answer",
            sendStatus: .confirmed, turnLifecycle: .completed
        )
        let client = MockSessionStoreClient(projects: [makeProject(id: "work")], sessions: [row])
        client.messagesPageHandler = { _ in
            HistoryMessagesPage(messages: [reply], turnStates: [
                .init(id: "early", lifecycle: .completed), .init(id: "later", lifecycle: .completed)
            ])
        }
        let messages = ConversationStore()
        store = SessionStore(
            appStore: app, conversationStore: messages, logStore: LogStore(),
            sessionHistoryReadStateStore: SessionHistoryReadStateStore(defaults: defaults), clientFactory: { client }
        )
        store.upsert(row)
        store.selectedSessionID = row.id
        row.updatedAt = now
        store.upsert(row)
        let loaded = await store.loadHistory(for: row, quiet: true, force: true)
        XCTAssertTrue(loaded)
        let completion = try XCTUnwrap(store.historyReadStateBySessionID[row.id]?.latestCompletion)
        XCTAssertNil(completion.turnID)
        XCTAssertTrue(store.isHistorySessionUnread(row))
        let visible = try XCTUnwrap(messages.messages(for: row.id).last)
        let replyID = try XCTUnwrap(visible.stableID)
        let target = VisibleSessionResult(
            lease: store.currentSelectionLease(), connectionID: connection, receipt: nil,
            local: .init(completion: completion, revision: messages.timelineSource(for: row.id).revision, replyID: replyID),
            turnID: "early", messageID: ConversationTimelineItem.message(visible).id
        )

        await store.acknowledgeVisibleResult(target) { true }

        XCTAssertTrue(store.isHistorySessionUnread(row), "最新一轮的正文尚未返回，不能拿前一轮回复代读")
    }

    func testLocalCodexReadAcceptsLatestReplyAfterItemEnrichment() async throws {
        var row = session(nil)
        let client = OrderedHistoryPageClient(projects: [], page: SessionsPage(sessions: [row]))
        let messages = ConversationStore()
        store = SessionStore(
            appStore: app, conversationStore: messages, logStore: LogStore(),
            sessionHistoryReadStateStore: SessionHistoryReadStateStore(defaults: defaults), clientFactory: { client }
        )
        store.upsert(row)
        store.selectedSessionID = row.id
        row.updatedAt = now
        store.upsert(row)
        let loading = Task { @MainActor in await self.store.loadHistory(for: row, quiet: true, force: true) }
        await client.waitForHistoryRequestCount(1)
        let items = HistoryTurnItemsContinuation(
            turnID: "latest", turn: ["id": .string("latest"), "status": .string("completed")],
            turnIndex: 0, itemOffset: 0, cursor: nil, pageLimit: 50,
            threadIsActive: false, isLatestTurn: true, hasVisibleUserMessageBefore: false
        )
        client.resolveHistoryRequest(at: 0, with: HistoryMessagesPage(
            messages: [], itemContinuations: [items], turnStates: [.init(id: "latest", lifecycle: .completed)]
        ))
        let loaded = await loading.value
        XCTAssertTrue(loaded)
        XCTAssertTrue(store.isHistorySessionUnread(row))
        await client.waitForHistoryItemRequestCount(1)
        client.resolveHistoryItemRequest(at: 0, with: HistoryTurnItemsPage(
            messages: [CodexHistoryMessage(
                id: "reply", role: "assistant", content: "补齐的正文", createdAt: now, turnID: "latest", itemID: "answer",
                sendStatus: .confirmed, turnLifecycle: .completed
            )], itemIDs: ["answer"], continuation: nil
        ))
        await waitForHistoryItemEnrichmentToFinish(in: store, sessionID: row.id)
        let source = messages.timelineSource(for: row.id)
        let visible = try XCTUnwrap(source.messages.last)
        let completion = try XCTUnwrap(store.historyReadStateBySessionID[row.id]?.latestCompletion)
        let target = VisibleSessionResult(
            lease: store.currentSelectionLease(), connectionID: connection, receipt: nil,
            local: .init(completion: completion, revision: source.revision, replyID: try XCTUnwrap(visible.stableID)),
            turnID: "latest", messageID: ConversationTimelineItem.message(visible).id
        )
        await store.acknowledgeVisibleResult(target) { true }
        XCTAssertFalse(store.isHistorySessionUnread(row))
    }

    func testRenderDesktopStateRows() throws {
        let theme = ThemeStore(defaults: defaults)
        let examples: [(String, CodexDesktopTurn, CodexAppServerJSONValue)] = [
            ("正在执行", .running("early"), unread),
            ("等待确认", .unknown, unread),
            ("已完成，未读", .ended("early"), unread),
            ("已完成，已读", .ended("early"), .null)
        ]
        let rows = try examples.enumerated().map { index, example in
            let (title, state, first) = example
            let id = "row-\(index)"
            var row = session(receipt("v", 1, first: first), held: true, id: id)
            row.title = title
            store.upsert(row)
            if state == .unknown {
                store.updateSession(id) { $0.desktopTurn = .running("early") }
                store.codexSessionSync.lastSuccess[id] = now
                store.expireDesktopEvidence(now: now.addingTimeInterval(11))
            } else {
                store.updateSession(id) { $0.desktopTurn = state }
            }
            return try XCTUnwrap(store.sessionsByID[id])
        }
        let unreadIDs = store.unreadHistorySessionIDs
        XCTAssertEqual(unreadIDs, ["row-2"])
        let view = VStack(spacing: 6) {
            ForEach(rows.indices, id: \.self) { index in
                let row = rows[index]
                SessionIndexRow(
                    session: row, foregroundActivity: nil, isSelected: false, isPinned: false,
                    isArchived: false, reminder: nil, isObserving: false,
                    isUnread: unreadIDs.contains(row.id),
                    density: .compact, leadingSlot: .geometricGlyph, currentDate: { Date(timeIntervalSince1970: 1_000) }
                )
            }
        }
        .padding(16).frame(width: 390).background(Color.white)
        .environmentObject(theme).environment(\.colorScheme, .light)
        let image = try XCTUnwrap(ImageRenderer(content: view).uiImage)
        XCTAssertGreaterThan(image.size.height, 120)
        let attachment = XCTAttachment(image: image)
        attachment.name = "CodexDesktopStateRows"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
