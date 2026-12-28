import Combine
import Foundation
import Observation
import XCTest
@testable import MimiRemote

final class WorkspaceMergedSessionEngineTests: XCTestCase {
    private let hostScope = HostScope(profileID: "host-a", installationID: "inst-a", generation: 1)

    private func makeSession(
        id: String,
        projectID: String = "ws-1",
        runtimeProvider: String,
        updatedAtMs: Int64,
        parentThreadID: String? = nil,
        isSubagent: Bool? = nil
    ) -> AgentSession {
        let date = Date(timeIntervalSince1970: Double(updatedAtMs) / 1000.0)
        return AgentSession(
            id: id,
            projectID: projectID,
            project: "demo",
            dir: "/Users/dev/demo",
            title: "\(runtimeProvider)-\(id)",
            status: SessionStatus.completed.rawValue,
            source: runtimeProvider,
            runtimeProvider: runtimeProvider,
            resumeID: id,
            createdAt: date,
            updatedAt: date,
            recencyAt: date,
            parentThreadID: parentThreadID,
            isSubagent: isSubagent
        )
    }

    private func makePage(
        runtime: String,
        items: [(id: String, epochMs: Int64, parentThreadID: String?, isSubagent: Bool?)],
        nextCursor: String? = nil,
        hasMore: Bool = false,
        listMeta: SessionListMeta? = nil,
        overrideEvidence: [SessionID: RawSortEvidence] = [:]
    ) -> SessionsPage {
        var sessions: [AgentSession] = []
        var evidence: [SessionID: RawSortEvidence] = [:]
        for item in items {
            let session = makeSession(
                id: item.id,
                runtimeProvider: runtime,
                updatedAtMs: item.epochMs,
                parentThreadID: item.parentThreadID,
                isSubagent: item.isSubagent
            )
            sessions.append(session)
            evidence[item.id] = overrideEvidence[item.id] ?? .epochMs(item.epochMs)
        }
        return SessionsPage(
            sessions: sessions,
            nextCursor: nextCursor,
            hasMore: hasMore,
            listMeta: listMeta,
            rawSortEvidenceBySessionID: evidence
        )
    }

    // MARK: - C1: Mixed Timestamp Units & Tie-Break Determinism

    func testWireTimestampUnitNormalizationAndTieBreakOrder() {
        // Legacy Rust Claude emits milliseconds; Claude SDK & Codex emit seconds; DeepSeek emits ms.
        let rustClaudeWire: [String: CodexAppServerJSONValue] = [
            "id": .string("c-rust"),
            "cliVersion": .string("alleycat-claude-bridge/0.1.0"),
            "updatedAt": .int(1_700_000_002_500)
        ]
        let sdkClaudeWire: [String: CodexAppServerJSONValue] = [
            "id": .string("c-sdk"),
            "cliVersion": .string("claude-agent-sdk/1.0"),
            "updatedAt": .int(1_700_000_002)
        ]
        let codexWire: [String: CodexAppServerJSONValue] = [
            "id": .string("x-1"),
            "updatedAt": .int(1_700_000_002)
        ]
        let deepSeekWire: [String: CodexAppServerJSONValue] = [
            "id": .string("d-1"),
            "updatedAt": .int(1_700_000_002_000)
        ]

        XCTAssertEqual(
            RawSortEvidence.fromWireThread(rustClaudeWire, runtimeProvider: "claude"),
            .epochMs(1_700_000_002_500)
        )
        XCTAssertEqual(
            RawSortEvidence.fromWireThread(sdkClaudeWire, runtimeProvider: "claude"),
            .epochMs(1_700_000_002_000)
        )
        XCTAssertEqual(
            RawSortEvidence.fromWireThread(codexWire, runtimeProvider: "codex"),
            .epochMs(1_700_000_002_000)
        )
        XCTAssertEqual(
            RawSortEvidence.fromWireThread(deepSeekWire, runtimeProvider: "deepseek"),
            .epochMs(1_700_000_002_000)
        )

        var engine = WorkspaceMergedSessionEngine(
            hostScope: hostScope,
            enabledRuntimes: [.codex, .claude, .agy, .deepseek]
        )
        let tiedMs: Int64 = 1_700_000_002_000
        engine.ingestPage(runtime: .deepseek, page: makePage(runtime: "deepseek", items: [("d1", tiedMs, nil, nil)]), isRefresh: true)
        engine.ingestPage(runtime: .agy, page: makePage(runtime: "agy", items: [("a1", tiedMs, nil, nil)], listMeta: SessionListMeta(complete: true)), isRefresh: true)
        engine.ingestPage(runtime: .claude, page: makePage(runtime: "claude", items: [("c1", tiedMs, nil, nil)]), isRefresh: true)
        engine.ingestPage(runtime: .codex, page: makePage(runtime: "codex", items: [("x1", tiedMs, nil, nil)]), isRefresh: true)

        let projection = engine.projection(targetVisibleCount: 20)
        XCTAssertEqual(projection.completeness, .completeExhausted)
        XCTAssertEqual(
            projection.visibleSessions.map(\.id),
            ["x1", "c1", "a1", "d1"],
            "Tied timestamps must deterministically sort by codex < claude < agy < deepseek"
        )
    }

    // MARK: - C3: Agy Degraded & Missing listMeta Stay Preview-Only, M10 Empty State Iron Rule

    func testAgyDegradedAndUnverifiedHealthPreventFalseCompleteOrEmpty() {
        var engine = WorkspaceMergedSessionEngine(
            hostScope: hostScope,
            enabledRuntimes: [.codex, .agy]
        )

        // Codex exhausted with 0 sessions; Agy returned degraded (complete: false) with 0 sessions.
        engine.ingestPage(runtime: .codex, page: makePage(runtime: "codex", items: [], hasMore: false), isRefresh: true)
        engine.ingestPage(
            runtime: .agy,
            page: makePage(
                runtime: "agy",
                items: [],
                hasMore: false,
                listMeta: SessionListMeta(complete: false, degradedReason: "sidecar_timeout")
            ),
            isRefresh: true
        )

        let degradedProjection = engine.projection(targetVisibleCount: 20)
        XCTAssertEqual(degradedProjection.completeness, .partial)
        XCTAssertNotNil(degradedProjection.partialNotice)
        XCTAssertEqual(degradedProjection.partialNotice?.degradedRuntimes, [.agy])

        // Missing listMeta on Agy must be classified as unverifiedHealth (not trusted completeExhausted),
        // without nagging legacy-server users with a permanent "partial results" banner.
        var unverifiedEngine = WorkspaceMergedSessionEngine(
            hostScope: hostScope,
            enabledRuntimes: [.agy]
        )
        unverifiedEngine.ingestPage(
            runtime: .agy,
            page: makePage(runtime: "agy", items: [("a1", 1_700_000_005_000, nil, nil)], hasMore: false, listMeta: nil),
            isRefresh: true
        )
        let unverifiedProjection = unverifiedEngine.projection(targetVisibleCount: 20)
        XCTAssertEqual(unverifiedProjection.completeness, .partial)
        XCTAssertEqual(unverifiedProjection.strictCommittedCount, 0)
        XCTAssertEqual(unverifiedProjection.visibleSessions.map(\.id), ["a1"])
        XCTAssertNil(unverifiedProjection.partialNotice)

        // Host-disabled runtimes (e.g., Claude turned off on Mac) must be excluded cleanly without banner.
        var hostDisabledEngine = WorkspaceMergedSessionEngine(
            hostScope: hostScope,
            enabledRuntimes: [.codex, .claude, .agy]
        )
        hostDisabledEngine.resetForRefresh(availableRuntimeProviders: ["codex", "agy"])
        hostDisabledEngine.ingestPage(
            runtime: .codex,
            page: makePage(runtime: "codex", items: [("x1", 1_700_000_006_000, nil, nil)], hasMore: false),
            isRefresh: true
        )
        hostDisabledEngine.ingestPage(
            runtime: .agy,
            page: makePage(
                runtime: "agy",
                items: [("a1", 1_700_000_005_000, nil, nil)],
                hasMore: false,
                listMeta: SessionListMeta(complete: true)
            ),
            isRefresh: true
        )
        let hostDisabledProjection = hostDisabledEngine.projection(targetVisibleCount: 20)
        XCTAssertEqual(hostDisabledProjection.completeness, .completeExhausted)
        XCTAssertNil(hostDisabledProjection.partialNotice)
        XCTAssertEqual(hostDisabledProjection.visibleSessions.map(\.id), ["x1", "a1"])

        // Legacy unverified stream with hasMore == true must NOT be auto-pumped once visible target is met.
        var noStormEngine = WorkspaceMergedSessionEngine(
            hostScope: hostScope,
            enabledRuntimes: [.codex, .agy]
        )
        noStormEngine.ingestPage(
            runtime: .codex,
            page: makePage(runtime: "codex", items: [("x1", 1_700_000_020_000, nil, nil)], hasMore: false),
            isRefresh: true
        )
        let agyPage1: [(id: String, epochMs: Int64, parentThreadID: String?, isSubagent: Bool?)] =
            (1...20).map { i in
                ("a-\(i)", 1_700_000_000_000 + Int64((21 - i) * 100), nil, nil)
            }
        noStormEngine.ingestPage(
            runtime: .agy,
            page: makePage(runtime: "agy", items: agyPage1, nextCursor: "agy-p2", hasMore: true, listMeta: nil),
            isRefresh: true
        )
        XCTAssertFalse(
            noStormEngine.needsMorePages(targetVisibleCount: 20),
            "Once Page 1 already satisfies target visible count, unverified Agy must not trigger follow-up RPC storms"
        )
        XCTAssertNil(noStormEngine.nextRuntimeToFetch(onlyHealthyForStrict: true))

        // All unavailable must produce .allUnavailable (never .completeExhausted).
        var unavailableEngine = WorkspaceMergedSessionEngine(
            hostScope: hostScope,
            enabledRuntimes: [.codex, .claude]
        )
        unavailableEngine.markUnavailable(.codex, reason: "offline")
        unavailableEngine.markUnavailable(.claude, reason: "offline")
        let unavailableProjection = unavailableEngine.projection(targetVisibleCount: 20)
        XCTAssertEqual(unavailableProjection.completeness, .allUnavailable)
    }

    // MARK: - C4-core: Same-ID Cross-Runtime Isolation (Engine + SessionHierarchy)

    func testSameSessionIDAcrossCodexAndClaudeNeverCollides() {
        var engine = WorkspaceMergedSessionEngine(
            hostScope: hostScope,
            enabledRuntimes: [.codex, .claude]
        )
        engine.ingestPage(
            runtime: .codex,
            page: makePage(runtime: "codex", items: [("shared-id", 1_700_000_010_000, nil, nil)], hasMore: false),
            isRefresh: true
        )
        engine.ingestPage(
            runtime: .claude,
            page: makePage(runtime: "claude", items: [("shared-id", 1_700_000_009_000, nil, nil)], hasMore: false),
            isRefresh: true
        )

        let projection = engine.projection(targetVisibleCount: 20)
        XCTAssertEqual(projection.visibleSessions.count, 2)
        XCTAssertEqual(projection.visibleSessions.map(\.runtimeProvider), ["codex", "claude"])

        let families = SessionHierarchy.families(projection.visibleSessions)
        XCTAssertEqual(families.count, 2)
        XCTAssertEqual(Set(families.map(\.renderID)).count, 2)
        let rows = SessionHierarchy.rows(families, collapsedRootIDs: [])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(Set(rows.map(\.renderID)).count, 2)
    }

    // MARK: - C5: Codex recencyAt: null -> .opaqueServerOrder

    func testCodexExplicitNullRecencyProducesOpaqueServerOrder() {
        let wire: [String: CodexAppServerJSONValue] = [
            "id": .string("codex-opaque"),
            "recencyAt": .null
        ]
        XCTAssertEqual(
            RawSortEvidence.fromWireThread(wire, runtimeProvider: "codex"),
            .opaqueServerOrder
        )

        var engine = WorkspaceMergedSessionEngine(hostScope: hostScope, enabledRuntimes: [.codex])
        engine.ingestPage(
            runtime: .codex,
            page: makePage(
                runtime: "codex",
                items: [("codex-opaque", 1_700_000_000_000, nil, nil)],
                hasMore: false,
                overrideEvidence: ["codex-opaque": .opaqueServerOrder]
            ),
            isRefresh: true
        )
        let projection = engine.projection(targetVisibleCount: 20)
        XCTAssertEqual(projection.visibleSessions.map(\.id), ["codex-opaque"])
        XCTAssertEqual(projection.strictCommittedCount, 0)
    }

    // MARK: - C6a / C6b: Known Ownership Merge & Late-Page Subagent Back-Propagation (20 -> 19 -> 20)

    func testLatePageSubagentBackPropagationWithdrawsCompleteAndRefills() {
        var engine = WorkspaceMergedSessionEngine(hostScope: hostScope, enabledRuntimes: [.codex])

        // Page 1 returns 20 seemingly root sessions (ts: 20_000 down to 1_000), hasMore: true.
        let page1Items: [(id: String, epochMs: Int64, parentThreadID: String?, isSubagent: Bool?)] =
            (1...20).map { i in
                let id = "s-\(i)"
                let ts = Int64((21 - i) * 1000) + 1_700_000_000_000
                return (id, ts, nil, nil)
            }
        engine.ingestPage(
            runtime: .codex,
            page: makePage(runtime: "codex", items: page1Items, nextCursor: "c2", hasMore: true),
            isRefresh: true
        )
        XCTAssertEqual(engine.projection(targetVisibleCount: 20).completeness, .complete)
        XCTAssertEqual(engine.projection(targetVisibleCount: 20).visibleSessions.count, 20)

        // Page 2 retroactively tags s-5 as a subagent (e.g., via parentThreadID) without adding another root yet.
        engine.ingestPage(
            runtime: .codex,
            page: makePage(
                runtime: "codex",
                items: [("s-5", 1_700_000_016_000, "s-1", true)],
                nextCursor: "c3",
                hasMore: true
            ),
            isRefresh: false
        )
        let afterBackprop = engine.projection(targetVisibleCount: 20)
        XCTAssertEqual(afterBackprop.visibleSessions.count, 19, "s-5 must be filtered out retroactively")
        XCTAssertFalse(afterBackprop.visibleSessions.contains(where: { $0.id == "s-5" }))
        XCTAssertTrue(engine.needsMorePages(targetVisibleCount: 20), "Must request another page to refill 19 -> 20")

        // Page 3 supplies root s-21 -> refilled to 20.
        engine.ingestPage(
            runtime: .codex,
            page: makePage(
                runtime: "codex",
                items: [("s-21", 1_700_000_000_500, nil, nil)],
                nextCursor: nil,
                hasMore: false
            ),
            isRefresh: false
        )
        let refilled = engine.projection(targetVisibleCount: 20)
        XCTAssertEqual(refilled.visibleSessions.count, 20)
        XCTAssertEqual(refilled.completeness, .completeExhausted)
    }

    // MARK: - C7: Atomic Budget Concurrency & Exhausted Stream Zero Follow-Up RPCs

    func testRPCBudgetLedgerAtomicConcurrencyAndExhaustedStreamSkipsRPC() {
        let ledger = SessionListRPCBudgetLedger(maxPerRuntimeRPCs: 12, maxTotalRPCs: 16, maxConcurrentRPCs: 2)

        // Consume 15 of 16 total RPCs cleanly.
        for i in 0..<15 {
            let provider = i % 2 == 0 ? "codex" : "claude"
            XCTAssertEqual(ledger.reserve(runtimeProvider: provider), .reserved)
            ledger.finish(runtimeProvider: provider)
        }

        // At 15/16, two ready streams attempting reserve concurrently must admit at most 1.
        let r1 = ledger.reserve(runtimeProvider: "codex")
        let r2 = ledger.reserve(runtimeProvider: "claude")
        XCTAssertEqual(r1, .reserved)
        XCTAssertEqual(r2, .totalBudgetExhausted)

        // Exhausted DeepSeek stream must never be selected for follow-up RPCs.
        var engine = WorkspaceMergedSessionEngine(hostScope: hostScope, enabledRuntimes: [.codex, .deepseek])
        engine.ingestPage(
            runtime: .deepseek,
            page: makePage(runtime: "deepseek", items: [("d1", 1_700_000_005_000, nil, nil)], hasMore: false),
            isRefresh: true
        )
        engine.ingestPage(
            runtime: .codex,
            page: makePage(runtime: "codex", items: [("x1", 1_700_000_004_000, nil, nil)], nextCursor: "c2", hasMore: true),
            isRefresh: true
        )
        XCTAssertEqual(engine.nextRuntimeToFetch(), .codex)
        XCTAssertNil(engine.nextRuntimeToFetch(excluding: [.codex]))
    }

    // MARK: - C8: Controlled Global pageDisposition Contract (P1-3d)

    func testControlledGlobalPageDispositionContract() {
        XCTAssertEqual(
            SessionListMeta.resolvedDisposition(from: nil, isControlledGlobal: true),
            .unverifiedGlobalDisposition
        )
        XCTAssertEqual(
            SessionListMeta.resolvedDisposition(
                from: SessionListMeta(rawPageDisposition: "same_page_retry", retryReason: "git_ownership_pending"),
                isControlledGlobal: true
            ),
            .samePageRetry(reason: "git_ownership_pending")
        )
        XCTAssertEqual(
            SessionListMeta.resolvedDisposition(
                from: SessionListMeta(rawPageDisposition: "advance"),
                isControlledGlobal: true
            ),
            .advance
        )

        var engine = WorkspaceMergedSessionEngine(hostScope: hostScope, enabledRuntimes: [.codex])
        engine.ingestPage(
            runtime: .codex,
            page: makePage(
                runtime: "codex",
                items: [("x1", 1_700_000_005_000, nil, nil)],
                hasMore: false,
                listMeta: nil
            ),
            isControlledGlobal: true,
            isRefresh: true
        )
        let stream = engine.streams[.codex]
        XCTAssertEqual(stream?.integrity, .unverifiedGlobalDisposition)
        XCTAssertNil(stream?.verifiedTailBoundMs, "Unverified global page must not advance watermark")
        XCTAssertEqual(engine.projection(targetVisibleCount: 20).completeness, .partial)
    }

    // MARK: - M8: BrowseScope Resolution Rules

    func testBrowseScopeResolutionRespectsEnabledCountAndDefaultToggle() {
        var state = WorkspaceRuntimeSelectionState()

        // Single enabled runtime must never expose .all even if defaultShowAllRuntimes is true.
        XCTAssertEqual(
            state.resolvedBrowseScope(
                preferredRuntime: .codex,
                defaultShowAllRuntimes: true,
                availableRuntimeProviders: ["codex"],
                enabledRuntimes: [.codex]
            ),
            .single(.codex)
        )

        // Multiple enabled runtimes respect defaultShowAllRuntimes toggle when no manual override is set.
        XCTAssertEqual(
            state.resolvedBrowseScope(
                preferredRuntime: .claude,
                defaultShowAllRuntimes: true,
                availableRuntimeProviders: ["codex", "claude"],
                enabledRuntimes: [.codex, .claude]
            ),
            .all
        )
        XCTAssertEqual(
            state.resolvedBrowseScope(
                preferredRuntime: .claude,
                defaultShowAllRuntimes: false,
                availableRuntimeProviders: ["codex", "claude"],
                enabledRuntimes: [.codex, .claude]
            ),
            .single(.claude)
        )

        // Manual override to .all wins until reset, and still collapses to .single if reduced to 1 enabled runtime.
        state.setBrowseScope(.all)
        XCTAssertEqual(
            state.resolvedBrowseScope(
                preferredRuntime: .claude,
                defaultShowAllRuntimes: false,
                availableRuntimeProviders: ["codex", "claude"],
                enabledRuntimes: [.codex, .claude]
            ),
            .all
        )
        XCTAssertEqual(
            state.resolvedBrowseScope(
                preferredRuntime: .claude,
                defaultShowAllRuntimes: false,
                availableRuntimeProviders: ["codex", "claude"],
                enabledRuntimes: [.claude]
            ),
            .single(.claude)
        )
    }

    // MARK: - Review Regression Coverage (#5.1 / #5.2 / #5.4 / #5.5 / #5.6 / #5.7)

    func testWireISO8601TimestampParsingAndUnitIsolation() {
        let fractionalISO = "2023-11-14T22:13:22.500Z"
        let wholeSecondISO = "2023-11-14T22:13:22Z"

        let deepSeekWire: [String: CodexAppServerJSONValue] = [
            "id": .string("d-iso"),
            "updatedAt": .string(fractionalISO)
        ]
        let legacyClaudeWire: [String: CodexAppServerJSONValue] = [
            "id": .string("c-iso"),
            "cliVersion": .string("alleycat-claude-bridge/0.1.0"),
            "updatedAt": .string(wholeSecondISO)
        ]
        let codexWire: [String: CodexAppServerJSONValue] = [
            "id": .string("x-iso"),
            "updatedAt": .string(fractionalISO)
        ]

        XCTAssertEqual(
            RawSortEvidence.fromWireThread(deepSeekWire, runtimeProvider: "deepseek"),
            .epochMs(1_700_000_002_500)
        )
        XCTAssertEqual(
            RawSortEvidence.fromWireThread(legacyClaudeWire, runtimeProvider: "claude"),
            .epochMs(1_700_000_002_000)
        )
        XCTAssertEqual(
            RawSortEvidence.fromWireThread(codexWire, runtimeProvider: "codex"),
            .epochMs(1_700_000_002_500)
        )
    }

    func testLoadingStreamNeverEmitsCompleteExhaustedAndNormalizesCleanly() {
        var engine = WorkspaceMergedSessionEngine(
            hostScope: hostScope,
            enabledRuntimes: [.codex, .claude]
        )
        engine.ingestPage(
            runtime: .codex,
            page: makePage(runtime: "codex", items: [("x1", 1_700_000_010_000, nil, nil)], hasMore: false),
            isRefresh: true
        )
        engine.markLoading(.claude)

        let loadingProjection = engine.projection(targetVisibleCount: 20)
        XCTAssertEqual(loadingProjection.completeness, .partial)
        XCTAssertTrue(loadingProjection.canLoadMore)

        engine.normalizeLoadingStreams()
        XCTAssertEqual(engine.streams[.claude]?.status, .idle)

        engine.ingestPage(
            runtime: .claude,
            page: makePage(
                runtime: "claude",
                items: [("c1", 1_700_000_009_000, nil, nil)],
                nextCursor: "c-p2",
                hasMore: true
            ),
            isRefresh: true
        )
        engine.markLoading(.claude)
        let loadMoreProjection = engine.projection(targetVisibleCount: 40)
        XCTAssertEqual(loadMoreProjection.completeness, .partial)
        XCTAssertTrue(loadMoreProjection.canLoadMore)

        engine.normalizeLoadingStreams()
        XCTAssertEqual(engine.streams[.claude]?.status, .ready)
    }

    @MainActor
    func testReconcileAvailableRuntimeProvidersRevivesHostDisabledWithoutWipingLoaded() async {
        let project = AgentProject(id: "ws-reconcile", name: "demo", path: "/Users/dev/demo")
        let codexSession = makeSession(id: "x1", runtimeProvider: "codex", updatedAtMs: 1_700_000_010_000)
        let claudeSession = makeSession(id: "c1", runtimeProvider: "claude", updatedAtMs: 1_700_000_009_000)
        var piSessions: [AgentSession] = []
        let client = MergedCoordinatorTestClient(projects: [project]) { runtime, _ in
            switch runtime {
            case "pi":
                return .success(SessionsPage(sessions: piSessions, nextCursor: nil, hasMore: false,
                                             rawSortEvidenceBySessionID: ["p1": .epochMs(1_700_000_012_000)]))
            case "codex":
                return .success(SessionsPage(
                    sessions: [codexSession],
                    nextCursor: nil,
                    hasMore: false,
                    rawSortEvidenceBySessionID: ["x1": .epochMs(1_700_000_010_000)]
                ))
            case "claude":
                return .success(SessionsPage(
                    sessions: [claudeSession],
                    nextCursor: nil,
                    hasMore: false,
                    rawSortEvidenceBySessionID: ["c1": .epochMs(1_700_000_009_000)]
                ))
            default:
                return .success(SessionsPage(sessions: [], nextCursor: nil, hasMore: false))
            }
        }
        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        store.projects = [project]
        store.availableRuntimeProviders = ["codex", "pi"]

        let coordinator = WorkspaceMergedSessionCoordinator()
        let key = WorkspaceMergedPresentationKey(
            hostScope: appStore.activeHostScope,
            workspaceID: project.id,
            workspacePath: project.path,
            enabledRuntimes: [.codex, .claude, .pi]
        )

        await coordinator.refresh(project: project, key: key, sessionStore: store)
        XCTAssertEqual(client.callCount(for: "codex"), 1)
        XCTAssertEqual(client.callCount(for: "claude"), 0)

        // Probe finishes and adds Claude: reconcile must revive Claude without wiping or refetching Codex.
        store.availableRuntimeProviders = ["codex", "claude", "pi"]
        await coordinator.reconcileAvailableRuntimeProviders(project: project, key: key, sessionStore: store)

        XCTAssertEqual(client.callCount(for: "codex"), 1)
        XCTAssertEqual(client.callCount(for: "claude"), 1)
        let projection = coordinator.projection(for: key, sessionStore: store)
        XCTAssertEqual(projection.visibleSessions.map(\.id), ["x1", "c1"])
        XCTAssertEqual(projection.completeness, .completeExhausted)
        XCTAssertEqual(coordinator.loadState(for: key), .loaded)

        // The first Pi listing was empty. A terminal prompt invalidates only Pi's exhausted page.
        piSessions = [makeSession(id: "p1", runtimeProvider: "pi", updatedAtMs: 1_700_000_012_000)]
        await coordinator.refreshRuntime(.pi, project: project, key: key, sessionStore: store)
        XCTAssertEqual(coordinator.projection(for: key, sessionStore: store).visibleSessions.map(\.id), ["p1", "x1", "c1"])
        XCTAssertEqual(client.callCount(for: "codex"), 1)
        XCTAssertEqual(client.callCount(for: "claude"), 1)
    }

    @MainActor
    func testRateLimitAndCancellationBlockRuntimeInPumpWithoutStormOrFalseFailure() async {
        let project = AgentProject(id: "ws-throttle", name: "demo", path: "/Users/dev/demo")
        let codexSession = makeSession(id: "x1", runtimeProvider: "codex", updatedAtMs: 1_700_000_010_000)
        let claudeSession = makeSession(id: "c1", runtimeProvider: "claude", updatedAtMs: 1_700_000_009_000)
        var page2Error: Error = sessionListPolicyError(retryAfterMs: 15_000)
        let client = MergedCoordinatorTestClient(projects: [project]) { runtime, cursor in
            if runtime == "codex" {
                return .success(SessionsPage(
                    sessions: [codexSession],
                    nextCursor: nil,
                    hasMore: false,
                    rawSortEvidenceBySessionID: ["x1": .epochMs(1_700_000_010_000)]
                ))
            }
            if cursor == nil {
                return .success(SessionsPage(
                    sessions: [claudeSession],
                    nextCursor: "c-p2",
                    hasMore: true,
                    rawSortEvidenceBySessionID: ["c1": .epochMs(1_700_000_009_000)]
                ))
            }
            return .failure(page2Error)
        }
        var now = Date(timeIntervalSince1970: 1_780_000_000)
        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }, sessionListNow: { now }
        )
        store.projects = [project]
        store.availableRuntimeProviders = ["codex", "claude"]

        let coordinator = WorkspaceMergedSessionCoordinator()
        let key = WorkspaceMergedPresentationKey(
            hostScope: appStore.activeHostScope,
            workspaceID: project.id,
            workspacePath: project.path,
            enabledRuntimes: [.codex, .claude]
        )

        // Initial refresh fetches page 1 for codex & claude, then page 2 for claude hits -32080 (>2s):
        // must stop after 1 page-2 attempt (total 2 calls for claude), never tight-loop 12x or emit failure banner.
        await coordinator.refresh(project: project, key: key, sessionStore: store)
        XCTAssertEqual(client.callCount(for: "claude"), 2)
        let afterRateLimit = coordinator.projection(for: key, sessionStore: store)
        XCTAssertEqual(afterRateLimit.visibleSessions.map(\.id), ["x1", "c1"])
        XCTAssertNil(afterRateLimit.partialNotice)
        XCTAssertEqual(coordinator.loadState(for: key), .loaded)

        await coordinator.loadMore(project: project, key: key, sessionStore: store)
        XCTAssertEqual(client.callCount(for: "claude"), 2, "冷却中翻页不重新请求")
        now = now.addingTimeInterval(15)

        // Next loadMore hits per-runtime CancellationError on page 2: must stop after 1 attempt and stay loaded.
        page2Error = CancellationError()
        await coordinator.loadMore(project: project, key: key, sessionStore: store)
        XCTAssertEqual(client.callCount(for: "claude"), 3)
        let afterCancel = coordinator.projection(for: key, sessionStore: store)
        XCTAssertEqual(afterCancel.visibleSessions.map(\.id), ["x1", "c1"])
        XCTAssertNil(afterCancel.partialNotice)
        XCTAssertEqual(coordinator.loadState(for: key), .loaded)
    }

    @MainActor
    func testManualFirstPageTimeoutKeepsPreviousRowsOutsideFreshPagination() async {
        let project = AgentProject(id: "ws-1", name: "demo", path: "/Users/dev/demo")
        let firstCodex = makePage(runtime: "codex", items: [("codex-old", 1_700_000_003_000, nil, nil)])
        let nextCodex = makePage(runtime: "codex", items: [("codex-new", 1_700_000_004_000, nil, nil)])
        let firstDeepSeek = makePage(runtime: "deepseek", items: [("deepseek-old", 1_700_000_002_000, nil, nil)])
        let nextDeepSeek = makePage(runtime: "deepseek", items: [("deepseek-new", 1_700_000_005_000, nil, nil)])
        var codexPage = firstCodex
        var deepSeekPage: Result<SessionsPage, Error> = .success(firstDeepSeek)
        var deepSeekAvailability: Result<Bool, Error> = .success(true)
        let client = MergedCoordinatorTestClient(projects: [project], runtimeAvailability: { runtime in
            if runtime == "deepseek" { return try deepSeekAvailability.get() }
            return runtime == "codex"
        }) { runtime, _ in
            runtime == "codex" ? .success(codexPage) : deepSeekPage
        }
        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(), clientFactory: { client }
        )
        store.projects = [project]
        store.availableRuntimeProviders = ["codex", "deepseek"]
        let coordinator = WorkspaceMergedSessionCoordinator()
        let key = WorkspaceMergedPresentationKey(
            hostScope: appStore.activeHostScope, workspaceID: project.id, workspacePath: project.path,
            enabledRuntimes: [.codex, .deepseek]
        )
        func refresh() async -> WorkspaceMergedProjection {
            await coordinator.refresh(project: project, key: key, sessionStore: store, restartFromFirst: true, reason: .manual)
            return coordinator.projection(for: key, sessionStore: store)
        }
        func assertPreview(_ projection: WorkspaceMergedProjection, ids: [String]) {
            XCTAssertEqual(projection.visibleSessions.map(\.id), ids)
            XCTAssertEqual(projection.displayableCount, 2)
            XCTAssertEqual(projection.totalLoadedListableCount, 1)
            XCTAssertEqual(projection.strictCommittedCount, 1)
            XCTAssertEqual(projection.partialNotice?.unavailableRuntimes, [.deepseek])
            XCTAssertEqual(coordinator.loadState(for: key), .loaded)
            XCTAssertFalse(projection.canLoadMore)
        }

        let initial = await refresh()
        XCTAssertEqual(initial.visibleSessions.map(\.id), ["codex-old", "deepseek-old"])
        XCTAssertEqual(initial.strictCommittedCount, 2)

        codexPage = nextCodex
        deepSeekPage = .failure(URLError(.timedOut))
        let timedOut = await refresh()
        assertPreview(timedOut, ids: ["codex-new", "deepseek-old"])

        // A failed health check here leaves the previously observed channel enabled.
        deepSeekAvailability = .failure(URLError(.timedOut))
        deepSeekPage = .failure(HarnessTransportError.timedOut)
        let timedOutAgain = await refresh()
        assertPreview(timedOutAgain, ids: ["codex-new", "deepseek-old"])
        XCTAssertEqual(client.callCount(for: "deepseek"), 3)

        deepSeekPage = .success(nextDeepSeek)
        let recovered = await refresh()
        XCTAssertEqual(recovered.visibleSessions.map(\.id), ["deepseek-new", "codex-new"])
        XCTAssertEqual(recovered.strictCommittedCount, 2)
        XCTAssertNil(recovered.partialNotice)

        deepSeekPage = .failure(URLError(.timedOut))
        let timedOutAfterRecovery = await refresh()
        assertPreview(timedOutAfterRecovery, ids: ["deepseek-new", "codex-new"])

        deepSeekAvailability = .success(false)
        let disabled = await refresh()
        XCTAssertEqual(disabled.visibleSessions.map(\.id), ["codex-new"])
        XCTAssertEqual(disabled.strictCommittedCount, 1)
        XCTAssertNil(disabled.partialNotice)
        XCTAssertEqual(client.callCount(for: "deepseek"), 5)
    }

    @MainActor
    func testTimeoutPreviewRemainsWhenAllCurrentListsFailAndDropsOnDefiniteFailure() async throws {
        let project = AgentProject(id: "ws-1", name: "demo", path: "/Users/dev/demo")
        let firstCodex = makePage(runtime: "codex", items: [("old-codex", 1_700_000_003_000, nil, nil)])
        let firstDeepSeek = makePage(runtime: "deepseek", items: [("old-deepseek", 1_700_000_002_000, nil, nil)])
        var results: [String: Result<SessionsPage, Error>] = ["codex": .success(firstCodex), "deepseek": .success(firstDeepSeek)]
        let client = MergedCoordinatorTestClient(projects: [project], runtimeAvailability: { _ in true }) { runtime, _ in
            results[runtime] ?? .success(SessionsPage(sessions: []))
        }
        let appStore = makeIsolatedAppStore()
        try await commitMergedTestHost("old-host", appStore: appStore)
        let store = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(), clientFactory: { client }
        )
        store.projects = [project]
        store.availableRuntimeProviders = ["codex", "deepseek"]
        let coordinator = WorkspaceMergedSessionCoordinator()
        func key() -> WorkspaceMergedPresentationKey {
            WorkspaceMergedPresentationKey(
                hostScope: appStore.activeHostScope, workspaceID: project.id, workspacePath: project.path,
                enabledRuntimes: [.codex, .deepseek]
            )
        }
        func refresh() async -> WorkspaceMergedProjection {
            let currentKey = key()
            await coordinator.refresh(project: project, key: currentKey, sessionStore: store, restartFromFirst: true, reason: .manual)
            return coordinator.projection(for: currentKey, sessionStore: store)
        }

        let initial = await refresh()
        XCTAssertEqual(initial.strictCommittedCount, 2)
        results = [
            "codex": .failure(CodexAppServerConnectionError.outcomeUnknown(
                method: "thread/list", id: .int(1), cause: L10n.text("ui.request_timed_out_after_sending")
            )),
            "deepseek": .failure(URLError(.timedOut)),
        ]
        let timedOut = await refresh()
        XCTAssertEqual(timedOut.visibleSessions.map(\.id), ["old-codex", "old-deepseek"])
        XCTAssertEqual(timedOut.completeness, .partial)
        XCTAssertEqual(timedOut.displayableCount, 2)
        XCTAssertEqual(timedOut.totalLoadedListableCount, 0)
        XCTAssertEqual(timedOut.strictCommittedCount, 0)

        results["deepseek"] = .failure(HarnessNativeUnavailableError.directoryNotConfigured)
        let unavailable = await refresh()
        XCTAssertEqual(unavailable.visibleSessions.map(\.id), ["old-codex"])
        XCTAssertEqual(unavailable.partialNotice?.unavailableRuntimes, [.codex, .deepseek])

        let oldKey = key()
        try await commitMergedTestHost("next-host", appStore: appStore)
        XCTAssertNotEqual(key().hostScope, oldKey.hostScope)
        XCTAssertTrue(coordinator.projection(for: oldKey, sessionStore: store).visibleSessions.isEmpty)
        let newHost = await refresh()
        XCTAssertTrue(newHost.visibleSessions.isEmpty)
        XCTAssertEqual(newHost.completeness, .allUnavailable)
    }

    @MainActor
    func testRetainedRowAllowsLocalExpansionToAnExhaustedFreshRow() async {
        let project = AgentProject(id: "ws-1", name: "demo", path: "/Users/dev/demo")
        let freshCount = SessionStore.initialSessionPageLimit
        let freshCodex = makePage(runtime: "codex", items: (0..<freshCount).map { index in
            ("fresh-\(index)", 1_700_000_003_000 - Int64(index), nil, nil)
        })
        let oldDeepSeek = makePage(runtime: "deepseek", items: [("retained-newest", 1_700_000_005_000, nil, nil)])
        var didTimeOut = false
        let client = MergedCoordinatorTestClient(projects: [project]) { runtime, _ in
            if runtime == "codex" { return .success(freshCodex) }
            return didTimeOut ? .failure(URLError(.timedOut)) : .success(oldDeepSeek)
        }
        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(), clientFactory: { client }
        )
        store.projects = [project]
        store.availableRuntimeProviders = ["codex", "deepseek"]
        let coordinator = WorkspaceMergedSessionCoordinator()
        let key = WorkspaceMergedPresentationKey(
            hostScope: appStore.activeHostScope, workspaceID: project.id, workspacePath: project.path,
            enabledRuntimes: [.codex, .deepseek]
        )
        await coordinator.refresh(project: project, key: key, sessionStore: store)
        didTimeOut = true
        await coordinator.refresh(project: project, key: key, sessionStore: store, restartFromFirst: true, reason: .manual)

        let partial = coordinator.projection(for: key, sessionStore: store)
        XCTAssertEqual(partial.visibleSessions.first?.id, "retained-newest")
        XCTAssertEqual(partial.visibleSessions.count, freshCount)
        XCTAssertEqual(partial.displayableCount, freshCount + 1)
        XCTAssertEqual(partial.totalLoadedListableCount, freshCount)
        XCTAssertEqual(partial.strictCommittedCount, freshCount)
        XCTAssertTrue(partial.canLoadMore)

        await coordinator.loadMore(project: project, key: key, sessionStore: store)

        let expanded = coordinator.projection(for: key, sessionStore: store)
        XCTAssertEqual(expanded.visibleSessions.count, freshCount + 1)
        XCTAssertEqual(expanded.visibleSessions.last?.id, "fresh-\(freshCount - 1)")
        XCTAssertFalse(expanded.canLoadMore)
        XCTAssertEqual(client.callCount(for: "codex"), 2)
        XCTAssertEqual(client.callCount(for: "deepseek"), 2)
    }

    @MainActor
    func testRetainedTimeoutPreviewKeepsPartialNoticeWhenOtherFirstPageCancels() async {
        let project = AgentProject(id: "ws-1", name: "demo", path: "/Users/dev/demo")
        let deepSeek = makePage(runtime: "deepseek", items: [("old-deepseek", 1_700_000_002_000, nil, nil)])
        var didTimeOut = false
        let client = MergedCoordinatorTestClient(projects: [project]) { runtime, _ in
            if runtime == "codex" { return .failure(CancellationError()) }
            return didTimeOut ? .failure(URLError(.timedOut)) : .success(deepSeek)
        }
        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(), clientFactory: { client }
        )
        store.projects = [project]
        store.availableRuntimeProviders = ["codex", "deepseek"]
        let coordinator = WorkspaceMergedSessionCoordinator()
        let key = WorkspaceMergedPresentationKey(
            hostScope: appStore.activeHostScope, workspaceID: project.id, workspacePath: project.path,
            enabledRuntimes: [.codex, .deepseek]
        )
        await coordinator.refresh(project: project, key: key, sessionStore: store)
        XCTAssertEqual(coordinator.projection(for: key, sessionStore: store).visibleSessions.map(\.id), ["old-deepseek"])
        didTimeOut = true
        await coordinator.refresh(project: project, key: key, sessionStore: store, restartFromFirst: true, reason: .manual)

        let partial = coordinator.projection(for: key, sessionStore: store)
        XCTAssertEqual(partial.visibleSessions.map(\.id), ["old-deepseek"])
        XCTAssertEqual(partial.displayableCount, 1)
        XCTAssertEqual(partial.totalLoadedListableCount, 0)
        XCTAssertEqual(partial.strictCommittedCount, 0)
        XCTAssertEqual(partial.completeness, .partial)
        XCTAssertEqual(partial.partialNotice?.unavailableRuntimes, [.deepseek])
        XCTAssertEqual(client.callCount(for: "codex"), 2)
        XCTAssertEqual(client.callCount(for: "deepseek"), 2)
    }

    @MainActor
    func testLastExplicitlyDisabledRuntimeDropsTimeoutPreviewWithoutAnotherList() async {
        let project = AgentProject(id: "ws-1", name: "demo", path: "/Users/dev/demo")
        let previousPage = makePage(runtime: "deepseek", items: [("old-deepseek", 1_700_000_002_000, nil, nil)])
        var didTimeOut = false
        var isAvailable = true
        let client = MergedCoordinatorTestClient(projects: [project], runtimeAvailability: { _ in isAvailable }) { _, _ in
            didTimeOut ? .failure(URLError(.timedOut)) : .success(previousPage)
        }
        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(), clientFactory: { client }
        )
        store.projects = [project]
        store.availableRuntimeProviders = []
        let coordinator = WorkspaceMergedSessionCoordinator()
        let key = WorkspaceMergedPresentationKey(
            hostScope: appStore.activeHostScope, workspaceID: project.id, workspacePath: project.path,
            enabledRuntimes: [.deepseek]
        )
        await coordinator.refresh(project: project, key: key, sessionStore: store)
        XCTAssertEqual(coordinator.projection(for: key, sessionStore: store).visibleSessions.map(\.id), ["old-deepseek"])
        XCTAssertEqual(client.callCount(for: "deepseek"), 1)

        store.availableRuntimeProviders = ["deepseek"]
        didTimeOut = true
        await coordinator.refresh(project: project, key: key, sessionStore: store, restartFromFirst: true, reason: .manual)
        XCTAssertEqual(coordinator.projection(for: key, sessionStore: store).visibleSessions.map(\.id), ["old-deepseek"])
        XCTAssertEqual(client.callCount(for: "deepseek"), 2)

        isAvailable = false
        await coordinator.refresh(project: project, key: key, sessionStore: store, restartFromFirst: true, reason: .manual)

        XCTAssertTrue(store.availableRuntimeProviders.isEmpty)
        XCTAssertEqual(store.confirmedUnavailableRuntimeProviders, ["deepseek"])
        let disabled = coordinator.projection(for: key, sessionStore: store)
        XCTAssertTrue(disabled.visibleSessions.isEmpty)
        XCTAssertEqual(disabled.completeness, .allUnavailable)
        XCTAssertEqual(client.callCount(for: "deepseek"), 2)
    }

    @MainActor
    func testExplicitlyDisabledRowsStayHiddenWhenUnknownSiblingUsesCachedPreview() async throws {
        let project = AgentProject(id: "ws-1", name: "demo", path: "/Users/dev/demo")
        let deepSeekPage = makePage(runtime: "deepseek", items: [("disabled-old", 1_700_000_004_000, nil, nil)])
        let codexPage = makePage(runtime: "codex", items: [("fresh-codex", 1_700_000_003_000, nil, nil)])
        let cachedCodex = makeSession(id: "cached-codex", runtimeProvider: "codex", updatedAtMs: 1_700_000_002_000)
        var didTimeOut = false
        var deepSeekEnabled = true
        var codexCancels = true
        let client = MergedCoordinatorTestClient(projects: [project], runtimeAvailability: { runtime in
            if runtime == "deepseek" { return deepSeekEnabled }
            throw URLError(.timedOut)
        }) { runtime, _ in
            if runtime == "codex" {
                return codexCancels ? .failure(CancellationError()) : .success(codexPage)
            }
            return didTimeOut ? .failure(URLError(.timedOut)) : .success(deepSeekPage)
        }
        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(), clientFactory: { client }
        )
        store.projects = [project]
        store.availableRuntimeProviders = []
        let coordinator = WorkspaceMergedSessionCoordinator()
        let key = WorkspaceMergedPresentationKey(
            hostScope: appStore.activeHostScope, workspaceID: project.id, workspacePath: project.path,
            enabledRuntimes: [.codex, .deepseek]
        )
        func refresh() async -> WorkspaceMergedProjection {
            await coordinator.refresh(project: project, key: key, sessionStore: store, restartFromFirst: true, reason: .manual)
            return coordinator.projection(for: key, sessionStore: store)
        }
        await coordinator.refresh(project: project, key: key, sessionStore: store)
        XCTAssertEqual(coordinator.projection(for: key, sessionStore: store).visibleSessions.map(\.id), ["disabled-old"])
        store.availableRuntimeProviders = ["deepseek"]
        let workspace = try XCTUnwrap(store.ensureWorkspaceForKnownProjectID(project.id))
        let deepSeek = try XCTUnwrap(deepSeekPage.sessions.first)
        store.recordWorkspaceCreatedSession(deepSeek, in: workspace, runtimeProvider: "deepseek")
        store.mergeSessionPage([cachedCodex])
        store.recordWorkspaceDirectorySessionPage([cachedCodex], in: workspace, runtimeProvider: "codex", replacing: true)
        didTimeOut = true
        _ = await refresh()

        deepSeekEnabled = false
        let preview = await refresh()
        XCTAssertEqual(store.confirmedUnavailableRuntimeProviders, ["deepseek"])
        XCTAssertEqual(preview.completeness, .cachedPreview)
        XCTAssertEqual(preview.visibleSessions.map(\.id), ["cached-codex"])

        codexCancels = false
        let recovered = await refresh()
        XCTAssertEqual(recovered.visibleSessions.map(\.id), ["fresh-codex"])
        XCTAssertEqual(recovered.strictCommittedCount, 1)
        XCTAssertEqual(client.callCount(for: "deepseek"), 2)
    }

    @MainActor
    func testNewlyCreatedAndArchivedCanonicalKeyIsolationAndRunningProtection() async throws {
        let project = AgentProject(id: "ws-canonical", name: "demo", path: "/Users/dev/demo")
        let codexCreated = makeSession(
            id: "shared-id",
            projectID: project.id,
            runtimeProvider: "codex",
            updatedAtMs: 1_700_000_010_000
        )
        let claudeSameID = makeSession(
            id: "shared-id",
            projectID: project.id,
            runtimeProvider: "claude",
            updatedAtMs: 1_700_000_009_000
        )
        let codexLoaded = makeSession(
            id: "loaded-only",
            projectID: project.id,
            runtimeProvider: "codex",
            updatedAtMs: 1_700_000_008_000
        )
        let client = MergedCoordinatorTestClient(projects: [project]) { runtime, _ in
            if runtime == "codex" {
                return .success(SessionsPage(
                    sessions: [codexLoaded],
                    nextCursor: nil,
                    hasMore: false,
                    rawSortEvidenceBySessionID: ["loaded-only": .epochMs(1_700_000_008_000)]
                ))
            }
            return .success(SessionsPage(sessions: [], nextCursor: nil, hasMore: false))
        }
        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        store.projects = [project]
        store.availableRuntimeProviders = ["codex", "claude"]
        let workspace = try XCTUnwrap(store.ensureWorkspaceForKnownProjectID(project.id))
        store.sessions = [codexCreated, claudeSameID]
        store.recordWorkspaceCreatedSession(codexCreated, in: workspace, runtimeProvider: "codex")

        let coordinator = WorkspaceMergedSessionCoordinator()
        let key = WorkspaceMergedPresentationKey(
            hostScope: appStore.activeHostScope,
            workspaceID: project.id,
            workspacePath: project.path,
            enabledRuntimes: [.codex, .claude]
        )

        await coordinator.refresh(project: project, key: key, sessionStore: store)
        let createdProjection = coordinator.projection(for: key, sessionStore: store)
        XCTAssertEqual(
            createdProjection.visibleSessions.map { "\($0.runtimeProvider ?? ""):\($0.id)" },
            ["codex:shared-id", "codex:loaded-only"],
            "Newly created codex session must not promote same-ID claude session"
        )

        // Archive loaded-only while absent from store.sessions -> must still be hidden via engine rawEntries.
        store.sessions = []
        store.archivedSessionIDs = ["loaded-only"]
        XCTAssertFalse(
            coordinator.projection(for: key, sessionStore: store).visibleSessions.contains { $0.id == "loaded-only" }
        )

        // Selected protection matches isListableSession.
        store.selectedSessionID = "loaded-only"
        XCTAssertTrue(
            coordinator.projection(for: key, sessionStore: store).visibleSessions.contains { $0.id == "loaded-only" }
        )

        // Running protection matches isListableSession.
        store.selectedSessionID = nil
        var runningCodex = codexLoaded
        runningCodex.status = SessionStatus.running.rawValue
        store.sessions = [runningCodex]
        XCTAssertTrue(
            coordinator.projection(for: key, sessionStore: store).visibleSessions.contains { $0.id == "loaded-only" }
        )
    }

    // MARK: - #1602: 「全部助手」包含单助手已有会话、按展示时间排序且身份不串用

    func testAllProjectionIncludesCachedSessionsAndSortsByDisplayedTimestamp() {
        var engine = WorkspaceMergedSessionEngine(
            hostScope: hostScope,
            enabledRuntimes: [.codex, .agy]
        )
        // Agy 服务端排序证据仍是旧时间，但本机最近活动投影把它更新到 09:17；
        // 单助手列表按 Store 的展示时间置顶，合并列表也必须使用同一时间排序。
        let wireAgy = makeSession(
            id: "agy-0917",
            runtimeProvider: "agy",
            updatedAtMs: 1_700_000_010_000
        )
        var localAgy = wireAgy
        localAgy.recencyAt = Date(timeIntervalSince1970: 1_700_000_030)
        localAgy.sessionOrigin = "other"
        let cachedOnlyAgy = makeSession(
            id: "agy-cached",
            runtimeProvider: "agy",
            updatedAtMs: 1_700_000_025_000
        )
        let codex0800 = makeSession(
            id: "codex-0800",
            runtimeProvider: "codex",
            updatedAtMs: 1_700_000_020_000
        )
        let agy0800 = makeSession(
            id: "agy-0800",
            runtimeProvider: "agy",
            updatedAtMs: 1_700_000_015_000
        )
        let page1 = SessionsPage(
            sessions: [wireAgy, agy0800],
            nextCursor: "agy-next",
            hasMore: true,
            listMeta: SessionListMeta(complete: true),
            rawSortEvidenceBySessionID: [
                wireAgy.id: .epochMs(1_700_000_010_000),
                agy0800.id: .epochMs(1_700_000_015_000)
            ]
        )
        engine.ingestPage(
            runtime: .codex,
            page: SessionsPage(
                sessions: [codex0800],
                nextCursor: nil,
                hasMore: false,
                rawSortEvidenceBySessionID: [codex0800.id: .epochMs(1_700_000_020_000)]
            ),
            isRefresh: true
        )
        engine.ingestPage(runtime: .agy, page: page1, isRefresh: true)

        let canonical = Dictionary(
            uniqueKeysWithValues: [localAgy, codex0800, agy0800, cachedOnlyAgy].map {
                (CanonicalSessionKey(session: $0, hostScope: hostScope), $0)
            }
        )
        let projection = engine.projection(
            targetVisibleCount: 20,
            cachedFallbackSessions: [localAgy, cachedOnlyAgy, agy0800],
            canonicalByKey: canonical
        )
        XCTAssertEqual(
            projection.visibleSessions.map(\.id),
            ["agy-0917", "agy-cached", "codex-0800", "agy-0800"],
            "All must include Store-only Agy rows while the stream is incomplete and sort by displayed time"
        )
        XCTAssertEqual(Set(projection.visibleSessions.map { "\($0.runtimeProvider ?? ""):\($0.id)" }).count, 4)
        XCTAssertEqual(projection.visibleSessions[0].recencyAt, localAgy.recencyAt)
        XCTAssertEqual(projection.visibleSessions[0].antigravityOriginBadgeTitle, "Other")
        XCTAssertNil(projection.visibleSessions[2].antigravityOriginBadgeTitle)
    }

    func testAllProjectionDropsCacheOnlyRowsOnceStreamIsAuthoritativelyExhausted() {
        var engine = WorkspaceMergedSessionEngine(
            hostScope: hostScope,
            enabledRuntimes: [.agy]
        )
        let fresh = makeSession(id: "agy-fresh", runtimeProvider: "agy", updatedAtMs: 1_700_000_020_000)
        engine.ingestPage(
            runtime: .agy,
            page: SessionsPage(
                sessions: [fresh],
                nextCursor: nil,
                hasMore: false,
                rawSortEvidenceBySessionID: [fresh.id: .epochMs(1_700_000_020_000)]
            ),
            isRefresh: true
        )
        let staleCached = makeSession(id: "agy-stale", runtimeProvider: "agy", updatedAtMs: 1_700_000_010_000)
        let projection = engine.projection(
            targetVisibleCount: 20,
            cachedFallbackSessions: [staleCached, fresh],
            canonicalByKey: [CanonicalSessionKey(session: staleCached, hostScope: hostScope): staleCached]
        )
        XCTAssertEqual(projection.visibleSessions.map(\.id), ["agy-fresh"])

        // 仅时间戳较新但没有本地最近活动证据（例如主机已删除、仅 Store 中残留的旧会话）：
        // 权威流耗尽时不能复活。
        var serverNewer = makeSession(id: "agy-server-newer", runtimeProvider: "agy", updatedAtMs: 1_700_000_010_000)
        serverNewer.recencyAt = Date(timeIntervalSince1970: 1_700_000_030)
        let revived = engine.projection(
            targetVisibleCount: 20,
            cachedFallbackSessions: [serverNewer],
            canonicalByKey: [CanonicalSessionKey(session: serverNewer, hostScope: hostScope): serverNewer]
        )
        XCTAssertEqual(revived.visibleSessions.map(\.id), ["agy-fresh"])

        // 权威耗尽但会话仍有未确认的本机最近活动投影：仍应保留在「全部」里。
        var locallyNewer = makeSession(id: "agy-locally-newer", runtimeProvider: "agy", updatedAtMs: 1_700_000_010_000)
        locallyNewer.recencyAt = Date(timeIntervalSince1970: 1_700_000_030)
        let locallyNewerKey = CanonicalSessionKey(session: locallyNewer, hostScope: hostScope)
        let retained = engine.projection(
            targetVisibleCount: 20,
            cachedFallbackSessions: [locallyNewer],
            canonicalByKey: [locallyNewerKey: locallyNewer],
            localActivityKeys: [locallyNewerKey]
        )
        XCTAssertEqual(retained.visibleSessions.map(\.id), ["agy-locally-newer", "agy-fresh"])
    }

    func testAllProjectionKeepsCachedRowsDuringContinuationLoadingButNotFirstPageLoading() {
        var engine = WorkspaceMergedSessionEngine(
            hostScope: hostScope,
            enabledRuntimes: [.codex, .agy]
        )
        let codex = makeSession(id: "codex", runtimeProvider: "codex", updatedAtMs: 1_700_000_010_000)
        engine.ingestPage(
            runtime: .codex,
            page: SessionsPage(
                sessions: [codex],
                nextCursor: nil,
                hasMore: false,
                rawSortEvidenceBySessionID: [codex.id: .epochMs(1_700_000_010_000)]
            ),
            isRefresh: true
        )
        let agyRemote = makeSession(id: "agy-remote", runtimeProvider: "agy", updatedAtMs: 1_700_000_020_000)
        engine.ingestPage(
            runtime: .agy,
            page: SessionsPage(
                sessions: [agyRemote],
                nextCursor: "agy-next",
                hasMore: true,
                listMeta: SessionListMeta(complete: true),
                rawSortEvidenceBySessionID: [agyRemote.id: .epochMs(1_700_000_020_000)]
            ),
            isRefresh: true
        )
        let cachedOnly = makeSession(id: "agy-cached", runtimeProvider: "agy", updatedAtMs: 1_700_000_015_000)
        let canonical = Dictionary(
            uniqueKeysWithValues: [codex, agyRemote, cachedOnly].map {
                (CanonicalSessionKey(session: $0, hostScope: hostScope), $0)
            }
        )

        let ready = engine.projection(
            targetVisibleCount: 20,
            cachedFallbackSessions: [cachedOnly],
            canonicalByKey: canonical
        )
        XCTAssertEqual(ready.visibleSessions.map(\.id), ["agy-remote", "agy-cached", "codex"])

        engine.markLoading(.agy)
        let continuationLoading = engine.projection(
            targetVisibleCount: 20,
            cachedFallbackSessions: [cachedOnly],
            canonicalByKey: canonical
        )
        XCTAssertEqual(
            continuationLoading.visibleSessions.map(\.id),
            ["agy-remote", "agy-cached", "codex"],
            "继续翻页加载期间，已展示的缓存会话不应消失"
        )

        // 首屏加载（尚无已加载页）时仍不补入旧缓存，避免等待期间闪现缓存或绕过不可用诊断。
        var firstPageEngine = WorkspaceMergedSessionEngine(
            hostScope: hostScope,
            enabledRuntimes: [.codex, .agy]
        )
        firstPageEngine.ingestPage(
            runtime: .codex,
            page: SessionsPage(
                sessions: [codex],
                nextCursor: nil,
                hasMore: false,
                rawSortEvidenceBySessionID: [codex.id: .epochMs(1_700_000_010_000)]
            ),
            isRefresh: true
        )
        firstPageEngine.markLoading(.agy)
        let firstPageLoading = firstPageEngine.projection(
            targetVisibleCount: 20,
            cachedFallbackSessions: [cachedOnly],
            canonicalByKey: canonical
        )
        XCTAssertEqual(firstPageLoading.visibleSessions.map(\.id), ["codex"])
    }

    func testAllProjectionKeepsSameIDAcrossRuntimesDistinctAndDeduplicatesCache() {
        var engine = WorkspaceMergedSessionEngine(
            hostScope: hostScope,
            enabledRuntimes: [.codex, .agy]
        )
        let codexSameID = makeSession(id: "shared-id", runtimeProvider: "codex", updatedAtMs: 1_700_000_010_000)
        var agySameID = makeSession(id: "shared-id", runtimeProvider: "agy", updatedAtMs: 1_700_000_020_000)
        agySameID.sessionOrigin = "cli"
        engine.ingestPage(
            runtime: .codex,
            page: SessionsPage(
                sessions: [codexSameID],
                nextCursor: "c2",
                hasMore: true,
                rawSortEvidenceBySessionID: [codexSameID.id: .epochMs(1_700_000_010_000)]
            ),
            isRefresh: true
        )
        engine.ingestPage(
            runtime: .agy,
            page: SessionsPage(
                sessions: [agySameID],
                nextCursor: "a2",
                hasMore: true,
                listMeta: SessionListMeta(complete: true),
                rawSortEvidenceBySessionID: [agySameID.id: .epochMs(1_700_000_020_000)]
            ),
            isRefresh: true
        )
        let projection = engine.projection(
            targetVisibleCount: 20,
            cachedFallbackSessions: [agySameID, agySameID, codexSameID],
            canonicalByKey: [
                CanonicalSessionKey(session: codexSameID, hostScope: hostScope): codexSameID,
                CanonicalSessionKey(session: agySameID, hostScope: hostScope): agySameID
            ]
        )
        XCTAssertEqual(projection.visibleSessions.count, 2, "Same ID across runtimes stays distinct, cache duplicates dedupe")
        XCTAssertEqual(projection.visibleSessions.map(\.runtimeProvider), ["agy", "codex"])
        XCTAssertEqual(projection.visibleSessions.map(\.id), ["shared-id", "shared-id"])
        XCTAssertEqual(projection.visibleSessions[0].antigravityOriginBadgeTitle, "CLI")
        XCTAssertNil(projection.visibleSessions[1].antigravityOriginBadgeTitle)
    }

    @MainActor
    func testCoordinatorKeepsAgyInBothListsAndOnlyLabelsTheMixedList() async throws {
        let project = AgentProject(id: "ws-1602-joined", name: "demo", path: "/Users/dev/demo")
        let cachedAgy = makeSession(
            id: "agy-cached",
            projectID: project.id,
            runtimeProvider: "agy",
            updatedAtMs: 1_700_000_010_000
        )
        var locallyActiveAgy = cachedAgy
        locallyActiveAgy.recencyAt = Date(timeIntervalSince1970: 1_700_000_030)
        locallyActiveAgy.sessionOrigin = "other"
        let serverAgy = makeSession(
            id: "agy-server",
            projectID: project.id,
            runtimeProvider: "agy",
            updatedAtMs: 1_700_000_010_000
        )
        let codex = makeSession(
            id: "codex-0800",
            projectID: project.id,
            runtimeProvider: "codex",
            updatedAtMs: 1_700_000_015_000
        )
        let client = MergedCoordinatorTestClient(projects: [project]) { runtime, cursor in
            if runtime == "codex" {
                return .success(SessionsPage(
                    sessions: [codex],
                    nextCursor: nil,
                    hasMore: false,
                    rawSortEvidenceBySessionID: [codex.id: .epochMs(1_700_000_015_000)]
                ))
            }
            if cursor == nil {
                return .success(SessionsPage(
                    sessions: [serverAgy],
                    nextCursor: "agy-next",
                    hasMore: true,
                    listMeta: SessionListMeta(complete: true),
                    rawSortEvidenceBySessionID: [serverAgy.id: .epochMs(1_700_000_010_000)]
                ))
            }
            return .success(SessionsPage(
                sessions: [],
                nextCursor: nil,
                hasMore: false,
                listMeta: SessionListMeta(complete: true)
            ))
        }
        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        store.projects = [project]
        store.availableRuntimeProviders = ["codex", "agy"]
        let workspace = try XCTUnwrap(store.ensureWorkspaceForKnownProjectID(project.id))
        store.sessions = [locallyActiveAgy]
        store.setSessionRecentActivityProjection(sessionID: locallyActiveAgy.id, clientMessageID: nil)
        store.recordWorkspaceDirectorySessionPage([locallyActiveAgy], in: workspace, runtimeProvider: "agy", replacing: true)
        let coordinator = WorkspaceMergedSessionCoordinator()
        let key = WorkspaceMergedPresentationKey(
            hostScope: appStore.activeHostScope,
            workspaceID: project.id,
            workspacePath: project.path,
            enabledRuntimes: [.codex, .agy]
        )

        await coordinator.refresh(project: project, key: key, sessionStore: store)
        let all = coordinator.projection(for: key, sessionStore: store)
        XCTAssertEqual(
            all.visibleSessions.map(\.id),
            ["agy-cached", "codex-0800", "agy-server"],
            "All assistants must include the locally active Agy session ahead of older rows"
        )
        XCTAssertEqual(Set(all.visibleSessions.map(\.id)).count, 3, "Cached and stream rows must not duplicate")
        let singleAgy = store.cachedSingleRuntimeProjection(
            workspaceID: project.id,
            runtimeProvider: "agy",
            pageState: nil,
            visibleLimit: 20
        )
        XCTAssertTrue(singleAgy.visibleSessions.contains { $0.id == "agy-cached" })
        let allBadge = SessionIndexRow.badgeTitle(
            for: try XCTUnwrap(all.visibleSessions.first { $0.id == "agy-cached" }),
            leadingSlot: .geometricGlyph,
            showsRuntimeBadge: true
        )
        let singleBadge = SessionIndexRow.badgeTitle(
            for: try XCTUnwrap(singleAgy.visibleSessions.first { $0.id == "agy-cached" }),
            leadingSlot: .geometricGlyph,
            showsRuntimeBadge: false
        )
        XCTAssertEqual(allBadge, "Agy")
        XCTAssertNil(singleBadge)
        XCTAssertEqual(singleAgy.visibleSessions.first { $0.id == "agy-cached" }?.sessionOrigin, "other")
    }

    @MainActor
    func testSamePageRetryAndWorstIntegrityPreservedInPresentationFill() async throws {
        let project = AgentProject(id: "ws-fill", name: "demo", path: "/Users/dev/demo")
        let agy1 = makeSession(id: "a1", projectID: project.id, runtimeProvider: "agy", updatedAtMs: 1_700_000_010_000)
        let agy2 = makeSession(id: "a2", projectID: project.id, runtimeProvider: "agy", updatedAtMs: 1_700_000_009_000)
        let client = MergedCoordinatorTestClient(projects: [project]) { _, cursor in
            if cursor == nil {
                return .success(SessionsPage(
                    sessions: [agy1],
                    nextCursor: "c2",
                    hasMore: true,
                    listMeta: nil
                ))
            }
            return .success(SessionsPage(
                sessions: [agy2],
                nextCursor: "c2",
                hasMore: true,
                listMeta: SessionListMeta(
                    complete: true,
                    rawPageDisposition: "same_page_retry",
                    retryReason: "git_ownership_pending"
                )
            ))
        }
        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        store.projects = [project]
        let workspace = try XCTUnwrap(store.ensureWorkspaceForKnownProjectID(project.id))

        let filled = try await store.sessionListPageFillingPresentationWindow(
            client: client,
            workspace: workspace,
            runtimeProvider: "agy",
            cursor: nil,
            limit: 10,
            consistency: .authoritative,
            source: .workspaceForeground,
            expectedHostScope: appStore.activeHostScope
        )
        XCTAssertEqual(filled.sessions.map(\.id), ["a1", "a2"])
        XCTAssertEqual(filled.nextCursor, "c2")
        XCTAssertTrue(filled.hasMore)
        XCTAssertEqual(
            SessionListMeta.resolvedDisposition(from: filled.listMeta, isControlledGlobal: false),
            .samePageRetry(reason: "git_ownership_pending")
        )
        XCTAssertEqual(
            SessionListMeta.resolvedIntegrity(from: filled.listMeta, runtimeProvider: "agy", isControlledGlobal: false),
            .unverifiedHealth,
            "Earlier sub-page missing listMeta on agy must not be upgraded to trusted by later sub-page"
        )
    }

    @MainActor
    func testLiveProjectionHidesSessionNewlyMarkedAsSubagentInStore() async throws {
        let project = AgentProject(id: "ws-child-live", name: "demo", path: "/Users/dev/demo")
        let rootSession = makeSession(
            id: "s-becomes-child",
            projectID: project.id,
            runtimeProvider: "codex",
            updatedAtMs: 1_700_000_010_000
        )
        let siblingRoot = makeSession(
            id: "s-stays-root",
            projectID: project.id,
            runtimeProvider: "codex",
            updatedAtMs: 1_700_000_009_000
        )
        let client = MergedCoordinatorTestClient(projects: [project]) { _, _ in
            .success(SessionsPage(
                sessions: [rootSession, siblingRoot],
                nextCursor: nil,
                hasMore: false,
                rawSortEvidenceBySessionID: [
                    "s-becomes-child": .epochMs(1_700_000_010_000),
                    "s-stays-root": .epochMs(1_700_000_009_000)
                ]
            ))
        }
        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        store.projects = [project]
        store.availableRuntimeProviders = ["codex"]

        let coordinator = WorkspaceMergedSessionCoordinator()
        let key = WorkspaceMergedPresentationKey(
            hostScope: appStore.activeHostScope,
            workspaceID: project.id,
            workspacePath: project.path,
            enabledRuntimes: [.codex]
        )

        await coordinator.refresh(project: project, key: key, sessionStore: store)
        XCTAssertEqual(
            coordinator.projection(for: key, sessionStore: store).visibleSessions.map(\.id),
            ["s-becomes-child", "s-stays-root"]
        )

        // Store later learns s-becomes-child is a subagent; even though directoryScopedSessionsUnsorted
        // filters it out via isListableSession, live projection must hide it immediately.
        let markedChild = makeSession(
            id: "s-becomes-child",
            projectID: project.id,
            runtimeProvider: "codex",
            updatedAtMs: 1_700_000_010_000,
            parentThreadID: "s-stays-root",
            isSubagent: true
        )
        store.sessions = [markedChild, siblingRoot]

        XCTAssertEqual(
            coordinator.projection(for: key, sessionStore: store).visibleSessions.map(\.id),
            ["s-stays-root"]
        )
    }

    @MainActor
    func testCodexMergedFirstPageHonorsSinglePageBudgetLimit() async throws {
        let project = AgentProject(id: "ws-codex-budget", name: "demo", path: "/Users/dev/demo")
        var pageIndex = 0
        let client = MergedCoordinatorTestClient(projects: [project]) { _, cursor in
            pageIndex += 1
            let child = self.makeSession(
                id: "child-\(pageIndex)",
                projectID: project.id,
                runtimeProvider: "codex",
                updatedAtMs: 1_700_000_010_000 - Int64(pageIndex * 100),
                parentThreadID: "root-parent",
                isSubagent: true
            )
            return .success(SessionsPage(
                sessions: [child],
                nextCursor: "cursor-\(pageIndex)",
                hasMore: true,
                rawSortEvidenceBySessionID: [child.id: .epochMs(1_700_000_010_000 - Int64(pageIndex * 100))]
            ))
        }
        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        store.projects = [project]
        store.availableRuntimeProviders = ["codex"]

        // Single-page call for Codex with fillsPresentationWindow: false must make exactly 1 server RPC
        // even when page 1 contains only subagents and hasMore == true.
        let singlePage = try await store.workspaceRuntimeSessionsPage(
            projectID: project.id,
            runtimeProvider: "codex",
            cursor: nil,
            limit: 20,
            fillsPresentationWindow: false,
            preservesWireOrder: true
        )
        XCTAssertEqual(client.callCount(for: "codex"), 1)
        XCTAssertEqual(singlePage.nextCursor, "cursor-1")
        XCTAssertTrue(singlePage.hasMore)

        // Full coordinator refresh must stay bounded by SessionListRPCBudgetLedger maxPerRuntimeRPCs (12),
        // never multiplying 12 waves x 12 internal fill pages.
        let coordinator = WorkspaceMergedSessionCoordinator()
        let key = WorkspaceMergedPresentationKey(
            hostScope: appStore.activeHostScope,
            workspaceID: project.id,
            workspacePath: project.path,
            enabledRuntimes: [.codex]
        )
        await coordinator.refresh(project: project, key: key, sessionStore: store, restartFromFirst: true)
        XCTAssertEqual(client.callCount(for: "codex"), 13, "1 standalone single-page call + at most 12 budgeted coordinator RPCs")
    }

    @MainActor
    func testMergedCoordinatorPerPageObservationIsolatesNonTargetPagesAndHandlesResetAndAvailability() async {
        final class CounterBox: @unchecked Sendable {
            var counts: [String: Int] = [:]
            var armed: Set<String> = []
        }

        let projectA = AgentProject(id: "ws-obs-a", name: "ObsA", path: "/Users/dev/obs-a")
        let projectB = AgentProject(id: "ws-obs-b", name: "ObsB", path: "/Users/dev/obs-b")
        let dateA = Date(timeIntervalSince1970: 1_700_000_100)
        let dateAClaude = Date(timeIntervalSince1970: 1_700_000_200)
        let sessionACodex = AgentSession(
            id: "obs-a-codex",
            projectID: projectA.id,
            project: projectA.name,
            dir: projectA.path,
            title: "Codex A",
            status: SessionStatus.completed.rawValue,
            source: "codex",
            runtimeProvider: "codex",
            resumeID: "obs-a-codex",
            createdAt: dateA,
            updatedAt: dateA
        )
        let sessionAClaude = AgentSession(
            id: "obs-a-claude",
            projectID: projectA.id,
            project: projectA.name,
            dir: projectA.path,
            title: "Claude A",
            status: SessionStatus.completed.rawValue,
            source: "claude",
            runtimeProvider: "claude",
            resumeID: "obs-a-claude",
            createdAt: dateAClaude,
            updatedAt: dateAClaude
        )
        let client = MergedCoordinatorTestClient(projects: [projectA, projectB]) { runtime, _ in
            if runtime == "claude" {
                return .success(SessionsPage(
                    sessions: [sessionAClaude],
                    nextCursor: nil,
                    hasMore: false,
                    rawSortEvidenceBySessionID: [sessionAClaude.id: .epochMs(1_700_000_200_000)]
                ))
            }
            return .success(SessionsPage(
                sessions: [sessionACodex],
                nextCursor: nil,
                hasMore: false,
                rawSortEvidenceBySessionID: [sessionACodex.id: .epochMs(1_700_000_100_000)]
            ))
        }
        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        store.projects = [projectA, projectB]
        store.availableRuntimeProviders = ["codex"]

        let coordinator = WorkspaceMergedSessionCoordinator()
        let keyA = WorkspaceMergedPresentationKey(
            hostScope: appStore.activeHostScope,
            workspaceID: projectA.id,
            workspacePath: projectA.path,
            enabledRuntimes: [.codex, .claude]
        )
        let keyB = WorkspaceMergedPresentationKey(
            hostScope: appStore.activeHostScope,
            workspaceID: projectB.id,
            workspacePath: projectB.path,
            enabledRuntimes: [.codex, .claude]
        )

        let slotA = coordinator.observationSlot(for: keyA)
        let slotB = coordinator.observationSlot(for: keyB)
        let counters = CounterBox()

        func arm(_ label: String, slot: WorkspaceMergedPageObservationSlot) {
            guard counters.armed.insert(label).inserted else { return }
            withObservationTracking {
                _ = slot.revision
            } onChange: {
                counters.armed.remove(label)
                counters.counts[label, default: 0] += 1
            }
        }

        // 1. 刷新 keyA：仅 slotA 收到通知，非目标页 slotB 零失效。
        arm("A", slot: slotA)
        arm("B", slot: slotB)
        await coordinator.refresh(project: projectA, key: keyA, sessionStore: store)
        XCTAssertGreaterThan(counters.counts["A", default: 0], 0, "目标页 keyA 刷新应触发本页观察槽失效")
        XCTAssertEqual(counters.counts["B", default: 0], 0, "刷新 keyA 不得触发非目标页 keyB 失效")
        XCTAssertEqual(
            coordinator.projection(for: keyA, sessionStore: store).visibleSessions.map(\.id),
            ["obs-a-codex"]
        )

        // 2. 运行时可用性扩展（claude 变为可用）对账 keyA：仅 slotA 失效，slotB 零失效。
        counters.counts.removeAll()
        arm("A", slot: slotA)
        arm("B", slot: slotB)
        store.availableRuntimeProviders = ["codex", "claude"]
        await coordinator.reconcileAvailableRuntimeProviders(
            project: projectA,
            key: keyA,
            sessionStore: store
        )
        XCTAssertGreaterThan(counters.counts["A", default: 0], 0, "运行时可用性对账应刷新 keyA 观察槽")
        XCTAssertEqual(counters.counts["B", default: 0], 0, "keyA 对账不得波及 keyB 观察槽")
        XCTAssertEqual(
            coordinator.projection(for: keyA, sessionStore: store).visibleSessions.map(\.id),
            ["obs-a-claude", "obs-a-codex"]
        )

        // 3. 移除 projectA：通知并回收 slotA，不影响 slotB。
        counters.counts.removeAll()
        arm("A", slot: slotA)
        arm("B", slot: slotB)
        coordinator.removeWorkspace(workspaceID: projectA.id)
        XCTAssertEqual(counters.counts["A"], 1)
        XCTAssertEqual(counters.counts["B", default: 0], 0)
        XCTAssertFalse(coordinator.observationSlot(for: keyA) === slotA, "移除工作区后旧观察槽应被回收")

        // 4. resetAll()（如 Host 切换）：通知残留 slotB 并清空全部槽位。
        counters.counts.removeAll()
        arm("B", slot: slotB)
        coordinator.resetAll()
        XCTAssertEqual(counters.counts["B"], 1, "resetAll 必须通知残留页面观察槽")
        XCTAssertFalse(coordinator.observationSlot(for: keyB) === slotB, "resetAll 后应返回全新观察槽")
        XCTAssertFalse(coordinator.hasLoadedFirstPage(for: keyA))
    }

    @MainActor
    func testMergedCoordinatorProjectionCacheHitsAndInvalidatesAcrossAllInputs() async throws {
        let project = AgentProject(id: "ws-1", name: "demo", path: "/Users/dev/demo")
        let workspace = AgentWorkspace(project: project)
        let page1Items: [(id: String, epochMs: Int64, parentThreadID: String?, isSubagent: Bool?)] =
            (1...SessionStore.initialSessionPageLimit).map { idx in
                ("p1-\(idx)", Int64(10_000 - idx), nil, nil)
            }
        let page2Items: [(id: String, epochMs: Int64, parentThreadID: String?, isSubagent: Bool?)] = [
            ("p2-1", 5_000, nil, nil),
        ]
        let page1 = makePage(
            runtime: "codex",
            items: page1Items,
            nextCursor: "cursor-page-2",
            hasMore: true,
            listMeta: SessionListMeta(complete: true)
        )
        let page2 = makePage(
            runtime: "codex",
            items: page2Items,
            nextCursor: nil,
            hasMore: false,
            listMeta: SessionListMeta(complete: true)
        )
        let client = MergedCoordinatorTestClient(projects: [project]) { _, cursor in
            if cursor == nil {
                return .success(page1)
            }
            return .success(page2)
        }
        let appStore = makeIsolatedAppStore()
        let readSuite = "MergedProjectionCacheReadState.\(UUID().uuidString)"
        let readDefaults = try XCTUnwrap(UserDefaults(suiteName: readSuite))
        readDefaults.removePersistentDomain(forName: readSuite)
        addTeardownBlock { readDefaults.removePersistentDomain(forName: readSuite) }
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            sessionHistoryReadStateStore: SessionHistoryReadStateStore(defaults: readDefaults),
            clientFactory: { client }
        )
        store.projects = [project]
        store.recentWorkspaces = [workspace]
        store.availableRuntimeProviders = ["codex"]

        let coordinator = WorkspaceMergedSessionCoordinator()
        let key = WorkspaceMergedPresentationKey(
            hostScope: appStore.activeHostScope,
            workspaceID: project.id,
            workspacePath: project.path,
            enabledRuntimes: [.codex]
        )

        // 1. 刷新前重复投影命中缓存
        let empty1 = coordinator.projection(for: key, sessionStore: store)
        let empty2 = coordinator.projection(for: key, sessionStore: store)
        XCTAssertEqual(empty1, empty2)
        XCTAssertEqual(coordinator.projectionCacheMissCount, 1)
        XCTAssertEqual(coordinator.projectionCacheHitCount, 1)

        // 2. 刷新首屏后缓存失效，再次读取命中缓存
        await coordinator.refresh(project: project, key: key, sessionStore: store, restartFromFirst: true)
        let afterRefresh1 = coordinator.projection(for: key, sessionStore: store)
        let afterRefresh2 = coordinator.projection(for: key, sessionStore: store)
        XCTAssertEqual(afterRefresh1, afterRefresh2)
        XCTAssertEqual(afterRefresh1.visibleSessions.count, SessionStore.initialSessionPageLimit)
        XCTAssertTrue(afterRefresh1.canLoadMore)
        XCTAssertEqual(coordinator.projectionCacheMissCount, 2)
        XCTAssertEqual(coordinator.projectionCacheHitCount, 2)

        // 3. loadMore 推进分页游标与 visibleLimit 后缓存失效并呈现第 2 页
        await coordinator.loadMore(project: project, key: key, sessionStore: store)
        let afterLoadMore1 = coordinator.projection(for: key, sessionStore: store)
        let afterLoadMore2 = coordinator.projection(for: key, sessionStore: store)
        XCTAssertEqual(afterLoadMore1, afterLoadMore2)
        XCTAssertTrue(afterLoadMore1.visibleSessions.contains { $0.id == "p2-1" })
        XCTAssertEqual(coordinator.projectionCacheMissCount, 3)
        XCTAssertEqual(coordinator.projectionCacheHitCount, 3)

        // 4. Store 后续学到子会话归属时必须失效缓存并过滤子会话
        if let idx = store.sessions.firstIndex(where: { $0.id == "p2-1" }) {
            store.sessions[idx].parentThreadID = "p1-1"
            store.sessions[idx].isSubagent = true
        }
        let afterSubagent = coordinator.projection(for: key, sessionStore: store)
        XCTAssertFalse(afterSubagent.visibleSessions.contains { $0.id == "p2-1" })
        XCTAssertEqual(coordinator.projectionCacheMissCount, 4)

        // 5. 归档会话必须失效缓存并隐藏
        store.archivedSessionIDs.insert("p1-1")
        let afterArchive = coordinator.projection(for: key, sessionStore: store)
        XCTAssertFalse(afterArchive.visibleSessions.contains { $0.id == "p1-1" })
        XCTAssertEqual(coordinator.projectionCacheMissCount, 5)

        // 6. 未读集合变化必须失效缓存
        store.markHistorySessionUnread("p1-2")
        XCTAssertTrue(store.unreadHistorySessionIDs.contains("p1-2"))
        _ = coordinator.projection(for: key, sessionStore: store)
        XCTAssertEqual(coordinator.projectionCacheMissCount, 6)

        // 7. 本设备新建会话登记必须失效缓存并立即可见
        let created = makeSession(id: "local-new", projectID: project.id, runtimeProvider: "codex", updatedAtMs: 20_000)
        store.sessions.insert(created, at: 0)
        store.recordWorkspaceCreatedSession(created, in: workspace, runtimeProvider: "codex")
        let afterCreated = coordinator.projection(for: key, sessionStore: store)
        XCTAssertEqual(afterCreated.visibleSessions.first?.id, "local-new")
        XCTAssertEqual(coordinator.projectionCacheMissCount, 7)

        // 8. hostScope 变化必须失效缓存
        let previousHostScope = appStore.activeHostScope
        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://100.64.0.21:8787",
            token: "token-merged-b",
            profileTarget: .newProfile(id: "merged-host-b", displayName: "Merged Host B"),
            installationID: "merged-installation-b"
        ))
        XCTAssertNotEqual(appStore.activeHostScope, previousHostScope)
        _ = coordinator.projection(for: key, sessionStore: store)
        XCTAssertEqual(coordinator.projectionCacheMissCount, 8)
    }

    @MainActor
    func testCancelActiveRefreshBlocksLateMergedResponseFromFlashingIntoPreviousWorkspace() async {
        let projectA = AgentProject(id: "ws-a", name: "Alpha", path: "/Users/dev/alpha")
        let projectB = AgentProject(id: "ws-b", name: "Beta", path: "/Users/dev/beta")
        let lateDate = Date(timeIntervalSince1970: 1_700_000_500)
        let freshDate = Date(timeIntervalSince1970: 1_700_000_600)
        let lateSessionA = AgentSession(
            id: "late-a",
            projectID: projectA.id,
            project: projectA.name,
            dir: projectA.path,
            title: "codex-late-a",
            status: SessionStatus.completed.rawValue,
            source: "codex",
            runtimeProvider: "codex",
            resumeID: "late-a",
            createdAt: lateDate,
            updatedAt: lateDate
        )
        let freshSessionB = AgentSession(
            id: "fresh-b",
            projectID: projectB.id,
            project: projectB.name,
            dir: projectB.path,
            title: "codex-fresh-b",
            status: SessionStatus.completed.rawValue,
            source: "codex",
            runtimeProvider: "codex",
            resumeID: "fresh-b",
            createdAt: freshDate,
            updatedAt: freshDate
        )

        let startedA = expectation(description: "ws-a merged request entered transport")
        let gate = AsyncReleaseGate()
        let client = AsyncMergedCoordinatorTestClient(
            projects: [projectA, projectB]
        ) { workspace, _, _ in
            if workspace.id == projectA.id {
                startedA.fulfill()
                await gate.wait()
                return .success(SessionsPage(
                    sessions: [lateSessionA],
                    nextCursor: nil,
                    hasMore: false,
                    rawSortEvidenceBySessionID: [lateSessionA.id: .epochMs(1_700_000_500_000)]
                ))
            }
            return .success(SessionsPage(
                sessions: [freshSessionB],
                nextCursor: nil,
                hasMore: false,
                rawSortEvidenceBySessionID: [freshSessionB.id: .epochMs(1_700_000_600_000)]
            ))
        }
        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        store.projects = [projectA, projectB]
        store.availableRuntimeProviders = ["codex"]

        let coordinator = WorkspaceMergedSessionCoordinator()
        let keyA = WorkspaceMergedPresentationKey(
            hostScope: appStore.activeHostScope,
            workspaceID: projectA.id,
            workspacePath: projectA.path,
            enabledRuntimes: [.codex]
        )
        let keyB = WorkspaceMergedPresentationKey(
            hostScope: appStore.activeHostScope,
            workspaceID: projectB.id,
            workspacePath: projectB.path,
            enabledRuntimes: [.codex]
        )
        let slotA = coordinator.observationSlot(for: keyA)
        let slotB = coordinator.observationSlot(for: keyB)

        store.archivedSessionIDs = [lateSessionA.id]
        let refreshATask = Task { @MainActor in
            await coordinator.refresh(project: projectA, key: keyA, sessionStore: store, reason: .swipe)
        }
        await fulfillment(of: [startedA], timeout: 2.0)
        XCTAssertEqual(coordinator.loadState(for: keyA), .loading)
        let revisionBeforeCancelA = slotA.revision
        let revisionBeforeCancelB = slotB.revision

        // 切页到 ws-b：撤销 ws-a 在途刷新提交权，旧手动任务仍可收到迟到响应。
        coordinator.cancelActiveRefresh(forWorkspaceID: projectA.id)
        XCTAssertNotEqual(coordinator.loadState(for: keyA), .loading)
        XCTAssertGreaterThan(slotA.revision, revisionBeforeCancelA, "撤销 ws-a 刷新应推进本页观察槽修订")
        XCTAssertEqual(slotB.revision, revisionBeforeCancelB, "撤销 ws-a 刷新不得波及非目标页 ws-b 观察槽")

        // 放行 ws-a 迟到响应：不得写回 ws-a 槽位造成闪现。
        await gate.release()
        await refreshATask.value
        XCTAssertTrue(store.archivedSessionIDs.contains(lateSessionA.id), "Orphaned Codex transport must not reconcile archives")
        XCTAssertNil(store.sessionsByID[lateSessionA.id])
        XCTAssertFalse(coordinator.hasLoadedFirstPage(for: keyA), "被切页取消的上一页迟到结果不得落盘")
        XCTAssertTrue(
            coordinator.projection(for: keyA, sessionStore: store).visibleSessions.isEmpty,
            "上一页迟到会话不得闪现"
        )

        // 目标页 ws-b 正常刷新不受影响。
        await coordinator.refresh(project: projectB, key: keyB, sessionStore: store, reason: .swipe)
        XCTAssertTrue(coordinator.hasLoadedFirstPage(for: keyB))
        XCTAssertEqual(
            coordinator.projection(for: keyB, sessionStore: store).visibleSessions.map(\.id),
            ["fresh-b"]
        )
    }

    @MainActor
    func testScopedFirstPageTraversalContinuesForCurrentSharedConsumer() {
        var ownerIsCurrent = true
        var sharedConsumerIsCurrent = true
        let traversal = SessionListFirstPageTraversalControl { ownerIsCurrent }
        traversal.addConsumer { sharedConsumerIsCurrent }
        XCTAssertTrue(traversal.shouldContinue)
        ownerIsCurrent = false
        XCTAssertTrue(traversal.shouldContinue)
        sharedConsumerIsCurrent = false
        XCTAssertFalse(traversal.shouldContinue)

        traversal.addConsumer(nil)
        XCTAssertTrue(traversal.shouldContinue)
        traversal.stopAfterCurrentPage()
        XCTAssertFalse(traversal.shouldContinue)
    }

    @MainActor
    func testReselectingWorkspaceResumesThirdRuntimeAfterEmptyFirstWave() async {
        let projectA = AgentProject(id: "ws-a", name: "Alpha", path: "/workspace/alpha")
        let projectB = AgentProject(id: "ws-b", name: "Beta", path: "/workspace/beta")
        let heldAgyRequest = expectation(description: "Alpha's third runtime entered transport")
        let duplicateAgyRequest = expectation(description: "No duplicate AGY RPC before the previous transport settles")
        duplicateAgyRequest.isInverted = true
        let gate = AsyncReleaseGate()
        let requests = MergedRuntimeRequests()
        let stalePage = mergedResumePage(project: projectA, sessionID: "stale-agy")
        let resumedPage = mergedResumePage(project: projectA, sessionID: "resumed-agy")
        let emptyPage = SessionsPage(sessions: [], nextCursor: nil, hasMore: false)
        let client = AsyncMergedCoordinatorTestClient(projects: [projectA, projectB]) { workspace, runtime, _ in
            let attempt = await requests.record(workspaceID: workspace.id, runtime: runtime)
            guard workspace.id == projectA.id, runtime == "agy" else { return .success(emptyPage) }
            if attempt == 1 {
                heldAgyRequest.fulfill()
                do {
                    try await gate.waitForGatewayReply()
                    return .success(stalePage)
                } catch {
                    return .failure(error)
                }
            }
            if await gate.isReleased == false {
                duplicateAgyRequest.fulfill()
                return .failure(AgentAPIError.invalidResponse)
            }
            return .success(resumedPage)
        }
        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        store.projects = [projectA, projectB]
        store.availableRuntimeProviders = ["codex", "claude", "agy"]
        let coordinator = WorkspaceMergedSessionCoordinator()
        let keyA = mergedResumeKey(project: projectA, hostScope: appStore.activeHostScope)
        let keyB = mergedResumeKey(project: projectB, hostScope: appStore.activeHostScope)

        let inFlightA = Task { @MainActor in
            await coordinator.refresh(project: projectA, key: keyA, sessionStore: store, resumingMissingFirstPages: true)
        }
        await fulfillment(of: [heldAgyRequest], timeout: 2.0)
        XCTAssertTrue(coordinator.hasLoadedFirstPage(for: keyA))
        XCTAssertFalse(coordinator.needsInitialPages(for: keyA), "The selected task still owns the third runtime")
        XCTAssertTrue(coordinator.projection(for: keyA, sessionStore: store).visibleSessions.isEmpty)
        let requestsBeforeLeaving = await requests.runtimes(for: projectA.id)
        XCTAssertEqual(Set(requestsBeforeLeaving.prefix(2)), ["codex", "claude"])
        XCTAssertEqual(requestsBeforeLeaving.last, "agy")

        coordinator.cancelActiveRefresh(forWorkspaceID: projectA.id)
        inFlightA.cancel()
        await coordinator.refresh(project: projectB, key: keyB, sessionStore: store, resumingMissingFirstPages: true)
        coordinator.cancelActiveRefresh(forWorkspaceID: projectB.id)
        XCTAssertTrue(coordinator.needsInitialPages(for: keyA))
        let resumedA = Task { @MainActor in
            await coordinator.refresh(project: projectA, key: keyA, sessionStore: store, resumingMissingFirstPages: true)
        }
        await fulfillment(of: [duplicateAgyRequest], timeout: 0.15)
        XCTAssertEqual(coordinator.loadState(for: keyA), .loading)

        // 页面已取消，网关仍占用同一请求指纹。实际响应回来后才准许再次请求，且旧结果不能写入 Store。
        await gate.release()
        await inFlightA.value
        await resumedA.value
        let localWaitWasCancelled = await gate.localWaitWasCancelled
        XCTAssertFalse(localWaitWasCancelled, "Cancelling the page must not cancel its admitted transport waiter")
        XCTAssertFalse(coordinator.needsInitialPages(for: keyA))
        XCTAssertNil(store.sessionsByID["stale-agy"])
        XCTAssertEqual(coordinator.projection(for: keyA, sessionStore: store).visibleSessions.map(\.id), ["resumed-agy"])
        let finalRequests = await requests.runtimes(for: projectA.id)
        XCTAssertEqual(finalRequests, requestsBeforeLeaving + ["agy"], "Returning must preserve both completed streams")
    }

    @MainActor
    func testIncompleteMergedPageWaitsForTailcatForegroundReadiness() async throws {
        let project = AgentProject(id: "ws-foreground", name: "Foreground", path: "/workspace/foreground")
        let heldThirdRuntime = expectation(description: "Third runtime in flight before backgrounding")
        let gate = AsyncReleaseGate()
        let requests = MergedRuntimeRequests()
        let codexPage = mergedResumePage(project: project, sessionID: "kept-codex", runtimeProvider: "codex")
        let stalePage = mergedResumePage(project: project, sessionID: "stale-agy")
        let resumedPage = mergedResumePage(project: project, sessionID: "resumed-agy")
        let client = AsyncMergedCoordinatorTestClient(projects: [project]) { workspace, runtime, _ in
            let attempt = await requests.record(workspaceID: workspace.id, runtime: runtime)
            switch runtime {
            case "codex":
                return .success(codexPage)
            case "agy":
                if attempt == 1 {
                    heldThirdRuntime.fulfill()
                    await gate.wait()
                    return .success(stalePage)
                }
                return .success(resumedPage)
            default:
                return .success(SessionsPage(sessions: []))
            }
        }
        let appStore = makeIsolatedAppStore()
        try await commitMergedTestHost("foreground-host", appStore: appStore)
        appStore.setTailcatExperimentModeEnabled(true)
        appStore.setTailcatExperimentEndpoint("http://127.0.0.1:19876")
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        store.projects = [project]
        store.availableRuntimeProviders = ["codex", "claude", "agy"]
        store.networkReachabilityStatus = .unsatisfied
        let coordinator = WorkspaceMergedSessionCoordinator()
        let key = mergedResumeKey(project: project, hostScope: appStore.activeHostScope)
        var lifecycleChanges: [Bool] = []
        let lifecycle = store.$isAppInBackground.sink { lifecycleChanges.append($0) }
        defer { lifecycle.cancel() }
        func taskKey() -> WorkspaceMergedPresentationKey? {
            WorkspaceMergedSessionRefreshScope(key: key, sessionStore: store, hasNoConfiguredHost: false).key
        }

        XCTAssertEqual(taskKey(), key)
        let inFlight = Task { @MainActor in
            await coordinator.refresh(project: project, key: key, sessionStore: store, resumingMissingFirstPages: true)
        }
        await fulfillment(of: [heldThirdRuntime], timeout: 2)
        let beforeBackground = await requests.runtimes(for: project.id)
        XCTAssertEqual(Set(beforeBackground), ["codex", "claude", "agy"])
        XCTAssertEqual(coordinator.projection(for: key, sessionStore: store).visibleSessions.map(\.id), ["kept-codex"])

        store.suspendForBackground()
        appStore.suspendCredentialsForBackground()
        XCTAssertNil(taskKey())
        coordinator.cancelActiveRefresh(for: key)
        inFlight.cancel()
        appStore.setTailcatExperimentEndpoint(nil)
        try await appStore.restoreCredentialsForForeground()
        XCTAssertFalse(appStore.isCredentialMemorySuspended)
        XCTAssertTrue(store.isAppInBackground)
        XCTAssertNil(taskKey())
        XCTAssertTrue(coordinator.needsInitialPages(for: key))
        await gate.release()
        await inFlight.value
        await coordinator.refresh(project: project, key: key, sessionStore: store, resumingMissingFirstPages: true)

        await store.resumeFromForeground()
        XCTAssertEqual(lifecycleChanges, [false, true, false])
        XCTAssertNil(taskKey(), "A failed foreground probe can leave Tailcat without an endpoint")
        await coordinator.refresh(project: project, key: key, sessionStore: store, resumingMissingFirstPages: true)
        let beforeRouteRecovery = await requests.runtimes(for: project.id)
        XCTAssertEqual(beforeRouteRecovery, beforeBackground)
        XCTAssertTrue(coordinator.needsInitialPages(for: key))
        XCTAssertEqual(coordinator.projection(for: key, sessionStore: store).visibleSessions.map(\.id), ["kept-codex"])

        let unavailableRouteGeneration = appStore.connectionGeneration
        appStore.setTailcatExperimentEndpoint("http://127.0.0.1:19877")
        XCTAssertGreaterThan(appStore.connectionGeneration, unavailableRouteGeneration)
        XCTAssertEqual(taskKey(), key)
        await coordinator.refresh(project: project, key: key, sessionStore: store, resumingMissingFirstPages: true)
        let finalRequests = await requests.runtimes(for: project.id)
        XCTAssertEqual(finalRequests, beforeBackground + ["agy"])
        XCTAssertFalse(coordinator.needsInitialPages(for: key))
        XCTAssertNil(store.sessionsByID["stale-agy"])
        XCTAssertEqual(Set(coordinator.projection(for: key, sessionStore: store).visibleSessions.map(\.id)),
                       ["kept-codex", "resumed-agy"])
    }

    @MainActor
    func testMergedAvailabilityReconcileWaitsForForegroundAndExcludesRetiredHost() async throws {
        let project = AgentProject(id: "ws-reconcile", name: "Reconcile", path: "/workspace/reconcile")
        let revivedRequest = expectation(description: "Reconcile revived Claude when ready")
        let gate = AsyncReleaseGate()
        let requests = MergedRuntimeRequests()
        let oldHostPage = mergedResumePage(project: project, sessionID: "old-host-claude", runtimeProvider: "claude")
        let client = AsyncMergedCoordinatorTestClient(projects: [project]) { workspace, runtime, _ in
            let attempt = await requests.record(workspaceID: workspace.id, runtime: runtime)
            guard runtime == "claude" else { return .success(SessionsPage(sessions: [])) }
            if attempt == 1 { revivedRequest.fulfill() }
            await gate.wait()
            return .success(oldHostPage)
        }
        let appStore = makeIsolatedAppStore()
        try await commitMergedTestHost("old-host", appStore: appStore)
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        store.projects = [project]
        store.availableRuntimeProviders = ["codex"]
        store.networkReachabilityStatus = .unsatisfied
        let coordinator = WorkspaceMergedSessionCoordinator()
        let key = mergedResumeKey(project: project, hostScope: appStore.activeHostScope)
        await coordinator.refresh(project: project, key: key, sessionStore: store, resumingMissingFirstPages: true)

        store.suspendForBackground()
        store.availableRuntimeProviders.insert("claude")
        let earlyReconcile = Task { @MainActor in
            await coordinator.reconcileAvailableRuntimeProviders(project: project, key: key, sessionStore: store)
        }
        // A regression must return a failed assertion rather than hang on the simulated gateway.
        let earlyReconcileReturned = expectation(description: "Background reconcile returns without waiting for transport")
        let earlyCheck = Task { @MainActor in
            await earlyReconcile.value
            earlyReconcileReturned.fulfill()
        }
        await fulfillment(of: [earlyReconcileReturned], timeout: 1)
        let beforeForeground = await requests.runtimes(for: project.id)
        XCTAssertEqual(beforeForeground, ["codex"])
        if beforeForeground != ["codex"] {
            await gate.release()
            await earlyCheck.value
            return
        }
        await store.resumeFromForeground()
        let reconcile = Task { @MainActor in
            await coordinator.reconcileAvailableRuntimeProviders(project: project, key: key, sessionStore: store)
        }
        await fulfillment(of: [revivedRequest], timeout: 2)
        try await commitMergedTestHost("next-host", appStore: appStore)
        XCTAssertNotEqual(appStore.activeHostScope, key.hostScope)
        await gate.release()
        await reconcile.value
        XCTAssertNil(store.sessionsByID["old-host-claude"])
        store.availableRuntimeProviders.insert("agy")
        await coordinator.reconcileAvailableRuntimeProviders(project: project, key: key, sessionStore: store)
        let finalRequests = await requests.runtimes(for: project.id)
        XCTAssertEqual(finalRequests, ["codex", "claude"])
    }

    @MainActor
    func testSwitchingWorkspacesDuringManualRefreshRestoresPreviousStreamImmediately() async {
        let project = AgentProject(id: "ws-manual", name: "Manual", path: "/workspace/manual")
        let refreshReachedAgy = expectation(description: "Manual refresh reached the third runtime")
        let gate = AsyncReleaseGate()
        let requests = MergedRuntimeRequests()
        let previousPage = mergedResumePage(project: project, sessionID: "previous-agy")
        let cancelledPage = mergedResumePage(project: project, sessionID: "cancelled-agy")
        let emptyPage = SessionsPage(sessions: [], nextCursor: nil, hasMore: false)
        let client = AsyncMergedCoordinatorTestClient(projects: [project]) { workspace, runtime, _ in
            let attempt = await requests.record(workspaceID: workspace.id, runtime: runtime)
            guard runtime == "agy" else { return .success(emptyPage) }
            if attempt == 1 { return .success(previousPage) }
            if attempt == 2 {
                refreshReachedAgy.fulfill()
                await gate.wait()
            }
            return .success(cancelledPage)
        }
        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        store.projects = [project]
        store.availableRuntimeProviders = ["codex", "claude", "agy"]
        let coordinator = WorkspaceMergedSessionCoordinator()
        let key = mergedResumeKey(project: project, hostScope: appStore.activeHostScope)
        await coordinator.refresh(project: project, key: key, sessionStore: store)
        XCTAssertEqual(coordinator.projection(for: key, sessionStore: store).visibleSessions.map(\.id), ["previous-agy"])

        let manualRefresh = Task { @MainActor in
            await coordinator.refresh(project: project, key: key, sessionStore: store, restartFromFirst: true, reason: .manual)
        }
        await fulfillment(of: [refreshReachedAgy], timeout: 2.0)
        XCTAssertTrue(coordinator.projection(for: key, sessionStore: store).visibleSessions.isEmpty)

        coordinator.cancelActiveRefresh(for: key)
        XCTAssertEqual(coordinator.loadState(for: key), .loaded)
        XCTAssertEqual(coordinator.projection(for: key, sessionStore: store).visibleSessions.map(\.id), ["previous-agy"])
        XCTAssertFalse(coordinator.needsInitialPages(for: key))
        await coordinator.refresh(project: project, key: key, sessionStore: store, resumingMissingFirstPages: true)
        await gate.release()
        await manualRefresh.value

        XCTAssertNil(store.sessionsByID["cancelled-agy"])
        XCTAssertEqual(coordinator.projection(for: key, sessionStore: store).visibleSessions.map(\.id), ["previous-agy"])
        let finalRequests = await requests.runtimes(for: project.id)
        XCTAssertEqual(finalRequests.filter { $0 == "agy" }.count, 2, "A restored stream must not fetch again on return")
    }

    private func mergedResumeKey(project: AgentProject, hostScope: HostScope) -> WorkspaceMergedPresentationKey {
        WorkspaceMergedPresentationKey(
            hostScope: hostScope,
            workspaceID: project.id,
            workspacePath: project.path,
            enabledRuntimes: [.codex, .claude, .agy]
        )
    }

    @MainActor
    private func commitMergedTestHost(_ id: String, appStore: AppStore) async throws {
        let committed = try await appStore.commitConnectionSettings(
            PreparedConnectionSettings(
                endpoint: "https://192.0.2.20:8787",
                token: "test-token",
                profileTarget: .newProfile(id: id, displayName: id),
                installationID: id
            )
        )
        XCTAssertTrue(committed)
    }

    private func mergedResumePage(
        project: AgentProject,
        sessionID: String,
        runtimeProvider: String = "agy"
    ) -> SessionsPage {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let session = AgentSession(
            id: sessionID, projectID: project.id, project: project.name, dir: project.path,
            title: sessionID, status: SessionStatus.completed.rawValue,
            source: runtimeProvider, runtimeProvider: runtimeProvider, resumeID: sessionID,
            createdAt: date, updatedAt: date
        )
        return SessionsPage(
            sessions: [session], nextCursor: nil, hasMore: false,
            rawSortEvidenceBySessionID: [sessionID: .epochMs(1_700_000_000_000)]
        )
    }
}

private actor MergedRuntimeRequests {
    private var requestsByWorkspace: [String: [String]] = [:]

    func record(workspaceID: String, runtime: String) -> Int {
        requestsByWorkspace[workspaceID, default: []].append(runtime)
        return runtimes(for: workspaceID).filter { $0 == runtime }.count
    }

    func runtimes(for workspaceID: String) -> [String] {
        requestsByWorkspace[workspaceID, default: []]
    }
}

private actor AsyncReleaseGate {
    private(set) var isReleased = false
    private(set) var localWaitWasCancelled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var gatewayReplyWaiter: CheckedContinuation<Void, Error>?

    func wait() async {
        guard !isReleased else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    // 网关请求本身仍在途，取消移动端等待者时 transport 会立即返回 CancellationError。
    func waitForGatewayReply() async throws {
        try await withTaskCancellationHandler {
            guard !isReleased else { return }
            try await withCheckedThrowingContinuation { continuation in
                gatewayReplyWaiter = continuation
            }
        } onCancel: {
            Task { await self.cancelGatewayReplyWaiter() }
        }
    }

    private func cancelGatewayReplyWaiter() {
        localWaitWasCancelled = true
        gatewayReplyWaiter?.resume(throwing: CancellationError())
        gatewayReplyWaiter = nil
    }

    func release() {
        isReleased = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
        gatewayReplyWaiter?.resume()
        gatewayReplyWaiter = nil
    }
}

private final class AsyncMergedCoordinatorTestClient: SessionStoreAPIClient {
    private let projectsResult: [AgentProject]
    private let handler: @Sendable (AgentWorkspace, String, String?) async -> Result<SessionsPage, Error>

    init(
        projects: [AgentProject],
        handler: @escaping @Sendable (AgentWorkspace, String, String?) async -> Result<SessionsPage, Error>
    ) {
        self.projectsResult = projects
        self.handler = handler
    }

    func projects() async throws -> [AgentProject] { projectsResult }
    func sessions(projectID: String?, cursor: String?, limit: Int?) async throws -> [AgentSession] { [] }
    func sessionsPage(projectID: String?, cursor: String?, limit: Int?) async throws -> SessionsPage {
        SessionsPage(sessions: [])
    }

    func sessionsPage(
        workspace: AgentWorkspace,
        runtimeProvider: String,
        cursor: String?,
        limit: Int?,
        consistency: SessionListConsistency
    ) async throws -> SessionsPage {
        try await handler(workspace, runtimeProvider, cursor).get()
    }

    func session(id: String, afterSeq: EventSequence?) async throws -> SessionResponse {
        throw MockError.unimplemented
    }

    func createSession(_ payload: CreateSessionRequest) async throws -> CreateSessionResponse {
        throw MockError.unimplemented
    }

    func stopSession(id: String) async throws {
        throw MockError.unimplemented
    }

    func messages(sessionID: String, before: String?, limit: Int?) async throws -> [CodexHistoryMessage] { [] }
}

private final class MergedCoordinatorTestClient: SessionStoreAPIClient {
    private let projectsResult: [AgentProject]
    private let availabilityHandler: ((String) throws -> Bool)?
    private let pageHandler: (String, String?) -> Result<SessionsPage, Error>
    private let lock = NSLock()
    private var counts: [String: Int] = [:]

    init(
        projects: [AgentProject],
        runtimeAvailability: ((String) throws -> Bool)? = nil,
        pageHandler: @escaping (String, String?) -> Result<SessionsPage, Error>
    ) {
        self.projectsResult = projects
        availabilityHandler = runtimeAvailability
        self.pageHandler = pageHandler
    }

    func callCount(for runtimeProvider: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return counts[runtimeProvider, default: 0]
    }

    func projects() async throws -> [AgentProject] { projectsResult }
    func runtimeChannelAvailable(runtimeProvider: String) async throws -> Bool {
        if let availabilityHandler { return try availabilityHandler(runtimeProvider) }
        let value = runtimeProvider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return value.isEmpty || value == "codex" || value == "openai"
    }
    func sessions(projectID: String?, cursor: String?, limit: Int?) async throws -> [AgentSession] { [] }
    func sessionsPage(projectID: String?, cursor: String?, limit: Int?) async throws -> SessionsPage {
        SessionsPage(sessions: [])
    }

    func sessionsPage(
        workspace: AgentWorkspace,
        runtimeProvider: String,
        cursor: String?,
        limit: Int?,
        consistency: SessionListConsistency
    ) async throws -> SessionsPage {
        lock.lock()
        counts[runtimeProvider, default: 0] += 1
        lock.unlock()
        return try pageHandler(runtimeProvider, cursor).get()
    }

    func session(id: String, afterSeq: EventSequence?) async throws -> SessionResponse {
        throw MockError.unimplemented
    }

    func createSession(_ payload: CreateSessionRequest) async throws -> CreateSessionResponse {
        throw MockError.unimplemented
    }

    func stopSession(id: String) async throws {
        throw MockError.unimplemented
    }

    func messages(sessionID: String, before: String?, limit: Int?) async throws -> [CodexHistoryMessage] { [] }
}
