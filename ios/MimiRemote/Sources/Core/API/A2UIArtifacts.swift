import CryptoKit
import Foundation

/// 标识某条助手消息所属的 (sessionID, turnID, itemID)，用于索引服务端签发的 A2UI 描述符。
struct A2UIArtifactItemKey: Hashable, Sendable {
    let sessionID: SessionID
    let turnID: TurnID
    let itemID: String
}

/// 仅保存无密级的展示与索引元数据。
///
/// 临时 `artifactId` 与连接 `binding` 始终留在 `CodexHTMLCatalog` 内，绝不进入会话消息、
/// 历史缓存或 SwiftUI 状态。
struct A2UIArtifactDescriptor: Hashable, Identifiable, Sendable {
    let sessionID: SessionID
    let item: HTMLArtifact.Item
    let blockID: String
    let anchor: Int
    let relativePath: String

    var id: String { "\(sessionID)|\(item.turnID)|\(item.itemID)|\(blockID)" }

    var itemKey: A2UIArtifactItemKey {
        A2UIArtifactItemKey(sessionID: sessionID, turnID: item.turnID, itemID: item.itemID)
    }

    var displayName: String {
        let component = relativePath.split(separator: "/").last.map(String.init) ?? relativePath
        let cleaned = HTMLArtifact.cleanLabel(component)
        return cleaned.isEmpty ? "options.a2ui.jsonl" : cleaned
    }
}

/// 网关连接向 SessionStore 同步 A2UI 授权授予、按回合吊销和连接失效事件。
enum A2UIArtifactEvent: Equatable, Sendable {
    case granted(runtimeProvider: String, descriptors: [A2UIArtifactDescriptor])
    case revokedTurn(runtimeProvider: String, sessionID: SessionID, turnID: TurnID)
    case cleared(runtimeProvider: String)
    case clearedAll
}

/// `POST /api/artifacts/read` 返回给上层控制器的结构化结果。
enum A2UIArtifactFetchResult: Equatable, Sendable {
    case loaded(data: Data, contentVersion: String)
    case unchanged(contentVersion: String)
}

/// A2UI 远端读取失败分类，按 P0.3 协议严格区分超大、限流、文件缺失、未授权和损坏。
enum A2UIArtifactFetchFailure: Error, Equatable, LocalizedError, Sendable {
    case tooLarge
    case busy(retryAfterSeconds: Int)
    case fileNotFound
    case unauthorized
    case corrupted
    case unavailable

    var errorDescription: String? {
        switch self {
        case .tooLarge:
            return L10n.text("ui.a2ui_error_too_large")
        case .busy(let seconds):
            return L10n.format("ui.a2ui_error_busy_seconds", String(max(1, seconds)))
        case .fileNotFound:
            return L10n.text("ui.a2ui_error_file_not_found")
        case .unauthorized:
            return L10n.text("ui.a2ui_error_unauthorized")
        case .corrupted:
            return L10n.text("ui.a2ui_error_corrupted")
        case .unavailable:
            return L10n.text("ui.a2ui_error_unavailable")
        }
    }
}

/// 校验服务端下发的相对路径格式，与 agentd 的 `.a2ui.jsonl` 白名单保持一致。
enum A2UIArtifactPathValidator {
    static let suffix = ".a2ui.jsonl"
    static let maxPathBytes = 4_096

    static func isValidRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty,
              path.utf8.count <= maxPathBytes,
              !path.hasPrefix("/"),
              !path.contains("\\"),
              path.lowercased().hasSuffix(suffix),
              path.unicodeScalars.allSatisfy({
                  !$0.properties.isBidiControl
                      && !CharacterSet.controlCharacters.contains($0)
                      && !CharacterSet.newlines.contains($0)
              }) else {
            return false
        }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.isEmpty,
              segments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              let fileName = segments.last,
              fileName.utf8.count > suffix.utf8.count else {
            return false
        }
        return true
    }

    static func isLowercaseHex(_ value: String, length: Int) -> Bool {
        value.utf8.count == length && value.utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 102)
        }
    }
}

/// 底层 HTTP 读取结果：把「404 且无 `file_not_found`（授权过期或缺失）」与 `401/403` 分开，
/// 确保仅前者在显式允许时触发至多一次同连接 `thread/items/list` 刷新。
enum A2UIArtifactReadOutcome: Equatable, Sendable {
    case loaded(data: Data, contentVersion: String)
    case unchanged(contentVersion: String)
    case grantNotFound
}

/// 受限 A2UI 工件读取器：只访问 `POST /api/artifacts/read`，禁止重定向、Cookie 和 `/api/files/read` 回退。
struct A2UIArtifactReader: Sendable {
    private struct RequestBody: Encodable {
        let artifactId: String
        let knownContentVersion: String?
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    // URLSessionConfiguration 非 Sendable；创建每次请求所需的临时配置闭包保持安全并发。
    private let configurationProvider: @Sendable () -> URLSessionConfiguration

    init(configuration: URLSessionConfiguration = .ephemeral) {
        let copied = configuration.copy() as? URLSessionConfiguration ?? .ephemeral
        self.configurationProvider = { copied.copy() as? URLSessionConfiguration ?? .ephemeral }
    }

    func read(
        endpoint: String,
        token: String,
        access: CodexHTMLAccess,
        knownContentVersion: String? = nil
    ) async throws -> A2UIArtifactReadOutcome {
        let base: URL
        do {
            base = try EndpointTransportPolicy.validatedURL(endpoint)
        } catch {
            throw A2UIArtifactFetchFailure.unavailable
        }
        guard let url = URL(string: "/api/artifacts/read", relativeTo: base)?.absoluteURL else {
            throw A2UIArtifactFetchFailure.unavailable
        }
        let validatedKnownVersion: String? = {
            guard let knownContentVersion,
                  A2UIArtifactPathValidator.isLowercaseHex(knownContentVersion, length: 64) else {
                return nil
            }
            return knownContentVersion
        }()

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(access.binding, forHTTPHeaderField: CodexHTMLAccess.header)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        MimiProtocolContract.applyClientHeaders(to: &request)
        request.httpBody = try JSONEncoder().encode(
            RequestBody(artifactId: access.artifactID, knownContentVersion: validatedKnownVersion)
        )

        let session = URLSession(configuration: configurationProvider())
        defer { session.invalidateAndCancel() }
        let (stream, response): (URLSession.AsyncBytes, URLResponse)
        do {
            (stream, response) = try await session.bytes(for: request, delegate: NoRedirects())
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw A2UIArtifactFetchFailure.unavailable
        }

        guard let http = response as? HTTPURLResponse, http.url == url else {
            throw A2UIArtifactFetchFailure.unavailable
        }

        switch http.statusCode {
        case 204:
            stream.task.cancel()
            guard let version = http.value(forHTTPHeaderField: "X-Mimi-Content-Version")?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  A2UIArtifactPathValidator.isLowercaseHex(version, length: 64) else {
                throw A2UIArtifactFetchFailure.corrupted
            }
            if let validatedKnownVersion, version != validatedKnownVersion {
                throw A2UIArtifactFetchFailure.corrupted
            }
            return .unchanged(contentVersion: version)

        case 200:
            guard http.mimeType == "application/octet-stream",
                  let version = http.value(forHTTPHeaderField: "X-Mimi-Content-Version")?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  A2UIArtifactPathValidator.isLowercaseHex(version, length: 64) else {
                stream.task.cancel()
                throw A2UIArtifactFetchFailure.corrupted
            }
            let maxBytes = A2UIFormLimits.maxPayloadBytes
            if http.expectedContentLength > Int64(maxBytes) {
                stream.task.cancel()
                throw A2UIArtifactFetchFailure.tooLarge
            }
            var data = Data(capacity: Int(max(0, min(http.expectedContentLength, Int64(maxBytes)))))
            do {
                for try await byte in stream {
                    if data.count >= maxBytes {
                        stream.task.cancel()
                        throw A2UIArtifactFetchFailure.tooLarge
                    }
                    data.append(byte)
                }
            } catch let failure as A2UIArtifactFetchFailure {
                throw failure
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw A2UIArtifactFetchFailure.unavailable
            }
            guard !data.isEmpty else {
                throw A2UIArtifactFetchFailure.corrupted
            }
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard digest == version else {
                throw A2UIArtifactFetchFailure.corrupted
            }
            return .loaded(data: data, contentVersion: version)

        case 413:
            stream.task.cancel()
            throw A2UIArtifactFetchFailure.tooLarge

        case 429:
            stream.task.cancel()
            let rawRetry = http.value(forHTTPHeaderField: "Retry-After")?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let parsed = rawRetry.flatMap(Int.init) ?? 1
            throw A2UIArtifactFetchFailure.busy(retryAfterSeconds: min(max(1, parsed), 60))

        case 404:
            stream.task.cancel()
            let artifactError = http.value(forHTTPHeaderField: CodexHTMLAccess.errorHeader)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if artifactError == CodexHTMLAccess.fileNotFoundError {
                throw A2UIArtifactFetchFailure.fileNotFound
            }
            return .grantNotFound

        case 401, 403:
            stream.task.cancel()
            throw A2UIArtifactFetchFailure.unauthorized

        default:
            stream.task.cancel()
            throw A2UIArtifactFetchFailure.unavailable
        }
    }
}

extension CodexAppServerSessionRuntime {
    func setAllowsA2UIArtifact(_ enabled: Bool) async {
        allowsA2UIArtifact = enabled
        if !enabled, let active = connection {
            await active.clearA2UIGrants()
        }
        await recycleConnectionIfA2UICapabilityMismatched()
    }

    func hasActiveTurnOrInteraction() -> Bool {
        !sessionsStartingTurn.isEmpty
            || !pendingApprovalRequestsByID.isEmpty
            || !pendingUserInputRequestsByID.isEmpty
            || contextsBySessionID.values.contains { $0.activeTurnID != nil }
    }

    /// 当连接握手时协商的 `a2ui_artifact_v1` 能力与最新主机协商结果不一致时，
    /// 在无进行中回合/待处理审批的空闲窗口安全回收旧连接，促使下次请求或自动重连携带新的能力头。
    func recycleConnectionIfA2UICapabilityMismatched() async {
        guard !isRetired, let active = connection else {
            pendingA2UICapabilityRecycle = false
            return
        }
        let negotiated = await active.negotiatedAllowsA2UI()
        guard !isRetired, connection === active else {
            pendingA2UICapabilityRecycle = false
            return
        }
        guard negotiated != allowsA2UIArtifact else {
            pendingA2UICapabilityRecycle = false
            return
        }
        guard !hasActiveTurnOrInteraction() else {
            pendingA2UICapabilityRecycle = true
            return
        }
        pendingA2UICapabilityRecycle = false
        await retireConnection(active)
    }

    func setBeforeConnectCapabilitySync(_ handler: (@Sendable () async -> Void)?) {
        beforeConnectCapabilitySync = handler
    }

    func setUnexpectedDisconnectObserver(_ observer: (@Sendable () -> Void)?) {
        unexpectedDisconnectObserver = observer
    }

    func setA2UIArtifactObserver(_ observer: (@Sendable (A2UIArtifactEvent) -> Void)?) {
        a2uiArtifactObserver = observer
    }

    func forwardA2UIEvent(_ event: A2UIArtifactEvent, from source: CodexAppServerConnection?) {
        guard !isRetired, let source else { return }
        guard connection === source || connectionAttempt?.connection === source else { return }
        a2uiArtifactObserver?(event)
    }

    /// 通过当前已绑定网关连接读取服务端授权的 A2UI 工件。
    ///
    /// 仅支持 `codex` / `claude` / `agy` 且已协商 `a2ui_artifact_v1` 的主机；
    /// 绝不回退 `/api/files/read`，也绝不因读取失败触发任何模型请求。
    func readA2UIArtifact(
        sessionID: SessionID,
        item: HTMLArtifact.Item,
        blockID: String,
        knownContentVersion: String? = nil,
        allowHistoryRefresh: Bool = false
    ) async throws -> A2UIArtifactFetchResult {
        try checkConnectionLifetime()
        guard allowsA2UIArtifact,
              RuntimeFeatureSupport.appServerRuntimeProviders.contains(runtimeProvider) else {
            throw A2UIArtifactFetchFailure.unavailable
        }
        let active = try await ensureConnection()
        return try await active.withArtifactReadSlot {
            try await self.readA2UIArtifact(
                on: active, sessionID: sessionID, item: item, blockID: blockID,
                knownContentVersion: knownContentVersion, allowHistoryRefresh: allowHistoryRefresh
            )
        }
    }

    private func readA2UIArtifact(
        on active: CodexAppServerConnection,
        sessionID: SessionID,
        item: HTMLArtifact.Item,
        blockID: String,
        knownContentVersion: String?,
        allowHistoryRefresh: Bool
    ) async throws -> A2UIArtifactFetchResult {
        guard allowsA2UIArtifact else { throw A2UIArtifactFetchFailure.unavailable }
        var record = await active.a2uiAccessRecord(sessionID: sessionID, item: item, blockID: blockID)
        var usedHistoryRefresh = false
        var triedArtifactIDs: Set<String> = []

        for _ in 0..<3 {
            try checkConnectionLifetime()
            guard connection === active else { throw A2UIArtifactFetchFailure.unavailable }

            // 若缓存的授权已超过客户端 14 分钟软有效期且允许同连接刷新，先做一次受控刷新，避免先撞 404。
            if let current = record,
               current.isSoftExpired(now: a2uiClock()),
               allowHistoryRefresh,
               !usedHistoryRefresh {
                usedHistoryRefresh = true
                if let refreshed = try? await refreshA2UIAccessOnConnection(
                    active,
                    sessionID: sessionID,
                    item: item,
                    blockID: blockID,
                    previousArtifactID: current.access.artifactID
                ) {
                    record = refreshed
                }
                try checkConnectionLifetime()
                guard connection === active else { throw A2UIArtifactFetchFailure.unavailable }
            }

            if let current = record, !triedArtifactIDs.contains(current.access.artifactID) {
                triedArtifactIDs.insert(current.access.artifactID)
                let outcome = try await a2uiReader.read(
                    endpoint: endpoint,
                    token: token,
                    access: current.access,
                    knownContentVersion: knownContentVersion
                )
                try checkConnectionLifetime()
                guard connection === active else {
                    throw A2UIArtifactFetchFailure.unauthorized
                }
                switch outcome {
                case .loaded(let data, let version):
                    guard await active.a2uiAccess(sessionID: sessionID, item: item, blockID: blockID)?.binding == current.access.binding else {
                        throw A2UIArtifactFetchFailure.unauthorized
                    }
                    return .loaded(data: data, contentVersion: version)

                case .unchanged(let version):
                    guard await active.a2uiAccess(sessionID: sessionID, item: item, blockID: blockID)?.binding == current.access.binding else {
                        throw A2UIArtifactFetchFailure.unauthorized
                    }
                    return .unchanged(contentVersion: version)

                case .grantNotFound:
                    // CAS 驱逐：只删除已确认 404 的旧 artifactId，绝不误删期间并发写入的新 artifactId。
                    _ = await active.evictA2UIAccess(
                        sessionID: sessionID,
                        item: item,
                        blockID: blockID,
                        matchingArtifactID: current.access.artifactID
                    )
                    if let latest = await active.a2uiAccessRecord(sessionID: sessionID, item: item, blockID: blockID),
                       !triedArtifactIDs.contains(latest.access.artifactID) {
                        // 并发 `thread/turns/list` 已在 404 在途期间送达新授权：零额外 RPC 直接重试。
                        record = latest
                        continue
                    }
                    record = nil
                }
            }

            // 仅授权缺失或过期且调用方显式允许时，在当前同一条连接上做至多一次 `thread/items/list` 刷新。
            guard allowHistoryRefresh, !usedHistoryRefresh else { break }
            usedHistoryRefresh = true
            guard let refreshed = try await refreshA2UIAccessOnConnection(
                active,
                sessionID: sessionID,
                item: item,
                blockID: blockID,
                previousArtifactID: nil
            ), !triedArtifactIDs.contains(refreshed.access.artifactID) else {
                break
            }
            record = refreshed
        }

        throw A2UIArtifactFetchFailure.unauthorized
    }

    private func refreshA2UIAccessOnConnection(
        _ active: CodexAppServerConnection,
        sessionID: SessionID,
        item: HTMLArtifact.Item,
        blockID: String,
        previousArtifactID: String?
    ) async throws -> CodexHTMLCatalog.A2UIAccessRecord? {
        let config = try await ensureConfig()
        guard connection === active,
              runtimeSupportsMethod("thread/items/list", in: config) else {
            return nil
        }
        let builder = CodexAppServerRequestBuilder(allowlistedProjects: config.projects)
        let result = try await active.send(builder.threadItemsList(
            threadID: sessionID,
            turnID: item.turnID,
            limit: 250,
            sortDirection: "desc"
        ))
        guard connection === active,
              let page = result?.objectValue,
              try Self.validatedHistoryItemPage(page, turnID: item.turnID).items.contains(where: {
                  $0["id"]?.stringValue == item.itemID && $0["type"]?.stringValue == "agentMessage"
              }) else {
            return nil
        }
        guard let refreshed = await active.a2uiAccessRecord(sessionID: sessionID, item: item, blockID: blockID) else {
            return nil
        }
        if let previousArtifactID, refreshed.access.artifactID == previousArtifactID {
            return nil
        }
        return refreshed
    }
}
