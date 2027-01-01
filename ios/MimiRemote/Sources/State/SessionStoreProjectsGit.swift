import Foundation

/// 一次会话库遍历中，目录批次先清空，随后全局各页只追加。通知只跟随接收时
/// 已经返回的那一行，不能给后来出现的同名行补回执，也不能改变页面成员或游标。
@MainActor
final class PendingSessionLibraryPages {
    private var directory: [SessionLibraryDirectoryBatchEntry] = []
    private var global: [SessionsPage] = []
    private typealias Notice = (page: Int, row: Int, value: CodexReadReceipt)
    private var notices: [Notice] = []

    var hasDirectoryEntries: Bool { !directory.isEmpty }

    func addDirectoryEntry(_ entry: SessionLibraryDirectoryBatchEntry) {
        directory.append(entry)
    }

    func addGlobalPage(_ page: SessionsPage) {
        global.append(page)
    }

    func collect(_ id: SessionID, _ value: CodexReadReceipt, in store: SessionStore) {
        func row(in page: SessionsPage) -> Int? {
            page.sessions.firstIndex {
                $0.id == id && $0.codexStateConnection == value.connectionID && ($0.runtimeProvider ?? $0.source) == "codex"
            }
        }
        for (index, entry) in directory.enumerated() where entry.runtimeProvider == "codex" {
            guard let position = row(in: entry.page), store.isCurrentWorkspaceIdentity(entry.workspace) else { continue }
            if let lineage = entry.requestLineage,
               !store.isCurrentSessionListRequestLineage(lineage, workspace: entry.workspace, page: entry.page) { continue }
            append((index, position, value))
            return
        }
        for (index, page) in global.enumerated() {
            guard let position = row(in: page) else { continue }
            append((index, position, value))
            return
        }
    }

    private func append(_ notice: Notice) {
        if notices.count >= CodexSessionSync.noticeLimit { notices.removeFirst() }
        notices.append(notice)
    }

    private func attaching(_ group: [Notice], to page: SessionsPage) -> SessionsPage {
        var rows = page.sessions
        for notice in group {
            rows[notice.row].codexPageNotices.append(notice.value)
        }
        return SessionsPage(
            sessions: rows, requestedAt: page.requestedAt, nextCursor: page.nextCursor,
            hasMore: page.hasMore, listMeta: page.listMeta,
            rawSortEvidenceBySessionID: page.rawSortEvidenceBySessionID,
            observedAdvancedPageCount: page.observedAdvancedPageCount
        )
    }

    func takeDirectory() -> [SessionLibraryDirectoryBatchEntry] {
        defer {
            directory = []
            notices = []
        }
        for (index, group) in Dictionary(grouping: notices, by: { $0.page }) {
            let entry = directory[index]
            directory[index] = SessionLibraryDirectoryBatchEntry(
                workspace: entry.workspace, runtimeProvider: entry.runtimeProvider,
                page: attaching(group, to: entry.page), requestedCursor: entry.requestedCursor,
                requestLineage: entry.requestLineage
            )
        }
        return directory
    }

    // 滚动期间，完整批次可能替换尚未提交的首轮。两次都从原始页生成，
    // 不修改缓存。实际落库仍由 reconcileCodexState 核对连接、去重并按时间归并。
    func globalSnapshot() -> [SessionsPage] {
        var pages = global
        for (index, group) in Dictionary(grouping: notices, by: { $0.page }) {
            pages[index] = attaching(group, to: global[index])
        }
        return pages
    }
}

/// Projects/Git 请求必须把主机身份和 client 一起冻结；endpoint 切换后不能重新从全局工厂取 client。
struct ProjectsGitHostLease {
    let scope: HostScope
    let client: any SessionStoreAPIClient
}

struct WorkspaceHostLease {
    let scope: HostScope
    let client: any WorkspaceHostAPIClient
}

struct FileImageCopy: Equatable {
    let url: URL
    let isOriginal: Bool
}

/// 本次运行内最多记住 64 个已下载副本的位置。文件仍由 MediaWorker 按原有生命周期管理。
struct FileImageCopyIndex {
    struct Key: Hashable {
        let profileID: String
        let path: String
        let variant: FileImageVariant
    }

    struct Entry {
        let key: Key
        let version: String
        let copy: FileImageCopy
    }

    var firstReads: [Key: Task<FileImageCopy, Error>] = [:]
    private var entries: [Entry] = []

    func copy(for key: Key) -> Entry? {
        entries.first { $0.key == key }
    }

    mutating func remember(key: Key, version: String?, copy: FileImageCopy) {
        entries.removeAll { $0.key == key }
        guard let version, !version.isEmpty else { return }
        entries.append(Entry(key: key, version: version, copy: copy))
        if entries.count > 64 { entries.removeFirst() }
    }
}

// 文件预览、命令动作、Git、项目列表与网络恢复按工作区能力集中。
extension SessionStore {
    func captureWorkspaceHostLease() throws -> WorkspaceHostLease {
        WorkspaceHostLease(scope: appStore.activeHostScope, client: try workspaceHostClientFactory())
    }

    private func isWorkspaceHostCurrent(_ lease: WorkspaceHostLease) -> Bool {
        appStore.activeHostScope == lease.scope
    }

    private func canApplyWorkspaceHostResult(_ lease: WorkspaceHostLease) -> Bool {
        !Task.isCancelled && isWorkspaceHostCurrent(lease)
    }

    func requireCurrentWorkspaceHost(_ lease: WorkspaceHostLease) throws {
        guard canApplyWorkspaceHostResult(lease) else { throw CancellationError() }
    }

    func captureProjectsGitHostLease() throws -> ProjectsGitHostLease {
        let scope = appStore.activeHostScope
        let client = try clientFactory()
        return ProjectsGitHostLease(scope: scope, client: client)
    }

    private func isProjectsGitHostCurrent(_ lease: ProjectsGitHostLease) -> Bool {
        appStore.activeHostScope == lease.scope
    }

    private func canApplyProjectsGitResult(_ lease: ProjectsGitHostLease) -> Bool {
        !Task.isCancelled && isProjectsGitHostCurrent(lease)
    }

    func requireCurrentProjectsGitHost(_ lease: ProjectsGitHostLease) throws {
        guard canApplyProjectsGitResult(lease) else {
            throw CancellationError()
        }
    }

    /// 媒体缓存只使用稳定 Profile ID 作为命名空间；legacy 单连接由 AppStore 提供哈希回退值。
    var mediaProfileScope: String {
        appStore.notificationRoutingProfileID
    }

    func listDirectories(path: String) async throws -> DirectoryListResponse {
        let lease = try captureWorkspaceHostLease()
        do {
            let response = try await lease.client.listDirectories(path: path)
            try requireCurrentWorkspaceHost(lease)
            return response
        } catch {
            // 旧主机的失败也属于旧结果，统一转成取消，避免 B 页面展示 A 的网络错误。
            try requireCurrentWorkspaceHost(lease)
            throw error
        }
    }

    // 文件预览同样不污染全局错误状态：后端只返回授权边界内的普通文件，客户端落到临时目录后交给 QuickLook。
    func previewFile(path: String) async throws -> URL {
        try await previewMedia { client in
            try await client.readFile(path: path)
        }
    }

    func previewImageFile(path: String, variant: FileImageVariant) async throws -> FileImageCopy {
        let lease = try captureWorkspaceHostLease()
        let key = FileImageCopyIndex.Key(profileID: mediaProfileScope, path: path, variant: variant)
        try requireCurrentWorkspaceHost(lease)
        // 列表可能已开始取同一张图；等首次正文落盘后，画廊仍用自己的请求重验权限和版本。
        if let firstRead = fileImageCopies.firstReads[key] {
            _ = await firstRead.result
            try requireCurrentWorkspaceHost(lease)
            return try await readFileImageCopy(lease: lease, key: key)
        }
        if fileImageCopies.copy(for: key) != nil {
            return try await readFileImageCopy(lease: lease, key: key)
        }
        let firstRead = Task {
            defer { fileImageCopies.firstReads[key] = nil }
            return try await readFileImageCopy(lease: lease, key: key)
        }
        fileImageCopies.firstReads[key] = firstRead
        return try await withTaskCancellationHandler {
            let copy = try await firstRead.value
            try requireCurrentWorkspaceHost(lease)
            return copy
        } onCancel: {
            firstRead.cancel()
        }
    }

    private func readFileImageCopy(lease: WorkspaceHostLease, key: FileImageCopyIndex.Key) async throws -> FileImageCopy {
        try requireCurrentWorkspaceHost(lease)
        let cached = fileImageCopies.copy(for: key)
        do {
            var response = try await lease.client.readImageFile(path: key.path, variant: key.variant, ifVersion: cached?.version)
            try requireCurrentWorkspaceHost(lease)
            if case .unchanged(let version) = response {
                // 主机已按当前权限核准本次请求，且确认了这一份副本的内容版本。
                if let cached, cached.version == version, FileManager.default.isReadableFile(atPath: cached.copy.url.path) {
                    return cached.copy
                }
                // 系统可能在运行中回收临时文件，只有重新读取正文才能恢复预览。
                guard cached != nil else { throw AgentAPIError.invalidResponse }
                response = try await lease.client.readImageFile(path: key.path, variant: key.variant, ifVersion: nil)
                try requireCurrentWorkspaceHost(lease)
            }
            guard case .content(let content, let version) = response else { throw AgentAPIError.invalidResponse }
            let url = try await MediaWorker.shared.previewURL(from: MediaPreviewPayload(response: content), profileID: key.profileID)
            try requireCurrentWorkspaceHost(lease)
            let copy = FileImageCopy(url: url, isOriginal: key.variant == .original || content.originalByteCount == nil)
            fileImageCopies.remember(key: key, version: version, copy: copy)
            if key.variant == .preview, copy.isOriginal {
                let original = FileImageCopyIndex.Key(profileID: key.profileID, path: key.path, variant: .original)
                fileImageCopies.remember(key: original, version: version, copy: copy)
            }
            return copy
        } catch {
            try requireCurrentWorkspaceHost(lease)
            throw error
        }
    }

    // 历史图片走 app-server gateway 的短期缓存 ID，不阻塞会话文字首屏；点按后再落到临时文件预览。
    func previewHistoryMedia(id: String, fallbackPath: String? = nil) async throws -> URL {
        do {
            return try await previewMedia { client in
                try await client.readHistoryMedia(id: id)
            }
        } catch {
            // 只有历史媒体确实已过期才重新向同一主机请求原件，权限拒绝和网络错误原样保留。
            guard case AgentAPIError.server(404, _) = error, let fallbackPath else { throw error }
            try Task.checkCancellation()
            return try await previewImageFile(path: fallbackPath, variant: .original).url
        }
    }

    // 超大过程输出只在用户主动打开时下载，并交给 QuickLook 渐进展示；
    // 不把几 MB 的文本放回 SwiftUI 时间线的 Text 树，避免解析与布局卡顿。
    func previewHistoryOutput(id: String) async throws -> URL {
        try await previewMedia { client in
            try await client.readHistoryOutput(id: id)
        }
    }

    // 以上三个预览此前逐字重复了同一段流程：取 host 租约、两次 host 校验、
    // 落临时文件、结果过期时丢弃预览。现在只保留这一份，差异由 fetch 闭包注入。
    private func previewMedia(
        _ fetch: (any WorkspaceHostAPIClient) async throws -> FileReadResponse
    ) async throws -> URL {
        let lease = try captureWorkspaceHostLease()
        let profileID = mediaProfileScope
        let response: FileReadResponse
        do {
            response = try await fetch(lease.client)
            try requireCurrentWorkspaceHost(lease)
        } catch {
            try requireCurrentWorkspaceHost(lease)
            throw error
        }
        let url: URL
        do {
            url = try await MediaWorker.shared.previewURL(
                from: MediaPreviewPayload(response: response),
                profileID: profileID
            )
        } catch {
            try requireCurrentWorkspaceHost(lease)
            throw error
        }
        // 过期结果的副本不在这里删：同一内容的副本可能已交给别的视图，留给下次启动清理（#918）。
        guard canApplyWorkspaceHostResult(lease) else {
            throw CancellationError()
        }
        return url
    }

    func refreshSelectedCommandActions() async {
        guard let path = selectedCommandActionPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty
        else {
            return
        }
        await refreshCommandActions(path: path)
    }

    func refreshCommandActions(path: String) async {
        let targetPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetPath.isEmpty else {
            return
        }
        let lease: WorkspaceHostLease
        do {
            lease = try captureWorkspaceHostLease()
        } catch {
            commandActionsByPath[targetPath] = []
            commandActionErrorByPath[targetPath] = UserFacingError(error).message
            return
        }
        isRefreshingCommandActions = true
        defer {
            if isWorkspaceHostCurrent(lease) {
                isRefreshingCommandActions = false
            }
        }
        do {
            let actions = try await lease.client.commandActions(path: targetPath)
            guard canApplyWorkspaceHostResult(lease) else { return }
            // action 是 agentd 配置里的 allowlist，只按工作区 path 缓存，避免跨会话串结果。
            commandActionsByPath[targetPath] = actions
            commandActionErrorByPath.removeValue(forKey: targetPath)
        } catch {
            guard canApplyWorkspaceHostResult(lease) else { return }
            commandActionsByPath[targetPath] = []
            commandActionErrorByPath[targetPath] = UserFacingError(error).message
        }
    }

    func runSelectedCommandAction(_ action: AgentCommandAction) async {
        guard let path = selectedCommandActionPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty
        else {
            return
        }
        await runCommandAction(path: path, id: action.id, confirmed: action.requiresConfirmation)
    }

    func runCommandAction(path: String, id: String, confirmed: Bool = false) async {
        let targetPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let actionID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetPath.isEmpty, !actionID.isEmpty else {
            return
        }

        let run = QueuedCommandActionRun(path: targetPath, id: actionID, confirmed: confirmed)
        if isRunningCommandAction {
            enqueueCommandActionRun(run)
            return
        }

        await drainCommandActionRuns(startingWith: run)
    }

    func enqueueCommandActionRun(_ run: QueuedCommandActionRun) {
        queuedCommandActionRuns.append(run)
        var ids = queuedCommandActionIDsByPath[run.path] ?? []
        ids.append(run.id)
        queuedCommandActionIDsByPath[run.path] = ids
    }

    func dequeueCommandActionRun() -> QueuedCommandActionRun? {
        guard !queuedCommandActionRuns.isEmpty else {
            return nil
        }
        let run = queuedCommandActionRuns.removeFirst()
        var ids = queuedCommandActionIDsByPath[run.path] ?? []
        if let index = ids.firstIndex(of: run.id) {
            ids.remove(at: index)
        }
        if ids.isEmpty {
            queuedCommandActionIDsByPath.removeValue(forKey: run.path)
        } else {
            queuedCommandActionIDsByPath[run.path] = ids
        }
        return run
    }

    func drainCommandActionRuns(startingWith firstRun: QueuedCommandActionRun) async {
        let hostScope = appStore.activeHostScope
        var nextRun: QueuedCommandActionRun? = firstRun
        while let run = nextRun {
            guard !Task.isCancelled, appStore.activeHostScope == hostScope else { return }
            await performCommandActionRun(run)
            guard !Task.isCancelled, appStore.activeHostScope == hostScope else { return }
            nextRun = dequeueCommandActionRun()
        }
    }

    func performCommandActionRun(_ run: QueuedCommandActionRun) async {
        let lease: WorkspaceHostLease
        do {
            lease = try captureWorkspaceHostLease()
        } catch {
            commandActionErrorByPath[run.path] = UserFacingError(error).message
            return
        }
        runningCommandActionPath = run.path
        runningCommandActionID = run.id
        defer {
            if isWorkspaceHostCurrent(lease) {
                runningCommandActionPath = nil
                runningCommandActionID = nil
            }
        }
        do {
            let response = try await lease.client.runCommandAction(
                path: run.path,
                id: run.id,
                confirmed: run.confirmed
            )
            guard canApplyWorkspaceHostResult(lease) else { return }
            commandActionResultByPath[run.path] = response
            var history = commandActionHistoryByPath[run.path] ?? []
            // 执行历史只做本地短缓存，不写后端，避免命令输出长期留存在配置服务里。
            history.insert(response, at: 0)
            if history.count > Self.commandActionHistoryLimit {
                history.removeLast(history.count - Self.commandActionHistoryLimit)
            }
            commandActionHistoryByPath[run.path] = history
            commandActionErrorByPath.removeValue(forKey: run.path)
        } catch {
            guard canApplyWorkspaceHostResult(lease) else { return }
            commandActionErrorByPath[run.path] = UserFacingError(error).message
        }
    }

    func refreshGitStatus(path: String) async {
        await workspaceGitStore.refreshGitStatus(path: path)
    }

    func refreshWorkspaceGitSummaries(for projects: [AgentProject], force: Bool = false) async {
        await workspaceGitStore.refreshWorkspaceGitSummaries(paths: projects.map(\.path), force: force)
    }

    func refreshWorkspaceGitSummary(path: String, force: Bool = false, now: Date = Date()) async {
        await workspaceGitStore.refreshWorkspaceGitSummary(path: path, force: force, now: now)
    }

    func cacheWorkspaceGitSummary(_ status: GitStatusResponse, path: String, now: Date = Date()) {
        workspaceGitStore.cacheWorkspaceGitSummary(status, path: path, now: now)
    }

    /// Agent 回合结束后只刷新用户已经看过的 Git 状态。按 path 合并尾部事件，
    /// 避免每个 diff/patch 通知都在 Mac 上启动一组 Git 子进程。
    func scheduleGitRefreshAfterTurnCompletion(
        sessionID: SessionID,
        hostScope: HostScope
    ) {
        guard let path = sessionsByID[sessionID]?.dir else { return }
        workspaceGitStore.scheduleRefreshAfterTurnCompletion(path: path, hostScope: hostScope)
    }

    func performGitAction(path: String, action: GitActionKind, files: [String]) async {
        await workspaceGitStore.performGitAction(path: path, action: action, files: files)
    }

    func performGitPatchAction(path: String, action: GitActionKind, patch: String) async {
        await workspaceGitStore.performGitPatchAction(path: path, action: action, patch: patch)
    }

    func commitGitChanges(path: String, message: String) async {
        await workspaceGitStore.commitGitChanges(path: path, message: message)
    }

    func pushGitBranch(path: String, remote: String? = nil) async {
        await workspaceGitStore.pushGitBranch(path: path, remote: remote)
    }

    @discardableResult
    func quickPublishGitChanges(path: String, message: String, remote: String? = nil) async -> Bool {
        await workspaceGitStore.quickPublishGitChanges(path: path, message: message, remote: remote)
    }

    func refreshGitTestFlightStatus(path: String) async {
        await workspaceGitStore.refreshGitTestFlightStatus(path: path)
    }

    @discardableResult
    func startGitTestFlightRelease(path: String, whatToTest: String) async -> Bool {
        await workspaceGitStore.startGitTestFlightRelease(path: path, whatToTest: whatToTest)
    }

    func pollGitTestFlightRelease(path: String) async {
        await workspaceGitStore.pollGitTestFlightRelease(path: path)
    }

    func createPullRequest(path: String, title: String, body: String = "", draft: Bool = true) async {
        await workspaceGitStore.createPullRequest(path: path, title: title, body: body, draft: draft)
    }

    func refreshPullRequestStatus(path: String) async {
        await workspaceGitStore.refreshPullRequestStatus(path: path)
    }

    func forgetWorkspace(_ project: AgentProject) {
        let next = recentWorkspaceStore.forget(
            id: project.id,
            profileID: appStore.notificationRoutingProfileID
        )
        setRecentWorkspacesIfChanged(next)
        workspaceGitSummaryByPath.removeValue(forKey: project.path)
        workspaceGitSummaryUpdatedAtByPath.removeValue(forKey: project.path)
        refreshingWorkspaceGitSummaryPaths.remove(project.path)
        removeExpandedProjectID(project.id)
        removeShowingAllSessionProjectID(project.id)
        sessionPageCursorByProjectID.removeValue(forKey: project.id)
        sessionHasMoreByProjectID.removeValue(forKey: project.id)
        sessionProjectsWithAdditionalPages.remove(project.id)
        sessionPageRequestTokenByProjectID.removeValue(forKey: project.id)
        sessionPageLoadingTokenByProjectID.removeValue(forKey: project.id)
        sessionFirstPageLoadingConsistencyByProjectID.removeValue(forKey: project.id)
        sessionFirstPageWaiterCountByProjectID.removeValue(forKey: project.id)
        removeWorkspaceDirectorySessionScopes(workspaceID: project.id)
        let retainedWorkspaceCompletions = workspaceSessionFirstPageCompletionByKey.filter {
            $0.key.workspaceID != project.id
        }
        if retainedWorkspaceCompletions != workspaceSessionFirstPageCompletionByKey {
            workspaceSessionFirstPageCompletionByKey = retainedWorkspaceCompletions
        }
        observedWorkspaceSessionFirstPageAdvancedPagesByKey = observedWorkspaceSessionFirstPageAdvancedPagesByKey.filter {
            $0.key.workspaceID != project.id
        }
        sessionListRequestLineageByWorkspaceKey = sessionListRequestLineageByWorkspaceKey.filter {
            $0.key.workspaceID != project.id
        }
        clearSessionReminders(forProjectID: project.id)
        removeWorkspaceFromSessionIndexDiskCache(projectID: project.id)
        sessions = sessions.filter { $0.projectID != project.id }
        clearWorkspaceUnavailable(project.id)
        if selectedProjectID == project.id {
            _ = commitSelection(
                projectID: nil,
                sessionID: nil,
                reason: .invalidation
            )
            disconnectWebSocket()
        }
        setStatusMessage(L10n.format("ui.value_has_been_removed_from_the_current_device", project.name))
    }

    func toggleSessionPinned(_ session: AgentSession) {
        // 置顶是本机偏好，不能借此静默覆盖服务端归档态；必须等远端取消归档
        // 成功后才能再次置顶，pending 期间也不允许制造本地/远端分叉。
        guard !archivedSessionIDs.contains(session.id),
              !isSessionArchiveMutationPending(session.id) else {
            return
        }
        if pinnedSessionIDs.contains(session.id) {
            pinnedSessionIDs.remove(session.id)
            setStatusMessage(L10n.format("ui.unpinned_value", session.title))
        } else {
            pinnedSessionIDs.insert(session.id)
            setStatusMessage(L10n.format("ui.pinned_value", session.title))
        }
        saveSessionListPreferences()
        rebuildSessionIndexes(trigger: "pin_toggle")
        scheduleSessionIndexDiskCachePersist()
    }

    func toggleSessionArchived(_ session: AgentSession) {
        setSessionArchivedLocally(
            session,
            archived: !archivedSessionIDs.contains(session.id),
            clearProjections: true
        )
    }

    @discardableResult
    func toggleSessionArchivedRemote(_ session: AgentSession) async -> Bool {
        await setSessionArchivedRemote(
            session,
            archived: !archivedSessionIDs.contains(session.id)
        )
    }

    /// 显式 target setter 让 swipe/menu 可以直接表达最终状态，避免调用方先改本地状态后
    /// 又经过 toggle 把同一操作翻转两次。
    @discardableResult
    func setSessionArchivedRemote(_ session: AgentSession, archived shouldArchive: Bool) async -> Bool {
        guard !isProtocolReadOnlySession(session) else {
            setStatusMessage(L10n.text("ui.read_only"))
            return false
        }

        let hostScope = appStore.activeHostScope
        let key = ScopedSessionID(
            profileID: appStore.notificationRoutingProfileID,
            sessionID: session.id
        )
        guard sessionArchiveMutationsByKey[key] == nil else {
            return false
        }

        let before = sessionArchivePreferenceState(for: session.id)
        let target = SessionArchivePreferenceState(
            isPinned: shouldArchive ? false : before.isPinned,
            isArchived: shouldArchive
        )
        guard before != target else {
            return true
        }

        let client: any SessionStoreAPIClient
        do {
            client = try clientFactory()
        } catch {
            reportSessionArchiveFailure(archived: shouldArchive, error: error)
            return false
        }

        sessionArchiveMutationToken += 1
        let mutation = SessionArchiveMutation(
            token: sessionArchiveMutationToken,
            hostScope: hostScope,
            before: before,
            target: target
        )
        sessionArchiveMutationsByKey[key] = mutation
        insertPendingSessionArchiveMutationKey(key)
        // 乐观阶段只改变可见性与排序偏好；本地发送投影要等服务端确认后再释放，
        // 否则失败回滚时会丢失仍需保护的 preview / recency。
        applySessionArchivePreferenceState(target, sessionID: session.id, persist: false)

        defer {
            finishSessionArchiveMutation(key: key, token: mutation.token)
        }

        do {
            try await client.setSessionArchived(id: session.id, archived: shouldArchive)
            guard isCurrentSessionArchiveMutation(mutation, key: key) else { return false }
            guard canPersistSessionArchiveMutation(mutation, key: key) else { return false }
            let didApplyToCurrentHost = canApplySessionArchiveMutation(mutation, key: key)
            if didApplyToCurrentHost {
                // Profile 切走又切回时内存可能已从 committed 偏好重载；远端成功后恢复目标态。
                if sessionArchivePreferenceState(for: session.id) != target {
                    applySessionArchivePreferenceState(target, sessionID: session.id, persist: false)
                }
                if shouldArchive,
                   sessionArchivePreferenceState(for: session.id) == target {
                    listProjectionBySessionID.removeValue(forKey: session.id)
                    recentActivityProjectionBySessionID.removeValue(forKey: session.id)
                }
                setStatusMessage(
                    shouldArchive
                        ? L10n.format("ui.archived_remote_session_value", session.title)
                        : L10n.format("ui.remote_archiving_value_has_been_canceled", session.title)
                )
            }
            // 同步写入指定 Profile 后 defer 才释放 pending；这样任何通用偏好保存都仍会
            // 过滤其他未确认事务，同时旧 Profile 的成功不会污染当前 Profile 内存。
            persistSessionArchivePreferenceState(target, key: key)
            if shouldArchive {
                removeArchivedSessionFromDiskCache(sessionID: session.id, profileID: hostScope.profileID)
            } else {
                scheduleSessionIndexDiskCachePersist()
            }
            // 归档/取消归档成功后立即失效该 Profile 对应工作区的 2s 首屏短缓存，避免短时间内切回看到归档前旧页。
            sessionListFirstPageCacheByKey = sessionListFirstPageCacheByKey.filter { entry in
                guard entry.key.profileID == hostScope.profileID else { return true }
                return !session.projectID.isEmpty && entry.key.workspaceID != session.projectID
            }
            return didApplyToCurrentHost
        } catch {
            guard isCurrentSessionArchiveMutation(mutation, key: key) else { return false }
            // CAS 回滚：只有 pinned / archived 仍等于本事务的乐观目标时才恢复。
            // 若期间发生了更晚的本地置顶等操作，保留用户的新状态，旧失败不得覆盖。
            if appStore.notificationRoutingProfileID == key.profileID,
               sessionArchivePreferenceState(for: session.id) == target {
                applySessionArchivePreferenceState(
                    mutation.before,
                    sessionID: session.id,
                    persist: false
                )
            }
            // 失败提示必须和成功提示走同一条 Host 归属判定：只比 Profile 不够，同一 Profile
            // 重新绑定到另一台安装身份后，旧连接的失败不能写进当前 Host 的错误 UI。
            if canApplySessionArchiveMutation(mutation, key: key) {
                reportSessionArchiveFailure(archived: shouldArchive, error: error)
            }
            return false
        }
    }

    func isSessionArchiveMutationPending(_ sessionID: SessionID) -> Bool {
        pendingSessionArchiveMutationKeys.contains(
            ScopedSessionID(
                profileID: appStore.notificationRoutingProfileID,
                sessionID: sessionID
            )
        )
    }

    func discardSessionArchiveMutationState(profileID: String) {
        let discardedKeys = sessionArchiveMutationsByKey.keys.filter { $0.profileID == profileID }
        for key in discardedKeys {
            sessionArchiveMutationsByKey.removeValue(forKey: key)
            removePendingSessionArchiveMutationKey(key)
        }
    }

    private func setSessionArchivedLocally(
        _ session: AgentSession,
        archived: Bool,
        clearProjections: Bool
    ) {
        let before = sessionArchivePreferenceState(for: session.id)
        let target = SessionArchivePreferenceState(
            isPinned: archived ? false : before.isPinned,
            isArchived: archived
        )
        guard before != target else {
            return
        }
        applySessionArchivePreferenceState(target, sessionID: session.id)
        if archived {
            removeArchivedSessionFromDiskCache(sessionID: session.id)
        } else {
            scheduleSessionIndexDiskCachePersist()
        }
        if archived && clearProjections {
            listProjectionBySessionID.removeValue(forKey: session.id)
            recentActivityProjectionBySessionID.removeValue(forKey: session.id)
        }
        setStatusMessage(
            archived
                ? L10n.format("ui.archived_value", session.title)
                : L10n.format("ui.unarchived_value", session.title)
        )
    }

    private func sessionArchivePreferenceState(for sessionID: SessionID) -> SessionArchivePreferenceState {
        SessionArchivePreferenceState(
            isPinned: pinnedSessionIDs.contains(sessionID),
            isArchived: archivedSessionIDs.contains(sessionID)
        )
    }

    private func applySessionArchivePreferenceState(
        _ state: SessionArchivePreferenceState,
        sessionID: SessionID,
        persist: Bool = true
    ) {
        if state.isPinned {
            pinnedSessionIDs.insert(sessionID)
        } else {
            pinnedSessionIDs.remove(sessionID)
        }
        if state.isArchived {
            archivedSessionIDs.insert(sessionID)
        } else {
            archivedSessionIDs.remove(sessionID)
        }
        if persist {
            saveSessionListPreferences()
        }
        rebuildSessionIndexes(trigger: "archive_preference_apply")
    }

    private func canApplySessionArchiveMutation(
        _ mutation: SessionArchiveMutation,
        key: ScopedSessionID
    ) -> Bool {
        // generation 只隔离连接内事件；归档 HTTP 成功是同一安装身份上的幂等最终态。
        // 同一 Profile+Session 在 pending 期间禁止再次写入，因此 A→B→A 后可安全恢复目标态。
        appStore.activeHostScope.profileID == mutation.hostScope.profileID
            && appStore.activeHostScope.installationID == mutation.hostScope.installationID
            && isCurrentSessionArchiveMutation(mutation, key: key)
    }

    private func canPersistSessionArchiveMutation(
        _ mutation: SessionArchiveMutation,
        key: ScopedSessionID
    ) -> Bool {
        guard isCurrentSessionArchiveMutation(mutation, key: key) else {
            return false
        }
        // legacy/debug 单连接使用 endpoint 哈希作为偏好命名空间，没有 ConnectionProfile 可查；
        // 其 token 仍由 pending 表控制。持久化 Profile 则必须仍存在且绑定原安装身份，
        // 防止删除后复用相同 Profile ID 时被迟到成功重新写入。
        guard mutation.hostScope.profileID == key.profileID else {
            return true
        }
        guard let profile = appStore.connectionProfiles.first(where: { $0.id == key.profileID }) else {
            return false
        }
        guard let profileInstallationID = profile.installationID?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
              !profileInstallationID.isEmpty else {
            return false
        }
        return profileInstallationID == mutation.hostScope.installationID
    }

    private func isCurrentSessionArchiveMutation(
        _ mutation: SessionArchiveMutation,
        key: ScopedSessionID
    ) -> Bool {
        sessionArchiveMutationsByKey[key]?.token == mutation.token
    }

    private func finishSessionArchiveMutation(key: ScopedSessionID, token: UInt64) {
        // 连接切换后同一 Profile 可能已经发起新事务；旧 defer 只能清理自己的 token。
        guard sessionArchiveMutationsByKey[key]?.token == token else {
            return
        }
        sessionArchiveMutationsByKey.removeValue(forKey: key)
        removePendingSessionArchiveMutationKey(key)
    }

    private func persistSessionArchivePreferenceState(
        _ state: SessionArchivePreferenceState,
        key: ScopedSessionID
    ) {
        var preferences = sessionListPreferenceStore.load(profileID: key.profileID)
        if state.isPinned {
            preferences.pinnedSessionIDs.insert(key.sessionID)
        } else {
            preferences.pinnedSessionIDs.remove(key.sessionID)
        }
        if state.isArchived {
            preferences.archivedSessionIDs.insert(key.sessionID)
        } else {
            preferences.archivedSessionIDs.remove(key.sessionID)
        }
        sessionListPreferenceStore.save(preferences, profileID: key.profileID)
    }

    private func reportSessionArchiveFailure(archived: Bool, error: Error) {
        let failure = UserFacingError(error)
        if failure.category == .outcomeUnknown {
            let message = L10n.text(archived ? "ui.archive_outcome_unknown" : "ui.unarchive_outcome_unknown")
            reportOperationFailure(failure.withMessage(message))
            return
        }
        let action = L10n.text(archived ? "ui.archive" : "ui.unarchive")
        reportOperationFailure(failure.withMessage(L10n.format("ui.value_failed_value", action, failure.message)))
    }

    func supportsCodexThreadManagement(_ session: AgentSession) -> Bool {
        !isProtocolReadOnlySession(session)
            && !session.isLocalDraft
            && Self.normalizedRuntimeProvider(session.runtimeProvider ?? session.source) == "codex"
    }

    func supportsSessionDuplicate(_ session: AgentSession) -> Bool {
        if supportsCodexThreadManagement(session) { return true }
        return agyDuplicateAvailable && isAgyRuntimeChannelAvailable
            && Self.normalizedRuntimeProvider(session.runtimeProvider ?? session.source) == "agy"
            && session.sessionOrigin == "cli" && session.allowsDirectInput
            && !session.isLocalDraft && !isProtocolReadOnlySession(session) && !isCachedPreviewSession(session.id)
    }

    enum SessionRenameOutcome: Equatable {
        case renamed
        case cancelled
        case failed(OperationFeedback)
    }

    @discardableResult
    func renameSession(_ session: AgentSession, name: String) async -> Bool {
        await renameSessionOutcome(session, name: name) == .renamed
    }

    func isSessionActionHostCurrent(_ scope: HostScope) -> Bool {
        !Task.isCancelled && isSessionHostCurrent(scope)
    }

    /// A server receipt belongs to its host even if the task draining it was cancelled.
    func isSessionHostCurrent(_ scope: HostScope) -> Bool {
        guard appStore.activeHostScope == scope else { return false }
        // 淘汰临时连接时，新档案与凭据可能先于新的 HostScope 生效。拒绝混合状态。
        if let activeProfileID = appStore.activeConnectionProfileID {
            return activeProfileID == scope.profileID
        }
        return true
    }

    /// 弹窗就地展示真实失败，明确取消时结束保存并保留输入。
    func renameSessionOutcome(
        _ session: AgentSession,
        name: String,
        hostScope: HostScope? = nil
    ) async -> SessionRenameOutcome {
        let scope = hostScope ?? appStore.activeHostScope
        guard isSessionActionHostCurrent(scope) else { return .cancelled }

        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard supportsCodexThreadManagement(session), !normalized.isEmpty else {
            return .failed(reportOperationFailure(.described(L10n.text("ui.session_name_cannot_be_empty"))))
        }
        guard normalized.utf8.count <= 256 else {
            return .failed(reportOperationFailure(.described(L10n.text("ui.session_name_cannot_exceed_256_bytes"))))
        }
        do {
            let lease = try captureProjectsGitHostLease()
            guard isSessionActionHostCurrent(scope) else { return .cancelled }
            try await lease.client.setThreadName(threadID: session.id, name: normalized)
            guard isSessionActionHostCurrent(scope) else { return .cancelled }
            // 名称由 app-server 持久化；再读一次权威 thread，立即刷新侧栏，不维护第二份本地标题。
            let refreshed = try? await lease.client.session(id: session.id, afterSeq: nil)
            guard isSessionActionHostCurrent(scope) else { return .cancelled }
            if let refreshed {
                upsert(refreshed.session)
            }
            setStatusMessage(L10n.format("ui.session_renamed_to_value", normalized))
            return .renamed
        } catch {
            // 写出后的结果未知仍需提示；只有明确取消或旧主机结果可以静默结束。
            guard isSessionActionHostCurrent(scope),
                  !CodexAppServerConnection.isExplicitCancellation(error)
            else { return .cancelled }
            return .failed(reportOperationFailure(error) { L10n.format("ui.rename_failed_value", $0) })
        }
    }

    @discardableResult
    func compactSessionContext(_ session: AgentSession) async -> Bool {
        guard supportsCodexThreadManagement(session) else {
            reportOperationFailure(.described(L10n.text("ui.the_current_running_channel_does_not_support_manual")))
            return false
        }
        guard !session.isRunning else {
            reportOperationFailure(.described(L10n.text("ui.please_wait_for_the_current_turn_to_complete")))
            return false
        }
        // 压缩失败多为链路或电脑端暂时性问题，提示上直接给出重试，不必再去菜单里找一遍。
        let retry = OperationFeedback.Retry(title: L10n.text("ui.retry")) { [weak self] in
            _ = await self?.compactSessionContext(session)
        }
        let lease: ProjectsGitHostLease
        do {
            lease = try captureProjectsGitHostLease()
        } catch {
            reportOperationFailure(error, retry: retry) { L10n.format("ui.context_compression_failed_value", $0) }
            return false
        }
        do {
            try await lease.client.compactThread(threadID: session.id)
            guard canApplyProjectsGitResult(lease) else { return false }
            setStatusMessage(L10n.format("ui.compression_of_context_for_value_has_started", session.title))
            return true
        } catch {
            guard canApplyProjectsGitResult(lease) else { return false }
            reportOperationFailure(error, retry: retry) { L10n.format("ui.context_compression_failed_value", $0) }
            return false
        }
    }

    @discardableResult
    func startReview(
        _ session: AgentSession,
        target: CodexAppServerReviewTarget,
        hostScope: HostScope? = nil
    ) async -> Bool {
        let scope = hostScope ?? appStore.activeHostScope
        guard isSessionActionHostCurrent(scope) else { return false }

        let latestSession = sessionsByID[session.id] ?? session
        guard supportsCodexThreadManagement(latestSession) else {
            reportOperationFailure(.described(L10n.text("ui.the_current_running_channel_does_not_support_codex")))
            return false
        }
        guard !latestSession.isRunning else {
            reportOperationFailure(.described(L10n.text("ui.please_wait_until_the_current_turn_is_completed")))
            return false
        }

        let normalizedTarget: CodexAppServerReviewTarget
        do {
            normalizedTarget = try target.validatedInlineTarget()
        } catch {
            reportOperationFailure(error) { L10n.format("ui.review_target_is_invalid_value", $0) }
            return false
        }

        do {
            let lease = try captureProjectsGitHostLease()
            guard isSessionActionHostCurrent(scope) else { return false }
            _ = try await lease.client.startReview(
                threadID: latestSession.id,
                target: normalizedTarget,
                // 产品入口始终在原会话内执行，不能由调用方切换成 detached。
                delivery: .inline
            )
            guard isSessionActionHostCurrent(scope) else { return false }
            setStatusMessage(L10n.format("ui.review_started_for_value_value", latestSession.title, reviewTargetDescription(normalizedTarget)))
            return true
        } catch {
            guard isSessionActionHostCurrent(scope) else { return false }
            reportOperationFailure(error) { L10n.format("ui.review_startup_failed_value", $0) }
            return false
        }
    }

    /// 保留旧入口，避免已有调用方在 UI 升级期间产生行为变化。
    @discardableResult
    func reviewTargetDescription(_ target: CodexAppServerReviewTarget) -> String {
        switch target {
        case .uncommittedChanges:
            return L10n.text("ui.changes_not_committed")
        case .baseBranch(let branch):
            return L10n.format("ui.changes_from_value", branch)
        case .commit(let sha, _):
            return L10n.format("ui.submit_value", sha)
        case .custom:
            // validatedInlineTarget 已拒绝 custom；保留分支是为了让枚举扩展时编译器继续提示。
            return L10n.text("ui.custom_goal")
        }
    }

    func sessionReminder(for sessionID: SessionID) -> SessionReminder? {
        sessionRemindersByID[sessionID]
    }

    func scheduleSessionReminder(_ session: AgentSession, after interval: TimeInterval, now: Date = Date()) async {
        guard interval > 0 else {
            // 非法或已过的目标时间不能被 max(60, interval) 悄悄改成新的提醒；同时清掉同会话旧状态。
            let removed = sessionRemindersByID.removeValue(forKey: session.id) != nil
            if removed {
                saveSessionReminders()
            }
            sessionReminderScheduler.cancel(
                sessionID: session.id,
                profileID: appStore.notificationRoutingProfileID
            )
            setStatusMessage(L10n.format("ui.the_reminder_time_has_passed_and_the_reminder", session.title))
            return
        }
        let boundedInterval = max(60, interval)
        let reminder = SessionReminder(
            sessionID: session.id,
            title: session.title,
            fireAt: now.addingTimeInterval(boundedInterval),
            createdAt: now
        )
        guard !reminder.isDue(now: now) else {
            sessionRemindersByID.removeValue(forKey: session.id)
            saveSessionReminders()
            sessionReminderScheduler.cancel(
                sessionID: session.id,
                profileID: appStore.notificationRoutingProfileID
            )
            setStatusMessage(L10n.format("ui.the_reminder_time_has_passed_and_the_reminder", session.title))
            return
        }
        sessionRemindersByID[session.id] = reminder
        saveSessionReminders()

        do {
            // 先持久化，再尽力交给系统通知；即使用户未授权通知，侧栏仍能显示提醒状态。
            let route = SessionNotificationRoute.current(
                profileID: appStore.notificationRoutingProfileID,
                projectID: session.projectID,
                sessionID: session.id
            )
            switch try await sessionReminderScheduler.schedule(reminder, route: route) {
            case .scheduled:
                setStatusMessage(L10n.format("ui.reminder_value_has_been_set", session.title))
            case .permissionDenied:
                setStatusMessage(L10n.text("ui.the_in_app_reminder_has_been_saved_the"))
            }
        } catch {
            reportOperationFailure(error) { L10n.format("ui.reminder_saved_but_notification_scheduling_failed_value", $0) }
        }
    }

    func clearSessionReminder(_ session: AgentSession) {
        sessionRemindersByID.removeValue(forKey: session.id)
        saveSessionReminders()
        sessionReminderScheduler.cancel(
            sessionID: session.id,
            profileID: appStore.notificationRoutingProfileID
        )
        setStatusMessage(L10n.format("ui.reminder_cleared_value", session.title))
    }

    func isWorkspaceUnavailable(_ projectID: String) -> Bool {
        unavailableWorkspaceIDs.contains(projectID)
    }

    // 用户在 Mac 上恢复目录或修好配置后，点“重试”重新校验并加载；resolve 通过即自动清除不可用标记。
    func retryWorkspace(_ project: AgentProject) async {
        clearWorkspaceUnavailable(project.id)
        setErrorMessage(nil)
        await refreshSessions(forProjectID: project.id)
    }

    func toggleProjectExpansion(_ project: AgentProject) async {
        let workspace = ensureWorkspace(for: project)
        if expandedProjectIDs.contains(workspace.id) {
            removeExpandedProjectID(workspace.id)
            removeShowingAllSessionProjectID(workspace.id)
            return
        }

        insertExpandedProjectID(workspace.id)
        if selectedProjectID != workspace.id {
            _ = commitSelection(
                projectID: workspace.id,
                sessionID: nil,
                reason: .invalidation
            )
            setErrorMessage(nil)
            disconnectWebSocket()
        }
#if DEBUG
        guard !isDebugWorkbenchUISeedActive else {
            setStatusMessage(L10n.format("ui.debug_ui_sample_expanded_value", project.name))
            return
        }
#endif
        await refreshSessions(forProjectID: workspace.id)
    }

    func toggleSessionListExpansion(projectID: String) async {
        let currentLimit = sessionVisibleLimit(forProjectID: projectID)
        let loadedCount = sessions(forProjectID: projectID).count
        let isFullyExpanded = currentLimit > Self.sessionPreviewLimit &&
            currentLimit >= loadedCount &&
            !canLoadMoreSessions(projectID: projectID)

        if isFullyExpanded {
            setSessionVisibleLimit(nil, forProjectID: projectID)
            return
        }

        let nextLimit = currentLimit + Self.sessionExpansionStep
        setSessionVisibleLimit(nextLimit, forProjectID: projectID)
        if canLoadMoreSessions(projectID: projectID), nextLimit >= loadedCount {
            await loadMoreSessions(projectID: projectID)
        }
    }

    func loadMoreSessions(projectID: String) async {
        var projectID = projectID
        guard let workspace = ensureWorkspaceForKnownProjectID(projectID) else {
            return
        }
        projectID = workspace.id
        let generation = appStore.connectionGeneration
        prepareSessionListForCurrentRoute()
        guard let cursor = sessionPageCursorByProjectID[projectID],
              canLoadMoreSessions(projectID: projectID),
              sessionPageLoadingTokenByProjectID[projectID] == nil
        else {
            return
        }
        let lease: ProjectsGitHostLease
        do {
            lease = try captureProjectsGitHostLease()
        } catch {
            setErrorMessage(for: error, origin: .connectionProbe)
            return
        }
        var requestToken: Int?
        do {
            let runtimeProvider = try await primarySessionRuntimeProvider(client: lease.client)
            guard generation == appStore.connectionGeneration else { return }
            requestToken = beginSessionPageRequest(projectID: projectID)
            let continuationRead = beginIndependentSessionListRequest(
                for: workspace, hostScope: lease.scope, runtimeProvider: runtimeProvider
            )
            defer {
                if isProjectsGitHostCurrent(lease) {
                    finishSessionPageRequest(projectID: projectID, token: requestToken ?? 0)
                }
            }
            let page = try await sessionListPageFillingPresentationWindow(
                client: lease.client,
                workspace: workspace,
                runtimeProvider: runtimeProvider,
                cursor: cursor,
                limit: Self.expandedSessionPageLimit,
                consistency: .fastIndexed,
                source: .workspaceLoadMore,
                expectedHostScope: lease.scope,
                // 翻页要补的是新根会话；服务端边界漂移造成的重复 ID 不能占满下一页额度。
                excludingListableSessionIDs: Set(sessions(forProjectID: projectID).map(\.id)),
                // 新的刷新/分页 token 取代旧请求后，旧 cursor 链必须在下一页前停止。
                isRequestCurrent: { [weak self] in
                    guard let self, let requestToken, continuationRead.workspaceIsValid else {
                        return false
                    }
                    return self.isCurrentSessionPageRequest(projectID: projectID, token: requestToken)
                }
            )
            guard generation == appStore.connectionGeneration, canApplyProjectsGitResult(lease), continuationRead.accepts(page),
                  isCurrentSessionPageRequest(projectID: projectID, token: requestToken ?? 0) else {
                return
            }
            mergeFastIndexedSessionPagePreservingAuthoritativeFields(
                sessions(page, in: workspace),
                workspace: workspace,
                runtimeProvider: runtimeProvider
            )
            updateSessionPageState(projectID: projectID, page: page, requestedCursor: cursor)
            // 显示更多也可能从弱索引补认既有 root 的 child 身份。必须在推进到本轮安全
            // continuation 之后再失效首屏完成态，让视图自动用该游标补齐，而不是退回旧边界。
            invalidateAuthoritativeWorkspaceSessionPresentationCompletionIfNeeded(
                workspace: workspace,
                runtimeProvider: runtimeProvider
            )
            sessionProjectsWithAdditionalPages.insert(projectID)
            clearWorkspaceUnavailable(projectID)
            setErrorMessage(nil)
        } catch {
            guard generation == appStore.connectionGeneration, canApplyProjectsGitResult(lease), !isCancellationError(error) else { return }
            if let requestToken,
               !isCurrentSessionPageRequest(projectID: projectID, token: requestToken) {
                return
            }
            setErrorMessage(for: error, origin: .connectionProbe)
        }
    }

    func refreshSelectedProjectSessions(showLoading: Bool = true) async {
        guard let selectedProjectID else {
            return
        }
        await refreshSessions(
            forProjectID: selectedProjectID,
            showLoading: showLoading,
            consistency: showLoading ? .authoritative : .fastIndexed
        )
    }

    /// 同一台电脑只启动一次计时；目录失败时也在三秒后放行。
    func scheduleInitialSessionLibraryGateTimeout(profileID: String) {
        guard !settledInitialSessionLibraryProfileIDs.contains(profileID),
              initialSessionLibraryGateTimeoutScheduledProfileIDs.insert(profileID).inserted else { return }
        let delay = UInt64(initialSessionLibraryGateTimeout * 1_000_000_000)
        Task { @MainActor [weak self] in
            await self?.sessionListSleep(delay)
            // 取消配对会移除计时记录；迟到的计时不能重新放回已删除电脑。
            guard self?.initialSessionLibraryGateTimeoutScheduledProfileIDs.contains(profileID) == true else { return }
            self?.settleInitialSessionLibrary(profileID: profileID)
        }
    }

    func performSessionLibraryIndexRefresh(
        jobID: UUID,
        onlyRuntime: String?,
        authoritative: Bool,
        hostScope: HostScope,
        pull: SessionLibraryPull?,
        firstPage: SessionLibrarySignal
    ) async {
#if DEBUG
        guard !isDebugWorkbenchUISeedActive else { return }
#endif
        // 后台没有可用的 Runtime bundle；被取消的遍历也不算刷新过，回前台的轮询才会从首页重走（#792）。
        guard appStore.activeHostScope == hostScope, !isAppInBackground else { return }
        settlePreviousDiscoveryBeforeRefresh()
        let generation = appStore.connectionGeneration
        var succeededRequestCount = 0
        var coverage = SessionLibraryCoverage()
        defer {
            if appStore.activeHostScope == hostScope, appStore.connectionGeneration == generation,
               !Task.isCancelled, sessionLibraryIndexRefreshJob?.id == jobID {
                let now = sessionListNow()
                if onlyRuntime == nil, succeededRequestCount > 0 { lastSessionLibraryIndexRefreshAt = now }
                for runtime in coverage.responded.subtracting(coverage.incomplete) {
                    sessionLibrarySuccessAt[runtime] = now
                }
                if let onlyRuntime {
                    sessionLibraryRetryAt[onlyRuntime] = nil
                } else {
                    sessionLibraryRetryAt.removeAll()
                }
                for runtime in coverage.incomplete {
                    sessionLibraryRetryAt[runtime] = now.addingTimeInterval(15)
                }
            }
        }
        // 全局“最近历史”以 8 条为基础，并有界补入派生只读会话；“进行中”不能沿用数量限制。
        // 每个工作区读取标准 20 条轻量索引，不加载消息正文，在可见性和弱网成本间取 MVP 平衡。
        var workspaces = recentWorkspaces
        let priorityID = pull.flatMap { $0.workspaceID ?? selectedProjectID }
        if let id = priorityID, !workspaces.contains(where: { $0.id == id }),
           let selected = ensureWorkspaceForKnownProjectID(id) {
            workspaces.insert(selected, at: 0)
        }
        let consistency: SessionListConsistency = authoritative ? .authoritative : .fastIndexed
        guard let client = try? clientFactory() else {
            return
        }

        var primaryRuntimeProvider: String?
        if onlyRuntime == nil {
            scheduleInitialSessionLibraryGateTimeout(profileID: hostScope.profileID)
            if !authoritative {
                primaryRuntimeProvider = try? await primarySessionRuntimeProvider(client: client)
            }
        }
        guard !Task.isCancelled, !isAppInBackground, appStore.activeHostScope == hostScope,
              appStore.connectionGeneration == generation, let job = sessionLibraryIndexRefreshJob, job.id == jobID else { return }
        // 复用补页监听，入口已限定当前连接；旧任务退出时只撤下自己的监听。
        let pages = job.pages
        prepareCodexSyncScope()
        codexSessionSync.collectingPages[jobID] = { [weak self, weak pages] id, value in
            guard let self, !self.isAppInBackground, self.appStore.activeHostScope == hostScope,
                  self.appStore.connectionGeneration == generation,
                  let job = self.sessionLibraryIndexRefreshJob, job.id == jobID, !job.task.isCancelled else { return }
            pages?.collect(id, value, in: self)
        }
        defer { codexSessionSync.collectingPages[jobID] = nil }

        // 所有工作区先确认目录归属，浏览来源优先；只移动原有补查，不重复请求。
        let priorityScope = sessionLibraryPriorityScope
        let visibleWorkspace = workspaces.first { $0.id == priorityID }
        let priorityWorkspace = visibleWorkspace ?? workspaces.first { workspace in
            priorityScope?.hostScope == hostScope
                && priorityScope?.workspaceID == workspace.id
                && priorityScope?.workspacePath == standardizedSessionListPath(workspace.path)
        }
        let orderedWorkspaces = (priorityWorkspace.map { [$0] } ?? [])
            + workspaces.filter { $0.id != priorityWorkspace?.id }
        var needsFirstLibraryContent = !sessions.contains(where: isListableLiveSession)
        let priorityWorkspaceNeedsContent = priorityWorkspace.map { workspace in
            !directoryScopedSessionsUnsorted(
                workspaceID: workspace.id,
                runtimeProviders: RuntimeFeatureSupport.runtimeProviders
            ).contains(where: isListableLiveSession)
        } ?? false
        var directoryPhaseSessionIDs: Set<SessionID> = []
        // 只在同一轮后台索引内合并握手失败。下一轮、手动重试和其他助手不共用此状态。
        var skippedRuntimes = Set(RuntimeFeatureSupport.runtimeProviders.filter {
            onlyRuntime != nil && $0 != onlyRuntime
        })
        for workspace in orderedWorkspaces {
            guard appStore.activeHostScope == hostScope,
                  appStore.connectionGeneration == generation, !isAppInBackground,
                  !Task.isCancelled else { return }
            var needsPriorityContent = workspace.id == priorityWorkspace?.id && priorityWorkspaceNeedsContent
            let outcome = await refreshDirectoryScopedSessionLibrary(
                workspace: workspace,
                consistency: consistency,
                restartFromFirst: authoritative,
                preferredRuntimeProvider: pull?.runtime ?? (workspace.id == priorityWorkspace?.id ? priorityScope?.runtimeProvider : nil),
                primaryRuntimeProvider: primaryRuntimeProvider,
                client: client,
                hostScope: hostScope,
                generation: generation,
                skippingRuntimes: skippedRuntimes.union(coverage.directoryTimeouts),
                coverage: coverage
            ) { entry in
                pages.addDirectoryEntry(entry)
                if let pull, !firstPage.fired,
                   (pull.workspaceID == nil || pull.workspaceID == workspace.id),
                   (pull.runtime == nil || pull.runtime == entry.runtimeProvider),
                   self.hasListableSessionLibraryPage(entry) {
                    self.commitOrDeferSessionLibraryDirectoryBatch(
                        pages.takeDirectory(), hostScope: hostScope, generation: generation,
                        consistency: consistency, restartsFromFirst: true, settlement: .firstUsablePage
                    )
                    needsFirstLibraryContent = false
                    needsPriorityContent = false
                    self.receivedLibraryFirstPage(firstPage)
                    return
                }
                // 首个可展示的运行时页立即提交，不等待同目录的其它通道或后续目录。
                guard needsFirstLibraryContent || needsPriorityContent,
                      self.hasListableSessionLibraryPage(entry) else { return }
                if needsFirstLibraryContent, self.sessions.contains(where: self.isListableLiveSession) {
                    needsFirstLibraryContent = false
                }
                if needsPriorityContent, self.directoryScopedSessionsUnsorted(
                    workspaceID: workspace.id,
                    runtimeProviders: RuntimeFeatureSupport.runtimeProviders
                ).contains(where: self.isListableLiveSession) {
                    needsPriorityContent = false
                }
                guard needsFirstLibraryContent || needsPriorityContent else { return }
                self.commitOrDeferSessionLibraryDirectoryBatch(
                    pages.takeDirectory(),
                    hostScope: hostScope,
                    generation: generation,
                    consistency: consistency,
                    restartsFromFirst: authoritative,
                    settlement: onlyRuntime == nil ? .firstUsablePage : nil
                )
            }
            guard appStore.activeHostScope == hostScope,
                  appStore.connectionGeneration == generation, !isAppInBackground,
                  !Task.isCancelled else { return }
            coverage = outcome.coverage
            skippedRuntimes.formUnion(coverage.paused)
            settleLibraryRuntimes(coverage.paused)
            directoryPhaseSessionIDs.formUnion(outcome.fetchedSessionIDs)
            succeededRequestCount += outcome.succeededRequestCount
        }
        guard appStore.activeHostScope == hostScope,
              appStore.connectionGeneration == generation, !Task.isCancelled else { return }

        if pages.hasDirectoryEntries {
            commitOrDeferSessionLibraryDirectoryBatch(
                pages.takeDirectory(), hostScope: hostScope, generation: generation,
                consistency: consistency, restartsFromFirst: authoritative,
                settlement: onlyRuntime == nil && succeededRequestCount > 0 ? .completedDirectoryPhase : nil
            )
        }
        if !orderedWorkspaces.isEmpty, timedOutLibraryPull != nil { timedOutLibraryPull = nil }
        if succeededRequestCount > 0, pull?.runtime == nil { firstPage.fire() }
        let previewChecks = authoritative ? globalPreviewChecks(afterTimeouts: coverage.directoryTimeouts) : []
        skippedRuntimes.formUnion(coverage.directoryTimeouts.subtracting(previewChecks))
        settleLibraryRuntimes(skippedRuntimes)

        // 再用最多 4 页、每页 50 条的有界全局发现补齐外部 Worktree。
        // agentd 返回的每一项都已经过项目、browse_root 与 git common-dir 裁剪；
        // iOS 只消费 opaque cursor，不接触上游全局 cursor。
        //
        // 每条 runtime 各跑一趟独立遍历：cursor 流互不交织，结果并进同一份
        // discoveredSessionIDs 由 canonical sessions 统一归并，因此不需要跨 Runtime
        // 的排序状态机。撤权按已完整遍历的 runtime 结算，不能把其他通道刚发现的
        // 会话当成“已不存在”删掉。
        do {
            let discoveryRead = beginWorkspaceTrackingRead()
            let controlledIDsBeforeTraversal = controlledGlobalSessionIDs
            var discoveredSessionIDs: Set<SessionID> = []
            // 撤权按 runtime 独立结算：Claude bridge 未启用或不健康是常态，
            // 不能因为它那趟没走完，就让已经完整遍历的 Codex 永远撤不掉
            // 已删除的会话（反之亦然）。
            var discoveredByRuntime: [String: Set<SessionID>] = [:]
            var completedRuntimes: Set<String> = []
            var incompleteGlobalRuntimes: Set<String> = []
            // 各渠道先取第一页再补后续页，避免 Claude 首屏排在 Codex 四页之后。
            // 只在首轮与遍历结束时发布，兼顾首屏速度和隐藏 Tab 的重算成本。
            var cursorsByRuntime: [String: String] = [:]
            var cursorRestartedRuntimes: Set<String> = []
            // 4 页上限按渠道计，cursor 失效从首页重走时重新计数，重走的遍历也能走完（#792）。
            var pageCountByRuntime: [String: Int] = [:]
            // 仅观测：各渠道下一次请求的 0-based 逻辑页索引；保留 pageCountByRuntime 作为 4 次请求预算，
            // same_page_retry 即使网关签发指向原页的新 opaque cursor 也不递增。
            var observedPageIndexByRuntime: [String: Int] = [:]
            // 旧 agentd 的能力缓存只跳过 Codex，其他渠道仍须独立发现。
            var pendingRuntimes = RuntimeFeatureSupport.runtimeProviders.filter {
                !skippedRuntimes.contains($0) && ($0 != "codex" || !controlledGlobalDiscoveryUnavailable)
            }
            if let runtime = pull?.runtime, let index = pendingRuntimes.firstIndex(of: runtime) {
                pendingRuntimes.remove(at: index)
                pendingRuntimes.insert(runtime, at: 0)
            }
            var round = 0
            while !pendingRuntimes.isEmpty {
                var continuingRuntimes: [String] = []
                @MainActor func fetchGlobal(_ runtimeProvider: String) async {
                    defer {
                        if sessionLibraryIndexRefreshJob?.id == jobID, !continuingRuntimes.contains(runtimeProvider) {
                            settleLibraryRuntimes([runtimeProvider])
                        }
                    }
                    let cursor = cursorsByRuntime[runtimeProvider]
                    guard appStore.activeHostScope == hostScope,
                          appStore.connectionGeneration == generation, !Task.isCancelled else { return }
                    let hostRequestStartedAt = sessionListNow()
                    do {
                        let archiveSnapshot = archiveReconciliationSnapshot(consistency: consistency)
                        let globalPageContext = WorkspaceSwipeSignpost.RPCContext(
                            workspaceID: "",
                            runtime: runtimeProvider,
                            mode: .background,
                            pageIndex: observedPageIndexByRuntime[runtimeProvider, default: 0],
                            attemptKind: .primary,
                            isRetry: false
                        )
                        let page = try await requestSessionListPage(
                            scope: hostScope, workspace: nil, runtime: runtimeProvider
                        ) {
                            try await WorkspaceSwipeSignpost.$rpcContext.withValue(globalPageContext) {
                                try await client.controlledGlobalSessionsPage(
                                    runtimeProvider: runtimeProvider,
                                    cursor: cursor,
                                    limit: 50
                                )
                            }
                        }
                        guard appStore.activeHostScope == hostScope,
                              appStore.connectionGeneration == generation,
                              !Task.isCancelled else { return }
                        coverage.recordPage(page, runtime: runtimeProvider)
                        if SessionLibraryCoverage.isIncomplete(page) {
                            incompleteGlobalRuntimes.insert(runtimeProvider)
                        }
                        let currentRows = page.sessions.filter { canApplyDiscoveredSession($0, from: discoveryRead) }
                        reconcileArchivedSessions(currentRows, snapshot: archiveSnapshot)
                        recordCarStatusHostObservation(at: sessionListNow())
                        reconcileConnectionStatusAfterBusinessSuccess(hostScope: hostScope)
                        let pageSessionIDs = Set(page.sessions.map(\.id))
                        discoveredSessionIDs.formUnion(pageSessionIDs)
                        discoveredByRuntime[runtimeProvider, default: []].formUnion(pageSessionIDs)
                        pages.addGlobalPage(SessionsPage(sessions: page.sessions, requestedAt: hostRequestStartedAt))
                        if let pull, !firstPage.fired,
                           pull.runtime == nil || pull.runtime == runtimeProvider,
                           currentRows.contains(where: {
                               (pull.workspaceID == nil || pull.workspaceID == $0.projectID) && isListableSession($0)
                           }) {
                            commitOrDeferControlledGlobalSessions(
                                pages.globalSnapshot(), ids: discoveredSessionIDs, revokedSessionIDs: [],
                                settledControlledGlobalIDs: nil, hostScope: hostScope, generation: generation,
                                authoritative: true, discoveryRead: discoveryRead
                            )
                            receivedLibraryFirstPage(firstPage)
                        }
                        pageCountByRuntime[runtimeProvider, default: 0] += 1
                        observedPageIndexByRuntime[runtimeProvider, default: 0] &+= SessionListMeta.observedPageIndexDelta(
                            listMeta: page.listMeta,
                            previousCursor: cursor,
                            nextCursor: page.nextCursor,
                            hasMore: page.hasMore,
                            isControlledGlobal: true,
                            observedAdvancedPageCount: page.observedAdvancedPageCount
                        )
                        succeededRequestCount += 1
                        guard page.hasMore,
                              let nextCursor = page.nextCursor,
                              nextCursor != cursor,
                              !previewChecks.contains(runtimeProvider),
                              pageCountByRuntime[runtimeProvider, default: 0] < 4 else {
                            if !page.hasMore, !incompleteGlobalRuntimes.contains(runtimeProvider) {
                                completedRuntimes.insert(runtimeProvider)
                            }
                            return
                        }
                        cursorsByRuntime[runtimeProvider] = nextCursor
                        continuingRuntimes.append(runtimeProvider)
                    } catch {
                        guard appStore.activeHostScope == hostScope,
                              appStore.connectionGeneration == generation,
                              !Task.isCancelled else {
                            // Host 已切换或任务已取消：旧 Host 的迟到错误不得污染新 Host 证据。
                            return
                        }
                        if cursor != nil,
                           error is ControlledGlobalListCursorExpiredError,
                           cursorRestartedRuntimes.insert(runtimeProvider).inserted {
                            // 连接换代后 cursor 已失效（#792）：本渠道从首页重走一次，不当作普通失败。
                            // 已见的会话仍算本轮证据，撤权照旧只认完整遍历。
                            cursorsByRuntime[runtimeProvider] = nil
                            pageCountByRuntime[runtimeProvider] = 0
                            incompleteGlobalRuntimes.remove(runtimeProvider)
                            observedPageIndexByRuntime[runtimeProvider] = 0
                            continuingRuntimes.append(runtimeProvider)
                            return
                        }
                        // 旧 agentd 对 Codex 无 cwd thread/list 的能力拒绝只缓存 Codex。
                        // 其他 runtime 仍须在本轮和后续刷新中继续各走自己的目录。
                        if round == 0, runtimeProvider == "codex", isControlledGlobalDiscoveryUnavailable(error) {
                            controlledGlobalDiscoveryUnavailable = true
                        }
                        // 本轮跳过可选通道，不代表宿主传输失败，也不能结算该通道的旧会话。
                        if (error as? HarnessNativeUnavailableError) == .directoryNotConfigured { return }
                        coverage.recordFailure(error, runtime: runtimeProvider, directory: false)
                        if !isCancellationError(error) {
                            if Self.carStatusHostDidRespond(to: error) {
                                recordCarStatusHostObservation(at: sessionListNow())
                            } else {
                                invalidateCarStatusHostObservation(ifNotNewerThan: hostRequestStartedAt)
                            }
                        }
                    }
                }
                await visitLibraryRuntimes(pendingRuntimes, concurrently: pull != nil, operation: fetchGlobal)
                guard !Task.isCancelled, appStore.activeHostScope == hostScope,
                      appStore.connectionGeneration == generation else { return }
                pendingRuntimes = continuingRuntimes
                if round == 0, !pendingRuntimes.isEmpty {
                    // 首屏仅增加已确认的结果。删除旧会话仍在各渠道完整遍历后统一结算。
                    commitOrDeferControlledGlobalSessions(
                        pages.globalSnapshot(),
                        ids: discoveredSessionIDs,
                        revokedSessionIDs: [],
                        settledControlledGlobalIDs: nil,
                        hostScope: hostScope,
                        generation: generation,
                        authoritative: authoritative,
                        discoveryRead: discoveryRead
                    )
                }
                round += 1
            }
            guard appStore.activeHostScope == hostScope,
                  appStore.connectionGeneration == generation,
                  !Task.isCancelled else { return }
            var revokedSessionIDs: Set<SessionID> = []
            var settledIDs: Set<SessionID>?
            if !completedRuntimes.isEmpty {
                // 完整遍历是删除旧授权 ID 的唯一证据；分页上限、重复 cursor 或错误时
                // 只合并本次已见项，避免把尚未扫到的外部 Worktree 从列表误删。
                //
                // 归属未知的旧 ID（会话已不在 store 里，无从判断 runtime）保守保留：
                // 宁可多留一条，也不要因为归属判断不了而误删别的 runtime 的会话。
                let runtimeBySessionID = Dictionary(
                    sessions.map { ($0.id, Self.normalizedRuntimeProvider($0.runtimeProvider)) },
                    uniquingKeysWith: { first, _ in first }
                )
                let revokedGlobalSessionIDs = controlledIDsBeforeTraversal.filter { sessionID in
                    guard let runtime = runtimeBySessionID[sessionID],
                          completedRuntimes.contains(runtime) else {
                        return false
                    }
                    return !(discoveredByRuntime[runtime]?.contains(sessionID) ?? false)
                }
                // 全局发现资格仍撤销；本轮目录返回或主渠道复用的行继续按工作区展示。
                // 目录补查前移后必须保留这份结果，不能再请求一次来恢复它。
                revokedSessionIDs = revokedGlobalSessionIDs.subtracting(directoryPhaseSessionIDs)
                let retainedFromUnsettledRuntimes = controlledIDsBeforeTraversal
                    .subtracting(revokedGlobalSessionIDs)
                settledIDs = discoveredSessionIDs.union(retainedFromUnsettledRuntimes)
            }
            commitOrDeferControlledGlobalSessions(
                pages.globalSnapshot(),
                ids: discoveredSessionIDs,
                revokedSessionIDs: revokedSessionIDs,
                settledControlledGlobalIDs: settledIDs,
                hostScope: hostScope,
                generation: generation,
                authoritative: authoritative,
                discoveryRead: discoveryRead
            )
        }


    }

    func isControlledGlobalDiscoveryUnavailable(_ error: Error) -> Bool {
        // 网关限流文案也带有 thread/method，不能把临时拒绝记为永久能力缺失。
        guard sessionListPolicyFailure(from: error) == nil else { return false }
        let message = error.localizedDescription.lowercased()
        return message.contains("thread/list")
            && (message.contains("cwd")
                || message.contains("method")
                || message.contains("unsupported")
                || message.contains("not supported"))
    }

    func applyNetworkReachabilityStatus(_ update: NetworkPathStatusUpdate) {
        // MainActor 上只接收最新观察序号。即使旧 Task 晚到，也不能把较新的在线状态覆盖成离线。
        guard update.sequence > lastAppliedNetworkPathSequence else {
            return
        }
        lastAppliedNetworkPathSequence = update.sequence
        let status = update.status
        let previousStatus = networkReachabilityStatus
        let previousSignature = lastNetworkPathSignature
        if let signature = update.pathSignature {
            lastNetworkPathSignature = signature
        } else if status == .unsatisfied {
            lastNetworkPathSignature = nil
        }

        if status == previousStatus {
            guard status == .satisfied,
                  let previousSignature,
                  let nextSignature = update.pathSignature,
                  previousSignature.hasMeaningfulRouteChange(to: nextSignature) else {
                return
            }
            networkPathGeneration += 1
            networkRecoveryTask?.cancel()
            networkRecoveryTask = nil
            guard !isAppInBackground,
                  connectionTermination == nil,
                  !appStore.requiresRePairing,
                  appStore.isConfigured else {
                return
            }
            invalidateSessionLibraryForNetworkChange()
            scheduleNetworkPathChangeRecovery()
            return
        }

        networkReachabilityStatus = status
        networkPathGeneration += 1
        networkRecoveryTask?.cancel()
        networkRecoveryTask = nil

        if status == .unsatisfied {
            invalidateSessionLibraryForNetworkChange()
            // 网络已明确不可用时立即结束搜索 loading，并用 generation 阻止 transport 的迟到响应落地。
            cancelRemoteSessionSearchRequestsPreservingResults()
            suspendExternalLiveSync()
            // 访问码失效是更高优先级的确定性终态，离线提示不能覆盖重新配对指引。
            guard connectionTermination == nil, !appStore.requiresRePairing else {
                cancelWebSocketReconnect(resetAttempts: false)
                return
            }
            stopAllQueuedSessionMonitoring(preservingReconnectBudget: true)
            // 重连退避中的空闲会话没有活动 socket，先接管它的订阅意图，再由挂起逻辑取消定时器。
            suspendWebSocketForNetworkLoss()
            setStatusMessage(L10n.text("ui.the_network_is_unavailable_and_will_automatically_reconnect_682354fa"), presentation: .silent)
            return
        }

        let shouldRecover = previousStatus == .unsatisfied
            || (previousStatus == .unknown
                && (networkSuspendedSessionID != nil || errorMessage != nil))
        guard status == .satisfied,
              shouldRecover,
              !isAppInBackground,
              connectionTermination == nil,
              !appStore.requiresRePairing else {
            return
        }
        // unknown 是 NWPathMonitor 首次回调前的正常状态；健康冷启动不重复刷新。
        scheduleNetworkRecovery()
    }

    var needsTailcatRouteForNetworkRecovery: Bool {
        appStore.isConfigured && appStore.isTailcatExperimentModeEnabled
            && appStore.tailcatExperimentEndpoint == nil && tailcatExperimentController != nil
            && inFlightConnectionChangeGeneration == nil
    }

    func scheduleNetworkRecovery() {
        networkRecoveryTask?.cancel()
        setStatusMessage(L10n.text("ui.the_network_has_been_restored_and_is_reconnecting"))
        let generation = networkPathGeneration
        let hostScope = appStore.activeHostScope
        networkRecoveryTask = Task { [weak self] in
            await self?.recoverAfterNetworkBecameAvailable(
                pathGeneration: generation,
                hostScope: hostScope
            )
        }
    }

    func scheduleNetworkPathChangeRecovery() {
        networkRecoveryTask?.cancel()
        let generation = networkPathGeneration
        let hostScope = appStore.activeHostScope
        networkRecoveryTask = Task { [weak self] in
            await self?.recoverAfterNetworkPathChange(
                pathGeneration: generation,
                hostScope: hostScope
            )
        }
    }

    /// 在 `status` 持续 `.satisfied` 但发生网卡/VPN/网关切换时执行防抖轻恢复：
    /// 验证或重建 Tailcat 隧道、主动探活淘汰半开 WebSocket，并补刷当前工作区会话列表。
    func recoverAfterNetworkPathChange(
        pathGeneration: Int,
        hostScope: HostScope
    ) async {
        await recoverNetworkTraffic(pathGeneration: pathGeneration, hostScope: hostScope, changedPath: true)
    }

    func recoverAfterNetworkBecameAvailable(
        pathGeneration: Int,
        hostScope: HostScope
    ) async {
        await recoverNetworkTraffic(pathGeneration: pathGeneration, hostScope: hostScope, changedPath: false)
    }

    private func recoverNetworkTraffic(pathGeneration: Int, hostScope: HostScope, changedPath: Bool) async {
        let initialRoute = ConnectionProbeScope(appStore)
        let usesTunnel = appStore.isTailcatExperimentModeEnabled
        let observed = appStore.runningPreflight
        let selection = currentSelectionLease()
        func isCurrent() -> Bool {
            !Task.isCancelled && pathGeneration == networkPathGeneration
                && hostScope == appStore.activeHostScope && networkReachabilityStatus == .satisfied
                && !isAppInBackground && connectionTermination == nil && !appStore.requiresRePairing
                && (!changedPath || appStore.isConfigured)
                && (!usesTunnel || (inFlightConnectionChangeGeneration == nil
                    && appStore.isTailcatExperimentModeEnabled && isSelectionLeaseCurrent(selection)))
        }
        if changedPath, networkPathChangeDebounceNanoseconds > 0 {
            do {
                try await networkPathChangeSleep(networkPathChangeDebounceNanoseconds)
            } catch {
                return
            }
        }
        guard isCurrent(), initialRoute.canVerify(appStore) else { return }
        if !changedPath {
            markResumingTurnWaitStarted(
                for: networkSuspendedSessionID ?? appLifecycleSuspendedSessionID,
                overwrite: true
            )
        }

        if usesTunnel, let controller = tailcatExperimentController,
           changedPath || appStore.tailcatExperimentEndpoint == nil {
            guard await controller.recoverRouteAfterNetworkPathChange(appStore: appStore),
                  isCurrent(), initialRoute.canVerifyAfterRouteChange(appStore) else { return }
        }

        // 两种网络恢复都先确认当前隧道的网关和安装身份，再探活、恢复订阅和发送业务请求。
        let route = ConnectionProbeScope(appStore)
        let rebuiltTailcatRoute = usesTunnel && route.routeGeneration != initialRoute.routeGeneration
        func mayResumeTraffic() -> Bool {
            isCurrent() && route.canVerify(appStore)
                && (!usesTunnel || (appStore.runningPreflight?.scope != route && appStore.hasVerifiedActiveTailcatRoute))
        }
        if usesTunnel {
            guard await appStore.verifyTailcatForNetworkRecovery(route, observed: observed, isCurrent: isCurrent),
                  mayResumeTraffic() else { return }
        }
        // 从离线恢复时本地端点也可能没有变化。复用已有探测，不打断仍在传输的会话。
        await appStore.probeActiveRuntimeConnections(timeout: 3)
        guard mayResumeTraffic() else { return }

        resumeNativeHarnessHostEvents()
        let isConnectionFailed: Bool
        if case .failed = appStore.connectionStatus {
            isConnectionFailed = true
        } else {
            isConnectionFailed = false
        }
        async let verified: Void = verifyRecoveredDirectRoute(
            ifNeeded: changedPath && !usesTunnel && isConnectionFailed
        )
        if !changedPath || networkSuspendedSessionID != nil || appLifecycleSuspendedSessionID != nil {
            await resumeNetworkTraffic(reloadWorkspaceCatalog: rebuiltTailcatRoute) { mayResumeTraffic() }
        } else {
            if let session = selectedSession,
               !session.isLocalDraft,
               canControlSession(session),
               session.isRunning,
               !hasRejectedSessionConnection(sessionID: session.id),
               webSocketStatus != .connected || webSocketReconnectTask != nil {
                cancelWebSocketReconnect(resetAttempts: false)
                connectWebSocket(
                    session,
                    isReconnectAttempt: true,
                    replayBufferedEvents: true,
                    allowNonRunning: false
                )
            }
            await reconcilePersistedQueuedTurns()
            guard mayResumeTraffic() else { return }
            ensureAllQueuedSessionMonitoring()
            if loadedWorkspaceCatalogScope != appStore.activeHostScope {
                await refreshUntilLoaded(maxWait: 10, autoAttach: true)
            } else if let selectedProjectID {
                await refreshSessions(
                    forProjectID: selectedProjectID,
                    showLoading: false,
                    reuseRecent: false,
                    consistency: .fastIndexed,
                    foregroundLease: currentSelectionLease()
                )
            } else {
                await refreshSessionLibraryIndex()
            }
        }
        await verified
        if mayResumeTraffic() {
            reconcileExternalLiveSyncForSelectedSession(triggerImmediateIfBusy: true)
        }
    }

    func suspendWebSocketForNetworkLoss(sessionID: SessionID? = nil) {
        let reconnectSessionID = sessionID
            ?? connectedSessionID
            ?? (webSocketReconnectTask == nil ? nil : selectedSessionID)
            ?? resumingTurnSessionID
            ?? appLifecycleSuspendedSessionID
        if let reconnectSessionID, sessionsByID[reconnectSessionID] != nil {
            networkSuspendedSessionID = reconnectSessionID
            appLifecycleSuspendedSessionID = nil
        }
        cancelWebSocketReconnect(resetAttempts: false)
        webSocketConnectionGeneration += 1
        let socket = webSocket
        webSocket = nil
        connectedSessionID = nil
        connectedHostScope = nil
        connectedCredentialFingerprint = nil
        socket?.disconnect()
        if let reconnectSessionID {
            markDispatchingQueuedTurnsNeedsConfirmation(
                sessionID: reconnectSessionID,
                message: L10n.text("ui.the_network_is_interrupted_and_the_sending_result")
            )
        }
        // 离线只是暂停传输：不清本地消息、running turn 排队、审批或补充信息状态。
        setWebSocketStatus(.disconnected)
    }

    private func verifyRecoveredDirectRoute(ifNeeded: Bool) async {
        if ifNeeded {
            _ = await appStore.preflightConnection()
        }
    }

    // 历史、列表请求挂起期间保留订阅意图，让后到的前台或联网恢复能接管。
    // 只有仍持有同一选择的恢复任务，才在真正建立订阅前消费它。
    func takeSuspendedWebSocket(for sessionID: SessionID, selection: SessionSelectionLease) -> Bool {
        guard selection.sessionID == sessionID, isSelectionLeaseCurrent(selection),
              appLifecycleSuspendedSessionID == sessionID || networkSuspendedSessionID == sessionID else {
            return false
        }
        appLifecycleSuspendedSessionID = nil
        networkSuspendedSessionID = nil
        return true
    }

    /// 回前台时若隧道重建失败，路径可能一直在线，不会再有联网回调消费挂起的订阅。
    /// 只补本次预检前的选择。路径恢复已有任务时先让它完成，避免重复读取历史和建连。
    func resumeSuspendedSessionAfterPreflight(
        selection: SessionSelectionLease,
        pathGeneration: Int,
        isCurrent: () -> Bool
    ) async {
        guard let sessionID = selection.sessionID, networkSuspendedSessionID == sessionID else { return }
        let routeGeneration = appStore.connectionGeneration
        func canResume() -> Bool {
            isCurrent() && isSelectionLeaseCurrent(selection)
                && pathGeneration == networkPathGeneration && !isNetworkUnavailable
                && routeGeneration == appStore.connectionGeneration
                && appStore.connectionStatus.isConnected && !isMissingTailcatEndpoint
        }
        guard canResume() else { return }
        await networkRecoveryTask?.value
        guard canResume(), networkSuspendedSessionID == sessionID, connectedSessionID == nil else { return }
        resumeNativeHarnessHostEvents()
        if await resumeNetworkSessions(isCurrent: canResume) {
            reconcileExternalLiveSyncForSelectedSession(triggerImmediateIfBusy: true)
        }
    }

    private func resumeNetworkSessions(isCurrent: () -> Bool) async -> Bool {
        let selection = currentSelectionLease()
        let reconnectSessionID = networkSuspendedSessionID ?? appLifecycleSuspendedSessionID
        let recoveryGeneration = beginRecoveryHistoryGeneration()
        if let reconnectSessionID,
           selectedSessionID == reconnectSessionID,
           let session = sessionsByID[reconnectSessionID] {
            let didReconcileHistorySnapshot = await reconcileHistoryForRecovery(
                sessionID: reconnectSessionID,
                generation: recoveryGeneration
            )
            guard isCurrent(), recoveryGeneration == recoveryHistoryGeneration else { return false }
            if takeSuspendedWebSocket(for: reconnectSessionID, selection: selection) {
                let latest = sessionsByID[reconnectSessionID] ?? session
                if !enterDesktopHeldModeWithoutWriterAttachIfNeeded(for: latest, refreshInBackground: true) {
                    // 历史成功后只补状态；失败时用完整回放补齐。
                    connectWebSocket(
                        latest,
                        isReconnectAttempt: true,
                        replayBufferedEvents: !didReconcileHistorySnapshot,
                        allowNonRunning: true
                    )
                }
            }
        }

        await reconcilePersistedQueuedTurns()
        guard isCurrent() else { return false }
        ensureAllQueuedSessionMonitoring()
        return true
    }

    private func resumeNetworkTraffic(reloadWorkspaceCatalog: Bool, isCurrent: () -> Bool) async {
        guard await resumeNetworkSessions(isCurrent: isCurrent) else { return }
        if reloadWorkspaceCatalog, loadedWorkspaceCatalogScope != appStore.activeHostScope {
            // 离线启动尚未加载工作区。连接恢复后补齐首屏和会话库。
            await refreshUntilLoaded(maxWait: 10, autoAttach: true)
            return
        }
        guard selectedProjectID != nil else {
            if !recentWorkspaces.isEmpty, canAutomaticallyRefreshSessionList {
                await refreshSessionLibraryIndexIfStale()
            }
            return
        }
        // 可见轮询在离线期间不会发 REST；恢复后补一次轻量刷新，不等待原轮询 sleep 到期。
        await refreshSelectedProjectSessions(showLoading: false)
    }
}
