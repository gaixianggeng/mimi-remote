import Foundation

// Runtime 使用量、连接配置、Turn、Goal、审批与队列发送共享同一协调边界。
extension SessionStore {
    func refreshCodexUsage() async {
        await refreshUsage(runtimeProvider: "codex")
    }

    func refreshClaudeUsage() async {
        await refreshUsage(runtimeProvider: "claude")
    }

    func refreshAgyUsage() async {
        await refreshUsage(runtimeProvider: "agy")
    }

    func refreshSelectedUsage() async {
        let runtimeProvider = selectedSession.map {
            Self.normalizedRuntimeProvider($0.runtimeProvider ?? $0.source)
        } ?? "codex"
        await refreshUsage(runtimeProvider: runtimeProvider)
    }

    func isRefreshingUsage(runtimeProvider: String) -> Bool {
        refreshingUsageRuntimeProviders.contains(Self.normalizedRuntimeProvider(runtimeProvider))
    }

    func refreshUsage(runtimeProvider: String, reportsErrors: Bool = true) async {
        let normalizedProvider = Self.normalizedRuntimeProvider(runtimeProvider)
        guard !refreshingUsageRuntimeProviders.contains(normalizedProvider) else {
            return
        }
        refreshingUsageRuntimeProviders.insert(normalizedProvider)
        defer { refreshingUsageRuntimeProviders.remove(normalizedProvider) }

        // 设置页 `.task` 随页面关闭取消时，不再继续占用 gateway，也不把取消
        // 当成全局错误展示；显式按钮任务仍由 Store 安全持有刷新状态。
        guard !Task.isCancelled else {
            return
        }
        do {
            let summary = try await clientFactory().refreshRateLimit(runtimeProvider: normalizedProvider)
            guard !Task.isCancelled else {
                return
            }
            guard let summary else {
                return
            }
            accountRateLimitsByRuntime[normalizedProvider] = summary
            if var session = selectedSession,
               Self.normalizedRuntimeProvider(session.runtimeProvider ?? session.source) == normalizedProvider {
                session.rateLimit = summary
                upsert(session)
            }
            // 账号接口是当前额度的权威结果。健康快照到达后，清理之前由瞬时
            // 429、过期错误文案等留下的额度告警，让输入框立即恢复可发送。
            if !summary.isExhausted,
               let errorMessage,
               CodexQuotaNotice.isRateLimitError(errorMessage) {
                setErrorMessage(nil)
            }
        } catch is CancellationError {
            return
        } catch {
            if reportsErrors {
                setErrorMessage(for: error)
            }
        }
    }

    /// 进入 Claude 会话时在后台触发 bridge 的 OAuth 单飞检查。bridge 自带 5 分钟缓存，
    /// 因此切换会话不会重复拉取；这里也不把预热失败升级成页面错误，真正发送仍保留
    /// 权威的 runtime 结果。
    func warmSelectedClaudeAuthentication() async {
        guard let session = selectedSession,
              Self.normalizedRuntimeProvider(session.runtimeProvider ?? session.source) == "claude"
        else {
            return
        }
        await refreshUsage(runtimeProvider: "claude", reportsErrors: false)
    }

    /// 刷新由谁发起（#738）。
    enum CurrentContextRefreshOrigin: Equatable {
        /// 顶栏、会话菜单「刷新当前会话」和用量刷新：用户自己发起的常规操作，内容已在页面上，
        /// 不出「正在加载完整历史」这类过渡卡片，成功也不弹提示。
        case routine
        /// 错误横幅「重新连接」、加载失败后的「重试」：用户点的控件会随之消失，必须继续看到
        /// 进行中的状态和结果，沿用原有的进度卡片与成功提示。
        case recovery
    }

    func refreshCurrentContext(origin: CurrentContextRefreshOrigin = .recovery) async {
#if DEBUG
        guard !isDebugWorkbenchUISeedActive else {
            setStatusMessage(L10n.text("ui.debug_ui_sample_will_not_connect_to_the"))
            return
        }
#endif
        guard let session = selectedSession else {
            await refreshAll(autoAttach: false)
            return
        }
        guard origin == .routine else {
            await refreshSelectedSessionContent(session)
            return
        }
        quietHistoryRefreshSessionIDs.insert(session.id)
        defer { quietHistoryRefreshSessionIDs.remove(session.id) }
        await refreshSelectedSessionContent(session)
    }

    func loadFullHistoryForSelectedSession() async {
        guard let session = selectedSession else {
            return
        }
        await refreshSelectedSessionContent(session, successStatusMessage: L10n.text("ui.full_history_loaded"), reason: .manualFull)
    }

    func loadSummaryHistoryForSelectedSession() async {
        guard let session = selectedSession else {
            return
        }
        _ = await loadHistory(
            for: session,
            quiet: false,
            loadMode: .economy,
            force: true,
            reason: .summaryChoice,
            successStatusMessage: L10n.text("ui.thumbnail_history_loaded")
        )
    }

    func dismissSelectedHistorySavingsNotice() {
        if let selectedSessionID {
            historySavingsNoticesBySessionID.removeValue(forKey: selectedSessionID)
        }
    }

    func dismissErrorMessage() {
        setErrorMessage(nil)
    }

    static let runtimeChannelCapabilityRefreshCooldown: TimeInterval = 30

    func refreshAppServerModelOptions(
        force: Bool = false,
        expectedHostScope: HostScope? = nil,
        channelCapabilityCooldown: TimeInterval = 0,
        refreshRuntimeCapabilities: Bool = true,
        now: Date = Date()
    ) async {
        let hostScope = expectedHostScope ?? appStore.activeHostScope
        guard !Task.isCancelled, canCheckRuntimeAvailability,
              appStore.activeHostScope == hostScope else { return }

        let capabilityCache = RuntimeChannelCapabilityRefreshCache.cache(for: self)
        let shouldSkipCapabilityProbe = !refreshRuntimeCapabilities || (
            !force && capabilityCache.isFresh(for: hostScope, ttl: channelCapabilityCooldown, now: now)
                && hasFreshNativeHarnessAvailability(for: hostScope, at: now)
        )
        if shouldSkipCapabilityProbe {
            restoreNativeHarnessHostEvents(now: now)
            if let appServerModelOptionsLastRefresh, now.timeIntervalSince(appServerModelOptionsLastRefresh) < 300 {
                return
            }
        }
        guard appServerModelRefreshLease?.hostScope != hostScope else { return }

        let lease = AppServerModelRefreshLease(hostScope: hostScope)
        appServerModelRefreshLease = lease
        defer {
            if appServerModelRefreshLease == lease { appServerModelRefreshLease = nil }
        }
        var didRefreshRuntimeAvailability = shouldSkipCapabilityProbe
        do {
            let client = try clientFactory()
            if !shouldSkipCapabilityProbe {
                // Runtime 入口以 config.channels 的真实可用性为准，不能依赖 model/list 是否成功。
                // 即使模型列表处于 5 分钟缓存期，调用方未启用冷却或超出 30s TTL 时仍需刷新轻量 channel 元数据。
                let capabilityOutcome = await refreshRuntimeChannelCapabilities(
                    using: client, hostScope: hostScope, now: now
                )
                guard capabilityOutcome != .cancelledOrStale,
                      ownsAppServerModelRefresh(lease) else { return }
                // 仅当全部通道都获得完整观测结果时才开启 30s 冷却；瞬时探测失败不得抑制恢复重探。
                if capabilityOutcome == .completedAllObserved {
                    capabilityCache.recordSuccess(hostScope: hostScope, at: now)
                }
                didRefreshRuntimeAvailability = true
            }
            if !force,
               let appServerModelOptionsLastRefresh,
               now.timeIntervalSince(appServerModelOptionsLastRefresh) < 300 {
                return
            }
            let options = try await client.modelOptions()
            guard ownsAppServerModelRefresh(lease) else { return }
            appServerModelOptionsLastRefresh = now
            // 聚合目录里某个 Runtime 缺席（次要通道这次没拉成）时，不能记成已刷新，也不能清掉
            // 它上一份目录；否则菜单会落到内置兜底，直到强制刷新才变成真实目录（#778）。
            let refreshedProviders = Set(options.map { Self.normalizedRuntimeProvider($0.runtimeProvider) })
            for provider in RuntimeFeatureSupport.runtimeProviders {
                if refreshedProviders.contains(provider) {
                    turnModelRefreshByRuntime[provider] = (hostScope, Date())
                } else {
                    turnModelRefreshByRuntime.removeValue(forKey: provider)
                }
            }
            if !options.isEmpty {
                appServerModelOptions = options + appServerModelOptions.filter {
                    let provider = Self.normalizedRuntimeProvider($0.runtimeProvider)
                    return !refreshedProviders.contains(provider) && availableRuntimeProviders.contains(provider)
                }
            } else if force {
                appServerModelOptions = []
            }
            // 聚合结果分不清「该 Runtime 成功返回空目录」与「这次没拉成」，沿用的旧条目要等定向补拉确认。
            retainedModelCatalogProviders = Set(appServerModelOptions.map { Self.normalizedRuntimeProvider($0.runtimeProvider) })
                .subtracting(refreshedProviders)
            if force {
                setStatusMessage(options.isEmpty ? L10n.text("ui.model_list_empty_using_built_in_options") : L10n.text("ui.model_list_refreshed"))
            }
        } catch {
            guard ownsAppServerModelRefresh(lease) else { return }
            if !didRefreshRuntimeAvailability {
                threadGoalRuntimeProviders = ["codex"]
                preserveThreadPermissionRuntimeProviders = ["codex", "agy"]
                turnSteerRuntimeProviders = ["codex", "claude"]
            }
            appServerModelOptionsLastRefresh = now
            for provider in RuntimeFeatureSupport.runtimeProviders {
                turnModelRefreshByRuntime[provider] = (hostScope, now)
            }
            if force {
                setStatusMessage(L10n.text("ui.model_list_unavailable_continue_using_built_in_options"))
            }
        }
    }

    private func ownsAppServerModelRefresh(_ lease: AppServerModelRefreshLease) -> Bool {
        !Task.isCancelled && canCheckRuntimeAvailability
            && appStore.activeHostScope == lease.hostScope && appServerModelRefreshLease == lease
    }

    /// 发送解析与 Composer 共用：目录里还没有该 Runtime 时按 Runtime 定向补拉一次。
    func prepareTurnModelOptions(runtimeProvider: String, hostScope: HostScope) async {
        guard appStore.activeHostScope == hostScope else { return }
        let provider = Self.normalizedRuntimeProvider(runtimeProvider)
        guard RuntimeFeatureSupport.runtimeProviders.contains(provider) else { return }
        if appServerModelOptions.contains(where: { Self.normalizedRuntimeProvider($0.runtimeProvider) == provider }),
           !retainedModelCatalogProviders.contains(provider) {
            return
        }
        if let refresh = turnModelRefreshByRuntime[provider], refresh.hostScope == hostScope,
           Date().timeIntervalSince(refresh.date) < 300 {
            return
        }
        let requestID: UUID
        let refreshDate: Date?
        let task: Task<[CodexAppServerModelOption], Error>
        if let pending = turnModelTasksByRuntime[provider], pending.hostScope == hostScope {
            requestID = pending.id
            refreshDate = pending.refreshDate
            task = pending.task
        } else {
            do {
                let client = try clientFactory()
                requestID = UUID()
                refreshDate = turnModelRefreshByRuntime[provider]?.date
                task = Task { try await client.modelOptions(runtimeProvider: provider) }
                turnModelTasksByRuntime[provider] = (hostScope, requestID, refreshDate, task)
            } catch {
                turnModelRefreshByRuntime[provider] = (hostScope, Date())
                return
            }
        }
        let result = await task.result
        // 同一目标共享请求；旧主机或已被另一等待者收尾的请求不能清除新请求。
        guard appStore.activeHostScope == hostScope,
              turnModelTasksByRuntime[provider]?.id == requestID else { return }
        turnModelTasksByRuntime.removeValue(forKey: provider)
        // 强制菜单刷新已产生更新的成功/失败快照时，旧目标查询不能覆盖它。
        guard turnModelRefreshByRuntime[provider]?.date == refreshDate else { return }
        turnModelRefreshByRuntime[provider] = (hostScope, Date())
        if case .success(let options) = result {
            // 菜单与发送共用一份目录。兼容返回聚合目录的单 Runtime/测试客户端。
            let refreshedProviders = Set(options.map { Self.normalizedRuntimeProvider($0.runtimeProvider) }).union([provider])
            appServerModelOptions = appServerModelOptions.filter {
                !refreshedProviders.contains(Self.normalizedRuntimeProvider($0.runtimeProvider))
            } + options
            retainedModelCatalogProviders.subtract(refreshedProviders)
        }
    }

    func refreshPermissionProfiles(cwd: String?) async {
        let normalizedCWD = cwd?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !normalizedCWD.isEmpty else {
            permissionProfilesRefreshGeneration += 1
            permissionProfilesRefreshRequestedCWD = nil
            isRefreshingPermissionProfiles = false
            appServerPermissionProfiles = []
            permissionProfilesCWD = nil
            return
        }
        if isRefreshingPermissionProfiles,
           permissionProfilesRefreshRequestedCWD == normalizedCWD {
            return
        }
        if !isRefreshingPermissionProfiles,
           permissionProfilesCWD == normalizedCWD {
            return
        }

        permissionProfilesRefreshGeneration += 1
        let refreshGeneration = permissionProfilesRefreshGeneration
        permissionProfilesRefreshRequestedCWD = normalizedCWD
        isRefreshingPermissionProfiles = true
        defer {
            if permissionProfilesRefreshGeneration == refreshGeneration {
                permissionProfilesRefreshRequestedCWD = nil
                isRefreshingPermissionProfiles = false
            }
        }
        do {
            let profiles = try await clientFactory().permissionProfiles(cwd: normalizedCWD)
            guard !Task.isCancelled,
                  permissionProfilesRefreshGeneration == refreshGeneration
            else { return }
            appServerPermissionProfiles = profiles
            permissionProfilesCWD = normalizedCWD
        } catch {
            // 权限档案仍是 Beta。旧 app-server 或未开启 experimentalApi 时保持旧沙盒入口，
            // 不把能力探测失败升级成阻断发送的界面错误。
            guard !Task.isCancelled,
                  permissionProfilesRefreshGeneration == refreshGeneration
            else { return }
            appServerPermissionProfiles = []
            permissionProfilesCWD = normalizedCWD
        }
    }

    func payloadResolvingRequiredModel(
        _ payload: CodexAppServerTurnPayload,
        submissionContext: TurnSubmissionContext? = nil
    ) async -> CodexAppServerTurnPayload {
        var resolved = payload
        resolved.options.piBranchID = submissionContext?.piBranchID
        let session = submissionContext.map(\.session) ?? selectedSession
        let lockedRuntimeProvider = runtimeProviderForTurn(session: session)
        if let lockedRuntimeProvider {
            let requestedRuntimeProvider = Self.normalizedRuntimeProvider(resolved.options.runtimeProvider)
            if requestedRuntimeProvider != lockedRuntimeProvider {
                // 已有会话的 thread 授权只属于创建它的 runtime。历史 Codex/Claude 会话里如果残留了
                // 另一条渠道的模型选择，必须清掉并回到当前会话 runtime 的默认模型，避免 resume 到错误 gateway。
                resolved.options.runtimeProvider = Self.payloadRuntimeProvider(lockedRuntimeProvider)
                resolved.options.model = nil
                resolved.options.modelProvider = nil
                resolved.options.pendingModelOptionID = nil
            } else if resolved.options.runtimeProvider?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                resolved.options.runtimeProvider = Self.payloadRuntimeProvider(lockedRuntimeProvider)
            }
        }
        if RuntimeFeatureSupport.isPi(resolved.options.runtimeProvider) || RuntimeFeatureSupport.inheritsHarnessModel(resolved.options, for: session) {
            resolved.options = resolved.options.sanitizedForRuntimePolicy()
            return resolved
        }
        if resolved.options.modelSelectionPolicy == .allowUnlisted,
           let model = resolved.options.model?.trimmingCharacters(in: .whitespacesAndNewlines),
           !model.isEmpty {
            // 开发者模式明确允许未列入 model/list 的自定义模型；普通模式才执行目录校验和回落。
            resolved.options = resolved.options.sanitizedForRuntimePolicy()
            return resolved
        }
        let isLocalDraft = session?.isLocalDraft == true
        // 草稿的 nil 是 Codex 的兼容写法；部分目录不能把它隐式改成其他 Runtime。
        // 草稿仍允许用户显式选择 Runtime，没有会话的新入口保留原有默认项推断。
        let targetRuntimeProvider = lockedRuntimeProvider
            ?? Self.explicitRuntimeProvider(resolved.options.runtimeProvider)
            ?? (isLocalDraft ? "codex" : nil)
        if appServerModelOptions.isEmpty || targetRuntimeProvider != nil {
            await prepareTurnModelOptions(
                runtimeProvider: targetRuntimeProvider ?? "codex",
                hostScope: submissionContext?.hostScope ?? appStore.activeHostScope
            )
        }
        DefaultModelPreferences.resolvePendingModelPin(in: &resolved.options, allOptions: appServerModelOptions)
        let unavailableHarnessPin = RuntimeFeatureSupport.isDeepSeek(targetRuntimeProvider)
            && resolved.options.pendingModelOptionID != nil
        resolved.options.pendingModelOptionID = nil
        let requestedHarnessProvider = RuntimeFeatureSupport.isDeepSeek(targetRuntimeProvider)
            ? resolved.options.modelProvider?.trimmedNonEmpty : nil
        let candidateOptions: [CodexAppServerModelOption]
        if let targetRuntimeProvider {
            candidateOptions = DefaultModelPreferences.options(for: targetRuntimeProvider, allOptions: appServerModelOptions)
        } else {
            // 没有关联会话且未指定助手的入口，沿用聚合目录给出的默认助手。
            let visible = appServerModelOptions.filter { !$0.hidden }
            candidateOptions = visible.isEmpty ? CodexAppServerModelOption.builtInFallback : visible
        }
        if candidateOptions.isEmpty || unavailableHarnessPin {
            // 无目录或固定供应商失效时交给提交校验，不能转到其他助手或同名路由。
            resolved.options.model = nil
            resolved.options.modelProvider = requestedHarnessProvider
            resolved.options.reasoningEffort = nil
            resolved.options = resolved.options.sanitizedForRuntimePolicy()
            return resolved
        }

        if let requestedModel = resolved.options.model?.trimmingCharacters(in: .whitespacesAndNewlines),
           !requestedModel.isEmpty,
           let matched = candidateOptions.first(where: {
               $0.model.caseInsensitiveCompare(requestedModel) == .orderedSame
                   && (!RuntimeFeatureSupport.isDeepSeek(targetRuntimeProvider)
                       || resolved.options.modelProvider == nil
                       || $0.provider == resolved.options.modelProvider)
           }) {
            // 目录命中后使用服务端返回的 canonical id/provider，避免旧草稿或跨渠道残留
            // 把不可识别 UUID/alias 直接送进 turn/start。
            resolved.options.model = matched.model
            resolved.options.modelProvider = matched.provider
            validateReasoningEffort(&resolved.options, model: matched)
            resolved.options = resolved.options.sanitizedForRuntimePolicy()
            return resolved
        }

        guard requestedHarnessProvider == nil,
              let selected = CodexAppServerModelOption.catalogDefault(in: candidateOptions) else {
            // 只保留明确选择的 provider，校验就能区分目录失配和双空值的会话继承。
            if requestedHarnessProvider != nil { resolved.options.model = nil }
            resolved.options = resolved.options.sanitizedForRuntimePolicy()
            return resolved
        }

        // app-server 的 turn/start 目前要求顶层 model 必填；模型来源必须优先使用
        // model/list 的账号默认值，只有列表不可用时才使用内置兜底，避免 iPad 硬编码旧模型踩 rollout。
        if resolved.options.runtimeProvider?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            resolved.options.runtimeProvider = Self.payloadRuntimeProvider(Self.normalizedRuntimeProvider(selected.runtimeProvider))
        }
        resolved.options.model = selected.model
        resolved.options.modelProvider = selected.provider
        validateReasoningEffort(&resolved.options, model: selected)
        resolved.options = resolved.options.sanitizedForRuntimePolicy()
        return resolved
    }

    private func validateReasoningEffort(
        _ options: inout CodexAppServerTurnOptions,
        model: CodexAppServerModelOption
    ) {
        // 只在最终型号不支持当前档位时回落，保留合法的高级选择。
        if let effort = options.reasoningEffort, ModelReasoningGridCatalog.supports(effort, option: model) { return }
        let runtime = Self.normalizedRuntimeProvider(model.runtimeProvider ?? options.runtimeProvider)
        if runtime == "codex", options.reasoningEffort == nil { return }
        let layout = ModelReasoningGridCatalog.layout(runtimeProvider: runtime, options: [model])
        options.reasoningEffort = ModelReasoningGridCatalog.preferredDefaultEffort(
            runtimeProvider: runtime, option: model, layout: layout
        )
    }

    func updateSelectedThreadPermissionsForNextTurn(_ options: CodexAppServerTurnOptions) {
        guard let session = selectedSession,
              !session.isLocalDraft,
              Self.normalizedRuntimeProvider(session.runtimeProvider ?? session.source) == "codex"
        else { return }

        let sessionID = session.id
        let client: any SessionStoreAPIClient
        do {
            client = try clientFactory()
        } catch {
            setErrorMessage(for: error)
            return
        }
        Task { @MainActor [weak self] in
            do {
                try await client.updateThreadPermissions(threadID: sessionID, options: options)
            } catch is CancellationError {
                return
            } catch {
                self?.setErrorMessage(for: error)
            }
        }
    }

    static func explicitRuntimeProvider(_ rawValue: String?) -> String? {
        guard rawValue?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            return nil
        }
        return normalizedRuntimeProvider(rawValue)
    }

    static func normalizedRuntimeProvider(_ rawValue: String?) -> String {
        CodexAppServerSessionRuntime.normalizedRuntimeProvider(rawValue)
    }

    func isRuntimeAvailable(_ provider: String) -> Bool {
        availableRuntimeProviders.contains(Self.normalizedRuntimeProvider(provider))
    }

    static func payloadRuntimeProvider(_ normalizedRuntimeProvider: String) -> String? {
        normalizedRuntimeProvider == "codex" ? nil : normalizedRuntimeProvider
    }

    func refreshCapabilities(forceReload: Bool = false) async {
        if isRefreshingCapabilities {
            return
        }
        let path = selectedCommandActionPath?.trimmingCharacters(in: .whitespacesAndNewlines)

        isRefreshingCapabilities = true
        defer { isRefreshingCapabilities = false }
        do {
            let response = try await clientFactory().capabilities(
                path: path?.isEmpty == true ? nil : path,
                forceReload: forceReload
            )
            capabilityList = response
            capabilityErrorMessage = nil
        } catch {
            capabilityErrorMessage = error.localizedDescription
        }
    }

    func loadEarlierHistoryForSelectedSession() async {
        guard let selectedSessionID else { return }
        await loadEarlierHistory(sessionID: selectedSessionID)
    }

    func loadEarlierHistory(sessionID: SessionID) async {
        guard !Task.isCancelled,
              let session = sessionsByID[sessionID],
              let cursor = historyPreviousCursorBySessionID[session.id],
              canLoadEarlierHistory(sessionID: session.id),
              historyLoadJobsBySessionID[session.id] == nil,
              !loadingEarlierHistorySessionIDs.contains(session.id)
        else {
            return
        }
        let hostScope = appStore.activeHostScope
        let jobToken = historyLoadJobTokenBySessionID[session.id]
        let pageToken = historyPageRequestTokenBySessionID[session.id]
        // 翻页属于发起时的主机和首屏上下文；普通切换会话仍可更新原会话缓存。
        let isCurrentContext = {
            self.appStore.activeHostScope == hostScope
                && self.historyLoadJobTokenBySessionID[session.id] == jobToken
                && self.historyPageRequestTokenBySessionID[session.id] == pageToken
        }
        loadingEarlierHistorySessionIDs.insert(session.id)
        showHistoryLoading(sessionID: session.id)
        defer {
            if isCurrentContext() {
                loadingEarlierHistorySessionIDs.remove(session.id)
                hideHistoryLoading(sessionID: session.id)
            }
        }
        do {
            let client = try clientFactory()
            let mode = historyPagingMode(sessionID: session.id)
            let page = try await readHistoryWindow(
                client: client, sessionID: session.id, before: cursor,
                limit: mode == .full ? fullHistoryPageLimit : economyHistoryPageLimit,
                mode: mode, isCurrent: isCurrentContext
            )
            guard !Task.isCancelled, isCurrentContext() else { return }
            earlierHistoryFailures.remove(sessionID)
            ingestMemberHistory(page.context, sessionID: session.id, earlier: true)
            conversationStore.setHistory(
                page.messages,
                sessionID: session.id,
                authoritativeCompletedTurnItems: page.authoritativeCompletedTurnItems,
                timelineMutationKind: .prepend,
                pageAnchors: historyPageAnchors(page, sessionID: sessionID, firstPage: false)
            )
            conversationStore.reconcileUncertainGuidedMessages(
                sessionID: session.id,
                authoritativeHistory: page.messages,
                historyIsComplete: page.loadMode == .full && !page.hasMoreBefore
            )
            updateHistoryPageState(
                sessionID: session.id,
                page: page,
                requestedCursor: cursor,
                preserveExistingCursorOnEmptyPage: false
            )
            historySessionsWithAdditionalPages.insert(session.id)
            appendHistoryItemEnrichment(page: page, sessionID: session.id)
            setErrorMessage(nil, sessionID: session.id)
        } catch {
            guard !Task.isCancelled, isCurrentContext() else { return }
            if let failure = historyPolicyFailure(from: error) {
                recordGlobalHistoryCooldown(error, delay: failure.retryAfterNanoseconds ?? historyPolicyRetryFallbackNanoseconds)
            }
            if case HarnessTransportError.continuityLost = error {
                // 首屏刷新失败也可能已经换了原生读取基线；只重建一次首屏 cursor，
                // 保留已显示正文，下一次用户翻页再沿新上下文继续，避免递归重试。
                _ = await loadHistory(
                    for: session,
                    quiet: selectedSessionID != session.id,
                    loadMode: historyPagingMode(sessionID: session.id),
                    force: true,
                    reason: .authoritativeReopen,
                    allowPolicyRetry: false
                )
                return
            }
            if case AgentAPIError.invalidResponse = error {
                // 无效分页响应无法安全重试。保留已加载内容，但关闭入口，避免同一 cursor
                // 被用户或自动流程反复请求。
                closeHistoryPagination(sessionID: session.id)
            } else if error is HistoryChunkFailure || historyPolicyFailure(from: error) != nil
                || HistoryReadRetry.delay(error, attempt: 0) != nil {
                earlierHistoryFailures.insert(sessionID)
                return
            }
            setErrorMessage(for: error, sessionID: session.id)
        }
    }

    func returnToSessionList() {
        notificationNavigation.userNavigated()
        let previousSession = selectedSession
        let wasAlreadyOnList = selectedSessionID == nil
            && errorMessage == nil
            && connectedSessionID == nil
            && webSocket == nil
            && webSocketStatus == .disconnected
            && pendingApprovalDecisionIDsBySessionID.isEmpty
            && pendingSubagentDecisions.isEmpty
            && pendingUserInputResponseIDsBySessionID.isEmpty
            && pendingUserInputRequestsBySessionID.isEmpty
        // 返回列表即使是状态上的 no-op，也必须提交失效事件，使所有迟到的恢复/创建任务失去 lease。
        _ = commitSelection(
            projectID: selectedProjectID,
            sessionID: nil,
            reason: .invalidation
        )
        if let previousSession {
            pauseHistoryItemEnrichment(sessionID: previousSession.id)
        }
        if writerConflictRetryLease != nil {
            writerConflictRetryLease = nil
        }
        if let previousSession, previousSession.isLocalDraft {
            discardLocalDraft(previousSession)
        }
        guard !wasAlreadyOnList else {
            return
        }
        setErrorMessage(nil)
        disconnectWebSocket()
        if let previousSession {
            continueQueuedMonitoringAfterLeaving(previousSession)
        }
    }

    /// 只打开当前 profile 的会话。连接预热期间的瞬时失败可在恢复后补查一次，不自动切 Mac。
    /// 除“用户已明确去往别处”（.superseded）外，打不开都必须给出提示，并在每个决策点留下阶段诊断。
    func openSessionFromNotification(
        _ route: SessionNotificationRoute,
        ifCurrent expectedLease: SessionSelectionLease? = nil,
        navigationIntent: UUID? = nil
    ) async -> SessionNotificationOpenOutcome {
        let navigationIntent = navigationIntent ?? notificationNavigation.accept()
        let startedAt = Date()
        let correlation = NotificationRouteDiagnostics.shortReference(route.sessionID)
        func finish(_ outcome: SessionNotificationOpenOutcome, reason: String) -> SessionNotificationOpenOutcome {
            NotificationRouteDiagnostics.record(
                stage: NotificationRouteDiagnostics.Stage.sessionOpen,
                outcome: Self.notificationOpenOutcomeLabel(outcome),
                reason: reason,
                correlation: correlation,
                elapsedMilliseconds: NotificationRouteDiagnostics.elapsedMilliseconds(since: startedAt)
            )
            return outcome
        }
        func ownsResolution() -> Bool {
            !Task.isCancelled && notificationNavigation.isCurrent(navigationIntent)
                && !notificationNavigation.hasCommitted(navigationIntent)
        }
        func unavailable(_ key: String, reason: String) -> SessionNotificationOpenOutcome {
            guard notificationNavigation.isCurrent(navigationIntent) else {
                return finish(.superseded, reason: "notification_replaced_before_feedback")
            }
            let message = L10n.text(key)
            setStatusMessage(message)
            return finish(.unavailable(message: message), reason: reason)
        }

        guard ownsResolution() else {
            return finish(.superseded, reason: "notification_replaced")
        }
        // 调用方在发网络请求前预留的意图若已过期，只有用户可见的导航才让通知让路。
        if let expectedLease,
           !isSelectionLeaseCurrent(expectedLease),
           notificationIntentSuperseded(since: expectedLease, target: route.sessionID) {
            return finish(.superseded, reason: "intent_superseded_before_start")
        }
        guard route.profileID == appStore.notificationRoutingProfileID else {
            return finish(notificationProfileSwitchOutcome(for: route), reason: "profile_mismatch")
        }
        // 预热时提前推进代次，会让首屏误以为用户已离开，吞掉连接错误并停止重试。
        // 解析期间由 navigationIntent 排他，真正提交选择时再推进代次。
        var intent = isConnectionWarmUpActive ? currentSelectionLease() : reserveSelectionIntent()

        let targetSession: AgentSession
        let resolution: String
        if let known = localSessionForNotification(threadID: route.sessionID) {
            // agentd 的根项目 id 与 iOS 的 ws_ 工作区 id 标注同一线程并不冲突：线程 id 才是身份，
            // 项目标签不同只记诊断，直接打开本地已知会话。
            _ = sessionMatchesNotificationRoute(known, route)
            targetSession = known
            resolution = "local"
        } else {
            do {
                let refreshed = try await resolveUncachedNotificationSession(route) {
                    ownsResolution() && !notificationIntentSuperseded(since: intent, target: route.sessionID)
                }
                guard ownsResolution() else {
                    return finish(.superseded, reason: "notification_replaced_during_resolution")
                }
                switch refreshed {
                case .found(let session):
                    targetSession = session
                    resolution = "refreshed"
                case .profileSwitched:
                    return finish(notificationProfileSwitchOutcome(for: route), reason: "profile_switched_during_refresh")
                case .missing:
                    if notificationIntentSuperseded(since: intent, target: route.sessionID) {
                        return finish(.superseded, reason: "intent_superseded_target_missing")
                    }
                    return unavailable(
                        "ui.the_session_corresponding_to_the_notification_is_temporarily",
                        reason: "target_missing"
                    )
                }
            } catch {
                guard ownsResolution() else {
                    return finish(.superseded, reason: "notification_replaced_during_resolution")
                }
                if terminateConnectionIfCredentialsInvalid(error) {
                    return finish(
                        .unavailable(message: L10n.text("ui.the_current_connection_credentials_have_expired_please_re")),
                        reason: "credentials_invalid"
                    )
                }
                if isCancellationError(error) {
                    // 新的通知或生命周期已接管本次打开；取消不是 Mac 离线。
                    return finish(.superseded, reason: "cancelled")
                }
                guard route.profileID == appStore.notificationRoutingProfileID else {
                    return finish(notificationProfileSwitchOutcome(for: route), reason: "profile_switched_during_refresh")
                }
                if notificationIntentSuperseded(since: intent, target: route.sessionID) {
                    return finish(.superseded, reason: "intent_superseded_refresh_failed")
                }
                return unavailable(
                    "ui.the_session_corresponding_to_the_notification_cannot_be",
                    reason: "refresh_failed"
                )
            }
        }

        // 连接代次可能被 Tailcat 选路等自动推进，本身不构成取代；只有 Profile 变了才需要提示切换。
        guard route.profileID == appStore.notificationRoutingProfileID else {
            return finish(notificationProfileSwitchOutcome(for: route), reason: "profile_switched_before_select")
        }
        guard let currentIntent = notificationIntentAfterAwait(intent, target: targetSession.id) else {
            return finish(.superseded, reason: "intent_superseded_before_select")
        }
        intent = currentIntent

        guard !Task.isCancelled, notificationNavigation.isCurrent(navigationIntent) else {
            return finish(.superseded, reason: "notification_replaced_before_select")
        }
        // 解析仍跟随调用方取消。仅选择提交及其后的历史加载独立完成；任务真正执行时
        // 再检查导航权并原子领取，防止排队期间的新点击或同一投递重入。
        let selectionResult = await Task { @MainActor () -> Bool? in
            guard self.notificationNavigation.isCurrent(navigationIntent),
                  let currentIntent = self.notificationIntentAfterAwait(intent, target: targetSession.id),
                  self.notificationNavigation.claim(navigationIntent) else { return nil }
            return await self.selectSession(targetSession, reason: .notification, ifCurrent: currentIntent)
        }.value
        guard let didSelect = selectionResult else {
            return finish(.superseded, reason: "notification_already_claimed")
        }
        guard route.profileID == appStore.notificationRoutingProfileID else {
            return finish(notificationProfileSwitchOutcome(for: route), reason: "profile_switched_during_select")
        }
        if didSelect, selectedSessionID == targetSession.id || selectedSessionID == route.sessionID {
            return finish(.opened, reason: resolution)
        }
        if didSelect,
           case .identityReplacement(let previousID)? = lastSelectionCommit?.reason,
           previousID == targetSession.id {
            // 目标自己的 optimistic / resume ID 在加载历史时被替换，仍是同一会话。
            return finish(.opened, reason: "identity_replaced")
        }
        if notificationIntentSuperseded(since: intent, target: targetSession.id) {
            return finish(.superseded, reason: "intent_superseded_during_select")
        }
        return unavailable(
            "ui.the_session_corresponding_to_the_notification_is_temporarily",
            reason: "selection_not_committed"
        )
    }

    /// 通知目标不在本地索引时的有界刷新：先解析工作区（未知时只补一次项目元数据），
    /// 登记 runtime 路由后 thread/read 直读；直读失败再退回首屏列表（最多两趟）。
    /// 每次 await 之后都复核 Profile；连接代次的自动推进不视为取代。
    func refreshSessionForNotification(
        _ route: SessionNotificationRoute
    ) async throws -> NotificationSessionRefreshResult {
        let client = try clientFactory()
        let hostScope = appStore.activeHostScope
        var workspace = ensureWorkspaceForKnownProjectID(route.projectID)

        if workspace == nil {
            // 冷启动时项目索引可能尚未建立；只补一次项目元数据，不进入 bootstrap 的循环重试。
            let fetchedProjects = try await workspaceHostClientFactory().projects()
            guard route.profileID == appStore.notificationRoutingProfileID else {
                return .profileSwitched
            }
            setProjectsIfChanged(fetchedProjects)
            reloadRecentWorkspaces()
            workspace = ensureWorkspaceForKnownProjectID(route.projectID)
        }

        // 通知携带的 runtime 是权威信息：先登记路由，thread/read 才会落到正确的 Runtime。
        // 未知时保持已记住的路由，不能把 Claude 会话改写成 Codex。
        client.rememberRuntimeRoute(route.runtimeProvider, forSessionID: route.sessionID)

        switch try await readNotificationSession(route, workspace: workspace, client: client) {
        case .found(let session):
            return .found(session)
        case .profileSwitched:
            return .profileSwitched
        case .missing:
            break
        }

        guard let workspace else {
            NotificationRouteDiagnostics.record(
                stage: NotificationRouteDiagnostics.Stage.sessionOpen,
                outcome: "list_skipped",
                reason: "workspace_unknown",
                correlation: NotificationRouteDiagnostics.shortReference(route.sessionID)
            )
            return .missing
        }
        return try await listNotificationSession(
            route,
            workspace: workspace,
            client: client,
            hostScope: hostScope
        )
    }

    @discardableResult
    func selectSession(
        _ candidate: AgentSession,
        reason: SessionSelectionCommit.Reason = .userOpen,
        ifCurrent expectedLease: SessionSelectionLease? = nil
    ) async -> Bool {
        if case .userOpen = reason { notificationNavigation.userNavigated() }
        let previousSession = selectedSession
        let session = sessionForExplicitSelection(candidate)
        let isNotificationOpen = reason == .notification
        let wasNoOpSelection = !isNotificationOpen && isNoOpHistorySelection(session)
        let projectID = session.isLocalDraft && session.projectID == Self.unassignedDraftProjectID
            ? nil : session.projectID
        guard let selectionLease = commitSelection(
            projectID: projectID,
            sessionID: session.id,
            reason: reason,
            ifCurrent: expectedLease
        ) else {
            return false
        }
        HostSwitchSignpost.event("conversation_open")
        if readsHistoryOnSelection(session) { markHistorySessionRead(session.id) }
        if let previousSession, previousSession.id != session.id {
            pauseHistoryItemEnrichment(sessionID: previousSession.id)
        }
        if wasNoOpSelection {
            return true
        }
        if let previousSession, previousSession.id != session.id {
            continueQueuedMonitoringAfterLeaving(previousSession)
        }
        if let previousSession,
           previousSession.id != session.id,
           previousSession.isLocalDraft {
            discardLocalDraft(previousSession)
        }
        stopQueuedSessionMonitoring(sessionID: session.id)
        if let previousSession, previousSession.id != session.id {
            writerConflictRetryLease = nil
        }
        if let projectID { revealProjectInSidebar(projectID) }
        setErrorMessage(nil)
        if connectedSessionID != nil, connectedSessionID != session.id {
            // 历史加载可能很慢；选择一提交就释放旧前台连接，避免“当前是 A、Socket 仍属于 B”。
            disconnectWebSocket()
        }
        conversationStore.retainSessionCache(sessionID: session.id)
        logStore.retainSessionCache(sessionID: session.id)
        if session.isLocalDraft || isAwaitingSessionCreation(session) {
            // 草稿和创建中的占位都没有远端 ID；重入只展示本地内容，等待创建结果接替身份。
            disconnectWebSocket()
            return true
        }
#if DEBUG
        guard !isDebugWorkbenchUISeedActive else {
            // 打开会话不是需要反馈的操作：浮层会在竖屏 iPad 盖住详情页左上角的
            // 「工作区」返回按钮约 4 秒（#501），只更新状态文案。
            setStatusMessage(L10n.format("ui.debug_session_value_selected", session.title), presentation: .silent)
            return true
        }
#endif

        let releasedConflictLease = beginWriterConflictReconnectIfReleased(for: session)
        var startedReleasedConflictReconnect = false
        defer {
            if let releasedConflictLease, !startedReleasedConflictReconnect,
               writerConflictRetryLease == releasedConflictLease {
                writerConflictRetryLease = nil
            }
        }
        if isNotificationOpen {
            // 推送与实时事件走不同链路。通知到达时本地签名可能还停在上一轮，
            // 必须为通知目标重新取首屏，不能依赖挂起前所选会话的前台恢复。
            if let previousJob = historyLoadJobsBySessionID[session.id] {
                // 即使旧请求已绕过缓存，也可能早于这次通知；它不能代表通知后的快照。
                cancelHistoryLoadJob(previousJob, sessionID: session.id)
            }
            let didRefreshHistory = await loadHistory(
                for: session,
                quiet: true,
                showsProgress: true,
                force: true,
                reason: .authoritativeReopen
            )
            guard isSelectionLeaseCurrent(selectionLease),
                  let refreshed = selectedSession else { return false }
            if let reading = notificationNavigation.reading,
               reading.threadID == session.id || reading.threadID == session.resumeID,
               notificationNavigation.hasCommitted(reading.delivery.navigationIntent) {
                notificationNavigation.reading?.historyLoaded = didRefreshHistory
            }
            if isConnectingForCodexTakeover(refreshed) { return true }
            if refreshed.cwdMissing == true
                || (refreshed.isRunning && !canControlSession(refreshed) && !refreshed.isHeldOnComputer) {
                disconnectWebSocket()
            } else if !enterDesktopHeldModeWithoutWriterAttachIfNeeded(for: refreshed) {
                startedReleasedConflictReconnect = true
                connectWebSocket(
                    refreshed,
                    replayBufferedEvents: !didRefreshHistory,
                    allowNonRunning: true
                )
            }
        } else if session.cwdMissing == true {
            // 原工作目录缺失：只做历史读取，保留目录缺失只读提示并跳过写端 thread/resume（C14/C15）。
            _ = await loadHistoryIfNeeded(for: session)
            guard isSelectionLeaseCurrent(selectionLease) else { return false }
            disconnectWebSocket()
        } else if reason == .userOpen, session.isRunning, canControlSession(session),
                  connectedSessionID == nil, hasCachedRunningTurn(session) {
            resumeCachedTurn(session, selection: selectionLease)
        } else if session.isRunning && canControlSession(session) {
            // 运行中的会话优先恢复实时订阅，不能让历史首屏网络耗时挡住 turn 状态和新输出。
            // 先带 replay 接入保证历史加载期间产生的事件不会丢；随后权威历史快照负责去重/
            // 对账，事件 reducer 的 stable id/seq 继续作为合并边界。
            connectWebSocket(session, replayBufferedEvents: true)
            if conversationStore.hasLoadedHistory(sessionID: session.id) {
                // 已有可读缓存时不要让 selectSession 等网络；后台权威补齐即可。
                // 页面立刻可交互，Socket 已经承担从当前时刻开始的实时增量。
                scheduleQuietHistoryRefresh(for: session, showsProgress: true)
            } else {
                _ = await loadHistory(for: session)
                guard isSelectionLeaseCurrent(selectionLease) else { return false }
            }
        } else if session.isRunning {
            // 其他客户端正在运行：先加载历史。AGY / Claude 电脑端持有会话建立只读订阅以接收
            // `transcript_growth` / `released` 推送（输入框仍由 allowsDirectInput 锁定）；其他只读观察保持断链。
            let generation = webSocketConnectionGeneration
            await loadHistoryIfNeeded(for: session)
            guard isSelectionLeaseCurrent(selectionLease) else { return false }
            let latestSession = sessionsByID[session.id] ?? session
            let attachedDuringLoad = generation != webSocketConnectionGeneration && connectedSessionID == session.id
                && (canControlSession(latestSession) || isConnectingForCodexTakeover(latestSession))
            if latestSession.isHeldOnComputer {
                connectWebSocket(latestSession, replayBufferedEvents: false, allowNonRunning: true)
            } else if !attachedDuringLoad {
                disconnectWebSocket()
            }
        } else {
            // 非运行会话有两种可能：真历史，或被瞬时 idle 误读降级的运行会话。
            // 已有缓存时先展示缓存、后台补一次最新页；失败和 savings notice 仍保持静默，
            // 同时仍恢复页面连接。这里保持持久化历史只读；直到首次发送才由 gateway
            // 按当前 owner 取得 writer，不要求手动刷新历史。
            if shouldEnterDesktopHeldModeWithoutWriterAttach(session) {
                // 已知电脑端占用的本机 Codex 会话首帧即切入桌面队列态，避免先闪普通输入框、
                // 再等历史与被拒的 thread/resume 串行结束后才出现队列输入（#1600）。
                activateDesktopHeldModeOnOpen(for: session)
            }
            let didRefreshHistory: Bool
            let hasUnreconciledForegroundActivity: Bool
            switch foregroundActivityBySessionID[session.id] {
            case .waitingForAssistant, .receivingAssistant:
                hasUnreconciledForegroundActivity = true
            case .refreshing, .none:
                hasUnreconciledForegroundActivity = false
            }
            let needsAuthoritativeReconciliation = hasUnreconciledForegroundActivity
                || conversationStore.hasLocallyUnreconciledUserDelivery(sessionID: session.id)
            if needsAuthoritativeReconciliation {
                // 列表已经把 thread 判为终态、正文却仍停在本地等待态时，updatedAt/revision/seq
                // 可能与离开前完全相同，普通 quiet refresh 会误复用局部缓存。显式重新打开只
                // 做一次权威读取；正文、状态和列表分组在建立新监听前先收敛，消息尾部用轻量进度
                // 表达 assistant 历史仍在补齐。
                didRefreshHistory = await loadHistory(
                    for: session,
                    quiet: true,
                    showsProgress: true,
                    force: true,
                    reason: .authoritativeReopen
                )
                guard isSelectionLeaseCurrent(selectionLease) else { return false }
                if didRefreshHistory,
                   conversationStore.hasTerminalTurnAfterLatestUserMessage(sessionID: session.id) {
                    // 请求成功不等于内容已经收敛：空/陈旧首屏会保留本地 waiting 消息。
                    // 只有权威历史带回终态 turn 后才清 activity，让下次重开仍可继续强制对账。
                    clearForegroundActivity(sessionID: session.id)
                    clearRuntimeActivity(sessionID: session.id)
                }
            } else if conversationStore.hasLoadedHistory(sessionID: session.id) {
                // 已有缓存就是可读首屏；后台对账保持静默，避免尾部临时加载行改变布局。
                scheduleQuietHistoryRefresh(for: session)
                didRefreshHistory = true
            } else {
                didRefreshHistory = await loadHistoryIfNeeded(for: session)
            }
            guard isSelectionLeaseCurrent(selectionLease) else { return false }
            let latestSession = sessionsByID[session.id] ?? session
            if isConnectingForCodexTakeover(latestSession) { return true }
            if latestSession.cwdMissing == true
                || (latestSession.isRunning && !canControlSession(latestSession) && !latestSession.isHeldOnComputer) {
                disconnectWebSocket()
            } else if !enterDesktopHeldModeWithoutWriterAttachIfNeeded(for: latestSession) {
                startedReleasedConflictReconnect = true
                connectWebSocket(latestSession, replayBufferedEvents: !didRefreshHistory, allowNonRunning: true)
            }
        }
        reconcileExternalLiveSyncForSelectedSession()
        return true
    }

    // 新建会话先创建本地草稿；runtime 选择随草稿保留，到首条消息发送时才原子执行
    // thread/start + turn/start，避免空线程闲置后因没有 rollout 而无法恢复。
    func startNewSession(runtimeProvider: String? = nil) async {
        guard let selectedProjectID else {
            setErrorMessage(L10n.text("ui.please_select_the_project_first"))
            return
        }
        await createSession(projectID: selectedProjectID, prompt: "", resume: nil, runtimeProvider: runtimeProvider)
    }

    func startNewSession(in project: AgentProject, runtimeProvider: String? = nil) async {
        let workspace = ensureWorkspace(for: project)
        setSelectedProjectID(workspace.id)
        setSelectedSessionID(nil)
        insertExpandedProjectID(workspace.id)
        setErrorMessage(nil)
        disconnectWebSocket()
        await createSession(projectID: workspace.id, prompt: "", resume: nil, runtimeProvider: runtimeProvider)
    }

    var hasClaudeRuntimeChannel: Bool {
        isClaudeRuntimeChannelAvailable
            || appServerModelOptions.contains { Self.normalizedRuntimeProvider($0.runtimeProvider) == "claude" }
            || sessions.contains { Self.normalizedRuntimeProvider($0.runtimeProvider ?? $0.source) == "claude" }
    }

    var hasAgyRuntimeChannel: Bool {
        isAgyRuntimeChannelAvailable
            || appServerModelOptions.contains { Self.normalizedRuntimeProvider($0.runtimeProvider) == "agy" }
            || sessions.contains { Self.normalizedRuntimeProvider($0.runtimeProvider ?? $0.source) == "agy" }
    }

    @discardableResult
    func sendPrompt(_ text: String) async -> Bool {
        await sendTurn(CodexAppServerTurnPayload(prompt: text))
    }

    @discardableResult
    func startGoalTurn(
        payload: CodexAppServerTurnPayload,
        objective: String,
        tokenBudget: Int64? = nil,
        runningDelivery: RunningTurnDelivery = .queued,
        permissionSelection: ComposerPermissionSelectionSnapshot? = nil,
        submissionContext suppliedSubmissionContext: TurnSubmissionContext? = nil
    ) async -> Bool {
        let submissionContext = suppliedSubmissionContext ?? captureTurnSubmissionContext()
        guard isSubmissionHostCurrent(submissionContext) else { return false }
        let targetSession = submissionContext.session
        guard !isAwaitingSessionCreation(targetSession) else { return false }
        if let blockerError = submissionBlockerErrorMessage(for: targetSession) {
            threadGoalErrorsBySessionID[targetSession?.id] = blockerError
            setErrorMessage(blockerError)
            return false
        }
        if let session = targetSession,
           isProtocolReadOnlySession(session) {
            threadGoalErrorsBySessionID[session.id] = L10n.text("ui.read_only")
            return false
        }
        let normalizedObjective = objective.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedObjective.isEmpty else {
            threadGoalErrorsBySessionID[targetSession?.id] = L10n.text("ui.target_content_cannot_be_empty")
            return false
        }
        if let tokenBudget, tokenBudget <= 0 {
            threadGoalErrorsBySessionID[targetSession?.id] = L10n.text("ui.token_budget_must_be_greater_than_0")
            return false
        }
        threadGoalErrorsBySessionID[targetSession?.id] = nil
        if let notice = CodexQuotaNotice.make(rateLimit: targetSession?.rateLimit, errorMessage: errorMessage),
           notice.blocksSending {
            setErrorMessage(notice.message)
            return false
        }

        let selectedSessionHasQueuedTurns = targetSession.map {
            queuedRunningTurnsBySessionID[$0.id]?.isEmpty == false
        } ?? false
        let selectedSessionHasPendingPermissionBoundary = targetSession.map {
            pendingPermissionTurnBoundariesBySessionID[$0.id]?.isEmpty == false
        } ?? false
        let selectedSessionAwaitsAcceptedTurnStart = targetSession.map {
            queuedTurnAwaitingStartSessionIDs.contains($0.id)
        } ?? false
        if let session = targetSession,
           session.isRunning || (runningDelivery == .queued
                && (selectedSessionHasQueuedTurns
                    || selectedSessionHasPendingPermissionBoundary
                    || selectedSessionAwaitsAcceptedTurnStart)) {
            // 排队目标必须把“设置目标 + 启动 turn”作为同一个本地队列项保存；
            // 若在这里提前写远端目标，App 被挂起时会留下“目标已改、任务没发”的半完成状态。
            if runningDelivery == .queued {
                let sent = await sendTurn(
                    payload,
                    runningDelivery: .queued,
                    queuedIntent: .goal(objective: normalizedObjective, tokenBudget: tokenBudget),
                    permissionSelection: permissionSelection,
                    submissionContext: submissionContext
                )
                if sent {
                    setStatusMessage(L10n.text("ui.the_target_task_has_been_added_to_be"))
                }
                return sent
            }

            guard readyWebSocket(for: session) != nil,
                  await setThreadGoal(
                    threadID: session.id,
                    objective: normalizedObjective,
                    status: .active,
                    tokenBudget: tokenBudget,
                    expectedHostScope: submissionContext.hostScope
                  ) else {
                return false
            }
            let sent = await sendTurn(
                payload,
                runningDelivery: .guided,
                permissionSelection: permissionSelection,
                submissionContext: submissionContext
            )
            if sent {
                setStatusMessage(L10n.text("ui.the_target_task_has_been_started"))
            }
            return sent
        }

        let localDraft = targetSession?.isLocalDraft == true ? targetSession : nil
        let resume = localDraft == nil ? targetSession : nil
        let projectID = (localDraft?.projectID ?? resume?.projectID ?? submissionContext.projectID)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let projectID, !projectID.isEmpty else {
            setErrorMessage(L10n.text("ui.please_select_the_project_first"))
            return false
        }
        let started = await createSession(
            projectID: projectID,
            payload: payload,
            resume: resume,
            clientMessageID: UUID().uuidString,
            permissionSelection: permissionSelection,
            initialGoalObjective: normalizedObjective,
            replacingLocalDraft: localDraft,
            submissionContext: submissionContext,
            ifCurrent: submissionContext.selectionLease
        )
        if started {
            setStatusMessage(L10n.text("ui.the_target_task_has_been_started"))
        }
        return started
    }

    func transcribeVoice(filename: String, contentType: String, audioData: Data, language: String?) async throws -> VoiceTranscriptionResponse {
        try await clientFactory().transcribeVoice(
            filename: filename,
            contentType: contentType,
            audioData: audioData,
            language: language
        )
    }

    @discardableResult
    func sendTurn(
        _ payload: CodexAppServerTurnPayload,
        runningDelivery: RunningTurnDelivery = .queued,
        queuedIntent: QueuedTurnIntent? = nil,
        permissionSelection: ComposerPermissionSelectionSnapshot? = nil,
        retryClientMessageID: ClientMessageID? = nil,
        submissionContext suppliedSubmissionContext: TurnSubmissionContext? = nil
    ) async -> Bool {
        let submissionContext = suppliedSubmissionContext ?? captureTurnSubmissionContext()
        guard isSubmissionHostCurrent(submissionContext) else { return false }
        let targetSession = submissionContext.session
        guard !isAwaitingSessionCreation(targetSession) else { return false }
        guard !payload.isEmpty else {
            return false
        }
        if let blockerError = submissionBlockerErrorMessage(for: targetSession) {
            setErrorMessage(blockerError)
            return false
        }
        let diagnosticCorrelation = targetSession.map {
            beginTurnDiagnostics(sessionID: $0.id)
        } ?? AppDiagnosticCorrelation.make()
        AppDiagnostics.record(
            stage: .messageSend,
            result: .started,
            correlation: diagnosticCorrelation
        )
        if let session = targetSession,
           isProtocolReadOnlySession(session) {
            setErrorMessage(L10n.text("ui.read_only"))
            return false
        }
        if let notice = CodexQuotaNotice.make(rateLimit: targetSession?.rateLimit, errorMessage: errorMessage),
           notice.blocksSending {
            setErrorMessage(notice.message)
            return false
        }
        let preparationLease = submissionContext.selectionLease
        if runningDelivery == .queued, isSelectionLeaseCurrent(preparationLease) {
            // 模型目录可能走网络；从点击发送起就复用发送状态，并随页面租约释放。
            sessionCreationLoadingLease = preparationLease
            isLoading = true
        }
        defer {
            if runningDelivery == .queued, isSubmissionHostCurrent(submissionContext),
               sessionCreationLoadingLease == preparationLease {
                sessionCreationLoadingLease = nil
                isLoading = false
            }
        }
        // 重试复用失败行，普通发送（包括内容相同的两次发送）仍各自生成新 ID。
        let clientMessageID = retryClientMessageID ?? UUID().uuidString
        // 普通首发与目标首发共用 createSession 的草稿锁和模型解析，避免在加锁前等待目录。
        if let localDraft = targetSession, localDraft.isLocalDraft {
            return await createSession(
                projectID: localDraft.projectID,
                payload: payload,
                resume: nil,
                clientMessageID: clientMessageID,
                permissionSelection: permissionSelection,
                replacingLocalDraft: localDraft,
                submissionContext: submissionContext,
                ifCurrent: submissionContext.selectionLease
            )
        }

        let payload = runningDelivery == .queued || RuntimeFeatureSupport.isPi(targetSession?.runtimeProvider)
            ? await payloadResolvingRequiredModel(payload, submissionContext: submissionContext)
            : payload
        guard isSubmissionHostCurrent(submissionContext) else { return false }
        guard !isAwaitingSessionCreation(targetSession) else { return false }
        if let error = RuntimeFeatureSupport.submissionError(for: payload, session: targetSession) {
            setErrorMessage(error)
            return false
        }
        let prompt = payload.previewText

        let selectedSessionHasQueuedTurns = targetSession.map {
            queuedRunningTurnsBySessionID[$0.id]?.isEmpty == false
        } ?? false
        let selectedSessionHasPendingPermissionBoundary = targetSession.map {
            pendingPermissionTurnBoundariesBySessionID[$0.id]?.isEmpty == false
        } ?? false
        let selectedSessionAwaitsAcceptedTurnStart = targetSession.map {
            queuedTurnAwaitingStartSessionIDs.contains($0.id)
        } ?? false
        if let session = targetSession,
           session.isRunning || (runningDelivery == .queued
                && (selectedSessionHasQueuedTurns
                    || selectedSessionHasPendingPermissionBoundary
                    || selectedSessionAwaitsAcceptedTurnStart)) {
            guard canControlSession(session) else {
                setErrorMessage(L10n.text("ui.this_session_is_running_on_another_client_please_c95578ac"))
                return false
            }
            if runningDelivery == .queued || !supportsTurnSteer(runtimeProvider: session.runtimeProvider) {
                if let retryClientMessageID,
                   queuedTurns(sessionID: session.id).contains(where: { $0.clientMessageID == retryClientMessageID }) {
                    return false
                }
                let queueCount = queuedRunningTurnsBySessionID[session.id]?.count ?? 0
                guard queueCount < Self.queuedTurnLimitPerSession else {
                    setErrorMessage(L10n.format("ui.each_session_retains_a_maximum_of_value_messages", Self.queuedTurnLimitPerSession))
                    return false
                }
                let intent = queuedIntent ?? (payload.options.collaborationMode == .plan ? .plan : .standard)
                let requiresFreshTurn = permissionSelection?.requiresNewTurn == true
                let item = QueuedTurnEntry(
                    sessionID: session.id,
                    projectID: session.projectID,
                    payload: payload,
                    clientMessageID: clientMessageID,
                    intent: intent,
                    expectedTurnID: session.activeTurnID,
                    requiresFreshTurn: requiresFreshTurn ? true : nil
                )
                guard mutateAndPersistQueuedTurns({
                    queuedRunningTurnsBySessionID[session.id, default: []].append(item)
                    if requiresFreshTurn,
                       let permissionSelection {
                        pendingPermissionTurnBoundariesBySessionID[session.id, default: []].append(
                            PendingPermissionTurnBoundary(
                            sessionID: session.id,
                            clientMessageID: clientMessageID,
                            permissionSelection: permissionSelection
                            )
                        )
                    }
                }) else {
                    return false
                }
                // 解析模型期间也可能出现新队列，此时重试行同样要切到排队态。
                if retryClientMessageID != nil { showQueuedRetry(item) }
                // 已经可靠落盘的队列消息就是一次用户活动；无需等待稍后的 WebSocket 派发才更新最近顺序。
                setSessionRecentActivityProjection(sessionID: session.id, clientMessageID: clientMessageID)
                // 运行中即使暂时缺 turn ID 也要等当前回复结束（#751），提示不能说「正在准备发送」。
                setStatusMessage(session.isRunning ? L10n.text("ui.saved_to_this_machine_and_will_be_sent") : L10n.text("ui.saved_to_this_machine_and_preparing_to_send"))
                ensureQueuedSessionMonitoring(sessionID: session.id)
                dispatchNextQueuedRunningTurnIfIdle(sessionID: session.id)
                return true
            }

            let foregroundSocket = selectedSessionID == session.id ? readyWebSocket(for: session) : nil
            if selectedSessionID == session.id, foregroundSocket == nil { return false }
            conversationStore.appendLocalUser(
                prompt,
                sessionID: session.id,
                clientMessageID: clientMessageID,
                sendStatus: .sending,
                turnPayload: payload,
                userDelivery: .guided
            )
            setSessionListProjection(sessionID: session.id, preview: prompt, source: .localUser, clientMessageID: clientMessageID)
            setForegroundActivity(.waitingForAssistant, sessionID: session.id)
            guard let activeTurnID = session.activeTurnID else {
                conversationStore.updateSendStatus(clientMessageID: clientMessageID, sessionID: session.id, status: .failed)
                clearSessionListProjection(sessionID: session.id, clientMessageID: clientMessageID)
                clearSessionRecentActivityProjection(sessionID: session.id, clientMessageID: clientMessageID)
                clearForegroundActivity(sessionID: session.id)
                setErrorMessage(L10n.text("ui.failed_to_guide_conversation_there_is_no_active"))
                return false
            }
            conversationStore.bindTurnID(
                activeTurnID,
                clientMessageID: clientMessageID,
                sessionID: session.id
            )
            if let foregroundSocket {
                trackSubmittedGuidance(
                    payload,
                    sessionID: session.id,
                    clientMessageID: clientMessageID,
                    expectedTurnID: activeTurnID,
                    hostScope: submissionContext.hostScope
                )
                let didAcceptLocally = foregroundSocket.sendGuidance(
                    payload,
                    clientMessageID: clientMessageID,
                    expectedTurnID: activeTurnID
                )
                guard didAcceptLocally else {
                    _ = failPendingGuidance(
                        clientMessageID: clientMessageID,
                        sessionID: session.id,
                        message: L10n.text("ui.sending_failed_websocket_not_connected")
                    )
                    return false
                }
                freshEmptyHistorySignatureBySessionID.removeValue(forKey: session.id)
                return true
            }
            // 点击后若已切到其他页面，复用会话级后台连接把 guided 消息送到原 thread；
            // 该临时项只保活到 ACK，既不改当前选择，也不会进入可自动重发的持久队列。
            return stagePendingGuidance(
                payload,
                sessionID: session.id,
                clientMessageID: clientMessageID,
                expectedTurnID: activeTurnID,
                hostScope: submissionContext.hostScope
            )
        }

        let resume = targetSession
        let projectID = resume?.projectID ?? submissionContext.projectID
        guard let projectID else {
            setErrorMessage(L10n.text("ui.please_select_the_project_first"))
            return false
        }
        return await createSession(
            projectID: projectID,
            payload: payload,
            resume: resume,
            clientMessageID: clientMessageID,
            permissionSelection: permissionSelection,
            submissionContext: submissionContext
        )
    }

    func interruptSelectedTurn() {
        guard let session = selectedSession, session.isRunning, canControlSession(session) else {
            return
        }
        guard let activeTurnID = session.activeTurnID else {
            setStatusMessage(L10n.text("ui.there_are_currently_no_active_rounds_to_interrupt"))
            return
        }
        guard let socket = readyWebSocket(for: session) else {
            AppDiagnostics.record(stage: .interrupt, result: .failed, reason: .notConnected)
            return
        }
        if !socket.sendCtrlC(expectedTurnID: activeTurnID) {
            AppDiagnostics.record(stage: .interrupt, result: .failed, reason: .transport)
            setErrorMessage(L10n.text("ui.failed_to_stop_current_reply_websocket_not_connected"))
            return
        }
        AppDiagnostics.record(
            stage: .interrupt,
            result: .started,
            correlation: diagnosticCorrelation(sessionID: session.id)
        )
        // 中断只停止当前 turn，不关闭 thread；等待匹配的 turn/completed 后，
        // 原会话仍可继续发送下一条消息。
        setStatusMessage(L10n.text("ui.stopping_current_reply"))
    }

    @discardableResult
    func respondToUserInput(_ request: AgentUserInputRequest, answers: [String: [String]]) -> Bool {
        guard let session = selectedSession, session.isRunning else {
            setErrorMessage(L10n.text("ui.supplemental_information_sending_failed_websocket_not_connected"))
            return false
        }
        // A sheet can still be dismissing when a second member reuses the item.
        guard request.threadID == session.id, session.pendingUserInput == request else { return false }
        guard canControlSession(session) else {
            setErrorMessage(L10n.text("ui.this_session_is_running_on_another_client_please_aacfc6a6"))
            return false
        }
        guard let socket = readyWebSocket(for: session) else {
            setErrorMessage(L10n.text("ui.supplemental_information_sending_failed_websocket_not_connected"))
            return false
        }
        guard !isUserInputResponsePending(request, sessionID: session.id) else {
            setStatusMessage(L10n.text("ui.additional_information_is_being_sent"))
            return false
        }
        markUserInputResponsePending(request, sessionID: session.id)
        guard socket.sendUserInputResponse(requestID: request.id, answers: answers) else {
            clearPendingUserInputResponse(sessionID: session.id, requestID: request.id)
            setErrorMessage(L10n.text("ui.supplemental_information_sending_failed_websocket_not_connected"))
            return false
        }
        acceptUserInputResponseLocally(request, sessionID: session.id)
        setStatusMessage(L10n.text("ui.supplementary_information_has_been_sent_waiting_for_codex"))
        return true
    }

    func isUserInputResponsePending(_ request: AgentUserInputRequest) -> Bool {
        guard let sessionID = selectedSession?.id else {
            return false
        }
        return isUserInputResponsePending(request, sessionID: sessionID)
    }

    @discardableResult
    func retryFailedUserMessage(_ snapshot: ConversationMessage) async -> Bool {
        // 旧按钮的回调可能在首次重试已入队、已发送甚至已切换会话后才执行。
        guard snapshot.role == .user, snapshot.sendStatus == .failed,
              let session = selectedSession,
              let message = conversationStore.failedUserMessage(id: snapshot.id, sessionID: session.id),
              message.updatedAt == snapshot.updatedAt,
              retryingUserMessageIDs.insert(message.id).inserted else { return false }
        defer { retryingUserMessageIDs.remove(message.id) }

        let prompt = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return false }
        if let notice = selectedQuotaNotice, notice.blocksSending {
            setErrorMessage(notice.message)
            return false
        }
        let payload = message.turnPayload ?? CodexAppServerTurnPayload(prompt: prompt)
        let context = captureTurnSubmissionContext()
        guard let clientMessageID = message.clientMessageID else {
            return await retryLegacyUserMessage(message.id, sessionID: session.id, payload: payload, context: context)
        }

        if session.isRunning
            || queuedRunningTurnsBySessionID[session.id]?.isEmpty == false
            || pendingPermissionTurnBoundariesBySessionID[session.id]?.isEmpty == false
            || queuedTurnAwaitingStartSessionIDs.contains(session.id) {
            guard canControlSession(session) else {
                setErrorMessage(L10n.text("ui.this_session_is_running_on_another_client_please_c95578ac"))
                return false
            }
            let resolvedPayload = await payloadResolvingRequiredModel(payload, submissionContext: context)
            guard isSubmissionHostCurrent(context),
                  !queuedTurns(sessionID: session.id).contains(where: { $0.clientMessageID == clientMessageID }),
                  conversationStore.failedUserMessage(id: message.id, sessionID: session.id) != nil else { return false }
            if let error = RuntimeFeatureSupport.submissionError(for: resolvedPayload, session: session) {
                setErrorMessage(error)
                return false
            }
            let persistedRetryRequirement = permissionTurnRetryRequirementsByClientMessageID[clientMessageID]
            let pendingRetryRequirement = pendingPermissionTurnBoundariesBySessionID[session.id]?
                .first(where: { $0.clientMessageID == clientMessageID })
            let cachedPermissionSelection = composerPermissionSelection(for: .session(session.id))
            let retryPermissionSelection = persistedRetryRequirement?.permissionSelection
                ?? pendingRetryRequirement?.permissionSelection
                ?? (cachedPermissionSelection?.requiresNewTurn == true
                    ? ComposerPermissionSelectionSnapshot(
                        options: resolvedPayload.options,
                        requiresNewTurn: true
                    )
                    : nil)
            if session.activeTurnID != nil
                || queuedRunningTurnsBySessionID[session.id]?.isEmpty == false
                || pendingPermissionTurnBoundariesBySessionID[session.id]?.isEmpty == false
                || queuedTurnAwaitingStartSessionIDs.contains(session.id) {
                let queueCount = queuedRunningTurnsBySessionID[session.id]?.count ?? 0
                guard queueCount < Self.queuedTurnLimitPerSession else {
                    setErrorMessage(L10n.format("ui.each_session_retains_a_maximum_of_value_messages", Self.queuedTurnLimitPerSession))
                    return false
                }
                let intent: QueuedTurnIntent = resolvedPayload.options.collaborationMode == .plan
                    ? .plan
                    : .standard
                let requiresFreshTurn = retryPermissionSelection != nil
                let item = QueuedTurnEntry(
                    sessionID: session.id,
                    projectID: session.projectID,
                    payload: resolvedPayload,
                    clientMessageID: clientMessageID,
                    intent: intent,
                    expectedTurnID: session.activeTurnID,
                    requiresFreshTurn: requiresFreshTurn ? true : nil
                )
                guard mutateAndPersistQueuedTurns({
                    var queue = queuedRunningTurnsBySessionID[session.id] ?? []
                    if let pendingRetryRequirement,
                       let boundaries = pendingPermissionTurnBoundariesBySessionID[session.id],
                       let boundaryIndex = boundaries.firstIndex(where: {
                           $0.clientMessageID == pendingRetryRequirement.clientMessageID
                       }) {
                        // uncertain 项离开队列后，重试必须回到原边界位置；否则后续项会挡在
                        // retained boundary 前面，使 dispatcher 永久无法匹配 FIFO 头部。
                        let earlierBoundaryIDs = Set(
                            boundaries[..<boundaryIndex].map(\.clientMessageID)
                        )
                        let insertionIndex: Int
                        if let previousIndex = queue.lastIndex(where: {
                            earlierBoundaryIDs.contains($0.clientMessageID)
                        }) {
                            insertionIndex = previousIndex + 1
                        } else {
                            insertionIndex = 0
                        }
                        queue.insert(item, at: insertionIndex)
                    } else {
                        queue.append(item)
                    }
                    queuedRunningTurnsBySessionID[session.id] = queue
                    permissionTurnRetryRequirementsByClientMessageID.removeValue(forKey: clientMessageID)
                    if requiresFreshTurn,
                       let retryPermissionSelection,
                       pendingRetryRequirement == nil {
                        pendingPermissionTurnBoundariesBySessionID[session.id, default: []].append(
                            PendingPermissionTurnBoundary(
                                sessionID: session.id,
                                clientMessageID: clientMessageID,
                                permissionSelection: retryPermissionSelection
                            )
                        )
                    }
                }) else {
                    return false
                }
                showQueuedRetry(item)
                setSessionListProjection(
                    sessionID: session.id,
                    preview: prompt,
                    source: .localUser,
                    clientMessageID: clientMessageID,
                    isDispatching: false
                )
                ensureQueuedSessionMonitoring(sessionID: session.id)
                setStatusMessage(L10n.text("ui.saved_to_this_machine_and_will_be_sent"))
                return true
            }
            guard let socket = readyWebSocket(for: session) else {
                return false
            }
            let addedPendingBoundary = retryPermissionSelection != nil && pendingRetryRequirement == nil
            if retryPermissionSelection != nil || persistedRetryRequirement != nil {
                guard mutateAndPersistQueuedTurns({
                    permissionTurnRetryRequirementsByClientMessageID.removeValue(forKey: clientMessageID)
                    if addedPendingBoundary, let retryPermissionSelection {
                        pendingPermissionTurnBoundariesBySessionID[session.id, default: []].append(
                            PendingPermissionTurnBoundary(
                                sessionID: session.id,
                                clientMessageID: clientMessageID,
                                permissionSelection: retryPermissionSelection
                            )
                        )
                    }
                }) else {
                    return false
                }
            }
            // 与续聊、排队重试一样，复用原气泡并解除上一轮的绑定。
            conversationStore.appendLocalUser(
                message.content, sessionID: session.id, clientMessageID: clientMessageID, turnPayload: resolvedPayload
            )
            setSessionListProjection(sessionID: session.id, preview: prompt, source: .localUser, clientMessageID: clientMessageID)
            setForegroundActivity(.waitingForAssistant, sessionID: session.id)
            guard socket.sendTurn(resolvedPayload, clientMessageID: clientMessageID) else {
                _ = mutateAndPersistQueuedTurns {
                    if addedPendingBoundary {
                        _ = removePendingPermissionTurnBoundary(
                            sessionID: session.id,
                            clientMessageID: clientMessageID
                        )
                    }
                    if let persistedRetryRequirement {
                        permissionTurnRetryRequirementsByClientMessageID[clientMessageID] = persistedRetryRequirement
                    }
                }
                conversationStore.updateSendStatus(clientMessageID: clientMessageID, sessionID: session.id, status: .failed)
                clearSessionListProjection(sessionID: session.id, clientMessageID: clientMessageID)
                clearSessionRecentActivityProjection(sessionID: session.id, clientMessageID: clientMessageID)
                clearForegroundActivity(sessionID: session.id)
                setErrorMessage(L10n.text("ui.retry_failed_websocket_not_connected"))
                return false
            }
            return true
        }

        // 权限重试必须先把旧要求原子迁移成这次请求的 pending boundary，等精确 started。
        let persistedRetryRequirement = permissionTurnRetryRequirementsByClientMessageID[clientMessageID]
        let originalPendingLocation = pendingPermissionTurnBoundaryLocation(clientMessageID: clientMessageID)
        guard let retryRequirement = persistedRetryRequirement ?? originalPendingLocation?.boundary else {
            return await sendTurn(payload, retryClientMessageID: clientMessageID, submissionContext: context)
        }
        let targetSessionID = session.id
        let reboundBoundary = PendingPermissionTurnBoundary(
            sessionID: targetSessionID,
            clientMessageID: clientMessageID,
            permissionSelection: retryRequirement.permissionSelection
        )
        guard mutateAndPersistQueuedTurns({
            permissionTurnRetryRequirementsByClientMessageID.removeValue(forKey: clientMessageID)
            if let originalPendingLocation {
                _ = removePendingPermissionTurnBoundary(
                    sessionID: originalPendingLocation.sessionID,
                    clientMessageID: clientMessageID
                )
            }
            pendingPermissionTurnBoundariesBySessionID[targetSessionID, default: []].append(reboundBoundary)
        }) else {
            return false
        }

        let didSend = await createSession(
            projectID: session.projectID,
            payload: payload,
            resume: session,
            clientMessageID: clientMessageID,
            submissionContext: context
        )
        guard !didSend else {
            return true
        }
        guard isSubmissionHostCurrent(context) else { return false }
        _ = mutateAndPersistQueuedTurns {
            if let currentLocation = pendingPermissionTurnBoundaryLocation(clientMessageID: clientMessageID) {
                _ = removePendingPermissionTurnBoundary(
                    sessionID: currentLocation.sessionID,
                    clientMessageID: clientMessageID
                )
            }
            if let originalPendingLocation {
                var boundaries = pendingPermissionTurnBoundariesBySessionID[originalPendingLocation.sessionID] ?? []
                boundaries.insert(
                    originalPendingLocation.boundary,
                    at: min(originalPendingLocation.index, boundaries.count)
                )
                pendingPermissionTurnBoundariesBySessionID[originalPendingLocation.sessionID] = boundaries
            }
            if let persistedRetryRequirement {
                permissionTurnRetryRequirementsByClientMessageID[clientMessageID] = persistedRetryRequirement
            }
        }
        return false
    }

    @discardableResult
    func retryClaudeAuthenticationFailure(_ failure: ConversationMessage) async -> Bool {
        guard failure.activityPayload?.isClaudeAuthenticationRecovery == true,
              let session = selectedSession,
              Self.normalizedRuntimeProvider(session.runtimeProvider ?? session.source) == "claude"
        else {
            return false
        }

        let failedTurnID = failure.turnID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let matchingRequests = conversationStore.messages(for: session.id).filter {
            $0.role == .user
                && $0.turnID == failedTurnID
                && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        // 认证错误可能迟到，期间用户也可能已经发出下一条请求。只重发与错误事件
        // 同 turn 且唯一的用户消息；身份缺失或歧义时 fail closed，绝不猜“最近一条”。
        guard !failedTurnID.isEmpty,
              matchingRequests.count == 1,
              let original = matchingRequests.first else {
            setErrorMessage(L10n.text("ui.original_request_for_retry_was_not_found"))
            return false
        }

        // 用户明确点击后才重发。认证失败进程已由 bridge 淘汰；沿普通 sendTurn
        // 恢复 thread 后，新 Claude 进程会自行读取并刷新最新登录状态。
        setErrorMessage(nil)
        let payload = original.turnPayload ?? CodexAppServerTurnPayload(prompt: original.content)
        let sent = await sendTurn(payload)
        if sent {
            setStatusMessage(L10n.text("ui.claude_request_sent_again"))
        }
        return sent
    }

    func suspendForBackground() {
#if DEBUG
        guard !isDebugWorkbenchUISeedActive else {
            return
        }
#endif
        invalidatePreparedConnectionChange()
        cancelAllTurnCompletionReconciliations()
        clearResumingTurnWait()
        pauseMissingAssistantReplyBackfills()
        stopAllExternalLiveSync()
        clearAllA2UIArtifacts()
        isAppInBackground = true
        retireRuntimeCapabilityRefreshForBackground()
        networkRecoveryTask?.cancel()
        networkRecoveryTask = nil
        // 全局发现跨页沿用的 cursor 只在签发它的网关连接内有效，回后台随即丢弃 Runtime bundle。
        // 旧遍历不能在回前台后用旧 bundle 重连续翻；下一轮从首页开始（#792）。
        sessionLibraryIndexRefreshJob?.task.cancel()
        sessionLibraryIndexRefreshJob = nil
        guard connectionTermination == nil, !appStore.requiresRePairing else {
            return
        }

        let reconnectSessionID = connectedSessionID
            ?? (webSocketReconnectTask == nil ? nil : selectedSessionID)
            ?? resumingTurnSessionID
            ?? networkSuspendedSessionID
        if let reconnectSessionID, sessionsByID[reconnectSessionID] != nil {
            if isNetworkUnavailable {
                networkSuspendedSessionID = reconnectSessionID
            } else {
                appLifecycleSuspendedSessionID = reconnectSessionID
                networkSuspendedSessionID = nil
            }
        }

        cancelWebSocketReconnect(resetAttempts: false)
        stopAllQueuedSessionMonitoring(preservingReconnectBudget: true)
        webSocketConnectionGeneration += 1
        let socket = webSocket
        webSocket = nil
        connectedSessionID = nil
        connectedHostScope = nil
        connectedCredentialFingerprint = nil
        runtimeEventFlushTasks.values.forEach { $0.cancel() }
        runtimeEventFlushTasks.removeAll(keepingCapacity: false)
        terminalStreamStore.removeAll(profileID: appStore.activeHostScope.profileID)
        socket?.disconnect()
        if let reconnectSessionID {
            markDispatchingQueuedTurnsNeedsConfirmation(
                sessionID: reconnectSessionID,
                message: L10n.text("ui.the_app_has_entered_the_background_and_confirmation")
            )
        }
        // iOS 可能在后台直接挂起 URLSession，未必及时回调断线。主动退役连接可避免回前台
        // 仍被旧 `.connected` 状态挡住；这里不清消息、排队 turn、审批或补充信息状态。
        setWebSocketStatus(.disconnected)
    }

    func resumeFromForeground(
        failedTailcatPathGeneration: Int? = nil,
        preparesForegroundRuntime: Bool = false,
        resumesRemoteWork: Bool = true,
        onConnectionReady: @MainActor () async -> Void = {}
    ) async {
#if DEBUG
        guard !isDebugWorkbenchUISeedActive else {
            return
        }
#endif
        guard !Task.isCancelled else { return }
        isAppInBackground = false
        notifyForegroundResumed()
        // 不用常驻 timer：App 每次回前台同步清理已触发提醒，离线或未配置时也能保持本地状态准确。
        reloadSessionReminders()
        guard resumesRemoteWork else { return }
        defer {
            resumeMissingAssistantReplyBackfillIfNeeded()
            reconcileExternalLiveSyncForSelectedSession(triggerImmediateIfBusy: true)
        }
        guard appStore.isConfigured, connectionTermination == nil, !appStore.requiresRePairing else { return }

        let foregroundSelectionLease = currentSelectionLease()
        let recoveryGeneration = beginRecoveryHistoryGeneration()
        let reconnectSessionID = appLifecycleSuspendedSessionID ?? networkSuspendedSessionID
        markResumingTurnWaitStarted(for: reconnectSessionID)
        let waitingForTailcat = failedTailcatPathGeneration != nil && needsTailcatRouteForNetworkRecovery
        guard !isNetworkUnavailable, !waitingForTailcat else {
            // 路径或代理未就绪时保留会话，等到网络恢复后再发业务请求。
            if let reconnectSessionID, sessionsByID[reconnectSessionID] != nil {
                networkSuspendedSessionID = reconnectSessionID
                appLifecycleSuspendedSessionID = nil
            }
            if isNetworkUnavailable {
                setStatusMessage(L10n.text("ui.the_network_is_unavailable_and_will_automatically_reconnect_682354fa"), presentation: .silent)
            } else if waitingForTailcat, let failedTailcatPathGeneration,
                      failedTailcatPathGeneration != networkPathGeneration, networkReachabilityStatus == .satisfied {
                // 前台探测仍在等待时到达的联网事件，已被后台状态挡住。退出后台后补上这一次恢复。
                scheduleNetworkRecovery()
            }
            return
        }
        resumeNativeHarnessHostEvents()
        let capabilityRefreshTask = await beginForegroundCapabilityRefreshIfNeeded()
        defer { capabilityRefreshTask?.cancel() }
        guard !Task.isCancelled, !isAppInBackground,
              connectionTermination == nil, !appStore.requiresRePairing else { return }
        // 凭据、线路和主机能力已经就绪。旧会话历史和列表仍由本代恢复任务负责。
        await onConnectionReady()
        guard !Task.isCancelled, !isAppInBackground, appStore.activeHostScope == foregroundSelectionLease.hostScope,
              connectionTermination == nil, !appStore.requiresRePairing else { return }
        var recoveryHistory: Task<Bool, Never>?
        if let reconnectSessionID, selectedSessionID == reconnectSessionID, isSelectionLeaseCurrent(foregroundSelectionLease) {
            // 后台挂起前收到最终回答时，turn/completed 可能落在断线窗口。先重启轻量
            // 最新 Turn 对账，与前台刷新并行；精确终态会保护后续陈旧 running 列表。
            resumeTurnCompletionReconciliationIfNeeded(
                sessionID: reconnectSessionID,
                hostScope: foregroundSelectionLease.hostScope
            )
            // 完整历史走会话所属 Runtime 的通道（路由跨 bundle 沿用），不依赖工作区列表结果。
            // 与列表刷新并行发出，别的 Runtime 列表慢或失败时不再拖住它（#790）。
            recoveryHistory = Task {
                // 排队期间通知可能重新选中同一会话，旧恢复不能取消通知刚发出的历史读取。
                guard !Task.isCancelled, isSelectionLeaseCurrent(foregroundSelectionLease) else { return false }
                return await reconcileHistoryForRecovery(
                    sessionID: reconnectSessionID,
                    generation: recoveryGeneration,
                    reconcilesSessionState: false
                )
            }
        }
        // 回前台同样可能赶上 gateway 还没恢复；做几秒的高频重试，避免单次失败后又卡到下次切换。
        await refreshUntilLoaded(
            maxWait: 10, autoAttach: false, preparesForegroundRuntime: preparesForegroundRuntime,
            recoverySelection: foregroundSelectionLease
        )
        guard !Task.isCancelled, !isAppInBackground else {
            // 并行的恢复历史不继承本任务的取消。撤掉本代 job，迟到响应才不会在后台落地。
            recoveryHistory?.cancel()
            if let reconnectSessionID,
               let job = historyLoadJobsBySessionID[reconnectSessionID],
               job.recoveryGeneration == recoveryGeneration {
                cancelHistoryLoadJob(job, sessionID: reconnectSessionID)
            }
            return
        }
        let didReconcileHistorySnapshot = await recoveryHistory?.value ?? false
        if didReconcileHistorySnapshot,
           !Task.isCancelled,
           !isAppInBackground,
           recoveryGeneration == recoveryHistoryGeneration,
           isSelectionLeaseCurrent(foregroundSelectionLease),
           let reconnectSessionID,
           selectedSessionID == reconnectSessionID,
           let session = sessionsByID[reconnectSessionID],
           !session.isLocalDraft {
            // 状态点读必须在列表落地之后：列表请求发出更早，晚到的快照不能盖掉点读结果。
            await reconcileSessionStateAfterHistoryRefresh(session, selection: foregroundSelectionLease)
        }
        guard !Task.isCancelled, !isAppInBackground else { return }
        await capabilityRefreshTask?.value
        ensureAllQueuedSessionMonitoring()

        guard recoveryGeneration == recoveryHistoryGeneration,
              connectionTermination == nil,
              !appStore.requiresRePairing,
              !isNetworkUnavailable,
              let reconnectSessionID,
              let session = sessionsByID[reconnectSessionID],
              takeSuspendedWebSocket(for: reconnectSessionID, selection: foregroundSelectionLease) else {
            return
        }
        // 首屏已对账时合并旧状态，Item 明细继续按需补齐；读取失败仍需 full replay，不能静默
        // 丢掉 detached 期间的 assistant/process 内容。
        if !enterDesktopHeldModeWithoutWriterAttachIfNeeded(for: session, refreshInBackground: true) {
            connectWebSocket(
                session,
                isReconnectAttempt: true,
                replayBufferedEvents: !didReconcileHistorySnapshot,
                allowNonRunning: true
            )
        }
    }

    func stopSelectedSession() async {
        guard let session = selectedSession else {
            return
        }
        guard canControlSession(session) else {
            setErrorMessage(L10n.text("ui.this_session_is_running_on_another_client_please"))
            return
        }
        let hostScope = appStore.activeHostScope
        do {
            let client = try clientFactory()
            try await client.stopSession(id: session.id)
            guard appStore.activeHostScope == hostScope else { return }
            applyStoppedSessionState(sessionID: session.id)
        } catch {
            guard appStore.activeHostScope == hostScope else { return }
            // 远端已经不认识这个 thread / turn 时重试不会成功。本地必须按「已停止」收敛，
            // 否则会话会永久停在执行中并保留停止控件（gh-509）。
            guard ControlCommandFailure.classify(error).isStaleTarget else {
                setErrorMessage(for: error)
                return
            }
            applyStoppedSessionState(sessionID: session.id)
        }
    }

    /// 会话停止的本地收敛：远端确认停止与「远端已经不存在该 thread / turn」共用同一条路径。
    private func applyStoppedSessionState(sessionID: SessionID) {
        updateSession(sessionID) { item in
            item.status = "closed"
            item.pendingApproval = nil
            item.activeTurnID = nil
        }
        clearForegroundActivity(sessionID: sessionID)
        clearRuntimeActivity(sessionID: sessionID)
        let didCancelQueue = cancelQueuedRunningTurns(sessionID: sessionID, markMessagesFailed: true)
        conversationStore.appendSystem(L10n.text("ui.the_session_has_been_stopped"), sessionID: sessionID)
        if connectedSessionID == sessionID || (connectedSessionID == nil && selectedSessionID == sessionID) {
            disconnectWebSocket()
        }
        if didCancelQueue {
            setStatusMessage(L10n.text("ui.session_stopped"))
        }
    }
}
