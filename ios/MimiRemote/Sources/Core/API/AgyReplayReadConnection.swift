import Foundation

/// 旧版 agy 适配器在 initialize 应答前串行重放整段通知。主连接仍负责审批、
/// 订阅与发送；只把未发出的纯读取移到同一网关下不附着常驻会话的连接。
struct AgyReplayBacklog: Error {}

struct AgyReplayReads {
    struct HistoryPage {
        let sessionID: SessionID
        var boundary: HistoryReplayBoundary?
    }

    var historyPages: [UUID: HistoryPage] = [:]
    var reader: CodexAppServerSessionRuntime?
    weak var connection: CodexAppServerConnection?
    var users = 0
    var idleRelease: Task<Void, Never>?
    var releaseID: UUID?

    // 重新授权时必须在最初被拒绝的那条连接上翻页。
    @TaskLocal static var reauthorizing: CodexAppServerConnection?

    static func allows(_ method: String) -> Bool {
        switch method {
        case "thread/list", "thread/read", "thread/turns/list", "thread/items/list":
            return true
        default:
            return false
        }
    }

    /// 一个请求可能在初始化失效后重发一次。只为实际使用匿名连接的请求留一个名额，
    /// 避免恢复后的常驻连接定时轮询永远续租备用连接。
    mutating func begin(borrowed: inout Bool) {
        guard !borrowed else { return }
        borrowed = true
        users += 1
        idleRelease?.cancel()
        idleRelease = nil
        releaseID = nil
    }
}

extension CodexAppServerSessionRuntime {
    func currentReadConnection(_ candidate: CodexAppServerConnection) -> Bool {
        connection === candidate || agyReads.connection === candidate
    }

    func connectionForRequest(
        _ request: CodexAppServerRequestSpec,
        borrowedReader: inout Bool
    ) async throws -> CodexAppServerConnection {
        guard runtimeProvider == "agy", AgyReplayReads.allows(request.method) else {
            return try await ensureConnection()
        }
        try checkConnectionLifetime()
        if let pinned = AgyReplayReads.reauthorizing, request.method == "thread/list" {
            guard currentReadConnection(pinned) else { throw CodexAppServerConnectionError.disconnected }
            if agyReads.connection === pinned { agyReads.begin(borrowed: &borrowedReader) }
            return pinned
        }
        // 续页仍走签发 cursor 的连接，防止主连接握手稍晚完成后切错通道。
        if let cursor = request.params?.objectValue?["cursor"]?.stringValue,
           request.method == "thread/list", request.params?.objectValue?["cwd"] == nil,
           let issuer = globalListCursorIssuers[cursor] {
            guard let issuing = issuer.connection, currentReadConnection(issuing) else {
                throw ControlledGlobalListCursorExpiredError()
            }
            if agyReads.connection === issuing { agyReads.begin(borrowed: &borrowedReader) }
            guard await issuing.isReadyForRequests() else { throw ControlledGlobalListCursorExpiredError() }
            return issuing
        }
        if agyReads.reader == nil || connection != nil {
            do {
                return try await ensureConnection(redirectAgyReads: true)
            } catch is AgyReplayBacklog {
                try checkConnectionLifetime()
            }
        }
        agyReads.begin(borrowed: &borrowedReader)
        let config = try await connectionConfig()
        try checkConnectionLifetime()
        let reader: CodexAppServerSessionRuntime
        if let existing = agyReads.reader {
            reader = existing
        } else {
            // 用独立的建连状态复用 single-flight、取消和 host 切换清理，至多额外占一个槽位。
            reader = CodexAppServerSessionRuntime(
                endpoint: endpoint, token: token, runtimeProvider: "agy",
                allowsA2UIArtifact: allowsA2UIArtifact,
                transportFactory: transportFactory, requestTimeout: requestTimeout,
                gatewayDefaults: gatewayDefaults, isAgyReader: true,
                initialConfig: config, configProvider: configProvider
            )
            agyReads.reader = reader
        }
        do {
            let isolated = try await reader.ensureConnection()
            try checkConnectionLifetime()
            guard agyReads.reader === reader else { throw CancellationError() }
            agyReads.connection = isolated
            return isolated
        } catch {
            // 槽位耗尽时仅加入正在握手的具名连接，不再次申请槽位。认证、权限及
            // 适配器自身的明确错误仍然交给调用者，不在另一条连接上规避。
            try checkConnectionLifetime()
            guard case CodexAppServerConnectionError.appServer(let rejection) = error,
                  rejection.code == -32081,
                  rejection.data?.objectValue?["code"]?.stringValue == "AGY_ADAPTER_LIMIT_EXCEEDED"
            else { throw error }
            if let connection, await connection.isReadyForRequests() { return connection }
            if let connectionAttempt {
                return try await awaitConnectionAttempt(connectionAttempt, read: false)
            }
            throw error
        }
    }

    func finishAgyRead() {
        agyReads.users -= 1
        guard agyReads.users == 0, agyReads.reader != nil else { return }
        let id = UUID()
        agyReads.releaseID = id
        agyReads.idleRelease = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 15_000_000_000) } catch { return }
            await self?.closeAgyReader(ifIdle: id)
        }
    }

    func closeAgyReader(ifIdle id: UUID? = nil) async {
        if let id, agyReads.releaseID != id || agyReads.users != 0 { return }
        let reader = agyReads.reader
        agyReads.idleRelease?.cancel()
        agyReads.idleRelease = nil
        agyReads.releaseID = nil
        agyReads.connection = nil
        agyReads.reader = nil
        await reader?.shutdownForHostSwitch()
    }

    func redirectWaitingAgyReads(attemptID: UUID) {
        guard var attempt = connectionAttempt, attempt.id == attemptID else { return }
        attempt.replayingBacklog = true
        // 即使列表是唯一的调用者，也让这一轮常驻握手在后台完成。审批和订阅只能
        // 由常驻连接处理。它仍受原握手期限及 host 切换取消限制，不额外发起重连。
        if !attempt.readWaiters.isEmpty, attempt.waiterIDs == attempt.readWaiters {
            let keeper = UUID()
            attempt.waiterIDs.insert(keeper)
            Task { [snapshot = attempt] in
                _ = try? await self.installPreparedConnectionIfNeeded(from: snapshot, waiterID: keeper)
            }
        }
        connectionAttempt = attempt
        for id in attempt.readWaiters {
            connectionAttemptWaiters.removeValue(forKey: id)?.resume(throwing: AgyReplayBacklog())
        }
    }
}
