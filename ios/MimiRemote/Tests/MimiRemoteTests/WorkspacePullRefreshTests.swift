import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

@MainActor
final class WorkspacePullRefreshTests: XCTestCase {
    func testPiDiscoveryPreservesLastPageDuringTransientFailureAndReplacesItAfterRecovery() async throws {
        let project = makeProject(id: "pi-discovery")
        let client = MockSessionStoreClient(
            projects: [project], sessions: [],
            runtimeChannelAvailability: ["pi": true, "claude": true]
        )
        client.workspacePageHandler = { _, runtime in
            let provider = try XCTUnwrap(runtime)
            let seconds = provider == "pi" ? 12 : 9
            let date = Date(timeIntervalSince1970: Double(seconds))
            let row = makeSession(
                id: provider, projectID: project.id, title: provider, status: SessionStatus.history.rawValue,
                source: provider, runtimeProvider: provider, resumeID: provider, updatedAt: date, recencyAt: date
            )
            return SessionsPage(
                sessions: [row], nextCursor: nil, hasMore: false,
                rawSortEvidenceBySessionID: [row.id: .epochMs(Int64(seconds * 1_000))]
            )
        }
        let app = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(), clientFactory: { client }
        )
        store.projects = [project]
        store.availableRuntimeProviders = ["claude", "pi"]
        let coordinator = WorkspaceMergedSessionCoordinator()
        let key = WorkspaceMergedPresentationKey(
            hostScope: app.activeHostScope, workspaceID: project.id,
            workspacePath: project.path, enabledRuntimes: [.claude, .pi]
        )
        func ids() -> [SessionID] {
            coordinator.projection(for: key, sessionStore: store).visibleSessions.map(\.id)
        }

        await coordinator.refresh(project: project, key: key, sessionStore: store)
        XCTAssertEqual(ids(), ["pi", "claude"])
        let outcomes: [Error?] = [CancellationError(), URLError(.timedOut), URLError(.timedOut), nil]
        for error in outcomes {
            let gate = PullRefreshRequestGate()
            defer { gate.release() }
            client.workspacePageHandler = { _, runtime in
                XCTAssertEqual(runtime, "pi")
                await gate.wait()
                if let error { throw error }
                return SessionsPage(sessions: [], nextCursor: nil, hasMore: false)
            }
            let reload = Task {
                await coordinator.refreshRuntime(.pi, project: project, key: key, sessionStore: store)
            }
            try await waitForRefreshUI("Pi 刷新尚未开始") { gate.hasStarted }
            let pending = coordinator.projection(for: key, sessionStore: store)
            XCTAssertEqual(pending.visibleSessions.map(\.id), ["pi", "claude"], "等待发现新会话时不能移除旧行")
            XCTAssertEqual(pending.totalLoadedListableCount, 1, "旧 Pi 行不能算作已加载的新页")
            gate.release()
            await reload.value
            XCTAssertEqual(ids(), error == nil ? ["claude"] : ["pi", "claude"])
        }
        XCTAssertEqual(client.requestedWorkspaceRuntimes.filter { $0 == "claude" }.count, 1)
    }

    func testPiListChangeDuringAgyRetryPreservesBothStreams() async throws {
        try await exercisePiDuringRetry(leavingWorkspace: false)
    }

    func testLeavingWorkspaceDiscardsPiListChangeWaitingForAgyRetry() async throws {
        try await exercisePiDuringRetry(leavingWorkspace: true)
    }

    private func exercisePiDuringRetry(leavingWorkspace: Bool) async throws {
        let project = makeProject(id: "pi-during-retry")
        let workspace = AgentWorkspace(project: project)
        let client = MockSessionStoreClient(
            projects: [project], sessions: [],
            runtimeChannelAvailability: ["pi": true, "agy": true]
        )
        client.workspacePageHandler = { _, _ in SessionsPage(sessions: []) }
        let app = makeIsolatedAppStore()
        app.endpoint = "http://localhost:8787"
        app.token = UUID().uuidString
        app.connectionStatus = .connected("test")
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(), clientFactory: { client }
        )
        store.projects = [project]
        store.sidebarProjects = [project]
        store.recentWorkspaces = [workspace]
        store.availableRuntimeProviders = ["pi", "agy"]
        let coordinator = WorkspaceMergedSessionCoordinator()
        let key = WorkspaceMergedPresentationKey(
            hostScope: app.activeHostScope, workspaceID: project.id, workspacePath: project.path,
            enabledRuntimes: [.pi, .agy]
        )
        await coordinator.refresh(project: project, key: key, sessionStore: store)
        let gate = PullRefreshRequestGate()
        defer { gate.release() }
        let rows = ["pi", "agy"].map { runtime in
            makeSession(
                id: runtime, projectID: project.id, title: runtime, status: SessionStatus.history.rawValue,
                source: runtime, runtimeProvider: runtime, resumeID: runtime
            )
        }
        let initial = client.requestedWorkspaceRuntimes.count
        client.workspacePageHandler = { _, runtime in
            if runtime == "agy" { await gate.wait() }
            return SessionsPage(sessions: rows.filter { $0.id == runtime })
        }
        let retry = Task { await coordinator.retryUnavailable(runtime: .agy, project: project, key: key, sessionStore: store) }
        try await waitForRefreshUI("AGY retry did not start") { gate.hasStarted }
        // A desktop turn arrives while the user is still reloading another assistant.
        Task { @MainActor in
            if leavingWorkspace { coordinator.cancelActiveRefresh(for: key) }
            gate.release()
        }
        await coordinator.refreshRuntime(.pi, project: project, key: key, sessionStore: store)
        let success = await retry.value
        if leavingWorkspace {
            XCTAssertFalse(success)
            XCTAssertEqual(Array(client.requestedWorkspaceRuntimes.dropFirst(initial)), ["agy"])
            return
        }
        XCTAssertTrue(success)
        XCTAssertEqual(Array(client.requestedWorkspaceRuntimes.dropFirst(initial)), ["agy", "pi"])
        let result = coordinator.projection(for: key, sessionStore: store)
        XCTAssertEqual(Set(result.visibleSessions.map(\.id)), ["agy", "pi"])
    }

    /// 下拉只服务会话列表：指示器只等会话请求，目录同步退到后台，
    /// 全程不请求任何工作区 Git 摘要。
    ///
    /// 只驱动一次真实下拉。通过合成 valueChanged 在同一个 UIRefreshControl 上连拉两次时，
    /// SwiftUI 是否重新执行 .refreshable 并不确定，会让用例偶发空跑；
    /// 首屏 single-flight 的复用语义已由 WorkspaceSessionSingleFlightTests 在 Store 层覆盖。
    func testPullRefreshPublishesSessionsWithoutRequestingWorkspaceGitSummaries() async throws {
        try await assertPullRefresh(runtimeProvider: "codex")
    }

    func testClaudePullRefreshPublishesSessionsWithoutRequestingWorkspaceGitSummaries() async throws {
        try await assertPullRefresh(runtimeProvider: "claude")
    }

    func testAgyPullRefreshPublishesSessionsWithoutRequestingWorkspaceGitSummaries() async throws {
        try await assertPullRefresh(runtimeProvider: "agy")
    }

    func testAgyWorkspaceReadFailuresDistinguishHandshakeFromListAndPreserveKnownReasons() {
        let handshake = CodexAppServerConnectionError.outcomeUnknown(
            method: "initialize", id: .int(1), cause: "transport closed"
        )
        let list = CodexAppServerConnectionError.outcomeUnknown(
            method: "thread/list", id: .int(2), cause: "transport closed"
        )
        let signedOut = CodexAppServerConnectionError.appServer(CodexAppServerError(
            code: -32081, message: "AGY_ADAPTER_UNAVAILABLE",
            data: .object(["bridgeStatus": .string("agy_signed_out")])
        ))
        XCTAssertEqual(
            workspaceSessionLoadFailureDisposition(handshake, runtimeProvider: "agy"),
            .failed(L10n.text("ui.workspace_agy_connection_failed"))
        )
        XCTAssertEqual(
            workspaceSessionLoadFailureDisposition(list, runtimeProvider: "agy"),
            .failed(L10n.text("ui.workspace_agy_list_failed"))
        )
        XCTAssertEqual(
            workspaceSessionLoadFailureDisposition(signedOut, runtimeProvider: "agy"),
            .failed(L10n.text("ui.runtime_diagnostic_agy_signed_out_message"))
        )
        XCTAssertEqual(workspaceSessionLoadFailureDisposition(CancellationError(), runtimeProvider: "agy"), .cancelled)
        XCTAssertEqual(
            workspaceSessionLoadFailureDisposition(handshake, runtimeProvider: "claude"),
            .failed(UserFacingError(handshake).message)
        )
    }

    func testAgyListFailureNoticeSurvivesWithSavedRowsAndClearsOnRetry() throws {
        let scope = WorkspaceSessionBrowseScope.single(.agy)
        let message = L10n.text("ui.workspace_agy_connection_failed")
        let failure = WorkspaceSessionLoadState.failed(message)
        let notice = try XCTUnwrap(WorkspaceRuntimeListNotice.resolve(scope: scope, state: failure, diagnostic: nil))
        XCTAssertEqual(notice.title, L10n.text("ui.workspace_agy_refresh_failed_title"))
        XCTAssertEqual(notice.message, message)
        XCTAssertNil(WorkspaceRuntimeListNotice.resolve(scope: .single(.claude), state: failure, diagnostic: nil))
        XCTAssertNil(WorkspaceRuntimeListNotice.resolve(scope: .all, state: failure, diagnostic: nil))
        XCTAssertNil(WorkspaceRuntimeListNotice.resolve(scope: scope, state: .loaded, diagnostic: nil))
        let diagnostic = RuntimeChannelDiagnostic(
            provider: "agy", status: "agy_signed_out", cliVersion: nil, minimumCLIVersion: nil,
            lastProbeError: nil, fix: nil
        )
        XCTAssertEqual(
            WorkspaceRuntimeListNotice.resolve(scope: scope, state: failure, diagnostic: diagnostic)?.message,
            diagnostic.localizedMessage
        )
        XCTAssertNil(WorkspaceRuntimeListNotice.resolve(scope: scope, state: .loading, diagnostic: diagnostic))
    }

    func testRefreshOwnerSurvivesWaiterCancellationForBothRuntimes() async throws {
        try await assertRefreshOwnerCancellation(cancelsOwner: false)
    }

    func testManualRefreshOwnerAcceptsAlreadyCancelledWaiterForBothRuntimes() async throws {
        try await assertRefreshOwnerCancellation(cancelsOwner: false, waiterCancelledBeforeStart: true)
    }

    func testInactiveOwnerRejectsLateManualRefreshAndCancelledAutomaticRefresh() async {
        let owner = WorkspaceSessionRefreshOwner()
        let key = WorkspaceSessionPresentationKey(
            hostScope: makeIsolatedAppStore().activeHostScope,
            workspaceID: "inactive", workspacePath: "/workspace/inactive", runtimeProvider: "claude"
        )
        var starts = 0
        owner.deactivate()
        await owner.refresh(key: key, allowsCancelledWaiter: true) { starts += 1 }
        XCTAssertEqual(starts, 0, "页面离开后迟到的手动刷新不能启动")
        owner.activate()
        let automatic = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await owner.refresh(key: key) { starts += 1 }
        }
        await automatic.value
        XCTAssertEqual(starts, 0, "已取消的自动加载不能变成新请求")
        await owner.refresh(key: key) { starts += 1 }
        XCTAssertEqual(starts, 1, "再次进入页面后的有效加载仍能启动")
    }

    func testRefreshOwnerRejectsCancelledPageForBothRuntimes() async throws {
        try await assertRefreshOwnerCancellation(cancelsOwner: true)
    }

    func testRefreshOwnerRejectsPreviousHostForBothRuntimes() async throws {
        try await assertRefreshOwnerCancellation(cancelsOwner: false, changesHost: true)
    }

    func testRefreshOwnerRejectsChangedWorkspacePathForBothRuntimes() async throws {
        try await assertRefreshOwnerCancellation(cancelsOwner: false, changesPath: true)
    }

    func testWorkspaceTabReenterCoordinatorEnforces30sCooldownAvoidsLoadingFlashAndDeduplicatesPositioning() {
        let coordinator = WorkspaceTabReenterCoordinator()
        let hostA = HostScope(profileID: "host-a", installationID: "inst-a", generation: 1)
        let hostB = HostScope(profileID: "host-b", installationID: "inst-b", generation: 1)
        let t0 = Date(timeIntervalSince1970: 1_000)

        // 1. 首次进入不短路；若已有缓存目录，begin(showsLoadingState: false) 不切为 .loading。
        XCTAssertFalse(
            coordinator.shouldSkipAutomaticCatalogRefresh(
                hostScope: hostA,
                hasCachedProjects: true,
                now: t0
            )
        )
        let firstInvocation = coordinator.catalogLoad.begin(showsLoadingState: false)
        XCTAssertEqual(coordinator.catalogLoad.state, .idle, "已有缓存目录时静默刷新不得切 .loading")
        XCTAssertTrue(
            coordinator.catalogLoad.complete(firstInvocation, result: .loaded, hasCachedProjects: true)
        )
        XCTAssertEqual(coordinator.catalogLoad.state, .loaded)
        coordinator.recordCatalogRefreshSuccess(hostScope: hostA, at: t0)

        // 2. 30s 冷却期内同 Host 且有缓存目录直接短路；超出 30s、空目录、切 Host 或失效后恢复刷新。
        XCTAssertTrue(
            coordinator.shouldSkipAutomaticCatalogRefresh(
                hostScope: hostA,
                hasCachedProjects: true,
                now: t0.addingTimeInterval(29.5)
            )
        )
        XCTAssertFalse(
            coordinator.shouldSkipAutomaticCatalogRefresh(
                hostScope: hostA,
                hasCachedProjects: true,
                now: t0.addingTimeInterval(30.0)
            )
        )
        XCTAssertFalse(
            coordinator.shouldSkipAutomaticCatalogRefresh(
                hostScope: hostA,
                hasCachedProjects: false,
                now: t0.addingTimeInterval(5)
            )
        )
        XCTAssertFalse(
            coordinator.shouldSkipAutomaticCatalogRefresh(
                hostScope: hostB,
                hasCachedProjects: true,
                now: t0.addingTimeInterval(5)
            )
        )
        coordinator.invalidateCatalogCooldown()
        XCTAssertFalse(
            coordinator.shouldSkipAutomaticCatalogRefresh(
                hostScope: hostA,
                hasCachedProjects: true,
                now: t0.addingTimeInterval(5)
            )
        )

        // 3. 再次静默刷新时，catalogLoad.state 保持 .loaded 不震荡。
        let secondInvocation = coordinator.catalogLoad.begin(showsLoadingState: false)
        XCTAssertEqual(coordinator.catalogLoad.state, .loaded)
        XCTAssertTrue(
            coordinator.catalogLoad.complete(secondInvocation, result: .loaded, hasCachedProjects: true)
        )
        XCTAssertEqual(coordinator.catalogLoad.state, .loaded)

        // 4. 按需定位：首次挂载定位一次，切 Tab 返回同 (hostScope, workspaceID) 不重复定位；
        //    切工作区、切 Host 或目录变化失效后重新定位。
        XCTAssertTrue(coordinator.shouldPositionPager(hostScope: hostA, workspaceID: "ws-1"))
        XCTAssertFalse(coordinator.shouldPositionPager(hostScope: hostA, workspaceID: "ws-1"))

        coordinator.recordPositionedPagerSelection(hostScope: hostA, workspaceID: "ws-2")
        XCTAssertFalse(coordinator.shouldPositionPager(hostScope: hostA, workspaceID: "ws-2"))

        XCTAssertTrue(coordinator.shouldPositionPager(hostScope: hostB, workspaceID: "ws-2"))

        coordinator.invalidatePositioning()
        XCTAssertTrue(coordinator.shouldPositionPager(hostScope: hostB, workspaceID: "ws-2"))
    }

    func testWorkspaceStripReentryUsesSelectedChipVisibilityAndNewReaderHasNoStalePosition() {
        let hostA = HostScope(profileID: "host-a", installationID: "inst-a", generation: 1)
        let hostB = HostScope(profileID: "host-b", installationID: "inst-b", generation: 2)
        let target = WorkspaceStripPositioning.Target(hostScope: hostA, workspaceID: "workspace-a")
        let newHost = WorkspaceStripPositioning.Target(hostScope: hostB, workspaceID: target.workspaceID)
        let newSelection = WorkspaceStripPositioning.Target(hostScope: hostA, workspaceID: "workspace-b")
        let reader = WorkspaceStripPositioning()
        let viewport = CGSize(width: 250, height: 44)
        let fullyVisible = CGRect(x: 100, y: 0, width: 100, height: 44)
        let partlyVisible = CGRect(x: 240, y: 0, width: 100, height: 44)
        let clippedLeading = CGRect(x: -100, y: 0, width: 100, height: 44)
        let clippedTrailing = CGRect(x: 250, y: 0, width: 100, height: 44)

        XCTAssertTrue(reader.shouldPosition(target))
        reader.recordVisibility(WorkspaceStripPositioning.horizontalVisibility(chipFrame: fullyVisible, viewport: viewport), for: target)
        XCTAssertFalse(reader.shouldPosition(target), "选中胶囊仍可见时回页无需重滚")
        reader.recordVisibility(WorkspaceStripPositioning.horizontalVisibility(chipFrame: fullyVisible, viewport: .zero), for: target)
        XCTAssertFalse(reader.shouldPosition(target), "卸载时的空几何不能覆盖已有定位")
        reader.recordVisibility(WorkspaceStripPositioning.horizontalVisibility(chipFrame: partlyVisible, viewport: viewport), for: target)
        XCTAssertFalse(reader.shouldPosition(target), "只要还有一部分在视口内就继续保留位置")

        for frame in [clippedLeading, clippedTrailing] {
            reader.recordVisibility(WorkspaceStripPositioning.horizontalVisibility(chipFrame: frame, viewport: viewport), for: target)
            XCTAssertTrue(reader.shouldPosition(target), "同一选中项完全滚出视口后，回页必须重定位")
        }
        reader.recordVisibility(true, for: target)
        XCTAssertTrue(reader.shouldPosition(newHost))
        XCTAssertTrue(reader.shouldPosition(newSelection))
        XCTAssertTrue(WorkspaceStripPositioning().shouldPosition(target), "条带重建不能继承旧视口的可见性")
    }

    func testRefreshAppServerModelOptionsEnforces30sChannelCapabilityCooldownAndBypassesOnForceOrHostSwitch() async throws {
        let appStore = makeIsolatedAppStore()
        let project = AgentProject(id: "ttl-ws", name: "ttl-ws", path: "/workspace/ttl-ws")
        let summary = try JSONDecoder().decode(
            GitStatusResponse.self,
            from: Data("{\"path\":\"/workspace/ttl-ws\",\"is_repository\":false,\"files\":[]}".utf8)
        )
        let client = PullRefreshClient(
            projects: [project],
            initialPage: SessionsPage(sessions: []),
            gitProbe: PullRefreshGitProbe(),
            gitSummary: summary
        )
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        let t0 = Date(timeIntervalSince1970: 2_000)

        // 1. 首次刷新触发通道能力探测。
        await store.refreshAppServerModelOptions(
            channelCapabilityCooldown: SessionStore.runtimeChannelCapabilityRefreshCooldown,
            now: t0
        )
        let probesAfterFirst = client.runtimeChannelProbeCallCount
        XCTAssertGreaterThan(probesAfterFirst, 0)

        // 2. 30s 冷却期内再次进入工作区 Tab 直接短路，不重发通道能力探测。
        await store.refreshAppServerModelOptions(
            channelCapabilityCooldown: SessionStore.runtimeChannelCapabilityRefreshCooldown,
            now: t0.addingTimeInterval(15)
        )
        XCTAssertEqual(client.runtimeChannelProbeCallCount, probesAfterFirst)

        // 3. 超出 30s TTL 后恢复探测。
        await store.refreshAppServerModelOptions(
            channelCapabilityCooldown: SessionStore.runtimeChannelCapabilityRefreshCooldown,
            now: t0.addingTimeInterval(31)
        )
        let probesAfterExpiry = client.runtimeChannelProbeCallCount
        XCTAssertGreaterThan(probesAfterExpiry, probesAfterFirst)

        // 4. force: true 立即绕过 30s 冷却。
        await store.refreshAppServerModelOptions(
            force: true,
            channelCapabilityCooldown: SessionStore.runtimeChannelCapabilityRefreshCooldown,
            now: t0.addingTimeInterval(35)
        )
        let probesAfterForce = client.runtimeChannelProbeCallCount
        XCTAssertGreaterThan(probesAfterForce, probesAfterExpiry)

        // 5. 切换 Host 立即绕过旧 Host 的 30s 冷却。
        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://ttl-other-host.local:8787",
            token: "ttl-other-token"
        ))
        await store.refreshAppServerModelOptions(
            channelCapabilityCooldown: SessionStore.runtimeChannelCapabilityRefreshCooldown,
            now: t0.addingTimeInterval(36)
        )
        XCTAssertGreaterThan(client.runtimeChannelProbeCallCount, probesAfterForce)
    }

    func testRefreshAppServerModelOptionsDoesNotStartCapabilityCooldownAfterTransientProbeError() async throws {
        let appStore = makeIsolatedAppStore()
        let project = AgentProject(id: "ttl-err-ws", name: "ttl-err-ws", path: "/workspace/ttl-err-ws")
        let summary = try JSONDecoder().decode(
            GitStatusResponse.self,
            from: Data("{\"path\":\"/workspace/ttl-err-ws\",\"is_repository\":false,\"files\":[]}".utf8)
        )
        let client = PullRefreshClient(
            projects: [project],
            initialPage: SessionsPage(sessions: []),
            gitProbe: PullRefreshGitProbe(),
            gitSummary: summary
        )
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        let t0 = Date(timeIntervalSince1970: 3_000)

        // 1. 首次进页时 claude 通道探测瞬时失败：不能写入 30s 冷却，避免恢复后漏发现 claude。
        client.setFailingRuntimeChannelProviders(["claude"])
        await store.refreshAppServerModelOptions(
            channelCapabilityCooldown: SessionStore.runtimeChannelCapabilityRefreshCooldown,
            now: t0
        )
        let probesAfterFailure = client.runtimeChannelProbeCallCount
        XCTAssertGreaterThan(probesAfterFailure, 0)
        XCTAssertFalse(store.availableRuntimeProviders.contains("claude"))

        // 2. 5 秒后网络恢复再次切入（仍在 30s 窗口内）：必须重探并发现 claude。
        client.setFailingRuntimeChannelProviders([])
        await store.refreshAppServerModelOptions(
            channelCapabilityCooldown: SessionStore.runtimeChannelCapabilityRefreshCooldown,
            now: t0.addingTimeInterval(5)
        )
        let probesAfterRecovery = client.runtimeChannelProbeCallCount
        XCTAssertGreaterThan(probesAfterRecovery, probesAfterFailure, "瞬时失败后不得进入 30s 冷却")
        XCTAssertTrue(store.availableRuntimeProviders.contains("claude"), "网络恢复后应立即发现 claude 通道")

        // 3. 完整观测成功后，再过 5 秒（仍在 30s 冷却内）应正常短路跳过探测。
        await store.refreshAppServerModelOptions(
            channelCapabilityCooldown: SessionStore.runtimeChannelCapabilityRefreshCooldown,
            now: t0.addingTimeInterval(10)
        )
        XCTAssertEqual(client.runtimeChannelProbeCallCount, probesAfterRecovery)
    }

    func testWorkspaceProjectChipPresentationExpandsSelectedChipOnFirstFrameAndFollowsSwipe() {
        // 1. 首次进入工作区 Tab（尚未触发滚动几何回调或 onChange）：
        //    即使 selectedWorkspaceID 仍为 nil，解析出的有效选中项目首帧即完全展开（selectionProgress == 1），
        //    且在 measuredNameWidth 尚未测得时返回 nil 宽度，直接按自然宽度渲染，不会全员缩成小圆头像。
        let firstFrameSelectedID = WorkspaceBrowseSelectionState.resolvedWorkspaceID(
            current: nil,
            retainedCurrent: nil,
            remembered: nil,
            activeProjectID: nil,
            projectIDs: ["ws-a", "ws-b", "ws-c"]
        )
        XCTAssertEqual(firstFrameSelectedID, "ws-a")

        let selectedFirstFrameProgress = WorkspaceProjectChipPresentation.resolvedSelectionProgress(
            reduceMotion: false,
            slotProgress: nil,
            isSelected: firstFrameSelectedID == "ws-a"
        )
        XCTAssertEqual(selectedFirstFrameProgress, 1, accuracy: 0.0001)
        XCTAssertNil(
            WorkspaceProjectChipPresentation.resolvedNameWidth(
                measuredNameWidth: 0,
                restingNameDisclosure: 0,
                selectionProgress: selectedFirstFrameProgress
            ),
            "首帧选中胶囊在未测得文字宽度前应采用自然宽度，避免收缩为小圆头像"
        )

        let unselectedFirstFrameProgress = WorkspaceProjectChipPresentation.resolvedSelectionProgress(
            reduceMotion: false,
            slotProgress: nil,
            isSelected: firstFrameSelectedID == "ws-b"
        )
        XCTAssertEqual(unselectedFirstFrameProgress, 0, accuracy: 0.0001)
        XCTAssertEqual(
            WorkspaceProjectChipPresentation.resolvedNameWidth(
                measuredNameWidth: 0,
                restingNameDisclosure: 0,
                selectionProgress: unselectedFirstFrameProgress
            ),
            0
        )

        // 2. 横滑过程中相邻两颗胶囊 1:1 跟手逐帧收缩/展开。
        let leavingProgress = WorkspaceProjectChipPresentation.resolvedSelectionProgress(
            reduceMotion: false,
            slotProgress: 0.65,
            isSelected: true
        )
        let enteringProgress = WorkspaceProjectChipPresentation.resolvedSelectionProgress(
            reduceMotion: false,
            slotProgress: 0.35,
            isSelected: false
        )
        XCTAssertEqual(
            WorkspaceProjectChipPresentation.resolvedNameWidth(
                measuredNameWidth: 100,
                restingNameDisclosure: 0,
                selectionProgress: leavingProgress
            ) ?? -1,
            65,
            accuracy: 0.001
        )
        XCTAssertEqual(
            WorkspaceProjectChipPresentation.resolvedNameWidth(
                measuredNameWidth: 100,
                restingNameDisclosure: 0,
                selectionProgress: enteringProgress
            ) ?? -1,
            35,
            accuracy: 0.001
        )

        // 3. Reduce Motion 下忽略中间滑动进度，保持静态选中态。
        XCTAssertEqual(
            WorkspaceProjectChipPresentation.resolvedSelectionProgress(
                reduceMotion: true,
                slotProgress: 0.35,
                isSelected: true
            ),
            1,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            WorkspaceProjectChipPresentation.resolvedSelectionProgress(
                reduceMotion: true,
                slotProgress: 0.35,
                isSelected: false
            ),
            0,
            accuracy: 0.0001
        )
    }

    func testWorkspaceSwipeFetchGateRequiresBothDebounceAndIdleRegardlessOfOrder() {
        var gate = WorkspaceSwipeFetchGate(initialWorkspaceID: nil)

        // 1. 首次进入（previousID == nil）：立刻放行，不等防抖。
        let initial = gate.handleSelectionChange(
            previousID: nil,
            selectedID: "ws-0",
            isExplicitTap: false,
            now: 10.0
        )
        XCTAssertNil(initial.cancelledPreviousID)
        XCTAssertEqual(initial.readiness, .ready(workspaceID: "ws-0"))
        XCTAssertEqual(gate.committedFetchWorkspaceID, "ws-0")

        // 2. 条件一先满足（先满 180ms，再回到 .idle）：
        _ = gate.handleScrollPhaseChange(.tracking, now: 11.0)
        let swipeA = gate.handleSelectionChange(
            previousID: "ws-0",
            selectedID: "ws-1",
            isExplicitTap: false,
            now: 11.0
        )
        XCTAssertEqual(swipeA.cancelledPreviousID, "ws-0", "切页必须取消上一页在途请求")
        if case let .waitForDebounce(workspaceID, remaining) = swipeA.readiness {
            XCTAssertEqual(workspaceID, "ws-1")
            XCTAssertEqual(remaining, 0.18, accuracy: 0.001)
        } else {
            XCTFail("横滑刚开始应等待 180ms 防抖，实际：\(swipeA.readiness)")
        }
        XCTAssertNil(gate.committedFetchWorkspaceID)

        // 满 180ms 但仍在减速：不能放行，必须继续等 .idle。
        XCTAssertEqual(gate.handleScrollPhaseChange(.decelerating, now: 11.20), .waitForIdle(workspaceID: "ws-1"))
        XCTAssertNil(gate.committedFetchWorkspaceID)
        XCTAssertEqual(gate.evaluateTargetReadiness(now: 11.25), .waitForIdle(workspaceID: "ws-1"))
        XCTAssertNil(gate.committedFetchWorkspaceID)

        // 回到 .idle：两条件同时满足，立刻放行 ws-1。
        XCTAssertEqual(gate.handleScrollPhaseChange(.idle, now: 11.30), .ready(workspaceID: "ws-1"))
        XCTAssertEqual(gate.committedFetchWorkspaceID, "ws-1")
        let gen1 = gate.generation
        XCTAssertEqual(gate.commitNeighborPrefetchIfCurrent(generation: gen1), "ws-1")

        // 3. 条件二先满足（先回到 .idle，再满 180ms）：
        _ = gate.handleScrollPhaseChange(.tracking, now: 12.0)
        let swipeB = gate.handleSelectionChange(
            previousID: "ws-1",
            selectedID: "ws-2",
            isExplicitTap: false,
            now: 12.0
        )
        XCTAssertEqual(swipeB.cancelledPreviousID, "ws-1")
        XCTAssertNil(gate.committedFetchWorkspaceID)
        XCTAssertNil(gate.committedPrefetchWorkspaceID)

        // 60ms 时已回到 .idle，但距上次选页变化不足 180ms：不得放行。
        if case let .waitForDebounce(workspaceID, remaining) = gate.handleScrollPhaseChange(.idle, now: 12.06) {
            XCTAssertEqual(workspaceID, "ws-2")
            XCTAssertEqual(remaining, 0.12, accuracy: 0.001)
        } else {
            XCTFail("先到 .idle 但不足 180ms 仍应继续等待防抖")
        }
        XCTAssertNil(gate.committedFetchWorkspaceID)

        // 到达 180ms 且仍处于 .idle：放行 ws-2。
        XCTAssertEqual(gate.evaluateTargetReadiness(now: 12.18), .ready(workspaceID: "ws-2"))
        XCTAssertEqual(gate.committedFetchWorkspaceID, "ws-2")

        // 4. 硬规则：点胶囊切换立刻请求，不等 180ms 防抖或 .idle。
        _ = gate.handleScrollPhaseChange(.decelerating, now: 13.0)
        let tap = gate.handleSelectionChange(
            previousID: "ws-2",
            selectedID: "ws-5",
            isExplicitTap: true,
            now: 13.0
        )
        XCTAssertEqual(tap.cancelledPreviousID, "ws-2")
        XCTAssertEqual(tap.readiness, .ready(workspaceID: "ws-5"))
        XCTAssertEqual(gate.committedFetchWorkspaceID, "ws-5")

        // 旧代次的邻页预取不得误提交。
        XCTAssertNil(gate.commitNeighborPrefetchIfCurrent(generation: gen1))
    }

    func testWorkspaceSwipeFetchGateControllerDelaysNeighborPrefetchAndCancelsPreviousSingleRuntimeTask() async throws {
        let controller = WorkspaceSwipeFetchGateController(initialWorkspaceID: "ws-0")
        var cancelledPreviousIDs: [String] = []
        var committedTargetID: String? = "ws-0"
        var committedPrefetchID: String?

        // 模拟单运行时在途任务与 invocation token，验证切页立刻取消并拦截迟到提交。
        let owner = WorkspaceSessionRefreshOwner()
        var invocationTokens = WorkspaceSessionLoadInvocationTokens()
        let hostScope = HostScope(profileID: "host-a", installationID: "inst-a", generation: 1)
        let key0 = WorkspaceSessionPresentationKey(
            hostScope: hostScope,
            workspaceID: "ws-0",
            workspacePath: "/code/ws-0",
            runtimeProvider: "codex"
        )
        let token0 = invocationTokens.begin(for: key0)
        let started0 = expectation(description: "ws-0 refresh started")
        var observedCancellation = false
        let inFlightTask = Task { @MainActor in
            await owner.refresh(key: key0) {
                started0.fulfill()
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                observedCancellation = true
            }
        }
        await fulfillment(of: [started0], timeout: 2.0)

        // 横滑切到 ws-1：立刻取消 ws-0 并撤回 ws-0 token，满足 ≥180ms 且 .idle 后才放行 ws-1，再晚 300ms 放行邻页预取。
        controller.handleScrollPhaseChange(
            .tracking,
            onTargetCommit: { committedTargetID = $0 },
            onPrefetchCommit: { committedPrefetchID = $0 }
        )
        controller.handleSelectionChange(
            previousID: "ws-0",
            selectedID: "ws-1",
            onCancelPrevious: { prevID in
                cancelledPreviousIDs.append(prevID)
                owner.cancelAll(cause: .scopeChange)
                invocationTokens.remove { $0.workspaceID == prevID }
            },
            onTargetCommit: { committedTargetID = $0 },
            onPrefetchCommit: { committedPrefetchID = $0 }
        )
        await inFlightTask.value
        XCTAssertEqual(cancelledPreviousIDs, ["ws-0"])
        XCTAssertTrue(observedCancellation, "切页后上一页在途单运行时任务应立即被取消")
        XCTAssertFalse(invocationTokens.isCurrent(token0, for: key0), "上一页迟到结果提交权应被撤销")
        XCTAssertNil(committedTargetID)
        XCTAssertNil(committedPrefetchID)

        // 立刻回到 .idle（先满足 .idle，仍不足 180ms）
        controller.handleScrollPhaseChange(
            .idle,
            onTargetCommit: { committedTargetID = $0 },
            onPrefetchCommit: { committedPrefetchID = $0 }
        )
        XCTAssertNil(committedTargetID, "不足 180ms 不得提前放行目标页")

        // 等待 180ms 放行目标页，此时邻页预取仍未到 300ms 窗口
        try await waitForRefreshUI("满足 ≥180ms 且 .idle 后应放行 ws-1") { committedTargetID == "ws-1" }
        XCTAssertNil(committedPrefetchID, "邻页预取必须再晚 300ms，不能与目标页同拍触发")

        // 再等 300ms 后邻页预取放行
        try await waitForRefreshUI("目标页放行再晚 300ms 后应放行邻页预取") { committedPrefetchID == "ws-1" }

        // 点胶囊切换到 ws-3：同步立刻放行，不等 180ms。
        controller.markExplicitTap(workspaceID: "ws-3")
        controller.handleSelectionChange(
            previousID: "ws-1",
            selectedID: "ws-3",
            onCancelPrevious: { cancelledPreviousIDs.append($0) },
            onTargetCommit: { committedTargetID = $0 },
            onPrefetchCommit: { committedPrefetchID = $0 }
        )
        XCTAssertEqual(committedTargetID, "ws-3", "点胶囊切换必须立刻请求，不等防抖")
        XCTAssertNil(committedPrefetchID)
        controller.cancelAndReset(preservingSelectedID: nil)
    }

    func testWorkspaceSwipeFetchGateControllerRepublishesCommittedTargetOnReappearAfterMidSwipeDisappear() async throws {
        let controller = WorkspaceSwipeFetchGateController(initialWorkspaceID: "ws-0")
        var committedTargetID: String? = "ws-0"
        var committedPrefetchID: String?

        // 横滑切页到 ws-1，尚未满足 180ms + .idle 门控时外部拉取目标仍为 nil。
        controller.handleScrollPhaseChange(
            .tracking,
            onTargetCommit: { committedTargetID = $0 },
            onPrefetchCommit: { committedPrefetchID = $0 }
        )
        controller.handleSelectionChange(
            previousID: "ws-0",
            selectedID: "ws-1",
            onCancelPrevious: { _ in },
            onTargetCommit: { committedTargetID = $0 },
            onPrefetchCommit: { committedPrefetchID = $0 }
        )
        XCTAssertNil(committedTargetID)
        XCTAssertNil(committedPrefetchID)

        // 门控等待期间离开工作区（模拟 onDisappear）：取消定时器并将内部目标重置为 ws-1，外部状态此时仍为 nil。
        controller.cancelAndReset(preservingSelectedID: "ws-1")
        committedPrefetchID = nil
        XCTAssertEqual(controller.gate.committedFetchWorkspaceID, "ws-1")
        XCTAssertNil(committedTargetID)

        // 重新进入工作区（模拟 onAppear）：必须立即重新发布外部目标，避免冷页永久停留在未加载态。
        controller.scheduleInitialNeighborPrefetchIfNeeded(
            selectedWorkspaceID: "ws-1",
            onTargetCommit: { committedTargetID = $0 },
            onPrefetchCommit: { committedPrefetchID = $0 }
        )
        XCTAssertEqual(committedTargetID, "ws-1", "重入工作区时必须同步重新发布已提交目标，触发冷页首屏加载")
        XCTAssertNil(committedPrefetchID, "重入后邻页预取仍应延后 300ms")

        try await waitForRefreshUI("重入后 300ms 应放行邻页预取") { committedPrefetchID == "ws-1" }
        controller.cancelAndReset(preservingSelectedID: nil)
    }

    private func assertRefreshOwnerCancellation(
        cancelsOwner: Bool, changesHost: Bool = false, changesPath: Bool = false,
        waiterCancelledBeforeStart: Bool = false
    ) async throws {
        for runtime in ["codex", "claude"] {
            let appStore = makeIsolatedAppStore()
            let project = AgentProject(id: "owner", name: "owner", path: "/workspace/owner")
            let workspace = AgentWorkspace(project: project)
            let session = AgentSession(
                id: "new-\(runtime)", projectID: project.id, project: project.name,
                dir: project.path, title: "new", status: "history", source: runtime,
                runtimeProvider: runtime, resumeID: nil, createdAt: Date(), updatedAt: Date()
            )
            let summary = try JSONDecoder().decode(
                GitStatusResponse.self, from: Data("{\"path\":\"/workspace/owner\",\"is_repository\":false,\"files\":[]}".utf8)
            )
            let client = PullRefreshClient(
                projects: [project], initialPage: SessionsPage(sessions: [session]),
                gitProbe: PullRefreshGitProbe(), gitSummary: summary
            )
            let store = SessionStore(
                appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
                recentWorkspaceStore: makeRecentWorkspaceStore(workspaces: [workspace], endpoint: appStore.endpoint),
                clientFactory: { client }
            )
            store.reloadRecentWorkspaces()
            let key = WorkspaceSessionPresentationKey(
                hostScope: appStore.activeHostScope, workspaceID: project.id,
                workspacePath: project.path, runtimeProvider: runtime
            )
            let owner = WorkspaceSessionRefreshOwner()
            let gate = PullRefreshRequestGate()
            defer { gate.release(); owner.cancelAll() }
            client.holdNextSessionPage(with: gate)
            var returnedPage: SessionsPage?
            var failure: Error?
            let waiter = Task { @MainActor in
                if waiterCancelledBeforeStart { withUnsafeCurrentTask { $0?.cancel() } }
                await owner.refresh(key: key, allowsCancelledWaiter: waiterCancelledBeforeStart) {
                    do {
                        returnedPage = try await store.workspaceRuntimeSessionsPage(
                            projectID: project.id, runtimeProvider: runtime, cursor: nil,
                            limit: SessionStore.initialSessionPageLimit, restartFromFirst: true
                        )
                    } catch { failure = error }
                }
            }
            try await waitForRefreshUI("owned request did not start") { gate.hasStarted }
            waiter.cancel()
            if cancelsOwner { owner.cancelAll() }
            if changesHost {
                _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
                    endpoint: "http://other-host.local:8787", token: "test-token"
                ))
            }
            if changesPath {
                store.recentWorkspaces = [AgentWorkspace(project: AgentProject(
                    id: project.id, name: project.name, path: "/workspace/remapped"
                ))]
            }
            gate.release()
            await waiter.value
            if cancelsOwner || changesHost || changesPath {
                XCTAssertTrue(failure is CancellationError)
                XCTAssertNil(returnedPage)
                XCTAssertNil(store.sessionsByID[session.id])
                XCTAssertTrue(store.directoryScopedSessions(workspaceID: project.id, runtimeProvider: runtime).isEmpty)
            } else {
                XCTAssertNil(failure)
                XCTAssertEqual(returnedPage?.sessions.map(\.id), [session.id])
                XCTAssertNotNil(store.sessionsByID[session.id])
                XCTAssertEqual(store.directoryScopedSessions(workspaceID: project.id, runtimeProvider: runtime).map(\.id), [session.id])
            }
        }
    }

    func testRepeatedRefreshKeepsNewOwnerWhenOldRequestReturns() async throws {
        let owner = WorkspaceSessionRefreshOwner()
        let key = WorkspaceSessionPresentationKey(
            hostScope: makeIsolatedAppStore().activeHostScope,
            workspaceID: "repeat", workspacePath: "/workspace/repeat", runtimeProvider: "claude"
        )
        let oldGate = PullRefreshRequestGate()
        let newGate = PullRefreshRequestGate()
        defer { oldGate.release(); newGate.release(); owner.cancelAll() }
        var oldCancelled = false
        var newCancelled = false
        let oldWaiter = Task { @MainActor in
            await owner.refresh(key: key) {
                await oldGate.wait()
                oldCancelled = Task.isCancelled
            }
        }
        try await waitForRefreshUI { oldGate.hasStarted }
        let newWaiter = Task { @MainActor in
            await owner.refresh(key: key) {
                await newGate.wait()
                newCancelled = Task.isCancelled
            }
        }
        try await waitForRefreshUI { newGate.hasStarted }
        oldGate.release()
        await oldWaiter.value
        XCTAssertTrue(oldCancelled)
        // 旧 owner 的迟到清理不能移除新任务，否则导航取消将失效。
        owner.cancelAll()
        newGate.release()
        await newWaiter.value
        XCTAssertTrue(newCancelled)
    }

    private func assertPullRefresh(runtimeProvider: String) async throws {
        let appStore = makeIsolatedAppStore()
        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://workspace-refresh.local:8787",
            token: "pull-refresh-token"
        ))
        let project = AgentProject(id: "pull-refresh", name: "pull-refresh", path: "/workspace/pull-refresh")
        let workspace = AgentWorkspace(
            id: project.id, name: project.name, path: project.path,
            rootProjectID: project.id, rootProjectName: project.name,
            rootProjectPath: project.path, lastOpenedAt: Date()
        )
        let initialSession = AgentSession(
            id: "initial-session", projectID: project.id, project: project.name,
            dir: project.path, title: "刷新前会话", status: "history",
            source: runtimeProvider, runtimeProvider: runtimeProvider, resumeID: nil, createdAt: Date(), updatedAt: Date()
        )
        let refreshedSession = AgentSession(
            id: "refreshed-session", projectID: project.id, project: project.name,
            dir: project.path, title: "下拉后出现", status: "history",
            source: runtimeProvider, runtimeProvider: runtimeProvider, resumeID: nil, createdAt: Date(), updatedAt: Date()
        )
        let gitProbe = PullRefreshGitProbe()
        defer { print("PullRefreshGitTrace runtime=\(runtimeProvider) \(gitProbe.trace)") }
        let gitSummary = try JSONDecoder().decode(
            GitStatusResponse.self,
            from: Data("{\"path\":\"/workspace/pull-refresh\",\"is_repository\":true,\"branch\":\"initial\",\"files\":[]}".utf8)
        )
        let client = PullRefreshClient(
            projects: [project],
            initialPage: SessionsPage(sessions: [initialSession]),
            gitProbe: gitProbe,
            gitSummary: gitSummary
        )
        let store = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: makeRecentWorkspaceStore(workspaces: [workspace], endpoint: appStore.endpoint),
            clientFactory: { client }
        )
        store.reloadRecentWorkspaces()
        try await store.refreshWorkspaceCatalog()
        let workspacePath = try XCTUnwrap(store.sidebarProjects.first?.path)
        let themeSuite = "WorkspacePullRefreshTests.Theme.\(UUID().uuidString)"
        let themeDefaults = try XCTUnwrap(UserDefaults(suiteName: themeSuite))
        defer { themeDefaults.removePersistentDomain(forName: themeSuite) }
        let catalogProbe = PullRefreshCatalogProbe()
        let view = WorkspaceRootView(
            selectedSessionRuntime: .constant(.stored(runtimeProvider)), onStartSession: { _, _ in },
            embedsNavigationStack: false, initialWorkspaceID: project.id,
            onCatalogRefreshEvent: catalogProbe.record
        )
        .environmentObject(appStore)
        .environmentObject(store)
        .environmentObject(ThemeStore(defaults: themeDefaults))
        let viewObservation = PullRefreshViewObservation()
        let host = UIHostingController(rootView: PullRefreshObservedView(
            appStore: appStore, sessionStore: store, workspacePath: workspacePath,
            observation: viewObservation, content: view
        ))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 744, height: 1_133)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }
        host.view.frame = window.bounds

        // 首屏稳定：会话与目录已提交，刷新控件已挂上；按 D5 不再批量触发 Git 摘要探测。
        try await waitForRefreshUI(
            "首屏未稳定：sessions=\(store.sessionsByID.keys.sorted())"
                + " inFlight=\(store.sessionListFirstPageInFlightByKey.count)"
                + " refreshControl=\(findRefreshControl(in: host.view) != nil)"
        ) {
            host.view.layoutIfNeeded()
            return store.sessionsByID[initialSession.id] != nil
                && store.sessionsByID[refreshedSession.id] == nil
                && catalogProbe.hasCompleted("initial")
                && store.sessionListFirstPageInFlightByKey.isEmpty
                && findRefreshControl(in: host.view) != nil
        }
        let sessionRequestCountBeforePull = client.sessionPageCallCount
        let projectRequestCountBeforePull = client.projectsCallCount
        XCTAssertEqual(gitProbe.requestCount, 0, "D5：进入工作区 Tab 不得批量请求 Git 摘要")

        let sessionGate = PullRefreshRequestGate()
        gitProbe.phase = "pull"
        let manualCatalogGate = PullRefreshRequestGate()
        defer {
            sessionGate.release()
            manualCatalogGate.release()
        }
        let manualProject = AgentProject(id: project.id, name: "manual-catalog", path: project.path)
        client.holdNextSessionPage(with: sessionGate)
        client.holdNextProjects(with: manualCatalogGate, returning: [manualProject])
        // 即使摘要时间戳已过期，下拉也不应请求 Git 摘要；
        // workspaceGitSummaryUpdatedAtByPath 已去 @Published 且 SessionStore 不再转发 Git 变更，
        // 写入该时间戳不会触发 SwiftUI 视图重建或取消下拉手势。
        store.workspaceGitSummaryUpdatedAtByPath[workspacePath] = .distantPast
        client.publish(SessionsPage(sessions: [refreshedSession, initialSession]))
        let refreshControl = try XCTUnwrap(findRefreshControl(in: host.view))
        try triggerPullRefresh(refreshControl)

        try await waitForRefreshUI(
            "下拉未开始会话请求：sessions=\(client.sessionPageCallCount)/\(sessionRequestCountBeforePull)"
                + " projects=\(client.projectsCallCount)/\(projectRequestCountBeforePull)"
                + " refreshing=\(refreshControl.isRefreshing)"
                + " sameControl=\(findRefreshControl(in: host.view) === refreshControl)"
                + " window=\(refreshControl.window != nil)"
                + " targets=\(refreshControl.allTargets.count)"
                + " events=\(refreshControl.allControlEvents.rawValue)"
        ) {
            sessionGate.hasStarted
        }
        // 会话合并由 Store 侧用例覆盖；这里确认 UI 发起请求并等待它结束。
        XCTAssertGreaterThan(client.sessionPageCallCount, sessionRequestCountBeforePull, "下拉应发出会话请求")
        XCTAssertTrue(refreshControl.isRefreshing, "会话请求尚未返回时，下拉指示器不能结束")
        sessionGate.release()
        try await waitForRefreshUI(
            "下拉指示器未结束：sessionPageCallCount=\(client.sessionPageCallCount)"
                + " projectsCallCount=\(client.projectsCallCount)"
        ) {
            sessionGate.hasCompleted
                && store.sessionListFirstPageInFlightByKey.isEmpty
                && !refreshControl.isRefreshing
        }
        XCTAssertNotNil(store.sessionsByID[refreshedSession.id], "新会话必须提交 canonical Store")
        XCTAssertTrue(store.directoryScopedSessions(
            workspaceID: project.id, runtimeProvider: runtimeProvider
        ).contains { $0.id == refreshedSession.id }, "新会话必须进入当前 Runtime 的目录列表")
        // 目录同步是下拉的附属工作，退到指示器之后仍然要跑；Git 摘要则一次都不能发。
        try await waitForRefreshUI(
            "下拉未触发后台目录同步：projectsCallCount=\(client.projectsCallCount)"
        ) {
            manualCatalogGate.hasStarted
        }
        XCTAssertGreaterThan(client.projectsCallCount, projectRequestCountBeforePull)
        XCTAssertFalse(refreshControl.isRefreshing, "后台目录请求不能延长下拉指示器")
        manualCatalogGate.release()
        try await waitForRefreshUI("后台目录响应未提交") {
            manualCatalogGate.hasCompleted && store.projects == [manualProject]
        }
        XCTAssertEqual(
            gitProbe.requestCount,
            0,
            "D5：下拉不得请求工作区 Git 摘要"
        )

        let foregroundCatalogGate = PullRefreshRequestGate()
        gitProbe.phase = "foreground-expired"
        catalogProbe.phase = "foreground-expired"
        defer { foregroundCatalogGate.release() }
        let foregroundProject = AgentProject(id: project.id, name: "foreground-catalog", path: project.path)
        client.holdNextProjects(with: foregroundCatalogGate, returning: [foregroundProject])
        store.workspaceGitSummaryUpdatedAtByPath[workspacePath] = .distantPast
        appStore.suspendCredentialsForBackground()
        XCTAssertTrue(appStore.isCredentialMemorySuspended)
        try await waitForRefreshUI("SwiftUI 未观察到后台凭据挂起") {
            viewObservation.isSuspended == true
        }
        XCTAssertFalse(foregroundCatalogGate.hasStarted, "凭据挂起期间不应刷新目录")
        try await appStore.restoreCredentialsForForeground()
        try await waitForRefreshUI("恢复前台未触发目录同步") {
            foregroundCatalogGate.hasStarted
        }
        foregroundCatalogGate.release()
        try await waitForRefreshUI("恢复前台目录同步未结束") {
            foregroundCatalogGate.hasCompleted && store.projects == [foregroundProject]
                && viewObservation.isSuspended == false
                && catalogProbe.hasCompleted("foreground-expired")
        }
        XCTAssertEqual(
            gitProbe.requestCount,
            0,
            "D5：即使 TTL 已过期，前台恢复目录同步也不再批量请求工作区 Git 摘要：\(gitProbe.trace)"
        )
    }

}

@MainActor
private final class PullRefreshCatalogProbe {
    var phase = "initial"
    private var phases: [UUID: String] = [:]
    private var completedPhases: Set<String> = []

    func record(_ id: UUID, _ finished: Bool) {
        if finished, let phase = phases.removeValue(forKey: id) {
            completedPhases.insert(phase)
        } else if !finished {
            phases[id] = phase
        }
    }

    func hasCompleted(_ phase: String) -> Bool {
        completedPhases.contains(phase) && phases.isEmpty
    }
}

@MainActor
private final class PullRefreshViewObservation {
    var isSuspended: Bool?
    var gitSummaryUpdatedAt: Date?
}

@MainActor
private struct PullRefreshObservedView<Content: View>: View {
    @ObservedObject var appStore: AppStore
    @ObservedObject var sessionStore: SessionStore
    let workspacePath: String
    let observation: PullRefreshViewObservation
    let content: Content

    var body: some View {
        let suspended = appStore.isCredentialMemorySuspended
        let gitSummaryUpdatedAt = sessionStore.workspaceGitSummaryUpdatedAtByPath[workspacePath]
        content.task(id: suspended) {
            // 等视图树提交这一状态后才恢复，避免 true → false 被同一次更新合并。
            observation.isSuspended = suspended
        }
        .task(id: gitSummaryUpdatedAt) {
            observation.gitSummaryUpdatedAt = gitSummaryUpdatedAt
        }
    }
}

private final class PullRefreshRequestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var started = false
    private var completed = false
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    var hasStarted: Bool { lock.withLock { started } }
    var hasCompleted: Bool { lock.withLock { completed } }

    func wait() async {
        await withCheckedContinuation { continuation in
            let alreadyReleased = lock.withLock {
                started = true
                guard !released else { return true }
                self.continuation = continuation
                return false
            }
            if alreadyReleased { continuation.resume() }
        }
    }

    func complete() { lock.withLock { completed = true } }

    func release() {
        let pending = lock.withLock {
            released = true
            let pending = continuation
            continuation = nil
            return pending
        }
        pending?.resume()
    }
}

/// Git 摘要在这个用例里只需要计数：下拉路径一次都不该碰它。
private final class PullRefreshGitProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0
    private var phaseStorage = "initial"
    private var events: [String] = []

    var phase: String {
        get { lock.withLock { phaseStorage } }
        set { lock.withLock { phaseStorage = newValue } }
    }
    var trace: String { lock.withLock { events.joined(separator: "; ") } }

    var requestCount: Int { lock.withLock { storage } }

    func begin() -> Int {
        lock.withLock {
            storage += 1
            events.append("\(storage):\(phaseStorage) start cancelled=\(Task.isCancelled)")
            return storage
        }
    }

    func finish(_ id: Int) {
        lock.withLock {
            events.append("\(id):\(phaseStorage) return cancelled=\(Task.isCancelled)")
        }
    }
}

private final class PullRefreshClient: SessionStoreAPIClient {
    private var projectsResult: [AgentProject]
    private let gitProbe: PullRefreshGitProbe
    private let gitSummary: GitStatusResponse
    private let lock = NSLock()
    private var projectsCallCountStorage = 0
    private var sessionPageCallCountStorage = 0
    private var runtimeChannelProbeCallCountStorage = 0
    private var failingRuntimeChannelProvidersStorage: Set<String> = []
    private var nextSessionGate: PullRefreshRequestGate?
    private var nextProjectsGate: PullRefreshRequestGate?
    // 首屏期间 Store 会经由 bootstrap、fastIndexed 和 authoritative 等多条路径请求会话，
    // 次数并不确定。按调用序号发页会让“哪一页被谁消费”取决于时序，用例必然飘；
    // 这里改由测试显式切换当前页，任意次数的请求都得到同一份确定结果。
    private var currentPageStorage: SessionsPage

    var projectsCallCount: Int {
        lock.withLock { projectsCallCountStorage }
    }

    var sessionPageCallCount: Int {
        lock.withLock { sessionPageCallCountStorage }
    }

    var runtimeChannelProbeCallCount: Int {
        lock.withLock { runtimeChannelProbeCallCountStorage }
    }

    init(
        projects: [AgentProject],
        initialPage: SessionsPage,
        gitProbe: PullRefreshGitProbe,
        gitSummary: GitStatusResponse
    ) {
        projectsResult = projects
        currentPageStorage = initialPage
        self.gitProbe = gitProbe
        self.gitSummary = gitSummary
    }

    /// 切换到下拉之后应当返回的结果。切换之后的每一次请求都返回它。
    func publish(_ page: SessionsPage) {
        lock.withLock { currentPageStorage = page }
    }

    func holdNextSessionPage(with gate: PullRefreshRequestGate) {
        lock.withLock { nextSessionGate = gate }
    }

    func holdNextProjects(with gate: PullRefreshRequestGate, returning projects: [AgentProject]) {
        lock.withLock {
            nextProjectsGate = gate
            projectsResult = projects
        }
    }

    func setFailingRuntimeChannelProviders(_ providers: Set<String>) {
        lock.withLock { failingRuntimeChannelProvidersStorage = providers }
    }

    func runtimeChannelAvailable(runtimeProvider: String) async throws -> Bool {
        let shouldFail = lock.withLock {
            runtimeChannelProbeCallCountStorage += 1
            return failingRuntimeChannelProvidersStorage.contains(runtimeProvider)
        }
        if shouldFail {
            throw URLError(.cannotConnectToHost)
        }
        return runtimeProvider == "codex" || runtimeProvider == "claude"
            || (runtimeProvider == "agy" && lock.withLock { currentPageStorage.sessions.first?.runtimeProvider == "agy" })
    }

    func projects() async throws -> [AgentProject] {
        let (gate, result) = lock.withLock {
            projectsCallCountStorage += 1
            let gate = nextProjectsGate
            nextProjectsGate = nil
            return (gate, projectsResult)
        }
        await gate?.wait()
        gate?.complete()
        return result
    }

    func sessions(projectID: String?, cursor: String?, limit: Int?) async throws -> [AgentSession] {
        try await sessionsPage(projectID: projectID, cursor: cursor, limit: limit).sessions
    }

    func sessionsPage(projectID: String?, cursor: String?, limit: Int?) async throws -> SessionsPage {
        let (gate, result) = lock.withLock {
            sessionPageCallCountStorage += 1
            let gate = nextSessionGate
            nextSessionGate = nil
            return (gate, currentPageStorage)
        }
        await gate?.wait()
        gate?.complete()
        return result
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

    func messages(sessionID: String, before: String?, limit: Int?) async throws -> [CodexHistoryMessage] {
        []
    }

    func gitStatus(path: String) async throws -> GitStatusResponse {
        let id = gitProbe.begin()
        defer { gitProbe.finish(id) }
        return gitSummary
    }
}

@MainActor
private func findRefreshControl(in view: UIView) -> UIRefreshControl? {
    if let scroll = view as? UIScrollView, let control = scroll.refreshControl { return control }
    for child in view.subviews {
        if let control = findRefreshControl(in: child) { return control }
    }
    return nil
}

@MainActor
private func triggerPullRefresh(_ refreshControl: UIRefreshControl) throws {
    _ = try XCTUnwrap(refreshControl.superview as? UIScrollView)
    // 程序化刷新只需开始指示器并发送已注册事件，不伪造缺少真实手势的滚动状态。
    refreshControl.beginRefreshing()
    refreshControl.sendActions(for: .valueChanged)
}

@MainActor
private func waitForRefreshUI(
    _ context: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: () -> Bool
) async throws {
    // 这个用例要等 SwiftUI 完成整页布局、挂上 UIRefreshControl，再跑完目录、Git 和
    // 会话几轮任务。CI 与满负载本机的调度会停摆到秒级，5 秒上限会把负载当成回归。
    // 轮询在条件满足时立即返回，放宽上限只影响真正失败时的等待时间。
    let deadline = Date().addingTimeInterval(20)
    while !condition() {
        guard Date() < deadline else {
            let detail = context()
            XCTFail(
                detail.isEmpty
                    ? "刷新界面未在 20 秒内达到预期状态"
                    : "刷新界面未在 20 秒内达到预期状态：\(detail)",
                file: file,
                line: line
            )
            throw URLError(.timedOut)
        }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
}

extension WorkspacePullRefreshTests: HostedAccessibilityQuerying {
    func testReturningToCachedAgyAfterMixedRecoveryReplacesTheOldError() async throws {
        try await checkAgyFilterRecovery(.uncachedMixed)
    }

    func testFailureOnSingleAgyIsVisibleWhenReturningToCachedMixedPage() async throws {
        try await checkAgyFilterRecovery(.failInSingle)
    }

    func testFailureOnMixedPageIsVisibleWhenReturningToCachedAgy() async throws {
        try await checkAgyFilterRecovery(.failInMixed)
    }

    // 下拉回调在切换前后读取同一个绑定，与实际点击筛选时一致。
    private final class AgyListFilter: ObservableObject {
        @Published var scope = WorkspaceSessionBrowseScope.single(.agy)
    }

    private struct AgyFilterWorkspace: View {
        @ObservedObject var filter: AgyListFilter
        let projectID: String

        var body: some View {
            WorkspaceRootView(
                browseScope: $filter.scope, preferredRuntime: .agy, onStartSession: { _, _ in },
                embedsNavigationStack: false, initialWorkspaceID: projectID
            )
        }
    }

    private enum CachedFilterScenario { case uncachedMixed, failInSingle, failInMixed }

    private func checkAgyFilterRecovery(_ scenario: CachedFilterScenario) async throws {
        let app = makeIsolatedAppStore()
        _ = try await app.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "https://desktop.invalid", token: UUID().uuidString
        ))
        let project = AgentProject(id: "mixed", name: "Mixed", path: "/workspace/mixed")
        func row(_ name: String, runtime: String = "agy") -> AgentSession {
            AgentSession(
                id: name, projectID: project.id, project: project.name, dir: project.path, title: name,
                status: "history", source: runtime, runtimeProvider: runtime, resumeID: nil,
                createdAt: Date(), updatedAt: Date()
            )
        }
        let first = row("cached")
        let recovered = row("fresh")
        let verified = row("verified")
        let other = row("other", runtime: "claude")
        let client = MockSessionStoreClient(
            projects: [project], sessions: [],
            runtimeChannelAvailability: ["claude": true, "agy": true]
        )
        client.workspacePageHandler = { _, runtime in SessionsPage(sessions: [runtime == "agy" ? first : other]) }
        let recent = makeRecentWorkspaceStore(workspaces: [], endpoint: app.endpoint)
        recent.save([AgentWorkspace(project: project, lastOpenedAt: Date())], profileID: app.notificationRoutingProfileID)
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { client }
        )
        store.reloadRecentWorkspaces()
        try await store.refreshWorkspaceCatalog()
        XCTAssertEqual(store.sidebarProjects.map(\.id), [project.id])
        store.availableRuntimeProviders = ["agy", "claude"]
        let suite = "AgyMixedRecovery.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(
            WorkspaceSessionRuntimeChoice.encodeEnabledRuntimes([.agy, .claude]),
            forKey: WorkspaceSessionRuntimeChoice.enabledRuntimesPreferenceKey
        )
        let theme = ThemeStore(defaults: defaults)
        let filter = AgyListFilter()
        let host = UIHostingController(rootView: AgyFilterWorkspace(filter: filter, projectID: project.id)
            // 这些断言读取 SwiftUI 行标识，不能依赖模拟器是否已有辅助功能客户端连接。
            .environment(\.accessibilityEnabled, true)
            .environmentObject(app)
            .environmentObject(store)
            .environmentObject(theme)
            .environment(\.compactWorkspaceWidth, 744)
            .transaction { $0.disablesAnimations = true }
            .defaultAppStorage(defaults))
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = try XCTUnwrap(scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let bounds = CGRect(x: 0, y: 0, width: 744, height: 1_133)
        window.frame = bounds
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        host.view.frame = bounds
        func shows(_ identifier: String) -> Bool {
            findAccessibilityElement(identifier: identifier, in: host.view) != nil
        }
        // 筛选会切换两棵懒加载列表。先让窗口和列表完成布局，再连续核对同一幅画面，
        // 避免上一帧的行刚出现就切走，此时刷新回调可能还未挂到新列表。
        func waitForFilter(
            _ context: @autoclosure () -> String,
            file: StaticString = #filePath, line: UInt = #line,
            _ condition: () -> Bool
        ) async throws {
            let start = ContinuousClock.now
            var stableSince: ContinuousClock.Instant?
            var reflowUntil: ContinuousClock.Instant?
            try await waitForRefreshUI(context(), file: file, line: line) {
                let reflow = reflowUntil.map { ContinuousClock.now < $0 } ?? false
                let frame = reflow ? bounds.insetBy(dx: 8, dy: 0) : bounds
                if window.frame != frame { window.frame = frame }
                if host.view.frame != frame { host.view.frame = frame }
                window.setNeedsLayout()
                window.layoutIfNeeded()
                host.view.setNeedsLayout()
                host.view.layoutIfNeeded()
                guard !reflow else { return false }
                guard condition() else {
                    stableSince = nil
                    // 未连接辅助功能客户端时，回到缓存页的内层滚动视图可能已经显示行，
                    // 却没有发布对应节点。仅让宿主重排一次，恢复原尺寸后再按原条件检查。
                    if reflowUntil == nil, ContinuousClock.now - start >= .milliseconds(500) {
                        reflowUntil = ContinuousClock.now.advanced(by: .milliseconds(150))
                    }
                    return false
                }
                let now = ContinuousClock.now
                guard let start = stableSince else {
                    stableSince = now
                    return false
                }
                return now - start >= .milliseconds(150)
            }
        }
        let banner = "workspace.runtimeDiagnosticBanner"
        func detail(_ stage: String) -> String {
            let reads = client.requestedWorkspaceRuntimes
            let title = ["cached", "fresh", "other", "verified"].map { store.sessionsByID[$0] != nil }
            let rows = ["cached", "fresh", "other", "verified"].map { shows("workspace.session.\($0)") }
            return "\(stage) · 配置 \(app.isConfigured) · 目录 \(store.sidebarProjects.count) "
                + "请求 AGY \(reads.filter { $0 == "agy" }.count) 其他 \(reads.filter { $0 != "agy" }.count) "
                + "索引 \(title) 可见 \(rows) 提示 \(shows(banner)) 诊断 \(app.currentAgyListError != nil) 控件 \(findRefreshControl(in: host.view) != nil)"
        }
        try await waitForFilter(detail("AGY 首屏未完成")) {
            store.sessionsByID[first.id] != nil && findRefreshControl(in: host.view) != nil && shows("workspace.session.cached")
        }
        let partial = "workspace.mergedPartialNoticeBanner"
        if scenario == .failInSingle {
            filter.scope = .all
            try await waitForFilter(detail("预热全部页")) {
                shows("workspace.session.cached") && shows("workspace.session.other") && !shows(partial)
            }
            filter.scope = .single(.agy)
            try await waitForFilter(detail("回到 AGY 首屏")) {
                shows("workspace.session.cached") && !shows("workspace.session.other")
                    && !shows(banner) && findRefreshControl(in: host.view) != nil
            }
        }
        client.workspacePageHandler = { _, runtime in
            if runtime == "agy" {
                throw CodexAppServerConnectionError.appServer(CodexAppServerError(
                    code: -32081, message: "adapter error", data: .object(["code": .string("AGY_ADAPTER_START_FAILED")])
                ))
            }
            return SessionsPage(sessions: [other])
        }
        if scenario == .failInMixed {
            filter.scope = .all
            try await waitForFilter(detail("全部页首次加载失败后显示局部诊断")) {
                shows("workspace.session.other") && shows(partial) && app.currentAgyListError != nil
            }
            let before = client.requestedWorkspaceRuntimes.count
            filter.scope = .single(.agy)
            try await waitForFilter(detail("切回已有缓存的 AGY 时仍应显示当前故障")) {
                shows("workspace.session.cached") && shows(banner) && !shows("workspace.session.other")
            }
            XCTAssertEqual(client.requestedWorkspaceRuntimes.count, before)
            return
        }
        try triggerPullRefresh(try XCTUnwrap(findRefreshControl(in: host.view)))
        try await waitForFilter(detail("手动刷新失败后应保留首屏和诊断")) { shows(banner) && shows("workspace.session.cached") }
        if scenario == .failInSingle {
            let before = client.requestedWorkspaceRuntimes.count
            filter.scope = .all
            try await waitForFilter(detail("全部页缓存掩盖了 AGY 的连接错误")) {
                shows("workspace.session.cached") && shows("workspace.session.other") && shows(partial)
            }
            XCTAssertEqual(client.requestedWorkspaceRuntimes.count, before)
            filter.scope = .single(.agy)
            try await waitForFilter(detail("回到仍不可用的 AGY")) {
                shows(banner) && !shows("workspace.session.other") && findRefreshControl(in: host.view) != nil
            }
            client.workspacePageHandler = { _, runtime in SessionsPage(sessions: [runtime == "agy" ? verified : other]) }
            try triggerPullRefresh(try XCTUnwrap(findRefreshControl(in: host.view)))
            try await waitForFilter(detail("单助手手动恢复")) {
                shows("workspace.session.verified") && !shows(banner)
            }
            filter.scope = .all
            try await waitForFilter(detail("单助手成功后全部页未恢复")) {
                shows("workspace.session.verified") && shows("workspace.session.other") && !shows(partial)
            }
            XCTAssertEqual(Array(client.requestedWorkspaceRuntimes.dropFirst(before)), ["agy"])
            return
        }
        client.workspacePageHandler = { _, runtime in SessionsPage(sessions: [runtime == "agy" ? recovered : other]) }
        filter.scope = .all
        try await waitForFilter(detail("全部列表应恢复两组会话")) {
            shows("workspace.session.fresh") && shows("workspace.session.other")
        }
        let before = client.requestedWorkspaceRuntimes.count
        client.workspacePageHandler = { _, runtime in SessionsPage(sessions: [runtime == "agy" ? verified : other]) }
        filter.scope = .single(.agy)
        try await waitForFilter(detail("回到单助手仍残留旧错误或未显示最新内容")) {
            shows("workspace.session.verified") && !shows(banner) && !shows("workspace.session.other")
        }
        let rereads = client.requestedWorkspaceRuntimes.dropFirst(before)
        XCTAssertEqual(Array(rereads), ["agy"])
    }
}
