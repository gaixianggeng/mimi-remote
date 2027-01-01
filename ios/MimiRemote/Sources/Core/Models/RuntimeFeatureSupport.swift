import Foundation

/// Harness 首版只接受文本，权限由 Harness 维护；不能沿用 Codex 的输入与沙盒承诺。
enum RuntimeFeatureSupport {
    /// 经 `/api/app-server/ws?runtime=<id>` 承载的 JSON-RPC 运行时列表（主通道 `codex` 在首位）。
    static let appServerRuntimeProviders = ["codex", "claude", "agy", "pi"]
    /// 经独立原生协议承载的运行时列表。
    static let nativeRuntimeProviders = ["deepseek"]
    static let runtimeProviders = appServerRuntimeProviders + nativeRuntimeProviders
    static let knownRuntimeProviderSet = Set(runtimeProviders)

    static func isKnownRuntimeProvider(_ provider: String?) -> Bool {
        guard let raw = provider?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return false
        }
        return knownRuntimeProviderSet.contains(
            CodexAppServerSessionRuntime.normalizedRuntimeProvider(raw)
        )
    }

    /// 非 Codex 的常驻适配器通道通过 `slashCommand/list` 动态声明斜杠命令与技能目录。
    static func supportsRuntimeSlashCommandCatalog(for provider: String?) -> Bool {
        let normalized = CodexAppServerSessionRuntime.normalizedRuntimeProvider(provider)
        return normalized == "claude" || normalized == "agy"
    }

    /// 常驻适配器通道不实现 `thread/search`，全局搜索走 `thread/list` + `searchTerm`。
    static func usesGlobalThreadListSearch(for provider: String?) -> Bool {
        let normalized = CodexAppServerSessionRuntime.normalizedRuntimeProvider(provider)
        return normalized != "codex" && appServerRuntimeProviders.contains(normalized)
    }

    /// Codex 与声明了 `preserve_thread_permissions` 的 Antigravity 网关允许携带
    /// `mimiPreserveThreadPermissions: true` 继承已有线程权限设置（#1177）。
    static func supportsPreserveThreadPermissions(
        for provider: String?,
        declaredBy providers: Set<String> = ["codex", "agy"]
    ) -> Bool {
        let normalized = CodexAppServerSessionRuntime.normalizedRuntimeProvider(provider)
        return !isDeepSeek(normalized) && providers.contains(normalized)
    }

    static func permissionModes(for provider: String) -> [ComposerPermissionMode] {
        switch CodexAppServerSessionRuntime.normalizedRuntimeProvider(provider) {
        case "deepseek", "pi":
            return [.fullAccess]
        case "agy":
            return [.requestApproval, .acceptEdits, .autoApprove, .readOnly, .fullAccess]
        default:
            return ComposerPermissionMode.standardModes
        }
    }

    static func supportsAttachments(for provider: String) -> Bool { !isDeepSeek(provider) && !isPi(provider) }
    static func supportsSkills(for provider: String) -> Bool { !isDeepSeek(provider) && !isPi(provider) }
    static func supportsArchive(for provider: String) -> Bool { !isDeepSeek(provider) && !isPi(provider) }
    static func supportsPlanning(for provider: String) -> Bool { !isDeepSeek(provider) && !isPi(provider) }

    /// 目标任务以通道声明为准（`declaredBy` 来自 thread/goal/* 能力探测，#791）；Harness 不消费 goal 参数。
    static func supportsGoals(for provider: String, declaredBy goalProviders: Set<String>) -> Bool {
        !isDeepSeek(provider)
            && goalProviders.contains(CodexAppServerSessionRuntime.normalizedRuntimeProvider(provider))
    }

    /// 当前回合引导（`turn/steer`）以通道声明为准（#1172）；未声明 `turn/steer` 的通道自动回落排队。
    static func supportsTurnSteer(for provider: String, declaredBy steerProviders: Set<String>) -> Bool {
        !isDeepSeek(provider)
            && steerProviders.contains(CodexAppServerSessionRuntime.normalizedRuntimeProvider(provider))
    }

    static func agyDuplicateAvailable(in config: CodexAppServerConfigResponse) -> Bool {
        config.channels.contains { channel in
            let provider = CodexAppServerSessionRuntime.normalizedRuntimeProvider(channel.runtimeID ?? channel.id)
            return provider == "agy" && channel.enabled != false && channel.gatewayAvailable
                && channel.methods?.contains("thread/fork") == true
        }
    }

    static func requiresDeepSeekFullAccess(_ options: CodexAppServerTurnOptions) -> Bool {
        // 继承既有线程设置不改变权限；显式只读/工作区档位必须拒绝，不能自动提升。
        isDeepSeek(options.runtimeProvider)
            && !options.preservesThreadPermissionSettings
            && (options.sandboxMode != .dangerFullAccess || options.permissionProfileID?.isEmpty == false)
    }

    static func isDeepSeek(_ provider: String?) -> Bool {
        CodexAppServerSessionRuntime.normalizedRuntimeProvider(provider) == "deepseek"
    }

    static func isPi(_ provider: String?) -> Bool {
        CodexAppServerSessionRuntime.normalizedRuntimeProvider(provider) == "pi"
    }

    static func fullAccessError(_ options: CodexAppServerTurnOptions) -> String? {
        if isPi(options.runtimeProvider), options.preservesThreadPermissionSettings
            || options.sandboxMode != .dangerFullAccess || options.permissionProfileID?.isEmpty == false {
            return L10n.text("ui.pi_requires_full_access")
        }
        return requiresDeepSeekFullAccess(options) ? L10n.text("ui.deepseek_requires_full_access") : nil
    }

    static func inheritsHarnessModel(_ options: CodexAppServerTurnOptions, for session: AgentSession?) -> Bool {
        guard let session, !session.isLocalDraft, isDeepSeek(session.runtimeProvider ?? session.source) else { return false }
        return options.model?.trimmedNonEmpty == nil && options.modelProvider?.trimmedNonEmpty == nil
    }

    static func submissionError(for payload: CodexAppServerTurnPayload, session: AgentSession? = nil) -> String? {
        let options = payload.options
        guard isDeepSeek(options.runtimeProvider) || isPi(options.runtimeProvider) else { return nil }
        if let error = fullAccessError(options) { return error }
        if payload.input.contains(where: { if case .text = $0 { return false }; return true }) {
            return isPi(options.runtimeProvider) ? L10n.text("ui.pi_text_only") : L10n.text("ui.deepseek_text_only")
        }
        if isPi(options.runtimeProvider) { return nil }
        if !payload.isEmpty, options.model?.trimmedNonEmpty == nil, !inheritsHarnessModel(options, for: session) {
            return L10n.text("ui.deepseek_models_unavailable")
        }
        return nil
    }
}
