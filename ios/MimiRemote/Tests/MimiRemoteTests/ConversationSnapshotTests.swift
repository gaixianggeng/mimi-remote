import XCTest
import SwiftUI
import UIKit
import SnapshotTesting
@testable import MimiRemote

@MainActor
final class ConversationSnapshotTests: SimplifiedChineseSnapshotTestCase {
    private let snapshotMessageDate = Date(timeIntervalSince1970: 1_782_879_660)
    private nonisolated static let snapshotDefaultModelOptions = [
        CodexAppServerModelOption(
            id: "gpt-6-astra", title: "GPT-6 Astra", isDefault: true,
            supportedReasoningEfforts: ["medium"], defaultReasoningEffort: "medium"
        )
    ]

    override func setUpWithError() throws {
        try super.setUpWithError()
        // 目标名称已固定到 M5 iPad；这里再保护 iPad trait，避免 Universal
        // 目标从 Xcode 直接运行时把 iPhone 结果当成快照基线。
        try XCTSkipUnless(
            UIDevice.current.userInterfaceIdiom == .pad,
            "Snapshot 基线按 iPad 设备录制，iPhone 目标跳过这组视觉基线。"
        )
        pinSnapshotTimeZoneToShanghai()
    }

    // 路径条要在深路径下仍然只占一行高度，并从绝对路径的左侧开始展示。
    func testWorkspaceCurrentDirectoryBreadcrumbKeepsSingleRow() {
        let view = WorkspaceCurrentDirectoryCard(
            path: "/Users/example/code/codex-ipad-agent/very-long-project-folder/ios/MimiRemote",
            rootPath: "/Users/example/code",
            parentPath: "/Users/example/code/codex-ipad-agent/very-long-project-folder/ios",
            isBrowsing: false,
            isOpening: false,
            onNavigate: { _ in }
        )
        .environmentObject(makeThemeStore())
        .environment(\.colorScheme, .light)
        .padding(20)
        .frame(width: 390)
        .background(Color(uiColor: .systemGroupedBackground))

        assertSnapshot(
            of: view,
            as: .image(precision: 0.98, layout: .sizeThatFits, traits: UITraitCollection(userInterfaceStyle: .light))
        )
    }

    // 授权浏览根之上的层级不可进入，但绝对路径必须仍然可读：那段前缀按原文保留成
    // 不可点文本，可点层级从浏览根开始。锁住这个边界表达，避免又被压回省略号。
    func testWorkspaceCurrentDirectoryBreadcrumbKeepsUnreachablePrefixReadable() {
        let view = WorkspaceCurrentDirectoryCard(
            path: "/Users/example/code/app",
            rootPath: "/Users/example/code",
            parentPath: "/Users/example/code",
            isBrowsing: false,
            isOpening: false,
            onNavigate: { _ in }
        )
        .environmentObject(makeThemeStore())
        .environment(\.colorScheme, .light)
        .padding(20)
        .frame(width: 390)
        .background(Color(uiColor: .systemGroupedBackground))

        assertSnapshot(
            of: view,
            as: .image(precision: 0.98, layout: .sizeThatFits, traits: UITraitCollection(userInterfaceStyle: .light))
        )
    }

    func testWorkspaceOpenCurrentDirectoryToolbarButton() {
        let view = WorkspaceOpenCurrentDirectoryToolbarButton(
            isOpening: false,
            isDisabled: false,
            action: {}
        )
        .environmentObject(makeThemeStore())
        .environment(\.colorScheme, .light)
        .padding(20)
        .background(Color(uiColor: .systemGroupedBackground))

        assertSnapshot(
            of: view,
            as: .image(precision: 0.98, layout: .sizeThatFits, traits: UITraitCollection(userInterfaceStyle: .light))
        )
    }

    /// 仅设置 selectedSessionID 不会建立会话索引，输入框、标题和时间线会各自回退到无会话状态。
    private func selectedConversationStore(
        appStore: AppStore, conversation: ConversationStore, id: String, title: String,
        activeTurnID: String? = nil, goal: ThreadGoal? = nil
    ) -> SessionStore {
        let project = AgentProject(id: "mimi", name: "Mimi Remote", path: "/demo/mimi")
        let session = makeSnapshotSession(
            id: id, project: project, title: title, status: activeTurnID == nil ? "completed" : "running",
            preview: "", activeTurnID: activeTurnID, goal: goal
        )
        let store = makeComposerStore(appStore: appStore, conversation: conversation, project: project, session: session)
        XCTAssertEqual(store.selectedSession?.id, id)
        XCTAssertEqual(store.selectedThreadGoal, goal)
        return store
    }

    // 输入框出现时会异步刷新模型。首帧和接口必须给出同一份目录，否则按钮会随机退回「跟随默认」。
    private func makeComposerStore(
        appStore: AppStore, conversation: ConversationStore, project: AgentProject,
        session: AgentSession? = nil, models: [CodexAppServerModelOption] = snapshotDefaultModelOptions
    ) -> SessionStore {
        let sessions = session.map { [$0] } ?? []
        let client = MockSessionStoreClient(projects: [project], sessions: sessions, modelOptions: models)
        let store = SessionStore(
            appStore: appStore, conversationStore: conversation, logStore: LogStore(), clientFactory: { client }
        )
        store.projects = [project]
        store.selectedProjectID = project.id
        store.sessions = sessions
        store.selectedSessionID = session?.id
        store.appServerModelOptions = models
        return store
    }

    // 固定尺寸 + 固定内容，专门锁住气泡对齐这类纯视觉回归（user 贴右、assistant/system 贴左）。
    // 默认保持浅色基线；需要验证深色配色时显式传入 colorScheme，避免依赖 Simulator 当前外观。
    // 首次运行会自动录制参考图到 __Snapshots__/，之后逐像素对比。
    private func makeSeededConversation(colorScheme: ColorScheme = .light) -> some View {
        let sessionID = "snapshot_session"
        let appStore = makeSnapshotAppStore()
        let conversationStore = makeSnapshotConversationStore(appStore: appStore)
        let themeStore = makeThemeStore()

        conversationStore.appendSystem("Codex 交互式会话已启动。", sessionID: sessionID, createdAt: snapshotMessageDate)
        conversationStore.appendUser("2216", sessionID: sessionID, createdAt: snapshotMessageDate)
        conversationStore.applyAssistantDelta(
            AgentDelta(text: "这是助手的回复，应当靠左对齐，使用低对比中性气泡。", role: .assistant, kind: .message),
            metadata: AgentEventMetadata(
                seq: 1,
                sessionID: sessionID,
                turnID: "turn_1",
                itemID: "item_1",
                messageID: nil,
                clientMessageID: nil,
                revision: 1,
                createdAt: snapshotMessageDate
            ),
            fallbackSessionID: sessionID
        )
        conversationStore.appendUser(
            "这是一条比较长的用户消息，用来验证多行情况下中性气泡依然贴右对齐，而不是漂到屏幕中间。",
            sessionID: sessionID,
            createdAt: snapshotMessageDate
        )
        // 发送失败：验证红色状态标记出现在用户气泡左侧。
        conversationStore.appendLocalUser(
            "这条发送失败了",
            sessionID: sessionID,
            clientMessageID: "failed-1",
            sendStatus: .failed,
            createdAt: snapshotMessageDate
        )

        let sessionStore = selectedConversationStore(
            appStore: appStore, conversation: conversationStore, id: sessionID, title: "检查消息对齐"
        )

        return ConversationView()
            .hidingTopScrollEdgeForSnapshot()
            .environmentObject(sessionStore)
            .environmentObject(conversationStore)
            .environmentObject(themeStore)
            .environment(\.colorScheme, colorScheme)
            .frame(width: 1024, height: 768)
    }

    private func makeEmptyConversation(
        workspacePath: String,
        colorScheme: ColorScheme,
        size: CGSize,
        keyboardVisible: Bool?
    ) -> some View {
        let project = AgentProject(
            id: "snapshot-empty-workspace",
            name: URL(fileURLWithPath: workspacePath).lastPathComponent,
            path: workspacePath
        )
        let appStore = makeSnapshotAppStore()
        let conversationStore = makeSnapshotConversationStore(appStore: appStore)
        let themeStore = makeThemeStore()
        let sessionStore = makeComposerStore(appStore: appStore, conversation: conversationStore, project: project)
        sessionStore.sidebarProjects = [project]
        XCTAssertEqual(sessionStore.selectedProject?.path, workspacePath)
        XCTAssertNil(sessionStore.selectedSessionID)

        return WorkspaceView(onOpenWorkspaces: {})
            .snapshotConversationDetail(
                size: size, store: sessionStore, theme: themeStore, keyboardVisible: keyboardVisible, scheme: colorScheme
            )
    }

    private func makeRichMarkdownConversation(size: CGSize, keyboardVisible: Bool?) -> some View {
        let sessionID = "snapshot_markdown_session"
        let appStore = makeSnapshotAppStore()
        let conversationStore = makeSnapshotConversationStore(appStore: appStore)
        let themeStore = makeThemeStore()
        let markdown = """
        # Markdown 验收

        这段包含 **粗体**、*斜体*、~~删除线~~、`inline code` 和 [安全链接](https://example.com)。

        - [x] 已完成任务
        - 普通列表项
        - [ ] 待处理任务

        > 引用内容保持克制缩进，不应该压迫主文本。

        | 指标 | 数值 | 状态 |
        |:---|---:|:---:|
        | latency | 42 | ok |
        | tokens | 1280 | warn |

        ```swift
        let message = "hello markdown"
        print(message)
        ```
        """

        // 展示已完成的富文本，不能只投递第一段仍处于 sending 状态的流式增量。
        conversationStore.setHistory([
            CodexHistoryMessage(
                role: "assistant", content: markdown, createdAt: snapshotMessageDate,
                turnID: "turn_markdown", itemID: "item_markdown", sendStatus: .confirmed, turnLifecycle: .completed
            )
        ], sessionID: sessionID)

        let sessionStore = selectedConversationStore(
            appStore: appStore, conversation: conversationStore, id: sessionID, title: "Markdown 排版验收"
        )
        return WorkspaceView(onOpenWorkspaces: {})
            .snapshotConversationDetail(size: size, store: sessionStore, theme: themeStore, keyboardVisible: keyboardVisible)
    }

    private func makeCrossSessionContinuationConversation() -> some View {
        let sessionID = "snapshot_cross_session_continuation"
        let appStore = makeSnapshotAppStore()
        let conversationStore = makeSnapshotConversationStore(appStore: appStore)
        let themeStore = makeThemeStore()
        let issueURL = "https://linear.app/code89757/issue/MIM-24/在-ios-中查看并进入-codex-子-agent-会话"

        conversationStore.appendUser(
            "[\(issueURL)](\(issueURL)) 帮我继续修复一下这个问题。\n[$delegate-to-chatgpt-pro](/Users/demo/.codex/skills/delegate-to-chatgpt-pro/SKILL.md)",
            sessionID: sessionID,
            createdAt: snapshotMessageDate
        )
        conversationStore.applyAssistantDelta(
            AgentDelta(
                text: """
                已完成 MIM-24 的本地修复，问题来自继承会话历史的投影逻辑。

                验证结果：
                - 固定 M5 iPad 模拟器测试通过
                - 普通会话消息排版保持不变

                ::git-stage{cwd="/Users/demo/code/codex-ipad-agent"}
                ::git-commit{cwd="/Users/demo/code/codex-ipad-agent"}
                ::git-push{cwd="/Users/demo/code/codex-ipad-agent" branch="codex/mim-24-fix"}
                """,
                role: .assistant,
                kind: .message
            ),
            metadata: AgentEventMetadata(
                seq: 1,
                sessionID: sessionID,
                turnID: "turn_cross_session",
                itemID: "item_cross_session",
                messageID: nil,
                clientMessageID: nil,
                revision: 1,
                createdAt: snapshotMessageDate
            ),
            fallbackSessionID: sessionID
        )

        let sessionStore = selectedConversationStore(
            appStore: appStore, conversation: conversationStore, id: sessionID, title: "继续修复会话历史"
        )

        return ConversationView()
            .hidingTopScrollEdgeForSnapshot()
            .environmentObject(sessionStore)
            .environmentObject(conversationStore)
            .environmentObject(themeStore)
            .environment(\.colorScheme, .dark)
            .frame(width: 1024, height: 768)
    }

    private func makeMixedActivityConversation() async throws -> some View {
        let sessionID = "snapshot_mixed_activity"
        let turnID = "turn_mixed_activity"
        let appStore = makeSnapshotAppStore()
        let conversationStore = makeSnapshotConversationStore(appStore: appStore)
        let themeStore = makeThemeStore()
        let landscapeImage = snapshotImageDataURL(size: CGSize(width: 420, height: 210), accent: .systemPurple)
        let portraitImage = snapshotImageDataURL(size: CGSize(width: 240, height: 360), accent: .systemOrange)
        let path = "ios/MimiRemote/Sources/Features/Conversation/ConversationView.swift"
        let history = [
            CodexHistoryMessage(
                id: "mixed-user",
                role: "user",
                content: "请检查这两张 iPad 截图 [图片] [图片]",
                turnPayload: CodexAppServerTurnPayload(input: [
                    .text("请检查这两张 iPad 截图"),
                    .image(url: landscapeImage),
                    .image(url: portraitImage)
                ]),
                createdAt: snapshotMessageDate,
                turnID: turnID,
                sendStatus: .confirmed
            ),
            CodexHistoryMessage(
                id: "mixed-reasoning",
                role: "system",
                kind: .reasoningSummary,
                content: "先核对输入框和过程时间线的层级。",
                activityPayload: ConversationActivityPayload(
                    category: .thinking,
                    displayTitle: "推理摘要",
                    subtitle: "先核对输入框和过程时间线的层级。"
                ),
                createdAt: snapshotMessageDate.addingTimeInterval(1),
                turnID: turnID,
                sendStatus: .confirmed
            ),
            CodexHistoryMessage(
                id: "mixed-read",
                role: "system",
                kind: .commandSummary,
                content: "命令：sed -n 1,180p ConversationView.swift",
                activityPayload: ConversationActivityPayload(
                    category: .runCommand,
                    displayTitle: "查看 ConversationView.swift",
                    status: "completed",
                    command: "sed -n 1,180p ConversationView.swift"
                ),
                createdAt: snapshotMessageDate.addingTimeInterval(2),
                turnID: turnID,
                sendStatus: .confirmed
            ),
            CodexHistoryMessage(
                id: "mixed-search",
                role: "system",
                kind: .commandSummary,
                content: "命令：rg ProcessedTurnRow",
                activityPayload: ConversationActivityPayload(
                    category: .runCommand,
                    displayTitle: "搜索 ProcessedTurnRow",
                    status: "completed",
                    command: "rg ProcessedTurnRow"
                ),
                createdAt: snapshotMessageDate.addingTimeInterval(3),
                turnID: turnID,
                sendStatus: .confirmed
            ),
            CodexHistoryMessage(
                id: "mixed-build",
                role: "system",
                kind: .commandSummary,
                content: "命令：xcodebuild test",
                activityPayload: ConversationActivityPayload(
                    category: .runCommand,
                    displayTitle: "运行 xcodebuild test",
                    status: "completed",
                    command: "xcodebuild test",
                    cwd: "/Users/me/code/codex-ipad-agent",
                    exitCode: 0,
                    outputPreview: "Testing started\n** TEST SUCCEEDED **"
                ),
                createdAt: snapshotMessageDate.addingTimeInterval(4),
                turnID: turnID,
                sendStatus: .confirmed
            ),
            CodexHistoryMessage(
                id: "mixed-diff",
                role: "system",
                kind: .fileChangeSummary,
                content: "文件变更：ConversationView.swift modified",
                activityPayload: ConversationActivityPayload(
                    category: .editFile,
                    displayTitle: "修改 ConversationView.swift",
                    status: "completed",
                    filePaths: [path],
                    fileChanges: [ConversationFileChangeEntry(path: path, addedLines: 8, removedLines: 3)]
                ),
                createdAt: snapshotMessageDate.addingTimeInterval(5),
                turnID: turnID,
                sendStatus: .confirmed
            ),
            CodexHistoryMessage(
                id: "mixed-input",
                role: "system",
                kind: .userInput,
                content: "补充信息已提交：固定中文",
                createdAt: snapshotMessageDate.addingTimeInterval(6),
                turnID: turnID,
                sendStatus: .confirmed
            ),
            CodexHistoryMessage(
                id: "mixed-final",
                role: "assistant",
                content: "已按 iPad 高频操作方式整理完成。",
                createdAt: snapshotMessageDate.addingTimeInterval(7),
                turnID: turnID,
                sendStatus: .confirmed
            )
        ]
        conversationStore.setHistory(history, sessionID: sessionID)

        let sessionStore = selectedConversationStore(
            appStore: appStore, conversation: conversationStore, id: sessionID, title: "核对截图和过程时间线"
        )
        // 预热用户气泡实际读取的投影和缓存；附件被历史投影丢弃或解码失败都不能录成占位图。
        let input = try XCTUnwrap(conversationStore.messages(for: sessionID).first?.turnPayload?.input)
        let sources = input.compactMap(ConversationImageSource.input)
        XCTAssertEqual(sources.count, 2)
        for (index, source) in sources.enumerated() {
            guard case .dataURL(let url, _) = source else {
                XCTFail("第 \(index + 1) 张截图没有保留内嵌图片来源")
                continue
            }
            let decoded = await DataURLImageDecoder.image(
                from: url, cacheKey: source.id, profileID: sessionStore.mediaProfileScope,
                maxPixelSize: ConversationImagePreview.thumbnailPixels
            )
            let image = try XCTUnwrap(decoded)
            XCTAssertEqual(image.size.width / image.size.height, index == 0 ? 2 : 2.0 / 3.0, accuracy: 0.01)
        }

        return ConversationView()
            .hidingTopScrollEdgeForSnapshot()
            .environmentObject(sessionStore)
            .environmentObject(conversationStore)
            .environmentObject(themeStore)
            .environment(\.colorScheme, .light)
            .frame(width: 1024, height: 900)
    }

    private func makeSingleImageMessage(
        containerWidth: CGFloat,
        imageSize: CGSize,
        accent: UIColor,
        usesRemoteURL: Bool = false
    ) async -> some View {
        let appStore = makeSnapshotAppStore()
        let conversationStore = makeSnapshotConversationStore(appStore: appStore)
        let themeStore = makeThemeStore()
        let imageURL = usesRemoteURL
            ? "https://example.com/snapshot-\(Int(imageSize.width))x\(Int(imageSize.height)).png"
            : snapshotImageDataURL(size: imageSize, accent: accent)
        let imageSource = ConversationImageSource.markdown(imageURL)
        // 生产视图会异步解码图片；快照预热对应来源的缓存，确保只比较完成态布局。
        let preview: UIImage?
        if usesRemoteURL {
            RemoteURLImageLoader.storeImageForTesting(
                snapshotImage(size: imageSize, accent: accent),
                cacheKey: imageSource.id,
                profileID: appStore.notificationRoutingProfileID,
                maxPixelSize: ConversationImagePreview.thumbnailPixels
            )
            preview = RemoteURLImageLoader.cachedImage(
                cacheKey: imageSource.id, profileID: appStore.notificationRoutingProfileID,
                maxPixelSize: ConversationImagePreview.thumbnailPixels
            )
        } else {
            preview = await DataURLImageDecoder.image(
                from: imageURL,
                cacheKey: imageSource.id,
                profileID: appStore.notificationRoutingProfileID,
                maxPixelSize: ConversationImagePreview.thumbnailPixels
            )
        }
        XCTAssertNotNil(preview, "单图基线不能录成加载占位")

        let sessionStore = SessionStore(
            appStore: appStore,
            conversationStore: conversationStore,
            logStore: LogStore()
        )
        let message = ConversationMessage(
            stableID: "snapshot-single-image-\(Int(containerWidth))-\(Int(imageSize.width))x\(Int(imageSize.height))",
            role: .user,
            content: "[图片]",
            createdAt: snapshotMessageDate,
            sendStatus: .confirmed,
            turnPayload: CodexAppServerTurnPayload(input: [.image(url: imageURL)])
        )
        let horizontalSizeClass: UserInterfaceSizeClass = containerWidth < 560 ? .compact : .regular
        let layout = ConversationLayout(
            containerWidth: containerWidth,
            horizontalSizeClass: horizontalSizeClass
        )

        return VStack(spacing: 0) {
            MessageRow(
                message: message,
                themeVersion: themeStore.themeVersion,
                layout: layout,
                showsActiveDeliveryStatus: false,
                showsCrossSessionOrigin: false,
                skills: [],
                retry: { _ in },
                stop: {},
                previewFile: { URL(fileURLWithPath: $0) }
            )
            .padding(layout.messageRowInsets)

            Spacer(minLength: 0)
        }
        .environmentObject(sessionStore)
        .environmentObject(conversationStore)
        .environmentObject(themeStore)
        .environment(\.horizontalSizeClass, horizontalSizeClass)
        .environment(\.phoneConversationKeyboardVisible, horizontalSizeClass == .compact ? false : nil)
        .environment(\.colorScheme, .light)
        .background(themeStore.tokens(for: .light).background)
        .frame(width: containerWidth, height: 390)
    }

    private func makeUnavailableUserImageGallery() -> some View {
        let sessionID = "snapshot_unavailable_user_images"
        let appStore = makeSnapshotAppStore()
        let conversationStore = makeSnapshotConversationStore(appStore: appStore)
        let themeStore = makeThemeStore()
        let unavailableImages = [
            "codex-clipboard-9ba62714-bcfb-4693-805b-1be6e284e924.png",
            "codex-clipboard-fcc85816-9d5f-4ea6-919a-ea89b639a5d9.png",
            "codex-clipboard-15031bdc-111a-4669-b3e6-4ef5f2094829.png",
            "codex-clipboard-f64f3119-46f6-479a-b93d-abc5d81f879f.png"
        ]
        let imageInput = unavailableImages.map { CodexAppServerUserInput.image(url: $0) }

        conversationStore.setHistory([
            CodexHistoryMessage(
                id: "unavailable-images-user",
                role: "user",
                content: "请评估这四张封面",
                turnPayload: CodexAppServerTurnPayload(
                    input: [.text("请评估这四张封面")] + imageInput
                ),
                createdAt: snapshotMessageDate,
                turnID: "turn_unavailable_images",
                sendStatus: .confirmed
            )
        ], sessionID: sessionID)

        let sessionStore = selectedConversationStore(
            appStore: appStore, conversation: conversationStore, id: sessionID, title: "核对图片占位"
        )

        return ConversationView()
            .hidingTopScrollEdgeForSnapshot()
            .environmentObject(sessionStore)
            .environmentObject(conversationStore)
            .environmentObject(themeStore)
            .environment(\.colorScheme, .light)
            .frame(width: 1024, height: 900)
    }

    private func makeCommentaryAndTrailingProcessConversation() -> some View {
        let sessionID = "snapshot-commentary"
        let turnID = "turn-commentary"
        let appStore = makeSnapshotAppStore()
        let conversationStore = makeSnapshotConversationStore(appStore: appStore)
        let themeStore = makeThemeStore()
        conversationStore.setHistory([
            CodexHistoryMessage(
                id: "commentary-user",
                role: "user",
                content: "继续排查企微原文查看失败。",
                createdAt: snapshotMessageDate,
                turnID: turnID,
                sendStatus: .confirmed
            ),
            CodexHistoryMessage(
                id: "commentary-old-reasoning",
                role: "system",
                kind: .reasoningSummary,
                content: "Inspecting login chain",
                activityPayload: ConversationActivityPayload(
                    category: .thinking,
                    displayTitle: "推理摘要",
                    subtitle: "Inspecting login chain"
                ),
                createdAt: snapshotMessageDate.addingTimeInterval(1),
                turnID: turnID,
                sendStatus: .confirmed,
                isTimestampFallback: true
            ),
            CodexHistoryMessage(
                id: "commentary-old-command",
                role: "system",
                kind: .commandSummary,
                content: "命令：检查线上请求",
                activityPayload: ConversationActivityPayload(
                    category: .runCommand,
                    displayTitle: "检查线上请求",
                    status: "completed"
                ),
                createdAt: snapshotMessageDate.addingTimeInterval(2),
                turnID: turnID,
                sendStatus: .confirmed,
                isTimestampFallback: true
            ),
            CodexHistoryMessage(
                id: "commentary-visible",
                role: "assistant",
                kind: .commentary,
                content: """
                链路已经进一步确认：主站扫码登录和原文 ticket 都是 `200`，真正失败发生在凭证解密阶段。

                - 统一登录 Cookie 已生效
                - 生产 RSA 私钥文件不存在

                我会继续只读检查备份位置，不修改线上配置。
                """,
                createdAt: snapshotMessageDate.addingTimeInterval(3),
                turnID: turnID,
                sendStatus: .confirmed,
                isTimestampFallback: true
            ),
            CodexHistoryMessage(
                id: "commentary-trailing-reasoning-old",
                role: "system",
                kind: .reasoningSummary,
                content: "Searching workspace for private keys",
                activityPayload: ConversationActivityPayload(
                    category: .thinking,
                    displayTitle: "推理摘要",
                    subtitle: "Searching workspace for private keys",
                    status: "inProgress"
                ),
                createdAt: snapshotMessageDate.addingTimeInterval(4),
                turnID: turnID,
                sendStatus: .confirmed,
                isTimestampFallback: true
            ),
            CodexHistoryMessage(
                id: "commentary-trailing-command",
                role: "system",
                kind: .commandSummary,
                content: "命令：find /opt/chat-archive -name '*.pem'",
                activityPayload: ConversationActivityPayload(
                    category: .runCommand,
                    displayTitle: "搜索私钥备份",
                    status: "running"
                ),
                createdAt: snapshotMessageDate.addingTimeInterval(5),
                turnID: turnID,
                sendStatus: .confirmed,
                isTimestampFallback: true
            ),
            CodexHistoryMessage(
                id: "commentary-trailing-reasoning-latest",
                role: "system",
                kind: .reasoningSummary,
                content: "Planning credential recovery checks",
                activityPayload: ConversationActivityPayload(
                    category: .thinking,
                    displayTitle: "推理摘要",
                    subtitle: "Planning credential recovery checks",
                    status: "inProgress"
                ),
                createdAt: snapshotMessageDate.addingTimeInterval(6),
                turnID: turnID,
                sendStatus: .confirmed,
                isTimestampFallback: true
            )
        ], sessionID: sessionID)

        let sessionStore = selectedConversationStore(
            appStore: appStore, conversation: conversationStore, id: sessionID, title: "继续排查原文查看失败", activeTurnID: turnID
        )
        return WorkspaceView(onOpenWorkspaces: {})
            .snapshotConversationDetail(
                size: CGSize(width: 430, height: 900), store: sessionStore, theme: themeStore, keyboardVisible: false
            )
    }

    // 固定 M5 上的窄宽度仍可能走非手机输入框；与实际详情宿主一样注入键盘状态。
    func testPhoneConversationWithIntegratedComposer() async throws {
        for editing in [false, true] {
            try await assertConversationWithComposer(
                size: CGSize(width: 390, height: 844), keyboardVisible: editing,
                named: editing ? "editing" : "collapsed"
            )
        }
    }

    func testTabletConversationWithDraft() async throws {
        for width in [744, 550, 375, 252] {
            try await assertConversationWithComposer(
                size: CGSize(width: width, height: 980), keyboardVisible: nil, named: "width-\(width)"
            )
        }
    }

    func testTabletDraftUnderFloatingHeader() async throws {
        let cases: [(Int, DynamicTypeSize)] = [(744, .large), (375, .large), (550, .accessibility2)]
        for (width, type) in cases {
            try await assertConversationWithComposer(
                size: CGSize(width: width, height: 980), keyboardVisible: nil,
                named: "mini-\(width)", usesMiniDefaults: true, type: type
            )
        }
    }

    func testDraftAndDeliveryChromeAcrossAppearances() async throws {
        try await assertConversationWithComposer(
            size: CGSize(width: 744, height: 980), keyboardVisible: nil,
            named: "mini-dark", usesMiniDefaults: true, scheme: .dark
        )
        try await assertConversationWithComposer(
            size: CGSize(width: 320, height: 640), keyboardVisible: true,
            named: "phone-large-text", type: .accessibility1
        )
    }

    private func assertConversationWithComposer(
        size: CGSize, keyboardVisible: Bool?, named: String, usesMiniDefaults: Bool = false,
        type: DynamicTypeSize = .large, scheme: ColorScheme = .light, testName: String = #function
    ) async throws {
        let appStore = makeSnapshotAppStore()
        let conversation = makeSnapshotConversationStore(appStore: appStore)
        let id = "mobile-review"
        let session = selectedConversationStore(
            appStore: appStore, conversation: conversation, id: id,
            title: usesMiniDefaults ? "检查会话草稿恢复和分屏输入时的阅读位置" : "检查会话草稿"
        )
        conversation.appendUser("帮我检查这次改动，还有什么需要注意？", sessionID: id, createdAt: snapshotMessageDate)
        conversation.applyAssistantDelta(
            AgentDelta(
                text: """
                整理好了。现在重新打开会话时，会直接显示上次的阅读位置。

                **还有两处值得检查**

                - 切换项目后，草稿是否还在。
                - 用大字号时，审批按钮能否完整显示。
                """,
                role: .assistant, kind: .message
            ),
            metadata: AgentEventMetadata(
                seq: 1, sessionID: id, turnID: "first", itemID: "reply",
                messageID: nil, clientMessageID: nil, revision: 1, createdAt: snapshotMessageDate
            ),
            fallbackSessionID: id
        )
        conversation.appendUser("先看草稿恢复。", sessionID: id, createdAt: snapshotMessageDate)
        if keyboardVisible == nil {
            session.saveComposerDraft(
                ComposerDraftSnapshot(text: "也请检查一下分屏时的输入体验。", attachments: [], voiceDraftNeedsReview: false),
                for: .session(id)
            )
        }
        let theme = makeThemeStore()
        if usesMiniDefaults {
            theme.applyDeviceDefaultFontScale(isPad: true, screenSize: CGSize(width: 744, height: 1133))
        }
        let view = WorkspaceView(onOpenWorkspaces: {})
            .snapshotConversationDetail(
                size: size, store: session, theme: theme, keyboardVisible: keyboardVisible, scheme: scheme
            )
            .environment(\.dynamicTypeSize, type)
            .environment(\.accessibilityEnabled, true)

        try await assertStabilizedConversationSnapshot(
            of: view, size: size, precision: 0.995, scheme: scheme, named: named,
            checking: { window in
                // 按末条消息的实际送达区域比单勾，避免把输入栏的玻璃阴影误作投递状态。
                let sent = L10n.text("ui.message_status_sent")
                let mark = try XCTUnwrap(self.findAccessibilityElement(in: window) {
                    $0.accessibilityLabel == sent
                }, "末条用户消息缺少送达状态：\(named)")
                let frame = window.convert(mark.accessibilityFrame, from: window.screen.coordinateSpace)
                XCTAssertFalse(frame.isEmpty, "送达状态不可见：\(named)")
                return [frame.integral]
            }, warmUpRenderer: true, testName: testName
        )
    }

    func testNarrowPhoneComposerWithRunningTaskInEnglish() async throws {
        AppLanguage.store(.english)
        let size = CGSize(width: 320, height: 540)
        try await assertNarrowPhoneStatus(size: size, expanded: false)
    }

    func testNarrowPhoneComposerExpandedDetailsInEnglish() async throws {
        AppLanguage.store(.english)
        try await assertNarrowPhoneStatus(size: CGSize(width: 320, height: 410), expanded: true)
    }

    private func assertNarrowPhoneStatus(size: CGSize, expanded: Bool, testName: String = #function) async throws {
        let view = makeComposerStatusTrayCrowdedView(
            width: size.width, height: size.height, goalExpanded: expanded, keyboardVisible: true
        )
        // 在「Est. reset:」与日期之间分开比对；整行共用差异额度时，分钟少一位也可能通过。
        let resetLine = CGRect(x: 44, y: size.height - 132, width: 160, height: 24)
            .divided(atDistance: 70, from: .minXEdge)
        try await assertStabilizedConversationSnapshot(
            of: view, size: size, precision: 0.995, checking: { _ in expanded ? [resetLine.slice, resetLine.remainder] : [] },
            waitForStableGlass: true, testName: testName
        )
    }

    func testConversationBubbleAlignment() async throws {
        try await assertStabilizedConversationSnapshot(
            of: makeSeededConversation(),
            size: CGSize(width: 1024, height: 768), precision: 0.999
        )
    }

    func testDefaultDarkConversationPalette() async throws {
        try await assertStabilizedConversationSnapshot(
            of: makeSeededConversation(colorScheme: .dark),
            size: CGSize(width: 1024, height: 768), precision: 0.999, scheme: .dark
        )
    }

    func testEmptyConversationShowsCurrentDirectoryAcrossAppearances() async throws {
        let phone = CGSize(width: 390, height: 700)
        try await assertStabilizedConversationSnapshot(
            of: makeEmptyConversation(
                workspacePath: "/Users/demo/Projects/Clients/2026/Mimi Remote/codex-ipad-agent",
                colorScheme: .light, size: phone, keyboardVisible: false
            ),
            size: phone, precision: 0.995, named: "iphone-long-path-light"
        )

        let tablet = CGSize(width: 1024, height: 768)
        try await assertStabilizedConversationSnapshot(
            of: makeEmptyConversation(
                workspacePath: "/Users/demo/code/codex-ipad-agent",
                colorScheme: .dark, size: tablet, keyboardVisible: nil
            ),
            size: tablet, precision: 0.995,
            scheme: .dark, named: "ipad-dark",
            warmUpRenderer: true
        )
    }

    func testRichMarkdownConversationRendering() async throws {
        let size = CGSize(width: 1024, height: 1100)
        try await assertStabilizedConversationSnapshot(
            of: makeRichMarkdownConversation(size: size, keyboardVisible: nil), size: size, precision: 0.995
        )
    }

    func testRichMarkdownInPhoneConversation() async throws {
        let size = CGSize(width: 375, height: 896)
        let view = makeRichMarkdownConversation(size: size, keyboardVisible: false)
        try await assertStabilizedConversationSnapshot(of: view, size: size, precision: 0.995, warmUpRenderer: true)
    }

    func testCrossSessionContinuationHidesInternalAddresses() async throws {
        try await assertStabilizedConversationSnapshot(
            of: makeCrossSessionContinuationConversation(),
            size: CGSize(width: 1024, height: 768), precision: 0.999, scheme: .dark
        )
    }

    func testMixedActivityAndImageConversationRendering() async throws {
        let view = try await makeMixedActivityConversation()
        try await assertExpandedProcessSnapshot(
            of: view, size: CGSize(width: 1024, height: 900), scheme: .light, named: "expanded",
            activityCount: 5, expectsLiveStatus: false
        )
    }

    func testSingleImageMediaCardAlignmentAcrossLayouts() async {
        for (name, width) in [
            ("iphone-390", CGFloat(390)),
            ("ipad-narrow-700", CGFloat(700)),
            ("ipad-wide-1024", CGFloat(1024))
        ] {
            let view = await makeSingleImageMessage(
                containerWidth: width,
                imageSize: CGSize(width: 240, height: 360),
                accent: .systemOrange
            )
            assertSnapshot(
                of: view,
                as: .image(
                    precision: 0.98,
                    layout: .fixed(width: width, height: 390),
                    traits: UITraitCollection(displayScale: 2)
                ),
                named: name
            )
        }

        let landscapeView = await makeSingleImageMessage(
            containerWidth: 700,
            imageSize: CGSize(width: 420, height: 210),
            accent: .systemPurple
        )
        assertSnapshot(
            of: landscapeView,
            as: .image(
                precision: 0.98,
                layout: .fixed(width: 700, height: 390),
                traits: UITraitCollection(displayScale: 2)
            ),
            named: "ipad-narrow-landscape"
        )

        let remoteView = await makeSingleImageMessage(
            containerWidth: 390,
            imageSize: CGSize(width: 240, height: 360),
            accent: .systemTeal,
            usesRemoteURL: true
        )
        assertSnapshot(
            of: remoteView,
            as: .image(
                precision: 0.98,
                layout: .fixed(width: 390, height: 390),
                traits: UITraitCollection(displayScale: 2)
            ),
            named: "iphone-390-remote-url"
        )
    }

    func testUnavailableUserImageGalleryRemainsLegibleInLightTheme() async throws {
        try await assertStabilizedConversationSnapshot(
            of: makeUnavailableUserImageGallery(),
            size: CGSize(width: 1024, height: 900), precision: 0.995
        )
    }

    func testCommentaryAndTrailingActivitiesRendering() async throws {
        try await assertStabilizedConversationSnapshot(
            of: makeCommentaryAndTrailingProcessConversation(),
            size: CGSize(width: 430, height: 900), precision: 0.995
        )
    }

    func testEmptyConversationState() async throws {
        let appStore = makeSnapshotAppStore()
        let conversationStore = makeSnapshotConversationStore(appStore: appStore)
        let themeStore = makeThemeStore()
        let sessionStore = SessionStore(
            appStore: appStore,
            conversationStore: conversationStore,
            logStore: LogStore()
        )
        // 既没有项目也没有会话时，宿主应显示工作区入口，而非带输入框的新会话。
        XCTAssertNil(sessionStore.selectedProjectID)
        XCTAssertNil(sessionStore.selectedSessionID)
        let size = CGSize(width: 1024, height: 768)
        let view = WorkspaceView(onOpenWorkspaces: {})
            .snapshotConversationDetail(size: size, store: sessionStore, theme: themeStore, keyboardVisible: nil)

        // UIKit 导航栏也要继承浅色窗口，不能在浅色背景上录入白色标题。
        try await assertStabilizedConversationSnapshot(
            of: view, size: size, precision: 0.995,
            checking: { _ in [CGRect(x: size.width / 2 - 24, y: 0, width: 48, height: 60)] }
        )
    }

    func testConversationDetailHistoryLoadingShowsTextWithoutOrbit() async throws {
        let sessionID = "snapshot_detail_history_loading"
        let appStore = makeSnapshotAppStore()
        let conversationStore = makeSnapshotConversationStore(appStore: appStore)
        let sessionStore = selectedConversationStore(
            appStore: appStore, conversation: conversationStore, id: sessionID, title: "读取历史记录"
        )
        sessionStore.showHistoryLoading(sessionID: sessionID)
        XCTAssertTrue(sessionStore.isShowingHistoryLoading(sessionID: sessionStore.selectedSessionID))

        let view = ConversationTimelineView(
            layout: ConversationLayout(containerWidth: 390, horizontalSizeClass: .compact)
        )
        .environmentObject(sessionStore)
        .environmentObject(conversationStore)
        .environmentObject(makeThemeStore())
        .environment(\.phoneConversationKeyboardVisible, false)
        .environment(\.horizontalSizeClass, .compact)
        .environment(\.colorScheme, .light)
        .frame(width: 390, height: 640)

        try await assertStabilizedConversationSnapshot(
            of: view, size: CGSize(width: 390, height: 640), precision: 0.999
        )
    }

    func testConversationLayoutUsesVisibleIPadSplitViewWidth() {
        // iPad mini 横屏中 NavigationSplitView 可能把 1133pt 整窗宽度交给 detail，
        // 同时以 300pt leading safe area 表达侧栏；composer 必须只消费剩余的 833pt。
        let layout = ConversationLayout(
            containerWidth: 1133,
            horizontalSizeClass: .regular,
            safeAreaInsets: EdgeInsets(top: 0, leading: 300, bottom: 0, trailing: 0)
        )

        XCTAssertEqual(layout.horizontalInset, 24)
        XCTAssertEqual(layout.composerAvailableWidth, 785)
        XCTAssertEqual(layout.composerMaxWidth, 785)
        XCTAssertFalse(
            ConversationLayout.usesCompactComposerMetrics(
                availableWidth: layout.composerMaxWidth,
                horizontalSizeClass: .regular
            ),
            "regular size class 的 iPad 分栏使用标准输入指标"
        )
        XCTAssertLessThanOrEqual(
            layout.composerMaxWidth + layout.horizontalInset * 2,
            833,
            "输入卡和目标栏不能超过实际 detail 列宽"
        )
    }

    func testConversationLayoutKeepsIPadMiniComposerInsideConversationTrack() {
        let layout = ConversationLayout(
            containerWidth: 744,
            horizontalSizeClass: .regular
        )

        XCTAssertEqual(layout.horizontalInset, 16)
        XCTAssertEqual(layout.composerAvailableWidth, 712)
        XCTAssertEqual(layout.composerMaxWidth, 712)
        XCTAssertEqual(layout.composerMaxWidth + layout.horizontalInset * 2, 744)
        XCTAssertFalse(
            ConversationLayout.usesCompactComposerMetrics(
                availableWidth: layout.composerMaxWidth,
                horizontalSizeClass: .regular
            ),
            "iPad mini 竖屏仍使用标准输入尺寸"
        )
    }

    func testConversationLayoutUsesStandardMetricsForMeasuredLandscapeDetailTrack() {
        // 真机横屏：1133pt 整窗减去约 300pt 侧栏后，内容测量宽度约 832pt。
        // 布局直接采用测量值，不再做 safe area 减法，因此不会重复扣除侧栏
        // 被误算成 528pt 而落入紧凑分支、隐藏快捷行开关。
        let layout = ConversationLayout(
            containerWidth: 832,
            horizontalSizeClass: .regular
        )

        XCTAssertFalse(
            ConversationLayout.usesCompactComposerMetrics(
                availableWidth: min(layout.composerAvailableWidth, layout.composerMaxWidth),
                horizontalSizeClass: .regular
            ),
            "横屏 detail 列必须使用标准输入指标"
        )
    }

    func testConversationLayoutUsesCompactMetricsOnPhone() {
        XCTAssertTrue(
            ConversationLayout.usesCompactComposerMetrics(
                availableWidth: 390,
                horizontalSizeClass: .compact
            ),
            "手机端继续使用紧凑指标"
        )
    }

    func testConversationLayoutFallsBackToWidthWithoutSizeClass() {
        XCTAssertTrue(
            ConversationLayout.usesCompactComposerMetrics(
                availableWidth: 390,
                horizontalSizeClass: nil
            )
        )
        XCTAssertFalse(
            ConversationLayout.usesCompactComposerMetrics(
                availableWidth: 744,
                horizontalSizeClass: nil
            )
        )
    }

    func testConversationLayoutForcesCompactMetricsInExtremelyNarrowRegularSplit() {
        XCTAssertTrue(
            ConversationLayout.usesCompactComposerMetrics(
                availableWidth: 520,
                horizontalSizeClass: .regular
            )
        )
    }

    func testComposerStatusTrayCrowdedState() async throws {
        let view = makeComposerStatusTrayCrowdedView(width: 1024, height: 768)

        // 1024pt 的首帧偶尔出现合成色差。同一窗口内的第二次绘制与原基准一致。
        try await assertStabilizedConversationSnapshot(
            of: view,
            size: CGSize(width: 1024, height: 768), precision: 0.995,
            warmUpRenderer: true
        )
    }

    func testComposerStatusTrayIPadMiniPortraitWidth() async throws {
        let view = makeComposerStatusTrayCrowdedView(
            width: 744,
            height: 1133,
            usesCompactIPadDefault: true
        )

        try await assertStabilizedConversationSnapshot(
            of: view,
            size: CGSize(width: 744, height: 1133)
        )
    }

    func testComposerSurfaceIPadMiniIncreasedContrast() async throws {
        let view = makeComposerStatusTrayCrowdedView(
            width: 744,
            height: 1133,
            usesCompactIPadDefault: true
        )

        try await assertStabilizedConversationSnapshot(
            of: view,
            size: CGSize(width: 744, height: 1133),
            contrast: .high
        )
    }

    func testComposerStatusTrayIPadMiniLandscapeDetailWidth() async throws {
        // 横屏回归：1133pt 整窗减去约 300pt 侧栏后，detail 列约 832pt。
        // Composer 按内容测量宽度必须用标准指标（快捷行、按钮文字标签都在），
        // 不允许被 safe area 提案算术把宽度算小而退化成紧凑布局。
        // NavigationSplitView 在快照宿主中的列宽提案与真机不一致，无法直接包装；
        // 这里固定为真实 detail 列宽，真机横屏行为仍需设备验收。
        let view = makeComposerStatusTrayCrowdedView(
            width: 832,
            height: 744,
            usesCompactIPadDefault: true,
            workbenchWidth: 1133
        )

        try await assertStabilizedConversationSnapshot(
            of: view,
            size: CGSize(width: 832, height: 744)
        )
    }

    func testComposerStatusTrayIPadMiniSplitViewWidth() async throws {
        let view = makeComposerStatusTrayCrowdedView(
            width: 375,
            height: 744,
            usesCompactIPadDefault: true,
            keyboardVisible: nil
        )

        try await assertStabilizedConversationSnapshot(
            of: view,
            size: CGSize(width: 375, height: 744)
        )
    }

    func testComposerStatusTrayCrowdedCompactWidth() async throws {
        let view = makeComposerStatusTrayCrowdedView(width: 420, height: 768, keyboardVisible: false)

        try await assertStabilizedConversationSnapshot(
            of: view,
            size: CGSize(width: 420, height: 768)
        )
    }

    func testComposerStatusTrayExtremelyNarrowCompactWidth() async throws {
        let view = makeComposerStatusTrayCrowdedView(width: 320, height: 700, keyboardVisible: false)

        try await assertStabilizedConversationSnapshot(
            of: view,
            size: CGSize(width: 320, height: 700)
        )
    }

    func testMiniUsageAndInputShareOneSurface() async throws {
        let appStore = makeSnapshotAppStore()
        let theme = makeThemeStore()
        theme.applyDeviceDefaultFontScale(isPad: true, screenSize: CGSize(width: 744, height: 1_133))
        let project = AgentProject(id: "design", name: "Design", path: "/demo")
        let session = makeSnapshotSession(
            id: "usage", project: project,
            title: "输入区", status: SessionStatus.completed.rawValue, preview: "",
            rateLimit: RateLimitSummary(limitName: "Codex", primaryUsedPercent: 87, primaryResetsAt: 1_782_883_260)
        )
        let store = makeComposerStore(
            appStore: appStore, conversation: makeSnapshotConversationStore(appStore: appStore),
            project: project, session: session
        )
        store.sessionControlStateByID[session.id] = .takenOver
        for (label, collapsed, details) in [("editing", false, false), ("collapsed", true, false), ("details", true, true)] {
            let view = ZStack(alignment: .bottom) {
                theme.tokens(for: .dark).conversationCanvasBackground
                ComposerView(availableWidth: 712, initialGoalStatusExpanded: details, initialComposerCollapsed: collapsed)
                    .padding(16)
            }
            .environmentObject(store)
            .environmentObject(theme)
            .environment(\.colorScheme, .dark)
            .environment(\.horizontalSizeClass, .regular)
            try await assertStabilizedConversationSnapshot(
                of: view, size: CGSize(width: 744, height: 252), precision: 0.995,
                scheme: .dark, named: label, warmUpRenderer: true
            )
        }
    }

    func testComposerStatusTrayCollapsedBlockedObserveDark() async throws {
        let themeStore = makeThemeStore()
        let id = "collapsed-blocked"
        let goal = ThreadGoal(
            threadID: "thread-\(id)",
            objective: "等待用户补充权限后继续执行。",
            status: .blocked,
            tokenBudget: 2_000_000,
            tokensUsed: 640_000,
            timeUsedSeconds: 820,
            createdAt: snapshotMessageDate,
            updatedAt: snapshotMessageDate
        )
        let appStore = makeSnapshotAppStore()
        let store = selectedConversationStore(
            appStore: appStore, conversation: makeSnapshotConversationStore(appStore: appStore),
            id: id, title: "等待授权", activeTurnID: "turn-blocked", goal: goal
        )
        store.sessionControlStateByID[id] = .observing
        store.threadGoalErrorsBySessionID[id] = "缺少所需权限，等待用户处理后重试。"
        XCTAssertNotNil(store.selectedSessionControlNotice)
        XCTAssertNotNil(store.threadGoalErrorMessage)

        let layout = ConversationLayout(containerWidth: 390, horizontalSizeClass: .compact)
        let view = ZStack(alignment: .bottom) {
            themeStore.tokens(for: .dark).conversationCanvasBackground
            ComposerView(availableWidth: layout.composerAvailableWidth, initialGoalStatusExpanded: false)
                .padding(.horizontal, layout.composerHorizontalInset)
                .padding(.bottom, 8)
        }
        .environmentObject(store)
        .environmentObject(themeStore)
        .environment(\.phoneConversationKeyboardVisible, false)
        .environment(\.horizontalSizeClass, .compact)
        .environment(\.colorScheme, .dark)
        .environment(\.locale, Locale(identifier: "zh-Hans"))

        try await assertStabilizedConversationSnapshot(
            of: view, size: CGSize(width: 390, height: 260), precision: 0.995, scheme: .dark
        )
    }

    func testComposerStatusTrayExpandedCrowdedState() async throws {
        let view = makeComposerStatusTrayCrowdedView(width: 420, height: 768, goalExpanded: true, keyboardVisible: false)

        try await assertStabilizedConversationSnapshot(
            of: view,
            size: CGSize(width: 420, height: 768),
            warmUpRenderer: true
        )
    }

    func testComposerStatusTrayExpandedWideState() async throws {
        // iPad 宽屏展开态必须继续和输入卡共用整条 composer 轨道，防止状态栏退回旧的 680pt 上限。
        let view = makeComposerStatusTrayCrowdedView(width: 1024, height: 768, goalExpanded: true)

        try await assertStabilizedConversationSnapshot(
            of: view,
            size: CGSize(width: 1024, height: 768), precision: 0.995
        )
    }

    func testCompletedGoalStatusTrayRemainsVisibleAfterTurnFinishes() async throws {
        let view = makeComposerStatusTrayCrowdedView(
            width: 744,
            height: 768,
            usesCompactIPadDefault: true,
            goalStatus: .complete,
            sessionStatus: SessionStatus.completed.rawValue
        )

        try await assertStabilizedConversationSnapshot(
            of: view,
            size: CGSize(width: 744, height: 768)
        )
    }

    func testExpandedGoalTrayDarkMaterialSeparatesBackdropContent() async throws {
        let themeStore = makeThemeStore()
        let id = "dark-material"
        let goal = ThreadGoal(
            threadID: "thread-\(id)",
            objective: "更新 Apple Design skill，并验证目标浮层不会和后方卡片内容发生视觉冲突。",
            status: .active,
            tokenBudget: 2_000_000,
            tokensUsed: 820_000,
            timeUsedSeconds: 1_420,
            createdAt: snapshotMessageDate,
            updatedAt: snapshotMessageDate
        )
        let appStore = makeSnapshotAppStore()
        let store = selectedConversationStore(
            appStore: appStore, conversation: makeSnapshotConversationStore(appStore: appStore),
            id: id, title: "更新设计规范", goal: goal
        )
        let layout = ConversationLayout(containerWidth: 760, horizontalSizeClass: .regular)

        let view = ZStack(alignment: .bottom) {
            Color(red: 0.063, green: 0.067, blue: 0.078)
            VStack(alignment: .leading, spacing: 10) {
                Text("$apple-design")
                    .font(.title2.bold())
                Text("Use this skill to review typography, spacing, interaction states, and platform conventions.")
                    .font(.body)
                Text("⌘  Update skill")
                    .font(.callout.monospaced())
            }
            .foregroundStyle(.white)
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color(red: 0.141, green: 0.153, blue: 0.180),
                in: RoundedRectangle(cornerRadius: 18, style: .continuous)
            )
            .padding(28)

            ComposerView(availableWidth: layout.composerAvailableWidth, initialGoalStatusExpanded: true)
                .padding(.horizontal, layout.composerHorizontalInset)
                .padding(.bottom, layout.composerBottomPadding)
        }
        .environmentObject(store)
        .environmentObject(themeStore)
        .environment(\.horizontalSizeClass, .regular)
        .environment(\.colorScheme, .dark)
        .environment(\.locale, Locale(identifier: "zh-Hans"))
        .frame(width: 760, height: 360)

        // SwiftUI 离屏绘制会跳过材质模糊，必须把文字和托盘放进同一个可见窗口。
        try await assertStabilizedConversationSnapshot(
            of: view, size: CGSize(width: 760, height: 360), precision: 0.995, scheme: .dark, waitForStableGlass: true
        )
    }

    private func makeComposerStatusTrayCrowdedView(
        width: CGFloat,
        height: CGFloat,
        goalExpanded: Bool = false,
        usesCompactIPadDefault: Bool = false,
        keyboardVisible: Bool? = nil,
        workbenchWidth: CGFloat? = nil,
        goalStatus: ThreadGoalStatus = .active,
        sessionStatus: String = "running"
    ) -> some View {
        let project = AgentProject(id: "tray-project", name: "tray-project", path: "/Users/me/code/tray-project")
        let sessionID = "crowded"
        let threadID = "thread-\(sessionID)"
        let english = AppLanguage.stored() == .english
        let goal = ThreadGoal(
            threadID: threadID,
            objective: english ? "Keep takeover, quota and goal details above the composer."
                : "你是 Mimi Remote 的多 Agent 产品研发团队主控，需要把目标、接管和额度状态压缩到输入框上方。",
            status: goalStatus,
            tokenBudget: 12_000_000,
            tokensUsed: 10_200_000,
            timeUsedSeconds: 25_740,
            createdAt: snapshotMessageDate,
            updatedAt: snapshotMessageDate
        )
        let session = makeSnapshotSession(
            id: sessionID,
            project: project,
            title: english ? "Composer status" : "Composer 状态托盘",
            status: sessionStatus,
            preview: "验证接管、额度和目标同时出现时的底部 composer 布局。",
            activeTurnID: SessionStore.isRunningStatus(sessionStatus) ? "turn-crowded" : nil,
            rateLimit: RateLimitSummary(limitName: "Codex", primaryUsedPercent: 85, primaryResetsAt: 1_782_883_260),
            goal: goal
        )
        let appStore = makeSnapshotAppStore()
        let conversationStore = makeSnapshotConversationStore(appStore: appStore)
        conversationStore.setHistory([
            CodexHistoryMessage(
                role: "assistant",
                content: english ? "Checking the composer layout."
                    : "这条消息用于把 composer 推到真实会话底部；状态托盘应该保持紧凑，不要把输入框挤出首屏。",
                createdAt: snapshotMessageDate, turnID: "turn-crowded", itemID: "item-crowded",
                sendStatus: session.isRunning ? .sending : .confirmed,
                turnLifecycle: session.isRunning ? .inProgress : .completed
            )
        ], sessionID: sessionID)
        let themeStore = makeThemeStore()
        if usesCompactIPadDefault {
            themeStore.applyDeviceDefaultFontScale(
                isPad: true,
                screenSize: CGSize(width: 744, height: 1_133)
            )
        }
        let models = [
            CodexAppServerModelOption(
                id: "gpt-5.5",
                title: "GPT-5.5",
                isDefault: true,
                supportedReasoningEfforts: ["xhigh"],
                defaultReasoningEffort: "xhigh"
            )
        ]
        let sessionStore = makeComposerStore(
            appStore: appStore, conversation: conversationStore, project: project, session: session, models: models
        )
        sessionStore.sessionControlStateByID[sessionID] = session.isRunning ? .observing : .takenOver
        XCTAssertEqual(sessionStore.selectedThreadGoal?.status, goalStatus)
        XCTAssertEqual(sessionStore.selectedCodexUsageDisplay?.isNearLimit, true)
        XCTAssertNil(sessionStore.selectedQuotaNotice)
        XCTAssertEqual(sessionStore.selectedSessionControlNotice != nil, session.isRunning)

        let composerDefaultsSuite = "ConversationSnapshotTests.Composer.\(UUID().uuidString)"
        let composerDefaults = UserDefaults(suiteName: composerDefaultsSuite)!
        addTeardownBlock { composerDefaults.removePersistentDomain(forName: composerDefaultsSuite) }
        composerDefaults.set(true, forKey: "composer.shortcuts.expanded")

        return ConversationView(initialGoalStatusExpanded: goalExpanded)
            .snapshotConversationDetail(
                size: CGSize(width: width, height: height), store: sessionStore, theme: themeStore,
                keyboardVisible: keyboardVisible, workbenchWidth: workbenchWidth
            )
            .defaultAppStorage(composerDefaults)
    }

    func testProjectSessionDashboard() async throws {
        let project = AgentProject(id: "mimi-remote", name: "mimi-remote", path: "/Users/me/code/mimi-remote")
        let sessions = [
            makeSnapshotSession(
                id: "running",
                project: project,
                title: "接入 Codex app-server runtime",
                status: "running",
                preview: "正在把 assistant_delta 合并到稳定消息气泡里。",
                activeTurnID: "turn-running",
                usage: UsageSummary(inputTokens: 4_200, outputTokens: 960, totalTokens: 5_160, costUSD: Decimal(string: "0.0312")),
                rateLimit: RateLimitSummary(remainingRequests: 18, remainingTokens: nil, resetAt: nil)
            ),
            makeSnapshotSession(
                id: "approval",
                project: project,
                title: "确认文件变更审批",
                status: "waiting_for_approval",
                preview: "agentd 捕获到 patchUpdated，需要在 iPad 上明确批准。",
                pendingApproval: ApprovalSummary(id: "approval-1", title: "写入 diff", kind: "file_change", count: 2)
            ),
            makeSnapshotSession(
                id: "history",
                project: project,
                title: "历史会话分页加载",
                status: "history",
                preview: "只加载最近消息，向上滚动时再按 cursor 补旧内容。",
                runtimeProvider: "claude"
            ),
            makeSnapshotSession(
                id: "done",
                project: project,
                title: "README 迁移说明",
                status: "completed",
                preview: "记录 Tailscale、Token 和 app-server 本机监听。"
            )
        ]
        let (store, defaults) = try await makeWorkbenchStores(projects: [project], sessions: sessions, now: snapshotMessageDate)
        defaults.set(true, forKey: WorkspaceSessionBrowseScope.defaultShowAllRuntimesPreferenceKey)
        try await assertWorkbenchSnapshot(
            sessionStore: store, defaults: defaults, route: .workspaces, workspaceID: project.id,
            width: 1_194, height: 834, idiom: .pad, sizeClass: .regular,
            visible: ["sidebar.workspace.\(project.id)", "sidebar.session.approval", "sidebar.session.running",
                      "sessions.row.history", "sessions.row.done"]
        )
    }

    func testSessionRuntimeIconsInPhoneConversationRows() {
        let project = AgentProject(id: "runtime-badges", name: "runtime-badges", path: "/Users/me/code/runtime-badges")
        let themeStore = makeThemeStore()
        let codex = makeSnapshotSession(
            id: "runtime-codex",
            project: project,
            title: "从当前 main 分支创建新的 worktree 并优化会话列表中的分支信息展示",
            status: "completed",
            preview: "Codex 会话",
            context: SessionContextSnapshot(
                git: SessionContextGitInfo(branch: "feature/session-git-branch-indicator")
            )
        )
        let claude = makeSnapshotSession(
            id: "runtime-claude",
            project: project,
            title: "检查兼容性",
            status: "history",
            preview: "Claude Code 会话",
            runtimeProvider: "claude"
        )

        let view = VStack(spacing: 8) {
            SessionIndexRow(
                session: codex,
                foregroundActivity: nil,
                isSelected: true,
                isPinned: false,
                isArchived: false,
                reminder: nil,
                isObserving: false,
                density: .compact,
                leadingSlot: .runtimeIcon
            )
            SessionIndexRow(
                session: claude,
                foregroundActivity: nil,
                isSelected: false,
                isPinned: false,
                isArchived: false,
                reminder: nil,
                isObserving: false,
                density: .compact,
                leadingSlot: .runtimeIcon
            )
        }
        .padding(16)
        .environmentObject(themeStore)
        .environment(\.colorScheme, .light)
        .background(themeStore.tokens(for: .light).background)
        .frame(width: 390, height: 180)

        assertSnapshot(
            of: view,
            as: .image(precision: 0.98, layout: .fixed(width: 390, height: 180))
        )
    }

    func testSessionMetadataPrefersWorkingDirectoryOverProjectName() {
        let project = AgentProject(
            id: "shared-project",
            name: "codex-ipad-agent",
            path: "/Users/me/worktrees/codex-ipad-agent/mim-96"
        )
        let session = makeSnapshotSession(
            id: "worktree-session",
            project: project,
            title: "验证 worktree 目录",
            status: "history",
            preview: ""
        )

        XCTAssertEqual(
            SessionIndexRow.metadataDirectoryText(for: session),
            "/Users/me/worktrees/codex-ipad-agent/mim-96"
        )
    }

    func testSessionRuntimeIconsAndPreviewInDarkIPadConversationRows() {
        let project = AgentProject(
            id: "runtime-dark",
            name: "codex-ipad-agent",
            path: "/Users/me/code/codex-ipad-agent"
        )
        let themeStore = makeThemeStore()
        let codex = makeSnapshotSession(
            id: "runtime-dark-codex",
            project: project,
            title: "Review MIM-96 会话列表细节",
            status: "completed",
            preview: "Codex 会话",
            context: SessionContextSnapshot(
                git: SessionContextGitInfo(branch: "codex/mim-96-refine-session-ui")
            )
        )
        let claude = makeSnapshotSession(
            id: "runtime-dark-claude",
            project: project,
            title: "检查深色模式下的目录对齐",
            status: "history",
            preview: "Claude Code 会话",
            runtimeProvider: "claude"
        )

        let view = VStack(spacing: 8) {
            SessionIndexRow(
                session: codex,
                foregroundActivity: nil,
                isSelected: true,
                isPinned: true,
                isArchived: false,
                reminder: nil,
                isObserving: false,
                isUnread: true,
                density: .table,
                leadingSlot: .runtimeIcon,
                showsSessionPreview: true
            )
            SessionIndexRow(
                session: claude,
                foregroundActivity: nil,
                isSelected: false,
                isPinned: false,
                isArchived: false,
                reminder: nil,
                isObserving: false,
                density: .table,
                leadingSlot: .runtimeIcon,
                showsSessionPreview: true
            )
        }
        .padding(16)
        .environmentObject(themeStore)
        .environment(\.colorScheme, .dark)
        .frame(width: 744, height: 190)
        .background(themeStore.tokens(for: .dark).background)

        assertSnapshot(
            of: view,
            as: .image(precision: 0.98, layout: .fixed(width: 744, height: 190))
        )
    }

    func testNarrowPhoneSearchKeepsClearAndFilterActions() async throws {
        try await assertSessionLibrarySnapshot(width: 320, height: 500, idiom: .phone, query: "检查")
    }

    func testSessionLibraryDensityAndAccessibilityLayouts() async throws {
        try await assertSessionLibrarySnapshot(width: 320, height: 640, idiom: .phone, named: "iphone-320-light")
        try await assertSessionLibrarySnapshot(width: 390, height: 844, idiom: .phone, named: "iphone-390-light")
        try await assertSessionLibrarySnapshot(width: 744, height: 980, named: "ipad-mini-744-light")
        try await assertSessionLibrarySnapshot(
            width: 1_366, height: 900, scheme: .dark, increasedContrast: true, named: "ipad-pro-1366-dark-contrast"
        )
        try await assertSessionLibrarySnapshot(width: 375, height: 812, named: "split-375-light")
        try await assertSessionLibrarySnapshot(
            width: 1_366, height: 900, dynamicTypeSize: .accessibility3, named: "ipad-pro-1366-ax3"
        )
    }

    func testUnifiedWorkbenchSidebarNavigationChrome() async throws {
        let project = AgentProject(
            id: "sidebar-monitor-project",
            name: "codex-ipad-agent",
            path: "/Users/me/code/codex-ipad-agent"
        )
        let needYou = makeSnapshotSession(
            id: "sidebar-needs-you",
            project: project,
            title: "确认 MIM-104 交互细节",
            status: SessionStatus.waitingForInput.rawValue,
            preview: ""
        )
        let running = makeSnapshotSession(
            id: "sidebar-running",
            project: project,
            title: "重新录制五档视觉快照",
            status: SessionStatus.running.rawValue,
            preview: "",
            activeTurnID: "sidebar-turn",
            updatedAt: snapshotMessageDate.addingTimeInterval(-12 * 60)
        )
        let completed = makeSnapshotSession(
            id: "sidebar-completed",
            project: project,
            title: "整理最新设计补充",
            status: SessionStatus.completed.rawValue,
            preview: "",
            recencyAt: snapshotMessageDate.addingTimeInterval(-3 * 60)
        )
        let (store, defaults) = try await makeWorkbenchStores(
            projects: [project], sessions: [needYou, running, completed], now: snapshotMessageDate
        )
        try await assertWorkbenchSnapshot(
            sessionStore: store, defaults: defaults, route: .sessions,
            width: 1_024, height: 1_366, idiom: .pad, sizeClass: .regular,
            visible: ["sidebar.sessions", "sidebar.session.sidebar-needs-you", "sidebar.session.sidebar-running",
                      "sidebar.session.sidebar-completed", "sidebar.devices"]
        )
    }

    func testAppearancePreview() {
        let defaults = UserDefaults(suiteName: "ConversationSnapshotTests.Appearance.\(UUID().uuidString)")!
        let themeStore = ThemeStore(defaults: defaults)
        let workspaceAppearanceStore = WorkspaceAppearanceStore(defaults: defaults)
        themeStore.mode = .dark
        themeStore.preset = .gruvbox
        themeStore.uiFontPreset = .rounded
        themeStore.codeFontPreset = .menlo
        themeStore.setFontScale(1.1)

        let view = NavigationStack {
            AppearanceView(profileID: "snapshot-profile")
        }
        .environmentObject(themeStore)
        .environmentObject(workspaceAppearanceStore)
        .environment(\.colorScheme, .dark)
        .frame(width: 560, height: 1180)

        // 导航标题与字形度量因系统版本而异，两套基线使用相同的比对精度。
        let baseline: String?
        if #available(iOS 27.0, *) {
            baseline = "ios27"
        } else {
            baseline = nil
        }
        assertSnapshot(
            of: view,
            as: .image(precision: 0.98, layout: .fixed(width: 560, height: 1180)),
            named: baseline
        )
    }

    private func makeThemeStore() -> ThemeStore {
        let suiteName = "ConversationSnapshotTests.Theme.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        return ThemeStore(defaults: defaults)
    }

    /// 用真实工作台锁住日期分组、置顶、未读标记、两档密度与辅助功能回退。
    private func assertSessionLibrarySnapshot(
        width: CGFloat, height: CGFloat, idiom: UIUserInterfaceIdiom = .pad,
        scheme: ColorScheme = .light, dynamicTypeSize: DynamicTypeSize = .large,
        increasedContrast: Bool = false, query: String = "", named name: String? = nil,
        testName: String = #function, line: UInt = #line
    ) async throws {
        // 宽侧栏按真实时钟判断 12 小时内的失败会话；列表按注入时钟分组。两边都要稳定地越过边界。
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: snapshotMessageDate)
        func localDate(dayOffset: Int, hour: Int, minute: Int) -> Date {
            let day = calendar.date(byAdding: .day, value: dayOffset, to: today) ?? today
            return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day) ?? day
        }
        // 固定当天 22:00：与 08:42 失败样例相隔超过 12h，避免测试因运行时间落入「待你处理」窗口而漂移，
        // 同时保持所有今日样例稳定归属「今天」日期分桶。
        let snapshotNow = localDate(dayOffset: 0, hour: 22, minute: 0)
        let project = AgentProject(
            id: "session-list-project",
            name: "codex-ipad-agent",
            path: "/Users/me/worktrees/codex-ipad-agent/mim-104"
        )
        let secondProject = AgentProject(
            id: "session-list-second-project",
            name: "poster-studio",
            path: "/Users/me/code/xhs-poster-studio"
        )

        let active = makeSnapshotSession(
            id: "session-list-active",
            project: project,
            title: "正在整理 **MIM-104** 会话列表",
            status: SessionStatus.running.rawValue,
            preview: "同步核对侧边栏状态和扁平列表",
            activeTurnID: "turn-active",
            recencyAt: localDate(dayOffset: 0, hour: 10, minute: 18)
        )
        let pinned = makeSnapshotSession(
            id: "session-list-pinned",
            project: project,
            title: "固定在顶部的发布检查",
            status: SessionStatus.history.rawValue,
            preview: "检查真机安装与回归结果",
            runtimeProvider: "claude"
        )
        let historyRows: [AgentSession] = [
            makeSnapshotSession(
                id: "session-list-today-1",
                project: project,
                title: "## 宽屏列对齐\n并压平标题换行",
                status: SessionStatus.history.rawValue,
                preview: "预览紧跟标题，右侧只保留紧凑元数据",
                recencyAt: localDate(dayOffset: 0, hour: 9, minute: 55)
            ),
            makeSnapshotSession(
                id: "session-list-today-2",
                project: project,
                title: "恢复侧边栏最近会话",
                status: SessionStatus.completed.rawValue,
                preview: "按需要你、进行中、刚完成、置顶和最近分层",
                recencyAt: localDate(dayOffset: 0, hour: 9, minute: 42)
            ),
            makeSnapshotSession(
                id: "session-list-today-3",
                project: project,
                title: "检查 project anchor 连续显示",
                status: SessionStatus.history.rawValue,
                preview: "同一项目后续行保留空槽，不重复 Emoji",
                recencyAt: localDate(dayOffset: 0, hour: 9, minute: 30)
            ),
            makeSnapshotSession(
                id: "session-list-today-4",
                project: project,
                title: "清理 Markdown 与换行",
                status: SessionStatus.history.rawValue,
                preview: "**标题** 和预览都保持单行可扫读",
                recencyAt: localDate(dayOffset: 0, hour: 9, minute: 18)
            ),
            makeSnapshotSession(
                id: "session-list-today-5",
                project: project,
                title: "验证发丝分隔线",
                status: SessionStatus.history.rawValue,
                preview: "分隔线从标题区域开始，组末不再绘制",
                recencyAt: localDate(dayOffset: 0, hour: 9, minute: 6)
            ),
            makeSnapshotSession(
                id: "session-list-today-other-project",
                project: secondProject,
                title: "生成小红书视觉素材",
                status: SessionStatus.history.rawValue,
                preview: "项目切换时立即出现新的图标锚点",
                runtimeProvider: "claude",
                recencyAt: localDate(dayOffset: 0, hour: 8, minute: 54)
            ),
            makeSnapshotSession(
                id: "session-list-today-7",
                project: project,
                title: "检查 compact 顶栏与安全区",
                status: SessionStatus.failed.rawValue,
                preview: "窄屏回退两行布局，不使用固定列宽",
                recencyAt: localDate(dayOffset: 0, hour: 8, minute: 42)
            ),
            makeSnapshotSession(
                id: "session-list-today-8",
                project: project,
                title: "保留 Inspector 完整路径",
                status: SessionStatus.history.rawValue,
                preview: "主列表只显示项目名称，详情仍有完整目录",
                recencyAt: localDate(dayOffset: 0, hour: 8, minute: 30)
            ),
            makeSnapshotSession(
                id: "session-list-today-9",
                project: project,
                title: "完成 MIM-104 快照验收",
                status: SessionStatus.history.rawValue,
                preview: "使用 90% 同项目的实机数据分布验证密度",
                recencyAt: localDate(dayOffset: 0, hour: 8, minute: 18)
            ),
        ]

        let (store, defaults) = try await makeWorkbenchStores(
            projects: [project, secondProject], sessions: [active, pinned] + historyRows, now: snapshotNow
        )
        store.pinnedSessionIDs = [pinned.id]
        store.setUnreadHistorySessionIDs([historyRows[1].id, historyRows[5].id])
        store.sessionSearchQuery = query
        let wide = width >= WorkbenchSidebarSurfaceMetrics.minimumContainerWidth
        var visible = ["sessions.row.\(pinned.id)", wide ? "sidebar.sessions" : "compact.dock.search"]
        if !query.isEmpty {
            visible += ["compact.dock.searchClear", "compact.dock.filter"]
        } else {
            visible.append("sessions.row.\(historyRows[1].id)")
            if !dynamicTypeSize.isAccessibilitySize && width > 320 {
                visible.append("sessions.row.\(historyRows[5].id)")
            }
        }
        try await assertWorkbenchSnapshot(
            sessionStore: store, defaults: defaults, route: .sessions,
            width: width, height: height, idiom: idiom, sizeClass: width >= 700 ? .regular : .compact,
            scheme: scheme, dynamicTypeSize: dynamicTypeSize, increasedContrast: increasedContrast,
            visible: visible, named: name, testName: testName, line: line
        )
    }

    private func snapshotImageDataURL(size: CGSize, accent: UIColor) -> String {
        let data = snapshotImage(size: size, accent: accent).pngData() ?? Data()
        return "data:image/png;base64,\(data.base64EncodedString())"
    }

    private func snapshotImage(size: CGSize, accent: UIColor) -> UIImage {
        // 用例固定为浅色。图片在挂入 SwiftUI 前绘制，不应继承模拟器当前的深色外观。
        let light = UITraitCollection(userInterfaceStyle: .light)
        let accent = accent.resolvedColor(with: light)
        return UIGraphicsImageRenderer(size: size).image { context in
            UIColor.systemBackground.resolvedColor(with: light).setFill()
            context.fill(CGRect(origin: .zero, size: size))
            accent.withAlphaComponent(0.16).setFill()
            context.fill(CGRect(x: 12, y: 12, width: size.width - 24, height: size.height - 24))
            accent.setStroke()
            context.cgContext.setLineWidth(6)
            context.cgContext.stroke(CGRect(x: 24, y: 24, width: size.width - 48, height: size.height - 48))
        }
    }

    /// 快照不能读取模拟器里真实配对过的 Mac；隔离偏好与 Keychain 后，composer 的默认状态才可复现。
    private func makeSnapshotAppStore() -> AppStore {
        let suiteName = "ConversationSnapshotTests.AppStore.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        return AppStore(defaults: defaults, tokenStore: TokenStore(keychain: TestKeychainOperations()))
    }

    private func makeSnapshotConversationStore(appStore: AppStore) -> ConversationStore {
        let store = ConversationStore()
        // 快照在 SessionStore 初始化前预置数据，必须明确写入同一个 HostScope；
        // 否则 Profile 隔离会正确地隐藏空命名空间中的旧测试数据。
        store.activate(profileID: appStore.activeHostScope.profileID)
        return store
    }

    private func makeSnapshotSession(
        id: String,
        project: AgentProject,
        title: String,
        status: String,
        preview: String,
        activeTurnID: TurnID? = nil,
        usage: UsageSummary? = nil,
        rateLimit: RateLimitSummary? = nil,
        pendingApproval: ApprovalSummary? = nil,
        goal: ThreadGoal? = nil,
        runtimeProvider: String? = nil,
        context: SessionContextSnapshot? = nil,
        createdAt: Date? = nil,
        updatedAt: Date? = nil,
        recencyAt: Date? = nil
    ) -> AgentSession {
        AgentSession(
            id: id,
            projectID: project.id,
            project: project.name,
            dir: project.path,
            title: title,
            status: status,
            source: "codex",
            runtimeProvider: runtimeProvider,
            resumeID: "thread-\(id)",
            createdAt: createdAt,
            updatedAt: updatedAt,
            recencyAt: recencyAt,
            preview: preview,
            activeTurnID: activeTurnID,
            lastSeq: 42,
            revision: 3,
            usage: usage,
            rateLimit: rateLimit,
            pendingApproval: pendingApproval,
            goal: goal,
            context: context
        )
    }
}

@MainActor
final class PendingApprovalCardSnapshotTests: SimplifiedChineseSnapshotTestCase {
    private let longCommand = """
    echo "=== find agentd logs ==="; ls -lat /private/tmp/*agentd* /private/tmp/mimi* /tmp/*agentd* 2>/dev/null | head
    echo "=== app LaunchAgent log config ==="; plutil -p "/Applications/Mimi Remote Mac.app/Contents/Library/LaunchAgents/com.gaixianggeng.mimi.mac.agentd.plist"
    echo "=== user logs ==="; ls -lat "$HOME/Library/Logs/" 2>/dev/null | grep -i mimi | head
    """

    func testPendingApprovalCardFitsIPhoneTouchLayout() {
        let view = makeCard(horizontalSizeClass: .compact)
            .padding(16)
            .frame(width: 390, height: 500, alignment: .top)
            .background(Color(uiColor: .systemGroupedBackground))

        assertSnapshot(
            of: view,
            as: .image(
                precision: 0.98, layout: .fixed(width: 390, height: 500),
                traits: UITraitCollection(userInterfaceStyle: .light)
            )
        )
    }

    func testApprovalPreviewInConstrainedPhoneComposer() {
        let view = makeCard(horizontalSizeClass: .compact)
            .environment(\.phoneApprovalMaximumHeight, 216)
            .environment(\.phoneConversationKeyboardVisible, false)
            .padding(.horizontal, 8)
            .frame(width: 320, height: 240)
            .background(Color(uiColor: .systemGroupedBackground))

        assertSnapshot(
            of: view,
            as: .image(
                precision: 0.98, layout: .fixed(width: 320, height: 240),
                traits: UITraitCollection(userInterfaceStyle: .light)
            )
        )
    }

    func testPendingApprovalCardUsesWiderIPadPreview() {
        let view = makeCard(horizontalSizeClass: .regular)
            .padding(20)
            .frame(width: 760, height: 500, alignment: .top)
            .background(Color(uiColor: .systemGroupedBackground))

        assertSnapshot(
            of: view,
            as: .image(
                precision: 0.98, layout: .fixed(width: 760, height: 500),
                traits: UITraitCollection(userInterfaceStyle: .light)
            )
        )
    }

    private func makeCard(horizontalSizeClass: UserInterfaceSizeClass) -> some View {
        let suiteName = "PendingApprovalCardSnapshotTests.Theme.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        let themeStore = ThemeStore(defaults: defaults)
        let approval = ApprovalSummary(
            id: "approval-touch-layout",
            title: L10n.format("ui.agent_requests_execution_command_value", longCommand),
            body: longCommand,
            kind: "command",
            risk: "high",
            count: nil
        )

        return PendingApprovalActionCard(
            approval: approval,
            runtimePresentation: SessionRuntimePresentation(
                runtimeProvider: horizontalSizeClass == .compact ? "codex" : "claude",
                source: "codex"
            ),
            isSendingDecision: false,
            onDecision: { _ in }
        )
        .environmentObject(themeStore)
        .environment(\.colorScheme, .light)
        .environment(\.horizontalSizeClass, horizontalSizeClass)
    }
}

@MainActor
final class PendingUserInputSheetSnapshotTests: SimplifiedChineseSnapshotTestCase {
    func testInlineUserInputCardMatchesApprovalChromeOnIPad() {
        let request = AgentUserInputRequest(
            id: "inline-style-request",
            threadID: "inline-style-thread",
            turnID: "inline-style-turn",
            itemID: "inline-style-item",
            questions: [
                AgentUserInputQuestion(
                    id: "implementation",
                    header: "实现方式",
                    question: "你希望接下来按哪一种方式继续？",
                    isOther: false,
                    isSecret: false,
                    options: [
                        AgentUserInputOption(label: "直接实现", description: "按当前方案完成修改"),
                        AgentUserInputOption(label: "先看预览", description: "确认界面后再继续")
                    ]
                )
            ]
        )
        let suiteName = "PendingUserInputInlineSnapshotTests.Theme.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        let themeStore = ThemeStore(defaults: defaults)
        let view = PendingUserInputActionCard(
            request: request,
            runtimePresentation: SessionRuntimePresentation(runtimeProvider: "codex", source: "codex"),
            isSubmitting: false,
            draft: .constant(PendingUserInputDraft()),
            onSubmit: { _ in true }
        )
        .environmentObject(themeStore)
        .environment(\.colorScheme, .light)
        .padding(20)
        .frame(width: 760, height: 360, alignment: .top)
        .background(Color(uiColor: .systemGroupedBackground))

        assertSnapshot(
            of: view,
            as: .image(
                precision: 0.98, layout: .fixed(width: 760, height: 360),
                traits: UITraitCollection(userInterfaceStyle: .light)
            )
        )
    }

    func testLongMultiSelectFormKeepsBottomActionsVisibleOnIPhone() async throws {
        // 分步表单一次只渲染一题，必须让单题本身超过可用高度。
        let options = (1...16).map { index in
            AgentUserInputOption(
                label: "选项 \(index)",
                description: "这是用于验证小屏长表单滚动与文字换行的说明。"
            )
        }
        let questions = (1...2).map { index in
            AgentUserInputQuestion(
                id: "question-\(index)",
                header: "问题 \(index)",
                question: index == 1 ? "请选择这一组里所有需要继续执行的优化项。" : "请勾选需要复查的项目，或补充其他要求。",
                isOther: index == 2,
                isSecret: false,
                options: options,
                multiSelect: true
            )
        }
        let request = AgentUserInputRequest(
            id: "snapshot-request",
            threadID: "snapshot-thread",
            turnID: "snapshot-turn",
            itemID: "snapshot-item",
            questions: questions
        )
        let suiteName = "PendingUserInputSheetSnapshotTests.Theme.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let themeStore = ThemeStore(defaults: defaults)
        var draft = PendingUserInputDraft()
        draft.toggleOption(options[0].label, for: questions[0])
        draft.toggleOption(options[2].label, for: questions[0])
        draft.toggleOption(options[13].label, for: questions[1])
        draft.toggleOption(options[15].label, for: questions[1])
        draft.setFreeformAnswer("请一并检查分屏。", for: questions[1])
        var submitted: [String: [String]]?
        let view = PendingUserInputSheet(
            presentation: PendingUserInputPresentation(
                request: request,
                runtimePresentation: SessionRuntimePresentation(runtimeProvider: "claude", source: "claude")
            ),
            isSubmitting: false,
            draft: .constant(draft),
            onSubmit: { answers in
                submitted = answers
                return true
            }
        )
        .environmentObject(themeStore)
        .environment(\.accessibilityEnabled, true)
        .environment(\._accessibilityReduceMotion, true)
        .transaction { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }

        // 让 UIKit 按实际模态展示解析取消按钮和导航栏配色。
        let size = CGSize(width: 390, height: 844)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let previousKeyWindow = scene.keyWindow
        window.frame = CGRect(origin: .zero, size: size)
        window.overrideUserInterfaceStyle = .light
        window.traitOverrides.horizontalSizeClass = .compact
        window.rootViewController = UIHostingController(
            rootView: Color(uiColor: .systemBackground)
                .sheet(isPresented: .constant(true)) { view }
        )
        let animationsWereEnabled = UIView.areAnimationsEnabled
        UIView.setAnimationsEnabled(false)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousKeyWindow?.makeKey()
            UIView.setAnimationsEnabled(animationsWereEnabled)
        }
        // 滚动后导航栏材质也要等到实际显示的内容跟上，不能在设置偏移量的同一帧截图。
        func waitForSheetLayout(atBottomOf scroll: UIScrollView? = nil) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            var previousFrame: CGRect?
            var stableFrames = 0
            repeat {
                window.layoutIfNeeded()
                let settled = scroll.map {
                    distanceFromBottom($0) <= 1 && $0.layer.presentation()?.bounds == $0.bounds
                } ?? true
                if let sheet = window.rootViewController?.presentedViewController,
                   sheet.view.window === window, !sheet.isBeingPresented,
                   sheet.transitionCoordinator == nil, settled {
                    let frame = sheet.view.convert(sheet.view.bounds, to: window)
                    stableFrames = frame == previousFrame ? stableFrames + 1 : 0
                    if stableFrames == 3 { return }
                    previousFrame = frame
                } else {
                    previousFrame = nil
                    stableFrames = 0
                }
                try await Task.sleep(for: .milliseconds(16))
            } while ContinuousClock.now < deadline
            XCTFail("问答弹窗应完成呈现和滚动并稳定布局后再截图")
        }
        try await waitForSheetLayout()
        let sheet = try XCTUnwrap(window.rootViewController?.presentedViewController?.view)
        let testName = #function
        func capture(_ name: String?) {
            let image = UIGraphicsImageRenderer(size: size).image { _ in
                XCTAssertTrue(window.drawHierarchy(in: window.bounds, afterScreenUpdates: true))
            }
            assertSnapshot(of: image, as: .image(precision: 0.995), named: name, testName: testName)
        }
        func action(_ key: String) async throws -> (button: NSObject, frame: CGRect) {
            let label = L10n.text(key)
            let deadline = ContinuousClock.now + .seconds(2)
            var candidate = sheetButton(label, in: sheet)
            while candidate == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(16))
                window.layoutIfNeeded()
                candidate = sheetButton(label, in: sheet)
            }
            let button = try XCTUnwrap(candidate, "缺少底部操作：\(label)")
            let frame = window.convert(button.accessibilityFrame, from: scene.screen.coordinateSpace)
            XCTAssertFalse(button.accessibilityTraits.contains(.notEnabled), label)
            XCTAssertFalse(frame.isEmpty, label)
            XCTAssertTrue(window.bounds.contains(frame), label)
            XCTAssertGreaterThan(frame.midY, size.height * 0.8, label)
            return (button, frame)
        }

        let next = try await action("ui.turn_hint_next_step")
        let skip = try await action("ui.skip")
        let firstPage = try XCTUnwrap(conversationTimelineScrollView(in: sheet))
        XCTAssertGreaterThan(distanceFromBottom(firstPage), 80)
        capture(nil)
        guard next.button.accessibilityActivate() else { return XCTFail("底部下一步无法进入末题") }
        let before = try await action("ui.submit")
        let scroll = try XCTUnwrap(conversationTimelineScrollView(in: sheet))
        let start = scroll.contentOffset.y
        let bottom = scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
        XCTAssertGreaterThan(bottom - start, 80, "末题应有实际溢出")
        scroll.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
        try await waitForSheetLayout(atBottomOf: scroll)
        XCTAssertGreaterThan(scroll.contentOffset.y - start, 80)
        XCTAssertLessThanOrEqual(distanceFromBottom(scroll), 1)
        let submit = try await action("ui.submit")
        let finalSkip = try await action("ui.skip")
        XCTAssertEqual(submit.frame.midY, before.frame.midY, accuracy: 1)
        XCTAssertEqual(finalSkip.frame.midY, skip.frame.midY, accuracy: 1)
        capture("last-page-bottom")
        XCTAssertTrue(submit.button.accessibilityActivate())
        XCTAssertEqual(submitted?[questions[0].id], ["选项 1", "选项 3"])
        XCTAssertEqual(submitted?[questions[1].id], ["选项 14", "选项 16", "请一并检查分屏。"])
    }

    // 弹窗的操作栏没有显式 identifier，按实际本地化按钮而非同名静态文字定位。
    private func sheetButton(_ label: String, in root: UIView) -> NSObject? {
        findAccessibilityElement(in: root) {
            $0.accessibilityTraits.contains(.button) && $0.accessibilityLabel == label
        }
    }
}
