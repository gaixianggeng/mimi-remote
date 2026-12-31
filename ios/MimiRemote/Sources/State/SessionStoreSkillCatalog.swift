import Foundation

extension SkillCapability {
    // Claude 按附件里的名称执行命令，大小写也要与目录一致。Codex 保留按路径选择的行为。
    func matchesAttachment(name: String, path: String, requiresExactName: Bool) -> Bool {
        self.path == path && (!requiresExactName || self.name == name)
    }
}

struct CapabilityListOrigin: Hashable {
    let hostScope: HostScope
    let cwd: String?
}

struct CapabilityRefreshRequest: Equatable {
    let origin: CapabilityListOrigin
    let id = UUID()
}

struct ConversationSkillScope: Hashable {
    let hostScope: HostScope
    let runtimeProvider: String
    let cwd: String?
}

struct ConversationSkillRequest: Equatable {
    let scope: ConversationSkillScope
    let selection: SessionSelectionLease
    let displayedSessionID: SessionID?

    var catalogKey: ConversationSkillCatalogKey {
        ConversationSkillCatalogKey(scope: scope, displayedSessionID: displayedSessionID)
    }
}

struct ConversationSkillCatalogKey: Hashable {
    let scope: ConversationSkillScope
    let displayedSessionID: SessionID?
}

struct ClaudeSkillSnapshot {
    let canonicalCWD: String
    let skills: [SkillCapability]
    let loadedAt: Date

    var isFresh: Bool { Date().timeIntervalSince(loadedAt) < 5 * 60 }
}

struct ConversationSkillCatalog {
    var snapshot: ClaudeSkillSnapshot?
    var acceptedRequest: ConversationSkillRequest?
    var errorMessage: String?
    var requestID: UUID?
    var request: ConversationSkillRequest?
    var lastRequestedAt = Date.distantPast
}

extension SessionStore {
    private static let claudeSkillCatalogLimit = 16

    func refreshCapabilities(forceReload: Bool = false) async {
        let origin = CapabilityListOrigin(
            hostScope: appStore.activeHostScope, cwd: skillCatalogCWD(selectedCommandActionPath)
        )
        guard capabilityRefreshRequest?.origin != origin else { return }

        let request = CapabilityRefreshRequest(origin: origin)
        capabilityRefreshRequest = request
        isRefreshingCapabilities = true
        defer {
            if capabilityRefreshRequest == request {
                capabilityRefreshRequest = nil
                isRefreshingCapabilities = false
            }
        }
        do {
            let response = try await clientFactory().capabilities(path: origin.cwd, forceReload: forceReload)
            guard !Task.isCancelled, capabilityRefreshRequest == request,
                  appStore.activeHostScope == origin.hostScope else { return }
            capabilityListOrigin = origin
            capabilityList = response
            capabilityErrorMessage = nil
        } catch {
            guard !Task.isCancelled, !isCancellationError(error), capabilityRefreshRequest == request,
                  appStore.activeHostScope == origin.hostScope else { return }
            capabilityErrorMessage = error.localizedDescription
        }
    }

    func conversationSkillScope(
        for session: AgentSession?,
        runtimeProvider: String,
        fallbackCWD: String?
    ) -> ConversationSkillScope? {
        let provider = Self.normalizedRuntimeProvider(runtimeProvider)
        guard RuntimeFeatureSupport.supportsSkills(for: provider) else { return nil }
        let sessionCWD = skillCatalogCWD(session?.dir)
        if provider == "claude", let session, session.cwdMissing == true || sessionCWD == nil { return nil }
        let cwd = sessionCWD ?? skillCatalogCWD(fallbackCWD)
        guard provider != "claude" || cwd != nil else { return nil }
        return ConversationSkillScope(hostScope: appStore.activeHostScope, runtimeProvider: provider, cwd: cwd)
    }

    func conversationSkillRequest(for scope: ConversationSkillScope?, displayedSessionID: SessionID?) -> ConversationSkillRequest? {
        guard let scope else { return nil }
        return ConversationSkillRequest(scope: scope, selection: currentSelectionLease(), displayedSessionID: displayedSessionID)
    }

    func conversationSkills(for request: ConversationSkillRequest?) -> [SkillCapability] {
        guard let request, request.scope.hostScope == appStore.activeHostScope else { return [] }
        let scope = request.scope
        if scope.runtimeProvider == "claude" {
            guard isCurrentConversationSkillRequest(request),
                  let catalog = claudeSkillCatalogs[request.catalogKey],
                  catalog.acceptedRequest == request else { return [] }
            return catalog.snapshot?.skills ?? []
        }
        guard capabilityListOrigin == CapabilityListOrigin(hostScope: scope.hostScope, cwd: scope.cwd) else { return [] }
        return capabilityList?.skills ?? []
    }

    func isUnlistedClaudeSkill(name: String, path: String, for request: ConversationSkillRequest?) -> Bool {
        // 旧通道可能返回空目录。仅提示当前可选列表的差异，不判断手动添加的技能能否执行。
        guard let request, request.scope.runtimeProvider == "claude",
              isCurrentConversationSkillRequest(request),
              let catalog = claudeSkillCatalogs[request.catalogKey],
              catalog.acceptedRequest == request, catalog.requestID == nil, catalog.errorMessage == nil,
              let snapshot = catalog.snapshot, snapshot.isFresh,
              snapshot.skills.contains(where: \.enabled) else { return false }
        return !snapshot.skills.contains {
            $0.enabled && $0.matchesAttachment(name: name, path: path, requiresExactName: true)
        }
    }

    func refreshClaudeSkills(_ request: ConversationSkillRequest, forceReload: Bool = false) async {
        let scope = request.scope
        let key = request.catalogKey
        guard scope.runtimeProvider == "claude", let cwd = scope.cwd, isCurrentConversationSkillRequest(request) else { return }
        var catalog = claudeSkillCatalogs[key] ?? ConversationSkillCatalog()
        if catalog.request == request, catalog.requestID != nil { return }
        if !forceReload, catalog.acceptedRequest == request, catalog.snapshot?.isFresh == true { return }

        let id = UUID()
        catalog.requestID = id
        catalog.request = request
        catalog.errorMessage = nil
        catalog.lastRequestedAt = Date()
        claudeSkillCatalogs[key] = catalog
        if claudeSkillCatalogs.count > Self.claudeSkillCatalogLimit,
           let oldest = claudeSkillCatalogs.filter({ $0.key != key }).min(
               by: { $0.value.lastRequestedAt < $1.value.lastRequestedAt }
           )?.key {
            claudeSkillCatalogs.removeValue(forKey: oldest)
        }
        defer {
            if claudeSkillCatalogs[key]?.requestID == id {
                claudeSkillCatalogs[key]?.requestID = nil
            }
        }
        var canonicalCWD: String?
        do {
            let client = try clientFactory()
            let workspace = try await client.resolveWorkspace(path: cwd)
            guard isCurrentConversationSkillRequest(request),
                  var current = claudeSkillCatalogs[key], current.requestID == id else { return }
            guard let resolved = skillCatalogCWD(workspace.path) else { throw AgentAPIError.invalidResponse }
            canonicalCWD = resolved

            // 别名只有在宿主解析到同一实际目录后才能复用快照，新的会话不会借用上一选择的结果。
            current.snapshot = latestClaudeSkillSnapshot(hostScope: scope.hostScope, canonicalCWD: resolved)
            current.acceptedRequest = request
            claudeSkillCatalogs[key] = current
            if !forceReload, current.snapshot?.isFresh == true { return }

            let skills = try await client.claudeSkills(workspace: workspace, forceReload: forceReload)
            guard isCurrentConversationSkillRequest(request), claudeSkillCatalogs[key]?.requestID == id else { return }
            claudeSkillCatalogs[key]?.snapshot = ClaudeSkillSnapshot(canonicalCWD: resolved, skills: skills, loadedAt: Date())
        } catch {
            guard isCurrentConversationSkillRequest(request), !isCancellationError(error),
                  claudeSkillCatalogs[key]?.requestID == id else { return }
            if let canonicalCWD, error is ClaudeSkillCatalogError {
                claudeSkillCatalogs[key]?.snapshot = ClaudeSkillSnapshot(canonicalCWD: canonicalCWD, skills: [], loadedAt: Date())
            } else {
                if canonicalCWD == nil {
                    claudeSkillCatalogs[key]?.acceptedRequest = nil
                }
                claudeSkillCatalogs[key]?.errorMessage = error.localizedDescription
            }
        }
    }

    private func latestClaudeSkillSnapshot(hostScope: HostScope, canonicalCWD: String) -> ClaudeSkillSnapshot? {
        claudeSkillCatalogs.lazy
            .filter { $0.key.scope.hostScope == hostScope }
            .compactMap { $0.value.snapshot }
            .filter { $0.canonicalCWD == canonicalCWD }
            .max { $0.loadedAt < $1.loadedAt }
    }

    private func isCurrentConversationSkillRequest(_ request: ConversationSkillRequest) -> Bool {
        guard !Task.isCancelled, isSelectionLeaseCurrent(request.selection),
              appStore.activeHostScope == request.scope.hostScope else { return false }
        guard let sessionID = request.displayedSessionID else { return true }
        guard let session = sessionsByID[sessionID],
              runtimeProviderForTurn(session: session).map({ $0 == "claude" }) != false else { return false }
        return conversationSkillScope(for: session, runtimeProvider: "claude", fallbackCWD: nil) == request.scope
    }

    private func skillCatalogCWD(_ path: String?) -> String? {
        path?.trimmingCharacters(in: .whitespacesAndNewlines).appServerNilIfEmpty
    }
}
