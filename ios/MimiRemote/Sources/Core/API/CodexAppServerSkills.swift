import Foundation

enum ClaudeSkillCatalogError: Error {
    case unsupported
}

extension CodexAppServerSessionRuntime {
    func claudeSkills(workspace: AgentWorkspace, forceReload: Bool) async throws -> [SkillCapability] {
        let config = try await ensureConfig(forceRefresh: forceReload)
        // 顶层 policy.allowed_methods 属于 Codex，旧主机不能据此获得 Claude 能力。
        guard runtimeProvider == "claude",
              let channel = runtimeGatewayChannel(in: config),
              channel.gatewayAvailable else {
            throw CodexAppServerSessionRuntimeError.gatewayUnavailable
        }
        guard channel.methods?.contains("skills/list") == true else {
            throw ClaudeSkillCatalogError.unsupported
        }
        let projects = projectsIncludingWorkspace(config.projects, workspace: workspace)
        let result = try await sendRecoveringFromStaleInitialization(
            CodexAppServerRequestBuilder(allowlistedProjects: projects)
                .skillsList(cwd: workspace.path, forceReload: forceReload),
            timeout: forceReload ? longRunningRequestTimeout : requestTimeout
        )
        return SkillCapability.parseAppServerListResult(result, cwd: workspace.path, requiresExactCWD: true)
    }
}
