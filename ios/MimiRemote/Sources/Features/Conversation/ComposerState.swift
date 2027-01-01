import Foundation

enum ComposerPrimaryAction: Equatable {
    case submit
    case stopCurrentReply

    static func resolve(canSubmitDraft: Bool, canStopCurrentReply: Bool) -> ComposerPrimaryAction {
        // 运行中只有草稿此刻确实可提交时，发送/排队才抢占主按钮。
        // 上传、加载或额度限制暂时阻塞提交时保留“停止”，同时不丢弃用户草稿。
        canStopCurrentReply && !canSubmitDraft ? .stopCurrentReply : .submit
    }
}

struct SubmittedComposerDraft {
    let text: String
    let attachments: [CodexAppServerUserInput]
    let payload: CodexAppServerTurnPayload
    let permissionSelection: ComposerPermissionSelectionSnapshot
    let voiceDraftNeedsReview: Bool
    // 发送清空后的内容版本。异步失败返回时，只有版本未变化才允许恢复，
    // 避免覆盖用户在等待期间输入的下一条消息。
    let clearedContentRevision: UInt64
}

enum ComposerDraftScopeKey: Hashable {
    case session(SessionID)
    case newSession(projectID: String)
    case none

    static func current(selectedSessionID: SessionID?, selectedProjectID: String?) -> ComposerDraftScopeKey {
        if let selectedSessionID, !selectedSessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .session(selectedSessionID)
        }
        if let selectedProjectID, !selectedProjectID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .newSession(projectID: selectedProjectID)
        }
        return .none
    }

}

struct ManualSkillInputRequest: Identifiable {
    struct Target: Equatable {
        let selection: SessionSelectionLease
        let runtimeProvider: String
        let cwd: String?
    }

    let id = UUID()
    let target: Target

    func accepts(_ current: Target?, presentedID: UUID?) -> Bool {
        id == presentedID && target == current
    }
}

struct ComposerTransientSelectionCheckpoint {
    let instanceID: UUID
    let scopeRevision: UInt64
    let deliveryRevision: UInt64
    let cachedDeliveryRevision: UInt64
    let sendModeRevision: UInt64
    let cachedSendModeRevision: UInt64
    /// 本次 turn/start 实际提交的协作模式；发送被接受后据此忽略服务端回报的同一模式。
    var submittedCollaborationMode: CodexAppServerTurnOptions.CollaborationMode?

    func restoration(
        activeInstanceID: UUID?,
        activeScope: ComposerDraftScopeKey,
        selectedScope: ComposerDraftScopeKey,
        scopeRevision: UInt64,
        deliveryRevision: UInt64,
        sendModeRevision: UInt64
    ) -> (delivery: Bool, sendMode: Bool) {
        let sameActivation = instanceID == activeInstanceID
            && activeScope == selectedScope
            && self.scopeRevision == scopeRevision
        return (
            delivery: sameActivation && self.deliveryRevision == deliveryRevision,
            sendMode: sameActivation && self.sendModeRevision == sendModeRevision
        )
    }
}

enum ComposerTurnSettingsPolicy: Equatable {
    case editable
    case unavailable

    static let unavailableMenuNotice = String(
        localized: "ui.model_and_plan_mode_require_session_control"
    )

    static func resolve(canControlSession: Bool) -> ComposerTurnSettingsPolicy {
        // 模型和计划模式都是下一回合设置，应跟随真实 Writer 控制权，而不是会话来源。
        // 这样移动端创建或接管的共享 Thread 不会在首轮发送后被误锁。
        canControlSession ? .editable : .unavailable
    }

    var allowsTurnSettingsEditing: Bool {
        self == .editable
    }
}

struct ComposerDraftSnapshot: Equatable {
    var text: String
    var attachments: [CodexAppServerUserInput]
    var voiceDraftNeedsReview: Bool

    static let empty = ComposerDraftSnapshot(text: "", attachments: [], voiceDraftNeedsReview: false)

    init(text: String, attachments: [CodexAppServerUserInput], voiceDraftNeedsReview: Bool) {
        self.text = text
        self.attachments = attachments
        self.voiceDraftNeedsReview = voiceDraftNeedsReview && Self.containsNonWhitespace(text)
    }

    init(submitted: SubmittedComposerDraft) {
        self.init(
            text: submitted.text,
            attachments: submitted.attachments,
            voiceDraftNeedsReview: submitted.voiceDraftNeedsReview
        )
    }

    var isEmpty: Bool {
        !Self.containsNonWhitespace(text) && attachments.isEmpty
    }

    private static func containsNonWhitespace(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            !CharacterSet.whitespacesAndNewlines.contains(scalar)
        }
    }
}

struct ComposerDraftCache {
    private var snapshotsByScope: [ComposerDraftScopeKey: ComposerDraftSnapshot] = [:]
    private var recentlyUsedScopes: [ComposerDraftScopeKey] = []
    private var byteCountByScope: [ComposerDraftScopeKey: Int] = [:]
    private var retainedByteCount = 0
    static let retainedDraftLimit = 24
    static let retainedDraftByteLimit = 32 * 1_024 * 1_024

    mutating func save(_ snapshot: ComposerDraftSnapshot, for scope: ComposerDraftScopeKey) {
        guard scope != .none else {
            return
        }
        // 空草稿直接移除，避免用户发出或删空后再次切回时恢复旧内容。
        if snapshot.isEmpty {
            remove(scope: scope)
        } else {
            retainedByteCount -= byteCountByScope[scope] ?? 0
            snapshotsByScope[scope] = snapshot
            let byteCount = Self.estimatedByteCount(of: snapshot)
            byteCountByScope[scope] = byteCount
            retainedByteCount += byteCount
            touch(scope)
            // 图片是 base64 内联数据，必须同时限制会话数和总字节数；单张超限草稿仍保留当前作用域。
            while recentlyUsedScopes.count > 1,
                  (recentlyUsedScopes.count > Self.retainedDraftLimit || retainedByteCount > Self.retainedDraftByteLimit) {
                let evictedScope = recentlyUsedScopes.removeFirst()
                snapshotsByScope.removeValue(forKey: evictedScope)
                retainedByteCount -= byteCountByScope.removeValue(forKey: evictedScope) ?? 0
            }
        }
    }

    mutating func remove(scope: ComposerDraftScopeKey) {
        snapshotsByScope.removeValue(forKey: scope)
        retainedByteCount -= byteCountByScope.removeValue(forKey: scope) ?? 0
        recentlyUsedScopes.removeAll { $0 == scope }
    }

    mutating func removeAll() {
        snapshotsByScope.removeAll(keepingCapacity: false)
        byteCountByScope.removeAll(keepingCapacity: false)
        recentlyUsedScopes.removeAll(keepingCapacity: false)
        retainedByteCount = 0
    }

    func snapshot(for scope: ComposerDraftScopeKey) -> ComposerDraftSnapshot {
        snapshotsByScope[scope] ?? .empty
    }

    private mutating func touch(_ scope: ComposerDraftScopeKey) {
        recentlyUsedScopes.removeAll { $0 == scope }
        recentlyUsedScopes.append(scope)
    }

    static func estimatedByteCount(of snapshot: ComposerDraftSnapshot) -> Int {
        snapshot.text.utf8.count + snapshot.attachments.reduce(into: 0) { result, item in
            switch item {
            case .text(let text, let elements):
                result += text.utf8.count + elements.count * 64
            case .image(let url, _):
                result += url.utf8.count
            case .localImage(let path, _):
                result += path.utf8.count
            case .uploadedFile(let file):
                result += file.name.utf8.count
                result += file.extractedText.utf8.count
                result += file.pageImageDataURLs.reduce(0) { $0 + $1.utf8.count }
            case .skill(let name, let path), .mention(let name, let path):
                result += name.utf8.count + path.utf8.count
            }
        }
    }
}

enum ComposerModelSelectionCompatibility {
    static func modelID(_ modelID: String?, runtimeProvider: String?) -> String? {
        // 目录升级不能把用户明确选择的 Fable 静默改为服务端默认的 Opus。
        guard CodexAppServerSessionRuntime.normalizedRuntimeProvider(runtimeProvider) == "claude",
              modelID == "claude-fable-5" else { return modelID }
        return "claude-fable-5-1"
    }

    static func apply(to options: inout CodexAppServerTurnOptions) {
        options.model = modelID(options.model, runtimeProvider: options.runtimeProvider)
    }

    static func optionID(_ optionID: String?, runtimeProvider: String) -> String? {
        guard CodexAppServerSessionRuntime.normalizedRuntimeProvider(runtimeProvider) == "claude",
              let optionID else { return optionID }
        // 设置保存的是 runtime@model@provider，历史版本也可能只保存裸模型 ID。
        var components = optionID.components(separatedBy: "@")
        if components.count >= 2, components[0] == "claude" {
            components[1] = modelID(components[1], runtimeProvider: runtimeProvider)!
            return components.joined(separator: "@")
        }
        return modelID(optionID, runtimeProvider: runtimeProvider)
    }
}

struct ComposerModelSelectionSnapshot: Equatable {
    var harnessModelSource: CodexAppServerTurnOptions.HarnessComposerModelSource?
    var pendingModelOptionID: String?
    var runtimeProvider: String?
    var model: String?
    var modelProvider: String?
    var reasoningEffort: CodexAppServerReasoningEffort?
    var serviceTier: String?

    init(options: CodexAppServerTurnOptions) {
        harnessModelSource = options.harnessComposerModelSource
        pendingModelOptionID = options.pendingModelOptionID
        runtimeProvider = options.runtimeProvider
        model = ComposerModelSelectionCompatibility.modelID(options.model, runtimeProvider: options.runtimeProvider)
        modelProvider = options.modelProvider
        reasoningEffort = options.reasoningEffort
        serviceTier = options.serviceTier
    }

    func apply(to options: inout CodexAppServerTurnOptions) {
        options.harnessComposerModelSource = harnessModelSource
        options.pendingModelOptionID = pendingModelOptionID
        options.runtimeProvider = runtimeProvider
        // 恢复时也做兼容处理，覆盖目录刷新前已经留在会话缓存里的快照。
        options.model = ComposerModelSelectionCompatibility.modelID(model, runtimeProvider: runtimeProvider)
        options.modelProvider = modelProvider
        options.reasoningEffort = reasoningEffort
        options.serviceTier = serviceTier
    }
}

struct ComposerModelSelectionCache {
    private var snapshotsByScope: [ComposerDraftScopeKey: ComposerModelSelectionSnapshot] = [:]

    mutating func save(_ snapshot: ComposerModelSelectionSnapshot, for scope: ComposerDraftScopeKey) {
        guard scope != .none else {
            return
        }
        // 模型偏好与正文是否为空无关；即使消息已经发出，也要在切回会话时恢复。
        snapshotsByScope[scope] = snapshot
    }

    func snapshot(for scope: ComposerDraftScopeKey) -> ComposerModelSelectionSnapshot? {
        snapshotsByScope[scope]
    }

    mutating func remove(scope: ComposerDraftScopeKey) {
        snapshotsByScope.removeValue(forKey: scope)
    }

    mutating func removeAll() {
        snapshotsByScope.removeAll(keepingCapacity: false)
    }
}

enum DefaultModelRuntime: String, CaseIterable, Hashable, Identifiable {
    case codex
    case claude
    case agy
    case deepseek
    case pi

    var id: String { rawValue }

    var payloadRuntimeProvider: String? {
        self == .codex ? nil : rawValue
    }
}

struct DefaultModelSelection: Equatable {
    let isPinned: Bool
    let option: CodexAppServerModelOption
    let effort: CodexAppServerReasoningEffort?
}

enum DefaultModelPreferences {
    static let codexModelOptionIDKey = "composer.defaultModel.codex.optionID"
    static let codexReasoningEffortKey = "composer.defaultModel.codex.reasoningEffort"
    static let claudeModelOptionIDKey = "composer.defaultModel.claude.optionID"
    static let claudeReasoningEffortKey = "composer.defaultModel.claude.reasoningEffort"
    static let agyModelOptionIDKey = "composer.defaultModel.agy.optionID"
    static let agyReasoningEffortKey = "composer.defaultModel.agy.reasoningEffort"
    static let deepSeekModelOptionIDKey = "composer.defaultModel.deepseek.optionID"
    static let deepSeekReasoningEffortKey = "composer.defaultModel.deepseek.reasoningEffort"

    /// 默认值是本机偏好，不跟随 Host 或会话保存；只有“没有会话快照”时才会被 Composer 使用。
    static func options(
        for runtimeProvider: String,
        allOptions: [CodexAppServerModelOption],
        session: AgentSession? = nil
    ) -> [CodexAppServerModelOption] {
        let runtime = CodexAppServerSessionRuntime.normalizedRuntimeProvider(runtimeProvider)
        let available = CodexAppServerModelOption.visibleOptions(for: runtime, in: allOptions)
        // ACP 会话的实际档位可能与账号目录不同。选择器与提交校验必须使用同一份会话能力。
        if runtime == "agy", let model = session?.agyModel { return available.map(model.menuOption) }
        guard available.isEmpty else {
            return available
        }
        let fallback: [CodexAppServerModelOption]
        switch runtime {
        case "claude": fallback = CodexAppServerModelOption.builtInClaudeFallback
        case "codex": fallback = CodexAppServerModelOption.builtInFallback
        default: return []
        }
        // 仅有隐藏项时也不能把上游明确隐藏的同名型号作为离线兜底送出。
        let hidden = Set(allOptions.filter {
            $0.hidden && CodexAppServerSessionRuntime.normalizedRuntimeProvider($0.runtimeProvider) == runtime
        }.map { $0.model.lowercased() })
        return fallback.filter { !hidden.contains($0.model.lowercased()) }
    }

    static func hasResolvedCatalog(for runtime: String?, in allOptions: [CodexAppServerModelOption]) -> Bool {
        CodexAppServerModelOption.visibleOptions(for: runtime, in: allOptions).contains { !$0.isUnresolvedClaudeAlias }
    }

    static func modelOptionIDKey(for runtimeProvider: String) -> String {
        switch CodexAppServerSessionRuntime.normalizedRuntimeProvider(runtimeProvider) {
        case "claude": claudeModelOptionIDKey
        case "agy": agyModelOptionIDKey
        case "deepseek": deepSeekModelOptionIDKey
        case "pi": "composer.defaultModel.pi.optionID"
        default: codexModelOptionIDKey
        }
    }

    static func reasoningEffortKey(for runtimeProvider: String) -> String {
        switch CodexAppServerSessionRuntime.normalizedRuntimeProvider(runtimeProvider) {
        case "claude": claudeReasoningEffortKey
        case "agy": agyReasoningEffortKey
        case "deepseek": deepSeekReasoningEffortKey
        case "pi": "composer.defaultModel.pi.reasoningEffort"
        default: codexReasoningEffortKey
        }
    }

    static func storedModelOptionID(
        for runtimeProvider: String,
        in defaults: UserDefaults = .standard
    ) -> String? {
        let key = modelOptionIDKey(for: runtimeProvider)
        let storedID = defaults.string(forKey: key)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .appServerNilIfEmpty
        let migratedID = ComposerModelSelectionCompatibility.optionID(storedID, runtimeProvider: runtimeProvider)
        if migratedID != storedID {
            defaults.set(migratedID, forKey: key)
        }
        return migratedID
    }

    static func storedReasoningEffort(
        for runtimeProvider: String,
        in defaults: UserDefaults = .standard
    ) -> CodexAppServerReasoningEffort? {
        guard let rawValue = defaults.string(forKey: reasoningEffortKey(for: runtimeProvider)) else {
            return nil
        }
        return CodexAppServerReasoningEffort(rawValue: rawValue)
    }

    static func pinnedOption(
        id: String,
        in candidates: [CodexAppServerModelOption]
    ) -> CodexAppServerModelOption? {
        guard !id.isEmpty else { return nil }
        if let exact = candidates.first(where: { $0.id == id }) { return exact }
        // 内置 Codex 只保存裸型号。Claude 稳定别名在线时可能不带 anthropic 后缀。
        // DeepSeek 同名模型可来自不同供应商，只接受上方完整 ID 匹配。
        return candidates.first { option in
            switch CodexAppServerSessionRuntime.normalizedRuntimeProvider(option.runtimeProvider) {
            case "codex": return option.model == id
            case "claude":
                if option.model == "claude-fable-5-1", id == option.model { return true }
                guard option.provider == nil || option.provider == "anthropic",
                      CodexAppServerModelOption.builtInClaudeFallback.contains(where: { $0.model == option.model })
                else { return false }
                return id == "claude@\(option.model)" || id == "claude@\(option.model)@anthropic"
            default: return false
            }
        }
    }

    static func resolvePendingModelPin(
        in options: inout CodexAppServerTurnOptions,
        allOptions: [CodexAppServerModelOption]
    ) {
        guard let id = options.pendingModelOptionID else { return }
        guard options.model == nil else {
            options.pendingModelOptionID = nil
            return
        }
        let catalog = CodexAppServerModelOption.visibleOptions(for: options.runtimeProvider, in: allOptions)
        guard let pinned = pinnedOption(id: id, in: catalog) else {
            // 仅收到 Claude 临时别名时继续等目录。DeepSeek 固定路由缺失时禁止静默换供应商。
            if !RuntimeFeatureSupport.isDeepSeek(options.runtimeProvider), catalog.contains(where: { !$0.isUnresolvedClaudeAlias }) {
                options.pendingModelOptionID = nil
            }
            return
        }
        options.pendingModelOptionID = nil
        options.model = pinned.model
        options.modelProvider = pinned.provider
    }

    static func resolvedSelection(
        for runtimeProvider: String,
        allOptions: [CodexAppServerModelOption],
        defaults: UserDefaults = .standard
    ) -> DefaultModelSelection? {
        let candidates = options(for: runtimeProvider, allOptions: allOptions)
        let savedID = storedModelOptionID(for: runtimeProvider, in: defaults)
        let pinned = savedID.flatMap { pinnedOption(id: $0, in: candidates) }
        if savedID == "claude-fable-5-1", let pinned,
           CodexAppServerSessionRuntime.normalizedRuntimeProvider(runtimeProvider) == "claude" {
            // 保留旧版 Fable 裸 ID 到目录完整 ID 的迁移。
            defaults.set(pinned.id, forKey: modelOptionIDKey(for: runtimeProvider))
        }
        guard let option = pinned ?? CodexAppServerModelOption.catalogDefault(in: candidates) else {
            return nil
        }

        let layout = ModelReasoningGridCatalog.layout(
            runtimeProvider: runtimeProvider,
            options: candidates
        )
        let visibleEfforts = ModelReasoningGridCatalog.visibleEfforts(
            for: option,
            layout: layout
        )
        let storedEffort = storedReasoningEffort(for: runtimeProvider, in: defaults)
            .flatMap { visibleEfforts.contains($0) ? $0 : nil }
        let effort = storedEffort
            ?? ModelReasoningGridCatalog.preferredDefaultEffort(
                runtimeProvider: runtimeProvider,
                option: option,
                layout: layout
            )
        return DefaultModelSelection(isPinned: pinned != nil, option: option, effort: effort)
    }

    /// 跟随模式只借用目录选项解析能力，发送前再用当前助手的目录补齐型号和供应商。
    static func applyDefault(
        for runtimeProvider: String,
        allOptions: [CodexAppServerModelOption],
        defaults: UserDefaults = .standard,
        session: AgentSession? = nil,
        to options: inout CodexAppServerTurnOptions
    ) {
        options.pendingModelOptionID = nil
        let isDeepSeek = RuntimeFeatureSupport.isDeepSeek(runtimeProvider)
        if isDeepSeek, let session, !session.isLocalDraft {
            options.useHarnessSessionModel(session.harnessModelSelection)
            return
        }
        defer { options.harnessComposerModelSource = isDeepSeek ? .draftDefault : nil }
        let runtime = CodexAppServerSessionRuntime.normalizedRuntimeProvider(runtimeProvider)
        let selection = resolvedSelection(for: runtime, allOptions: allOptions, defaults: defaults)
        let pin = storedModelOptionID(for: runtime, in: defaults)
        let unresolvedPin = selection?.isPinned == true ? nil : pin
        if !hasResolvedCatalog(for: runtime, in: allOptions) || (isDeepSeek && unresolvedPin != nil) {
            // 草稿先保留意图和档位。离线目录只用于明确选择，不能把兜底型号固化到草稿。
            let pinned = selection?.isPinned == true ? selection?.option : nil
            options.runtimeProvider = runtime
            options.model = pinned?.model
            options.modelProvider = pinned?.provider
            options.pendingModelOptionID = unresolvedPin
            options.reasoningEffort = storedReasoningEffort(for: runtime, in: defaults) ?? selection?.effort
            options.serviceTier = nil
            return
        }
        guard let selection else { return }
        ModelReasoningGridCatalog.applySelection(
            option: selection.option,
            effort: selection.effort,
            preservesServerDefault: !selection.isPinned,
            fallbackRuntimeProvider: selection.isPinned ? DefaultModelRuntime(rawValue: runtime)?.payloadRuntimeProvider : runtime,
            to: &options
        )
        options.serviceTier = nil
    }

    static func reset(for runtimeProvider: String, in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: modelOptionIDKey(for: runtimeProvider))
        defaults.removeObject(forKey: reasoningEffortKey(for: runtimeProvider))
    }
}

/// 「默认发送方式」偏好。会话运行中再发一条消息时，默认排队到下一回合还是引导当前回复。
///
/// 只保留一个全局偏好，不按运行时分开存：引导的可用性只取决于会话是否运行中、有没有
/// 活动 turn、权限选择是否需要新 turn，Codex 与 Claude 走的都是同一条 `turn/steer`。
extension RunningTurnDelivery: Identifiable {
    static let defaultStorageKey = "composer.defaultRunningTurnDelivery"
    /// 没存过偏好时保持既有行为：排队最安全，不会改写正在生成的回复。
    static let fallbackDefault: RunningTurnDelivery = .queued

    var id: String { rawValue }

    static func stored(_ rawValue: String) -> RunningTurnDelivery {
        RunningTurnDelivery(rawValue: rawValue) ?? fallbackDefault
    }

    /// 切换会话、发送成功或引导可用性变化后，输入区该回到哪个发送方式。
    ///
    /// 引导只对当前正在生成的这一条回复生效，所以每次上下文重置都重新取偏好；
    /// 当前不具备引导条件时必须回落排队，不能因为偏好选了引导就把消息发失败。
    static func restoredSelection(
        default preference: RunningTurnDelivery,
        canUseGuidedFollowUp: Bool
    ) -> RunningTurnDelivery {
        canUseGuidedFollowUp ? preference : .queued
    }

    var title: String {
        switch self {
        case .queued:
            return L10n.text("ui.queue")
        case .guided:
            return L10n.text("ui.guide")
        }
    }

    var detail: String {
        switch self {
        case .queued:
            return L10n.text("ui.default_send_method_queue_detail")
        case .guided:
            return L10n.text("ui.default_send_method_steer_detail")
        }
    }

    var systemImage: String {
        switch self {
        case .queued:
            return "clock"
        case .guided:
            return "text.bubble"
        }
    }

    /// 输入区菜单里的「（默认）」跟随偏好，不再固定写在排队项上。
    func menuTitle(isDefault: Bool, isGuidedAvailable: Bool) -> String {
        switch self {
        case .queued:
            return isDefault ? L10n.text("ui.queue_default") : L10n.text("ui.queue_for_next_round")
        case .guided:
            guard isGuidedAvailable else {
                return L10n.text("ui.guide_current_reply_no_active_round_currently")
            }
            return isDefault ? L10n.text("ui.steer_current_reply_default") : L10n.text("ui.lead_current_reply")
        }
    }
}

/// A temporary Queue/Steer choice belongs to one active reply, even when steering
/// remains available while the session moves directly to another reply.
struct RunningTurnDeliveryContext: Equatable {
    let turnID: TurnID?
    let canGuide: Bool
}

struct ComposerDeliverySelectionCache {
    private(set) var scope: ComposerDraftScopeKey = .none
    private(set) var context = RunningTurnDeliveryContext(turnID: nil, canGuide: false)
    private(set) var configuredDefault: RunningTurnDelivery = .fallbackDefault
    private(set) var selection: RunningTurnDelivery?
    private(set) var revision: UInt64 = 0

    func selection(for scope: ComposerDraftScopeKey, context: RunningTurnDeliveryContext, default configuredDefault: RunningTurnDelivery) -> RunningTurnDelivery? {
        self.scope == scope && self.context == context && self.configuredDefault == configuredDefault ? selection : nil
    }

    mutating func selectionForActivation(
        of scope: ComposerDraftScopeKey, context: RunningTurnDeliveryContext,
        default configuredDefault: RunningTurnDelivery
    ) -> RunningTurnDelivery? {
        let restored = selection(for: scope, context: context, default: configuredDefault)
        if restored == nil { clear() }
        return restored
    }

    mutating func save(_ selection: RunningTurnDelivery, for scope: ComposerDraftScopeKey, context: RunningTurnDeliveryContext, default configuredDefault: RunningTurnDelivery) {
        guard self.scope != scope || self.context != context || self.configuredDefault != configuredDefault || self.selection != selection else { return }
        self.scope = scope
        self.context = context
        self.configuredDefault = configuredDefault
        self.selection = selection
        revision &+= 1
    }

    mutating func migrateScope(from previous: ComposerDraftScopeKey, to next: ComposerDraftScopeKey) {
        guard scope == previous, selection != nil else { return }
        scope = next
    }

    mutating func clear() {
        guard selection != nil else { return }
        selection = nil
        revision &+= 1
    }

    mutating func clearIfUnchanged(revision: UInt64) -> ComposerDraftScopeKey? {
        guard self.revision == revision, selection != nil else { return nil }
        let affectedScope = scope
        clear()
        return affectedScope
    }
}

enum ComposerPermissionMode: String, CaseIterable, Identifiable, Codable {
    case requestApproval
    case acceptEdits
    case readOnly
    case autoApprove
    case fullAccess

    static let standardModes: [ComposerPermissionMode] = [.requestApproval, .readOnly, .autoApprove, .fullAccess]
    static let defaultStorageKey = "composer.defaultPermissionMode"
    static let defaultMode: ComposerPermissionMode = .fullAccess

    var id: String { rawValue }

    static func stored(_ rawValue: String) -> ComposerPermissionMode {
        ComposerPermissionMode(rawValue: rawValue) ?? defaultMode
    }

    init?(builtInPermissionProfileID rawValue: String) {
        switch rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case ":read-only":
            self = .readOnly
        case ":workspace":
            self = .requestApproval
        case ":accept-edits":
            self = .acceptEdits
        case ":auto-approve":
            self = .autoApprove
        case ":danger-full-access":
            self = .fullAccess
        default:
            return nil
        }
    }

    init(options: CodexAppServerTurnOptions) {
        let reviewer = options.approvalsReviewer.trimmingCharacters(in: .whitespacesAndNewlines)
        if options.sandboxMode == .readOnly {
            self = .readOnly
        } else if options.sandboxMode == .dangerFullAccess {
            self = .fullAccess
        } else if options.approvalPolicy == .onRequest, reviewer == Self.acceptEditsReviewer {
            self = .acceptEdits
        } else if options.approvalPolicy == .onRequest, reviewer == Self.autoReviewer {
            self = .autoApprove
        } else {
            self = .requestApproval
        }
    }

    var title: String {
        switch self {
        case .requestApproval:
            return L10n.text("ui.request_approval")
        case .acceptEdits:
            return L10n.text("ui.accept_edits")
        case .readOnly:
            return L10n.text("ui.read_only")
        case .autoApprove:
            return L10n.text("ui.approval_for_me")
        case .fullAccess:
            return L10n.text("ui.full_access")
        }
    }

    var detail: String {
        switch self {
        case .requestApproval:
            return L10n.text("ui.can_write_to_the_current_workspace_and_be")
        case .acceptEdits:
            return L10n.text("ui.accept_edits_detail")
        case .readOnly:
            return L10n.text("ui.do_not_write_files_by_default")
        case .autoApprove:
            return L10n.text("ui.leave_low_risk_approvals_to_agents")
        case .fullAccess:
            return L10n.text("ui.allow_access_to_entire_file_system")
        }
    }

    var systemImage: String {
        switch self {
        case .requestApproval:
            return "lock.shield"
        case .acceptEdits:
            return "pencil.and.outline"
        case .readOnly:
            return "eye"
        case .autoApprove:
            return "checkmark.shield"
        case .fullAccess:
            return "exclamationmark.shield"
        }
    }

    var approvalPolicy: CodexAppServerApprovalPolicy {
        switch self {
        case .requestApproval, .acceptEdits, .readOnly, .autoApprove:
            return .onRequest
        case .fullAccess:
            return .never
        }
    }

    var approvalsReviewer: String {
        switch self {
        case .requestApproval, .readOnly, .fullAccess:
            return "user"
        case .acceptEdits:
            return Self.acceptEditsReviewer
        case .autoApprove:
            return Self.autoReviewer
        }
    }

    var sandboxMode: CodexAppServerSandboxMode {
        switch self {
        case .autoApprove, .acceptEdits, .requestApproval:
            return .workspaceWrite
        case .readOnly:
            return .readOnly
        case .fullAccess:
            return .dangerFullAccess
        }
    }

    func apply(to options: inout CodexAppServerTurnOptions) {
        // 选择旧权限预设表示显式退出命名档案，确保请求只走一条权限通道。
        options.preservesThreadPermissionSettings = false
        options.permissionProfileID = nil
        options.approvalPolicy = approvalPolicy
        options.approvalsReviewer = approvalsReviewer
        options.sandboxMode = sandboxMode
        // 权限预设只开放“审批策略 + 本项目沙盒”这条安全通道；移动端仍不打开网络访问。
        options.networkAccess = false
    }

    private static let autoReviewer = "auto_review"
    private static let acceptEditsReviewer = "accept_edits"
}

struct ComposerPermissionSelectionSnapshot: Codable, Equatable {
    var preservesThreadSettings: Bool
    var profileID: String?
    var mode: ComposerPermissionMode
    var requiresNewTurn: Bool

    init(options: CodexAppServerTurnOptions, requiresNewTurn: Bool = false) {
        preservesThreadSettings = options.preservesThreadPermissionSettings
        profileID = options.permissionProfileID?
            .trimmingCharacters(in: .whitespacesAndNewlines).appServerNilIfEmpty
        mode = ComposerPermissionMode(options: options)
        self.requiresNewTurn = requiresNewTurn
    }

    func apply(to options: inout CodexAppServerTurnOptions) {
        if preservesThreadSettings {
            options.preservesThreadPermissionSettings = true
            options.permissionProfileID = nil
            options.networkAccess = false
        } else if let profileID {
            options.preservesThreadPermissionSettings = false
            options.permissionProfileID = profileID
            options.approvalPolicy = .forPermissionProfileID(profileID)
            options.approvalsReviewer = "user"
            options.networkAccess = false
        } else {
            mode.apply(to: &options)
        }
    }
}

struct ComposerPermissionSelectionCache {
    private var snapshotsByScope: [ComposerDraftScopeKey: ComposerPermissionSelectionSnapshot] = [:]

    mutating func save(_ snapshot: ComposerPermissionSelectionSnapshot, for scope: ComposerDraftScopeKey) {
        guard scope != .none else { return }
        snapshotsByScope[scope] = snapshot
    }

    func snapshot(for scope: ComposerDraftScopeKey) -> ComposerPermissionSelectionSnapshot? {
        snapshotsByScope[scope]
    }

    mutating func remove(scope: ComposerDraftScopeKey) {
        snapshotsByScope.removeValue(forKey: scope)
    }

    mutating func removeAll() {
        snapshotsByScope.removeAll(keepingCapacity: false)
    }
}

enum ComposerSendMode: String, CaseIterable, Identifiable {
    case standard
    case goal
    case plan

    var id: String { rawValue }
}

enum ComposerCollaborationModeSync {
    static func resolvedSendMode(
        authoritativeMode: CodexAppServerTurnOptions.CollaborationMode?,
        currentMode: ComposerSendMode,
        userChoiceRevision: UInt64,
        baselineRevision: UInt64
    ) -> ComposerSendMode? {
        guard let authoritativeMode,
              userChoiceRevision == baselineRevision,
              currentMode != .goal
        else {
            return nil
        }
        return authoritativeMode == .plan ? .plan : .standard
    }

    /// 发送被接受后要忽略的权威模式。服务端随后回报的是本次提交的模式；发送前的缓存
    /// 可能为空或仍是旧值，按缓存忽略会让迟到的 Plan 通知把已复位的输入区切回 Plan。
    static func authoritativeModeToSuppressAfterSubmit(
        submittedMode: CodexAppServerTurnOptions.CollaborationMode?,
        cachedAuthoritativeMode: CodexAppServerTurnOptions.CollaborationMode?
    ) -> CodexAppServerTurnOptions.CollaborationMode? {
        submittedMode ?? cachedAuthoritativeMode
    }
}

struct ComposerModeResetEvent: Equatable {
    let scope: ComposerDraftScopeKey
    let revision: UInt64
}

struct ComposerDeliveryResetEvent: Equatable {
    let scope: ComposerDraftScopeKey
    let revision: UInt64
}

struct ComposerSendModeCache {
    private var storedScope: ComposerDraftScopeKey = .none
    private var storedMode: ComposerSendMode = .standard
    private var suppressedAuthoritativeModes: [
        ComposerDraftScopeKey: CodexAppServerTurnOptions.CollaborationMode
    ] = [:]
    private(set) var revision: UInt64 = 0

    func modeForReappearance(of scope: ComposerDraftScopeKey) -> ComposerSendMode {
        storedScope == scope ? storedMode : .standard
    }

    func modeForScopeActivation(
        previousScope: ComposerDraftScopeKey,
        nextScope: ComposerDraftScopeKey,
        currentMode: ComposerSendMode,
        isOptimisticSessionHandoff: Bool
    ) -> ComposerSendMode {
        if isOptimisticSessionHandoff {
            // local:* 切换到服务端 thread ID 是同一会话的身份交接，不应清掉发送模式。
            return currentMode
        }
        guard previousScope == .none, storedScope == nextScope else {
            // 真正切换 thread / 项目时回到标准发送，避免跨会话带入目标或计划。
            return .standard
        }
        // 横竖屏或导航容器重建时，恢复同一 SessionStore、同一 scope 的选择。
        return storedMode
    }

    mutating func save(_ mode: ComposerSendMode, for scope: ComposerDraftScopeKey) {
        guard storedScope != scope || storedMode != mode else { return }
        storedScope = scope
        storedMode = mode
        revision &+= 1
    }

    mutating func migrateScope(
        from previousScope: ComposerDraftScopeKey,
        to nextScope: ComposerDraftScopeKey,
        mode: ComposerSendMode
    ) {
        guard storedScope == previousScope, storedMode == mode else {
            save(mode, for: nextScope)
            return
        }
        storedScope = nextScope
        if let suppressedMode = suppressedAuthoritativeModes.removeValue(forKey: previousScope) {
            suppressedAuthoritativeModes[nextScope] = suppressedMode
        }
    }

    mutating func suppressAuthoritativeMode(
        _ mode: CodexAppServerTurnOptions.CollaborationMode?,
        for scope: ComposerDraftScopeKey
    ) {
        suppressedAuthoritativeModes[scope] = mode
    }

    mutating func shouldApplyAuthoritativeMode(
        _ mode: CodexAppServerTurnOptions.CollaborationMode,
        for scope: ComposerDraftScopeKey
    ) -> Bool {
        guard let suppressedMode = suppressedAuthoritativeModes[scope] else { return true }
        guard suppressedMode != mode else { return false }
        // 同一会话出现不同值才算新的权威状态；此后恢复正常同步。
        suppressedAuthoritativeModes.removeValue(forKey: scope)
        return true
    }

    mutating func clearSubmittedModeIfUnchanged(revision: UInt64) -> ComposerDraftScopeKey? {
        guard self.revision == revision else { return nil }
        let scope = storedScope
        save(.standard, for: scope)
        return scope
    }

    mutating func removeAll() {
        storedScope = .none
        storedMode = .standard
        suppressedAuthoritativeModes = [:]
        revision &+= 1
    }
}

struct ComposerState {
    var draft = "" {
        didSet {
            hasNonWhitespaceDraft = Self.containsNonWhitespace(draft)
            if !hasNonWhitespaceDraft {
                voiceDraftNeedsReview = false
            }
            if draft != oldValue {
                contentRevision &+= 1
            }
        }
    }
    // 大图的 id 需要逐字节读取数据。仅在附件写入时生成，编辑草稿时按原始下标复用。
    private(set) var attachmentIDs: [String] = []
    var attachments: [CodexAppServerUserInput] = [] {
        didSet {
            attachmentIDs = attachments.map(\.id)
            if attachments != oldValue {
                contentRevision &+= 1
            }
        }
    }
    var turnOptions: CodexAppServerTurnOptions = .default
    var sendMode: ComposerSendMode = .standard
    private(set) var permissionSelectionRequiresNewTurn = false
    private(set) var hasNonWhitespaceDraft = false
    private(set) var voiceDraftNeedsReview = false
    private(set) var contentRevision: UInt64 = 0
    private var voiceDraftBase: String?
    private var voiceLastRenderedDraft: String?
    private var voiceRealtimeManualSuffix = ""

    init(defaultPermissionMode: ComposerPermissionMode = .defaultMode) {
        defaultPermissionMode.apply(to: &turnOptions)
    }

    var isEmpty: Bool {
        !hasNonWhitespaceDraft && attachments.isEmpty
    }

    func canSubmit(isLoading: Bool) -> Bool {
        !isEmpty && !isLoading
    }

    var permissionMode: ComposerPermissionMode {
        ComposerPermissionMode(options: turnOptions)
    }

    mutating func applyPermissionMode(
        _ mode: ComposerPermissionMode,
        sessionIsRunning: Bool = false
    ) {
        updatePermissionSelection(sessionIsRunning: sessionIsRunning) { options in
            mode.apply(to: &options)
        }
    }

    mutating func resetUnavailablePermissionProfile(sessionIsRunning: Bool = false) {
        guard turnOptions.permissionProfileID?
            .trimmingCharacters(in: .whitespacesAndNewlines).appServerNilIfEmpty != nil
        else { return }
        // 自定义档案消失时不能只清 ID；底层 sandbox 可能仍是完全访问默认值，
        // 下一次提交会因此升级为无审批。明确回退到受控工作区和用户审批。
        applyPermissionMode(.requestApproval, sessionIsRunning: sessionIsRunning)
    }

    mutating func applyAdvancedTurnOptions(_ draft: CodexAppServerTurnOptions) {
        // 只改非模型字段或清空高级选项时，继续显示面板打开后收到的会话投影。
        let currentModel = modelSelectionSnapshot()
        updateTurnOptions {
            $0 = draft
            if draft.harnessComposerModelSource == .session {
                currentModel.apply(to: &$0)
            }
        }
    }

    mutating func updateTurnOptions(_ update: (inout CodexAppServerTurnOptions) -> Void) {
        var updatedOptions = turnOptions
        update(&updatedOptions)
        guard updatedOptions != turnOptions else {
            return
        }
        // 每次用户操作只发布一个完整 options 快照，避免连续改多个字段导致工具栏多次刷新。
        turnOptions = updatedOptions
    }

    mutating func updatePermissionSelection(
        sessionIsRunning: Bool,
        _ update: (inout CodexAppServerTurnOptions) -> Void
    ) {
        let previousSelection = permissionSelectionSnapshot()
        updateTurnOptions(update)
        markPermissionSelectionRequiresNewTurnIfChanged(
            from: previousSelection,
            sessionIsRunning: sessionIsRunning
        )
    }

    mutating func setSendMode(_ mode: ComposerSendMode) {
        guard sendMode != mode else {
            return
        }
        sendMode = mode
    }

    var isGoalModeSelected: Bool {
        sendMode == .goal
    }

    var isPlanModeSelected: Bool {
        sendMode == .plan
    }

    mutating func toggleGoalMode() {
        // 目标是发送形态，不是立即动作；toggle 只改变下一次普通发送按钮的行为。
        sendMode = isGoalModeSelected ? .standard : .goal
    }

    mutating func togglePlanMode() {
        sendMode = isPlanModeSelected ? .standard : .plan
    }

    mutating func resetSendModeAfterSubmit() {
        resetTransientSendMode()
    }

    mutating func resetTransientSendMode() {
        // 目标/计划是下一次发送的临时模式，跟具体对话相关；切换 thread 时不能沿用到新对话。
        sendMode = .standard
    }

    func runningTurnDelivery(canUseGuidedFollowUp: Bool, guidedFollowUpEnabled: Bool) -> RunningTurnDelivery {
        // 目标、计划和待应用权限都必须启动新的 turn。turn/steer 只补充当前 turn 的输入，
        // 不接收 collaborationMode、sandbox 或 approval 等 turn/start 参数。
        guard sendMode == .standard, !permissionSelectionRequiresNewTurn else {
            return .queued
        }
        return canUseGuidedFollowUp && guidedFollowUpEnabled ? .guided : .queued
    }

    mutating func takeDraftForSubmit(
        isLoading: Bool,
        turnOptionsOverride: CodexAppServerTurnOptions? = nil
    ) -> SubmittedComposerDraft? {
        guard canSubmit(isLoading: isLoading) else {
            return nil
        }
        let text = draft
        let sentAttachments = attachments
        let input = CodexAppServerTurnPayload.defaultInput(for: text) + sentAttachments
        let payload = CodexAppServerTurnPayload(input: input, options: turnOptionsOverride ?? turnOptions)
        let submittedVoiceDraftNeedsReview = voiceDraftNeedsReview
        draft = ""
        attachments = []
        voiceDraftNeedsReview = false
        voiceDraftBase = nil
        voiceLastRenderedDraft = nil
        voiceRealtimeManualSuffix = ""
        return SubmittedComposerDraft(
            text: text,
            attachments: sentAttachments,
            payload: payload,
            permissionSelection: permissionSelectionSnapshot(),
            voiceDraftNeedsReview: submittedVoiceDraftNeedsReview,
            clearedContentRevision: contentRevision
        )
    }

    func canRestore(_ submitted: SubmittedComposerDraft) -> Bool {
        // 清空后只要正文或附件发生过变化，就说明用户已经开始下一次编辑。
        // 此时失败消息由时间线重试入口处理，不能把旧内容自动灌回输入框。
        isEmpty && contentRevision == submitted.clearedContentRevision
    }

    mutating func restore(_ text: String) {
        draft = text
        voiceDraftNeedsReview = false
        endVoiceInput()
    }

    mutating func restore(_ submitted: SubmittedComposerDraft) {
        draft = submitted.text
        attachments = submitted.attachments
        voiceDraftNeedsReview = submitted.voiceDraftNeedsReview
        voiceDraftBase = nil
        voiceLastRenderedDraft = nil
        voiceRealtimeManualSuffix = ""
    }

    func draftSnapshot() -> ComposerDraftSnapshot {
        ComposerDraftSnapshot(
            text: draft,
            attachments: attachments,
            voiceDraftNeedsReview: voiceDraftNeedsReview
        )
    }

    mutating func restoreDraftSnapshot(_ snapshot: ComposerDraftSnapshot) {
        draft = snapshot.text
        attachments = snapshot.attachments
        voiceDraftNeedsReview = snapshot.voiceDraftNeedsReview && hasNonWhitespaceDraft
        voiceDraftBase = nil
        voiceLastRenderedDraft = nil
        voiceRealtimeManualSuffix = ""
    }

    func modelSelectionSnapshot() -> ComposerModelSelectionSnapshot {
        ComposerModelSelectionSnapshot(options: turnOptions)
    }

    mutating func restoreModelSelectionSnapshot(_ snapshot: ComposerModelSelectionSnapshot) {
        snapshot.apply(to: &turnOptions)
    }

    func permissionSelectionSnapshot() -> ComposerPermissionSelectionSnapshot {
        ComposerPermissionSelectionSnapshot(
            options: turnOptions,
            requiresNewTurn: permissionSelectionRequiresNewTurn
        )
    }

    mutating func restorePermissionSelectionSnapshot(_ snapshot: ComposerPermissionSelectionSnapshot) {
        snapshot.apply(to: &turnOptions)
        permissionSelectionRequiresNewTurn = snapshot.requiresNewTurn
    }

    mutating func markPermissionSelectionRequiresNewTurn() {
        permissionSelectionRequiresNewTurn = true
    }

    mutating func markPermissionSelectionRequiresNewTurnIfChanged(
        from previousSelection: ComposerPermissionSelectionSnapshot,
        sessionIsRunning: Bool
    ) {
        guard sessionIsRunning, permissionSelectionSnapshot() != previousSelection else { return }
        permissionSelectionRequiresNewTurn = true
    }

    mutating func markPermissionSelectionApplied(
        _ startedSelection: ComposerPermissionSelectionSnapshot
    ) {
        // turn/started 到达前用户可能再次修改权限。只有当前选择仍与已启动快照一致时
        // 才清除标记，避免迟到事件把更新后的下一回合权限错误地当成已经生效。
        guard permissionSelectionSnapshot() == startedSelection else {
            return
        }
        permissionSelectionRequiresNewTurn = false
    }

    mutating func preserveThreadPermissionSettings() {
        updateTurnOptions { options in
            options.preservesThreadPermissionSettings = true
            options.permissionProfileID = nil
            options.networkAccess = false
        }
        permissionSelectionRequiresNewTurn = false
    }

    mutating func addAttachment(_ input: CodexAppServerUserInput) {
        attachments.append(input)
    }

    mutating func addManualSkill(_ input: CodexAppServerUserInput) {
        guard case .skill = input, !attachments.contains(input) else { return }
        addAttachment(input)
    }

    func skillAttachmentIndex(for skill: SkillCapability, requiresExactName: Bool) -> Int? {
        attachments.firstIndex { input in
            guard case .skill(let name, let path) = input else { return false }
            return skill.matchesAttachment(name: name, path: path, requiresExactName: requiresExactName)
        }
    }

    func selectedSkillPaths(in catalog: [SkillCapability], requiresExactName: Bool) -> Set<String> {
        // 选择面板按路径标记行。Claude 先核对名称，避免手填项勾选同路径的另一条命令。
        Set(catalog.compactMap { skill -> String? in
            guard skillAttachmentIndex(for: skill, requiresExactName: requiresExactName) != nil else { return nil }
            return skill.path
        })
    }

    func selectedSkillCount(requiresExactName: Bool) -> Int {
        if requiresExactName {
            let skills = attachments.filter { input in
                if case .skill = input { return true }
                return false
            }
            return Set(skills).count
        }
        return Set(attachments.compactMap { input -> String? in
            guard case .skill(_, let path) = input else { return nil }
            return path
        }).count
    }

    mutating func removeAttachment(id: CodexAppServerUserInput.ID) {
        attachments.removeAll { $0.id == id }
    }

    mutating func removeAttachment(at index: Int) {
        guard attachments.indices.contains(index) else {
            return
        }
        attachments.remove(at: index)
    }

    mutating func insertShortcut(_ text: String) {
        if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            draft = text
        } else {
            draft += "\n\(text)"
        }
    }

    mutating func insertPluginMention(_ name: String) {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            return
        }
        let mention = "@\(normalized)"
        // 插件引用属于正文 token，不伪装成文件 mention；前后留空格可避免和用户已有文字粘连。
        if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            draft = "\(mention) "
        } else if draft.last?.isWhitespace == true {
            draft += "\(mention) "
        } else {
            draft += " \(mention) "
        }
    }

    mutating func beginVoiceInput() {
        voiceDraftBase = draft
        voiceLastRenderedDraft = draft
        voiceRealtimeManualSuffix = ""
    }

    mutating func applyVoiceTranscript(_ transcript: String) {
        let normalized = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            return
        }
        // 录音时用户仍可能键入文字或插入快捷短语；一旦发现草稿不是上一次语音写入的内容，
        // 就把当前草稿作为新的基底，避免下一段 partial transcript 回滚用户手动编辑。
        if let voiceLastRenderedDraft, draft != voiceLastRenderedDraft {
            voiceDraftBase = draft
        }
        let base = voiceDraftBase ?? draft
        if !Self.containsNonWhitespace(base) {
            draft = normalized
        } else {
            draft = base + "\n" + normalized
        }
        // 语音输入只是降低录入成本；一旦产生语音草稿，发送前仍要让用户明确审核。
        voiceDraftNeedsReview = true
        voiceLastRenderedDraft = draft
    }

    mutating func applyRealtimeVoiceTranscript(_ transcript: String) {
        let normalized = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            return
        }

        if let lastRendered = voiceLastRenderedDraft, draft != lastRendered {
            if draft.hasPrefix(lastRendered) {
                // 实时听写时最常见的并行编辑是继续在尾部输入；把新增尾段单独保留，
                // 下一次 volatile 结果替换语音部分时不会重复已经显示过的文字。
                voiceRealtimeManualSuffix += String(draft.dropFirst(lastRendered.count))
            } else {
                // 用户修改了语音区域或前文时无法安全推断编辑意图；以当前草稿为新基底，
                // 保证不丢用户文字，代价是后续识别内容从新段落继续追加。
                voiceDraftBase = draft
                voiceRealtimeManualSuffix = ""
            }
        }

        let base = voiceDraftBase ?? draft
        draft = Self.renderVoiceTranscript(normalized, on: base) + voiceRealtimeManualSuffix
        voiceDraftNeedsReview = true
        voiceLastRenderedDraft = draft
    }

    mutating func endVoiceInput() {
        voiceDraftBase = nil
        voiceLastRenderedDraft = nil
        voiceRealtimeManualSuffix = ""
    }

    private static func renderVoiceTranscript(_ transcript: String, on base: String) -> String {
        containsNonWhitespace(base) ? base + "\n" + transcript : transcript
    }

    private static func containsNonWhitespace(_ text: String) -> Bool {
        // 输入热路径只需要知道“有没有有效字符”；逐字扫描可以在首个非空白处停止，
        // 避免每次按键都通过 trimmingCharacters 创建新字符串。
        text.unicodeScalars.contains { scalar in
            !CharacterSet.whitespacesAndNewlines.contains(scalar)
        }
    }
}
