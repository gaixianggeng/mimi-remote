import SnapshotTesting
import SwiftUI
import XCTest
@testable import MimiRemote

@MainActor
final class ConversationTimelineProviderPresentationSnapshotTests: SimplifiedChineseSnapshotTestCase {
    func testAssistantPortraitThumbnailInDarkConversation() async throws {
        let dependencies = makeDependencies()
        let store = dependencies.sessionStore
        let tokens = dependencies.themeStore.tokens(for: .dark)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 96, height: 208)).image { context in
            UIColor.systemIndigo.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 96, height: 208))
            UIColor.white.setFill()
            context.fill(CGRect(x: 8, y: 12, width: 80, height: 184))
        }
        let data = try XCTUnwrap(image.pngData())
        let url = "data:image/png;base64,\(data.base64EncodedString())"
        let source = ConversationImageSource.markdown(url)
        let decoded = await DataURLImageDecoder.image(
            from: url, cacheKey: source.id, profileID: store.mediaProfileScope,
            maxPixelSize: ConversationImagePreview.thumbnailPixels
        )
        XCTAssertNotNil(decoded)
        let preview = VStack(alignment: .leading, spacing: 10) {
            ConversationImagePreview(
                source: source, title: "截图",
                style: .make(role: .assistant, colorScheme: .dark, tokens: tokens)
            )
            Text("下方的正文").foregroundStyle(tokens.conversationPrimaryText)
        }
        .padding(16)
        .background(tokens.conversationCanvasBackground)
        .environmentObject(store)
        .environment(\.colorScheme, .dark)
        assertSnapshot(
            of: preview,
            as: .image(precision: 0.995, layout: .fixed(width: 392, height: 300),
                       traits: UITraitCollection(displayScale: 2))
        )
    }

    func testThreeLayerConversationAcrossLayouts() async throws {
        pinSnapshotTimeZoneToShanghai()
        for (name, width, detailed, scheme) in [
            ("phone-default", 390.0, false, ColorScheme.light),
            ("phone-detailed-dark", 390.0, true, ColorScheme.dark),
            ("ipad-default", 820.0, false, ColorScheme.light)
        ] {
            try await assertStabilizedConversationSnapshot(
                of: processConversation(width: width, detailed: detailed, scheme: scheme),
                size: CGSize(width: width, height: 640), precision: 0.995, scheme: scheme, named: name
            )
        }
    }

    /// #779 / #537：运行中的过程步骤紧凑排列，思考行直接显示内容，成功与进行中不再写成文字；
    /// 实时状态行固定在本轮所有步骤之后，分组头只保留静态标题。
    func testRunningProcessStepsStayCompactAboveLiveStatus() async throws {
        pinSnapshotTimeZoneToShanghai()
        for (name, scheme) in [("phone-dark", ColorScheme.dark), ("phone-light", ColorScheme.light)] {
            try await assertExpandedProcessSnapshot(
                of: try runningClaudeConversation(width: 390, scheme: scheme),
                size: CGSize(width: 390, height: 480), scheme: scheme, named: name,
                activityCount: 4, expectsLiveStatus: true
            )
        }
    }

    private func runningClaudeConversation(width: CGFloat, scheme: ColorScheme) throws -> some View {
        let dependencies = makeDependencies()
        let sessionStore = dependencies.sessionStore
        let store = sessionStore.conversationStore
        let date = Date(timeIntervalSince1970: 1_782_879_660)
        func step(
            _ category: ConversationActivityCategory, _ title: String, subtitle: String? = nil,
            status: String, content: String, preview: String? = nil, command: String? = nil
        ) -> CodexHistoryMessage {
            CodexHistoryMessage(
                role: "system",
                kind: category == .thinking ? .reasoningSummary : .commandSummary,
                content: content,
                activityPayload: ConversationActivityPayload(
                    category: category, displayTitle: title, subtitle: subtitle, status: status,
                    command: command, outputPreview: preview
                ),
                createdAt: date, turnID: "turn-live"
            )
        }
        let firstThought = "先读问题归档规则，再看模型列表从哪里合并了 Codex 模型。\n\n规则要求先查重。"
        let secondThought = "规则要求先查重，然后按关键词搜索相关问题。"
        let read = "cd /Users/me/code/mimi && cat docs/operations/agent-guides/issues.md && git log --oneline -3"
        let search = "git fetch -q origin && gh issue list --search 模型列表 --json number,title"
        store.setHistory([
            // 估算时间不能作为计时起点，实时状态只显示本轮阶段，不随录制时间变化。
            CodexHistoryMessage(
                role: "user", content: "模型列表里混进了 Codex 的模型，帮我查一下",
                createdAt: date, turnID: "turn-live", isTimestampFallback: true
            ),
            step(.thinking, L10n.text("ui.reasoning_summary"), subtitle: firstThought, status: "completed", content: firstThought),
            step(.runCommand, L10n.format("ui.run_value", read), status: "completed",
                 content: "# GitHub 问题归档与执行\n\n### 目标", preview: "# GitHub 问题归档与执行", command: read),
            step(.thinking, L10n.text("ui.reasoning_summary"), subtitle: secondThought, status: "completed", content: secondThought),
            step(.runCommand, L10n.format("ui.run_value", search), status: "inProgress", content: "", command: search)
        ], sessionID: "snapshot-running")
        let session = AgentSession(
            id: "snapshot-running", projectID: "mimi", project: "mimi", dir: "/Users/me/code/mimi",
            title: "模型列表混入 Codex 模型", status: "running", source: "claude", runtimeProvider: "claude",
            resumeID: "thread-snapshot-running", createdAt: date, updatedAt: date, activeTurnID: "turn-live"
        )
        sessionStore.sessions = [session]
        sessionStore.selectedSessionID = session.id
        sessionStore.sessionControlStateByID[session.id] = .takenOver
        sessionStore.webSocketStatusLease = HostSessionLease(hostScope: sessionStore.appStore.activeHostScope, sessionID: session.id)
        sessionStore.webSocketStatus = .connected
        let source = store.timelineSource(for: session.id)
        let status = try XCTUnwrap(sessionStore.timelineFrame(for: session.id, source: source)?.status)
        XCTAssertEqual(status.readiness, .live)
        XCTAssertNil(status.startedAt)
        XCTAssertNil(status.lastActivityAt)
        XCTAssertEqual(status.phase, .runningCommand)
        return ConversationTimelineView(
            layout: ConversationLayout(containerWidth: width, horizontalSizeClass: .compact)
        )
        .environmentObject(sessionStore)
        .environmentObject(store)
        .environmentObject(dependencies.themeStore)
        .environment(\.conversationDetailedTranscript, .constant(false))
        .environment(\.phoneConversationKeyboardVisible, false)
        .environment(\.horizontalSizeClass, .compact)
        .environment(\.scenePhase, .inactive)
        .environment(\.colorScheme, scheme)
        .background(dependencies.themeStore.tokens(for: scheme).conversationCanvasBackground)
        .hidingTopScrollEdgeForSnapshot()
        .frame(width: width, height: 480)
    }

    private func processConversation(width: CGFloat, detailed: Bool, scheme: ColorScheme) -> some View {
        let dependencies = makeDependencies()
        let store = dependencies.sessionStore.conversationStore
        let date = Date(timeIntervalSince1970: 1_782_879_660)
        let messages = [
            CodexHistoryMessage(role: "user", content: "简化会话展示，并保留完整过程。", createdAt: date, turnID: "turn"),
            CodexHistoryMessage(role: "assistant", kind: .commentary, content: "已检查会话结构，开始调整过程入口。", createdAt: date, turnID: "turn"),
            CodexHistoryMessage(role: "system", kind: .commandSummary, content: "所有定向测试通过。", activityPayload: ConversationActivityPayload(
                category: .runCommand, displayTitle: "验证会话展示", status: "completed", outputPreview: "测试通过"
            ), createdAt: date, turnID: "turn"),
            CodexHistoryMessage(role: "system", kind: .fileChangeSummary, content: "@@ -1 +1 @@\n-显示全部过程\n+按需展开过程", activityPayload: ConversationActivityPayload(
                category: .editFile, displayTitle: "修改 ConversationView.swift", status: "completed", filePaths: ["ConversationView.swift"]
            ), createdAt: date, turnID: "turn"),
            CodexHistoryMessage(role: "assistant", content: "已完成会话展示调整。\n\n默认保留答复，点击过程入口可查看每一步。", createdAt: date, turnID: "turn")
        ]
        store.setHistory(messages, sessionID: "snapshot-process")
        dependencies.sessionStore.sessions = [makeSession(
            id: "snapshot-process", projectID: "mimi", title: "会话展示", status: "completed", source: "codex"
        )]
        dependencies.sessionStore.selectedSessionID = "snapshot-process"
        return ConversationTimelineView(layout: ConversationLayout(
            containerWidth: width, horizontalSizeClass: width < 600 ? .compact : .regular
        ))
        .environmentObject(dependencies.sessionStore)
        .environmentObject(store)
        .environmentObject(dependencies.themeStore)
        .environment(\.conversationDetailedTranscript, .constant(detailed))
        .environment(\.phoneConversationKeyboardVisible, width < 600 ? false : nil)
        .environment(\.horizontalSizeClass, width < 600 ? .compact : .regular)
        .environment(\.colorScheme, scheme)
        .hidingTopScrollEdgeForSnapshot()
        .frame(width: width, height: 640)
    }

    /// #585：保留完整回合。只有时间线会把结构化问题分发给提问卡，并按同一会话的消息判定已回答。
    func testAsyncQuestionReplyRendersAsAnswerBubble() async throws {
        pinSnapshotTimeZoneToShanghai()
        let dependencies = makeDependencies()
        let sessionStore = dependencies.sessionStore
        let store = sessionStore.conversationStore
        let id = QuestionReplyFixture.threadID
        sessionStore.sessions = [makeSession(
            id: id, projectID: "mimi", title: "更新商店素材", status: "completed", source: "codex", resumeID: id
        )]
        sessionStore.selectedSessionID = id
        store.replaceHistorySnapshot(try await QuestionReplyFixture.fullHistory(), sessionID: id)
        let messages = store.messages(for: id)
        let rows = messages.filter {
            [QuestionReplyFixture.questionItemID, "user_reply", "user_follow_up"].contains($0.itemID ?? "")
        }
        XCTAssertEqual(rows.map(\.kind), [.message, .questionReply, .message])
        let message = try XCTUnwrap(rows.first)
        let question = try XCTUnwrap(message.activityPayload?.asyncQuestion)
        let progress = CodexAsyncQuestionProgress.make(question: question, message: message, messages: messages)
        XCTAssertEqual(question.questions.map(\.title), [QuestionReplyFixture.questionTitle])
        XCTAssertTrue(progress.isResolved(question))
        XCTAssertFalse(progress.isExpired)
        XCTAssertEqual(rows.first { $0.kind == .questionReply }?.content, QuestionReplyFixture.answer)
        let followUp = try XCTUnwrap(rows.last)
        XCTAssertEqual(followUp.userDelivery, .injected)
        XCTAssertEqual(ConversationUserMessagePresentation.displayContent(from: followUp.content), "可以先更新宣传图")
        let view = ConversationTimelineView(
            layout: ConversationLayout(containerWidth: 820, horizontalSizeClass: .regular)
        )
        .environmentObject(sessionStore)
        .environmentObject(store)
        .environmentObject(dependencies.themeStore)
        .environment(\.horizontalSizeClass, .regular)
        .environment(\.colorScheme, .light)
        .hidingTopScrollEdgeForSnapshot()

        try await assertStabilizedConversationSnapshot(
            of: view, size: CGSize(width: 820, height: 640), precision: 0.999
        )
    }

    func testCodexCompactAndDetailedActivityRows() {
        assertSnapshot(
            of: activityRows(provider: .codex),
            as: .image(
                precision: 0.98,
                layout: .fixed(width: 820, height: 560),
                traits: UITraitCollection(displayScale: 2)
            )
        )
    }

    func testClaudeCompactAndDetailedActivityRows() {
        assertSnapshot(
            of: activityRows(provider: .claude),
            as: .image(
                precision: 0.98,
                layout: .fixed(width: 820, height: 560),
                traits: UITraitCollection(displayScale: 2)
            )
        )
    }

    private func activityRows(provider: ConversationTimelineProvider) -> some View {
        let dependencies = makeDependencies()
        let layout = ConversationLayout(containerWidth: 772, horizontalSizeClass: .regular)
        let reasoning = message(
            id: "\(provider.rawValue)-reasoning",
            category: .thinking,
            title: "确认会话状态映射",
            content: "先核对 provider 与消息来源。\n\n然后逐项验证工具状态、完整输出和最终回答的顺序。",
            status: "completed"
        )
        let tool = message(
            id: "\(provider.rawValue)-tool",
            category: .toolCall,
            title: "读取远端配置",
            content: "配置读取完成。\nfeature_flag = enabled\ntimeout = 30",
            status: "completed",
            preview: "配置读取完成 · feature_flag = enabled"
        )
        let file = message(
            id: "\(provider.rawValue)-file",
            category: .editFile,
            title: "修改 ConversationView.swift",
            content: "@@ -42,2 +42,2 @@\n-旧展示\n+新展示",
            status: "completed",
            paths: ["ios/MimiRemote/ConversationView.swift"]
        )
        let failure = message(
            id: "\(provider.rawValue)-failure",
            category: .toolCall,
            title: "调用 MCP 工具",
            content: "permission denied\n请检查当前工具授权。",
            status: "failed",
            preview: "permission denied"
        )

        return VStack(alignment: .leading, spacing: 8) {
            ConversationActivityRow(
                message: reasoning,
                layout: layout,
                provider: provider,
                showsDetailedTranscript: false,
                isExpanded: false,
                toggle: {}
            )
            ConversationActivityRow(
                message: tool,
                layout: layout,
                provider: provider,
                showsDetailedTranscript: false,
                isExpanded: false,
                toggle: {}
            )
            ConversationActivityRow(
                message: provider == .codex ? file : failure,
                layout: layout,
                provider: provider,
                showsDetailedTranscript: false,
                isExpanded: true,
                toggle: {}
            )
            ConversationActivityRow(
                message: reasoning,
                layout: layout,
                provider: provider,
                showsDetailedTranscript: true,
                isExpanded: true,
                toggle: {}
            )
            Spacer(minLength: 0)
        }
        .padding(24)
        .environmentObject(dependencies.sessionStore)
        .environmentObject(dependencies.themeStore)
        .environment(\.colorScheme, .light)
        .background(dependencies.themeStore.tokens(for: .light).background)
    }

    private func message(
        id: String,
        category: ConversationActivityCategory,
        title: String,
        content: String,
        status: String,
        preview: String? = nil,
        paths: [String] = []
    ) -> ConversationMessage {
        ConversationMessage(
            stableID: id,
            turnID: "snapshot-turn",
            role: .system,
            kind: category == .editFile ? .fileChangeSummary : category == .thinking ? .reasoningSummary : .commandSummary,
            content: content,
            sendStatus: .confirmed,
            activityPayload: ConversationActivityPayload(
                category: category,
                displayTitle: title,
                subtitle: category == .thinking ? title : nil,
                status: status,
                filePaths: paths,
                outputPreview: preview
            ),
            turnLifecycle: .completed
        )
    }

    // MARK: - 时间线等待提示（#782）

    private enum WaitingHint: String, CaseIterable {
        /// 运行中、首次历史补齐尚未订阅：实时状态行显示「正在恢复会话…」。
        case restoringRunning = "restoring-running"
        /// 已完成会话补齐历史：同一样式显示「正在加载会话记录」。
        case loadingCompleted = "loading-completed"
        /// 运行中已连接、后台仍在刷新历史：尾部只有实时状态行。
        case refreshingLive = "refreshing-live"
    }

    private struct WaitingHintFixture {
        let view: AnyView
        let sessionStore: SessionStore
        let sessionID: SessionID
        let completedSession: AgentSession
    }

    /// #782：等待提示统一为实时状态行的圆点 + 灰字，不用胶囊和系统转圈；
    /// 运行中后台刷新历史时，时间线尾部只有一行。
    func testTimelineWaitingHintsShareLiveStatusStyle() async throws {
        for hint in WaitingHint.allCases {
            try await assertStabilizedConversationSnapshot(
                of: makeWaitingHintFixture(hint).view,
                size: CGSize(width: 390, height: 420),
                named: hint.rawValue,
                // 三种状态只有尾部短文案不同，整图精度无法区分它们。
                checking: { _ in [CGRect(x: 40, y: 375, width: 126, height: 24)] }
            )
        }
    }

    /// #782：本轮结束而历史仍在补齐时，尾部提示原地换成加载提示，不增减行、不离开底部；
    /// 补齐后提示消失仍贴底。
    func testTailWaitingHintSwitchKeepsRowHeightAndBottomPin() async throws {
        let fixture = makeWaitingHintFixture(.refreshingLive)
        let host = UIHostingController(rootView: fixture.view.environment(\.accessibilityEnabled, true))
        host.safeAreaRegions = []
        let windowScene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        let previous = windowScene.keyWindow
        let window = UIWindow(windowScene: windowScene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 420)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previous?.makeKey()
        }

        // 两种提示的高度相同。只查当前可见的行，避免把等待复用的旧单元格也计入。
        func showsHint(_ id: String, in scroll: UIScrollView) -> Bool {
            guard let list = scroll as? UICollectionView else { return false }
            return list.visibleCells.contains { findAccessibilityElement(identifier: id, in: $0) != nil }
        }
        let live = try await waitForConversationTimelineAtBottom(in: host.view) {
            showsHint(ConversationLiveStatusRow.accessibilityIdentifier, in: $0)
        }
        let liveContentHeight = live.contentSize.height
        let liveRowCount = try XCTUnwrap(live as? UICollectionView).numberOfItems(inSection: 0)

        fixture.sessionStore.sessions = [fixture.completedSession]
        let loading = try await waitForConversationTimelineAtBottom(in: host.view) {
            showsHint(ConversationLiveStatusRow.historyLoadingAccessibilityIdentifier, in: $0)
        }
        XCTAssertEqual(loading.contentSize.height, liveContentHeight, accuracy: 1, "实时状态换成加载提示不能增减行")
        XCTAssertEqual((loading as? UICollectionView)?.numberOfItems(inSection: 0), liveRowCount)

        fixture.sessionStore.hideHistoryLoading(sessionID: fixture.sessionID)
        _ = try await waitForConversationTimelineAtBottom(in: host.view) {
            $0.contentSize.height < liveContentHeight - 1
                && ($0 as? UICollectionView)?.numberOfItems(inSection: 0) == liveRowCount - 1
                && !showsHint(ConversationLiveStatusRow.historyLoadingAccessibilityIdentifier, in: $0)
        }
    }

    private func makeWaitingHintFixture(_ hint: WaitingHint) -> WaitingHintFixture {
        let dependencies = makeDependencies()
        let sessionStore = dependencies.sessionStore
        let store = sessionStore.conversationStore
        let sessionID: SessionID = "snapshot-waiting-hint"
        let date = Date(timeIntervalSince1970: 1_782_879_660)
        store.setHistory((1...4).flatMap { turn in [
            CodexHistoryMessage(
                role: "user", content: "第 \(turn) 轮：会话里的等待提示为什么有两种样式？",
                createdAt: date, turnID: "turn-\(turn)"
            ),
            CodexHistoryMessage(
                role: "assistant",
                content: "已核对时间线尾部的提示行。\n\n恢复会话与加载记录共用同一行样式，运行中只保留实时状态。",
                createdAt: date, turnID: "turn-\(turn)"
            )
        ] }, sessionID: sessionID)
        func session(status: String, activeTurnID: TurnID?) -> AgentSession {
            AgentSession(
                id: sessionID, projectID: "mimi", project: "mimi", dir: "/Users/me/code/mimi",
                title: "等待提示", status: status, source: "codex", runtimeProvider: "codex",
                resumeID: "thread-\(sessionID)", createdAt: date, updatedAt: date, activeTurnID: activeTurnID
            )
        }
        // 新一轮还没有消息：状态行不带时长，快照不随当前时间变化。
        let running = session(status: "running", activeTurnID: "turn-5")
        let completed = session(status: "completed", activeTurnID: nil)
        switch hint {
        case .restoringRunning:
            sessionStore.sessions = [running]
            sessionStore.historyLoadJobsBySessionID[sessionID] = pendingHistoryLoadJob(for: running)
            XCTAssertEqual(sessionStore.conversationReadiness(for: running), .loadingHistory)
        case .loadingCompleted:
            sessionStore.sessions = [completed]
        case .refreshingLive:
            sessionStore.sessions = [running]
            sessionStore.webSocketStatusLease = HostSessionLease(
                hostScope: sessionStore.appStore.activeHostScope, sessionID: sessionID
            )
            sessionStore.webSocketStatus = .connected
            XCTAssertEqual(sessionStore.conversationReadiness(for: running), .live)
        }
        sessionStore.showHistoryLoading(sessionID: sessionID)
        let view = ConversationTimelineView(
            layout: ConversationLayout(containerWidth: 390, horizontalSizeClass: .compact),
            sessionID: sessionID
        )
        .environmentObject(sessionStore)
        .environmentObject(store)
        .environmentObject(dependencies.themeStore)
        .environment(\.conversationDetailedTranscript, .constant(false))
        .environment(\.colorScheme, .light)
        // 圆点动画只在前台活跃时运行；固定为非活跃，快照截到静止的四点图标。
        .environment(\.scenePhase, .inactive)
        .background(dependencies.themeStore.tokens(for: .light).conversationCanvasBackground)
        .hidingTopScrollEdgeForSnapshot()
        .frame(width: 390, height: 420)
        return WaitingHintFixture(
            view: AnyView(view), sessionStore: sessionStore, sessionID: sessionID, completedSession: completed
        )
    }

    private func pendingHistoryLoadJob(for session: AgentSession) -> HistoryLoadJob {
        HistoryLoadJob(
            token: 1,
            sessionSignature: HistoryLoadSignature(session: session),
            loadMode: .full,
            cachePolicy: .reuseRecent,
            recoveryGeneration: nil,
            allowPolicyRetry: false,
            policyRetryAttempt: 0,
            fullTurnPageLimit: nil,
            task: Task { throw CancellationError() },
            showsProgress: true,
            requiresForegroundReporting: false,
            foregroundSuccessStatusMessage: nil,
            foregroundSelectionLease: nil
        )
    }

    func testUserMessageFooterStatesStayUnifiedOnSingleLine() async throws {
        let dependencies = makeDependencies()
        let time = Date(timeIntervalSince1970: 1_751_343_660)
        let layout = ConversationLayout(containerWidth: 390, horizontalSizeClass: .compact)
        let skill = SkillCapability(
            name: "review",
            description: "检查改动与风险",
            scope: "user",
            path: "/workspace/skills/review",
            enabled: true
        )
        let rows: [(ConversationMessage, Bool)] = [
            (
                ConversationMessage(
                    role: .user, content: "帮我看下线上日志",
                    createdAt: time, sendStatus: .confirmed, isTimestampFallback: true
                ),
                false
            ),
            (
                ConversationMessage(
                    clientMessageID: "confirmed-input", role: .user, content: "检查这次改动",
                    createdAt: time, sendStatus: .confirmed,
                    turnPayload: CodexAppServerTurnPayload(input: [
                        .text("检查这次改动"),
                        .skill(name: skill.name, path: skill.path)
                    ])
                ),
                false
            ),
            (
                ConversationMessage(
                    role: .user, content: "这条刚送达",
                    createdAt: time, sendStatus: .sent
                ),
                true
            ),
            (
                ConversationMessage(
                    role: .user, content: "这条正在发送",
                    createdAt: time, sendStatus: .sending
                ),
                true
            ),
            (
                ConversationMessage(
                    role: .user, content: "这条在队列里等待",
                    createdAt: time, sendStatus: .local, userDelivery: .queued
                ),
                false
            ),
            (
                ConversationMessage(
                    role: .user, content: "这条在电脑排队",
                    createdAt: time, sendStatus: .sent, userDelivery: .desktopQueued
                ),
                true
            ),
            (
                ConversationMessage(
                    role: .user, content: "先看下日志里最前面的报错",
                    createdAt: time, sendStatus: .confirmed, userDelivery: .injected
                ),
                false
            ),
            (
                ConversationMessage(
                    role: .user, content: "这条发送结果待确认",
                    createdAt: time, sendStatus: .uncertain
                ),
                false
            ),
            (
                ConversationMessage(
                    role: .user, content: "这条发送失败了",
                    createdAt: time, sendStatus: .failed
                ),
                true
            )
        ]

        let view = VStack(spacing: 10) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, entry in
                MessageRow(
                    message: entry.0,
                    themeVersion: dependencies.themeStore.themeVersion,
                    layout: layout,
                    showsActiveDeliveryStatus: entry.1,
                    showsCrossSessionOrigin: false,
                    skills: [skill],
                    retry: { _ in },
                    stop: {},
                    previewFile: { URL(fileURLWithPath: $0) }
                )
                .environment(\.conversationTimestampPlacement, entry.0.sendStatus == .sending ? .repeated : .inline)
            }
        }
        .padding(16)
        .frame(width: 390, alignment: .trailing)
        .background(dependencies.themeStore.tokens(for: .dark).conversationCanvasBackground)
        .environmentObject(dependencies.sessionStore)
        .environmentObject(dependencies.sessionStore.conversationStore)
        .environmentObject(dependencies.themeStore)
        .environment(\.colorScheme, .dark)

        assertSnapshot(
            of: view,
            as: .image(
                precision: 0.99,
                layout: .sizeThatFits,
                traits: UITraitCollection(traitsFrom: [
                    UITraitCollection(userInterfaceStyle: .dark),
                    UITraitCollection(displayScale: 2)
                ])
            )
        )
    }

    private func makeDependencies() -> (sessionStore: SessionStore, themeStore: ThemeStore) {
        let suiteName = "ConversationTimelineProviderSnapshots.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let appStore = AppStore(
            defaults: defaults,
            tokenStore: TokenStore(keychain: TestKeychainOperations())
        )
        let conversationStore = ConversationStore()
        conversationStore.activate(profileID: appStore.activeHostScope.profileID)
        return (
            SessionStore(appStore: appStore, conversationStore: conversationStore, logStore: LogStore()),
            ThemeStore(defaults: defaults)
        )
    }
}

extension SimplifiedChineseSnapshotTestCase {
    /// 点击真正的「查看过程」而不是打开详细记录，后者还会展开每个工具的命令、状态和输出。
    func assertExpandedProcessSnapshot(
        of view: some View, size: CGSize, scheme: ColorScheme, named: String,
        activityCount: Int, expectsLiveStatus: Bool,
        file: StaticString = #filePath, testName: String = #function, line: UInt = #line
    ) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let host = UIHostingController(rootView: view
            .environment(\.accessibilityEnabled, true)
            .environment(\._accessibilityReduceMotion, true))
        host.safeAreaRegions = []
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previous?.makeKey()
        }

        func timeline(in view: UIView) -> ConversationTimelineCollectionLayout? {
            if let list = view as? UICollectionView,
               let layout = list.collectionViewLayout as? ConversationTimelineCollectionLayout { return layout }
            for child in view.subviews {
                if let layout = timeline(in: child) { return layout }
            }
            return nil
        }

        func capture(_ name: String?) {
            let image = UIGraphicsImageRenderer(size: size).image { _ in
                XCTAssertTrue(host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true))
            }
            assertSnapshot(of: image, as: .image(precision: 0.995), named: name, file: file, testName: testName, line: line)
        }

        let deadline = ContinuousClock.now + .seconds(5)
        var activated = false
        var previousFrames: [CGRect] = []
        repeat {
            window.layoutIfNeeded()
            if let layout = timeline(in: host.view), let list = layout.collectionView,
               !conversationTimelineIsStabilizing(in: host.view),
               let group = layout.items.firstIndex(where: { $0.id.hasPrefix("process:") }) {
                let frames = layout.items.indices.compactMap { layout.frame(forItemAt: $0) }
                let stable = frames == previousFrames && frames.count == layout.items.count
                previousFrames = frames
                let steps = layout.items.indices.filter { layout.items[$0].id.hasPrefix("activity:") }
                let viewport = list.bounds.inset(by: list.adjustedContentInset)
                if stable, !activated, let cell = list.cellForItem(at: IndexPath(item: group, section: 0)),
                   let button = findAccessibilityElement(identifier: "conversation.process.\(layout.items[group].id)", in: cell) {
                    XCTAssertTrue(steps.isEmpty, "默认过程应收起")
                    XCTAssertTrue(viewport.contains(cell.frame))
                    if !expectsLiveStatus {
                        // 横竖图共用首条气泡，默认只展示过程入口、最终答复和文件胶囊。
                        XCTAssertEqual(group, 1)
                        XCTAssertEqual(layout.items.count, 4)
                        let gallery = try XCTUnwrap(layout.frame(forItemAt: 0))
                        XCTAssertTrue(viewport.contains(gallery))
                        XCTAssertGreaterThan(gallery.height, ConversationImagePreview.thumbnailHeight)
                        XCTAssertTrue(layout.items.last?.id.hasPrefix("file-changes:") == true)
                        capture(nil)
                    }
                    guard button.accessibilityActivate() else { return XCTFail("无法展开过程入口") }
                    activated = true
                } else if stable, activated, steps.count == activityCount {
                    XCTAssertEqual(steps, Array((group + 1)...(group + activityCount)))
                    for index in steps {
                        let frame = try XCTUnwrap(list.cellForItem(at: IndexPath(item: index, section: 0))).frame
                        XCTAssertTrue(viewport.contains(frame), "步骤必须完整出现在截图内")
                        XCTAssertGreaterThanOrEqual(frame.height, 28)
                        XCTAssertLessThanOrEqual(frame.height, 44, "紧凑步骤不能叠加普通消息行间距")
                    }
                    let tail = try XCTUnwrap(layout.frame(forItemAt: layout.items.count - 1))
                    XCTAssertTrue(viewport.contains(tail))
                    if expectsLiveStatus {
                        XCTAssertEqual(layout.items.last?.id, "__conversation_timeline_live_status__")
                        XCTAssertEqual(steps.last, layout.items.count - 2)
                    } else {
                        // 展开后还应有已提交的补充信息、最终答复、文件胶囊。
                        XCTAssertEqual(steps.last, layout.items.count - 4)
                        XCTAssertTrue(layout.items.last?.id.hasPrefix("file-changes:") == true)
                    }
                    capture(named)
                    return
                }
            }
            try await Task.sleep(for: .milliseconds(16))
        } while ContinuousClock.now < deadline
        add(XCTAttachment(image: UIGraphicsImageRenderer(size: size).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }))
        XCTFail(activated ? "展开后没有显示全部 \(activityCount) 个步骤" : "未找到可见的过程入口", file: file, line: line)
    }
}

extension View {
    /// iPad 分屏和 iPhone 都走紧凑顶栏；仅 iPhone 由工作台传入非 nil 的键盘状态。
    @MainActor
    func snapshotConversationDetail(
        size: CGSize, store: SessionStore, theme: ThemeStore, keyboardVisible: Bool?,
        scheme: ColorScheme = .light, workbenchWidth: CGFloat? = nil
    ) -> some View {
        let sizeClass: UserInterfaceSizeClass = size.width < 600 ? .compact : .regular
        let layout = WorkbenchLayout(
            containerWidth: workbenchWidth ?? size.width, horizontalSizeClass: sizeClass,
            isPad: keyboardVisible == nil, isPhone: keyboardVisible != nil
        )
        let floating = PhoneSessionFloatingCapsuleMetrics.isEnabled(layout: layout)
        let session = store.selectedSession
        let title = session?.title ?? L10n.text("ui.session")
        let tokens = theme.tokens(for: scheme)
        let subtitle = SessionNavigationTitlePresentation.pendingSubtitle(session: session)
        let data = SessionNavigationTitleDisplayData(
            title: title, subtitle: subtitle, showsStatus: false, subtitleColor: tokens.tertiaryText,
            subtitleFont: SessionNavigationTitlePresentation.subtitleFont(layout: layout, themeStore: theme),
            accessibilityValue: subtitle,
            workspaceIcon: SessionNavigationTitlePresentation.showsWorkspaceIcon(layout: layout, projectID: session?.projectID)
                ? .emoji("🐱") : nil
        )
        return NavigationStack {
            let detail = self.navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbarColorScheme(scheme, for: .navigationBar)
            if floating {
                detail.toolbar(.hidden, for: .navigationBar)
                    .safeAreaInset(edge: .top, spacing: 0) {
                        PhoneSessionFloatingCapsuleHeader(
                            data: data, tokens: tokens, availableWidth: layout.containerWidth,
                            isMenuDisabled: false, draftSession: session?.isLocalDraft == true ? session : nil, onBack: {}
                        ) { CurrentSessionRefreshMenuButton() }
                    }
            } else {
                detail
            }
        }
        .environmentObject(store)
        .environmentObject(store.conversationStore)
        .environmentObject(theme)
        .environment(\.workbenchHasCompactTabBar, layout.usesCompactNavigation)
        .environment(\.workbenchUsesFloatingCapsuleHeader, floating)
        .environment(\.workbenchHeaderEmbedsDraftTargetMenu, floating)
        .environment(\.phoneConversationKeyboardVisible, keyboardVisible)
        .environment(\.horizontalSizeClass, sizeClass)
        .environment(\.locale, AppLanguage.stored().locale)
        .environment(\.colorScheme, scheme)
        .frame(width: size.width, height: size.height)
    }

    /// PR Gate 的 iOS 26.2 静止时不画顶部滚动边缘虚化，本机 iOS 27.2 会画；时间线快照只比对
    /// 正文与行距，关掉顶部边缘效果，两个版本录出的基线才能互相通过。
    @ViewBuilder
    func hidingTopScrollEdgeForSnapshot() -> some View {
        if #available(iOS 26.0, *) {
            scrollEdgeEffectHidden(true, for: .top)
        } else {
            self
        }
    }
}
