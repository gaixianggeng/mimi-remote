import Foundation

enum WorkspaceOpenOutcome: Equatable {
    /// 工作区选择已经提交；会话首屏由 WorkspaceRoot 的独立加载生命周期继续补齐。
    case opened(workspaceID: String)
    case cancelled
    case failed(String)

    var didOpen: Bool {
        if case .opened = self {
            return true
        }
        return false
    }
}

enum ConnectionFirstLoadOutcome: Equatable {
    case loaded
    case failed
    case cancelled
}

// 启动恢复、项目选择与 Worktree 生命周期从稳定外观 API 中拆出。
extension SessionStore {
    func bootstrap() async {
#if DEBUG
        if appStore.shouldSeedDebugWorkbenchUI {
            applyDebugWorkbenchUISeedIfNeeded()
            return
        }
#endif
        // RootView 在 Tailcat 选路和 preflight 之前就持有了预热窗口；这里再持有一份，
        // 保证从任何分支返回时都归还，未配置或提前退出的启动不会把过渡留在屏幕上。
        let warmUpToken = beginConnectionWarmUp()
        defer { endConnectionWarmUp(warmUpToken) }
        guard appStore.isConfigured else {
            return
        }
        // 冷启动有两层“没就绪”：① VPN / Tailscale 隧道还没建好，首个 HTTP 请求就失败；
        // ② agentd 的 HTTP 端口先于 app-server gateway 上游就绪——projects 能立刻拿到，但首个
        // 会话请求 / WebSocket 连接会因为上游还没接受连接而失败。scenePhase 的 .active 回调在
        // 冷启动不会触发（没有 background→active 切换），所以这里必须自己退避重试，直到数据
        // 真正加载完成。否则只要 projects 一到手就收手，首屏会停在“有项目、无会话、点什么都
        // 连不上”的半成品状态，只能靠用户杀进程重开才恢复。
        await refreshUntilLoaded(maxWait: 45, autoAttach: true)
    }

    /// 只解析并合并恢复候选，不改变前台选择。是否接受候选由 Root 的 route revision 决定。
    func resolveSessionForRestore(_ snapshot: SessionRestoreSnapshot) async -> AgentSession? {
        if snapshot.requiresCurrentIndexEntry == true {
            guard connectionTermination == nil, !appStore.requiresRePairing else { return nil }
        }
        guard snapshot.matches(
                  profileID: appStore.activeHostScope.profileID,
                  endpoint: appStore.endpoint
              ),
              !snapshot.session.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let workspace = ensureWorkspaceForKnownProjectID(snapshot.session.projectID)
        else { return nil }
        let generation = sessionListGeneration
        let hostScope = appStore.activeHostScope

        // 先让 runtime 从真实 thread/list 建立 session→provider 路由；旧会话不在首屏时再使用本地轻量快照。
        do {
            let result = try await sessionListFirstPage(
                workspace: workspace,
                limit: Self.initialSessionPageLimit,
                reuseRecent: true,
                source: .restore
            )
            let page = result.page
            guard isCurrentSessionListRequest(generation), isCurrentWorkspaceIdentity(workspace, hostScope: hostScope),
                  let lineage = result.requestLineage,
                  isCurrentSessionListRequestLineage(lineage, workspace: workspace, runtimeProvider: result.runtimeProvider, page: page)
            else { return nil }
            mergeFastIndexedSessionPagePreservingAuthoritativeFields(
                sessions(page, in: workspace),
                workspace: workspace,
                runtimeProvider: result.runtimeProvider
            )
            updateWorkspaceSessionFirstPageState(
                workspace: workspace,
                page: page,
                consistency: .fastIndexed,
                runtimeProvider: result.runtimeProvider
            )
            recordWorkspaceSessionFirstPageCompletion(
                workspace: workspace,
                page: page,
                consistency: .fastIndexed,
                runtimeProvider: result.runtimeProvider
            )
        } catch {
            // 恢复快照仍须经过工作区授权校验；单次列表失败不应让用户丢掉上次阅读位置。
        }

        // 失败时允许用本地快照兜底，但前提仍是原 HostScope 和工作区身份有效。
        // forget / ID 迁移 / 切换 Mac 期间的旧快照不能把已经移除的会话复活。
        guard isCurrentSessionListRequest(generation), isCurrentWorkspaceIdentity(workspace, hostScope: hostScope) else { return nil }
        if snapshot.requiresCurrentIndexEntry == true {
            return currentSessionMatchingPreview(snapshot.session)
        }

        let restored = sessionsByID[snapshot.session.id] ?? session(snapshot.session, in: workspace)
        guard restored.projectID == workspace.id else { return nil }
        mergeSessionPage([restored], isLivePage: false)
        return restored
    }

    /// 保留给现有调用和测试的兼容入口；App 冷启动使用 Root 的两阶段恢复，不走此便捷方法。
    @discardableResult
    func bootstrap(restoring snapshot: SessionRestoreSnapshot?) async -> Bool {
        await bootstrap()
        guard let snapshot,
              let restored = await resolveSessionForRestore(snapshot) else {
            return snapshot == nil
        }
        return await selectSession(restored, reason: .restoration)
    }

#if DEBUG
    func applyDebugWorkbenchUISeedIfNeeded() {
        guard !didApplyDebugWorkbenchUISeed else {
            return
        }
        didApplyDebugWorkbenchUISeed = true

        let now = Date()
        let debugRateLimit = RateLimitSummary(
            limitName: "Codex",
            planType: "pro",
            primaryUsedPercent: 42,
            secondaryUsedPercent: 27,
            primaryResetsAt: Int64(now.addingTimeInterval(60 * 82).timeIntervalSince1970),
            secondaryResetsAt: Int64(now.addingTimeInterval(60 * 60 * 24 * 3).timeIntervalSince1970),
            primaryWindowDurationMins: 300,
            secondaryWindowDurationMins: 10_080,
            hasCredits: false,
            creditsUnlimited: false,
            creditBalance: nil
        )
        // 固定的年度活动仅用于 Debug 视觉回归，帮助同时检查 iPhone 纵向和 iPad
        // 左右布局；生产环境始终使用 account/usage/read 的账号数据。
        var debugCalendar = Calendar(identifier: .gregorian)
        debugCalendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let dayFormatter = DateFormatter()
        dayFormatter.calendar = debugCalendar
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
        dayFormatter.timeZone = debugCalendar.timeZone
        dayFormatter.dateFormat = "yyyy-MM-dd"
        let debugDailyUsage = (0..<365).compactMap { daysAgo -> AccountTokenUsageDailyBucket? in
            guard daysAgo % 4 != 0,
                  daysAgo % 11 != 0,
                  let date = debugCalendar.date(
                      byAdding: .day,
                      value: -daysAgo,
                      to: now
                  )
            else {
                return nil
            }
            let wave = Int64((daysAgo * 37) % 11 + 1)
            return AccountTokenUsageDailyBucket(
                startDate: dayFormatter.string(from: date),
                tokens: wave * wave * 1_800_000
            )
        }
        accountTokenUsage = AccountTokenUsageSnapshot(
            summary: AccountTokenUsageSummary(lifetimeTokens: 50_160_000_000),
            dailyUsageBuckets: debugDailyUsage
        )
        accountTokenActivity = .resolved(buckets: debugDailyUsage, asOf: now)
        let mimiDemo = AgentWorkspace(
            id: "debug-mimi-demo",
            name: "mimi-remote",
            path: "/Users/demo/code/mimi-remote",
            rootProjectID: "debug-mimi-demo",
            rootProjectName: "mimi-remote",
            rootProjectPath: "/Users/demo/code/mimi-remote",
            lastOpenedAt: now.addingTimeInterval(-60 * 8)
        )
        let sampleApp = AgentWorkspace(
            id: "debug-sample-app",
            name: "sample-app",
            path: "/Users/demo/code/sample-app",
            rootProjectID: "debug-sample-app",
            rootProjectName: "sample-app",
            rootProjectPath: "/Users/demo/code/sample-app",
            lastOpenedAt: now.addingTimeInterval(-60 * 35)
        )
        let selectedSessionID = "debug-session-layout"
        let runningSessionID = "debug-session-running"
        let historySessionID = "debug-session-workspace"
        let claudeSessionID = "debug-session-claude"
        // MCP 审批样例只在显式 Debug 参数下出现，用于真机检查 Codex 声明的
        // 一次、会话和永久信任入口；不连接真实 MCP，也不会写入用户授权配置。
        let mcpMessage = #"Allow the linear MCP server to run tool "save_issue"?"# + "\n\nfixture-arguments"
        let mcpApproval = appStore.shouldSeedDebugMCPApprovalUI
            ? ApprovalSummary(
                id: "debug-mcp-tool-approval",
                title: CodexMCPToolApprovalProtocol.displayTarget(server: "linear", tool: nil, message: mcpMessage),
                body: mcpMessage,
                kind: CodexMCPToolApprovalProtocol.kind,
                risk: "high",
                count: 1,
                availableDecisions: ["accept", "acceptForSession", "acceptAlways", "decline"]
            )
            : nil
        // 配合 --debug-seed-ui 在离线工作台复现 AGY 电脑持有，不依赖真实会话。
        let agyDesktop = ProcessInfo.processInfo.arguments.contains("--debug-seed-agy-desktop")
        let agyCLI = ProcessInfo.processInfo.arguments.contains("--debug-seed-agy-cli")
        let sessions = [
            AgentSession(
                id: selectedSessionID,
                projectID: mimiDemo.id,
                project: mimiDemo.name,
                dir: mimiDemo.path,
                title: L10n.text("ui.organize_open_source_release_notes"),
                status: mcpApproval == nil
                    ? SessionStatus.completed.rawValue
                    : SessionStatus.waitingForApproval.rawValue,
                source: agyDesktop || agyCLI ? "agy" : "debug",
                runtimeProvider: agyDesktop || agyCLI ? "agy" : "codex",
                resumeID: selectedSessionID,
                createdAt: now.addingTimeInterval(-60 * 40),
                updatedAt: now.addingTimeInterval(-60 * 3),
                preview: L10n.text("ui.review_installation_steps_architecture_diagrams_privacy_boundaries_and"),
                rateLimit: debugRateLimit,
                pendingApproval: mcpApproval
            ),
            AgentSession(
                id: runningSessionID,
                projectID: mimiDemo.id,
                project: mimiDemo.name,
                dir: mimiDemo.path,
                title: L10n.text("ui.check_connection_recovery_test"),
                status: SessionStatus.running.rawValue,
                source: "debug",
                runtimeProvider: "codex",
                resumeID: runningSessionID,
                createdAt: now.addingTimeInterval(-60 * 110),
                updatedAt: now.addingTimeInterval(-60 * 1),
                preview: L10n.text("ui.verifying_disconnection_recovery_approval_and_queued_message_status"),
                activeTurnID: "debug-turn-running"
            ),
            AgentSession(
                id: historySessionID,
                projectID: sampleApp.id,
                project: sampleApp.name,
                dir: sampleApp.path,
                title: L10n.text("ui.improve_sample_project_documentation"),
                status: SessionStatus.closed.rawValue,
                source: "debug",
                runtimeProvider: "codex",
                resumeID: "debug-session-workspace",
                createdAt: now.addingTimeInterval(-60 * 180),
                updatedAt: now.addingTimeInterval(-60 * 28),
                preview: L10n.text("ui.supplemented_with_executable_commands_configuration_examples_and_troubleshooting")
            ),
            AgentSession(
                id: claudeSessionID,
                projectID: mimiDemo.id,
                project: mimiDemo.name,
                dir: mimiDemo.path,
                title: L10n.text("ui.organize_open_source_release_notes"),
                status: SessionStatus.completed.rawValue,
                source: "debug",
                runtimeProvider: "claude",
                resumeID: claudeSessionID,
                createdAt: now.addingTimeInterval(-60 * 55),
                updatedAt: now.addingTimeInterval(-60 * 4),
                preview: L10n.text("ui.review_installation_steps_architecture_diagrams_privacy_boundaries_and")
            )
        ]

        // TODO(工作区行样式评审): 只用于 A/B/C 三版对比截图，需要十行左右才能看出密度差别。
        // 定稿后连同 --debug-seed-dense-workspace-ui 一起删除。
        var seededSessions: [AgentSession] = (appStore.shouldSeedDebugDenseWorkspaceUI
            ? sessions + debugDenseWorkspaceSessions(workspace: mimiDemo, now: now)
            : sessions) + debugSpawnedSessions(parentID: claudeSessionID, workspace: mimiDemo, now: now)
        if agyCLI, let index = seededSessions.firstIndex(where: { $0.id == selectedSessionID }) {
            seedDebugAgyCLI(&seededSessions[index])
        }
        if agyDesktop, let index = seededSessions.firstIndex(where: { $0.id == selectedSessionID }) {
            seededSessions[index].status = SessionStatus.running.rawValue
            seededSessions[index].canAcceptDirectInput = false
            seededSessions[index].claudeOwner = ClaudeSessionOwner(
                entrypoint: "desktop", kind: "desktop", status: "busy", pid: nil
            )
        }
        if appStore.shouldSeedDebugQuietSidebarUI {
            // 值班表全空的验收截图（#547）：没有运行、等待中的会话，「最近」照常有内容。
            seededSessions = seededSessions.map { session in
                var session = session
                session.status = SessionStatus.completed.rawValue
                session.activeTurnID = nil
                session.pendingApproval = nil
                return session
            }
        }

        isLoading = false
        clearCachedSessionIndexPreviewState()
        setErrorMessage(nil)
        setStatusMessage(L10n.text("ui.debug_ui_sample_loaded"))
        setProjectsIfChanged([mimiDemo.project, sampleApp.project])
        setRecentWorkspacesIfChanged([mimiDemo, sampleApp])
        // 固定能力数据让真机 UI 回归可以离线验证两个 Skill 入口的多选/取消；
        // 仅存在于 Debug 内存种子，不读取用户目录，也不会写回服务端。
        capabilityListOrigin = CapabilityListOrigin(hostScope: appStore.activeHostScope, cwd: mimiDemo.path)
        capabilityList = CapabilityListResponse(
            path: mimiDemo.path,
            skills: [
                SkillCapability(
                    name: "imagegen",
                    description: "Generate and edit visual assets.",
                    scope: "system",
                    path: "/Users/demo/.codex/skills/.system/imagegen/SKILL.md",
                    enabled: true,
                    displayName: "Image Generation",
                    shortDescription: L10n.text("ui.debug_image_generation_skill_description"),
                    brandColor: "#7D65D8"
                ),
                SkillCapability(
                    name: "swiftui-ui-patterns",
                    description: "Build native SwiftUI interfaces.",
                    scope: "repo",
                    path: "/Users/demo/.codex/plugins/swiftui-ui-patterns/SKILL.md",
                    enabled: true,
                    displayName: "SwiftUI Patterns",
                    shortDescription: L10n.text("ui.debug_swiftui_patterns_skill_description"),
                    brandColor: "#D47B45"
                ),
                SkillCapability(
                    name: "ios-debugger-agent",
                    description: "Run and inspect an iOS app.",
                    scope: "plugin",
                    path: "/Users/demo/.codex/plugins/ios-debugger-agent/SKILL.md",
                    enabled: true,
                    displayName: "iOS Debugger",
                    shortDescription: L10n.text("ui.debug_ios_debugger_skill_description"),
                    brandColor: "#4089D6"
                )
            ],
            mcpServers: [],
            plugins: []
        )
        sessionWorkspaceIDs = nil
        setExpandedProjectIDs([mimiDemo.id])
        if appStore.shouldSeedDebugQuietSidebarUI {
            // 已读水位跨启动保留：上次启动看到运行中的种子会话，这次会被记成「刚完成」。
            for session in seededSessions {
                historyReadStateBySessionID[session.id]?.observedRunning = false
                historyReadStateBySessionID[session.id]?.completionObservedAt = nil
            }
            sessionHistoryReadStateStore.save(
                historyReadStateBySessionID,
                profileID: appStore.notificationRoutingProfileID
            )
        }
        replaceSessionsIfChanged(with: seededSessions, projectID: nil)
        if appStore.shouldSeedDebugHistoryUnreadUI,
           var unreadCandidate = seededSessions.first(where: { $0.id == historySessionID }) {
            // 先让未选中的历史会话经历一次“运行中 → 新完成”，以复用生产判定链路。
            // 该参数只服务 iPhone/iPad 运行态验收，不污染普通 Debug 种子与快照。
            unreadCandidate.status = SessionStatus.running.rawValue
            unreadCandidate.activeTurnID = "debug-turn-history-unread"
            unreadCandidate.updatedAt = now.addingTimeInterval(-60)
            unreadCandidate.recencyAt = now.addingTimeInterval(-60)
            upsert(unreadCandidate)

            unreadCandidate.status = SessionStatus.completed.rawValue
            unreadCandidate.activeTurnID = nil
            unreadCandidate.updatedAt = now.addingTimeInterval(-30)
            unreadCandidate.recencyAt = now.addingTimeInterval(-30)
            upsert(unreadCandidate)
        }
        // 按「用户打开」提交会让壳层推入会话详情，覆盖已生效的 `--debug-open-*` 落点；
        // 显式落点时改按恢复提交：种子会话仍是选中项，但不改变当前页面（#678）。
        _ = commitSelection(
            projectID: mimiDemo.id,
            sessionID: appStore.shouldSeedDebugQueuedTurnsUI ? runningSessionID : selectedSessionID,
            reason: DebugLaunchConfiguration.requestsExplicitRootRoute() ? .restoration : .userOpen
        )
        markHistorySessionRead(selectedSessionID)
        if appStore.shouldSeedDebugQueuedTurnsUI {
            // 队列样例需要处于可控的运行中会话，才能同时验收“排队（默认）/引导”切换；
            // 普通 Debug 工作台仍保留原来的观察态样例，不改变其接管流程覆盖。
            setSessionControlState(.takenOver, sessionID: runningSessionID)
        } else if appStore.shouldSeedDebugMCPApprovalUI || agyCLI {
            // 审批按钮只属于已接管会话；真机 UI 样例必须进入可操作态，才能覆盖完整决策入口。
            setSessionControlState(.takenOver, sessionID: selectedSessionID)
        }
        webSocketStatus = .disconnected
        disconnectWebSocket()
        seedDebugConversationMessages(sessionID: selectedSessionID, now: now)
        seedDebugConversationMessages(sessionID: runningSessionID, now: now.addingTimeInterval(-60 * 10))
        if ProcessInfo.processInfo.arguments.contains("--debug-seed-member-progress") {
            let members = [
                SessionContextSubagent(id: "debug-member-6", parentThreadID: selectedSessionID,
                                       nickname: "Conversation", status: "running"),
                SessionContextSubagent(id: "debug-member-19", parentThreadID: selectedSessionID,
                                       nickname: "Delivery", status: "running")
            ]
            var context = SessionContextSnapshot(sessionID: selectedSessionID, subagents: members)
            context.progressChanges = [.init(turnID: "\(selectedSessionID)-turn-2", members: members)]
            contextStore.upsert(context, fallbackSessionID: nil)
        }
        if appStore.shouldSeedDebugQueuedTurnsUI {
            // 队列演示必须同时呈现一个真实的 streaming 气泡。只把 session 标成 running
            // 会让已完成的上一轮看起来仍在生成，进而误导发送/排队状态的真机验收。
            let metadata = AgentEventMetadata(
                seq: nil,
                sessionID: runningSessionID,
                turnID: "debug-turn-running",
                itemID: "debug-item-running",
                messageID: "debug-assistant-running",
                clientMessageID: nil,
                revision: nil,
                createdAt: now.addingTimeInterval(-20)
            )
            conversationStore.updateTurnLifecycle(.inProgress, metadata: metadata, fallbackSessionID: runningSessionID)
            conversationStore.applyAssistantDelta(
                AgentDelta(
                    text: L10n.text("ui.verifying_disconnection_recovery_approval_and_queued_message_status"),
                    role: .assistant,
                    kind: .message
                ),
                metadata: metadata,
                fallbackSessionID: runningSessionID
            )
        }
        // 调试样例保留两种关键队列态，便于在模拟器直接验收托盘、编辑和歧义重试 UI；
        // 只写内存，不污染真实连接档案的持久化队列。
        queuedRunningTurnsBySessionID[runningSessionID] = [
            QueuedTurnEntry(
                sessionID: runningSessionID,
                projectID: mimiDemo.id,
                payload: CodexAppServerTurnPayload(prompt: L10n.text("ui.after_the_current_reply_is_complete_continue_checking")),
                clientMessageID: "debug-queued-waiting",
                intent: .standard,
                expectedTurnID: "debug-turn-running"
            ),
            QueuedTurnEntry(
                sessionID: runningSessionID,
                projectID: mimiDemo.id,
                payload: CodexAppServerTurnPayload(prompt: L10n.text("ui.after_confirming_that_the_security_scan_is_complete")),
                clientMessageID: "debug-queued-confirmation",
                intent: .standard,
                dispatchState: .needsConfirmation,
                lastError: L10n.text("ui.last_send_interrupted_before_confirmation")
            )
        ]
        rebuildProjectSessionListSnapshots()
    }

    /// TODO(工作区行样式评审): 定稿后删除。
    /// 标题长度、分支长度和状态分布刻意贴近真机首屏，否则密度和截断问题看不出来。
    /// `--debug-seed-hierarchy-ui`：给 Claude 样例会话挂两个桌面版派生会话，只用于父子列表的
    /// 视觉与点击验收；普通 Debug 种子和快照不受影响。
    func debugSpawnedSessions(parentID: SessionID, workspace: AgentWorkspace, now: Date) -> [AgentSession] {
        guard ProcessInfo.processInfo.arguments.contains("--debug-seed-hierarchy-ui") else { return [] }
        let children: [(String, String, SessionStatus, TimeInterval)] = [
            ("debug-session-claude-child-review", L10n.text("ui.review_goals"), .running, 2),
            ("debug-session-claude-child-test", L10n.text("ui.check_connection_recovery_test"), .completed, 9)
        ]
        return children.map { id, title, status, minutesAgo in
            AgentSession(
                id: id,
                projectID: workspace.id,
                project: workspace.name,
                dir: workspace.path,
                title: title,
                status: status.rawValue,
                source: "debug",
                runtimeProvider: "claude",
                resumeID: id,
                createdAt: now.addingTimeInterval(-60 * (minutesAgo + 20)),
                updatedAt: now.addingTimeInterval(-60 * minutesAgo),
                activeTurnID: status == .running ? "\(id)-turn" : nil,
                spawnedFromThreadID: parentID
            )
        }
    }

    func debugDenseWorkspaceSessions(workspace: AgentWorkspace, now: Date) -> [AgentSession] {
        let fixtures: [(String, String, String, Int, String)] = [
            (L10n.text("ui.waiting_to_confirm_deployment_permission"), "main", SessionStatus.waitingForApproval.rawValue, 2, L10n.text("ui.agent_is_waiting_for_you_to_approve_writing_launchd_configuration")),
            (L10n.text("ui.these_two_should_be_the_same_issue_confirm_whether_they_share_the_same_root_cause"), "main", SessionStatus.completed.rawValue, 46, L10n.text("ui.both_paths_reach_the_same_relay_reconnection_damage_control_logic")),
            (L10n.text("ui.investigate_mim82_claude_not_responding"), "codex/mim-81-mim-82-main-integration", SessionStatus.failed.rawValue, 47, L10n.text("ui.bridge_started_but_did_not_complete_the_handshake")),
            (L10n.text("ui.review_pending_issue_status"), "codex/mim-109-performance-optimization", SessionStatus.completed.rawValue, 74, L10n.text("ui.six_items_are_in_progress_and_two_are_awaiting_verification")),
            (L10n.text("ui.review_seedex_website_design"), "main", SessionStatus.completed.rawValue, 79, L10n.text("ui.the_first_screen_spacing_and_type_hierarchy_are_worth_borrowing_but_not_the_colors")),
            (L10n.text("ui.confirm_whether_mim_99_has_been_merged"), "main", SessionStatus.completed.rawValue, 283, L10n.text("ui.it_has_been_merged_into_main_and_tagged")),
            (L10n.text("ui.luna_multi_round_verification_and_full_project_regression"), "codex/mim-99-center-token-usage-card", SessionStatus.running.rawValue, 284, L10n.text("ui.running_the_third_round_after_the_first_two_passed")),
            (L10n.text("ui.add_a_skeleton_screen_to_settings_token_loading"), "codex/mim-99-center-token-usage-card", SessionStatus.completed.rawValue, 295, L10n.text("ui.the_initial_800ms_blank_period_is_no_longer_visible")),
            (L10n.text("ui.review_mim_104_session_page_redesign_progress"), "codex/mim-99-center-token-usage-card", SessionStatus.completed.rawValue, 335, L10n.text("ui.hairline_dividers_and_date_buckets_are_in_place"))
        ]

        return fixtures.enumerated().map { index, fixture in
            let (title, branch, status, minutesAgo, preview) = fixture
            let updatedAt = now.addingTimeInterval(TimeInterval(-60 * minutesAgo))
            return AgentSession(
                id: "debug-dense-\(index)",
                projectID: workspace.id,
                project: workspace.name,
                dir: workspace.path,
                title: title,
                status: status,
                source: "debug",
                runtimeProvider: "codex",
                resumeID: "debug-dense-\(index)",
                createdAt: updatedAt.addingTimeInterval(-60 * 30),
                updatedAt: updatedAt,
                preview: preview,
                activeTurnID: status == SessionStatus.running.rawValue ? "debug-dense-turn-\(index)" : nil,
                context: SessionContextSnapshot(git: SessionContextGitInfo(branch: branch))
            )
        }
    }

    func seedDebugConversationMessages(sessionID: SessionID, now: Date) {
        let history = [
            CodexHistoryMessage(
                id: "\(sessionID)-user-1",
                role: "user",
                content: L10n.text("ui.help_me_check_this_readme_change_and_confirm"),
                createdAt: now.addingTimeInterval(-60 * 18),
                turnID: "\(sessionID)-turn-1",
                itemID: "\(sessionID)-item-user-1",
                timelineOrdinal: 1
            ),
            CodexHistoryMessage(
                id: "\(sessionID)-assistant-1",
                role: "assistant",
                content: L10n.text("ui.i_ll_go_over_homebrew_source_build_and"),
                createdAt: now.addingTimeInterval(-60 * 16),
                turnID: "\(sessionID)-turn-1",
                itemID: "\(sessionID)-item-assistant-1",
                timelineOrdinal: 2
            ),
            CodexHistoryMessage(
                id: "\(sessionID)-summary-1",
                role: "system",
                kind: .reasoningSummary,
                content: L10n.text("ui.document_verification_has_been_completed_the_installation_command"),
                createdAt: now.addingTimeInterval(-60 * 14),
                turnID: "\(sessionID)-turn-1",
                itemID: "\(sessionID)-item-summary-1",
                timelineOrdinal: 3
            ),
            CodexHistoryMessage(
                id: "\(sessionID)-user-2",
                role: "user",
                content: L10n.text("ui.check_again_whether_there_are_real_tokens_private"),
                createdAt: now.addingTimeInterval(-60 * 6),
                turnID: "\(sessionID)-turn-2",
                itemID: "\(sessionID)-item-user-2",
                timelineOrdinal: 4
            ),
            CodexHistoryMessage(
                id: "\(sessionID)-assistant-2",
                role: "assistant",
                content: ProcessInfo.processInfo.environment["MIMI_DEBUG_MESSAGE_BODY"]
                    ?? L10n.text("ui.the_screenshot_only_uses_users_demo_and_local"),
                createdAt: now.addingTimeInterval(-60 * 4),
                turnID: "\(sessionID)-turn-2",
                itemID: "\(sessionID)-item-assistant-2",
                timelineOrdinal: 5
            )
        ]
        conversationStore.replaceHistorySnapshot(history, sessionID: sessionID)
    }

    var isDebugWorkbenchUISeedActive: Bool {
        appStore.shouldSeedDebugWorkbenchUI && didApplyDebugWorkbenchUISeed
    }
#endif

    // refreshAll 成功拿到数据、或后端确实为空时都会清空 errorMessage；只要还有 errorMessage，
    // 就说明 projects / sessions / gateway 至少有一环没就绪，需要继续重试让首屏自愈。
    //
    // 冷启动失败基本是后端还没就绪（agentd / Tailscale 未通，或 app-server 上游还没接受连接），这类失败
    // 都很快返回，所以用较短的固定退避高频轮询：后端一就绪就能在 ~1s 内被探测到并自愈，而不是用
    // 慢退避白等。按总时长封顶而非固定次数，后端晚十几二十秒才起来也能等到，不会提前放弃又卡回
    // “要杀进程”的老问题。
    @discardableResult
    func refreshUntilLoaded(
        maxWait: TimeInterval,
        autoAttach: Bool,
        preparesForegroundRuntime: Bool = false,
        recoverySelection: SessionSelectionLease? = nil
    ) async -> ConnectionFirstLoadOutcome {
        // 整个退避重试期都属于首屏的预热窗口：中途的 errorMessage 只是本轮尝试的结果，
        // 直到这里返回才可能成为对用户的结论。冷启动可能有多个循环并发跑，各自持有一份，
        // 先结束的那个不会替仍在重试的那个下结论。
        let warmUpToken = beginConnectionWarmUp()
        defer { endConnectionWarmUp(warmUpToken) }
        let scope = ConnectionProbeScope(appStore)
        let deadline = Date().addingTimeInterval(max(0, maxWait))
        var attempt = 0
        while !Task.isCancelled, scope == ConnectionProbeScope(appStore) {
            let outcome = await refreshAll(
                autoAttach: autoAttach, preparesForegroundRuntime: preparesForegroundRuntime,
                recoverySelection: recoverySelection
            )
            guard !Task.isCancelled, scope == ConnectionProbeScope(appStore) else { return .cancelled }
            guard outcome == .failed else { return outcome }
            if connectionTermination != nil || appStore.requiresRePairing || Date() >= deadline {
                return .failed
            }
            // Gateway 已明确给出 retryAfter 时必须尊重该窗口；继续按 0.3/0.9 秒探测只会把一次限流
            // 放大成重试风暴。
            if let workspace = selectedProjectID.flatMap({ workspacesByID[$0] }),
               let cooldownDelay = sessionListCooldownDelayNanoseconds(for: workspace) {
                attempt += 1
                await sessionListSleep(cooldownDelay)
                continue
            }
            // Tailscale 会在同一个地址下自行选择直连、Peer Relay 或 DERP；App 只需重试业务请求。
            let backoffNanoseconds: UInt64 = attempt == 0 ? 300_000_000 : 900_000_000
            attempt += 1
            await sessionListSleep(backoffNanoseconds)
        }
        return .cancelled
    }

    /// 连接凭据已经安全提交后，统一等待首屏数据真正可用。
    ///
    /// 这里复用冷启动的重试逻辑，避免扫码、URL Scheme 和手动连接分别维护退避策略。
    /// 超时只改变展示状态，不回滚已写入 Keychain 的 Token 或当前连接档案；短期配对票据
    /// 已经兑换成功时，用户也可以直接重试加载，无需重新扫码。
    @discardableResult
    func refreshAfterConnectionCommit(maxWait: TimeInterval) async -> Bool {
        await refreshAfterConnectionCommitOutcome(maxWait: maxWait) == .loaded
    }

    func refreshAfterConnectionCommitOutcome(maxWait: TimeInterval) async -> ConnectionFirstLoadOutcome {
        let scope = ConnectionProbeScope(appStore)
        let outcome = await refreshUntilLoaded(maxWait: maxWait, autoAttach: true)
        guard !Task.isCancelled, scope == ConnectionProbeScope(appStore) else { return .cancelled }
        if outcome == .failed, connectionTermination == nil, !appStore.requiresRePairing {
            let message = L10n.text("ui.the_connection_credentials_have_been_saved_safely_but")
            appStore.connectionStatus = .failed(message)
            appStore.lastError = message
            setErrorMessage(message)
        }
        return outcome
    }

    func takeOverSession(_ session: AgentSession) {
        let current = sessionsByID[session.id] ?? session
        guard !isProtocolReadOnlySession(current) else {
            setStatusMessage(L10n.text("ui.read_only"))
            return
        }
        if session.id == selectedSessionID, supportsCodexThreadManagement(current) {
            guard canRequestCodexTakeover(current), session.activeTurnID == nil || session.activeTurnID == current.activeTurnID,
                  !isAppInBackground, !isNetworkUnavailable else { return }
            let selection = currentSelectionLease()
            if pendingCodexTakeover?.selection == selection { return }
            // The existing history snapshot covers content. Attach only to the
            // current turn, without replaying messages or submitting a new turn.
            connectWebSocket(current, replayBufferedEvents: false)
            guard connectedSessionID == current.id, connectedHostScope == selection.hostScope,
                  webSocketStatus == .connecting || webSocketStatus == .connected else { return }
            pendingCodexTakeover = (selection, current.activeTurnID)
            if webSocketStatus == .connected {
                let lease = HostSessionLease(hostScope: selection.hostScope, sessionID: current.id)
                Task { [weak self] in await self?.flushRuntimeEvents(lease: lease) }
            }
            return
        }
        setSessionControlState(.takenOver, sessionID: session.id)
        if session.id == selectedSessionID, session.isRunning {
            // 接管前消息区已经由 selectSession/刷新用 thread/read 快照兜底；backlog 走状态级
            // 回放（completed 内容仍会补播），完整回放会把旧 delta 再直播一遍。
            connectWebSocket(session, replayBufferedEvents: false)
        }
        if session.id == selectedSessionID {
            setStatusMessage(L10n.text("ui.taken_over_to_ipad"))
        }
    }

    func canRequestCodexTakeover(_ session: AgentSession) -> Bool {
        session.isRunning && supportsCodexThreadManagement(session) && !isConnectionSwitchInProgress
            && !awaitingDesktopRecovery(session.id) && !hasActiveWriterConflict(sessionID: session.id)
    }

    // Waiting for the server is still observation. A history or list refresh
    // must not tear down that connection merely because control is unconfirmed.
    func isConnectingForCodexTakeover(_ session: AgentSession) -> Bool {
        guard let request = pendingCodexTakeover, request.selection.sessionID == session.id,
              connectedSessionID == session.id, connectedHostScope == request.selection.hostScope,
              isSelectionLeaseCurrent(request.selection), canRequestCodexTakeover(session) else { return false }
        return request.turnID == nil || session.activeTurnID == request.turnID
    }

    // The socket reports connected just before its opening events. A read-only
    // snapshot, a finished turn or a changed selection must win over the tap.
    func confirmPendingCodexTakeover(afterDraining lease: HostSessionLease) {
        guard let request = pendingCodexTakeover, request.selection.hostScope == lease.hostScope,
              request.selection.sessionID == lease.sessionID, webSocketStatus == .connected else { return }
        defer { pendingCodexTakeover = nil }
        guard isSessionHostCurrent(lease.hostScope),
              !isAppInBackground, !isNetworkUnavailable,
              connectionTermination == nil, !appStore.requiresRePairing,
              let current = selectedSession, isConnectingForCodexTakeover(current),
              current.writerHeldElsewhere != true else { return }
        setSessionControlState(.takenOver, sessionID: current.id)
        setStatusMessage(L10n.text("ui.taken_over_to_ipad"))
    }

    func takeOverSelectedSession() {
        guard let session = selectedSession else {
            return
        }
        takeOverSession(session)
    }

    var canPrepareTailcatForegroundRuntime: Bool {
        selectedProjectID != nil && !isNetworkUnavailable && connectionTermination == nil
            && !appStore.requiresRePairing && appStore.hasVerifiedActiveTailcatRoute
            && inFlightConnectionChangeGeneration == nil
    }

    private func prepareForegroundRuntime(ifNeeded: Bool, scope: ConnectionProbeScope) async throws -> String? {
        guard ifNeeded, !isAppInBackground, scope.canVerify(appStore),
              let client = try? clientFactory() else { return nil }
        do {
            return try await client.prepareForegroundRuntime()
        } catch {
            guard !Task.isCancelled, !isAppInBackground, scope.canVerify(appStore) else { return nil }
            // 一次配置查询超时就交给前台退避，避免紧接着等待第二次长超时。
            if (error as? URLError)?.code == .timedOut || isCredentialInvalidatingError(error) { throw error }
            return nil
        }
    }

    @discardableResult
    func refreshAll(
        autoAttach: Bool = false,
        preparesForegroundRuntime: Bool = false,
        recoverySelection: SessionSelectionLease? = nil,
        preserveSessionErrors: Bool = false
    ) async -> ConnectionFirstLoadOutcome {
        guard !Task.isCancelled else { return .cancelled }
#if DEBUG
        guard !isDebugWorkbenchUISeedActive else {
            setStatusMessage(L10n.text("ui.debug_ui_sample_will_not_connect_to_the"))
            return settledConnectionFirstLoadOutcome
        }
#endif
        let loadingID = UUID()
        connectionFirstLoadLoadingID = loadingID
        isLoading = true
        defer {
            if connectionFirstLoadLoadingID == loadingID {
                connectionFirstLoadLoadingID = nil
                isLoading = false
            }
        }
        let probeScope = ConnectionProbeScope(appStore)
        let hostScope = probeScope.host
        func isCurrent() -> Bool {
            !Task.isCancelled && probeScope == ConnectionProbeScope(appStore)
        }
        // 主机恢复已清理自己的旧错误。目录请求返回时不能清掉会话拒绝或重建被拒绝的订阅。
        let foregroundErrorRevision = errorMessageRevision
        func canUpdateForeground(_ lease: SessionSelectionLease) -> Bool {
            isSelectionLeaseCurrent(lease)
                && (errorMessage == nil
                    || (!preserveSessionErrors && errorMessageRevision == foregroundErrorRevision))
        }
        var didObserveHost = false
        var shouldRefreshSessionLibrary = false
        func finish(_ outcome: ConnectionFirstLoadOutcome) -> ConnectionFirstLoadOutcome {
            guard isCurrent() else { return .cancelled }
            shouldRefreshSessionLibrary = didObserveHost && outcome != .cancelled
            return outcome
        }
        // 上面的结果先确认是否需要补会话库；等下方的首屏准备任务完成清理后才启动后台刷新。
        defer {
            if shouldRefreshSessionLibrary, isCurrent() {
                Task { @MainActor [weak self] in
                    guard let self, probeScope == ConnectionProbeScope(appStore) else { return }
                    await refreshSessionLibraryIndexIfStale()
                }
            }
        }
        // 回前台的列表重试可以更新目录，但不能借用通知新提交的选择去准备历史或断开订阅。
        let requestedSelectionLease = recoverySelection ?? currentSelectionLease()
        let requestedProjectID = requestedSelectionLease.projectID
        let preparesRuntime = preparesForegroundRuntime && canPrepareTailcatForegroundRuntime
        // 已验证线路可并行读取首选 Runtime 配置，列表仍使用正常业务连接。
        async let preparedRuntime = prepareForegroundRuntime(ifNeeded: preparesRuntime, scope: probeScope)
        var foregroundLease = requestedSelectionLease
        var requestToken: Int?
        var requestProjectID: String?
        var activeWorkspace: AgentWorkspace?
        var activeRuntime: String?
        let consistency: SessionListConsistency = autoAttach ? .fastIndexed : .authoritative
        let hostRequestStartedAt = sessionListNow()
        do {
            let fetchedProjects = try await workspaceHostClientFactory().projects()
            guard isCurrent() else { return .cancelled }
            scheduleInitialSessionLibraryGateTimeout(profileID: hostScope.profileID)
            didObserveHost = true
            recordCarStatusHostObservation(at: sessionListNow())
            setProjectsIfChanged(fetchedProjects)
            reloadRecentWorkspaces()
            let catalogScope = appStore.activeHostScope
            if loadedWorkspaceCatalogScope != catalogScope { loadedWorkspaceCatalogScope = catalogScope }
            if let requestedProjectID,
               sidebarProjectsByID[requestedProjectID] == nil,
               let project = projectsByID[requestedProjectID] {
                _ = ensureWorkspace(for: project)
            }
            let validProjectIDs = Self.projectIDs(sidebarProjects)
            setExpandedProjectIDs(expandedProjectIDs.intersection(validProjectIDs))
            setShowingAllSessionProjectIDs(showingAllSessionProjectIDs.intersection(validProjectIDs))
            sessionPageCursorByProjectID = sessionPageCursorByProjectID.filter { validProjectIDs.contains($0.key) }
            sessionHasMoreByProjectID = sessionHasMoreByProjectID.filter { validProjectIDs.contains($0.key) }
            sessionProjectsWithAdditionalPages.formIntersection(validProjectIDs)
            sessionPageRequestTokenByProjectID = sessionPageRequestTokenByProjectID.filter { validProjectIDs.contains($0.key) }
            sessionPageLoadingTokenByProjectID = sessionPageLoadingTokenByProjectID.filter { validProjectIDs.contains($0.key) }
            sessionFirstPageLoadingConsistencyByProjectID = sessionFirstPageLoadingConsistencyByProjectID.filter {
                validProjectIDs.contains($0.key)
            }
            sessionFirstPageWaiterCountByProjectID = sessionFirstPageWaiterCountByProjectID.filter {
                validProjectIDs.contains($0.key)
            }
            let validWorkspaceCompletions = workspaceSessionFirstPageCompletionByKey.filter {
                validProjectIDs.contains($0.key.workspaceID)
            }
            if validWorkspaceCompletions != workspaceSessionFirstPageCompletionByKey {
                workspaceSessionFirstPageCompletionByKey = validWorkspaceCompletions
            }
            observedWorkspaceSessionFirstPageAdvancedPagesByKey = observedWorkspaceSessionFirstPageAdvancedPagesByKey.filter {
                validProjectIDs.contains($0.key.workspaceID)
            }
            rebuildProjectSessionListSnapshots()
            // 待选目录的草稿仍是有效选择。刷新目录时既不能替它选第一个项目，也不能退出详情。
            let requestedSession = requestedSelectionLease.sessionID.flatMap { sessionsByID[$0] }
            let keepsUnassignedDraft = requestedProjectID == nil
                && requestedSession?.isLocalDraft == true
                && requestedSession?.projectID == Self.unassignedDraftProjectID
            let projectID = requestedProjectID.flatMap { id in
                sidebarProjectsByID[id] == nil ? nil : id
            } ?? (autoAttach && !keepsUnassignedDraft ? sidebarProjects.first?.id : nil)
            if canUpdateForeground(requestedSelectionLease),
               selectedProjectID != projectID {
                // 启动时可以补齐默认工作区，但只能在用户尚未产生新导航时提交。
                if selectedSessionID != nil {
                    foregroundLease = commitSelection(
                        projectID: projectID,
                        sessionID: nil,
                        reason: .invalidation,
                        ifCurrent: requestedSelectionLease
                    ) ?? foregroundLease
                } else {
                    setSelectedProjectID(projectID)
                    foregroundLease = currentSelectionLease()
                }
            }
            guard let projectID else {
                if sidebarProjects.isEmpty {
                    commitLiveSessionIndex(sessions.filter { !isCachedPreviewSession($0.id) }, liveIDs: [])
                }
                if canUpdateForeground(foregroundLease) {
                    if selectedSessionID != nil, !keepsUnassignedDraft {
                        _ = commitSelection(
                            projectID: nil,
                            sessionID: nil,
                            reason: .invalidation,
                            ifCurrent: foregroundLease
                        )
                    }
                    disconnectWebSocket()
                    setStatusMessage(
                        sidebarProjects.isEmpty
                            ? L10n.text("ui.no_workspace_has_been_opened_yet")
                            : L10n.plural("ui.recent_workspaces_loaded_count", count: sidebarProjects.count),
                        presentation: .silent
                    )
                    setErrorMessage(nil)
                }
                reconcileConnectionStatusAfterBusinessSuccess(hostScope: hostScope)
                await reconcilePersistedQueuedTurns()
                return finish(settledConnectionFirstLoadOutcome)
            }

            requestProjectID = projectID
            requestToken = beginSessionFirstPageRequest(
                projectID: projectID,
                consistency: consistency
            )
            defer { finishSessionFirstPageRequest(projectID: projectID, token: requestToken ?? 0) }
            guard let workspace = workspacesByID[projectID] else {
                if canUpdateForeground(foregroundLease) {
                    _ = commitSelection(
                        projectID: nil,
                        sessionID: nil,
                        reason: .invalidation,
                        ifCurrent: foregroundLease
                    )
                    setStatusMessage(L10n.text("ui.the_workspace_has_expired_please_reopen_it"))
                    setErrorMessage(nil)
                }
                return finish(settledConnectionFirstLoadOutcome)
            }
            let preparedProvider = try await preparedRuntime
            guard isCurrent(), !preparesRuntime || (probeScope.canVerify(appStore) && !isAppInBackground) else {
                return .cancelled
            }
            activeWorkspace = workspace
            // 普通首屏不预热渠道。请求前记住实际渠道，失败时才能按同一渠道恢复。
            let client = try clientFactory()
            if let preparedProvider {
                activeRuntime = Self.normalizedRuntimeProvider(preparedProvider)
            } else {
                activeRuntime = try await primarySessionRuntimeProvider(client: client)
                guard isCurrent() else { return .cancelled }
            }
            // refreshAll 也必须进入首屏列表 single-flight。否则它与前台轮询或手动刷新重叠时，
            // 会向 gateway 发出两个相同 thread/list，后发请求被保护策略拒绝为 -32080。
            // reuseRecent=false 只绕过短缓存，不绕过正在执行的共享请求，仍保持全量刷新的语义。
            let result = try await sessionListFirstPage(
                workspace: workspace,
                limit: Self.initialSessionPageLimit,
                reuseRecent: false,
                consistency: consistency,
                source: .bootstrap,
                client: client,
                hostScope: hostScope,
                runtimeProvider: activeRuntime
            )
            let page = result.page
            guard isCurrent(), isCurrentSessionPageRequest(projectID: projectID, token: requestToken ?? 0) else {
                return .cancelled
            }
            let applied = applyWorkspaceSessionFirstPage(
                workspace: workspace,
                page: page,
                runtimeProvider: result.runtimeProvider,
                consistency: consistency,
                requestedCursor: result.requestedCursor,
                requestLineage: result.requestLineage
            )
            if applied, !result.isStale {
                finishSessionListRecovery(projectID: workspace.id, runtime: result.runtimeProvider)
                // 后台会话库会复用主渠道，不会再次提交这页。只提前结束首屏等待，其余目录照常补查。
                if autoAttach, !result.isFromCache, foregroundLease.sessionID == nil,
                   canUpdateForeground(foregroundLease), probeScope.canVerify(appStore),
                   connectionTermination == nil, !isNetworkUnavailable, !isAppInBackground,
                   !settledInitialSessionLibraryProfileIDs.contains(hostScope.profileID),
                   hasVisibleBootstrapSession(result, workspaceID: workspace.id) {
                    settleInitialSessionLibrary(profileID: hostScope.profileID)
                }
            }
            if !result.isFromCache && !result.isStale {
                reconcileConnectionStatusAfterBusinessSuccess(hostScope: hostScope)
            }

            if canUpdateForeground(foregroundLease),
               let selectedSessionID = foregroundLease.sessionID,
               let session = sessionsByID[selectedSessionID],
               session.projectID == foregroundLease.projectID {
                revealProjectInSidebar(session.projectID)
                await prepareSelectedSessionAfterRefresh(
                    session,
                    autoAttach: autoAttach,
                    selectionLease: foregroundLease
                )
            }

            guard isCurrent() else { return .cancelled }
            await reconcilePersistedQueuedTurns()
            guard isCurrent() else { return .cancelled }
            ensureAllQueuedSessionMonitoring()
            if canUpdateForeground(foregroundLease), !isShowingSessionConnectionRejection {
                setStatusMessage(L10n.format(
                    "ui.counts_joined",
                    L10n.plural("ui.recent_workspaces_loaded_count", count: sidebarProjects.count),
                    L10n.plural("ui.sessions_loaded_count", count: filteredSessions.count)
                ), presentation: .silent)
                setErrorMessage(nil)
            }
        } catch {
            guard isCurrent(), !isCancellationError(error) else {
                // 取消与旧主机迟到的结果都不能更新错误、触发重试或被当作首屏成功。
                return .cancelled
            }
            if let requestProjectID, let requestToken, !isCurrentSessionPageRequest(projectID: requestProjectID, token: requestToken) {
                return .cancelled
            }
            if terminateConnectionIfCredentialsInvalid(error) {
                return finish(.failed)
            }
            if !didObserveHost {
                if Self.carStatusHostDidRespond(to: error) {
                    recordCarStatusHostObservation(at: sessionListNow())
                } else {
                    // 当前 Host 连 projects() 都未成功返回，且没有业务响应证明 transport 可达。
                    invalidateCarStatusHostObservation(ifNotNewerThan: hostRequestStartedAt)
                }
            }
            if let activeWorkspace {
                // 已经拿到 projects、只是这个工作区的会话加载失败：单独判定该工作区可用性，
                // 避免把“某个 recent 失效”冒泡成整页错误，也避免冷启动退避一直重试一个已删除目录。
                await handleWorkspaceLoadFailure(
                    workspace: activeWorkspace,
                    error: error,
                    runtime: activeRuntime,
                    consistency: consistency,
                    reportForeground: canUpdateForeground(foregroundLease),
                    canApplyAfterAvailabilityCheck: {
                        isCurrent() && canUpdateForeground(foregroundLease)
                            && self.isCurrentSessionPageRequest(projectID: activeWorkspace.id, token: requestToken ?? 0)
                    }
                )
            } else if canUpdateForeground(foregroundLease) {
                setErrorMessage(for: error, origin: .connectionProbe)
            }
        }
        return finish(settledConnectionFirstLoadOutcome)
    }

    private func hasVisibleBootstrapSession(_ result: SessionListFirstPageResult, workspaceID: String) -> Bool {
        // 搜索有独立的展示状态。普通列表只认本页命中的联机行，稀疏页合入后可能继承子会话身份。
        guard !isSessionSearchActive else { return false }
        return result.page.sessions.contains { row in
            guard SessionIndexStore.isSession(row, inRuntime: result.runtimeProvider),
                  let current = sessionsByID[row.id], current.projectID == workspaceID,
                  SessionIndexStore.isSession(current, inRuntime: result.runtimeProvider) else { return false }
            return isListableLiveSession(current) && !current.isLocalDraft
        }
    }

    private var settledConnectionFirstLoadOutcome: ConnectionFirstLoadOutcome {
        // 列表成功不会改变已拒绝的会话订阅，也不能因保留它的提示而循环重拉列表。
        guard connectionTermination == nil, !appStore.requiresRePairing else { return .failed }
        return errorMessage == nil || isShowingSessionConnectionRejection ? .loaded : .failed
    }

    func selectProject(_ project: AgentProject) async {
        let workspace = ensureWorkspace(for: project)
        let selectionLease = commitSelection(
            projectID: workspace.id,
            sessionID: nil,
            reason: .invalidation
        )
        insertExpandedProjectID(workspace.id)
        setErrorMessage(nil)
#if DEBUG
        guard !isDebugWorkbenchUISeedActive else {
            setStatusMessage(L10n.format("ui.debug_workspace_value_selected", project.name))
            return
        }
#endif
        disconnectWebSocket()
        await refreshSessions(
            forProjectID: workspace.id,
            activatesProject: false,
            foregroundLease: selectionLease
        )
    }

    /// 只刷新工作区目录，不改变当前会话选择，也不重建 WebSocket。
    /// 工作区页浏览和手动刷新必须与会话运行态隔离，避免用户查看目录时打断长任务。
    func refreshWorkspaceCatalog() async throws {
        let generation = appStore.connectionGeneration
        let lease = try captureWorkspaceHostLease()
        let fetchedProjects: [AgentProject]
        do {
            fetchedProjects = try await lease.client.projects()
            guard generation == appStore.connectionGeneration else { throw CancellationError() }
            try requireCurrentWorkspaceHost(lease)
        } catch {
            // 旧主机的失败也不能进入新主机页面的错误提示。
            guard generation == appStore.connectionGeneration else { throw CancellationError() }
            try requireCurrentWorkspaceHost(lease)
            throw error
        }
        setProjectsIfChanged(fetchedProjects)

        // projects() 是后端可选目录，不等于用户已打开的工作区。旧实现把所有候选目录
        // 自动写进最近列表；手动 openWorkspace/rememberWorkspace 会写入 lastOpenedAt，
        // 因此这里只保留明确打开过的目录，并顺带迁移清理旧版自动灌入项。
        let nextWorkspaces = recentWorkspaces
            .filter { $0.lastOpenedAt != nil }
            .sorted { lhs, rhs in
                let lhsDate = lhs.lastOpenedAt ?? .distantPast
                let rhsDate = rhs.lastOpenedAt ?? .distantPast
                if lhsDate != rhsDate {
                    return lhsDate > rhsDate
                }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
        let reconciliation = recentWorkspaceStore.saveReconciled(
            nextWorkspaces,
            profileID: appStore.notificationRoutingProfileID
        )
        applyRecentWorkspaceReconciliation(reconciliation)
    }

    /// 只在当前 HostScope 尚未完成精确首屏时触发；多个 View waiter 继续复用 Store 现有 single-flight。
    func ensureAuthoritativeWorkspaceSessionFirstPage(projectID: String) async throws {
        let generation = sessionListGeneration
        let client = try clientFactory()
        let runtimeProvider = try await primarySessionRuntimeProvider(client: client)
        guard needsAuthoritativeWorkspaceSessionFirstPage(
            projectID: projectID,
            runtimeProvider: runtimeProvider
        ) else {
            return
        }

        var seenContinuationCursors = Set<String>()
        var completedBatchCount = 0
        while true {
            try Task.checkCancellation()
            guard isCurrentSessionListRequest(generation) else { throw CancellationError() }
            guard let workspace = ensureWorkspaceForKnownProjectID(projectID) else {
                throw WorkspaceSessionRefreshError.workspaceUnavailable
            }
            let startingCursor = authoritativeWorkspaceSessionFirstPageContinuationCursor(
                workspace: workspace,
                runtimeProvider: runtimeProvider
            )
            if let startingCursor,
               !seenContinuationCursors.insert(startingCursor).inserted {
                // 跨批 cursor 环同样是不可信响应；不能靠下一轮继续制造请求风暴。
                throw AgentAPIError.invalidResponse
            }

            try await refreshWorkspaceSessions(
                projectID: projectID,
                restartFromFirst: false,
                runtimeProvider: runtimeProvider
            )
            guard needsAuthoritativeWorkspaceSessionFirstPage(
                projectID: projectID,
                runtimeProvider: runtimeProvider
            ) else {
                return
            }
            guard let nextCursor = authoritativeWorkspaceSessionFirstPageContinuationCursor(
                workspace: workspace,
                runtimeProvider: runtimeProvider
            ), nextCursor != startingCursor else {
                // 请求被更新 token 取代或服务端未推进时，当前 waiter 退出；新的 owner/后续手动刷新接管。
                throw CancellationError()
            }
            completedBatchCount += 1
            if completedBatchCount.isMultiple(of: Self.sessionPresentationFillBatchCountPerBurst) {
                // 每个 burst 的 RPC 数仍有硬上界；cursor 链整体按顺序 eventual 完成，
                // 不把 “>12 页卡住” 推迟成另一个固定页数阈值。
                await sessionListSleep(Self.sessionPresentationFillBurstBackoffNanoseconds)
            }
            try Task.checkCancellation()
            await Task.yield()
        }
    }

    /// 刷新工作区页正在浏览的会话，但不改变全局会话选择或 WebSocket。
    /// 工作区页有自己的本地浏览选择，不能复用 selectProject，否则刷新另一个目录会打断当前任务。
    func refreshWorkspaceSessions(
        projectID: String,
        restartFromFirst: Bool = true,
        runtimeProvider: String? = nil
    ) async throws {
        let diagnosticStartedAt = Date()
        AppDiagnostics.record(stage: .sessionList, result: .started)
#if DEBUG
        guard !isDebugWorkbenchUISeedActive else { return }
#endif
        guard let workspace = ensureWorkspaceForKnownProjectID(projectID) else {
            throw WorkspaceSessionRefreshError.workspaceUnavailable
        }
        let generation = sessionListGeneration
        let hostScope = appStore.activeHostScope

        let requestToken = beginSessionFirstPageRequest(
            projectID: workspace.id,
            consistency: .authoritative
        )
        defer { finishSessionFirstPageRequest(projectID: workspace.id, token: requestToken) }

        do {
            let result = try await sessionListFirstPage(
                workspace: workspace,
                limit: Self.initialSessionPageLimit,
                reuseRecent: false,
                // 用户刷新读取最新首屏并校正归档状态；索引与扫描策略由 Runtime 决定。
                consistency: .authoritative,
                source: .workspaceForeground,
                restartFromFirst: restartFromFirst,
                runtimeProvider: runtimeProvider
            )
            guard isCurrentSessionListRequest(generation) else { throw CancellationError() }
            let page = result.page
            guard isCurrentSessionPageRequest(projectID: workspace.id, token: requestToken) else {
                return
            }

            let applied = applyWorkspaceSessionFirstPage(
                workspace: workspace,
                page: page,
                runtimeProvider: result.runtimeProvider,
                consistency: .authoritative,
                requestedCursor: result.requestedCursor,
                // 工作区页下拉刷新首屏时，保留用户已经翻到的旧页，避免列表突然收缩回 20 条。
                preserveAllLoaded: sessionProjectsWithAdditionalPages.contains(workspace.id),
                restartsFromFirst: restartFromFirst,
                requestLineage: result.requestLineage
            )
            if applied, !result.isStale {
                finishSessionListRecovery(projectID: workspace.id, runtime: result.runtimeProvider)
            }
            if !result.isFromCache && !result.isStale {
                reconcileConnectionStatusAfterBusinessSuccess(hostScope: hostScope)
            }
            AppDiagnostics.record(
                stage: .sessionList,
                result: .succeeded,
                durationMilliseconds: AppDiagnostics.elapsedMilliseconds(since: diagnosticStartedAt)
            )
        } catch {
            AppDiagnostics.record(
                stage: .sessionList,
                result: error is CancellationError ? .cancelled : .failed,
                reason: error is CancellationError ? .unknown : .transport,
                durationMilliseconds: AppDiagnostics.elapsedMilliseconds(since: diagnosticStartedAt)
            )
            guard isCurrentSessionListRequest(generation) else { throw CancellationError() }
            _ = terminateConnectionIfCredentialsInvalid(error)
            throw error
        }
    }

    @discardableResult
    func openWorkspaceOutcome(
        path: String,
        draftSessionID: SessionID? = nil,
        draftDefaults: UserDefaults = .standard,
        isRequestCurrent: () -> Bool = { true },
        didCommit: (() -> Void)? = nil
    ) async -> WorkspaceOpenOutcome {
        func canBindDraft() -> Bool {
            guard let draftSessionID else { return true }
            return selectedSessionID == draftSessionID && selectedSession?.isLocalDraft == true
                && !isAwaitingSessionCreation(selectedSession)
        }
        guard !Task.isCancelled, isRequestCurrent(), canBindDraft() else { return .cancelled }
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            let message = L10n.text("ui.please_enter_the_directory_path_in_the_development")
            setErrorMessage(message)
            return .failed(message)
        }
        let openIntent = reserveSelectionIntent()
        do {
            // 主机路径校验直接走 agentd；打开后的会话加载再选择对应 Runtime。
            let resolvedWorkspace = try await workspaceHostClientFactory().resolveWorkspace(path: trimmed)
            // resolve 之后的 remember 会写入当前 Profile；必须先确认旧意图仍持有提交权，
            // 否则切主机或新导航会把上一台 Mac 的工作区持久化到新作用域。
            guard !Task.isCancelled, isRequestCurrent(), isSelectionLeaseCurrent(openIntent), canBindDraft() else {
                return .cancelled
            }
            // resolve 的返回路径是 agentd realpath；同时带上用户输入路径，才能把旧版保存的
            // 符号链接路径安全迁移到同一 canonical workspace，而不猜测其他同名目录。
            let workspace = rememberWorkspace(
                resolvedWorkspace,
                equivalentPaths: [trimmed]
            )
            clearWorkspaceUnavailable(workspace.id)
            insertExpandedProjectID(workspace.id)
            let selectionLease: SessionSelectionLease
            if let draftSessionID {
                // 草稿和弹窗都依附当前详情，先原地绑定目录；异步列表刷新不得清空或抢回选择。
                guard updateLocalDraftSession(
                    sessionID: draftSessionID,
                    projectID: workspace.id,
                    defaults: draftDefaults
                ) else { return .cancelled }
                selectionLease = currentSelectionLease()
            } else {
                guard let lease = commitSelection(
                    projectID: workspace.id,
                    sessionID: nil,
                    reason: .invalidation,
                    ifCurrent: openIntent
                ) else { return .cancelled }
                selectionLease = lease
            }
            didCommit?()
            setErrorMessage(nil)
            disconnectWebSocket()
            await refreshSessions(
                forProjectID: workspace.id,
                activatesProject: false,
                foregroundLease: selectionLease
            )
            return .opened(workspaceID: workspace.id)
        } catch {
            guard !Task.isCancelled, isRequestCurrent(), !isCancellationError(error),
                  isSelectionLeaseCurrent(openIntent) else {
                return .cancelled
            }
            let message = error.localizedDescription
            setErrorMessage(message)
            return .failed(message)
        }
    }

    @discardableResult
    func openWorkspace(path: String) async -> Bool {
        await openWorkspaceOutcome(path: path).didOpen
    }

    @discardableResult
    func openWorkspace(project: AgentProject) async -> Bool {
        await openWorkspace(path: project.path)
    }

    @discardableResult
    func createWorktreeAndOpen(project: AgentProject, name: String? = nil, base: String? = nil, branch: String? = nil) async -> Bool {
        let openIntent = reserveSelectionIntent()
        let hostScope = appStore.activeHostScope
        isCreatingWorktree = true
        defer {
            if appStore.activeHostScope == hostScope { isCreatingWorktree = false }
        }
        do {
            let response = try await workspaceHostClientFactory().createWorktree(
                path: project.path,
                name: name?.trimmingCharacters(in: .whitespacesAndNewlines),
                base: base?.trimmingCharacters(in: .whitespacesAndNewlines),
                branch: branch?.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            // rememberWorkspace 会持久化到当前 Profile，必须先拒绝旧主机和过期导航结果。
            guard !Task.isCancelled, appStore.activeHostScope == hostScope,
                  isSelectionLeaseCurrent(openIntent) else { return false }
            let workspace = rememberWorkspace(response.workspace)
            // Worktree 成功创建后作为一个普通 workspace 接入，后续 thread/list 和 thread/start 复用现有 cwd 安全链路。
            upsertManagedWorktree(WorktreeListItem(workspace: workspace, worktree: response.worktree))
            clearWorkspaceUnavailable(workspace.id)
            insertExpandedProjectID(workspace.id)
            let selectionLease = commitSelection(
                projectID: workspace.id,
                sessionID: nil,
                reason: .invalidation,
                ifCurrent: openIntent
            )
            if selectionLease != nil {
                setErrorMessage(nil)
                disconnectWebSocket()
            }
            await refreshSessions(
                forProjectID: workspace.id,
                activatesProject: false,
                foregroundLease: selectionLease
            )
            return true
        } catch {
            if isSelectionLeaseCurrent(openIntent) {
                setErrorMessage(for: error)
            }
            return false
        }
    }

    @discardableResult
    func duplicateSessionInCurrentWorkspace(_ session: AgentSession) async -> Bool {
        guard supportsSessionDuplicate(session) else {
            setStatusMessage(L10n.text("ui.the_current_running_channel_does_not_support_manual"))
            return false
        }
        guard !session.isRunning else {
            setStatusMessage(L10n.text("ui.please_wait_for_the_current_turn_to_complete"))
            return false
        }
        guard !duplicatingSessionIDs.contains(session.id) else {
            return false
        }

        let hostScope = appStore.activeHostScope
        let duplicateIntent = reserveSelectionIntent()
        duplicatingSessionIDs.insert(session.id)
        defer {
            // 切换 Host 会清空当前页面的操作锁。旧 Host 的异步返回不能再删除
            // 新 Host 上同名 Session 的复制锁，否则会放行重复 fork。
            if appStore.activeHostScope == hostScope {
                duplicatingSessionIDs.remove(session.id)
            }
        }

        do {
            // resolveWorkspace 重新经过 Mac 端 allowlist 校验，不能仅凭 iPad 缓存的 cwd 发起 fork。
            let workspace = try await workspaceHostClientFactory().resolveWorkspace(path: session.dir)
            guard appStore.activeHostScope == hostScope else { return false }

            let client = try clientFactory()
            let sourceThreadID = normalizedOptional(session.resumeID) ?? session.id
            let forked = try await client.forkSession(
                threadID: sourceThreadID,
                workspace: workspace,
                reason: .duplicate
            )
            guard appStore.activeHostScope == hostScope else { return false }

            let duplicateTitle = duplicatedSessionTitle(from: session.title)
            var responseSession = self.session(forked, in: workspace)
            var renameFailure: Error?
            do {
                try await client.setThreadName(threadID: forked.id, name: duplicateTitle)
                responseSession.title = duplicateTitle
            } catch {
                // fork 已成功，附加的命名操作取消或失败时保留服务端返回的副本标题。
                renameFailure = error
            }
            guard appStore.activeHostScope == hostScope else { return false }

            _ = rememberWorkspace(workspace)
            clearWorkspaceUnavailable(workspace.id)
            upsert(responseSession)
            insertExpandedProjectID(responseSession.projectID)

            let selectionLease = commitSelection(
                projectID: responseSession.projectID,
                sessionID: responseSession.id,
                reason: .userOpen,
                ifCurrent: duplicateIntent
            )
            if let selectionLease {
                // 原会话的错误保存在全局提示中，切到副本时必须先清除。
                // 在加载前清除，避免覆盖副本随后产生的真实错误；原会话的 writer lease 仍保留。
                setErrorMessage(nil)
                await loadHistoryIfNeeded(for: responseSession)
                if isSelectionLeaseCurrent(selectionLease) {
                    if responseSession.isRunning {
                        connectWebSocket(responseSession)
                    } else {
                        disconnectWebSocket()
                    }
                }
            }

            guard appStore.activeHostScope == hostScope else { return false }
            if let selectionLease, isSelectionLeaseCurrent(selectionLease) {
                switch renameFailure {
                case nil:
                    setStatusMessage(L10n.format("ui.session_duplicated_as_value", duplicateTitle))
                case let error? where !CodexAppServerConnection.isExplicitCancellation(error):
                    let failure = UserFacingError(error)
                    if failure.category == .outcomeUnknown {
                        reportOperationFailure(failure)
                    } else {
                        setStatusMessage(L10n.format("ui.session_duplicated_but_rename_failed_value", failure.message))
                    }
                case .some:
                    break
                }
            }
            return true
        } catch {
            guard !Task.isCancelled, appStore.activeHostScope == hostScope else { return false }
            reportOperationFailure(error) { L10n.format("ui.duplicate_session_failed_value", $0) }
            return false
        }
    }

    func duplicatedSessionTitle(from sourceTitle: String) -> String {
        let normalized = sourceTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = normalized.isEmpty ? L10n.text("ui.unnamed_session") : normalized
        let suffix = " · \(L10n.text("ui.copy"))"
        var truncatedBase = base
        while (truncatedBase + suffix).utf8.count > 256, !truncatedBase.isEmpty {
            truncatedBase.removeLast()
        }
        return truncatedBase + suffix
    }

    @discardableResult
    func handoffSessionToWorktree(_ session: AgentSession, name: String? = nil, base: String? = nil, branch: String? = nil) async -> Bool {
        guard !session.isRunning else {
            setErrorMessage(L10n.text("ui.running_sessions_cannot_go_directly_to_worktree_please"))
            return false
        }
        let rootProjectID = rootProjectID(forProjectID: session.projectID)
        guard let rootWorkspace = ensureWorkspaceForKnownProjectID(rootProjectID) else {
            setErrorMessage(L10n.text("ui.the_root_project_of_the_source_session_has"))
            return false
        }

        let handoffIntent = reserveSelectionIntent()
        let hostScope = appStore.activeHostScope
        isCreatingWorktree = true
        defer {
            if appStore.activeHostScope == hostScope { isCreatingWorktree = false }
        }
        do {
            // 先创建真实 managed Worktree，再尝试原生 fork。
            let response = try await workspaceHostClientFactory().createWorktree(
                path: rootWorkspace.path,
                name: normalizedOptional(name) ?? defaultHandoffWorktreeName(for: session),
                base: normalizedOptional(base),
                branch: normalizedOptional(branch)
            )
            guard !Task.isCancelled, appStore.activeHostScope == hostScope,
                  isSelectionLeaseCurrent(handoffIntent) else { return false }
            let workspace = rememberWorkspace(response.workspace)
            upsertManagedWorktree(WorktreeListItem(workspace: workspace, worktree: response.worktree))
            clearWorkspaceUnavailable(workspace.id)
            insertExpandedProjectID(workspace.id)
            let workspaceSelectionLease = commitSelection(
                projectID: workspace.id,
                sessionID: nil,
                reason: .invalidation,
                ifCurrent: handoffIntent
            )
            if workspaceSelectionLease != nil {
                setErrorMessage(nil)
                worktreeErrorMessage = nil
                disconnectWebSocket()
            }
            await refreshSessions(
                forProjectID: workspace.id,
                activatesProject: false,
                foregroundLease: workspaceSelectionLease
            )
            // 后续 fork 有副作用；切主机或用户离开后不能从全局工厂取新目标继续执行。
            guard !Task.isCancelled, appStore.activeHostScope == hostScope,
                  let workspaceSelectionLease, isSelectionLeaseCurrent(workspaceSelectionLease) else {
                return false
            }

            let sourceThreadID = normalizedOptional(session.resumeID) ?? session.id
            do {
                let forked = try await clientFactory().forkSession(
                    threadID: sourceThreadID,
                    workspace: workspace,
                    reason: .worktreeHandoff
                )
                guard !Task.isCancelled, appStore.activeHostScope == hostScope,
                      isSelectionLeaseCurrent(workspaceSelectionLease) else { return false }
                let responseSession = self.session(forked, in: workspace)
                upsert(responseSession)
                insertExpandedProjectID(responseSession.projectID)
                let responseSelectionLease = commitSelection(
                    projectID: responseSession.projectID,
                    sessionID: responseSession.id,
                    reason: .userOpen,
                    ifCurrent: workspaceSelectionLease
                )
                if let responseSelectionLease {
                    await loadHistoryIfNeeded(for: responseSession)
                    // 历史等待结束时 ConversationStore 可能已切到另一主机；普通导航仍应保留原会话的分叉提示。
                    guard !Task.isCancelled, appStore.activeHostScope == hostScope else { return false }
                    if isSelectionLeaseCurrent(responseSelectionLease) {
                        if responseSession.isRunning {
                            connectWebSocket(responseSession)
                        } else {
                            disconnectWebSocket()
                        }
                        setStatusMessage(L10n.text("ui.forked_to_new_worktree"))
                    }
                }
                conversationStore.appendSystem(L10n.text("ui.this_worktree_has_been_forked_from_the_source"), sessionID: responseSession.id)
                return true
            } catch {
                guard appStore.activeHostScope == hostScope,
                      isSelectionLeaseCurrent(workspaceSelectionLease),
                      !CodexAppServerConnection.isExplicitCancellation(error) else { return false }
                let failure = UserFacingError(error)
                // fork 可能已经执行，或用户已取消后续操作。此时只提示收到的真实结果。
                if failure.category == .outcomeUnknown || Task.isCancelled {
                    reportOperationFailure(failure)
                    return false
                }
                setStatusMessage(L10n.format("ui.native_fork_is_not_available_use_prompt_worktree", failure.message))
            }

            var options = CodexAppServerTurnOptions.default
            options.sessionStartSource = "mimi_remote_worktree_handoff"
            options.threadSource = "worktree_handoff"
            let prompt = worktreeHandoffPrompt(
                source: session,
                rootWorkspace: rootWorkspace,
                targetWorkspace: workspace,
                worktree: response.worktree
            )
            let started = await createSession(
                projectID: workspace.id,
                payload: CodexAppServerTurnPayload(prompt: prompt, options: options),
                resume: nil,
                clientMessageID: UUID().uuidString,
                ifCurrent: workspaceSelectionLease
            )
            return started
        } catch {
            if isSelectionLeaseCurrent(handoffIntent) {
                setErrorMessage(for: error)
            }
            return false
        }
    }

    func normalizedOptional(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    func defaultHandoffWorktreeName(for session: AgentSession) -> String {
        let title = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? "handoff" : "handoff-\(String(title.prefix(36)))"
    }

    func worktreeHandoffPrompt(
        source session: AgentSession,
        rootWorkspace: AgentWorkspace,
        targetWorkspace: AgentWorkspace,
        worktree: WorktreeDescriptor
    ) -> String {
        let sourceThreadID = normalizedOptional(session.resumeID) ?? session.id
        let branch = normalizedOptional(worktree.branch) ?? L10n.text("ui.unnamed_branch")
        let preview = normalizedOptional(session.preview).map { L10n.format("ui.source_summary_value", $0) } ?? ""
        return L10n.format(
            "ui.worktree_handoff_prompt",
            session.title,
            sourceThreadID,
            rootWorkspace.path,
            preview,
            targetWorkspace.path,
            worktree.base,
            branch
        )
    }

    func worktreeBranches(path: String) -> WorktreeBranchListResponse? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        return worktreeBranchesByPath[trimmed]
    }

    func worktreeBranchError(path: String) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        return worktreeBranchErrorByPath[trimmed]
    }

    func refreshWorktreeBranches(path: String) async {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return
        }

        let lease: WorkspaceHostLease
        do {
            lease = try captureWorkspaceHostLease()
        } catch {
            worktreeBranchErrorByPath[trimmed] = UserFacingError.hostOperationMessage(for: error)
            return
        }
        isRefreshingWorktreeBranches = true
        defer {
            if appStore.activeHostScope == lease.scope { isRefreshingWorktreeBranches = false }
        }
        do {
            // 分支列表是只读建议值：缓存服务端 canonical path，同时保留调用方原始 key，避免 /var 和 /private/var 这类路径差异影响 UI 命中。
            let response = try await lease.client.worktreeBranches(path: trimmed)
            guard !Task.isCancelled, appStore.activeHostScope == lease.scope else { return }
            worktreeBranchesByPath[trimmed] = response
            worktreeBranchesByPath[response.path] = response
            worktreeBranchErrorByPath.removeValue(forKey: trimmed)
            worktreeBranchErrorByPath.removeValue(forKey: response.path)
        } catch {
            guard !Task.isCancelled, appStore.activeHostScope == lease.scope else { return }
            worktreeBranchErrorByPath[trimmed] = UserFacingError.hostOperationMessage(for: error)
        }
    }

    func refreshManagedWorktrees() async {
        let lease: WorkspaceHostLease
        do {
            lease = try captureWorkspaceHostLease()
        } catch {
            worktreeErrorMessage = UserFacingError.hostOperationMessage(for: error)
            return
        }
        isRefreshingWorktrees = true
        defer {
            if appStore.activeHostScope == lease.scope { isRefreshingWorktrees = false }
        }
        do {
            let worktrees = try await lease.client.listWorktrees()
            guard !Task.isCancelled, appStore.activeHostScope == lease.scope else { return }
            setManagedWorktreesIfChanged(worktrees)
            worktreeErrorMessage = nil
        } catch {
            guard !Task.isCancelled, appStore.activeHostScope == lease.scope else { return }
            worktreeErrorMessage = UserFacingError.hostOperationMessage(for: error)
        }
    }

    @discardableResult
    func pruneMissingManagedWorktrees() async -> Int {
        let lease: WorkspaceHostLease
        do {
            lease = try captureWorkspaceHostLease()
        } catch {
            worktreeErrorMessage = UserFacingError.hostOperationMessage(for: error)
            return 0
        }
        isPruningWorktrees = true
        defer {
            if appStore.activeHostScope == lease.scope { isPruningWorktrees = false }
        }
        do {
            let response = try await lease.client.pruneMissingWorktrees()
            guard !Task.isCancelled, appStore.activeHostScope == lease.scope else { return 0 }
            let prunedPaths = Set(response.prunedPaths.compactMap(normalizedWorktreeCleanupPath))
            // 先应用服务端返回的成功结果；即使部分 registry 文件删除失败，
            // 已经 prune 的登记也不能继续残留在 Worktree 管理列表中。
            setManagedWorktreesIfChanged(response.worktrees.filter { item in
                guard let path = normalizedWorktreeCleanupPath(item.worktree.path) else {
                    return true
                }
                return !prunedPaths.contains(path)
            })
            let count = response.prunedPaths.count
            if let failedPaths = response.failedPaths, !failedPaths.isEmpty {
                let detail = failedPaths
                    .sorted { $0.key < $1.key }
                    .map { L10n.format("ui.labeled_value", $0.key, $0.value) }
                    .joined(separator: L10n.text("ui.semicolon_separator"))
                worktreeErrorMessage = L10n.format(
                    "ui.value_missing_worktree_entries_cleaned_up_but_value",
                    L10n.plural("ui.worktree_registrations_cleaned_count", count: count),
                    L10n.plural("ui.worktree_cleanup_failures_count", count: failedPaths.count),
                    detail
                )
                setStatusMessage(count == 0
                    ? L10n.text("ui.worktree_registration_cleanup_not_completed")
                    : L10n.format(
                        "ui.git_worktree_cleanup_partial_success",
                        L10n.plural("ui.worktree_registrations_cleaned_count", count: count)
                    ))
            } else {
                worktreeErrorMessage = nil
                setStatusMessage(count == 0 ? L10n.text("ui.there_are_no_worktree_registrations_to_clean_up") : L10n.plural("ui.worktree_registrations_cleaned_count", count: count))
            }
            return count
        } catch {
            guard !Task.isCancelled, appStore.activeHostScope == lease.scope else { return 0 }
            worktreeErrorMessage = UserFacingError.hostOperationMessage(for: error)
            return 0
        }
    }

    func previewManagedWorktreeCleanup() async throws -> WorktreeCleanupResponse {
        let lease = try captureWorkspaceHostLease()
        do {
            let response = try await lease.client.previewWorktreeCleanup()
            try requireCurrentWorkspaceHost(lease)
            worktreeErrorMessage = nil
            return response
        } catch {
            try requireCurrentWorkspaceHost(lease)
            worktreeErrorMessage = UserFacingError.hostOperationMessage(for: error)
            throw error
        }
    }

    @discardableResult
    func cleanupManagedWorktrees(
        paths: Set<String>,
        preview: WorktreeCleanupResponse
    ) async throws -> WorktreeCleanupResponse {
        let requestedPaths = Set(paths.compactMap(normalizedWorktreeCleanupPath))
        guard !requestedPaths.isEmpty else {
            throw WorktreeCleanupSelectionError.emptySelection
        }

        let previewCandidates = Set(preview.candidatePaths.compactMap(normalizedWorktreeCleanupPath))
        let eligiblePaths = Set(preview.worktrees.filter(\.eligible).compactMap {
            normalizedWorktreeCleanupPath($0.worktree.path)
        })
        // 客户端只能确认服务端 dry-run 同时标记为 eligible 和 candidate 的路径；
        // blocker 发生变化时最终仍由 agentd 重新评估并拒绝，客户端没有 force 逃生口。
        let allowedPaths = previewCandidates.intersection(eligiblePaths)
        guard requestedPaths.isSubset(of: allowedPaths) else {
            throw WorktreeCleanupSelectionError.containsBlockedPath
        }
        guard let planID = preview.planID?.trimmingCharacters(in: .whitespacesAndNewlines), !planID.isEmpty else {
            throw WorktreeCleanupSelectionError.missingPlan
        }

        let lease = try captureWorkspaceHostLease()
        do {
            let response = try await lease.client.executeWorktreeCleanup(paths: requestedPaths.sorted(), planID: planID)
            try requireCurrentWorkspaceHost(lease)
            let deletedPaths = Set(response.deletedPaths.compactMap(normalizedWorktreeCleanupPath))
            let deletedItems = managedWorktrees.filter {
                guard let path = normalizedWorktreeCleanupPath($0.worktree.path) else {
                    return false
                }
                return deletedPaths.contains(path)
            }
            setManagedWorktreesIfChanged(managedWorktrees.filter {
                guard let path = normalizedWorktreeCleanupPath($0.worktree.path) else {
                    return true
                }
                return !deletedPaths.contains(path)
            })
            for item in deletedItems {
                forgetManagedWorktreeAfterDeletion(item.workspace)
            }

            // 删除响应描述本次策略评估；再取一次管理列表，确保 Sheet 背后的列表与 agentd registry 一致。
            await refreshManagedWorktrees()
            try requireCurrentWorkspaceHost(lease)
            if let partialFailureMessage = response.partialFailureMessage {
                // 多 Worktree 删除无法形成文件系统事务。先承认并刷新已经成功的部分，
                // 再暴露失败，避免 UI 把整批操作误报为“全部未执行”。
                worktreeErrorMessage = partialFailureMessage
                setStatusMessage(deletedPaths.isEmpty
                    ? L10n.text("ui.worktree_cleanup_failed")
                    : L10n.format(
                        "ui.git_worktree_cleanup_partial_success",
                        L10n.plural("ui.git_worktrees_cleaned_count", count: deletedPaths.count)
                    ))
            } else {
                worktreeErrorMessage = nil
                setStatusMessage(deletedPaths.isEmpty ? L10n.text("ui.no_worktree_is_deleted") : L10n.plural("ui.git_worktrees_cleaned_count", count: deletedPaths.count))
            }
            return response
        } catch {
            try requireCurrentWorkspaceHost(lease)
            worktreeErrorMessage = UserFacingError.hostOperationMessage(for: error)
            throw error
        }
    }

    func managedWorktrees(rootProjectID: String) -> [WorktreeListItem] {
        let root = rootProjectID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !root.isEmpty else {
            return []
        }
        return managedWorktrees.filter { $0.worktree.rootProjectID == root }
    }

    func rootProjectID(forProjectID projectID: String) -> String {
        workspacesByID[projectID]?.rootProjectID ?? projectID
    }

    func hasRunningSession(in worktree: WorktreeListItem) -> Bool {
        sessions.contains { session in
            session.projectID == worktree.workspace.id && session.isRunning
        }
    }

    @discardableResult
    func openManagedWorktree(_ item: WorktreeListItem) async -> Bool {
        let workspace = rememberWorkspace(item.workspace)
        clearWorkspaceUnavailable(workspace.id)
        let selectionLease = commitSelection(
            projectID: workspace.id,
            sessionID: nil,
            reason: .invalidation
        )
        insertExpandedProjectID(workspace.id)
        setErrorMessage(nil)
        worktreeErrorMessage = nil
        disconnectWebSocket()
        await refreshSessions(
            forProjectID: workspace.id,
            activatesProject: false,
            foregroundLease: selectionLease
        )
        return true
    }

    @discardableResult
    func deleteManagedWorktree(_ item: WorktreeListItem, force: Bool = false) async -> Bool {
        if hasRunningSession(in: item) {
            worktreeErrorMessage = L10n.text("ui.this_worktree_also_has_a_running_session_stop")
            return false
        }

        let workspace = item.workspace
        let lease: WorkspaceHostLease
        do {
            lease = try captureWorkspaceHostLease()
        } catch {
            worktreeErrorMessage = UserFacingError.hostOperationMessage(for: error)
            return false
        }
        isDeletingWorktree = true
        defer {
            if appStore.activeHostScope == lease.scope { isDeletingWorktree = false }
        }
        do {
            let response = try await lease.client.deleteWorktree(path: workspace.path, force: force)
            guard !Task.isCancelled, appStore.activeHostScope == lease.scope else { return false }
            let deletedPaths = Set([response.deletedPath, workspace.path].compactMap(normalizedWorktreeCleanupPath))
            // Git checkout 已经删除后，registry unlink 失败可能让 response.worktrees
            // 暂时仍含陈旧项。先按 deleted_path/当前 workspace 移除真实删除结果，
            // 再展示 registry 警告，避免 UI 把不存在的 checkout 放回来。
            setManagedWorktreesIfChanged(response.worktrees.filter { candidate in
                if candidate.workspace.id == workspace.id {
                    return false
                }
                guard let path = normalizedWorktreeCleanupPath(candidate.worktree.path) else {
                    return true
                }
                return !deletedPaths.contains(path)
            })
            forgetManagedWorktreeAfterDeletion(workspace)
            if let registryCleanupError = normalizedOptional(response.registryCleanupError) {
                worktreeErrorMessage = L10n.format("ui.git_worktree_was_deleted_but_cleanup_management_registration", registryCleanupError)
                setStatusMessage(L10n.format("ui.git_worktree_value_has_been_deleted_but_the", workspace.name))
            } else {
                worktreeErrorMessage = nil
                setStatusMessage(L10n.format("ui.git_worktree_value_has_been_deleted", workspace.name))
            }
            return true
        } catch {
            guard !Task.isCancelled, appStore.activeHostScope == lease.scope else { return false }
            worktreeErrorMessage = UserFacingError.hostOperationMessage(for: error)
            return false
        }
    }

    // 目录浏览只读不改状态，错误交给调用方（打开面板内联展示），不污染全局 errorMessage。
}
