import CryptoKit
import Foundation

enum HistoryReadRetry {
    /// 只重试幂等读取。协议、权限、游标和内容校验错误均不能当成临时断网。
    static func delay(_ error: Error, attempt: Int) -> UInt64? {
        guard attempt < 2, !isCredentialInvalidatingError(error) else { return nil }
        let backoff: UInt64 = attempt == 0 ? 250_000_000 : 750_000_000
        if let connection = error as? CodexAppServerConnectionError {
            switch connection {
            case .disconnected, .timeout: return backoff
            case .transport(let cause): return delay(cause, attempt: attempt)
            default: return nil
            }
        }
        if case AgentAPIError.server(let status, _) = error, [408, 502, 503, 504].contains(status) {
            return backoff
        }
        guard let url = error as? URLError else { return nil }
        switch url.code {
        case .timedOut, .networkConnectionLost, .cannotConnectToHost, .notConnectedToInternet,
             .cannotFindHost, .dnsLookupFailed: return backoff
        default: return nil
        }
    }
}

/// 分块失败没有改变上游游标。只允许用户重新取清单，外层不能再自动重跑整页。
enum HistoryChunkFailure: LocalizedError {
    case invalidContent
    case retriesExhausted(Error)

    var errorDescription: String? {
        switch self {
        case .invalidContent: return AgentAPIError.invalidResponse.localizedDescription
        case .retriesExhausted(let error): return error.localizedDescription
        }
    }
}

extension CodexAppServerSessionRuntime {
    /// 在通知泵处理下一条实时增量前固定边界。取消或换代后的迟到屏障不能新建记录。
    func recordAgyHistoryBoundary(_ pageID: UUID, from source: CodexAppServerConnection) {
        guard connection === source, let page = agyReads.historyPages[pageID] else { return }
        let boundary = makeHistoryReplayBoundary(sessionID: page.sessionID)
        agyReads.historyPages[pageID]?.boundary = boundary
    }

    /// 只有缩至一条时才协商分块。RPC 返回后先固定快照边界，不能等 REST 下载结束。
    func sendHistoryPage(
        _ request: CodexAppServerRequestSpec,
        timeout: TimeInterval,
        firstPageSessionID: SessionID? = nil,
        requiresResident: Bool = false,
        readChunk: ((String) async throws -> FileReadResponse)? = nil
    ) async throws -> (value: CodexAppServerJSONValue?, boundary: HistoryReplayBoundary?) {
        let negotiated = request.params?.objectValue?["limit"]?.intValue == 1
        var spec = request
        if negotiated, var params = request.params?.objectValue {
            params["mimiHistoryChunks"] = .bool(true)
            spec = CodexAppServerRequestSpec(method: request.method, params: .object(params))
            if request.method == "thread/turns/list" { spec.localTurnPageID = UUID() }
        }
        if runtimeProvider == "agy", request.method == "thread/turns/list", let firstPageSessionID {
            let pageID = spec.localTurnPageID ?? UUID()
            spec.localTurnPageID = pageID
            agyReads.historyPages[pageID] = .init(sessionID: firstPageSessionID)
        }
        defer {
            if let pageID = spec.localTurnPageID { agyReads.historyPages.removeValue(forKey: pageID) }
        }
        var source: CodexAppServerConnection?
        var usedAgyReader = false
        let result = try await sendRecoveringFromStaleInitialization(spec, timeout: timeout) {
            if requiresResident && connection !== $0 { throw CodexAppServerConnectionError.disconnected }
            source = $0
            usedAgyReader = runtimeProvider == "agy" && agyReads.connection === $0
        }
        let boundary = spec.localTurnPageID.flatMap { agyReads.historyPages[$0]?.boundary }
            ?? firstPageSessionID.map(makeHistoryReplayBoundary)
        let value: CodexAppServerJSONValue?
        if negotiated, let manifest = result?.objectValue?["mimiHistoryPage"] {
            do {
                guard result?.objectValue?.count == 1 else { throw HistoryChunkFailure.invalidContent }
                value = try await Self.readHistoryChunks(manifest) { id in
                    if let readChunk { return try await readChunk(id) }
                    return try await self.readHistoryOutput(id: id)
                }
                try Task.checkCancellation()
            } catch {
                if let id = spec.localTurnPageID { await source?.finishChunkedTurnPage(id, value: nil) }
                throw error
            }
            if let id = spec.localTurnPageID, let source, currentReadConnection(source) {
                await source.finishChunkedTurnPage(id, value: value)
            }
        } else {
            value = result
        }
        // 旧桥的匿名首屏和常驻通知没有共同序号。仅当首屏含正在生成的正文时，
        // 在常驻通知流上重新确认一次快照，避免把积压增量再次追加到已读的正文。
        if usedAgyReader, !requiresResident, let firstPageSessionID,
           request.method == "thread/turns/list",
           value?.objectValue?["data"]?.arrayValue?.contains(where: {
               isActiveHistoryStatus($0.objectValue?["status"])
           }) == true {
            _ = try await ensureConnection()
            return try await sendHistoryPage(
                request, timeout: timeout, firstPageSessionID: firstPageSessionID,
                requiresResident: true, readChunk: readChunk
            )
        }
        return (value, boundary)
    }

    /// 缓存允许相同字节块复用 ID。完整性和顺序由整页摘要验证，不能逐块解码 UTF-8。
    static func readHistoryChunks(
        _ value: CodexAppServerJSONValue,
        read: (String) async throws -> FileReadResponse
    ) async throws -> CodexAppServerJSONValue {
        let chunkSize = 512 * 1024
        guard let manifest = value.objectValue,
              case .int(let size) = manifest["byteCount"], size > 0, size <= 64 * 1024 * 1024,
              let digest = manifest["sha256"]?.stringValue, digest.utf8.count == 64,
              let ids = manifest["ids"]?.arrayValue,
              ids.count == (Int(size) + chunkSize - 1) / chunkSize else {
            throw HistoryChunkFailure.invalidContent
        }
        var data = Data()
        data.reserveCapacity(Int(size))
        for value in ids {
            try Task.checkCancellation()
            guard let id = value.stringValue, id.utf8.count == 22,
                  id.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
                      || (48...57).contains($0) || $0 == 45 || $0 == 95 }) else {
                throw HistoryChunkFailure.invalidContent
            }
            // 临时断网只重试当前块，避免中转到最后一块才断线时从头下载。
            var attempt = 0
            let response: FileReadResponse
            while true {
                do {
                    response = try await read(id)
                    break
                } catch AgentAPIError.invalidResponse, AgentAPIError.decoding, AgentAPIError.server(404, _) {
                    // REST 缓存过期或返回了损坏的块，不代表 turns/list 的游标失效。
                    throw HistoryChunkFailure.invalidContent
                } catch {
                    guard let delay = HistoryReadRetry.delay(error, attempt: attempt) else {
                        if HistoryReadRetry.delay(error, attempt: 0) != nil {
                            throw HistoryChunkFailure.retriesExhausted(error)
                        }
                        throw error
                    }
                    attempt += 1
                    try await Task.sleep(nanoseconds: delay)
                }
            }
            let expected = min(chunkSize, Int(size) - data.count)
            guard response.path == "agentd-history-output://\(id)", response.size == Int64(expected),
                  response.contentBase64.utf8.count == ((expected + 2) / 3) * 4,
                  let chunk = Data(base64Encoded: response.contentBase64), chunk.count == expected else {
                throw HistoryChunkFailure.invalidContent
            }
            data.append(chunk)
        }
        try Task.checkCancellation()
        let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard actual == digest else { throw HistoryChunkFailure.invalidContent }
        do {
            return try JSONDecoder().decode(CodexAppServerJSONValue.self, from: data)
        } catch {
            throw HistoryChunkFailure.invalidContent
        }
    }
}
