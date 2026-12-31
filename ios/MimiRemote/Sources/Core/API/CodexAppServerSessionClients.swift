import Foundation

// API/WebSocket 适配器与多 runtime 路由独立于 runtime actor 的连接编排。
final class CodexAppServerSessionAPIClient: SessionStoreAPIClient {
    private let runtime: CodexAppServerSessionRuntime

    init(runtime: CodexAppServerSessionRuntime) {
        self.runtime = runtime
    }

    func desktopQueue(for sessionID: SessionID) -> (any DesktopQueueClient)? { runtime }

    func readHTMLVisualization(sessionID: SessionID, item: HTMLArtifact.Item, blockID: String) async throws -> HTMLPreviewDocument {
        try await runtime.readHTMLVisualization(sessionID: sessionID, item: item, blockID: blockID)
    }

    func readA2UIArtifact(
        sessionID: SessionID,
        item: HTMLArtifact.Item,
        blockID: String,
        knownContentVersion: String?,
        allowHistoryRefresh: Bool
    ) async throws -> A2UIArtifactFetchResult {
        try await runtime.readA2UIArtifact(
            sessionID: sessionID,
            item: item,
            blockID: blockID,
            knownContentVersion: knownContentVersion,
            allowHistoryRefresh: allowHistoryRefresh
        )
    }

    func projects() async throws -> [AgentProject] {
        try await runtime.projects()
    }

    func modelOptions() async throws -> [CodexAppServerModelOption] {
        try await runtime.modelOptions()
    }

    func permissionProfiles(cwd: String) async throws -> [CodexAppServerPermissionProfileSummary] {
        try await runtime.permissionProfiles(cwd: cwd)
    }

    func runtimeChannelAvailable(runtimeProvider: String) async throws -> Bool {
        try await runtime.channelAvailable(runtimeProvider: runtimeProvider)
    }

    func runtimeSupportsThreadGoals(runtimeProvider: String) async throws -> Bool {
        try await runtime.threadGoalsSupported(runtimeProvider: runtimeProvider)
    }

    func runtimeSupportsPreserveThreadPermissions(runtimeProvider: String) async throws -> Bool {
        try await runtime.preserveThreadPermissionsSupported(runtimeProvider: runtimeProvider)
    }

    func runtimeSupportsTurnSteer(runtimeProvider: String) async throws -> Bool {
        try await runtime.turnSteerSupported(runtimeProvider: runtimeProvider)
    }

    func runtimeSupportsAgyDuplicate() async throws -> Bool {
        try await RuntimeFeatureSupport.agyDuplicateAvailable(in: runtime.ensureConfig())
    }

    func capabilities(path: String?, forceReload: Bool) async throws -> CapabilityListResponse {
        try await runtime.capabilities(path: path, forceReload: forceReload)
    }

    func resolveWorkspace(path: String) async throws -> AgentWorkspace {
        try await runtime.resolveWorkspace(path: path)
    }

    func createWorktree(path: String, name: String?, base: String?, branch: String?) async throws -> WorktreeCreateResponse {
        try await runtime.createWorktree(path: path, name: name, base: base, branch: branch)
    }

    func worktreeBranches(path: String) async throws -> WorktreeBranchListResponse {
        try await runtime.worktreeBranches(path: path)
    }

    func listWorktrees() async throws -> [WorktreeListItem] {
        try await runtime.listWorktrees()
    }

    func deleteWorktree(path: String, force: Bool) async throws -> WorktreeDeleteResponse {
        try await runtime.deleteWorktree(path: path, force: force)
    }

    func pruneMissingWorktrees() async throws -> WorktreePruneResponse {
        try await runtime.pruneMissingWorktrees()
    }

    func previewWorktreeCleanup() async throws -> WorktreeCleanupResponse {
        try await runtime.previewWorktreeCleanup()
    }

    func executeWorktreeCleanup(paths: [String], planID: String) async throws -> WorktreeCleanupResponse {
        try await runtime.executeWorktreeCleanup(paths: paths, planID: planID)
    }

    func listDirectories(path: String) async throws -> DirectoryListResponse {
        try await runtime.listDirectories(path: path)
    }

    func readFile(path: String) async throws -> FileReadResponse {
        try await runtime.readFile(path: path)
    }

    func readFile(path: String, maxBytes: Int?) async throws -> FileReadResponse {
        try await runtime.readFile(path: path, maxBytes: maxBytes)
    }

    func readImageFile(path: String, variant: FileImageVariant, ifVersion: String?) async throws -> FileImageReadResponse {
        let client = AgentAPIClient(endpoint: runtime.endpoint, token: runtime.token)
        return try await client.readImageFile(path: path, variant: variant, ifVersion: ifVersion)
    }

    func readHistoryMedia(id: String) async throws -> FileReadResponse {
        try await runtime.readHistoryMedia(id: id)
    }

    func readHistoryOutput(id: String) async throws -> FileReadResponse {
        try await runtime.readHistoryOutput(id: id)
    }

    func commandActions(path: String) async throws -> [AgentCommandAction] {
        try await runtime.commandActions(path: path)
    }

    func runCommandAction(path: String, id: String, confirmed: Bool) async throws -> CommandActionRunResponse {
        try await runtime.runCommandAction(path: path, id: id, confirmed: confirmed)
    }

    func gitStatus(path: String) async throws -> GitStatusResponse {
        try await runtime.gitStatus(path: path)
    }

    func gitStatusSummary(path: String) async throws -> GitStatusResponse {
        try await runtime.gitStatusSummary(path: path)
    }

    func gitAction(path: String, action: GitActionKind, files: [String]) async throws -> GitStatusResponse {
        try await runtime.gitAction(path: path, action: action, files: files)
    }

    func gitPatchAction(path: String, action: GitActionKind, patch: String) async throws -> GitStatusResponse {
        try await runtime.gitPatchAction(path: path, action: action, patch: patch)
    }

    func gitCommit(path: String, message: String) async throws -> GitStatusResponse {
        try await runtime.gitCommit(path: path, message: message)
    }

    func gitPush(path: String, remote: String?) async throws -> GitPushResponse {
        try await runtime.gitPush(path: path, remote: remote)
    }

    func gitQuickPublish(path: String, message: String, remote: String?, confirmed: Bool) async throws -> GitQuickPublishResponse {
        try await runtime.gitQuickPublish(path: path, message: message, remote: remote, confirmed: confirmed)
    }

    func gitTestFlightStatus(path: String) async throws -> GitTestFlightStatusResponse {
        try await runtime.gitTestFlightStatus(path: path)
    }

    func gitTestFlightRun(path: String, whatToTest: String, confirmed: Bool) async throws -> GitTestFlightStatusResponse {
        try await runtime.gitTestFlightRun(path: path, whatToTest: whatToTest, confirmed: confirmed)
    }

    func gitCreatePullRequest(path: String, title: String, body: String, draft: Bool) async throws -> GitPullRequestResponse {
        try await runtime.gitCreatePullRequest(path: path, title: title, body: body, draft: draft)
    }

    func gitPullRequestStatus(path: String) async throws -> GitPullRequestStatusResponse {
        try await runtime.gitPullRequestStatus(path: path)
    }

    func transcribeVoice(filename: String, contentType: String, audioData: Data, language: String?) async throws -> VoiceTranscriptionResponse {
        try await runtime.transcribeVoice(
            filename: filename,
            contentType: contentType,
            audioData: audioData,
            language: language
        )
    }

    func sessions(projectID: String?, cursor: String?, limit: Int?) async throws -> [AgentSession] {
        try await sessionsPage(projectID: projectID, cursor: cursor, limit: limit).sessions
    }

    func sessionsPage(projectID: String?, cursor: String?, limit: Int?) async throws -> SessionsPage {
        try await runtime.sessionsPage(projectID: projectID, cursor: cursor, limit: limit)
    }

    func sessionsPage(workspace: AgentWorkspace, cursor: String?, limit: Int?) async throws -> SessionsPage {
        try await runtime.sessionsPage(workspace: workspace, cursor: cursor, limit: limit)
    }

    func sessionsPage(projectID: String?, cursor: String?, limit: Int?, consistency: SessionListConsistency) async throws -> SessionsPage {
        try await runtime.sessionsPage(projectID: projectID, cursor: cursor, limit: limit, consistency: consistency)
    }

    func sessionsPage(workspace: AgentWorkspace, cursor: String?, limit: Int?, consistency: SessionListConsistency) async throws -> SessionsPage {
        try await runtime.sessionsPage(workspace: workspace, cursor: cursor, limit: limit, consistency: consistency)
    }

    func controlledGlobalSessionsPage(cursor: String?, limit: Int?) async throws -> SessionsPage {
        try await runtime.controlledGlobalSessionsPage(cursor: cursor, limit: limit)
    }

    func searchSessions(query: String, cursor: String?, limit: Int?) async throws -> ThreadSearchPage {
        try await runtime.searchSessions(query: query, cursor: cursor, limit: limit)
    }

    func session(id: String, afterSeq: EventSequence?) async throws -> SessionResponse {
        try await runtime.session(id: id, afterSeq: afterSeq)
    }

    func refreshRateLimit(sessionID: String?) async throws -> RateLimitSummary? {
        await runtime.refreshRateLimit()
    }

    func refreshRateLimit(runtimeProvider: String) async throws -> RateLimitSummary? {
        await runtime.refreshRateLimit()
    }

    func refreshAccountTokenUsage() async throws -> AccountTokenUsageFetch {
        await runtime.refreshAccountTokenUsage()
    }

    func refreshAccountTokenUsage(forceRefresh: Bool) async throws -> AccountTokenUsageFetch {
        await runtime.refreshAccountTokenUsage(forceRefresh: forceRefresh)
    }

    func threadGoal(threadID: String) async throws -> ThreadGoal? {
        try await runtime.threadGoal(threadID: threadID)
    }

    func updateThreadPermissions(threadID: String, options: CodexAppServerTurnOptions) async throws {
        try await runtime.updateThreadPermissions(threadID: threadID, options: options)
    }

    func setThreadGoal(threadID: String, objective: String?, status: ThreadGoalStatus?, tokenBudget: Int64?) async throws -> ThreadGoal {
        try await runtime.setThreadGoal(threadID: threadID, objective: objective, status: status, tokenBudget: tokenBudget)
    }

    func clearThreadGoal(threadID: String) async throws {
        try await runtime.clearThreadGoal(threadID: threadID)
    }

    func createSession(_ payload: CreateSessionRequest) async throws -> CreateSessionResponse {
        try await runtime.createSession(payload)
    }

    func stopSession(id: String) async throws {
        try await runtime.stopSessionRecoveringStaleTarget(id: id)
    }

    func setSessionArchived(id: String, archived: Bool) async throws {
        try await runtime.setSessionArchived(id: id, archived: archived)
    }

    func setThreadName(threadID: String, name: String) async throws {
        try await runtime.setThreadName(threadID: threadID, name: name)
    }

    func compactThread(threadID: String) async throws {
        try await runtime.compactThread(threadID: threadID)
    }

    func takeOverThread(threadID: String) async throws -> CodexAppServerThreadTakeoverResult {
        try await runtime.takeOverThread(sessionID: threadID)
    }

    func sessionSupportsThreadTakeover(sessionID: String) async throws -> Bool {
        try await runtime.supportsThreadTakeover()
    }

    func unsubscribeThread(threadID: String) async throws -> CodexAppServerThreadUnsubscribeStatus? {
        try await runtime.unsubscribeThread(threadID: threadID)
    }

    func startReview(
        threadID: String,
        target: CodexAppServerReviewTarget,
        delivery: CodexAppServerReviewDelivery? = nil
    ) async throws -> CodexAppServerReviewStartResult {
        try await runtime.startReview(threadID: threadID, target: target, delivery: delivery)
    }

    func forkSession(
        threadID: String,
        workspace: AgentWorkspace,
        reason: AgentSessionForkReason,
        lastTurnID: TurnID? = nil
    ) async throws -> AgentSession {
        try await runtime.forkSession(
            threadID: threadID,
            workspace: workspace,
            reason: reason,
            lastTurnID: lastTurnID
        )
    }

    func messages(sessionID: String, before: String?, limit: Int?) async throws -> [CodexHistoryMessage] {
        try await messagesPage(sessionID: sessionID, before: before, limit: limit).messages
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
        try await runtime.messagesPage(sessionID: sessionID, before: before, limit: limit, loadMode: loadMode)
    }

    func historyTurnItemsPage(
        sessionID: String,
        continuation: HistoryTurnItemsContinuation
    ) async throws -> HistoryTurnItemsPage {
        try await runtime.historyTurnItemsPage(sessionID: sessionID, continuation: continuation)
    }

    func latestTurnHistoryPage(sessionID: String) async throws -> HistoryMessagesPage? {
        try await runtime.latestTurnHistoryPage(sessionID: sessionID)
    }
}

final class CodexAppServerRuntimeRoutingSessionAPIClient: SessionStoreAPIClient {
    private let bundle: AppServerRuntimeBundle
    private let codexClient: CodexAppServerSessionAPIClient

    init(bundle: AppServerRuntimeBundle) {
        self.bundle = bundle
        self.codexClient = CodexAppServerSessionAPIClient(runtime: bundle.codex)
    }

    convenience init(codexRuntime: CodexAppServerSessionRuntime, claudeRuntime: CodexAppServerSessionRuntime) {
        self.init(bundle: AppServerRuntimeBundle(codexRuntime: codexRuntime, claudeRuntime: claudeRuntime))
    }

    func prepareForegroundRuntime() async throws -> String? {
        try await bundle.prepareForegroundRuntime()
    }

    func desktopQueue(for sessionID: SessionID) throws -> (any DesktopQueueClient)? {
        try bundle.runtime(forSessionID: sessionID)
    }

    func readHTMLVisualization(sessionID: SessionID, item: HTMLArtifact.Item, blockID: String) async throws -> HTMLPreviewDocument {
        try await bundle.runtime(forSessionID: sessionID).readHTMLVisualization(sessionID: sessionID, item: item, blockID: blockID)
    }

    func readA2UIArtifact(
        sessionID: SessionID,
        item: HTMLArtifact.Item,
        blockID: String,
        knownContentVersion: String?,
        allowHistoryRefresh: Bool
    ) async throws -> A2UIArtifactFetchResult {
        try await bundle.runtime(forSessionID: sessionID).readA2UIArtifact(
            sessionID: sessionID,
            item: item,
            blockID: blockID,
            knownContentVersion: knownContentVersion,
            allowHistoryRefresh: allowHistoryRefresh
        )
    }

    func projects() async throws -> [AgentProject] { try await codexClient.projects() }
    func capabilities(path: String?, forceReload: Bool) async throws -> CapabilityListResponse {
        try await codexClient.capabilities(path: path, forceReload: forceReload)
    }
    func claudeSkills(workspace: AgentWorkspace, forceReload: Bool) async throws -> [SkillCapability] {
        try await bundle.runtime(for: "claude").claudeSkills(workspace: workspace, forceReload: forceReload)
    }

    func resolveWorkspace(path: String) async throws -> AgentWorkspace { try await codexClient.resolveWorkspace(path: path) }
    func createWorktree(path: String, name: String?, base: String?, branch: String?) async throws -> WorktreeCreateResponse { try await codexClient.createWorktree(path: path, name: name, base: base, branch: branch) }
    func worktreeBranches(path: String) async throws -> WorktreeBranchListResponse { try await codexClient.worktreeBranches(path: path) }
    func listWorktrees() async throws -> [WorktreeListItem] { try await codexClient.listWorktrees() }
    func deleteWorktree(path: String, force: Bool) async throws -> WorktreeDeleteResponse { try await codexClient.deleteWorktree(path: path, force: force) }
    func pruneMissingWorktrees() async throws -> WorktreePruneResponse { try await codexClient.pruneMissingWorktrees() }
    func previewWorktreeCleanup() async throws -> WorktreeCleanupResponse { try await codexClient.previewWorktreeCleanup() }
    func executeWorktreeCleanup(paths: [String], planID: String) async throws -> WorktreeCleanupResponse { try await codexClient.executeWorktreeCleanup(paths: paths, planID: planID) }
    func listDirectories(path: String) async throws -> DirectoryListResponse { try await codexClient.listDirectories(path: path) }
    func readFile(path: String) async throws -> FileReadResponse { try await codexClient.readFile(path: path) }
    func readFile(path: String, maxBytes: Int?) async throws -> FileReadResponse {
        try await codexClient.readFile(path: path, maxBytes: maxBytes)
    }
    func readImageFile(path: String, variant: FileImageVariant, ifVersion: String?) async throws -> FileImageReadResponse {
        try await codexClient.readImageFile(path: path, variant: variant, ifVersion: ifVersion)
    }
    func readHistoryMedia(id: String) async throws -> FileReadResponse { try await codexClient.readHistoryMedia(id: id) }
    func readHistoryOutput(id: String) async throws -> FileReadResponse { try await codexClient.readHistoryOutput(id: id) }
    func commandActions(path: String) async throws -> [AgentCommandAction] { try await codexClient.commandActions(path: path) }
    func runCommandAction(path: String, id: String, confirmed: Bool) async throws -> CommandActionRunResponse { try await codexClient.runCommandAction(path: path, id: id, confirmed: confirmed) }
    func gitStatus(path: String) async throws -> GitStatusResponse { try await codexClient.gitStatus(path: path) }
    func gitStatusSummary(path: String) async throws -> GitStatusResponse { try await codexClient.gitStatusSummary(path: path) }
    func gitAction(path: String, action: GitActionKind, files: [String]) async throws -> GitStatusResponse { try await codexClient.gitAction(path: path, action: action, files: files) }
    func gitPatchAction(path: String, action: GitActionKind, patch: String) async throws -> GitStatusResponse { try await codexClient.gitPatchAction(path: path, action: action, patch: patch) }
    func gitCommit(path: String, message: String) async throws -> GitStatusResponse { try await codexClient.gitCommit(path: path, message: message) }
    func gitPush(path: String, remote: String?) async throws -> GitPushResponse { try await codexClient.gitPush(path: path, remote: remote) }
    func gitQuickPublish(path: String, message: String, remote: String?, confirmed: Bool) async throws -> GitQuickPublishResponse { try await codexClient.gitQuickPublish(path: path, message: message, remote: remote, confirmed: confirmed) }
    func gitTestFlightStatus(path: String) async throws -> GitTestFlightStatusResponse { try await codexClient.gitTestFlightStatus(path: path) }
    func gitTestFlightRun(path: String, whatToTest: String, confirmed: Bool) async throws -> GitTestFlightStatusResponse { try await codexClient.gitTestFlightRun(path: path, whatToTest: whatToTest, confirmed: confirmed) }
    func gitCreatePullRequest(path: String, title: String, body: String, draft: Bool) async throws -> GitPullRequestResponse { try await codexClient.gitCreatePullRequest(path: path, title: title, body: body, draft: draft) }
    func gitPullRequestStatus(path: String) async throws -> GitPullRequestStatusResponse { try await codexClient.gitPullRequestStatus(path: path) }
    func transcribeVoice(filename: String, contentType: String, audioData: Data, language: String?) async throws -> VoiceTranscriptionResponse {
        try await codexClient.transcribeVoice(filename: filename, contentType: contentType, audioData: audioData, language: language)
    }

    func modelOptions(runtimeProvider: String) async throws -> [CodexAppServerModelOption] {
        let provider = CodexAppServerSessionRuntime.normalizedRuntimeProvider(runtimeProvider)
        if let native = bundle.nativeClient(for: provider) {
            guard try await bundle.nativeHarnessConfigured() else {
                throw CodexAppServerSessionRuntimeError.gatewayUnavailable
            }
            // modelCatalog 已经走完整的鉴权和上游链路，无需先以同一 RPC 再做健康探测。
            return try await native.modelOptions()
        }
        guard try await bundle.channelAvailable(runtimeProvider: provider) else {
            throw CodexAppServerSessionRuntimeError.gatewayUnavailable
        }
        return try await bundle.runtime(for: provider).modelOptions()
    }

    func modelOptions() async throws -> [CodexAppServerModelOption] {
        var options: [CodexAppServerModelOption] = []
        var firstError: Error?
        var hasAvailableRuntime = false
        // Codex 的模型列表也要先过 channel 判定：桥不健康时不能把它的失败当成整个菜单不可用。
        if try await bundle.channelAvailable(runtimeProvider: "codex") {
            hasAvailableRuntime = true
            do {
                options.append(contentsOf: try await bundle.codex.modelOptions())
            } catch {
                firstError = error
            }
        }
        let secondaryRuntimes = bundle.secondaryRuntimeEntries
        for secondary in secondaryRuntimes {
            do {
                let secondaryOptions: [CodexAppServerModelOption]
                if let native = bundle.nativeClient(for: secondary.provider) {
                    // 原生通道：Codex 上游不可用时依然能独立进入准备流程并给出模型目录。
                    guard try await bundle.nativeHarnessConfigured() else { continue }
                    secondaryOptions = try await native.modelOptions()
                } else {
                    guard let runtime = secondary.runtime else { continue }
                    // 与 runtimeChannelAvailable 一样走 bundle 的共享快照：Claude actor 自己的缓存
                    // 会错过 Codex 侧的失效信号，聚合目录就静默少了 Claude 这一半（#778）。
                    guard (try? await bundle.channelAvailable(runtimeProvider: secondary.provider)) == true else {
                        continue
                    }
                    secondaryOptions = try await runtime.modelOptions()
                }
                options.append(contentsOf: secondaryOptions)
                hasAvailableRuntime = true
            } catch {
                // 次要 Runtime 的模型列表失败不能拖垮 Codex 主路径。
                // config/channel metadata 会继续暴露 bridge 状态，菜单这里优先保持可用。
                print("\(secondary.provider) model/list unavailable: \(error.localizedDescription)")
                if firstError == nil { firstError = error }
            }
        }
        // 一个 Runtime 都不可用（连 Codex 基线通道都不通）才是真正的网关不可用。
        if options.isEmpty, let firstError { throw firstError }
        if !hasAvailableRuntime { throw CodexAppServerSessionRuntimeError.gatewayUnavailable }
        var seen: Set<String> = []
        return options.filter { option in
            let runtime = CodexAppServerSessionRuntime.normalizedRuntimeProvider(option.runtimeProvider)
            let key = [runtime, option.provider ?? "", option.model].joined(separator: "\u{1F}")
            guard !seen.contains(key) else { return false }
            seen.insert(key)
            return true
        }
    }

    func permissionProfiles(cwd: String) async throws -> [CodexAppServerPermissionProfileSummary] {
        guard try await bundle.channelAvailable(runtimeProvider: "codex") else {
            return []
        }
        return try await bundle.codex.permissionProfiles(cwd: cwd)
    }

    func claudeSlashCommands(cwd: String, sandboxMode: CodexAppServerSandboxMode, forceReload: Bool) async throws -> [ClaudeSlashCommand] {
        try await runtimeSlashCommands(runtimeProvider: "claude", cwd: cwd, sandboxMode: sandboxMode, forceReload: forceReload)
    }

    func runtimeSlashCommands(runtimeProvider: String, cwd: String, sandboxMode: CodexAppServerSandboxMode, forceReload: Bool) async throws -> [ClaudeSlashCommand] {
        guard bundle.nativeClient(for: runtimeProvider) == nil,
              try await bundle.channelAvailable(runtimeProvider: runtimeProvider) else {
            throw ClaudeSlashCommandCatalogError.unsupported
        }
        return try await bundle.runtime(for: runtimeProvider)
            .slashCommands(cwd: cwd, sandboxMode: sandboxMode, forceReload: forceReload)
    }

    func refreshRuntimeConfiguration() async throws {
        try await bundle.refreshConfiguration()
    }

    func runtimeChannelAvailable(runtimeProvider: String) async throws -> Bool {
        if let native = bundle.nativeClient(for: runtimeProvider) {
            guard try await bundle.nativeHarnessConfigured() else { return false }
            return try await native.channelAvailable()
        }
        // 非原生承接时必须走 bundle 的**共享**快照，而不是 Codex 自己的缓存：两个
        // Runtime 共用同一份 `/api-app-server/config`，任一 Runtime 断线、换代或 daemon
        // 重载都会让这份快照失效。`bundle.channelAvailable` 会比对两端的失效代次并重读，
        // 直接用 `bundle.codex.channelAvailable` 就会丢掉 Claude 那一侧的失效信号——
        // 表现为切换 Agent 后可用性仍停在旧配置（Codex 已可用却报不可用）。
        return try await bundle.channelAvailable(runtimeProvider: runtimeProvider)
    }

    func runtimeChannelDiagnostics() async -> [String: RuntimeChannelDiagnostic] {
        await bundle.channelDiagnostics()
    }

    func runtimeSupportsThreadGoals(runtimeProvider: String) async throws -> Bool {
        // 原生 Harness 不消费 goal 参数；app-server 通道读共享快照里的声明。
        guard bundle.nativeClient(for: runtimeProvider) == nil else { return false }
        return CodexAppServerSessionRuntime.supportsThreadGoals(
            runtimeProvider: runtimeProvider,
            in: try await bundle.currentConfiguration()
        )
    }

    func runtimeSupportsPreserveThreadPermissions(runtimeProvider: String) async throws -> Bool {
        guard bundle.nativeClient(for: runtimeProvider) == nil else { return false }
        return CodexAppServerSessionRuntime.supportsPreserveThreadPermissions(
            runtimeProvider: runtimeProvider,
            in: try await bundle.currentConfiguration()
        )
    }

    func runtimeSupportsTurnSteer(runtimeProvider: String) async throws -> Bool {
        // 原生 Harness 不支持 turn/steer；app-server 通道读共享快照里的声明（#1172）。
        guard bundle.nativeClient(for: runtimeProvider) == nil else { return false }
        return CodexAppServerSessionRuntime.supportsTurnSteer(
            runtimeProvider: runtimeProvider,
            in: try await bundle.currentConfiguration()
        )
    }

    func runtimeSupportsAgyDuplicate() async throws -> Bool {
        try await RuntimeFeatureSupport.agyDuplicateAvailable(in: bundle.currentConfiguration())
    }

    func sessions(projectID: String?, cursor: String?, limit: Int?) async throws -> [AgentSession] {
        try await sessionsPage(projectID: projectID, cursor: cursor, limit: limit).sessions
    }

    func sessionsPage(projectID: String?, cursor: String?, limit: Int?) async throws -> SessionsPage {
        try await sessionsPage(
            projectID: projectID,
            runtimeProvider: "codex",
            cursor: cursor,
            limit: limit,
            consistency: .fastIndexed
        )
    }

    func sessionsPage(projectID: String?, cursor: String?, limit: Int?, consistency: SessionListConsistency) async throws -> SessionsPage {
        try await sessionsPage(
            projectID: projectID,
            runtimeProvider: "codex",
            cursor: cursor,
            limit: limit,
            consistency: consistency
        )
    }

    func sessionsPage(
        projectID: String?,
        runtimeProvider: String,
        cursor: String?,
        limit: Int?,
        consistency: SessionListConsistency
    ) async throws -> SessionsPage {
        // 原生通道承接的 runtime 直接走原生客户端，不经 Codex wire。
        if let native = bundle.nativeClient(for: runtimeProvider) {
            let page = try await native.sessionsPage(
                projectID: projectID,
                cursor: cursor,
                limit: limit,
                consistency: consistency
            )
            bundle.routes.remember(page.sessions)
            return page
        }
        let page = try await bundle.runtime(for: runtimeProvider).sessionsPage(
            projectID: projectID,
            cursor: cursor,
            limit: limit,
            consistency: consistency
        )
        bundle.routes.remember(page.sessions)
        return page
    }

    func sessionsPage(workspace: AgentWorkspace, cursor: String?, limit: Int?) async throws -> SessionsPage {
        try await sessionsPage(
            workspace: workspace,
            runtimeProvider: "codex",
            cursor: cursor,
            limit: limit,
            consistency: .fastIndexed
        )
    }

    func sessionsPage(workspace: AgentWorkspace, cursor: String?, limit: Int?, consistency: SessionListConsistency) async throws -> SessionsPage {
        try await sessionsPage(
            workspace: workspace,
            runtimeProvider: "codex",
            cursor: cursor,
            limit: limit,
            consistency: consistency
        )
    }

    func sessionsPage(
        workspace: AgentWorkspace,
        runtimeProvider: String,
        cursor: String?,
        limit: Int?,
        consistency: SessionListConsistency
    ) async throws -> SessionsPage {
        if let native = bundle.nativeClient(for: runtimeProvider) {
            guard try await bundle.nativeHarnessConfigured() else {
                throw HarnessNativeUnavailableError.directoryNotConfigured
            }
            let page = try await native.sessionsPage(
                workspace: workspace,
                cursor: cursor,
                limit: limit,
                consistency: consistency
            )
            bundle.routes.remember(page.sessions)
            return page
        }
        let page = try await bundle.runtime(for: runtimeProvider).sessionsPage(
            workspace: workspace,
            cursor: cursor,
            limit: limit,
            consistency: consistency
        )
        bundle.routes.remember(page.sessions)
        return page
    }

    func controlledGlobalSessionsPage(cursor: String?, limit: Int?) async throws -> SessionsPage {
        try await controlledGlobalSessionsPage(runtimeProvider: "codex", cursor: cursor, limit: limit)
    }

    /// 受控全局发现按 runtime 分头遍历：两条 opaque cursor 流各自独立推进，
    /// 从不交织成一条，调用方把两趟结果并进同一份 canonical sessions。
    /// 这样既让 Claude 会话在「会话」tab 可见，也不引入跨 Runtime 排序状态机。
    func controlledGlobalSessionsPage(
        runtimeProvider: String,
        cursor: String?,
        limit: Int?
    ) async throws -> SessionsPage {
        if let native = bundle.nativeClient(for: runtimeProvider) {
            guard try await bundle.nativeHarnessConfigured() else {
                throw HarnessNativeUnavailableError.directoryNotConfigured
            }
            let page = try await native.controlledGlobalSessionsPage(cursor: cursor, limit: limit)
            bundle.routes.remember(page.sessions)
            return page
        }
        let page = try await bundle.runtime(for: runtimeProvider)
            .controlledGlobalSessionsPage(cursor: cursor, limit: limit)
        bundle.routes.remember(page.sessions)
        return page
    }

    /// 搜索的分页由 Codex 的 thread/search 独占驱动：只有首页会额外查询其他 Runtime，
    /// 并把结果拼在后面。Claude 没有 thread/search，它走 thread/list + searchTerm；
    /// DeepSeek 由原生通道的 `session/search` 承接。这样不需要把多条游标流编进一个复合
    /// cursor（那会重新引入跨 Runtime 的分页状态机）。
    ///
    /// 代价说明：次要 Runtime 的搜索结果限于首页 limit 条。搜索场景下用户通常继续收窄
    /// 关键词而不是翻页；真出现「Claude 结果翻不动」再升级为按 runtime 分段。
    func searchSessions(query: String, cursor: String?, limit: Int?) async throws -> ThreadSearchPage {
        // 带游标时只有 Codex 的 cursor 流能续读，直接把请求透传过去。
        if cursor != nil {
            let page = try await codexClient.searchSessions(query: query, cursor: cursor, limit: limit)
            bundle.routes.remember(page.sessions)
            return page
        }

        // 首页各 runtime 独立失败；Codex 的搜索故障不能阻断仍可用的 Harness。
        // 游标仍只归 Codex 所有，不把失败通道的游标伪装成另一条分页流。
        var codexPage: ThreadSearchPage?
        var pages: [ThreadSearchPage] = []
        var unavailable: [String] = []
        var firstError: Error?
        do {
            let page = try await codexClient.searchSessions(query: query, cursor: nil, limit: limit)
            codexPage = page
            pages.append(page)
        } catch {
            try Task.checkCancellation()
            firstError = error
            unavailable.append("codex")
        }
        let secondaryRuntimes = bundle.secondaryRuntimeEntries
        for (provider, runtime) in secondaryRuntimes {
            try Task.checkCancellation()
            do {
                let page: ThreadSearchPage
                if let native = bundle.nativeClient(for: provider) {
                    // 原生通道与 Codex wire 完全无关：它失败只把自己记成 unavailable。
                    guard try await runtimeChannelAvailable(runtimeProvider: provider) else { continue }
                    page = try await native.searchSessions(query: query, cursor: nil, limit: limit)
                } else {
                    guard let runtime else { continue }
                    guard try await runtime.channelAvailable(runtimeProvider: provider) else { continue }
                    page = RuntimeFeatureSupport.usesGlobalThreadListSearch(for: provider)
                        ? try await runtime.globalThreadListSearchPage(query: query, limit: limit)
                        : try await runtime.searchSessions(query: query, cursor: nil, limit: limit)
                }
                pages.append(page)
            } catch {
                try Task.checkCancellation()
                if firstError == nil { firstError = error }
                unavailable.append(provider)
            }
        }
        if pages.isEmpty, let firstError { throw firstError }
        var merged: [ThreadSearchResult] = []
        var existingIDs: Set<SessionID> = []
        var unavailableProviders = Set(unavailable)
        for page in pages {
            bundle.routes.remember(page.sessions)
            merged.append(contentsOf: page.results.filter { existingIDs.insert($0.session.id).inserted })
            unavailable.append(contentsOf: page.unavailableRuntimeProviders.filter { unavailableProviders.insert($0).inserted })
        }
        return ThreadSearchPage(
            results: merged,
            nextCursor: codexPage?.nextCursor,
            backwardsCursor: codexPage?.backwardsCursor,
            unavailableRuntimeProviders: unavailable
        )
    }

    func session(id: String, afterSeq: EventSequence?) async throws -> SessionResponse {
        if let native = bundle.nativeClient(forSessionID: id) {
            let response = try await native.session(id: id, afterSeq: afterSeq)
            bundle.routes.remember(response.session)
            return response
        }
        let response = try await bundle.runtime(forSessionID: id).session(id: id, afterSeq: afterSeq)
        bundle.routes.remember(response.session)
        return response
    }

    /// 空值不覆盖已有路由；显式未知值保留到路由表并在使用时安全失败，不能误投到 Codex。
    func rememberRuntimeRoute(_ runtimeProvider: String?, forSessionID sessionID: SessionID) {
        guard let raw = runtimeProvider?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return
        }
        let normalized = CodexAppServerSessionRuntime.normalizedRuntimeProvider(raw)
        bundle.routes.remember(normalized, for: sessionID)
    }

    func rememberedRuntimeRoute(forSessionID sessionID: SessionID) -> String? {
        bundle.routes.runtimeProvider(for: sessionID)
    }

    func refreshRateLimit(sessionID: String?) async throws -> RateLimitSummary? {
        // 走 runtimeChannelAvailable 而不是 bundle.channelAvailable：前者认识原生 Harness
        // 通道，DeepSeek 由原生承接时不会被 config.channels 里没有的条目挡掉。
        let runtimeProvider = sessionID.flatMap { bundle.routes.runtimeProvider(for: $0) } ?? "codex"
        guard try await runtimeChannelAvailable(runtimeProvider: runtimeProvider) else {
            return nil
        }
        return try await bundle.runtime(for: runtimeProvider).refreshRateLimit()
    }

    func refreshRateLimit(runtimeProvider: String) async throws -> RateLimitSummary? {
        guard try await runtimeChannelAvailable(runtimeProvider: runtimeProvider) else {
            return nil
        }
        return try await bundle.runtime(for: runtimeProvider).refreshRateLimit()
    }

    func refreshAccountTokenUsage() async throws -> AccountTokenUsageFetch {
        // Token 活动来自 ChatGPT 账号，只允许走 Codex channel。
        guard try await bundle.channelAvailable(runtimeProvider: "codex") else {
            return .unsupported
        }
        return await bundle.codex.refreshAccountTokenUsage()
    }

    func refreshAccountTokenUsage(forceRefresh: Bool) async throws -> AccountTokenUsageFetch {
        // Token 活动来自 ChatGPT 账号，只允许走 Codex channel。
        guard try await bundle.channelAvailable(runtimeProvider: "codex") else {
            return .unsupported
        }
        return await bundle.codex.refreshAccountTokenUsage(forceRefresh: forceRefresh)
    }

    func threadGoal(threadID: String) async throws -> ThreadGoal? {
        try await bundle.runtime(forSessionID: threadID).threadGoal(threadID: threadID)
    }

    func updateThreadPermissions(threadID: String, options: CodexAppServerTurnOptions) async throws {
        try await bundle.runtime(forSessionID: threadID).updateThreadPermissions(threadID: threadID, options: options)
    }

    func setThreadGoal(threadID: String, objective: String?, status: ThreadGoalStatus?, tokenBudget: Int64?) async throws -> ThreadGoal {
        try await bundle.runtime(forSessionID: threadID).setThreadGoal(threadID: threadID, objective: objective, status: status, tokenBudget: tokenBudget)
    }

    func clearThreadGoal(threadID: String) async throws {
        try await bundle.runtime(forSessionID: threadID).clearThreadGoal(threadID: threadID)
    }

    func createSession(_ payload: CreateSessionRequest) async throws -> CreateSessionResponse {
        if let native = bundle.nativeClient(for: payload.turnOptions.runtimeProvider) {
            guard let cwd = payload.projectPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !cwd.isEmpty else {
                throw HarnessNativeUnavailableError.unsupported(operation: "session/create without cwd")
            }
            let resumedID = payload.resumeID.trimmingCharacters(in: .whitespacesAndNewlines)
            let created: HarnessCreatedSession
            if resumedID.isEmpty {
                created = try await native.createSession(cwd: cwd, sessionID: nil)
            } else {
                // Harness 会话本身可继续使用；历史“继续”不能再创建一个同内容的新会话。
                created = HarnessCreatedSession(sessionID: resumedID, agentPreset: nil)
            }
            let selection = payload.turnOptions.harnessModelSelection
            if let selection {
                try await native.selectModel(
                    sessionID: created.sessionID,
                    provider: selection.provider,
                    model: selection.model,
                    reasoningEffort: selection.reasoningEffort?.rawValue
                )
            }
            let session = AgentSession(
                id: created.sessionID,
                projectID: payload.projectID,
                project: payload.projectName ?? "",
                dir: cwd,
                title: payload.prompt,
                status: "running",
                source: AppServerRuntimeBundle.nativeRuntimeProvider,
                runtimeProvider: AppServerRuntimeBundle.nativeRuntimeProvider,
                harnessModelSelection: selection,
                // 刚创建或续聊后的会话也必须保留原生 ID，下一轮历史输入才能继续同一个会话。
                resumeID: created.sessionID,
                createdAt: nil,
                updatedAt: nil
            )
            bundle.routes.remember(session)
            return CreateSessionResponse(
                session: session,
                wsURL: "",
                requiresQueuedInitialInput: !payload.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )
        }
        let runtime = try bundle.runtime(for: payload.turnOptions.runtimeProvider)
        let response = try await runtime.createSession(payload)
        bundle.routes.remember(response.session)
        return response
    }

    func forkSession(
        threadID: String,
        workspace: AgentWorkspace,
        reason: AgentSessionForkReason,
        lastTurnID: TurnID? = nil
    ) async throws -> AgentSession {
        let session = try await bundle.runtime(forSessionID: threadID).forkSession(
            threadID: threadID,
            workspace: workspace,
            reason: reason,
            lastTurnID: lastTurnID
        )
        bundle.routes.remember(session)
        return session
    }

    func stopSession(id: String) async throws {
        if let native = bundle.nativeClient(forSessionID: id) {
            try await native.cancelSession(sessionID: id)
            return
        }
        // 远端目标已消失时收敛运行态（#517）。原生路径不适用：Harness 只有 session 级
        // cancel，没有可对账的 turn 身份，撤不了这个「目标已不存在」的分支。
        try await bundle.runtime(forSessionID: id).stopSessionRecoveringStaleTarget(id: id)
    }

    func setSessionArchived(id: String, archived: Bool) async throws {
        try await bundle.runtime(forSessionID: id).setSessionArchived(id: id, archived: archived)
        if archived {
            bundle.routes.remove(sessionID: id)
        }
    }

    func setThreadName(threadID: String, name: String) async throws {
        try await bundle.runtime(forSessionID: threadID).setThreadName(threadID: threadID, name: name)
    }

    func compactThread(threadID: String) async throws {
        try await bundle.runtime(forSessionID: threadID).compactThread(threadID: threadID)
    }

    func takeOverThread(threadID: String) async throws -> CodexAppServerThreadTakeoverResult {
        try await bundle.runtime(forSessionID: threadID).takeOverThread(sessionID: threadID)
    }

    func sessionSupportsThreadTakeover(sessionID: String) async throws -> Bool {
        try await bundle.runtime(forSessionID: sessionID).supportsThreadTakeover()
    }

    func unsubscribeThread(threadID: String) async throws -> CodexAppServerThreadUnsubscribeStatus? {
        try await bundle.runtime(forSessionID: threadID).unsubscribeThread(threadID: threadID)
    }

    func startReview(
        threadID: String,
        target: CodexAppServerReviewTarget,
        delivery: CodexAppServerReviewDelivery? = nil
    ) async throws -> CodexAppServerReviewStartResult {
        try await bundle.runtime(forSessionID: threadID).startReview(
            threadID: threadID,
            target: target,
            delivery: delivery
        )
    }

    func messages(sessionID: String, before: String?, limit: Int?) async throws -> [CodexHistoryMessage] {
        try await messagesPage(sessionID: sessionID, before: before, limit: limit).messages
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
        // 原生会话走 `session/page`：它的 throughSeq 只能取自本次 follow 的 snapshot，
        // 因此不能落到 Codex actor（那会 `routedNatively` 抛错，用户完全看不到历史）。
        if let native = bundle.nativeClient(forSessionID: sessionID) {
            return try await native.messagesPage(
                sessionID: sessionID,
                before: before,
                limit: limit,
                loadMode: loadMode
            )
        }
        return try await bundle.runtime(forSessionID: sessionID).messagesPage(
            sessionID: sessionID,
            before: before,
            limit: limit,
            loadMode: loadMode
        )
    }

    func historyTurnItemsPage(
        sessionID: String,
        continuation: HistoryTurnItemsContinuation
    ) async throws -> HistoryTurnItemsPage {
        if let native = bundle.nativeClient(forSessionID: sessionID) {
            return try await native.historyTurnItemsPage(
                sessionID: sessionID,
                continuation: continuation
            )
        }
        return try await bundle.runtime(forSessionID: sessionID).historyTurnItemsPage(
            sessionID: sessionID,
            continuation: continuation
        )
    }

    func latestTurnHistoryPage(sessionID: String) async throws -> HistoryMessagesPage? {
        if let native = bundle.nativeClient(forSessionID: sessionID) {
            return try await native.latestTurnHistoryPage(sessionID: sessionID)
        }
        return try await bundle.runtime(forSessionID: sessionID).latestTurnHistoryPage(sessionID: sessionID)
    }

}

/// 已经离开页面的 Codex thread 会退订。在读取恢复首屏前先重新监听，
/// 读取期间的事件暂存到同一订阅，等页面采用快照后再确定回放边界。
protocol HistoryRecoverySocket: SessionWebSocketClient {
    func prepareForRecovery(sessionID: SessionID) async throws
}

protocol SubagentApprovalSocket: SessionWebSocketClient {
    func sendSubagentApproval(
        parent: SessionID, ticket: SubagentApproval, decision: String,
        onFailure: @escaping @MainActor (String) -> Void
    ) -> Bool
}

final class MultiRuntimeSessionWebSocketClient: HistoryRecoverySocket, SubagentApprovalSocket {
    private var preparedClient: (sessionID: SessionID, client: CodexAppServerSessionWebSocketClient)?

    func prepareForRecovery(sessionID: SessionID) async throws {
        guard bundle.nativeClient(forSessionID: sessionID) == nil else { return }
        let client = try CodexAppServerSessionWebSocketClient(runtime: bundle.runtime(forSessionID: sessionID))
        try await client.prepareForRecovery(sessionID: sessionID)
        preparedClient = (sessionID, client)
    }

    var onWillReplayEvents: (@MainActor () -> Void)?
    var onEvent: (@MainActor (AgentEvent) -> Void)?
    var onStatus: ((WebSocketStatus) -> Void)?
    var onSendAccepted: ((ClientMessageID?) -> Void)?
    var onSendFailure: ((ClientMessageID?, String) -> Void)?
    var onTurnSendOutcome: ((ClientMessageID?, TurnSendOutcome) -> Void)?
    var onGuidanceFallbackToTurnStart: ((ClientMessageID?) -> Void)?
    var onApprovalDecisionFailure: ((String, String) -> Void)?
    var onUserInputResponseFailure: ((String, String, Bool) -> Void)?
    var onControlFailure: ((ControlCommandFailure) -> Void)?

    private let bundle: AppServerRuntimeBundle
    /// 面向既有协议而不是具体 Codex 类型：原生 Harness 事件客户端可以并列接入。
    private var activeClient: (any SessionWebSocketClient)?
    /// 只约束页面观察；已提交命令仍由原有结果回调完成对账。
    private var observationGeneration: UInt64 = 0

    init(bundle: AppServerRuntimeBundle) {
        self.bundle = bundle
    }

    func connect(sessionID: SessionID) {
        connect(sessionID: sessionID, replayBufferedEvents: true)
    }

    func connect(sessionID: SessionID, replayBufferedEvents: Bool) {
        connect(sessionID: sessionID, replayBufferedEvents: replayBufferedEvents, afterSequence: nil)
    }

    func connect(sessionID: SessionID, replayBufferedEvents: Bool, afterSequence: EventSequence?) {
        connect(sessionID: sessionID, replayBufferedEvents: replayBufferedEvents, afterSequence: afterSequence, historyReplayBoundary: nil)
    }

    func connect(sessionID: SessionID, replayBufferedEvents: Bool, afterSequence: EventSequence?, historyReplayBoundary: HistoryReplayBoundary?) {
        // 先让旧观察失效，再断开它。disconnect 与已排队的读回调都不能改写新页面。
        observationGeneration &+= 1
        let generation = observationGeneration
        let client: any SessionWebSocketClient
        if let preparedClient, preparedClient.sessionID == sessionID {
            client = preparedClient.client
        } else if let native = bundle.nativeClient(forSessionID: sessionID) {
            client = native.makeEventClient(sessionID: sessionID)
        } else {
            let runtime: CodexAppServerSessionRuntime
            do {
                runtime = try bundle.runtime(forSessionID: sessionID)
            } catch {
                activeClient?.disconnect()
                activeClient = nil
                onStatus?(.appServerFailure(error))
                return
            }
            client = CodexAppServerSessionWebSocketClient(runtime: runtime)
        }
        preparedClient = nil
        // “单活”边界是当前 Mac，而不是 Runtime provider。同一台 Mac 上当前会话与后台
        // 排队会话可能分别属于 Codex/Claude；两者各复用一条共享连接，不能互相退役。
        // 切换 Mac、进入后台或凭据失效时仍由 AppServerRuntimeBundle 整体关闭。
        activeClient?.disconnect()
        activeClient = client
        wireHandlers(to: client, generation: generation)
        client.connect(
            sessionID: sessionID,
            replayBufferedEvents: replayBufferedEvents,
            afterSequence: afterSequence,
            historyReplayBoundary: historyReplayBoundary
        )
    }

    func disconnect() {
        preparedClient = nil
        observationGeneration &+= 1
        let previous = activeClient
        activeClient = nil
        previous?.disconnect()
        if previous != nil { onStatus?(.disconnected) }
    }

    @discardableResult
    func sendInput(_ text: String, clientMessageID: ClientMessageID?) -> Bool {
        activeClient?.sendInput(text, clientMessageID: clientMessageID) ?? false
    }

    @discardableResult
    func sendTurn(_ payload: CodexAppServerTurnPayload, clientMessageID: ClientMessageID?) -> Bool {
        activeClient?.sendTurn(payload, clientMessageID: clientMessageID) ?? false
    }

    @discardableResult
    func sendGuidance(_ payload: CodexAppServerTurnPayload, clientMessageID: ClientMessageID?, expectedTurnID: TurnID) -> Bool {
        guard let activeClient else {
            return false
        }
        // guidance 已提交后可能随页面切换释放 wrapper。把本次 generation 的结果处理器
        // 直接交给底层 Task，避免弱转发链随 wrapper 消失，同时保留 Store 自己的 host/generation 校验。
        // 这条 Codex 专用的结果所有权路径必须保留，不能因为改成协议类型而丢掉。
        if let codexClient = activeClient as? CodexAppServerSessionWebSocketClient {
            return codexClient.sendGuidance(
                payload,
                clientMessageID: clientMessageID,
                expectedTurnID: expectedTurnID,
                acceptedHandler: onSendAccepted,
                failureHandler: onSendFailure,
                outcomeHandler: onTurnSendOutcome,
                fallbackHandler: onGuidanceFallbackToTurnStart
            )
        }
        // Harness 不支持 guidance：显式拒绝，不把它当普通 prompt 发出去。
        onSendFailure?(
            clientMessageID,
            HarnessNativeUnavailableError.unsupported(operation: "guidance").localizedDescription
        )
        return false
    }

    @discardableResult
    func sendCtrlC(expectedTurnID: TurnID) -> Bool {
        activeClient?.sendCtrlC(expectedTurnID: expectedTurnID) ?? false
    }

    @discardableResult
    func sendApprovalDecision(approvalID: String, decision: String, message: String?) -> Bool {
        activeClient?.sendApprovalDecision(approvalID: approvalID, decision: decision, message: message) ?? false
    }

    @discardableResult
    func sendUserInputResponse(requestID: String, answers: [String: [String]]) -> Bool {
        activeClient?.sendUserInputResponse(requestID: requestID, answers: answers) ?? false
    }

    func cancelUserInput(requestID: String) -> Bool {
        activeClient?.cancelUserInput(requestID: requestID) ?? false
    }

    func acknowledgeAppliedEvent(_ event: AgentEvent) {
        activeClient?.acknowledgeAppliedEvent(event)
    }

    private func wireHandlers(to client: any SessionWebSocketClient, generation: UInt64) {
        client.onWillReplayEvents = { [weak self] in
            guard let self, self.observationGeneration == generation else { return }
            self.onWillReplayEvents?()
        }
        client.onStatus = { [weak self] status in
            guard let self, self.observationGeneration == generation else { return }
            self.onStatus?(status)
        }
        client.onEvent = { [weak self] event in
            guard let self, self.observationGeneration == generation else { return }
            // 路由表与 UI 共用同一观察边界，旧回调不能先污染路由再被 UI 丢弃。
            self.rememberRoute(from: event)
            self.onEvent?(event)
        }
        client.onSendAccepted = { [weak self] clientMessageID in
            self?.onSendAccepted?(clientMessageID)
        }
        client.onSendFailure = { [weak self] clientMessageID, message in
            self?.onSendFailure?(clientMessageID, message)
        }
        client.onTurnSendOutcome = { [weak self] clientMessageID, outcome in
            self?.onTurnSendOutcome?(clientMessageID, outcome)
        }
        client.onGuidanceFallbackToTurnStart = { [weak self] clientMessageID in
            self?.onGuidanceFallbackToTurnStart?(clientMessageID)
        }
        client.onApprovalDecisionFailure = { [weak self] approvalID, message in
            self?.onApprovalDecisionFailure?(approvalID, message)
        }
        client.onUserInputResponseFailure = { [weak self] requestID, message, expired in
            self?.onUserInputResponseFailure?(requestID, message, expired)
        }
        client.onControlFailure = { [weak self] failure in
            self?.onControlFailure?(failure)
        }
    }

    private func rememberRoute(from event: AgentEvent) {
        guard event.partialSession == nil else { return }
        switch event {
        case .session(let session):
            bundle.routes.remember(session)
        case .sessionRow(let row, _):
            bundle.routes.remember(runtimeProvider: row.runtimeProvider, source: row.source, for: row.id)
            bundle.routes.remember(cwd: row.projectPath, for: row.id)
        default:
            break
        }
    }
}

final class CodexAppServerSessionWebSocketClient: HistoryRecoverySocket, SubagentApprovalSocket {
    private var preparedAttachment: CodexAppServerDeferredEventAttachment?

    func prepareForRecovery(sessionID: SessionID) async throws {
        let attachment = await runtime.attachEventsDeferringStateReplay(sessionID: sessionID)
        try await runtime.connectForEvents(sessionID: sessionID)
        try Task.checkCancellation()
        self.sessionID = sessionID
        preparedAttachment = attachment
    }

    var onWillReplayEvents: (@MainActor () -> Void)?
    private(set) var turnDeliveryMode: TurnDeliveryMode = .direct
    var onEvent: (@MainActor (AgentEvent) -> Void)?
    var onStatus: ((WebSocketStatus) -> Void)?
    var onSendAccepted: ((ClientMessageID?) -> Void)?
    var onSendFailure: ((ClientMessageID?, String) -> Void)?
    var onTurnSendOutcome: ((ClientMessageID?, TurnSendOutcome) -> Void)?
    var onGuidanceFallbackToTurnStart: ((ClientMessageID?) -> Void)?
    var onApprovalDecisionFailure: ((String, String) -> Void)?
    var onUserInputResponseFailure: ((String, String, Bool) -> Void)?
    var onControlFailure: ((ControlCommandFailure) -> Void)?

    private let runtime: CodexAppServerSessionRuntime
    private var sessionID: SessionID?
    private var eventPumpTask: Task<Void, Never>?

    init(runtime: CodexAppServerSessionRuntime) {
        self.runtime = runtime
    }

    func connect(sessionID threadID: SessionID) {
        connect(sessionID: threadID, replayBufferedEvents: true)
    }

    func connect(sessionID threadID: SessionID, replayBufferedEvents: Bool) {
        connect(sessionID: threadID, replayBufferedEvents: replayBufferedEvents, afterSequence: nil, historyReplayBoundary: nil)
    }

    func connect(sessionID threadID: SessionID, replayBufferedEvents: Bool, afterSequence: EventSequence?, historyReplayBoundary: HistoryReplayBoundary?) {
        let prepared = sessionID == threadID ? preparedAttachment : nil
        preparedAttachment = nil
        sessionID = threadID
        onStatus?(.connecting)
        eventPumpTask?.cancel()
        let statusHandler = onStatus
        let willReplay = onWillReplayEvents
        let eventHandler = onEvent
        let replayPolicy: CodexAppServerBufferedEventReplayPolicy = replayBufferedEvents ? .all : .stateOnly
        eventPumpTask = Task { [runtime] in
            guard !Task.isCancelled else { return }
            let deferredAttachment: CodexAppServerDeferredEventAttachment?
            let events: CodexAppServerEventStream
            let needsConnection: Bool
            if let prepared, await runtime.isDeferredStateReplay(sessionID: threadID, token: prepared.token) {
                needsConnection = false
                deferredAttachment = prepared
                events = prepared.events
            } else if replayPolicy == .stateOnly {
                needsConnection = true
                let attachment = await runtime.attachEventsDeferringStateReplay(sessionID: threadID, historyReplayBoundary: historyReplayBoundary)
                deferredAttachment = attachment
                events = attachment.events
            } else {
                needsConnection = true
                deferredAttachment = nil
                events = await runtime.attachEvents(sessionID: threadID, replayPolicy: replayPolicy)
            }
            defer {
                // Task 可能在等待 MainActor 时被取消；显式释放订阅，避免 runtime 长期保留邮箱。
                events.cancel()
            }
            do {
                try Task.checkCancellation()
                if needsConnection {
                    try await runtime.connectForEvents(sessionID: threadID)
                }
                guard !Task.isCancelled else {
                    return
                }
                if let deferredAttachment {
                    await runtime.completeDeferredStateReplay(
                        sessionID: threadID,
                        token: deferredAttachment.token,
                        replayPolicy: replayPolicy,
                        historyReplayBoundary: needsConnection ? nil : historyReplayBoundary
                    )
                }
                guard !Task.isCancelled else {
                    return
                }
                // 切回会话时，把积压和 resume 期间的事件放入同一批。逐条跨 MainActor
                // 会让一次恢复跨过多个 UI 刷新周期，已结束的中间步骤会被当成实时进展。
                let openingEvents = events.takeOpeningEvents()
                await MainActor.run {
                    guard !Task.isCancelled else { return }
                    statusHandler?(.connected)
                    if openingEvents.count > 1 { willReplay?() }
                    for event in openingEvents {
                        eventHandler?(event)
                    }
                }
                for await event in events {
                    guard !Task.isCancelled else {
                        return
                    }
                    await MainActor.run {
                        eventHandler?(event)
                    }
                }
                guard !Task.isCancelled else {
                    return
                }
                await MainActor.run {
                    statusHandler?(.disconnected)
                }
            } catch {
                guard !Task.isCancelled else {
                    return
                }
                await MainActor.run {
                    if isCredentialInvalidatingError(error) {
                        statusHandler?(.terminated(.credentialsInvalid))
                    } else {
                        statusHandler?(.appServerFailure(error))
                    }
                }
            }
        }
    }

    func disconnect() {
        preparedAttachment = nil
        eventPumpTask?.cancel()
        eventPumpTask = nil
        onStatus?(.disconnected)
    }

    @discardableResult
    func sendInput(_ text: String, clientMessageID: ClientMessageID?) -> Bool {
        var prompt = text
        if prompt.hasSuffix("\r") {
            prompt.removeLast()
        }
        return sendTurn(CodexAppServerTurnPayload(prompt: prompt), clientMessageID: clientMessageID)
    }

    @discardableResult
    func sendTurn(_ payload: CodexAppServerTurnPayload, clientMessageID: ClientMessageID?) -> Bool {
        guard let sessionID else {
            onSendFailure?(clientMessageID, L10n.text("ui.direct_websocket_not_connected"))
            return false
        }
        guard !payload.isEmpty else {
            return true
        }
        let acceptedHandler = onSendAccepted
        let failureHandler = onSendFailure
        let outcomeHandler = onTurnSendOutcome
        Task { [runtime] in
            do {
                // 输入框按 Desktop 使用本地排队和 turn/start；每条新回合自带权限。
                // thread/queue/add 只供独立任务工具向服务端队列提交消息。
                let startOutcome = try await runtime.startTurnOutcome(
                    sessionID: sessionID,
                    payload: payload,
                    clientMessageID: clientMessageID
                )
                await MainActor.run {
                    if let outcomeHandler {
                        outcomeHandler(clientMessageID, Self.turnSendOutcome(for: startOutcome))
                    } else {
                        acceptedHandler?(clientMessageID)
                    }
                }
            } catch {
                await MainActor.run {
                    if let outcomeHandler {
                        outcomeHandler(clientMessageID, Self.turnSendOutcome(for: error))
                    } else {
                        failureHandler?(clientMessageID, error.localizedDescription)
                    }
                }
            }
        }
        return true
    }

    func acknowledgeAppliedEvent(_ event: AgentEvent) {
        guard let metadata = Self.metadata(for: event),
              let sequence = metadata.replayBoundarySequence else {
            return
        }
        Task { [runtime] in
            await runtime.acknowledgeAppliedReplayBoundary(
                sequence,
                epoch: metadata.replayCursorEpoch
            )
        }
    }

    static func turnSendOutcome(
        for startOutcome: CodexAppServerTurnStartOutcome
    ) -> TurnSendOutcome {
        switch startOutcome {
        case .active(let turnID):
            return .accepted(turnID: turnID)
        case .terminal(let turnID):
            return .acceptedTerminal(turnID: turnID)
        case .superseded(let turnID, let activeTurnID):
            return .acceptedSuperseded(
                turnID: turnID,
                activeTurnID: activeTurnID
            )
        case .threadClosed(let turnID):
            return .acceptedThreadClosed(turnID: turnID)
        }
    }

    static func turnSendOutcome(for error: Error) -> TurnSendOutcome {
        if case CodexAppServerSessionRuntimeError.activeTurnConflict(_, let activeTurnID) = error {
            return .activeTurnConflict(
                activeTurnID: activeTurnID,
                message: error.localizedDescription
            )
        }
        if case CodexAppServerConnectionError.appServer(let appError) = error {
            if let activeTurnID = CodexAppServerSessionRuntime.activeTurnIDFromConflict(error) {
                return .activeTurnConflict(
                    activeTurnID: activeTurnID,
                    message: error.localizedDescription
                )
            }
            let wasExplicitlyRejected = appError.data?.objectValue?["accepted"]?.boolValue == false
            // -32602 表示请求参数在执行前即被拒绝；-32080 表示本机 gateway 策略在转发到上游前即阻断
            // （如方法未放行、工作区未授权或会话只读），确定未到达上游；-32603 等内部错误可能发生在
            // bridge 已接受并启动 turn 之后，不能允许自动重试制造重复消息。
            if wasExplicitlyRejected || appError.code == -32602 || appError.code == -32080 {
                return .rejected(message: error.localizedDescription)
            }
            return .uncertain(message: error.localizedDescription)
        }
        if error is CodexAppServerRequestBuilderError
            || error is CodexAppServerSessionRuntimeError
            || error is AgentAPIError {
            return .rejected(message: error.localizedDescription)
        }
        return .uncertain(message: error.localizedDescription)
    }

    private static func metadata(for event: AgentEvent) -> AgentEventMetadata? {
        switch event {
        case .session, .piBranchChanged, .unknown:
            return nil
        case .sessionRow(_, let metadata),
             .sessionStatus(_, let metadata),
             .sessionContext(_, let metadata),
             .permissionProfileUpdated(_, let metadata),
             .collaborationModeUpdated(_, let metadata),
             .goalUpdated(_, let metadata),
             .goalCleared(let metadata),
             .promptSuggestion(_, let metadata),
             .turnStarted(let metadata),
             .assistantDelta(_, let metadata),
             .messageCompleted(_, let metadata),
             .processItemCompleted(_, _, let metadata),
             .logDelta(_, let metadata),
             .diffUpdated(_, let metadata),
             .approvalRequest(_, let metadata),
             .approvalResolved(let metadata),
             .userInputRequest(_, let metadata),
             .userInputResolved(let metadata, _),
             .turnCompleted(let metadata),
             .warning(_, let metadata),
             .error(_, let metadata):
            return metadata
        }
    }

    @discardableResult
    func sendGuidance(_ payload: CodexAppServerTurnPayload, clientMessageID: ClientMessageID?, expectedTurnID: TurnID) -> Bool {
        sendGuidance(
            payload,
            clientMessageID: clientMessageID,
            expectedTurnID: expectedTurnID,
            acceptedHandler: onSendAccepted,
            failureHandler: onSendFailure,
            outcomeHandler: onTurnSendOutcome,
            fallbackHandler: onGuidanceFallbackToTurnStart
        )
    }

    @discardableResult
    fileprivate func sendGuidance(
        _ payload: CodexAppServerTurnPayload,
        clientMessageID: ClientMessageID?,
        expectedTurnID: TurnID,
        acceptedHandler: ((ClientMessageID?) -> Void)?,
        failureHandler: ((ClientMessageID?, String) -> Void)?,
        outcomeHandler: ((ClientMessageID?, TurnSendOutcome) -> Void)?,
        fallbackHandler: ((ClientMessageID?) -> Void)?
    ) -> Bool {
        guard let sessionID else {
            failureHandler?(clientMessageID, L10n.text("ui.direct_websocket_not_connected"))
            return false
        }
        guard !payload.isEmpty else {
            return true
        }
        Task { [runtime, sessionID] in
            do {
                try await runtime.steerTurn(
                    sessionID: sessionID,
                    payload: payload,
                    clientMessageID: clientMessageID,
                    expectedTurnID: expectedTurnID
                )
                await MainActor.run {
                    if let outcomeHandler {
                        // steer 成功仍属于当前 turn，必须和降级后的 turn/start 明确区分。
                        outcomeHandler(clientMessageID, .guidanceAccepted)
                    } else {
                        acceptedHandler?(clientMessageID)
                    }
                }
            } catch {
                if case CodexAppServerSessionRuntimeError.missingActiveTurn = error {
                    // missingActiveTurn 来自 steerTurn 的 RPC 前本地校验，确定没有发送。
                    // 仅此情形安全降级成普通 turn/start；任何上游/网络错误都禁止自动重试。
                    // 先让调用方把本地回显移出旧 turn，再发请求：新回合的 userMessage
                    // 回显可能早于 ACK 到达，届时必须已能按 client ID 合并。
                    await MainActor.run {
                        fallbackHandler?(clientMessageID)
                    }
                    do {
                        let turnID = try await runtime.startTurn(
                            sessionID: sessionID,
                            payload: payload,
                            clientMessageID: clientMessageID
                        )
                        await MainActor.run {
                            if let outcomeHandler {
                                outcomeHandler(clientMessageID, .accepted(turnID: turnID))
                            } else {
                                acceptedHandler?(clientMessageID)
                            }
                        }
                    } catch {
                        await MainActor.run {
                            if let outcomeHandler {
                                outcomeHandler(clientMessageID, Self.turnSendOutcome(for: error))
                            } else {
                                failureHandler?(clientMessageID, error.localizedDescription)
                            }
                        }
                    }
                    return
                }
                await MainActor.run {
                    if let outcomeHandler {
                        outcomeHandler(clientMessageID, Self.turnSendOutcome(for: error))
                    } else {
                        failureHandler?(clientMessageID, error.localizedDescription)
                    }
                }
            }
        }
        return true
    }

    @discardableResult
    func sendCtrlC(expectedTurnID: TurnID) -> Bool {
        guard let sessionID else {
            onControlFailure?(ControlCommandFailure(
                kind: .other,
                message: L10n.text("ui.direct_websocket_not_connected")
            ))
            return false
        }
        let failureHandler = onControlFailure
        Task { [runtime] in
            do {
                try await runtime.interruptActiveTurnRecoveringStaleTarget(
                    sessionID: sessionID,
                    expectedTurnID: expectedTurnID
                )
            } catch {
                // 远端已经不认识这个 turn 时，重试不会成功；调用方要据此收敛本地运行态。
                // 带上 expectedTurnID：这个失败是异步到达的，届时活跃轮次可能已经换成别的，
                // 调用方需要靠它判断还能不能收敛（PR #517 评审）。
                let failure = ControlCommandFailure.classify(error, expectedTurnID: expectedTurnID)
                await MainActor.run {
                    failureHandler?(failure)
                }
            }
        }
        return true
    }

    @discardableResult
    func sendApprovalDecision(approvalID: String, decision: String, message: String?) -> Bool {
        guard let sessionID else {
            onApprovalDecisionFailure?(approvalID, L10n.text("ui.direct_websocket_not_connected"))
            return false
        }
        let failureHandler = onApprovalDecisionFailure
        Task { [runtime, sessionID] in
            do {
                try await runtime.respondToApproval(sessionID: sessionID, approvalID: approvalID, decision: decision)
            } catch {
                await MainActor.run {
                    failureHandler?(approvalID, error.localizedDescription)
                }
            }
        }
        return true
    }

    @discardableResult
    func sendUserInputResponse(requestID: String, answers: [String: [String]]) -> Bool {
        respondToForm(requestID: requestID, answers: answers)
    }

    func cancelUserInput(requestID: String) -> Bool {
        respondToForm(requestID: requestID, answers: nil)
    }

    private func respondToForm(requestID: String, answers: [String: [String]]?) -> Bool {
        guard let sessionID else {
            onUserInputResponseFailure?(requestID, L10n.text("ui.direct_websocket_not_connected"), false)
            return false
        }
        let failureHandler = onUserInputResponseFailure
        Task { [runtime, sessionID] in
            do {
                try await runtime.respondToUserInput(sessionID: sessionID, requestID: requestID, answers: answers)
            } catch {
                // 挂起表里查不到，说明这条请求在对端已经不存在了：Claude 进程重启会
                // 把那次工具调用一起带走，而历史里的卡片还在。重试只会一直失败。
                let expired: Bool
                if case CodexAppServerSessionRuntimeError.userInputRequestNotFound = error {
                    expired = true
                } else {
                    expired = false
                }
                await MainActor.run {
                    failureHandler?(requestID, error.localizedDescription, expired)
                }
            }
        }
        return true
    }
}

// MARK: - Stale control recovery

// 陈旧控制目标必须先在 Runtime 收敛，再通知 Store 放行下一轮。
// 适配器不能仅在 UI 合成终态，否则 startTurn 仍会被 Runtime 的旧 activeTurnID 拒绝。
extension CodexAppServerSessionRuntime {
    func interruptActiveTurnRecoveringStaleTarget(
        sessionID: SessionID,
        expectedTurnID: TurnID
    ) async throws {
        do {
            try await interruptActiveTurn(sessionID: sessionID, expectedTurnID: expectedTurnID)
        } catch {
            guard ControlCommandFailure.classify(error).isStaleTarget else { throw error }
            guard reconcileStaleControlTarget(
                sessionID: sessionID,
                expectedTurnID: expectedTurnID,
                closesSession: false
            ) else {
                // Runtime 已前进时不能让 Store 再用旧失败合成终态。
                throw supersededControlTargetError(sessionID: sessionID)
            }
        }
    }

    func stopSessionRecoveringStaleTarget(id: SessionID) async throws {
        let expectedTurnID = contextsBySessionID[id]?.activeTurnID
        do {
            try await stopSession(id: id)
        } catch {
            guard ControlCommandFailure.classify(error).isStaleTarget,
                  let expectedTurnID else {
                throw error
            }
            guard reconcileStaleControlTarget(
                sessionID: id,
                expectedTurnID: expectedTurnID,
                closesSession: true
            ) else {
                // 停止接口没有携带 turn ID 的失败回调。不能把旧 turn 的 not found
                // 原样交给 Store，否则它会把已经取代旧轮次的会话整体关闭。
                throw supersededControlTargetError(sessionID: id)
            }
        }
    }

    private func supersededControlTargetError(sessionID: SessionID) -> Error {
        if let context = contextsBySessionID[sessionID], let activeTurnID = context.activeTurnID {
            return CodexAppServerSessionRuntimeError.activeTurnConflict(
                session: context.session,
                activeTurnID: activeTurnID
            )
        }
        return CodexAppServerSessionRuntimeError.missingActiveTurn(sessionID)
    }

    @discardableResult
    private func reconcileStaleControlTarget(
        sessionID: SessionID,
        expectedTurnID: TurnID,
        closesSession: Bool
    ) -> Bool {
        if let activeTurnID = contextsBySessionID[sessionID]?.activeTurnID,
           activeTurnID != expectedTurnID {
            return false
        }
        // 新 turn/start 的 ACK 可能仍在途，不能用旧控制命令的失败关闭这次提交。
        guard !sessionsStartingTurn.contains(sessionID) else { return false }

        let terminal = CodexAppServerNotification(
            method: closesSession ? "thread/closed" : "turn/completed",
            params: .object([
                "threadId": .string(sessionID),
                "turnId": .string(expectedTurnID),
                "turn": .object([
                    "id": .string(expectedTurnID),
                    "status": .string("interrupted")
                ])
            ])
        )
        // 与真实终态共用请求清理和 tombstone，防止重新订阅或迟到的 server request
        // 重新生成旧轮次的审批/输入卡片。这里没有 await，校验与清理处于同一 actor 事务。
        updateTerminalInteractionBarrier(from: terminal)
        recordPendingTurnStartBoundary(from: terminal)
        clearPendingServerRequestsForTerminalNotification(terminal)
        finishTurnInterruptRecoveryIfMatching(sessionID: sessionID, turnID: expectedTurnID)
        cancelThreadResumeTask(sessionID: sessionID)
        threadsResumedOnConnection.remove(sessionID)
        lastLiveSignalAtBySessionID.removeValue(forKey: sessionID)

        let status = closesSession ? "closed" : SessionStatus.completed.rawValue
        _ = withUpdatedSession(sessionID, emitting: .snapshot) { session in
            session.activeTurnID = nil
            session.status = status
            session.pendingApproval = nil
            session.pendingUserInput = nil
        }
        if closesSession {
            // 停止会话不能发布 turnCompleted：它会在 Store 取消队列前放行下一项。
            emit(.sessionStatus(status, metadata(threadID: sessionID, turnID: expectedTurnID)))
        } else {
            emit(.turnCompleted(
                metadata(threadID: sessionID, turnID: expectedTurnID)
                    .withTurnLifecycle(.interrupted)
            ))
        }
        return true
    }
}

extension MultiRuntimeSessionWebSocketClient {
    func sendSubagentApproval(
        parent: SessionID, ticket: SubagentApproval, decision: String,
        onFailure: @escaping @MainActor (String) -> Void
    ) -> Bool {
        guard let socket = activeClient as? any SubagentApprovalSocket else { return false }
        return socket.sendSubagentApproval(parent: parent, ticket: ticket, decision: decision, onFailure: onFailure)
    }
}

extension CodexAppServerSessionWebSocketClient {
    func sendSubagentApproval(
        parent: SessionID, ticket: SubagentApproval, decision: String,
        onFailure: @escaping @MainActor (String) -> Void
    ) -> Bool {
        guard sessionID == parent, ticket.approval.parentSessionID == parent else { return false }
        Task { [runtime] in
            do {
                try await runtime.respondToSubagentApproval(parent: parent, ticket: ticket, decision: decision)
            } catch {
                await onFailure(error.localizedDescription)
            }
        }
        return true
    }
}

extension CodexAppServerConnectionError {
    /// 只接受网关明确归属于 AGY 的适配器错误，不将鉴权失败、断网或其他通道的错误降级。
    static func isAgyAdapterFailure(_ error: Error) -> Bool {
        guard case CodexAppServerConnectionError.appServer(let rpc) = error,
              rpc.code == -32081, let code = rpc.data?.objectValue?["code"]?.stringValue else { return false }
        return code == "AGY_ADAPTER_START_FAILED" || code == "AGY_ADAPTER_LIMIT_EXCEEDED"
            || code == "AGY_ADAPTER_UNAVAILABLE"
    }
}

private extension WebSocketStatus {
    static func appServerFailure(_ error: Error) -> Self {
        CodexAppServerConnectionError.isAgyAdapterFailure(error)
            ? .agyAdapterFailed(UserFacingError(error).message) : .failed(error.localizedDescription)
    }
}
