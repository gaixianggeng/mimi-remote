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
        store.setErrorMessage(L10n.text("ui.codex_active_writer_conflict"))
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

        XCTAssertFalse(store.hasActiveWriterConflict(sessionID: codexHeld.id), "Codex 释放后立即解除 writer 冲突卡")
        XCTAssertNil(store.errorMessage, "Codex 释放后必须同步清除过期的 writer 冲突错误横幅")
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

    // MARK: - Helpers

    private final class LatestTurnHandlerBox: @unchecked Sendable {
        var handler: ((String) async throws -> HistoryMessagesPage?)?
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
