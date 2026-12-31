import CryptoKit
import Foundation
import Security

extension AppStore {
    var isConfigured: Bool {
        let hasCredentials = !endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard hasCredentials else { return false }
#if DEBUG
        if debugLaunchConfiguration.endpoint != nil || debugLaunchConfiguration.token != nil {
            return true
        }
#endif
        // 迁移失败且尚无档案时继续允许旧单连接工作；一旦已经有档案，只有成功读取
        // 当前档案专属 Token 才能进入工作台，不能把残留 legacy Token 当成 active 凭据。
        return connectionProfiles.isEmpty || activeConnectionProfile != nil
    }

    func runtimeIdentity(endpoint: String, token: String) -> String {
        "\(endpoint)\n\(token)"
    }

    /// 当前宿主使用的原生 Harness 客户端；未注入原生通道时为 `nil`。
    ///
    /// 供 Store 接上宿主级 `$events` 的出口——那条通道不属于任何会话页面
    /// （契约 D5：别的会话的审批可能在用户从未打开它时到达）。
    ///
    /// 必须走 `runtimeBundle` 取**同一个** bundle：另建一个会得到第二条 runtime
    /// （连接、代次、pending 表都各一份），于是"宿主级订阅"其实订在另一条连接上。
    func nativeHarnessClientForActiveHost() -> HarnessSessionClient? {
        guard isConfigured, !isCredentialMemorySuspended,
              let endpoint = try? Self.validatedEndpoint(connectionEndpoint) else { return nil }
        return runtimeBundle(endpoint: endpoint, token: token).harness
    }

    func setActiveConnectionProfileRoute(_ route: ConnectionProfileRoute) throws {
        guard let profileID = activeConnectionProfileID,
              let index = connectionProfiles.firstIndex(where: { $0.id == profileID }),
              connectionProfiles[index].connectionRoute != route else {
            return
        }
        var nextProfiles = connectionProfiles
        nextProfiles[index].connectionRoute = route
        if !ConnectionProfile.acceptsHostDeviceName(endpoint: nextProfiles[index].endpoint, route: route) {
            nextProfiles[index].hostDeviceName = nil
            if !nextProfiles[index].isDisplayNameCustomized {
                nextProfiles[index].displayName = nextProfiles[index].tailscaleDeviceName
                    ?? ConnectionProfile.fallbackDisplayName(endpoint: nextProfiles[index].endpoint)
            }
        }
        nextProfiles[index].revision &+= 1
        if profileID != ephemeralLocalProfileID {
            persistProfiles(try JSONEncoder().encode(nextProfiles))
        }
        replaceConnectionProfiles(nextProfiles)
    }

    func prepareConnectionProfileSwitch(id: String) async throws -> PreparedConnectionSettings {
        guard let profile = connectionProfiles.first(where: { $0.id == id }) else {
            throw ConnectionProfileError.notFound
        }
        let profileToken = try await credentialVault.token(for: id)
        guard !profileToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ConnectionProfileError.missingToken
        }
        return try await prepareConnectionSettings(
            endpoint: profile.endpoint,
            token: profileToken,
            selection: .specified(.existingProfile(id: id)),
            tailscaleDNSName: profile.tailscaleDNSName,
            tailscaleDeviceName: profile.tailscaleDeviceName
        )
    }

    /// 先通过 Tailcat 的本机代理完成完整连接验证，同时继续把 Mac 的规范地址写入档案。
    /// 这样关闭实验开关后，现有 Tailscale 地址可以直接恢复，不会被 loopback 地址覆盖。
    func prepareRoutedConnectionSettings(
        endpoint: String,
        activeEndpoint: String,
        tailcatAddress: String,
        managed: Bool = false,
        token: String,
        selection: ConnectionProfileSelection,
        preparationTimeout: TimeInterval? = nil
    ) async throws -> PreparedConnectionSettings {
        let canonicalEndpoint = try Self.validatedEndpoint(endpoint)
        let routed = try await prepareConnectionSettings(
            endpoint: activeEndpoint,
            token: token,
            selection: selection,
            preparationTimeout: preparationTimeout
        )
        return PreparedConnectionSettings(
            endpoint: canonicalEndpoint,
            activeEndpoint: routed.activeEndpoint,
            route: managed
                ? .managedTailcat(address: tailcatAddress)
                : .customTailcat(address: tailcatAddress),
            token: routed.token,
            profileTarget: routed.profileTarget,
            validatedAt: routed.validatedAt,
            installationID: routed.installationID,
            tailscaleDNSName: routed.tailscaleDNSName,
            tailscaleDeviceName: routed.tailscaleDeviceName,
            hostDeviceName: routed.hostDeviceName,
            hostPlatform: routed.hostPlatform,
            hostContext: routed.hostContext,
            capabilityNegotiation: routed.capabilityNegotiation
        )
    }

    func prepareConnectionProfileSwitch(
        id: String,
        activeEndpoint: String,
        tailcatAddress: String,
        managed: Bool
    ) async throws -> PreparedConnectionSettings {
        guard let profile = connectionProfiles.first(where: { $0.id == id }) else {
            throw ConnectionProfileError.notFound
        }
        let profileToken = try await credentialVault.token(for: id)
        guard !profileToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ConnectionProfileError.missingToken
        }
        return try await prepareRoutedConnectionSettings(
            endpoint: profile.endpoint,
            activeEndpoint: activeEndpoint,
            tailcatAddress: tailcatAddress,
            managed: managed,
            token: profileToken,
            selection: .specified(.existingProfile(id: id))
        )
    }

    var activeConnectionProfile: ConnectionProfile? {
        guard let activeConnectionProfileID else { return nil }
        return connectionProfiles.first { $0.id == activeConnectionProfileID }
    }

    /// 菜单探活和后台维护使用已存凭据。不能先把旧凭据发到另一安装，再用响应核对身份。
    /// 用户主动切换或重新配对仍走带身份验证的独立流程。
    func automaticProbeEndpoints(for profile: ConnectionProfile) -> [String] {
        if profile.id == activeConnectionProfileID {
            if isTailcatExperimentModeEnabled { return tailcatExperimentEndpoint.map { [$0] } ?? [] }
            return profile.connectionCandidates
        }
        // 非当前电脑没有可用的独立隧道，签名用回环地址不能替代它。
        guard !profile.connectionRoute.usesTailcat else { return [] }
        let expected = Self.normalizedInstallationID(profile.installationID)
        var reserved = Set<String>()
        for other in connectionProfiles where other.id != profile.id {
            guard let installation = Self.normalizedInstallationID(other.installationID),
                  installation != expected else { continue }
            for endpoint in other.connectionCandidates {
                // 托管升级保留原直连备选地址。只有签名用的回环占位地址不代表电脑。
                if other.connectionRoute.usesTailcat && HostConnectionEndpointPolicy.isLoopbackEndpoint(endpoint) {
                    continue
                }
                reserved.insert(Self.probeAddressKey(endpoint))
            }
        }
        // DNS 可能被新电脑接管，保留仍然独立的 IP 或另一端口。
        return profile.connectionCandidates.filter { !reserved.contains(Self.probeAddressKey($0)) }
    }

    private static func probeAddressKey(_ endpoint: String) -> String {
        let normalized = AgentAPIClient.normalizedEndpoint(endpoint)
        guard var url = URLComponents(string: normalized), let host = url.host else { return normalized }
        url.host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if (url.scheme == "https" && url.port == 443) || (url.scheme == "http" && url.port == 80) {
            url.port = nil
        }
        return url.string ?? normalized
    }

    /// `endpoint` 始终保留档案里的规范地址；真实请求可临时改走同机或 Tailcat 路由。
    var connectionEndpoint: String {
        if isTailcatExperimentModeEnabled {
            // 代理未就绪时锁到不可用的 loopback，任何调用都只能本机失败，不能泄漏到 Tailscale。
            return tailcatExperimentEndpoint ?? "http://127.0.0.1:1"
        }
        return activeRouteEndpoint ?? activeConnectionProfile?.preferredEndpoint ?? endpoint
    }

    var isUsingLocalConnection: Bool {
        activeConnectionRoute == .local
    }

    var savedFallbackConnectionRoute: ConnectionProfileRoute? {
        guard let profile = activeConnectionProfile else { return nil }
        // Tailcat 二维码中的回环地址仅用于签名，不是另一条已配对的局域网线路。
        if profile.connectionRoute.usesTailcat {
            guard let host = URLComponents(string: profile.endpoint)?.host?.lowercased(),
                  host != "localhost", host != "::1", host != "[::1]", !host.hasPrefix("127.") else { return nil }
        }
        return .configuredValue(
            endpoint: profile.endpoint,
            tailscaleDNSName: profile.tailscaleDNSName
        )
    }

    func canUseSavedFallback(_ route: ConnectionProfileRoute) -> Bool {
        guard route == .tailscale || route == .lan || route == .https else { return false }
        return savedFallbackConnectionRoute == route
    }

    /// 通知路由优先使用持久化 profile ID；legacy/debug 单连接才退回规范 endpoint 的 SHA-256。
    var notificationRoutingProfileID: String {
        if let activeConnectionProfileID,
           !activeConnectionProfileID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return activeConnectionProfileID
        }
        let normalizedEndpoint = AgentAPIClient.normalizedEndpoint(endpoint)
        let digest = SHA256.hash(data: Data(normalizedEndpoint.utf8))
        return "endpoint-sha256:" + digest.map { String(format: "%02x", $0) }.joined()
    }

    var connectionProfileSettingsModel: ConnectionProfileSettingsModel {
        ConnectionProfileSettingsModel(
            profiles: connectionProfiles,
            activeProfileID: activeConnectionProfileID
        )
    }

    var activeHostScope: HostScope {
        activeHostState.scope
    }

    /// 认证请求只能在前台凭据完整恢复后创建。后台缩略图虽然仍保留工作台，
    /// 但不能让任何旧任务拿空 Token 创建 REST 或 WebSocket Runtime。
    var authenticatedCredentialFingerprint: String? {
        guard !isCredentialMemorySuspended, isConfigured else {
            return nil
        }
        return connectionCredentialFingerprint(token)
    }

    func acceptsCredentialInvalidation(_ error: Error) -> Bool {
        guard isCredentialInvalidatingError(error),
              let currentFingerprint = authenticatedCredentialFingerprint else {
            return false
        }
        guard let rejectedFingerprint = credentialFingerprintRejectedByError(error) else {
            // 兼容测试替身和旧的进程内错误；生产 REST/WS 传输都会携带指纹。
            return true
        }
        return rejectedFingerprint == currentFingerprint
    }

    func isCurrentCredentialFingerprint(_ fingerprint: String?) -> Bool {
        guard let currentFingerprint = authenticatedCredentialFingerprint else {
            return false
        }
        // nil 仅兼容不携带传输上下文的测试 WebSocket。
        return fingerprint == nil || fingerprint == currentFingerprint
    }

    /// 本地无档案时的旧版单主机凭据（例如升级迁移失败后仍保留在内存中的 endpoint + token）。
    var hasValidLegacySingleHostCredential: Bool {
        connectionProfiles.isEmpty &&
            !endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 是否存在待恢复的 Keychain 路径（锁屏/瞬时 Keychain 不可读，或已保存档案在前后台切换期间短暂清空内存凭据）。
    var hasKeychainRecoveryPath: Bool {
        hasPendingKeychainRecovery || (isCredentialMemorySuspended && !connectionProfiles.isEmpty)
    }

    /// 仅恢复已选中的档案或仍无档案的单机连接。不能凭列表顺序选另一台电脑。
    var needsStartupCredentialRecovery: Bool {
        hasPendingKeychainRecovery && !isConfigured && !requiresRePairing &&
            (activeConnectionProfile != nil || connectionProfiles.isEmpty)
    }

    /// 显式“未连接电脑”谓词（禁止使用 `!isConfigured` 替代）。
    ///
    /// 仅在本地宿主状态已加载完成、已保存电脑档案为 0、且不存在 Keychain 恢复路径或有效旧版单主机凭据时为 `true`，
    /// 从而把真正的“无主机空态”与锁屏 Keychain 恢复、重连、前后台凭据挂起严格区分开。
    var hasNoConfiguredHost: Bool {
        guard hasLoadedLocalHostState else { return false }
#if DEBUG
        if shouldSeedDebugWorkbenchUI {
            return false
        }
#endif
        return connectionProfiles.isEmpty &&
            !hasKeychainRecoveryPath &&
            !hasValidLegacySingleHostCredential
    }

    struct InitialHostCredentialsResolution {
        let profiles: [ConnectionProfile]
        let activeProfileID: String?
        let endpoint: String
        let token: String
        let hasPendingKeychainRecovery: Bool
    }

    static func resolveInitialHostCredentials(
        defaults: UserDefaults,
        tokenStore: TokenStore,
        endpointKey: String,
        profilesKey: String,
        legacyProfilesKey: String,
        activeProfileIDKey: String,
        defaultEndpoint: String
    ) -> InitialHostCredentialsResolution {
        var initialProfiles = loadConnectionProfiles(from: defaults)
        if defaults.data(forKey: profilesKey) == nil,
           !initialProfiles.isEmpty,
           let migratedProfiles = try? JSONEncoder().encode(initialProfiles) {
            defaults.set(migratedProfiles, forKey: profilesKey)
        }
        var initialActiveProfileID = defaults.string(forKey: activeProfileIDKey)
        var initialEndpoint = defaults.string(forKey: endpointKey) ?? defaultEndpoint
        var initialToken = ""
        var hasPendingKeychainRecovery = false

        if let activeProfileID = initialActiveProfileID,
           let activeProfile = initialProfiles.first(where: { $0.id == activeProfileID }),
           !PendingHostCredential(activeProfileID, in: defaults).isPending {
            do {
                let profileToken = try tokenStore.load(profileID: activeProfileID)
                if !profileToken.isEmpty {
                    initialEndpoint = activeProfile.endpoint
                    initialToken = profileToken
                } else {
                    initialActiveProfileID = nil
                }
            } catch TokenStoreError.loadFailed(let status)
                where status == errSecInteractionNotAllowed || status == errSecNotAvailable {
                // 覆盖升级后可能先于解锁启动。保留已校验的档案和对应地址，
                // 让前台恢复只读取该档案的钥匙串项，读成功前仍不允许联网。
                initialEndpoint = activeProfile.endpoint
                hasPendingKeychainRecovery = true
            } catch {
                if (error as? TokenStoreError)?.isMissingEntitlement != true {
                    hasPendingKeychainRecovery = true
                }
                initialActiveProfileID = nil
            }
        } else if initialProfiles.isEmpty {
            // 稳定 V2 冷启动只读 active profile account；只有确实没有 Profile 时才读一次 legacy，
            // 避免保存 5 台 Mac 后把 Keychain 读取次数带进首屏关键路径。
            do {
                let legacyToken = try tokenStore.loadLegacy()
                if legacyToken.isEmpty {
                    initialActiveProfileID = nil
                } else {
                    initialToken = legacyToken
                    // 旧版本只有一个 endpoint + `agentd-token`。先把 Token 写入新的独立 account，
                    // 成功后才发布档案元数据；任一步失败都继续使用旧内存态和旧 Keychain 项。
                    let normalizedEndpoint = (try? validatedEndpoint(initialEndpoint)) ?? defaultEndpoint
                    let migratedProfile = ConnectionProfile(
                        id: UUID().uuidString,
                        displayName: defaultProfileDisplayName(endpoint: normalizedEndpoint),
                        endpoint: normalizedEndpoint,
                        lastSuccessfulAt: nil
                    )
                    do {
                        let encodedProfiles = try JSONEncoder().encode([migratedProfile])
                        try tokenStore.save(initialToken, profileID: migratedProfile.id)
                        defaults.set(encodedProfiles, forKey: profilesKey)
                        defaults.set(encodedProfiles, forKey: legacyProfilesKey)
                        defaults.set(migratedProfile.id, forKey: activeProfileIDKey)
                        initialProfiles = [migratedProfile]
                        initialActiveProfileID = migratedProfile.id
                        // 新档案已完整可恢复后再清理 legacy；删除失败只会留下冗余 Keychain 项，
                        // 不会让当前连接或新档案失效。
                        try? tokenStore.delete(allowMissing: true)
                    } catch {
                        initialProfiles = []
                        initialActiveProfileID = nil
                    }
                }
            } catch {
                if (error as? TokenStoreError)?.isMissingEntitlement != true {
                    hasPendingKeychainRecovery = true
                }
                initialActiveProfileID = nil
            }
        } else {
            // 已存在档案时，即使 legacy item 因旧迁移清理失败而残留，也绝不能重新迁移并覆盖档案列表。
            // 当前档案 Token 不可读时退回“未选中当前电脑”，保留所有已有档案待用户重新配对或切换。
            initialActiveProfileID = nil
        }

        return InitialHostCredentialsResolution(
            profiles: initialProfiles,
            activeProfileID: initialActiveProfileID,
            endpoint: initialEndpoint,
            token: initialToken,
            hasPendingKeychainRecovery: hasPendingKeychainRecovery
        )
    }
}

/// 地址先于主机凭据写入。只持久化每个地址的写入标记，未提交或未恢复的地址不能用于启动隧道。
struct TailcatProfileRoutes {
    enum Kind: String {
        case primary, free
    }

    struct Change {
        let kind: Kind
        let previous: String
        let previousMarker: String?
        let owner = UUID().uuidString
    }

    let profileID: String
    let defaults: UserDefaults
    let tokenStore: TokenStore

    private func key(_ kind: Kind) -> String {
        "tailcatAddress.pending.v1.\(kind.rawValue)." + profileID
    }

    func address(_ kind: Kind) throws -> String {
        guard defaults.object(forKey: key(kind)) == nil else { throw HostCredentialRecoveryRequired.blockedRead }
        return try stored(kind)
    }

    private func stored(_ kind: Kind) throws -> String {
        switch kind {
        case .primary: return try tokenStore.loadTailcatAddress(profileID: profileID)
        case .free: return try tokenStore.loadFreeTailcatAddress(profileID: profileID)
        }
    }

    private func write(_ value: String, to kind: Kind) throws {
        switch kind {
        case .primary:
            if value.isEmpty { try tokenStore.deleteTailcatAddress(profileID: profileID) }
            else { try tokenStore.saveTailcatAddress(value, profileID: profileID) }
        case .free:
            if value.isEmpty { try tokenStore.deleteFreeTailcatAddress(profileID: profileID) }
            else { try tokenStore.saveFreeTailcatAddress(value, profileID: profileID) }
        }
    }

    func stage(primary: String, free: String?) throws -> [Change] {
        guard !primary.isEmpty else { throw PairingLinkError.missingTailcatAddress }
        var changes = [Change]()
        func stageAddress(_ value: String, as kind: Kind) throws {
            let change = Change(kind: kind, previous: try stored(kind), previousMarker: defaults.string(forKey: key(kind)))
            if change.previous != value || change.previousMarker != nil {
                changes.append(change)
                defaults.set(change.owner, forKey: key(kind))
            }
            try write(value, to: kind)
            guard try stored(kind) == value else { throw URLError(.cannotWriteToFile) }
        }
        do {
            if let free, !free.isEmpty { try stageAddress(free, as: .free) }
            try stageAddress(primary, as: .primary)
            return changes
        } catch {
            try rollback(changes)
            throw error
        }
    }

    func commit(_ changes: [Change]) {
        for change in changes where defaults.string(forKey: key(change.kind)) == change.owner {
            defaults.removeObject(forKey: key(change.kind))
        }
    }

    func rollback(_ changes: [Change]) throws {
        var failed = false
        for change in changes.reversed() {
            let marker = key(change.kind)
            guard defaults.string(forKey: marker) == change.owner else { continue }
            // 钥匙串可能从第一次写入起就拒写。只有读回旧值才可解除隔离，每条地址分别恢复。
            if (try? stored(change.kind)) != change.previous {
                try? write(change.previous, to: change.kind)
            }
            guard (try? stored(change.kind)) == change.previous else {
                failed = true
                continue
            }
            defaults.set(change.previousMarker, forKey: marker)
        }
        if failed { throw HostCredentialRecoveryRequired.rollbackFailed }
    }

    func removeMarkers() {
        defaults.removeObject(forKey: key(.primary))
        defaults.removeObject(forKey: key(.free))
    }
}

extension TailcatExperimentController {
    struct StartupRoute {
        let address: String
        let enabled: Bool
        let deferred: Bool
    }

    static func startupRoute(
        appStore: AppStore, defaults: UserDefaults, tokenStore: TokenStore, available: Bool
    ) -> StartupRoute {
        let savedEnabled = defaults.bool(forKey: Self.enabledKey)
        var profileRoute = appStore.activeConnectionProfile?.connectionRoute ?? .tailscale
        let requested = profileRoute.usesTailcat || savedEnabled
        let waiting = StartupRoute(
            address: "", enabled: requested && (available || profileRoute.isManaged), deferred: requested
        )
        // 未解锁时不读写、迁移或清除任何地址。原内置线路先保持隔离。
        if appStore.needsStartupCredentialRecovery { return waiting }
        let profileAddress: String
        var legacyAddress = ""
        let canUseLegacy = appStore.connectionProfiles.count <= 1
        do {
            profileAddress = try appStore.activeConnectionProfileID.map {
                try TailcatProfileRoutes(profileID: $0, defaults: defaults, tokenStore: tokenStore).address(.primary)
            } ?? ""
            if canUseLegacy && profileAddress.isEmpty {
                legacyAddress = try tokenStore.loadTailcatExperimentAddress()
            }
        } catch {
            // 读取失败不能当作地址缺失，否则可能用历史全局地址覆盖已有配对。
            return waiting
        }
        if canUseLegacy, profileAddress.isEmpty, legacyAddress.isEmpty,
           let legacyDefaultAddress = defaults.string(forKey: Self.legacyAddressKey),
           !legacyDefaultAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            let migrated = legacyDefaultAddress.trimmingCharacters(in: .whitespacesAndNewlines)
            do {
                try tokenStore.saveTailcatExperimentAddress(migrated)
            } catch {
                return waiting
            }
            legacyAddress = migrated
        }
        if canUseLegacy { defaults.removeObject(forKey: Self.legacyAddressKey) }
        var savedAddress = legacyAddress
        if let profileID = appStore.activeConnectionProfileID {
            var profileAddressReady = !profileAddress.isEmpty
            if !profileAddress.isEmpty {
                savedAddress = profileAddress
            } else if appStore.connectionProfiles.count == 1, !legacyAddress.isEmpty {
                do {
                    try tokenStore.saveTailcatAddress(legacyAddress, profileID: profileID)
                    let persisted = try tokenStore.loadTailcatAddress(profileID: profileID)
                    if persisted == legacyAddress {
                        savedAddress = persisted
                        profileAddressReady = true
                    }
                } catch {}
            }
            // 旧全局开关只迁移自建线路，不能覆盖已保存的托管选择及其鉴权边界。
            if savedEnabled, profileAddressReady, !savedAddress.isEmpty, !profileRoute.isManaged {
                try? appStore.setActiveConnectionProfileRoute(.customTailcat)
                profileRoute = .customTailcat
            }
            if profileAddressReady, appStore.connectionProfiles.count == 1 {
                try? tokenStore.deleteTailcatExperimentAddress()
                defaults.removeObject(forKey: Self.enabledKey)
            }
        }
        let requestsTailcat = appStore.activeConnectionProfileID == nil
            ? savedEnabled
            : profileRoute.usesTailcat
        // 托管档案即使无法启动 Tailcat，也要保持 loopback fail-closed。
        // 只有用户明确选择临时线路后，才允许请求回到已保存的地址。
        let initialEnabled = requestsTailcat && (available || profileRoute.isManaged)
        if savedEnabled && !available {
            defaults.set(false, forKey: Self.enabledKey)
        }
        return StartupRoute(address: savedAddress, enabled: initialEnabled, deferred: false)
    }
}
