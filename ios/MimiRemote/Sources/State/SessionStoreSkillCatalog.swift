import Foundation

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
}

struct ConversationSkillCatalog {
    var skills: [SkillCapability] = []
    var errorMessage: String?
    var requestID: UUID?
    var request: ConversationSkillRequest?
    var statusSelection: SessionSelectionLease?
    var loadedAt: Date?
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

    func conversationSkills(for scope: ConversationSkillScope?) -> [SkillCapability] {
        guard let scope, scope.hostScope == appStore.activeHostScope else { return [] }
        if scope.runtimeProvider == "claude" {
            return claudeSkillCatalogs[scope]?.skills ?? []
        }
        guard capabilityListOrigin == CapabilityListOrigin(hostScope: scope.hostScope, cwd: scope.cwd) else { return [] }
        return capabilityList?.skills ?? []
    }

    func refreshClaudeSkills(_ request: ConversationSkillRequest, forceReload: Bool = false) async {
        let scope = request.scope
        guard scope.runtimeProvider == "claude", let cwd = scope.cwd, isCurrentConversationSkillRequest(request) else { return }
        var catalog = claudeSkillCatalogs[scope] ?? ConversationSkillCatalog()
        if catalog.request == request, catalog.requestID != nil { return }
        if !forceReload, let loadedAt = catalog.loadedAt, Date().timeIntervalSince(loadedAt) < 5 * 60 { return }

        let id = UUID()
        catalog.requestID = id
        catalog.request = request
        catalog.statusSelection = request.selection
        catalog.errorMessage = nil
        catalog.lastRequestedAt = Date()
        claudeSkillCatalogs[scope] = catalog
        if claudeSkillCatalogs.count > Self.claudeSkillCatalogLimit,
           let oldest = claudeSkillCatalogs.filter({ $0.key != scope }).min(
               by: { $0.value.lastRequestedAt < $1.value.lastRequestedAt }
           )?.key {
            claudeSkillCatalogs.removeValue(forKey: oldest)
        }
        defer {
            if var finished = claudeSkillCatalogs[scope], finished.requestID == id {
                finished.requestID = nil
                finished.request = nil
                claudeSkillCatalogs[scope] = finished
            }
        }
        do {
            let client = try clientFactory()
            let workspace = try await client.resolveWorkspace(path: cwd)
            guard isCurrentConversationSkillRequest(request), claudeSkillCatalogs[scope]?.requestID == id else { return }
            let skills = try await client.claudeSkills(workspace: workspace, forceReload: forceReload)
            guard isCurrentConversationSkillRequest(request), claudeSkillCatalogs[scope]?.requestID == id else { return }
            claudeSkillCatalogs[scope]?.skills = skills
            claudeSkillCatalogs[scope]?.loadedAt = Date()
        } catch {
            guard isCurrentConversationSkillRequest(request), !isCancellationError(error),
                  claudeSkillCatalogs[scope]?.requestID == id else { return }
            if error is ClaudeSkillCatalogError {
                claudeSkillCatalogs[scope]?.skills = []
                claudeSkillCatalogs[scope]?.loadedAt = Date()
            } else {
                claudeSkillCatalogs[scope]?.errorMessage = error.localizedDescription
            }
        }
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
