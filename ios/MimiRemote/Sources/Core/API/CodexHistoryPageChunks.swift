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

extension CodexAppServerSessionRuntime {
    /// 仅在已经缩至一条的两种历史请求上协商分块。旧网关会过滤额外字段，仍按原协议响应。
    func sendHistoryPage(
        _ request: CodexAppServerRequestSpec,
        timeout: TimeInterval
    ) async throws -> CodexAppServerJSONValue? {
        guard var params = request.params?.objectValue, params["limit"]?.intValue == 1 else {
            return try await sendRecoveringFromStaleInitialization(request, timeout: timeout)
        }
        params["mimiHistoryChunks"] = .bool(true)
        let spec = CodexAppServerRequestSpec(method: request.method, params: .object(params))
        let result = try await sendRecoveringFromStaleInitialization(spec, timeout: timeout)
        guard let manifest = result?.objectValue?["mimiHistoryPage"] else { return result }
        guard result?.objectValue?.count == 1 else { throw AgentAPIError.invalidResponse }
        return try await Self.readHistoryChunks(manifest) { id in
            try await self.readHistoryOutput(id: id)
        }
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
            throw AgentAPIError.invalidResponse
        }
        var data = Data()
        data.reserveCapacity(Int(size))
        for value in ids {
            try Task.checkCancellation()
            guard let id = value.stringValue, id.utf8.count == 22,
                  id.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
                      || (48...57).contains($0) || $0 == 45 || $0 == 95 }) else {
                throw AgentAPIError.invalidResponse
            }
            // 临时断网只重试当前块，避免中转到最后一块才断线时从头下载。
            var attempt = 0
            let response: FileReadResponse
            while true {
                do {
                    response = try await read(id)
                    break
                } catch {
                    guard let delay = HistoryReadRetry.delay(error, attempt: attempt) else {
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
                throw AgentAPIError.invalidResponse
            }
            data.append(chunk)
        }
        try Task.checkCancellation()
        let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard actual == digest else { throw AgentAPIError.invalidResponse }
        return try JSONDecoder().decode(CodexAppServerJSONValue.self, from: data)
    }
}
