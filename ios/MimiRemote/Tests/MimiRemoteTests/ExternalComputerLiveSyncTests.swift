import XCTest
@testable import MimiRemote

final class ExternalComputerLiveSyncTests: XCTestCase {
    private final class ObservedSessions: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [AgentSession] = []
        func append(_ session: AgentSession) {
            lock.lock()
            items.append(session)
            lock.unlock()
        }
        var last: AgentSession? {
            lock.lock()
            defer { lock.unlock() }
            return items.last
        }
    }

    // MARK: - 协议投影（Codex / AGY / Claude）

    func testProtocolProjectsCodexExternalBusyIdleAndReleasedWithoutActiveStatus() async throws {
        let project = AgentProject(id: "proj-codex", name: "Codex", path: "/workspace/codex")
        let transport = FakeCodexAppServerTransport()
        let config = makeDirectAppServerConfig(project: project)
        let runtime = CodexAppServerSessionRuntime(
            endpoint: "http://localhost:8787",
            token: "test-token",
            runtimeProvider: "codex",
            transportFactory: { transport },
            configProvider: { config }
        )
        let initial = makeSession(
            id: "codex-held-1",
            projectID: project.id,
            title: "Codex Held",
            status: "history",
            source: "codex",
            runtimeProvider: "codex"
        )
        await runtime.rememberForkedSession(initial)
        let observed = ObservedSessions()
        await runtime.setSessionIndexObserver { observed.append($0) }

        // 网关合成帧固定 status=notLoaded（绝不发 active），由 writerHeldElsewhere + externalActivity 区分 busy/idle。
        await runtime.handle(CodexAppServerNotification(method: "thread/status/changed", params: .object([
            "threadId": .string(initial.id),
            "status": .object(["type": .string("notLoaded")]),
            "writerHeldElsewhere": .bool(true),
            "externalActivity": .string("busy"),
            "transcriptRevision": .string("v1:1200:1791803200000"),
            "transcriptUpdatedAt": .int(1_791_803_200_000),
            "externalSyncReason": .string("transcript_growth"),
        ])))
        let busy = try XCTUnwrap(observed.last)
        XCTAssertEqual(busy.writerHeldElsewhere, true)
        XCTAssertEqual(busy.status, SessionStatus.history.rawValue)
        XCTAssertTrue(busy.isExternallyHeldOnComputer)
        XCTAssertTrue(busy.isExternallyRunningOnComputer)
        XCTAssertFalse(busy.isExternallyWaitingOnComputer)
        XCTAssertEqual(busy.externalSyncState?.transcriptRevision, "v1:1200:1791803200000")
        XCTAssertEqual(busy.externalSyncState?.lastSyncReason, .transcriptGrowth)
        XCTAssertEqual(busy.externalSyncState?.transcriptUpdatedAt, Date(timeIntervalSince1970: 1_791_803_200))
        let busyDisplay = busy.displayStatus(foregroundActivity: nil)
        XCTAssertEqual(busyDisplay.title, L10n.text("ui.running_on_computer"))
        XCTAssertTrue(busyDisplay.showsSpinner)

        // 静态占锁 idle：绝不假转圈。
        await runtime.handle(CodexAppServerNotification(method: "thread/status/changed", params: .object([
            "threadId": .string(initial.id),
            "status": .object(["type": .string("notLoaded")]),
            "writerHeldElsewhere": .bool(true),
            "externalActivity": .string("idle"),
            "externalSyncReason": .string("ownership"),
        ])))
        let idle = try XCTUnwrap(observed.last)
        XCTAssertEqual(idle.writerHeldElsewhere, true)
        XCTAssertFalse(idle.isExternallyRunningOnComputer)
        let idleDisplay = idle.displayStatus(foregroundActivity: nil)
        XCTAssertEqual(idleDisplay.title, L10n.text("ui.session_open_on_computer"))
        XCTAssertFalse(idleDisplay.showsSpinner)

        // 锁释放：标记 released 并清除占用。
        await runtime.handle(CodexAppServerNotification(method: "thread/status/changed", params: .object([
            "threadId": .string(initial.id),
            "status": .object(["type": .string("notLoaded")]),
            "writerHeldElsewhere": .bool(false),
            "externalActivity": .string("idle"),
            "externalSyncReason": .string("released"),
        ])))
        let released = try XCTUnwrap(observed.last)
        XCTAssertEqual(released.writerHeldElsewhere, false)
        XCTAssertFalse(released.isExternallyHeldOnComputer)
        XCTAssertEqual(released.externalSyncState?.lastSyncReason, .released)

        await runtime.shutdownForHostSwitch()
    }

    func testAgyOwnerStatusUpdatedAtSupportsEpochMillisecondsAndLegacyISOString() async throws {
        let project = AgentProject(id: "proj-agy", name: "AGY", path: "/workspace/agy")
        let transport = FakeCodexAppServerTransport()
        let config = makeDirectAppServerConfig(project: project)
        let runtime = CodexAppServerSessionRuntime(
            endpoint: "http://localhost:8787",
            token: "test-token",
            runtimeProvider: "agy",
            transportFactory: { transport },
            configProvider: { config }
        )
        let initial = makeSession(
            id: "agy-held-1",
            projectID: project.id,
            title: "AGY Held",
            status: "history",
            source: "agy",
            runtimeProvider: "agy"
        )
        await runtime.rememberForkedSession(initial)
        let observed = ObservedSessions()
        await runtime.setSessionIndexObserver { observed.append($0) }

        // 新协议：epoch 毫秒整数。
        await runtime.handle(CodexAppServerNotification(method: "thread/status/changed", params: .object([
            "threadId": .string(initial.id),
            "status": .object(["type": .string("active")]),
            "canAcceptDirectInput": .bool(false),
            "externalActivity": .string("busy"),
            "externalSyncReason": .string("ownership"),
            "claudeOwner": .object([
                "entrypoint": .string("antigravity"),
                "kind": .string("desktop"),
                "status": .string("busy"),
                "statusUpdatedAt": .int(1_791_803_198_629),
            ]),
        ])))
        let epochSession = try XCTUnwrap(observed.last)
        XCTAssertEqual(
            epochSession.claudeOwner?.statusUpdatedAt,
            Date(timeIntervalSince1970: 1_791_803_198.629)
        )
        XCTAssertTrue(epochSession.isExternallyRunningOnComputer)

        // 旧 AGY 主机：ISO-8601 字符串仍可解析。
        await runtime.handle(CodexAppServerNotification(method: "thread/status/changed", params: .object([
            "threadId": .string(initial.id),
            "status": .object(["type": .string("active")]),
            "canAcceptDirectInput": .bool(false),
            "claudeOwner": .object([
                "entrypoint": .string("antigravity"),
                "kind": .string("desktop"),
                "status": .string("busy"),
                "statusUpdatedAt": .string("2026-12-04T08:00:00.500Z"),
            ]),
        ])))
        let isoSession = try XCTUnwrap(observed.last)
        let expectedISO = ISO8601DateFormatter.fractionalSecondsTestFormatter.date(from: "2026-12-04T08:00:00.500Z")
        XCTAssertEqual(isoSession.claudeOwner?.statusUpdatedAt, expectedISO)

        await runtime.shutdownForHostSwitch()
    }

    // MARK: - 状态分层与尾部动效

    @MainActor
    func testConversationReadinessAndLiveStatusLayeringAcrossAgyClaudeAndCodex() throws {
        for language in [AppLanguage.simplifiedChinese, .english] {
            XCTAssertNotEqual(
                L10n.text("ui.live_status_computer_running_auto_sync", language: language),
                "ui.live_status_computer_running_auto_sync"
            )
        }

        let (store, _, _) = makeTestStore()
        let now = Date(timeIntervalSince1970: 2_000)

        // 1. Codex 外部正在写入（即使曾因单 writer 冲突导致 webSocketStatus == .failed，也不能误报连接失败）。
        var codexBusy = makeSession(
            id: "codex-busy",
            projectID: "proj-1",
            title: "Codex Busy",
            status: "history",
            source: "codex",
            runtimeProvider: "codex"
        )
        codexBusy.writerHeldElsewhere = true
        codexBusy.externalSyncState = ExternalSessionSyncState(
            activity: .busy,
            transcriptRevision: "v1:400:2000000",
            transcriptUpdatedAt: now,
            lastSyncReason: .transcriptGrowth
        )
        store.upsert(codexBusy)
        store.setSelectedSessionID(codexBusy.id)
        store.setActiveWriterConflict(true, sessionID: codexBusy.id)
        store.webSocketStatusLease = HostSessionLease(
            hostScope: store.appStore.activeHostScope,
            sessionID: codexBusy.id
        )
        store.setWebSocketStatus(.failed("already has an active writer"))

        let codexReadiness = store.conversationReadiness(for: codexBusy)
        XCTAssertEqual(codexReadiness, .observingComputerRunning)
        XCTAssertTrue(codexReadiness.animates)
        XCTAssertFalse(codexReadiness.isWarning)

        let editActivity = ConversationMessage(
            turnID: "turn-2",
            role: .system,
            kind: .fileChangeSummary,
            content: "",
            activityPayload: ConversationActivityPayload(
                category: .editFile,
                displayTitle: "Edit App.swift",
                status: "inProgress"
            )
        )
        let codexLive = try XCTUnwrap(ConversationLiveStatus.make(
            session: codexBusy,
            messages: [ConversationMessage(role: .user, content: "fix bug"), editActivity],
            foregroundActivity: nil,
            runtimeActivity: nil,
            tokenCounter: nil,
            readiness: codexReadiness
        ))
        XCTAssertTrue(codexLive.animates)
        XCTAssertFalse(codexLive.isWarning(at: now))
        XCTAssertEqual(
            codexLive.text(at: now),
            "\(L10n.text("ui.live_status_computer_running_auto_sync")) · \(L10n.text("ui.live_status_editing_files"))"
        )

        // 无进行中工具时仅展示基础自动同步文案。
        let codexBase = try XCTUnwrap(ConversationLiveStatus.make(
            session: codexBusy,
            messages: [ConversationMessage(role: .user, content: "fix bug")],
            foregroundActivity: nil,
            runtimeActivity: nil,
            tokenCounter: nil,
            readiness: codexReadiness
        ))
        XCTAssertEqual(codexBase.text(at: now), L10n.text("ui.live_status_computer_running_auto_sync"))

        // 2. Claude/AGY 电脑端等待审批：停止旋转 + 警告提醒态。
        var claudeWaiting = makeSession(
            id: "claude-waiting",
            projectID: "proj-1",
            title: "Claude Waiting",
            status: "running",
            source: "claude",
            runtimeProvider: "claude"
        )
        claudeWaiting.canAcceptDirectInput = false
        claudeWaiting.claudeOwner = ClaudeSessionOwner(
            entrypoint: "cli",
            kind: "interactive",
            status: "waiting",
            pid: 1001,
            waitingKind: .permission
        )
        store.upsert(claudeWaiting)
        let waitingReadiness = store.conversationReadiness(for: claudeWaiting)
        XCTAssertEqual(waitingReadiness, .observingComputerWaiting(.permission))
        XCTAssertFalse(waitingReadiness.animates)
        XCTAssertTrue(waitingReadiness.isWarning)
        let waitingLive = try XCTUnwrap(ConversationLiveStatus.make(
            session: claudeWaiting,
            messages: [],
            foregroundActivity: nil,
            runtimeActivity: nil,
            tokenCounter: nil,
            readiness: waitingReadiness
        ))
        XCTAssertFalse(waitingLive.animates)
        XCTAssertTrue(waitingLive.isWarning(at: now))
        XCTAssertEqual(waitingLive.text(at: now), ClaudeSessionOwner.WaitingKind.permission.title)

        // 3. 电脑端空闲占用（Claude 与 Codex）：绝不显示尾部运行状态与动画。
        var claudeIdle = claudeWaiting
        claudeIdle.status = "history"
        claudeIdle.claudeOwner = ClaudeSessionOwner(entrypoint: "claude-desktop", kind: "interactive", status: "idle", pid: 1001)
        XCTAssertEqual(store.conversationReadiness(for: claudeIdle), .observing)
        XCTAssertNil(ConversationLiveStatus.make(
            session: claudeIdle,
            messages: [],
            foregroundActivity: nil,
            runtimeActivity: nil,
            tokenCounter: nil,
            readiness: .observing
        ))

        var codexIdle = codexBusy
        codexIdle.externalSyncState = ExternalSessionSyncState(activity: .idle)
        XCTAssertEqual(store.conversationReadiness(for: codexIdle), .observing)
        XCTAssertNil(ConversationLiveStatus.make(
            session: codexIdle,
            messages: [],
            foregroundActivity: nil,
            runtimeActivity: nil,
            tokenCounter: nil,
            readiness: .observing
        ))
    }

    // MARK: - 增量合并与智能吸底 / 展开态保留

    @MainActor
    func testIncrementalMergePreservesEarlierTurnsUUIDsAndSmartScrollBehavior() async throws {
        let conversationStore = ConversationStore()
        conversationStore.activate(profileID: "profile-1")
        let sessionID = "sync-merge-1"

        let turn1User = CodexHistoryMessage(
            id: "t1-u1", role: "user", content: "第一轮问题",
            createdAt: Date(timeIntervalSince1970: 100), turnID: "turn-1", itemID: "u1"
        )
        let turn1Assistant = CodexHistoryMessage(
            id: "t1-a1", role: "assistant", content: "第一轮回答",
            createdAt: Date(timeIntervalSince1970: 110), turnID: "turn-1", itemID: "a1"
        )
        let turn2User = CodexHistoryMessage(
            id: "t2-u1", role: "user", content: "第二轮问题",
            createdAt: Date(timeIntervalSince1970: 200), turnID: "turn-2", itemID: "u2"
        )
        let turn2ToolInProgress = CodexHistoryMessage(
            id: "t2-cmd1", role: "system", kind: .commandSummary, content: "swift test",
            activityPayload: ConversationActivityPayload(
                category: .runCommand, displayTitle: "swift test", status: "inProgress"
            ),
            createdAt: Date(timeIntervalSince1970: 205), turnID: "turn-2", itemID: "cmd-1"
        )
        conversationStore.replaceHistorySnapshot(
            [turn1User, turn1Assistant, turn2User, turn2ToolInProgress],
            sessionID: sessionID
        )
        let beforeMessages = conversationStore.messages(for: sessionID)
        let beforeSource = conversationStore.timelineSource(for: sessionID)
        let originalToolUUID = try XCTUnwrap(beforeMessages.last?.id)

        // 增量只传最新一轮（turn-2），工具完成并出现新回复。
        let turn2ToolCompleted = CodexHistoryMessage(
            id: "t2-cmd1", role: "system", kind: .commandSummary, content: "swift test",
            activityPayload: ConversationActivityPayload(
                category: .runCommand, displayTitle: "swift test", status: "completed"
            ),
            createdAt: Date(timeIntervalSince1970: 205), updatedAt: Date(timeIntervalSince1970: 215),
            turnID: "turn-2", itemID: "cmd-1"
        )
        let turn2Assistant = CodexHistoryMessage(
            id: "t2-a1", role: "assistant", content: "测试全部通过。",
            createdAt: Date(timeIntervalSince1970: 220), turnID: "turn-2", itemID: "a2"
        )
        let didMutate = conversationStore.mergeExternalLiveTurnSnapshot(
            [turn2User, turn2ToolCompleted, turn2Assistant],
            sessionID: sessionID
        )
        XCTAssertTrue(didMutate)

        let afterMessages = conversationStore.messages(for: sessionID)
        XCTAssertEqual(afterMessages.count, 5, "不能丢掉更早的 turn-1 历史")
        XCTAssertEqual(afterMessages[0].content, "第一轮问题")
        XCTAssertEqual(afterMessages[3].id, originalToolUUID, "过程卡 UUID 保持不变，已展开卡片不会折叠重置")
        XCTAssertEqual(afterMessages[3].activityPayload?.status, "completed")
        XCTAssertEqual(afterMessages[4].content, "测试全部通过。")

        let afterSource = conversationStore.timelineSource(for: sessionID)
        let reasons = afterSource.versions.changes(since: beforeSource.versions)
        XCTAssertTrue(reasons.contains(.live), "旁观增量同步以 .live 原因发布，支持智能吸底与尾行局部重投")
        XCTAssertFalse(reasons.contains(.historyReplacement), "不能触发全量历史替换")

        // 验证智能吸底 vs 上翻阅读历史不强行拉回：
        let cache = ConversationTimelineItemCache()
        let initialSnapshot = cache.snapshot(
            from: beforeSource,
            provider: .claude,
            showsDetailedTranscript: false,
            expandedProcessMessageIDs: [],
            collapsedProcessMessageIDs: [],
            activeTurn: ConversationTimelineActiveTurn(id: "turn-2")
        )
        let nextSnapshot = cache.snapshot(
            from: afterSource,
            provider: .claude,
            showsDetailedTranscript: false,
            expandedProcessMessageIDs: [],
            collapsedProcessMessageIDs: [],
            activeTurn: nil
        )
        XCTAssertTrue(nextSnapshot.changes.contains(.live))

        // 1) 用户在底部（followingTail）：新内容到来触发平滑跟滚到底部。
        let followingController = ConversationTimelineScrollController()
        var followingCommands: [ConversationTimelineScrollCommand] = []
        XCTAssertTrue(followingController.prepare(initialSnapshot))
        followingController.connect(epoch: followingController.epoch) { followingCommands.append($0) }
        followingController.geometryChanged(
            ConversationTimelineScrollMetrics(
                isNearBottom: true,
                contentOffsetY: 500,
                contentHeight: 1_000,
                minimumOffsetY: 0,
                maximumOffsetY: 500
            ),
            epoch: followingController.epoch
        )
        followingController.tailVisibilityChanged(true, epoch: followingController.epoch)
        try await Task.sleep(nanoseconds: 20_000_000)
        followingCommands.removeAll()
        XCTAssertTrue(followingController.prepare(nextSnapshot))
        followingController.snapshotWasPublished()
        try await waitUntil {
            followingCommands.contains {
                if case .tail = $0.target { return true }
                return false
            }
        }
        XCTAssertTrue(followingCommands.contains {
            if case .tail = $0.target { return true }
            return false
        }, "用户在底部时旁观态增量更新应自动跟随到底部")

        // 2) 用户向上翻阅历史（readingHistory）：不强行拉回底部，仅点亮 hasUnseenTail 提示。
        let readingController = ConversationTimelineScrollController()
        var readingCommands: [ConversationTimelineScrollCommand] = []
        XCTAssertTrue(readingController.prepare(initialSnapshot))
        readingController.connect(epoch: readingController.epoch) { readingCommands.append($0) }
        readingController.geometryChanged(
            ConversationTimelineScrollMetrics(
                isNearBottom: true,
                contentOffsetY: 500,
                contentHeight: 1_000,
                minimumOffsetY: 0,
                maximumOffsetY: 500
            ),
            epoch: readingController.epoch
        )
        readingController.tailVisibilityChanged(true, epoch: readingController.epoch)
        try await Task.sleep(nanoseconds: 20_000_000)
        readingController.phaseChanged(.interacting, epoch: readingController.epoch)
        readingController.geometryChanged(
            ConversationTimelineScrollMetrics(
                isNearBottom: false,
                contentOffsetY: 120,
                contentHeight: 1_000,
                minimumOffsetY: 0,
                maximumOffsetY: 500
            ),
            epoch: readingController.epoch
        )
        readingController.phaseChanged(.idle, epoch: readingController.epoch)
        readingCommands.removeAll()
        XCTAssertTrue(readingController.prepare(nextSnapshot))
        readingController.snapshotWasPublished()
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(readingCommands.contains {
            if case .tail = $0.target { return true }
            return false
        }, "用户上翻历史时绝不强行拉回底部")
        XCTAssertTrue(readingController.hasUnseenTail, "上翻历史时应点亮底部新消息提示")

        // 重复合并同一内容必须为 no-op。
        let repeated = conversationStore.mergeExternalLiveTurnSnapshot(
            [turn2User, turn2ToolCompleted, turn2Assistant],
            sessionID: sessionID
        )
        XCTAssertFalse(repeated)
        XCTAssertEqual(conversationStore.timelineSource(for: sessionID).revision, afterSource.revision)
    }

    @MainActor
    func testComputerRunningDefaultsToCollapsedProcessWhileExposingCommentaryAndLivePhase() throws {
        let conversationStore = ConversationStore()
        conversationStore.activate(profileID: "profile-1")
        let sessionID = "computer-running-collapsed"
        let now = Date(timeIntervalSince1970: 3_000)

        var session = makeSession(
            id: sessionID,
            projectID: "proj-1",
            title: "Codex Running",
            status: "history",
            source: "codex",
            runtimeProvider: "codex"
        )
        session.writerHeldElsewhere = true
        session.externalSyncState = ExternalSessionSyncState(
            activity: .busy,
            transcriptRevision: "v1:800:3000000",
            transcriptUpdatedAt: now,
            lastSyncReason: .transcriptGrowth
        )

        let user = CodexHistoryMessage(
            id: "u1", role: "user", content: "排查并修复构建问题",
            createdAt: Date(timeIntervalSince1970: 2_900), turnID: "turn-1", itemID: "u1"
        )
        let cmd = CodexHistoryMessage(
            id: "cmd1", role: "system", kind: .commandSummary, content: "swift test",
            activityPayload: ConversationActivityPayload(
                category: .runCommand, displayTitle: "运行 swift test", status: "completed"
            ),
            createdAt: Date(timeIntervalSince1970: 2_910), turnID: "turn-1", itemID: "cmd-1",
            turnLifecycle: .inProgress
        )
        let commentary = CodexHistoryMessage(
            id: "c1", role: "assistant", kind: .commentary, content: "已定位到编译错误，正在修改对应文件。",
            createdAt: Date(timeIntervalSince1970: 2_920), turnID: "turn-1", itemID: "commentary-1",
            turnLifecycle: .inProgress
        )
        let edit = CodexHistoryMessage(
            id: "edit1", role: "system", kind: .fileChangeSummary, content: "patch",
            activityPayload: ConversationActivityPayload(
                category: .editFile, displayTitle: "修改 App.swift", status: "inProgress"
            ),
            createdAt: Date(timeIntervalSince1970: 2_930), turnID: "turn-1", itemID: "edit-1",
            turnLifecycle: .inProgress
        )
        let intermediateReport = CodexHistoryMessage(
            id: "m1", role: "assistant", kind: .message, content: "阶段汇报：核心修复已写入，准备重跑验证。",
            createdAt: Date(timeIntervalSince1970: 2_940), turnID: "turn-1", itemID: "msg-1",
            turnLifecycle: .inProgress
        )

        conversationStore.replaceHistorySnapshot([user, cmd, commentary, edit, intermediateReport], sessionID: sessionID)
        let rawMessages = conversationStore.messages(for: sessionID)
        let editUUID = try XCTUnwrap(rawMessages.first { $0.itemID == "edit-1" }?.id)

        // 1) 电脑端进行中默认收起过程组，关键阶段文字（commentary 与 message）直接显示在主时间线，文件入口保留在尾部。
        let collapsed = ConversationTimelineItemBuilder.items(
            from: rawMessages,
            provider: .codex,
            activeTurn: ConversationTimelineActiveTurn(id: nil)
        )
        XCTAssertEqual(collapsed.count, 6)
        guard case .message(let rUser) = collapsed[0],
              case .processGroup(let beforeGroup) = collapsed[1],
              case .message(let rCommentary) = collapsed[2],
              case .processGroup(let afterGroup) = collapsed[3],
              case .message(let rReport) = collapsed[4],
              case .fileChanges(let fileChanges) = collapsed[5] else {
            return XCTFail("进行中会话应默认收起命令与文件改动，同时直接展示 commentary、阶段汇报文字与文件结果入口")
        }
        XCTAssertEqual(fileChanges.messageIDs, [editUUID])
        XCTAssertEqual(rUser.content, "排查并修复构建问题")
        XCTAssertFalse(beforeGroup.isExpanded)
        XCTAssertEqual(rCommentary.kind, .commentary)
        XCTAssertEqual(rCommentary.content, "已定位到编译错误，正在修改对应文件。")
        XCTAssertFalse(afterGroup.isExpanded)
        XCTAssertEqual(rReport.content, "阶段汇报：核心修复已写入，准备重跑验证。")

        // 2) UI 折叠过程组不影响底部 ConversationLiveStatusRow 动画与最新工具阶段推导。
        let liveStatus = try XCTUnwrap(ConversationLiveStatus.make(
            session: session,
            messages: rawMessages,
            foregroundActivity: nil,
            runtimeActivity: nil,
            tokenCounter: nil,
            readiness: .observingComputerRunning
        ))
        XCTAssertTrue(liveStatus.animates)
        XCTAssertEqual(liveStatus.phase, .editingFiles)
        XCTAssertEqual(
            liveStatus.text(at: now),
            "\(L10n.text("ui.live_status_computer_running_auto_sync")) · \(L10n.text("ui.live_status_editing_files"))"
        )

        // 3) 用户手动展开后，增量同步合并新步骤不会重置展开态。
        let nextCmd = CodexHistoryMessage(
            id: "cmd2", role: "system", kind: .commandSummary, content: "swift test --filter Live",
            activityPayload: ConversationActivityPayload(
                category: .runCommand, displayTitle: "重跑验证", status: "inProgress"
            ),
            createdAt: Date(timeIntervalSince1970: 2_950), turnID: "turn-1", itemID: "cmd-2",
            turnLifecycle: .inProgress
        )
        let didMerge = conversationStore.mergeExternalLiveTurnSnapshot(
            [user, cmd, commentary, edit, nextCmd, intermediateReport],
            sessionID: sessionID
        )
        XCTAssertTrue(didMerge)
        let manuallyExpanded = ConversationTimelineItemBuilder.items(
            from: conversationStore.messages(for: sessionID),
            provider: .codex,
            expandedProcessMessageIDs: [editUUID],
            activeTurn: ConversationTimelineActiveTurn(id: nil)
        )
        let expandedGroups = manuallyExpanded.compactMap { item -> ConversationProcessGroup? in
            if case .processGroup(let group) = item { return group }
            return nil
        }
        XCTAssertEqual(expandedGroups.count, 2)
        XCTAssertFalse(expandedGroups[0].isExpanded)
        XCTAssertTrue(expandedGroups[1].isExpanded, "手动展开后的过程组在增量同步追加新步骤后仍保持展开")

        // 4) 开启 showsDetailedTranscript 时全部过程组仍正常展开。
        let detailed = ConversationTimelineItemBuilder.items(
            from: conversationStore.messages(for: sessionID),
            provider: .codex,
            showsDetailedTranscript: true,
            activeTurn: ConversationTimelineActiveTurn(id: nil)
        )
        let detailedGroups = detailed.compactMap { item -> ConversationProcessGroup? in
            if case .processGroup(let group) = item { return group }
            return nil
        }
        XCTAssertEqual(detailedGroups.count, 2)
        XCTAssertTrue(detailedGroups.allSatisfy(\.isExpanded))
    }

    // MARK: - 预算滑窗、事件触发与单飞合并

    @MainActor
    func testSlidingWindowBudgetEnforcesMinIntervalAndMaxFourPer15Seconds() {
        let (store, _, _) = makeTestStore()
        var tracker = ExternalSessionLiveSyncTracker(
            sessionID: "s1",
            hostScope: store.appStore.activeHostScope,
            generation: 1
        )
        let t0 = Date(timeIntervalSince1970: 1_000)

        // 首次允许立即执行。
        XCTAssertEqual(store.nextAllowedAutoSyncDelayNanoseconds(for: &tracker, now: t0), 0)
        tracker.autoSyncTimestamps.append(t0)

        // 1 秒后再次请求：必须等待至满 4.0s 最小间隔（还差 3.0s）。
        let delayAt1s = store.nextAllowedAutoSyncDelayNanoseconds(for: &tracker, now: t0.addingTimeInterval(1.0))
        XCTAssertEqual(delayAt1s, 3_000_000_000)

        // 15 秒滑窗内已跑满 4 次（t=0, 4, 8, 12）：t=13 必须等到 t=15（即 t0 + 15s）后才放行。
        tracker.autoSyncTimestamps = [
            t0,
            t0.addingTimeInterval(4),
            t0.addingTimeInterval(8),
            t0.addingTimeInterval(12),
        ]
        let delayAt13s = store.nextAllowedAutoSyncDelayNanoseconds(for: &tracker, now: t0.addingTimeInterval(13))
        XCTAssertGreaterThanOrEqual(delayAt13s, 3_000_000_000)

        // t=16（超过 t0+15s 且距 t=12 满 4s）：滑窗滑出 t0 后立即放行。
        let delayAt16s = store.nextAllowedAutoSyncDelayNanoseconds(for: &tracker, now: t0.addingTimeInterval(16))
        XCTAssertEqual(delayAt16s, 0)
    }

    @MainActor
    func testEventDrivenTranscriptGrowthTriggersIncrementalSyncAndMergesMessages() async throws {
        let (store, handlerBox, project) = makeTestStore()
        store.externalLiveSyncState.configuration = fastTestSyncConfiguration()

        var held = makeSession(
            id: "claude-live-sync",
            projectID: project.id,
            title: "Claude Live",
            status: "running",
            source: "claude",
            runtimeProvider: "claude"
        )
        held.canAcceptDirectInput = false
        held.claudeOwner = ClaudeSessionOwner(entrypoint: "cli", kind: "interactive", status: "busy", pid: 77)
        store.upsert(held)
        store.setSelectedSessionID(held.id)

        var fetchCount = 0
        handlerBox.handler = { _ in
            fetchCount += 1
            return HistoryMessagesPage(messages: [
                CodexHistoryMessage(
                    id: "m-\(fetchCount)",
                    role: "assistant",
                    content: "进展 #\(fetchCount)",
                    createdAt: Date(timeIntervalSince1970: 500 + Double(fetchCount)),
                    turnID: "turn-1",
                    itemID: "a-1"
                ),
            ])
        }

        // 推送 transcript_growth 信号。
        var update1 = held
        update1.externalSyncState = ExternalSessionSyncState(
            activity: .busy,
            transcriptRevision: "v1:100:1000",
            transcriptUpdatedAt: Date(timeIntervalSince1970: 1_000),
            lastSyncReason: .transcriptGrowth
        )
        store.applyLiveSessionIndexUpdate(update1)

        try await waitUntil { fetchCount >= 1 && store.conversationStore.messages(for: held.id).last?.content == "进展 #1" }
        XCTAssertEqual(fetchCount, 1)
        XCTAssertNil(store.errorMessage)
    }

    @MainActor
    func testLegacyHostFallbackPollsWhenBusyAndStopsWhenIdle() async throws {
        let (store, handlerBox, project) = makeTestStore()
        store.externalLiveSyncState.configuration = ExternalSessionLiveSyncConfiguration(
            minEventSyncIntervalNanoseconds: 20_000_000,
            maxAutoSyncsPerBudgetWindow: 10,
            budgetWindowSeconds: 1.0,
            legacyBusyBackoffStepsNanoseconds: [25_000_000, 40_000_000],
            transientErrorBackoffStepsNanoseconds: [25_000_000],
            defaultRateLimitBackoffNanoseconds: 50_000_000
        )

        var legacyBusy = makeSession(
            id: "legacy-claude",
            projectID: project.id,
            title: "Legacy Claude",
            status: "running",
            source: "claude",
            runtimeProvider: "claude"
        )
        legacyBusy.canAcceptDirectInput = false
        legacyBusy.claudeOwner = ClaudeSessionOwner(entrypoint: "cli", kind: "interactive", status: "busy", pid: 88)
        store.upsert(legacyBusy)
        store.setSelectedSessionID(legacyBusy.id)

        var pollCount = 0
        handlerBox.handler = { _ in
            pollCount += 1
            return HistoryMessagesPage(messages: [
                CodexHistoryMessage(
                    id: "legacy-a1",
                    role: "assistant",
                    content: "不变内容",
                    createdAt: Date(timeIntervalSince1970: 500),
                    turnID: "turn-1",
                    itemID: "a-1"
                ),
            ])
        }

        store.reconcileExternalLiveSyncForSelectedSession()
        try await waitUntil { pollCount >= 2 }

        // 切到空闲持有：立即停止轮询，后续不再拉取。
        var legacyIdle = legacyBusy
        legacyIdle.status = "history"
        legacyIdle.claudeOwner = ClaudeSessionOwner(entrypoint: "cli", kind: "interactive", status: "idle", pid: 88)
        store.applyLiveSessionIndexUpdate(legacyIdle)
        try await Task.sleep(nanoseconds: 60_000_000)
        let settledCount = pollCount
        try await Task.sleep(nanoseconds: 90_000_000)
        XCTAssertEqual(pollCount, settledCount, "进入空闲持有后绝不再高频轮询")
    }

    // MARK: - 限流与弱网静默退避

    @MainActor
    func testRateLimitAndTransientErrorsBackOffSilentlyWithoutErrorBanner() async throws {
        let (store, handlerBox, project) = makeTestStore()
        var currentNow = Date(timeIntervalSince1970: 10_000)
        store.externalLiveSyncState.nowProvider = { currentNow }
        store.externalLiveSyncState.configuration = fastTestSyncConfiguration()

        var held = makeSession(
            id: "codex-rate-limited",
            projectID: project.id,
            title: "Codex Held",
            status: "history",
            source: "codex",
            runtimeProvider: "codex"
        )
        held.writerHeldElsewhere = true
        held.externalSyncState = ExternalSessionSyncState(activity: .busy)
        store.upsert(held)
        store.setSelectedSessionID(held.id)

        var attempts = 0
        handlerBox.handler = { _ in
            attempts += 1
            if attempts == 1 {
                throw CodexAppServerConnectionError.appServer(CodexAppServerError(
                    code: -32080,
                    message: "history budget limited",
                    data: .object([
                        "reason": .string("history_budget_limited"),
                        "retryAfterMs": .int(3_000),
                    ])
                ))
            }
            throw URLError(.timedOut)
        }

        var growth = held
        growth.externalSyncState = ExternalSessionSyncState(
            activity: .busy,
            transcriptRevision: "v1:500:10000000",
            lastSyncReason: .transcriptGrowth
        )
        store.applyLiveSessionIndexUpdate(growth)

        try await waitUntil { attempts == 1 }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertNil(store.errorMessage, "限流必须静默退避，绝不弹红条")
        let backoffUntil = try XCTUnwrap(store.externalLiveSyncState.trackersBySessionID[held.id]?.backoffUntil)
        XCTAssertEqual(backoffUntil.timeIntervalSince(currentNow), 3.0, accuracy: 0.05)

        // 停止再测试弱网错误。
        store.stopExternalLiveSync(sessionID: held.id)
        currentNow = currentNow.addingTimeInterval(20)
        var growth2 = held
        growth2.externalSyncState = ExternalSessionSyncState(
            activity: .busy,
            transcriptRevision: "v1:700:10020000",
            lastSyncReason: .transcriptGrowth
        )
        store.applyLiveSessionIndexUpdate(growth2)
        try await waitUntil { attempts == 2 }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertNil(store.errorMessage, "弱网超时必须静默退避，绝不弹红条")
        XCTAssertNotNil(store.externalLiveSyncState.trackersBySessionID[held.id]?.backoffUntil)
    }

    // MARK: - 离页、切会话、断网与退后台立即停止

    @MainActor
    func testStopsImmediatelyOnBackgroundOfflineOrSessionSwitch() async throws {
        var held = makeSession(
            id: "held-lifecycle",
            projectID: "proj-1",
            title: "Held",
            status: "running",
            source: "claude",
            runtimeProvider: "claude"
        )
        held.canAcceptDirectInput = false
        held.claudeOwner = ClaudeSessionOwner(entrypoint: "cli", kind: "interactive", status: "busy", pid: 99)
        let other = makeSession(
            id: "other-session",
            projectID: "proj-1",
            title: "Other",
            status: "history",
            source: "claude",
            runtimeProvider: "claude"
        )
        let (store, handlerBox, project) = makeTestStore(sessions: [held, other])
        store.externalLiveSyncState.configuration = ExternalSessionLiveSyncConfiguration(
            minEventSyncIntervalNanoseconds: 500_000_000,
            maxAutoSyncsPerBudgetWindow: 4,
            budgetWindowSeconds: 15.0,
            legacyBusyBackoffStepsNanoseconds: [500_000_000],
            transientErrorBackoffStepsNanoseconds: [500_000_000],
            defaultRateLimitBackoffNanoseconds: 500_000_000
        )
        _ = await store.bootstrap(
            restoring: SessionRestoreSnapshot(endpoint: store.appStore.endpoint, session: held)
        )
        store.setSelectedProjectID(project.id)
        store.upsert(held)
        store.upsert(other)
        store.setSelectedSessionID(held.id)
        handlerBox.handler = { _ in HistoryMessagesPage(messages: []) }

        store.reconcileExternalLiveSyncForSelectedSession()
        XCTAssertTrue(store.hasActiveExternalLiveSync(sessionID: held.id))

        // 切会话立即停止。
        store.setSelectedSessionID(other.id)
        XCTAssertFalse(store.hasActiveExternalLiveSync(sessionID: held.id))

        // 切回后退后台立即停止。
        store.setSelectedSessionID(held.id)
        store.reconcileExternalLiveSyncForSelectedSession()
        XCTAssertTrue(store.hasActiveExternalLiveSync(sessionID: held.id))
        store.suspendForBackground()
        XCTAssertFalse(store.hasActiveExternalLiveSync(sessionID: held.id))

        // 回前台后恢复（且重新调度同步任务）。
        await store.resumeFromForeground()
        XCTAssertEqual(store.selectedSessionID, held.id)
        XCTAssertTrue(store.isEligibleForExternalLiveSync(session: held, hostScope: store.appStore.activeHostScope))
        XCTAssertTrue(store.hasActiveExternalLiveSync(sessionID: held.id))

        // 断网立即停止。
        store.applyNetworkReachabilityStatus(NetworkPathStatusUpdate(sequence: 999, status: .unsatisfied))
        XCTAssertFalse(store.hasActiveExternalLiveSync(sessionID: held.id))
    }

    // MARK: - 终态对齐与平滑解锁输入框（Codex + Claude/AGY）

    @MainActor
    func testReleaseTriggersFinalAlignmentAndSmoothlyUnlocksComposerForCodexAndClaude() async throws {
        let (store, handlerBox, project) = makeTestStore()
        store.externalLiveSyncState.configuration = fastTestSyncConfiguration()

        // 1. Codex 非共享模式：冲突中 -> 锁释放 -> 终态对齐 + 清除 writer 冲突解锁输入。
        var codexHeld = makeSession(
            id: "codex-release",
            projectID: project.id,
            title: "Codex Release",
            status: "history",
            source: "codex",
            runtimeProvider: "codex"
        )
        codexHeld.writerHeldElsewhere = true
        codexHeld.externalSyncState = ExternalSessionSyncState(activity: .busy)
        store.upsert(codexHeld)
        store.setSelectedSessionID(codexHeld.id)
        store.setActiveWriterConflict(true, sessionID: codexHeld.id)
        store.webSocketStatusLease = HostSessionLease(
            hostScope: store.appStore.activeHostScope,
            sessionID: codexHeld.id
        )
        store.setWebSocketStatus(.failed("already has an active writer"))
        store.setErrorMessage(L10n.text("ui.codex_active_writer_conflict"), origin: .writerConflict)
        XCTAssertFalse(store.canControlSession(store.sessionsByID[codexHeld.id]))

        handlerBox.handler = { sessionID in
            HistoryMessagesPage(messages: [
                CodexHistoryMessage(
                    id: "\(sessionID)-final",
                    role: "assistant",
                    content: "电脑端最终完成结果",
                    createdAt: Date(timeIntervalSince1970: 900),
                    turnID: "turn-final",
                    itemID: "a-final"
                ),
            ])
        }

        var codexReleased = codexHeld
        codexReleased.writerHeldElsewhere = false
        codexReleased.externalSyncState = ExternalSessionSyncState(
            activity: .idle,
            transcriptRevision: "v1:900:900000",
            lastSyncReason: .released
        )
        store.applyLiveSessionIndexUpdate(codexReleased)

        XCTAssertFalse(store.hasActiveWriterConflict(sessionID: codexHeld.id))
        XCTAssertNil(store.errorMessage, "Codex 释放后清除旧的持有状态")
        XCTAssertTrue(store.canControlSession(store.sessionsByID[codexHeld.id]), "Codex 输入框平滑解锁")
        try await waitUntil {
            store.conversationStore.messages(for: codexHeld.id).last?.content == "电脑端最终完成结果"
        }

        // 2. Claude/AGY：外部持有 -> 释放 -> 清除 ownershipNotice + 终态对齐 + 解锁输入。
        var claudeHeld = makeSession(
            id: "claude-release",
            projectID: project.id,
            title: "Claude Release",
            status: "running",
            source: "claude",
            runtimeProvider: "claude"
        )
        claudeHeld.canAcceptDirectInput = false
        claudeHeld.claudeOwner = ClaudeSessionOwner(entrypoint: "cli", kind: "interactive", status: "busy", pid: 42)
        store.upsert(claudeHeld)
        store.setSelectedSessionID(claudeHeld.id)
        XCTAssertNotNil(store.selectedOwnershipNotice)
        XCTAssertFalse(store.canControlSession(store.sessionsByID[claudeHeld.id]))

        var claudeReleased = claudeHeld
        claudeReleased.status = "history"
        claudeReleased.canAcceptDirectInput = true
        claudeReleased.claudeOwner = nil
        claudeReleased.externalSyncState = ExternalSessionSyncState(
            activity: .idle,
            lastSyncReason: .released
        )
        store.applyLiveSessionIndexUpdate(claudeReleased)

        XCTAssertNil(store.selectedOwnershipNotice)
        XCTAssertTrue(store.canControlSession(store.sessionsByID[claudeHeld.id]))
        try await waitUntil {
            store.conversationStore.messages(for: claudeHeld.id).last?.content == "电脑端最终完成结果"
        }
    }

    // MARK: - P2 Review 缺陷回归（旧主机轮询、跨轮回补、Codex >50 items 续页）

    @MainActor
    func testLegacyHostStatusNotificationDoesNotDisableBusyFallbackPolling() async throws {
        let project = AgentProject(id: "proj-legacy", name: "Legacy", path: "/workspace/legacy")
        let transport = FakeCodexAppServerTransport()
        let config = makeDirectAppServerConfig(project: project)
        let runtime = CodexAppServerSessionRuntime(
            endpoint: "http://localhost:8787",
            token: "test-token",
            runtimeProvider: "claude",
            transportFactory: { transport },
            configProvider: { config }
        )
        let initial = makeSession(
            id: "legacy-claude-runtime",
            projectID: project.id,
            title: "Legacy Claude Runtime",
            status: "history",
            source: "claude",
            runtimeProvider: "claude"
        )
        await runtime.rememberForkedSession(initial)
        let observed = ObservedSessions()
        await runtime.setSessionIndexObserver { observed.append($0) }

        // 旧主机仅下发 canAcceptDirectInput + claudeOwner，不下发 externalActivity/transcriptRevision/externalSyncReason。
        await runtime.handle(CodexAppServerNotification(method: "thread/status/changed", params: .object([
            "threadId": .string(initial.id),
            "status": .object(["type": .string("active")]),
            "canAcceptDirectInput": .bool(false),
            "claudeOwner": .object([
                "entrypoint": .string("cli"),
                "kind": .string("interactive"),
                "status": .string("busy"),
                "pid": .int(512),
            ]),
        ])))
        let legacyProjected = try XCTUnwrap(observed.last)
        XCTAssertNil(legacyProjected.externalSyncState, "旧主机绝不能本地伪造 externalSyncState 污染协议判定")
        XCTAssertTrue(legacyProjected.isExternallyHeldOnComputer)
        XCTAssertTrue(legacyProjected.isExternallyRunningOnComputer)

        let (store, handlerBox, _) = makeTestStore()
        store.externalLiveSyncState.configuration = ExternalSessionLiveSyncConfiguration(
            minEventSyncIntervalNanoseconds: 20_000_000,
            maxAutoSyncsPerBudgetWindow: 10,
            budgetWindowSeconds: 1.0,
            legacyBusyBackoffStepsNanoseconds: [25_000_000, 35_000_000],
            transientErrorBackoffStepsNanoseconds: [25_000_000],
            defaultRateLimitBackoffNanoseconds: 50_000_000
        )
        store.upsert(initial)
        store.setSelectedSessionID(initial.id)

        var pollCount = 0
        handlerBox.handler = { _ in
            pollCount += 1
            return HistoryMessagesPage(messages: [
                CodexHistoryMessage(
                    id: "legacy-poll-\(pollCount)",
                    role: "assistant",
                    content: "旧主机进展 #\(pollCount)",
                    createdAt: Date(timeIntervalSince1970: 500 + Double(pollCount)),
                    turnID: "turn-1",
                    itemID: "a-1"
                ),
            ])
        }

        // 将旧主机投影出的快照交由 live index 链路处理：observedServerDrivenSync 必须保持 false，轮询持续生效。
        store.applyLiveSessionIndexUpdate(legacyProjected)
        XCTAssertEqual(
            store.externalLiveSyncState.trackersBySessionID[initial.id]?.observedServerDrivenSync,
            false,
            "旧主机 ownership/status 通知不得误关闭回退轮询"
        )
        try await waitUntil { pollCount >= 2 }

        // 旧主机从 busy 切 waiting 再回到 busy，仍必须保持回退轮询有效。
        await runtime.handle(CodexAppServerNotification(method: "thread/status/changed", params: .object([
            "threadId": .string(initial.id),
            "status": .object(["type": .string("active")]),
            "canAcceptDirectInput": .bool(false),
            "claudeOwner": .object([
                "entrypoint": .string("cli"),
                "kind": .string("interactive"),
                "status": .string("waiting"),
                "waitingKind": .string("permission"),
                "pid": .int(512),
            ]),
        ])))
        let legacyWaiting = try XCTUnwrap(observed.last)
        XCTAssertNil(legacyWaiting.externalSyncState)
        store.applyLiveSessionIndexUpdate(legacyWaiting)
        XCTAssertEqual(
            store.externalLiveSyncState.trackersBySessionID[initial.id]?.observedServerDrivenSync,
            false
        )

        let beforeResumeCount = pollCount
        await runtime.handle(CodexAppServerNotification(method: "thread/status/changed", params: .object([
            "threadId": .string(initial.id),
            "status": .object(["type": .string("active")]),
            "canAcceptDirectInput": .bool(false),
            "claudeOwner": .object([
                "entrypoint": .string("cli"),
                "kind": .string("interactive"),
                "status": .string("busy"),
                "pid": .int(512),
            ]),
        ])))
        let legacyResumedBusy = try XCTUnwrap(observed.last)
        XCTAssertNil(legacyResumedBusy.externalSyncState)
        store.applyLiveSessionIndexUpdate(legacyResumedBusy)
        try await waitUntil { pollCount >= beforeResumeCount + 2 }
        XCTAssertEqual(
            store.externalLiveSyncState.trackersBySessionID[initial.id]?.observedServerDrivenSync,
            false
        )

        store.stopExternalLiveSync(sessionID: initial.id)
        await runtime.shutdownForHostSwitch()
    }

    @MainActor
    func testCrossTurnGapBackfillsInterveningTurnsAndFallsBackCleanlyWhenGapExceedsCap() async throws {
        let (store, mock, project) = makeRichMockTestStore()
        store.externalLiveSyncState.configuration = fastTestSyncConfiguration()

        var held = makeSession(
            id: "codex-cross-turn",
            projectID: project.id,
            title: "Codex Cross Turn",
            status: "history",
            source: "codex",
            runtimeProvider: "codex"
        )
        held.writerHeldElsewhere = true
        held.externalSyncState = ExternalSessionSyncState(
            activity: .busy,
            transcriptRevision: "v1:100:1000",
            lastSyncReason: .ownership
        )
        store.upsert(held)
        store.setSelectedSessionID(held.id)

        // 本地时间线已知 Turn 1（完成）与 Turn 2（进行中，尚未产出最终答复）。
        let turn1User = CodexHistoryMessage(
            id: "t1-u", role: "user", content: "第一轮",
            createdAt: Date(timeIntervalSince1970: 100), turnID: "turn-1", itemID: "u-1",
            turnLifecycle: .completed
        )
        let turn1Reply = CodexHistoryMessage(
            id: "t1-a", role: "assistant", content: "第一轮完成",
            createdAt: Date(timeIntervalSince1970: 110), turnID: "turn-1", itemID: "a-1",
            turnLifecycle: .completed
        )
        let turn2User = CodexHistoryMessage(
            id: "t2-u", role: "user", content: "第二轮",
            createdAt: Date(timeIntervalSince1970: 200), turnID: "turn-2", itemID: "u-2",
            turnLifecycle: .inProgress
        )
        let turn2ToolRunning = CodexHistoryMessage(
            id: "t2-cmd", role: "system", kind: .commandSummary, content: "running",
            activityPayload: ConversationActivityPayload(
                category: .runCommand, displayTitle: "swift test", status: "inProgress"
            ),
            createdAt: Date(timeIntervalSince1970: 205), turnID: "turn-2", itemID: "cmd-2",
            turnLifecycle: .inProgress
        )
        store.conversationStore.replaceHistorySnapshot(
            [turn1User, turn1Reply, turn2User, turn2ToolRunning],
            sessionID: held.id
        )

        // 节流窗口期间电脑端完成了 Turn 2、跑完了 Turn 3，并启动了 Turn 4。
        let turn2ToolDone = CodexHistoryMessage(
            id: "t2-cmd", role: "system", kind: .commandSummary, content: "done",
            activityPayload: ConversationActivityPayload(
                category: .runCommand, displayTitle: "swift test", status: "completed"
            ),
            createdAt: Date(timeIntervalSince1970: 205), updatedAt: Date(timeIntervalSince1970: 215),
            turnID: "turn-2", itemID: "cmd-2", turnLifecycle: .completed
        )
        let turn2FinalReply = CodexHistoryMessage(
            id: "t2-a", role: "assistant", content: "第二轮最终结果",
            createdAt: Date(timeIntervalSince1970: 220), turnID: "turn-2", itemID: "a-2",
            turnLifecycle: .completed
        )
        let turn3User = CodexHistoryMessage(
            id: "t3-u", role: "user", content: "第三轮",
            createdAt: Date(timeIntervalSince1970: 300), turnID: "turn-3", itemID: "u-3",
            turnLifecycle: .completed
        )
        let turn3Reply = CodexHistoryMessage(
            id: "t3-a", role: "assistant", content: "第三轮中间回复",
            createdAt: Date(timeIntervalSince1970: 310), turnID: "turn-3", itemID: "a-3",
            turnLifecycle: .completed
        )
        let turn4User = CodexHistoryMessage(
            id: "t4-u", role: "user", content: "第四轮",
            createdAt: Date(timeIntervalSince1970: 400), turnID: "turn-4", itemID: "u-4",
            turnLifecycle: .inProgress
        )

        mock.latestTurnHandler = { _ in
            HistoryMessagesPage(
                messages: [turn4User],
                previousCursor: "turns:before-t4",
                hasMoreBefore: true,
                turnStates: [HistoryTurnState(id: "turn-4", lifecycle: .inProgress)]
            )
        }
        mock.messagesPageHandler = { _, before, _, _ in
            switch before {
            case "turns:before-t4":
                return HistoryMessagesPage(
                    messages: [turn3User, turn3Reply],
                    previousCursor: "turns:before-t3",
                    hasMoreBefore: true,
                    turnStates: [HistoryTurnState(id: "turn-3", lifecycle: .completed)]
                )
            case "turns:before-t3":
                // 页中同时包含更早的 turn-1 与目标边界 turn-2：只应回补到 turn-2 即停止，不继续追 turns:before-t1。
                return HistoryMessagesPage(
                    messages: [turn1User, turn1Reply, turn2User, turn2ToolDone, turn2FinalReply],
                    previousCursor: "turns:before-t1",
                    hasMoreBefore: true,
                    turnStates: [
                        HistoryTurnState(id: "turn-1", lifecycle: .completed),
                        HistoryTurnState(id: "turn-2", lifecycle: .completed),
                    ]
                )
            default:
                XCTFail("Unexpected cursor request: \(String(describing: before))")
                return HistoryMessagesPage(messages: [])
            }
        }

        var growth = held
        growth.externalSyncState = ExternalSessionSyncState(
            activity: .busy,
            transcriptRevision: "v1:4000:4000",
            transcriptUpdatedAt: Date(timeIntervalSince1970: 4_000),
            lastSyncReason: .transcriptGrowth
        )
        store.applyLiveSessionIndexUpdate(growth)

        try await waitUntil {
            store.externalLiveSyncState.trackersBySessionID[held.id]?.lastSyncedTranscriptRevision == "v1:4000:4000"
        }

        XCTAssertEqual(mock.requestedCursors, ["turns:before-t4", "turns:before-t3"])
        let messages = store.conversationStore.messages(for: held.id)
        XCTAssertEqual(
            messages.map(\.content),
            ["第一轮", "第一轮完成", "第二轮", "done", "第二轮最终结果", "第三轮", "第三轮中间回复", "第四轮"]
        )
        XCTAssertEqual(messages.first { $0.itemID == "cmd-2" }?.activityPayload?.status, "completed")
        XCTAssertNil(store.errorMessage)

        // 释放终态对齐若跨轮缺口超出 maxTurnBackfillPages 上限，必须静默回退 full loadHistory 而不丢失中间轮次。
        store.externalLiveSyncState.configuration.maxTurnBackfillPages = 1
        var fullHistoryReloadCount = 0
        let turn8Reply = CodexHistoryMessage(
            id: "t8-a", role: "assistant", content: "第八轮终态结果",
            createdAt: Date(timeIntervalSince1970: 810), turnID: "turn-8", itemID: "a-8",
            turnLifecycle: .completed
        )
        mock.latestTurnHandler = { _ in
            HistoryMessagesPage(
                messages: [turn8Reply],
                previousCursor: "turns:before-t8",
                hasMoreBefore: true,
                turnStates: [HistoryTurnState(id: "turn-8", lifecycle: .completed)]
            )
        }
        mock.messagesPageHandler = { _, before, _, loadMode in
            if before == nil {
                fullHistoryReloadCount += 1
                XCTAssertEqual(loadMode, .full)
                return HistoryMessagesPage(
                    messages: [turn4User, turn8Reply],
                    turnStates: [
                        HistoryTurnState(id: "turn-4", lifecycle: .completed),
                        HistoryTurnState(id: "turn-8", lifecycle: .completed),
                    ]
                )
            }
            // 仅返回 turn-7 且仍有更早游标，使 1 页上限无法到达本地边界 turn-4。
            return HistoryMessagesPage(
                messages: [
                    CodexHistoryMessage(
                        id: "t7-a", role: "assistant", content: "第七轮",
                        createdAt: Date(timeIntervalSince1970: 710), turnID: "turn-7", itemID: "a-7",
                        turnLifecycle: .completed
                    ),
                ],
                previousCursor: "turns:before-t7",
                hasMoreBefore: true,
                turnStates: [HistoryTurnState(id: "turn-7", lifecycle: .completed)]
            )
        }

        var released = growth
        released.writerHeldElsewhere = false
        released.externalSyncState = ExternalSessionSyncState(
            activity: .idle,
            transcriptRevision: "v1:8000:8000",
            lastSyncReason: .released
        )
        store.applyLiveSessionIndexUpdate(released)

        try await waitUntil {
            fullHistoryReloadCount == 1
                && store.conversationStore.messages(for: held.id).last?.content == "第八轮终态结果"
        }
        XCTAssertNil(store.errorMessage)
    }

    @MainActor
    func testCodexMultiPageItemContinuationMergesItemsBeyondFirstFiftyInLiveAndReleaseSync() async throws {
        let (store, mock, project) = makeRichMockTestStore()
        var currentNow = Date(timeIntervalSince1970: 20_000)
        store.externalLiveSyncState.nowProvider = { currentNow }
        store.externalLiveSyncState.configuration = fastTestSyncConfiguration()

        var held = makeSession(
            id: "codex-many-items",
            projectID: project.id,
            title: "Codex Many Items",
            status: "history",
            source: "codex",
            runtimeProvider: "codex"
        )
        held.writerHeldElsewhere = true
        held.externalSyncState = ExternalSessionSyncState(
            activity: .busy,
            transcriptRevision: "v1:10:20000",
            lastSyncReason: .ownership
        )
        store.upsert(held)
        store.setSelectedSessionID(held.id)

        let turnID = "turn-large"
        let baseContinuation = HistoryTurnItemsContinuation(
            turnID: turnID,
            turn: ["id": .string(turnID), "status": .string("inProgress")],
            turnIndex: 0,
            itemOffset: 0,
            cursor: nil,
            pageLimit: 50,
            threadIsActive: true,
            isLatestTurn: true,
            hasVisibleUserMessageBefore: false
        )
        let summaryUser = CodexHistoryMessage(
            id: "u-large", role: "user", content: "执行长任务",
            createdAt: Date(timeIntervalSince1970: 1_000), turnID: turnID, itemID: "u-large",
            turnLifecycle: .inProgress
        )

        func makeToolMessages(range: ClosedRange<Int>, lifecycle: ConversationTurnLifecycle) -> [CodexHistoryMessage] {
            range.map { idx in
                CodexHistoryMessage(
                    id: "cmd-\(idx)",
                    role: "system",
                    kind: .commandSummary,
                    content: "step \(idx)",
                    activityPayload: ConversationActivityPayload(
                        category: .runCommand,
                        displayTitle: "step \(idx)",
                        status: "completed"
                    ),
                    createdAt: Date(timeIntervalSince1970: 1_000 + Double(idx)),
                    turnID: turnID,
                    itemID: "item-\(idx)",
                    timelineOrdinal: Int64(idx),
                    turnLifecycle: lifecycle
                )
            }
        }

        // 1) 活跃同步：超过 50 项（3 页共 115 项）必须沿 continuation 完整拉齐并合并。
        var turnLifecycle: ConversationTurnLifecycle = .inProgress
        var failSecondPageOnce = false
        mock.latestTurnHandler = { _ in
            HistoryMessagesPage(
                messages: [summaryUser],
                itemContinuations: [baseContinuation],
                turnStates: [HistoryTurnState(id: turnID, lifecycle: turnLifecycle)]
            )
        }
        mock.historyTurnItemsHandler = { _, continuation in
            switch continuation.cursor {
            case nil:
                let msgs = makeToolMessages(range: 1...50, lifecycle: turnLifecycle)
                return HistoryTurnItemsPage(
                    messages: msgs,
                    itemIDs: Set(msgs.compactMap(\.itemID)),
                    continuation: continuation.continuing(
                        cursor: "items-page-2",
                        loadedItemCount: msgs.count,
                        hasVisibleUserMessage: true
                    )
                )
            case "items-page-2":
                if failSecondPageOnce {
                    failSecondPageOnce = false
                    throw CodexAppServerConnectionError.appServer(CodexAppServerError(
                        code: -32080,
                        message: "items budget limited",
                        data: .object([
                            "reason": .string("history_budget_limited"),
                            "retryAfterMs": .int(50),
                        ])
                    ))
                }
                let msgs = makeToolMessages(range: 51...100, lifecycle: turnLifecycle)
                return HistoryTurnItemsPage(
                    messages: msgs,
                    itemIDs: Set(msgs.compactMap(\.itemID)),
                    continuation: continuation.continuing(
                        cursor: "items-page-3",
                        loadedItemCount: msgs.count,
                        hasVisibleUserMessage: true
                    )
                )
            case "items-page-3":
                let msgs = makeToolMessages(range: 101...115, lifecycle: turnLifecycle)
                return HistoryTurnItemsPage(
                    messages: msgs,
                    itemIDs: Set(msgs.compactMap(\.itemID)),
                    continuation: nil
                )
            default:
                XCTFail("Unexpected item cursor: \(String(describing: continuation.cursor))")
                return HistoryTurnItemsPage(messages: [], itemIDs: [], continuation: nil)
            }
        }

        var growth1 = held
        growth1.externalSyncState = ExternalSessionSyncState(
            activity: .busy,
            transcriptRevision: "v1:5000:20010",
            lastSyncReason: .transcriptGrowth
        )
        store.applyLiveSessionIndexUpdate(growth1)

        try await waitUntil {
            store.externalLiveSyncState.trackersBySessionID[held.id]?.lastSyncedTranscriptRevision == "v1:5000:20010"
        }
        XCTAssertEqual(mock.requestedItemCursors, [nil, "items-page-2", "items-page-3"])
        let syncedItemIDs = Set(store.conversationStore.messages(for: held.id).compactMap(\.itemID))
        XCTAssertTrue(syncedItemIDs.contains("item-1"))
        XCTAssertTrue(syncedItemIDs.contains("item-51"), "超过第 50 项的工具步骤必须合并进时间线")
        XCTAssertTrue(syncedItemIDs.contains("item-115"), "第 3 页尾部工具步骤必须完整合并进时间线")

        // 2) 第 2 页限流时：不得吞掉目标 revision，保留 pending 并在退避后自动重试补齐。
        mock.resetItemRequestLog()
        failSecondPageOnce = true
        currentNow = currentNow.addingTimeInterval(20)
        var growth2 = growth1
        growth2.externalSyncState = ExternalSessionSyncState(
            activity: .busy,
            transcriptRevision: "v1:6000:20030",
            lastSyncReason: .transcriptGrowth
        )
        store.applyLiveSessionIndexUpdate(growth2)

        try await waitUntil {
            mock.requestedItemCursors.count >= 2
                && store.externalLiveSyncState.trackersBySessionID[held.id]?.inFlightTask == nil
        }
        XCTAssertNotEqual(
            store.externalLiveSyncState.trackersBySessionID[held.id]?.lastSyncedTranscriptRevision,
            "v1:6000:20030",
            "item 续页限流失败时绝不能把目标 revision 标为已同步"
        )
        XCTAssertEqual(store.externalLiveSyncState.trackersBySessionID[held.id]?.hasPendingEventSync, true)
        XCTAssertNil(store.errorMessage)

        // 推进时钟越过退避窗后重试并完成全部 3 页。
        currentNow = currentNow.addingTimeInterval(1)
        try await waitUntil {
            store.externalLiveSyncState.trackersBySessionID[held.id]?.lastSyncedTranscriptRevision == "v1:6000:20030"
        }

        // 3) 释放终态对齐（turn completed）：3 页并集作为 authoritativeCompletedTurnItems，不能误删前 2 页 items。
        mock.resetItemRequestLog()
        turnLifecycle = .completed
        var released = growth2
        released.writerHeldElsewhere = false
        released.externalSyncState = ExternalSessionSyncState(
            activity: .idle,
            transcriptRevision: "v1:7000:20040",
            lastSyncReason: .released
        )
        store.applyLiveSessionIndexUpdate(released)

        try await waitUntil { mock.requestedItemCursors == [nil, "items-page-2", "items-page-3"] }
        try await Task.sleep(nanoseconds: 30_000_000)
        let finalMessages = store.conversationStore.messages(for: held.id)
        let finalItemIDs = Set(finalMessages.compactMap(\.itemID))
        XCTAssertTrue(finalItemIDs.contains("item-1"), "终态权威集合必须汇总全部续页，不得误删第 1 页 items")
        XCTAssertTrue(finalItemIDs.contains("item-51"))
        XCTAssertTrue(finalItemIDs.contains("item-115"))
        XCTAssertNil(store.errorMessage)
    }

    @MainActor
    func testExternalLiveSyncKeepsFinalAnswerAfterCommentaryAndToolsWhenSummaryAndItemsOverlap() async throws {
        let (store, mock, project) = makeRichMockTestStore()
        let currentNow = Date(timeIntervalSince1970: 30_000)
        store.externalLiveSyncState.nowProvider = { currentNow }
        store.externalLiveSyncState.configuration = fastTestSyncConfiguration()

        var held = makeSession(
            id: "codex-summary-overlap",
            projectID: project.id,
            title: "Codex Summary Overlap",
            status: "history",
            source: "codex",
            runtimeProvider: "codex"
        )
        held.writerHeldElsewhere = true
        held.externalSyncState = ExternalSessionSyncState(
            activity: .busy,
            transcriptRevision: "v1:10:30000",
            lastSyncReason: .ownership
        )
        store.upsert(held)
        store.setSelectedSessionID(held.id)

        let turnID = "turn-summary-overlap"
        let continuation = HistoryTurnItemsContinuation(
            turnID: turnID,
            turn: ["id": .string(turnID), "status": .string("completed")],
            turnIndex: 0,
            itemOffset: 0,
            cursor: nil,
            pageLimit: 50,
            threadIsActive: false,
            isLatestTurn: true,
            hasVisibleUserMessageBefore: false
        )
        let summaryUser = CodexHistoryMessage(
            id: "appserver:\(turnID):u1",
            role: "user",
            content: "检查退出状态",
            createdAt: Date(timeIntervalSince1970: 30_010),
            turnID: turnID,
            itemID: "u1",
            turnLifecycle: .completed,
            isTimestampFallback: true
        )
        let summaryFinal = CodexHistoryMessage(
            id: "appserver:\(turnID):f1",
            role: "assistant",
            kind: .message,
            content: "最终结论：已定位问题",
            createdAt: Date(timeIntervalSince1970: 30_040),
            turnID: turnID,
            itemID: "f1",
            turnLifecycle: .completed,
            isTimestampFallback: false
        )
        let canonicalItems: [CodexHistoryMessage] = [
            CodexHistoryMessage(
                id: "appserver:\(turnID):u1",
                role: "user",
                content: "检查退出状态",
                createdAt: Date(timeIntervalSince1970: 30_010),
                turnID: turnID,
                itemID: "u1",
                timelineOrdinal: 0,
                turnLifecycle: .completed,
                isTimestampFallback: false
            ),
            CodexHistoryMessage(
                id: "appserver:\(turnID):c1",
                role: "assistant",
                kind: .commentary,
                content: "我先检查状态判断",
                createdAt: Date(timeIntervalSince1970: 30_020),
                turnID: turnID,
                itemID: "c1",
                timelineOrdinal: 1,
                turnLifecycle: .completed,
                isTimestampFallback: false
            ),
            CodexHistoryMessage(
                id: "appserver:\(turnID):t1",
                role: "system",
                kind: .commandSummary,
                content: "检查日志",
                activityPayload: ConversationActivityPayload(
                    category: .runCommand,
                    displayTitle: "检查日志",
                    status: "failed"
                ),
                createdAt: Date(timeIntervalSince1970: 30_025),
                turnID: turnID,
                itemID: "t1",
                timelineOrdinal: 2,
                turnLifecycle: .completed,
                isTimestampFallback: false
            ),
            CodexHistoryMessage(
                id: "appserver:\(turnID):c2",
                role: "assistant",
                kind: .commentary,
                content: "查到了：最多等 8 秒",
                createdAt: Date(timeIntervalSince1970: 30_030),
                turnID: turnID,
                itemID: "c2",
                timelineOrdinal: 3,
                turnLifecycle: .completed,
                isTimestampFallback: false
            ),
            CodexHistoryMessage(
                id: "appserver:\(turnID):f1",
                role: "assistant",
                kind: .message,
                content: "最终结论：已定位问题",
                createdAt: Date(timeIntervalSince1970: 30_040),
                turnID: turnID,
                itemID: "f1",
                timelineOrdinal: 4,
                turnLifecycle: .completed,
                isTimestampFallback: false
            ),
        ]

        mock.latestTurnHandler = { _ in
            HistoryMessagesPage(
                messages: [summaryUser, summaryFinal],
                itemContinuations: [continuation],
                turnStates: [HistoryTurnState(id: turnID, lifecycle: .completed)]
            )
        }
        mock.historyTurnItemsHandler = { _, _ in
            HistoryTurnItemsPage(
                messages: canonicalItems,
                itemIDs: Set(canonicalItems.compactMap(\.itemID)),
                continuation: nil
            )
        }

        var released = held
        released.writerHeldElsewhere = false
        released.externalSyncState = ExternalSessionSyncState(
            activity: .idle,
            transcriptRevision: "v1:20:30040",
            lastSyncReason: .released
        )
        store.applyLiveSessionIndexUpdate(released)

        try await waitUntil {
            store.conversationStore.messages(for: held.id).count == canonicalItems.count
        }
        let messages = store.conversationStore.messages(for: held.id)
        XCTAssertEqual(
            messages.map(\.itemID),
            ["u1", "c1", "t1", "c2", "f1"],
            "最终答复必须留在中间汇报与工具过程之后，不能被 summary 锁在前面"
        )
        XCTAssertEqual(messages.last?.timelineOrdinal, 4)
        XCTAssertEqual(messages.first?.isTimestampFallback, false)
    }

    @MainActor
    func testExternalLiveSyncDefersPartialItemsForCompletedTurnUntilAllPagesArrive() async throws {
        let (store, mock, project) = makeRichMockTestStore()
        var currentNow = Date(timeIntervalSince1970: 40_000)
        store.externalLiveSyncState.nowProvider = { currentNow }
        store.externalLiveSyncState.configuration = fastTestSyncConfiguration()

        var held = makeSession(
            id: "codex-completed-partial-items",
            projectID: project.id,
            title: "Codex Completed Partial Items",
            status: "history",
            source: "codex",
            runtimeProvider: "codex"
        )
        held.writerHeldElsewhere = true
        held.externalSyncState = ExternalSessionSyncState(
            activity: .busy,
            transcriptRevision: "v1:10:40000",
            lastSyncReason: .ownership
        )
        store.upsert(held)
        store.setSelectedSessionID(held.id)

        let turnID = "turn-completed-partial"
        let baseContinuation = HistoryTurnItemsContinuation(
            turnID: turnID,
            turn: ["id": .string(turnID), "status": .string("completed")],
            turnIndex: 0,
            itemOffset: 0,
            cursor: nil,
            pageLimit: 50,
            threadIsActive: false,
            isLatestTurn: true,
            hasVisibleUserMessageBefore: false
        )
        let summaryUser = CodexHistoryMessage(
            id: "appserver:\(turnID):u1",
            role: "user",
            content: "排查排序",
            createdAt: Date(timeIntervalSince1970: 40_010),
            turnID: turnID,
            itemID: "u1",
            turnLifecycle: .completed
        )
        let summaryFinal = CodexHistoryMessage(
            id: "appserver:\(turnID):f1",
            role: "assistant",
            kind: .message,
            content: "已完成排查",
            createdAt: Date(timeIntervalSince1970: 40_040),
            turnID: turnID,
            itemID: "f1",
            turnLifecycle: .completed
        )
        var failSecondPageOnce = true
        mock.latestTurnHandler = { _ in
            HistoryMessagesPage(
                messages: [summaryUser, summaryFinal],
                itemContinuations: [baseContinuation],
                turnStates: [HistoryTurnState(id: turnID, lifecycle: .completed)]
            )
        }
        mock.historyTurnItemsHandler = { _, continuation in
            switch continuation.cursor {
            case nil:
                let page1: [CodexHistoryMessage] = [
                    CodexHistoryMessage(
                        id: "appserver:\(turnID):u1",
                        role: "user",
                        content: "排查排序",
                        createdAt: Date(timeIntervalSince1970: 40_010),
                        turnID: turnID,
                        itemID: "u1",
                        timelineOrdinal: 0,
                        turnLifecycle: .completed
                    ),
                    CodexHistoryMessage(
                        id: "appserver:\(turnID):c1",
                        role: "assistant",
                        kind: .commentary,
                        content: "先看第一页过程",
                        createdAt: Date(timeIntervalSince1970: 40_020),
                        turnID: turnID,
                        itemID: "c1",
                        timelineOrdinal: 1,
                        turnLifecycle: .completed
                    ),
                ]
                return HistoryTurnItemsPage(
                    messages: page1,
                    itemIDs: ["u1", "c1"],
                    continuation: continuation.continuing(
                        cursor: "page-2",
                        loadedItemCount: page1.count,
                        hasVisibleUserMessage: true
                    )
                )
            case "page-2":
                if failSecondPageOnce {
                    failSecondPageOnce = false
                    throw CodexAppServerConnectionError.appServer(CodexAppServerError(
                        code: -32080,
                        message: "items budget limited",
                        data: .object([
                            "reason": .string("history_budget_limited"),
                            "retryAfterMs": .int(50),
                        ])
                    ))
                }
                let page2: [CodexHistoryMessage] = [
                    CodexHistoryMessage(
                        id: "appserver:\(turnID):f1",
                        role: "assistant",
                        kind: .message,
                        content: "已完成排查",
                        createdAt: Date(timeIntervalSince1970: 40_040),
                        turnID: turnID,
                        itemID: "f1",
                        timelineOrdinal: 2,
                        turnLifecycle: .completed
                    ),
                ]
                return HistoryTurnItemsPage(
                    messages: page2,
                    itemIDs: ["f1"],
                    continuation: nil
                )
            default:
                XCTFail("Unexpected cursor: \(String(describing: continuation.cursor))")
                return HistoryTurnItemsPage(messages: [], itemIDs: [], continuation: nil)
            }
        }

        var completedUpdate = held
        completedUpdate.externalSyncState = ExternalSessionSyncState(
            activity: .idle,
            transcriptRevision: "v1:20:40040",
            lastSyncReason: .transcriptGrowth
        )
        store.applyLiveSessionIndexUpdate(completedUpdate)

        try await waitUntil {
            mock.requestedItemCursors == [nil, "page-2"]
                && store.externalLiveSyncState.trackersBySessionID[held.id]?.inFlightTask == nil
        }
        XCTAssertEqual(
            store.conversationStore.messages(for: held.id).map(\.itemID),
            ["u1", "f1"],
            "已完成轮次第二页失败时不能把半截过程页混到 summary 最终答复后面"
        )

        currentNow = currentNow.addingTimeInterval(1)
        try await waitUntil {
            store.conversationStore.messages(for: held.id).map(\.itemID) == ["u1", "c1", "f1"]
        }
    }

    @MainActor
    func testExternalLiveSyncFlushesAccumulatedActiveTurnItemsBeforeLeavingOnItemPageError() async throws {
        let (store, mock, project) = makeRichMockTestStore()
        var currentNow = Date(timeIntervalSince1970: 50_000)
        store.externalLiveSyncState.nowProvider = { currentNow }
        store.externalLiveSyncState.configuration = fastTestSyncConfiguration()

        var held = makeSession(
            id: "codex-active-partial-flush",
            projectID: project.id,
            title: "Codex Active Partial Flush",
            status: "history",
            source: "codex",
            runtimeProvider: "codex"
        )
        held.writerHeldElsewhere = true
        held.externalSyncState = ExternalSessionSyncState(
            activity: .busy,
            transcriptRevision: "v1:10:50000",
            lastSyncReason: .ownership
        )
        store.upsert(held)
        store.setSelectedSessionID(held.id)

        let turnID = "turn-active-partial"
        let baseContinuation = HistoryTurnItemsContinuation(
            turnID: turnID,
            turn: ["id": .string(turnID), "status": .string("inProgress")],
            turnIndex: 0,
            itemOffset: 0,
            cursor: nil,
            pageLimit: 50,
            threadIsActive: true,
            isLatestTurn: true,
            hasVisibleUserMessageBefore: false
        )
        let summaryUser = CodexHistoryMessage(
            id: "appserver:\(turnID):u1",
            role: "user",
            content: "执行多页任务",
            createdAt: Date(timeIntervalSince1970: 50_010),
            turnID: turnID,
            itemID: "u1",
            turnLifecycle: .inProgress
        )
        var failSecondPageOnce = true
        mock.latestTurnHandler = { _ in
            HistoryMessagesPage(
                messages: [summaryUser],
                itemContinuations: [baseContinuation],
                turnStates: [HistoryTurnState(id: turnID, lifecycle: .inProgress)]
            )
        }
        mock.historyTurnItemsHandler = { _, continuation in
            switch continuation.cursor {
            case nil:
                let page1: [CodexHistoryMessage] = [
                    CodexHistoryMessage(
                        id: "appserver:\(turnID):u1",
                        role: "user",
                        content: "执行多页任务",
                        createdAt: Date(timeIntervalSince1970: 50_010),
                        turnID: turnID,
                        itemID: "u1",
                        timelineOrdinal: 0,
                        turnLifecycle: .inProgress
                    ),
                    CodexHistoryMessage(
                        id: "appserver:\(turnID):c1",
                        role: "assistant",
                        kind: .commentary,
                        content: "第一页已拉到的进度",
                        createdAt: Date(timeIntervalSince1970: 50_020),
                        turnID: turnID,
                        itemID: "c1",
                        timelineOrdinal: 1,
                        turnLifecycle: .inProgress
                    ),
                ]
                return HistoryTurnItemsPage(
                    messages: page1,
                    itemIDs: ["u1", "c1"],
                    continuation: continuation.continuing(
                        cursor: "active-page-2",
                        loadedItemCount: page1.count,
                        hasVisibleUserMessage: true
                    )
                )
            case "active-page-2":
                if failSecondPageOnce {
                    failSecondPageOnce = false
                    throw CodexAppServerConnectionError.appServer(CodexAppServerError(
                        code: -32080,
                        message: "items budget limited",
                        data: .object([
                            "reason": .string("history_budget_limited"),
                            "retryAfterMs": .int(50),
                        ])
                    ))
                }
                let page2: [CodexHistoryMessage] = [
                    CodexHistoryMessage(
                        id: "appserver:\(turnID):t2",
                        role: "system",
                        kind: .commandSummary,
                        content: "第二页命令",
                        activityPayload: ConversationActivityPayload(
                            category: .runCommand,
                            displayTitle: "第二页命令",
                            status: "completed"
                        ),
                        createdAt: Date(timeIntervalSince1970: 50_030),
                        turnID: turnID,
                        itemID: "t2",
                        timelineOrdinal: 2,
                        turnLifecycle: .inProgress
                    ),
                ]
                return HistoryTurnItemsPage(
                    messages: page2,
                    itemIDs: ["t2"],
                    continuation: nil
                )
            default:
                XCTFail("Unexpected cursor: \(String(describing: continuation.cursor))")
                return HistoryTurnItemsPage(messages: [], itemIDs: [], continuation: nil)
            }
        }

        var growth = held
        growth.externalSyncState = ExternalSessionSyncState(
            activity: .busy,
            transcriptRevision: "v1:20:50020",
            lastSyncReason: .transcriptGrowth
        )
        store.applyLiveSessionIndexUpdate(growth)

        try await waitUntil {
            mock.requestedItemCursors == [nil, "active-page-2"]
                && store.externalLiveSyncState.trackersBySessionID[held.id]?.inFlightTask == nil
        }
        XCTAssertEqual(
            store.conversationStore.messages(for: held.id).map(\.itemID),
            ["u1", "c1"],
            "进行中轮次第 2 页限流失败前，必须先合并已成功拉取的第 1 页内容"
        )
        XCTAssertNotEqual(
            store.externalLiveSyncState.trackersBySessionID[held.id]?.lastSyncedTranscriptRevision,
            "v1:20:50020"
        )
        XCTAssertEqual(store.externalLiveSyncState.trackersBySessionID[held.id]?.hasPendingEventSync, true)

        currentNow = currentNow.addingTimeInterval(1)
        try await waitUntil {
            store.externalLiveSyncState.trackersBySessionID[held.id]?.lastSyncedTranscriptRevision == "v1:20:50020"
                && store.conversationStore.messages(for: held.id).map(\.itemID) == ["u1", "c1", "t2"]
        }
    }

    @MainActor
    func testExternalLiveSyncFallsBackToFullHistoryWhenCompletedTurnExceedsItemPageCap() async throws {
        let (store, mock, project) = makeRichMockTestStore()
        var currentNow = Date(timeIntervalSince1970: 60_000)
        store.externalLiveSyncState.nowProvider = { currentNow }
        var config = fastTestSyncConfiguration()
        config.maxItemContinuationPagesPerTurn = 1
        store.externalLiveSyncState.configuration = config

        var held = makeSession(
            id: "codex-completed-page-cap",
            projectID: project.id,
            title: "Codex Completed Page Cap",
            status: "history",
            source: "codex",
            runtimeProvider: "codex"
        )
        held.writerHeldElsewhere = true
        held.externalSyncState = ExternalSessionSyncState(
            activity: .busy,
            transcriptRevision: "v1:10:60000",
            lastSyncReason: .ownership
        )
        store.upsert(held)
        store.setSelectedSessionID(held.id)

        let turnID = "turn-completed-cap"
        let baseContinuation = HistoryTurnItemsContinuation(
            turnID: turnID,
            turn: ["id": .string(turnID), "status": .string("completed")],
            turnIndex: 0,
            itemOffset: 0,
            cursor: nil,
            pageLimit: 50,
            threadIsActive: false,
            isLatestTurn: true,
            hasVisibleUserMessageBefore: false
        )
        let summaryUser = CodexHistoryMessage(
            id: "appserver:\(turnID):u1",
            role: "user",
            content: "超大已完成轮次",
            createdAt: Date(timeIntervalSince1970: 60_010),
            turnID: turnID,
            itemID: "u1",
            turnLifecycle: .completed
        )
        let summaryFinal = CodexHistoryMessage(
            id: "appserver:\(turnID):f1",
            role: "assistant",
            kind: .message,
            content: "超大轮次最终答复",
            createdAt: Date(timeIntervalSince1970: 60_040),
            turnID: turnID,
            itemID: "f1",
            turnLifecycle: .completed
        )
        let fullSummaryPage = HistoryMessagesPage(
            messages: [summaryUser, summaryFinal],
            itemContinuations: [baseContinuation],
            turnStates: [HistoryTurnState(id: turnID, lifecycle: .completed)]
        )
        var fullHistoryReloadCount = 0
        mock.latestTurnHandler = { _ in fullSummaryPage }
        mock.messagesPageHandler = { _, _, _, _ in
            fullHistoryReloadCount += 1
            return fullSummaryPage
        }
        mock.historyTurnItemsHandler = { _, continuation in
            switch continuation.cursor {
            case nil:
                let page1: [CodexHistoryMessage] = [
                    CodexHistoryMessage(
                        id: "appserver:\(turnID):u1",
                        role: "user",
                        content: "超大已完成轮次",
                        createdAt: Date(timeIntervalSince1970: 60_010),
                        turnID: turnID,
                        itemID: "u1",
                        timelineOrdinal: 0,
                        turnLifecycle: .completed
                    ),
                    CodexHistoryMessage(
                        id: "appserver:\(turnID):c1",
                        role: "assistant",
                        kind: .commentary,
                        content: "第 1 页中间汇报",
                        createdAt: Date(timeIntervalSince1970: 60_020),
                        turnID: turnID,
                        itemID: "c1",
                        timelineOrdinal: 1,
                        turnLifecycle: .completed
                    ),
                ]
                return HistoryTurnItemsPage(
                    messages: page1,
                    itemIDs: ["u1", "c1"],
                    continuation: continuation.continuing(
                        cursor: "cap-page-2",
                        loadedItemCount: page1.count,
                        hasVisibleUserMessage: true
                    )
                )
            case "cap-page-2":
                let page2: [CodexHistoryMessage] = [
                    CodexHistoryMessage(
                        id: "appserver:\(turnID):t1",
                        role: "system",
                        kind: .commandSummary,
                        content: "第 2 页工具步骤",
                        activityPayload: ConversationActivityPayload(
                            category: .runCommand,
                            displayTitle: "第 2 页工具步骤",
                            status: "completed"
                        ),
                        createdAt: Date(timeIntervalSince1970: 60_030),
                        turnID: turnID,
                        itemID: "t1",
                        timelineOrdinal: 2,
                        turnLifecycle: .completed
                    ),
                    CodexHistoryMessage(
                        id: "appserver:\(turnID):f1",
                        role: "assistant",
                        kind: .message,
                        content: "超大轮次最终答复",
                        createdAt: Date(timeIntervalSince1970: 60_040),
                        turnID: turnID,
                        itemID: "f1",
                        timelineOrdinal: 3,
                        turnLifecycle: .completed
                    ),
                ]
                return HistoryTurnItemsPage(
                    messages: page2,
                    itemIDs: ["t1", "f1"],
                    continuation: nil
                )
            default:
                XCTFail("Unexpected cursor: \(String(describing: continuation.cursor))")
                return HistoryTurnItemsPage(messages: [], itemIDs: [], continuation: nil)
            }
        }

        // 1) 旁观态增量同步命中单次页数上限：回退全量历史加载，经 HistoryItemEnrichment 拉齐全部页并按规范顺序合并。
        var completedUpdate = held
        completedUpdate.externalSyncState = ExternalSessionSyncState(
            activity: .idle,
            transcriptRevision: "v1:30:60040",
            lastSyncReason: .transcriptGrowth
        )
        store.applyLiveSessionIndexUpdate(completedUpdate)

        try await waitUntil {
            fullHistoryReloadCount == 1
                && store.conversationStore.messages(for: held.id).map(\.itemID) == ["u1", "c1", "t1", "f1"]
        }
        XCTAssertEqual(
            store.externalLiveSyncState.trackersBySessionID[held.id]?.lastSyncedTranscriptRevision,
            "v1:30:60040"
        )

        // 2) 释放终态对齐命中单次页数上限：同样回退全量历史加载，不能停在 summary。
        store.conversationStore.replaceHistorySnapshot([], sessionID: held.id)
        currentNow = currentNow.addingTimeInterval(20)
        var released = completedUpdate
        released.writerHeldElsewhere = false
        released.externalSyncState = ExternalSessionSyncState(
            activity: .idle,
            transcriptRevision: "v1:40:60050",
            lastSyncReason: .released
        )
        store.applyLiveSessionIndexUpdate(released)

        try await waitUntil {
            fullHistoryReloadCount == 2
                && store.conversationStore.messages(for: held.id).map(\.itemID) == ["u1", "c1", "t1", "f1"]
        }
    }

    @MainActor
    func testAgyRepeatedReleaseAlignsOncePerRevisionAndResetsOnReacquire() async throws {
        let (store, box, project) = makeTestStore()
        store.externalLiveSyncState.configuration = fastTestSyncConfiguration()
        var row = makeSession(
            id: "agy-replay", projectID: project.id, title: "AGY",
            status: "history", source: "agy", runtimeProvider: "agy"
        )
        row.canAcceptDirectInput = true
        store.upsert(row)
        store.setSelectedSessionID(row.id)
        var reads = 0
        box.handler = { _ in
            reads += 1
            try await Task.sleep(nanoseconds: 30_000_000)
            return HistoryMessagesPage(messages: [])
        }
        row.externalSyncState = ExternalSessionSyncState(
            activity: .idle, transcriptRevision: "release-1", lastSyncReason: .released
        )
        store.applyLiveSessionIndexUpdate(row)
        try await waitUntil { reads == 1 }
        for _ in 0..<64 {
            store.applyLiveSessionIndexUpdate(row)
            await Task.yield()
        }
        try await waitUntil { store.externalLiveSyncState.releaseTasksBySessionID[row.id] == nil }
        XCTAssertEqual(reads, 1, "同一批回放只需一次终态对账")
        store.applyLiveSessionIndexUpdate(row)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(reads, 1, "行内清除持有信息后仍能识别重复释放")
        store.applyWebSocketStatus(.connected, sessionID: row.id)
        store.applyLiveSessionIndexUpdate(row)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(reads, 1, "同一会话重连后重放相同释放，不应再次请求历史")
        row.externalSyncState?.transcriptRevision = "release-2"
        store.applyLiveSessionIndexUpdate(row)
        try await waitUntil { reads >= 2 && store.externalLiveSyncState.releaseTasksBySessionID[row.id] == nil }
        XCTAssertEqual(reads, 2)
        var held = row
        held.canAcceptDirectInput = false
        held.claudeOwner = ClaudeSessionOwner(entrypoint: "cli", kind: "interactive", status: "busy", pid: 42)
        held.externalSyncState = ExternalSessionSyncState(activity: .busy, lastSyncReason: .ownership)
        store.applyLiveSessionIndexUpdate(held)
        store.applyLiveSessionIndexUpdate(row)
        try await waitUntil { reads >= 3 }
        XCTAssertEqual(reads, 3, "重新占用后，即使版本不变也必须重新确认终态")
        store.stopAllExternalLiveSync()
    }

    @MainActor
    func testAgyNetworkLossPreservesCompletedReleaseAndLimitsOnlyForSameSelection() async throws {
        var row = makeSession(
            id: "agy-restore", projectID: "proj-1", title: "AGY",
            status: "history", source: "agy", runtimeProvider: "agy"
        )
        row.canAcceptDirectInput = true
        let (store, box, _) = makeTestStore(sessions: [row])
        defer { store.stopAllExternalLiveSync() }
        store.externalLiveSyncState.configuration = fastTestSyncConfiguration()
        store.upsert(row)
        store.setSelectedSessionID(row.id)
        var reads: [Date] = []
        box.handler = { _ in
            reads.append(Date())
            if reads.count == 2 {
                throw CodexAppServerConnectionError.appServer(CodexAppServerError(
                    code: -32080, message: "history budget limited",
                    data: .object(["reason": .string("history_budget_limited"), "retryAfterMs": .int(400)])
                ))
            }
            return HistoryMessagesPage(messages: [])
        }
        func release(_ revision: String) {
            row.externalSyncState = ExternalSessionSyncState(
                activity: .idle, transcriptRevision: revision, lastSyncReason: .released
            )
            store.applyLiveSessionIndexUpdate(row)
        }
        func reconnect(_ sequence: UInt64) async {
            store.applyNetworkReachabilityStatus(.init(sequence: sequence, status: .unsatisfied))
            XCTAssertTrue(store.isNetworkUnavailable)
            XCTAssertNil(store.externalLiveSyncState.releaseTasksBySessionID[row.id])
            store.applyNetworkReachabilityStatus(.init(sequence: sequence + 1, status: .satisfied))
            await store.networkRecoveryTask?.value
            XCTAssertEqual(store.selectedSessionID, row.id)
        }
        release("r1")
        try await waitUntil { reads.count == 1 && store.externalLiveSyncState.releaseTasksBySessionID[row.id] == nil }
        await reconnect(11)
        release("r1")
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(reads.count, 1, "系统在线后重放同一版本不应重复对账")
        store.suspendForBackground()
        await store.resumeFromForeground(resumesRemoteWork: false)
        release("r1")
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(reads.count, 1, "回到前台不应重新读取已经完成的版本")
        release("r2")
        try await waitUntil { reads.count >= 2 }
        await reconnect(13)
        try await waitUntil { reads.count >= 3 && store.externalLiveSyncState.releaseTasksBySessionID[row.id] == nil }
        XCTAssertEqual(store.externalLiveSyncState.agyRelease?.completed?.transcriptRevision, "r2")
        XCTAssertGreaterThanOrEqual(reads[2].timeIntervalSince(reads[1]), 0.39, "恢复网络时仍要遵守电脑的限流")
        release("r3")
        try await waitUntil { reads.count >= 4 }
        XCTAssertEqual(reads.count, 4)
        store.setSelectedSessionID(nil)
        XCTAssertNil(store.externalLiveSyncState.agyRelease)
    }

    @MainActor
    func testAgyReleaseRetransmittedDuringTimeoutRetriesOnceAndCommitsLatest() async throws {
        let (store, box, project) = makeTestStore()
        defer { store.stopAllExternalLiveSync() }
        store.externalLiveSyncState.configuration = fastTestSyncConfiguration()
        var row = makeSession(
            id: "agy-release-timeout", projectID: project.id, title: "AGY",
            status: "history", source: "agy", runtimeProvider: "agy"
        )
        row.canAcceptDirectInput = true
        store.upsert(row)
        store.setSelectedSessionID(row.id)
        row.externalSyncState = ExternalSessionSyncState(
            activity: .idle, transcriptRevision: "r1", lastSyncReason: .released
        )
        var reads = 0
        var resumeFirst: CheckedContinuation<Void, Never>?
        box.handler = { _ in
            reads += 1
            if reads == 1 {
                await withCheckedContinuation { resumeFirst = $0 }
                throw URLError(.timedOut)
            }
            return HistoryMessagesPage(messages: [])
        }
        store.applyLiveSessionIndexUpdate(row)
        try await waitUntil { resumeFirst != nil }
        for _ in 0..<10 { store.applyLiveSessionIndexUpdate(row) }
        resumeFirst?.resume()
        try await waitUntil { store.externalLiveSyncState.releaseTasksBySessionID[row.id] == nil }
        XCTAssertEqual(reads, 2, "在途请求超时后不能丢掉重复到达的释放通知")
        XCTAssertEqual(store.externalLiveSyncState.agyRelease?.completed?.transcriptRevision, "r1")
    }

    @MainActor
    func testAgyReleaseSharesBackoffAndCancelsOnSelectionChange() async throws {
        let (store, box, project) = makeTestStore()
        store.externalLiveSyncState.configuration = fastTestSyncConfiguration()
        var row = makeSession(
            id: "agy-backoff", projectID: project.id, title: "AGY",
            status: "history", source: "agy", runtimeProvider: "agy"
        )
        row.canAcceptDirectInput = true
        store.upsert(row)
        store.setSelectedSessionID(row.id)
        var reads: [Date] = []
        box.handler = { _ in
            reads.append(Date())
            throw CodexAppServerConnectionError.appServer(CodexAppServerError(
                code: -32080, message: "history budget limited",
                data: .object(["reason": .string("history_budget_limited"), "retryAfterMs": .int(200)])
            ))
        }
        row.externalSyncState = ExternalSessionSyncState(
            activity: .idle, transcriptRevision: "r1", lastSyncReason: .released
        )
        store.applyLiveSessionIndexUpdate(row)
        try await waitUntil { !reads.isEmpty }
        store.applyWebSocketStatus(.connected, sessionID: row.id)
        for index in 2...100 {
            row.externalSyncState?.transcriptRevision = "r" + String(index)
            store.applyLiveSessionIndexUpdate(row)
        }
        try await waitUntil { reads.count >= 2 }
        XCTAssertGreaterThanOrEqual(reads[1].timeIntervalSince(reads[0]), 0.19)
        store.setSelectedSessionID(nil)
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(reads.count, 2)
        XCTAssertNil(store.externalLiveSyncState.agyRelease)
        XCTAssertNil(store.externalLiveSyncState.releaseTasksBySessionID[row.id])
    }

    // MARK: - Helpers

    private final class LatestTurnHandlerBox: @unchecked Sendable {
        var handler: ((String) async throws -> HistoryMessagesPage?)?
    }

    private final class ExternalLiveSyncRichMockClient: SessionStoreAPIClient, @unchecked Sendable {
        private let lock = NSLock()
        private let projectsResult: [AgentProject]
        private let sessionsResult: [AgentSession]
        private var requestedCursorsStorage: [String?] = []
        private var requestedItemCursorsStorage: [String?] = []

        var latestTurnHandler: ((String) async throws -> HistoryMessagesPage?)?
        var messagesPageHandler: ((String, String?, Int?, HistoryMessagesPage.LoadMode) async throws -> HistoryMessagesPage)?
        var historyTurnItemsHandler: ((String, HistoryTurnItemsContinuation) async throws -> HistoryTurnItemsPage)?

        init(projects: [AgentProject], sessions: [AgentSession] = []) {
            self.projectsResult = projects
            self.sessionsResult = sessions
        }

        var requestedCursors: [String?] {
            lock.withLock { requestedCursorsStorage }
        }

        var requestedItemCursors: [String?] {
            lock.withLock { requestedItemCursorsStorage }
        }

        func resetItemRequestLog() {
            lock.withLock { requestedItemCursorsStorage.removeAll() }
        }

        func projects() async throws -> [AgentProject] { projectsResult }
        func sessions(projectID: String?, cursor: String?, limit: Int?) async throws -> [AgentSession] { sessionsResult }
        func session(id: String, afterSeq: EventSequence?) async throws -> SessionResponse {
            throw AgentAPIError.invalidResponse
        }
        func createSession(_ payload: CreateSessionRequest) async throws -> CreateSessionResponse {
            throw AgentAPIError.invalidResponse
        }
        func stopSession(id: String) async throws {}
        func messages(sessionID: String, before: String?, limit: Int?) async throws -> [CodexHistoryMessage] {
            try await messagesPage(sessionID: sessionID, before: before, limit: limit, loadMode: .full).messages
        }
        func messagesPage(sessionID: String, before: String?, limit: Int?) async throws -> HistoryMessagesPage {
            try await messagesPage(sessionID: sessionID, before: before, limit: limit, loadMode: .full)
        }
        func messagesPage(
            sessionID: String,
            before: String?,
            limit: Int?,
            loadMode: HistoryMessagesPage.LoadMode
        ) async throws -> HistoryMessagesPage {
            lock.withLock { requestedCursorsStorage.append(before) }
            if let messagesPageHandler {
                return try await messagesPageHandler(sessionID, before, limit, loadMode)
            }
            return HistoryMessagesPage(messages: [])
        }
        func latestTurnHistoryPage(sessionID: String) async throws -> HistoryMessagesPage? {
            if let latestTurnHandler {
                return try await latestTurnHandler(sessionID)
            }
            return HistoryMessagesPage(messages: [])
        }
        func historyTurnItemsPage(
            sessionID: String,
            continuation: HistoryTurnItemsContinuation
        ) async throws -> HistoryTurnItemsPage {
            lock.withLock { requestedItemCursorsStorage.append(continuation.cursor) }
            if let historyTurnItemsHandler {
                return try await historyTurnItemsHandler(sessionID, continuation)
            }
            return HistoryTurnItemsPage(messages: [], itemIDs: [], continuation: nil)
        }
    }

    @MainActor
    private func makeRichMockTestStore(
        sessions: [AgentSession] = []
    ) -> (SessionStore, ExternalLiveSyncRichMockClient, AgentProject) {
        let project = makeProject(id: "proj-1")
        let appStore = makeIsolatedAppStore()
        appStore.token = "test-token"
        let client = ExternalLiveSyncRichMockClient(projects: [project], sessions: sessions)
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            recentWorkspaceStore: makeRecentWorkspaceStore(
                workspaces: [AgentWorkspace(project: project)],
                endpoint: appStore.endpoint
            ),
            clientFactory: { client }
        )
        return (store, client, project)
    }

    @MainActor
    private func makeTestStore(sessions: [AgentSession] = []) -> (SessionStore, LatestTurnHandlerBox, AgentProject) {
        let project = makeProject(id: "proj-1")
        let appStore = makeIsolatedAppStore()
        appStore.token = "test-token"
        let handlerBox = LatestTurnHandlerBox()
        let client = MockSessionStoreClient(
            projects: [project],
            sessions: sessions,
            latestTurnHistoryHandler: { sessionID in
                if let handler = handlerBox.handler {
                    return try await handler(sessionID)
                }
                return HistoryMessagesPage(messages: [])
            }
        )
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            recentWorkspaceStore: makeRecentWorkspaceStore(
                workspaces: [AgentWorkspace(project: project)],
                endpoint: appStore.endpoint
            ),
            clientFactory: { client }
        )
        return (store, handlerBox, project)
    }

    private func fastTestSyncConfiguration() -> ExternalSessionLiveSyncConfiguration {
        ExternalSessionLiveSyncConfiguration(
            minEventSyncIntervalNanoseconds: 20_000_000,
            maxAutoSyncsPerBudgetWindow: 4,
            budgetWindowSeconds: 15.0,
            legacyBusyBackoffStepsNanoseconds: [25_000_000, 40_000_000],
            transientErrorBackoffStepsNanoseconds: [50_000_000, 100_000_000],
            defaultRateLimitBackoffNanoseconds: 100_000_000
        )
    }

    @MainActor
    private func waitUntil(
        timeoutNanoseconds: UInt64 = 2_000_000_000,
        condition: @escaping () -> Bool
    ) async throws {
        let start = DispatchTime.now().uptimeNanoseconds
        while !condition() {
            if DispatchTime.now().uptimeNanoseconds - start > timeoutNanoseconds {
                XCTFail("Timed out waiting for condition")
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

private extension ISO8601DateFormatter {
    static let fractionalSecondsTestFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}
