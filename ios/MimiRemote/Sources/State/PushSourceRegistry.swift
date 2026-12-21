import Foundation

/// 只在读写这台电脑时访问对应的 Keychain 槽。索引可用于启动时排程，不能代替票据授权。
@MainActor
final class PushSourceRegistry {
    enum RegistrationError: Error { case missingProof }

    struct Index: Codable {
        let tag: String
        let expires: Date?
        let fingerprint: String?
        let lastCheck: Date?
        let unsettled: Bool
        var removing: Bool
    }

    struct Grant: Codable {
        let ticket: String
        let expiry: Date
        let provider: String
        let fingerprint: String?
        let operation: String
    }

    struct Registration: Codable {
        let tag: String
        let deviceID: String
        var version: Int64 = 0
        var current: Grant?
        var candidate: Grant?
        var retiring: [Grant] = []
        var checked: Date?

        mutating func confirm(_ remote: PushDeviceSummary) throws {
            guard let candidate, remote.operationID == candidate.operation,
                  let next = remote.registrationVersion, next > 0,
                  remote.deviceID == deviceID else { throw AgentAPIError.invalidResponse }
            if let current, current.ticket != candidate.ticket { retiring.append(current) }
            current = candidate
            self.candidate = nil
            version = next
            checked = Date()
        }
    }

    struct Binding: Equatable {
        let profileID: String
        let providerURL: String
        let deviceID: String
    }

    private let defaults: UserDefaults
    private let tickets: PushTicketStore
    private let identity: PushInstallationIdentity
    private let provider: LockScreenApprovalStore.ProviderClientFactory
    private let key: String
    private(set) var index: [String: Index]
    private(set) var summaries: [String: PushDeviceSummary] = [:]
    private var bindings: [String: Binding] = [:]

    init(defaults: UserDefaults, tickets: PushTicketStore, identity: PushInstallationIdentity,
         provider: @escaping LockScreenApprovalStore.ProviderClientFactory) {
        self.defaults = defaults
        self.tickets = tickets
        self.identity = identity
        self.provider = provider
        key = "messageNotifications.sources.v2." + connectionCredentialFingerprint(identity.installationID)
        index = defaults.data(forKey: key).flatMap {
            try? JSONDecoder().decode([String: Index].self, from: $0)
        } ?? [:]
    }

    var enabled: Set<String> {
        Set(index.compactMap { id, record in
            guard !record.removing, let expiry = record.expires, expiry > Date() else { return nil }
            return id
        })
    }

    func due(_ id: String, tokenFingerprint: String?, now: Date = Date()) -> Bool {
        guard let item = index[id], !item.removing, !item.unsettled,
              let expiry = item.expires, expiry.timeIntervalSince(now) >= 7 * 86400,
              let last = item.lastCheck, now.timeIntervalSince(last) < 3600 else { return true }
        return tokenFingerprint.map { $0 != item.fingerprint } ?? false
    }

    private func slot(_ id: String) -> PushTicketStore {
        tickets.source(id, installation: identity.installationID)
    }

    func read(_ id: String) throws -> Registration? {
        guard let json = try slot(id).loadRequired() else { return nil }
        return try JSONDecoder().decode(Registration.self, from: Data(json.utf8))
    }

    private func persist(_ item: Registration, id: String) throws {
        let json = String(decoding: try JSONEncoder().encode(item), as: UTF8.self)
        let storage = slot(id)
        try storage.save(json)
        guard try storage.loadRequired() == json else { throw AgentAPIError.invalidResponse }
        index[id] = Index(tag: item.tag, expires: item.current?.expiry, fingerprint: item.current?.fingerprint,
                          lastCheck: item.checked, unsettled: item.candidate != nil || !item.retiring.isEmpty,
                          removing: index[id]?.removing == true)
        cacheBinding(for: item, id: id)
        try saveIndex()
    }

    private func cacheBinding(for item: Registration, id: String) {
        guard index[id]?.removing != true,
              let current = item.current,
              !item.deviceID.isEmpty,
              let providerURL = LockScreenApprovalStore.normalizedProviderURL(current.provider) else {
            bindings.removeValue(forKey: id)
            return
        }
        bindings[id] = Binding(profileID: id, providerURL: providerURL, deviceID: item.deviceID)
    }

    /// 返回指定来源当前有效的推送绑定；仅在内存未缓存时读取该来源的 Keychain 槽。
    func binding(for id: String, now: Date = Date()) -> Binding? {
        guard let item = index[id], !item.removing,
              let expiry = item.expires, expiry > now else {
            bindings.removeValue(forKey: id)
            return nil
        }
        if let cached = bindings[id] {
            return cached
        }
        guard let registration = try? read(id),
              let current = registration.current,
              current.expiry > now,
              !registration.deviceID.isEmpty,
              let providerURL = LockScreenApprovalStore.normalizedProviderURL(current.provider) else {
            return nil
        }
        let resolved = Binding(profileID: id, providerURL: providerURL, deviceID: registration.deviceID)
        bindings[id] = resolved
        return resolved
    }

    /// 清理或关闭期间来源可能已标为移除，仍按需回读该来源的 deviceID 以注销远端活动票据。
    func deviceID(for id: String) -> String? {
        if let cached = bindings[id]?.deviceID, !cached.isEmpty {
            return cached
        }
        guard index[id] != nil,
              let registration = try? read(id),
              !registration.deviceID.isEmpty else {
            return nil
        }
        return registration.deviceID
    }

    /// 核对主机来源标签后再查询该来源的最新 v2 登记状态，供实时活动判断是否需要补登记。
    func fetchSummary(_ id: String, expectedTag: String?, client: AgentAPIClient) async -> PushDeviceSummary? {
        guard let expectedTag, !expectedTag.isEmpty,
              index[id]?.removing == false,
              let item = try? read(id),
              item.tag == expectedTag,
              let remote = try? await lookup(item, client: client) else {
            return nil
        }
        summaries[id] = remote
        return remote
    }

    private func saveIndex() throws {
        defaults.set(try JSONEncoder().encode(index), forKey: key)
    }

    func markRemoving(_ id: String) {
        guard index[id] != nil else { return }
        index[id]?.removing = true
        bindings.removeValue(forKey: id)
        try? saveIndex()
    }

    func routeTicket(_ id: String, tag: String, deviceID: String) throws -> String {
        guard index[id]?.removing == false, let item = try read(id), item.tag == tag,
              item.deviceID == deviceID, let current = item.candidate ?? item.current, current.expiry > Date()
        else { throw LockScreenApprovalRoutingError.sourceCredentialUnavailable }
        return current.ticket
    }

    /// 先查候选。换票回包丢失后原票可能已经不再匹配，不能提前撤销候选。
    private func lookup(_ item: Registration, client: AgentAPIClient) async throws -> PushDeviceSummary {
        if let candidate = item.candidate {
            do {
                return try await client.pushRegistration(deviceID: item.deviceID, ticket: candidate.ticket)
            } catch {
                // 主机只认旧票时，必须再凭原票读到明确的登记版本，才能重试。
                guard item.current != nil else { throw error }
            }
        }
        return try await client.pushRegistration(deviceID: item.deviceID, ticket: item.current?.ticket)
    }

    func resolvedProof(_ id: String, client: AgentAPIClient) async throws -> String {
        guard let item = try read(id), index[id]?.removing == false else {
            throw LockScreenApprovalRoutingError.sourceCredentialUnavailable
        }
        if let candidate = item.candidate {
            let remote = try await lookup(item, client: client)
            guard remote.status == "active", index[id]?.removing == false else {
                throw LockScreenApprovalRoutingError.sourceCredentialUnavailable
            }
            if remote.operationID == candidate.operation { return candidate.ticket }
        }
        guard let current = item.current else { throw LockScreenApprovalRoutingError.sourceCredentialUnavailable }
        return current.ticket
    }

    func sync(
        id: String, tag: String, url: String, client: AgentAPIClient, environment: PushEnvironment,
        legacy: Grant?, fingerprint: String?, token: () async throws -> String,
        authorized: () -> Bool
    ) async throws -> (expiry: Date, wrote: Bool) {
        var item: Registration
        if let saved = try read(id) {
            guard saved.tag == tag, index[id]?.removing != true else {
                throw LockScreenApprovalRoutingError.sourceProfileUnavailable
            }
            item = saved
        } else {
            if let expiry = index[id]?.expires, expiry > Date() {
                // 未确认原槽退役前再开一槽可能导致重复通知。
                throw RegistrationError.missingProof
            }
            // 仅升级原登记时沿用原 ID。新订阅不能继承已丢失票据的旧通知。
            item = Registration(tag: tag, deviceID: legacy == nil
                ? PushInstallationIdentity.make().deviceID : identity.deviceID, current: legacy)
            try persist(item, id: id)
        }
        let remote = try await lookup(item, client: client)
        guard authorized(), !Task.isCancelled, let version = remote.registrationVersion else {
            throw CancellationError()
        }
        if let pending = item.candidate, remote.operationID == pending.operation {
            try item.confirm(remote)
            try persist(item, id: id)
        }
        let missing = remote.status == "missing" || remote.status == "retired"
        let invalid = remote.status == "paused" && remote.reason == "invalid_ticket"
        guard missing || invalid || remote.status == "active" else { throw AgentAPIError.invalidResponse }
        let mustRenew = missing || invalid || remote.needsRefresh == true
            || item.current?.provider != url || (item.current?.expiry.timeIntervalSinceNow ?? 0) < 7 * 86400
            || (fingerprint != nil && item.current?.fingerprint != fingerprint)
        let needsWrite = mustRenew || version == 0 || remote.terminalOnly != true
            || remote.supportsDeepSeekMessages == false || item.candidate != nil
        if needsWrite {
            let reusable = !missing && (item.candidate.map {
                $0.provider == url && $0.expiry > Date() && (fingerprint == nil || $0.fingerprint == fingerprint)
                    && (!mustRenew || $0.ticket != item.current?.ticket)
            } ?? false)
            if !reusable {
                let operation = UUID().uuidString
                if let old = item.candidate, old.ticket != item.current?.ticket { item.retiring.append(old) }
                if let current = item.current, !mustRenew {
                    item.candidate = Grant(ticket: current.ticket, expiry: current.expiry, provider: url,
                                           fingerprint: current.fingerprint, operation: operation)
                } else {
                    let value = try await token()
                    guard authorized(), !Task.isCancelled else { throw CancellationError() }
                    let fresh = try await provider(url).issueTicket(
                        deviceToken: value, installation: identity.installationID, environment: environment
                    )
                    item.candidate = Grant(ticket: fresh.value, expiry: fresh.expiresAt, provider: url,
                                           fingerprint: connectionCredentialFingerprint(value), operation: operation)
                }
                do {
                    try persist(item, id: id)
                } catch {
                    if let grant = item.candidate, grant.ticket != item.current?.ticket {
                        try? await provider(url).revokeTicket(grant.ticket)
                    }
                    throw error
                }
            }
            guard authorized(), !Task.isCancelled, let pending = item.candidate else { throw CancellationError() }
            let confirmed = try await client.updatePushRegistration(
                deviceID: item.deviceID, previous: missing ? nil : item.current?.ticket,
                ticket: pending.ticket, expiresAt: pending.expiry, platform: LockScreenApprovalStore.currentPlatform,
                version: version, operation: pending.operation
            )
            try item.confirm(confirmed)
            try persist(item, id: id)
            summaries[id] = confirmed
            NotificationRouteDiagnostics.record(stage: "registration", outcome: "confirmed",
                reason: missing ? "missing" : invalid ? "invalid_ticket" : "refresh")
        } else {
            guard item.current != nil, version == item.version else { throw AgentAPIError.invalidResponse }
            item.checked = Date()
            summaries[id] = remote
            try persist(item, id: id)
        }
        if !item.retiring.isEmpty {
            item.retiring = await revoke(item.retiring)
            try persist(item, id: id)
        }
        guard authorized(), let expiry = item.current?.expiry else { throw CancellationError() }
        return (expiry, needsWrite)
    }

    private func revoke(_ grants: [Grant]) async -> [Grant] {
        var remaining: [Grant] = []
        var seen = Set<String>()
        for grant in grants where grant.expiry > Date() && seen.insert(grant.ticket).inserted {
            do { try await provider(grant.provider).revokeTicket(grant.ticket) }
            catch { remaining.append(grant) }
        }
        return remaining
    }

    func remove(_ id: String, client: AgentAPIClient?) async throws {
        markRemoving(id)
        if var item = try read(id) {
            if let client, (try? await client.pushStatus(timeout: 5))?.profileID == item.tag,
               let remote = try? await lookup(item, client: client),
               let version = remote.registrationVersion, version > 0 {
                if item.candidate != nil && remote.operationID == item.candidate?.operation {
                    try item.confirm(remote)
                }
                if let grant = item.current {
                    try? await client.removePushRegistration(deviceID: item.deviceID, ticket: grant.ticket,
                        version: version, operation: UUID().uuidString)
                }
            }
            let grants = item.retiring + [item.current, item.candidate].compactMap { $0 }
            item.retiring = await revoke(grants)
            item.current = nil
            item.candidate = nil
            if !item.retiring.isEmpty {
                try persist(item, id: id)
                throw AgentAPIError.invalidResponse
            }
        }
        try slot(id).delete()
        index.removeValue(forKey: id)
        summaries.removeValue(forKey: id)
        bindings.removeValue(forKey: id)
        try saveIndex()
    }
}
