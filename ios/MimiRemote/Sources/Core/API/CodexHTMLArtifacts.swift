import Foundation

/// Only the stable block ID is present in a projected message. Transient read references
/// live on the same connection that received the corresponding item. Never persist these.
struct CodexHTMLAccess: Equatable, Sendable {
    static let header = "X-Mimi-Artifact-Binding"
    static let capabilitiesHeader = "X-Mimi-Artifact-Capabilities"
    static let errorHeader = "X-Mimi-Artifact-Error"
    static let fileNotFoundError = "file_not_found"
    static let htmlCapability = "interactive_artifact_v1"
    static let a2uiCapability = "a2ui_artifact_v1"
    let binding: String
    let artifactID: String
}

struct CodexHTMLBlock: Decodable {
    let kind: String
    let threadId: String
    let turnId: String
    let itemId: String
    let anchor: Int
    let artifactId: String
    let blockId: String
    let relativePath: String?

    func matches(_ item: CodexAppServerJSONValue?) -> Bool {
        guard item?["type"]?.stringValue == "agentMessage", item?["id"]?.stringValue == itemId,
              item?["phase"]?.stringValue != "commentary", let text = item?["text"]?.stringValue else {
            return false
        }
        return text.contains("<mimi-visualization id=\"\(blockId)\"></mimi-visualization>")
    }

    func matches(_ message: CodexAppServerMessage, method: String?) -> Bool {
        switch message {
        case .notification(let event):
            return event.method == "item/completed" && event.params?["threadId"]?.stringValue == threadId
                && event.params?["turnId"]?.stringValue == turnId && matches(event.params?["item"])
        case .response(let response):
            guard response.error == nil, let result = response.result else { return false }
            let turns: [CodexAppServerJSONValue]?
            switch method {
            case "thread/items/list":
                return result["data"]?.arrayValue?.contains {
                    $0["turnId"]?.stringValue == turnId && matches($0["item"])
                } == true
            case "thread/turns/list":
                turns = result["data"]?.arrayValue
            case "thread/read", "thread/resume":
                guard result["thread"]?["id"]?.stringValue == threadId else { return false }
                turns = result["thread"]?["turns"]?.arrayValue
            default: return false
            }
            return turns?.contains { turn in
                turn["id"]?.stringValue == turnId && turn["items"]?.arrayValue?.contains { matches($0) } == true
            } == true
        case .serverRequest: return false
        }
    }

    func matchesA2UIItem(_ item: CodexAppServerJSONValue?) -> Bool {
        guard item?["type"]?.stringValue == "agentMessage",
              item?["id"]?.stringValue == itemId else {
            return false
        }
        if let parent = item?["parentItemId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !parent.isEmpty {
            return false
        }
        if let phase = item?["phase"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !phase.isEmpty, phase != "final_answer" {
            return false
        }
        if let status = item?["status"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !status.isEmpty, status != "completed" {
            return false
        }
        return true
    }

    /// 校验服务端下发的 A2UI 块与同一帧内主对话助手消息完全对应，拒绝评论、子代理与非完成历史回合。
    func matchesA2UI(_ message: CodexAppServerMessage, method: String?) -> Bool {
        switch message {
        case .notification(let event):
            guard event.method == "item/completed",
                  event.params?["threadId"]?.stringValue == threadId,
                  event.params?["turnId"]?.stringValue == turnId else {
                return false
            }
            if let parent = event.params?["parentItemId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
               !parent.isEmpty {
                return false
            }
            let rawTurnStatus = event.params?["turnStatus"]?.stringValue ?? event.params?["status"]?.stringValue
            if let turnStatus = rawTurnStatus?.trimmingCharacters(in: .whitespacesAndNewlines),
               !turnStatus.isEmpty, turnStatus != "completed" {
                return false
            }
            return matchesA2UIItem(event.params?["item"])

        case .response(let response):
            guard response.error == nil, let result = response.result else { return false }
            let turns: [CodexAppServerJSONValue]?
            switch method {
            case "thread/items/list":
                return result["data"]?.arrayValue?.contains { entry in
                    guard entry["turnId"]?.stringValue == turnId else { return false }
                    if let parent = entry["parentItemId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !parent.isEmpty {
                        return false
                    }
                    if let turnStatus = entry["turnStatus"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !turnStatus.isEmpty, turnStatus != "completed" {
                        return false
                    }
                    return matchesA2UIItem(entry["item"])
                } == true
            case "thread/turns/list":
                turns = result["data"]?.arrayValue
            case "thread/read", "thread/resume":
                guard result["thread"]?["id"]?.stringValue == threadId else { return false }
                turns = result["thread"]?["turns"]?.arrayValue
            default:
                return false
            }
            return turns?.contains { turn in
                guard turn["id"]?.stringValue == turnId,
                      turn["status"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) == "completed" else {
                    return false
                }
                return turn["items"]?.arrayValue?.contains { matchesA2UIItem($0) } == true
            } == true

        case .serverRequest:
            return false
        }
    }
}

struct CodexInboundFrame: Decodable {
    private enum Keys: CodingKey { case mimiPresentation, blocks }
    let message: CodexAppServerMessage
    let blocks: [CodexHTMLBlock]

    init(from decoder: Decoder) throws {
        message = try CodexAppServerMessage(from: decoder)
        // Unsupported or malformed presentation metadata must not break a healthy RPC.
        let envelope = try decoder.container(keyedBy: Keys.self)
        guard envelope.contains(.mimiPresentation),
              let presentation = try? envelope.nestedContainer(keyedBy: Keys.self, forKey: .mimiPresentation),
              var values = try? presentation.nestedUnkeyedContainer(forKey: .blocks),
              let size = values.count, size <= 32 else {
            blocks = []
            return
        }
        var decoded: [CodexHTMLBlock] = []
        while !values.isAtEnd, let value = try? values.decode(CodexHTMLBlock.self) {
            decoded.append(value)
        }
        blocks = values.isAtEnd ? decoded : []
    }
}

struct CodexHTMLCatalog {
    static let a2uiRuntimeProviders: Set<String> = ["codex", "claude", "agy"]

    /// 服务端 `htmlGrantTTL` 为 15 分钟；客户端提前 1 分钟视为临期，避免先打一发必然 404 的请求。
    static let a2uiSoftFreshnessInterval: TimeInterval = 14 * 60

    struct A2UIAccessRecord: Equatable, Sendable {
        let access: CodexHTMLAccess
        let grantedAt: Date

        func isSoftExpired(now: Date = Date()) -> Bool {
            now.timeIntervalSince(grantedAt) >= CodexHTMLCatalog.a2uiSoftFreshnessInterval
        }
    }

    private struct Key: Hashable {
        let sessionID: SessionID
        let item: HTMLArtifact.Item
        let blockID: String
    }

    private struct A2UIEntry {
        let artifactID: String
        let descriptor: A2UIArtifactDescriptor
        let grantedAt: Date
    }

    let binding: String
    let runtimeProvider: String
    let capabilitiesHeader: String?
    let allowsA2UI: Bool
    private var entries: [(Key, String)] = []
    private var a2uiEntries: [(Key, A2UIEntry)] = []

    init?(gateway: URL, allowsA2UI: Bool = false) {
        guard ["wss", "ws"].contains(gateway.scheme), gateway.path == "/api/app-server/ws",
              let url = URLComponents(url: gateway, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let rawRuntime = (url.queryItems ?? []).first(where: { $0.name == "runtime" })?.value
        let normalizedRuntime: String
        if let rawRuntime, !rawRuntime.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            normalizedRuntime = CodexAppServerSessionRuntime.normalizedRuntimeProvider(rawRuntime)
        } else {
            normalizedRuntime = "codex"
        }

        // Codex 未协商 A2UI 时省略能力头以保持旧网关向后兼容；协商开启后同时声明 HTML 与 A2UI。
        // Claude / Antigravity 仅在协商开启 A2UI 时建立绑定并只声明 `a2ui_artifact_v1`。
        guard Self.a2uiRuntimeProviders.contains(normalizedRuntime) else { return nil }
        if normalizedRuntime == "codex" {
            self.capabilitiesHeader = allowsA2UI
                ? "\(CodexHTMLAccess.htmlCapability), \(CodexHTMLAccess.a2uiCapability)"
                : nil
        } else {
            guard allowsA2UI else { return nil }
            self.capabilitiesHeader = CodexHTMLAccess.a2uiCapability
        }

        self.allowsA2UI = allowsA2UI
        self.runtimeProvider = normalizedRuntime
        var generator = SystemRandomNumberGenerator()
        binding = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator)) }.joined()
    }

    @discardableResult
    mutating func record(_ frame: CodexInboundFrame, method: String? = nil, now: Date = Date()) -> [A2UIArtifactDescriptor] {
        var grantedA2UI: [A2UIArtifactDescriptor] = []
        for block in frame.blocks {
            guard (0..<12).contains(block.anchor),
                  [block.artifactId, block.blockId].allSatisfy({ id in
                      id.utf8.count == 32 && id.allSatisfy { $0.isASCII && $0.isHexDigit }
                  }),
                  [block.threadId, block.turnId, block.itemId].allSatisfy({ (1...256).contains($0.utf8.count) }),
                  let item = HTMLArtifact.Item(turnID: block.turnId, itemID: block.itemId) else { continue }

            switch block.kind {
            case "html":
                guard runtimeProvider == "codex", block.matches(frame.message, method: method) else { continue }
                let key = Key(sessionID: block.threadId, item: item, blockID: block.blockId)
                entries.removeAll { $0.0 == key }
                entries.append((key, block.artifactId))
                if entries.count > 256 { entries.removeFirst() }

            case "a2ui":
                guard allowsA2UI,
                      let relativePath = block.relativePath,
                      A2UIArtifactPathValidator.isValidRelativePath(relativePath),
                      block.matchesA2UI(frame.message, method: method) else { continue }
                let key = Key(sessionID: block.threadId, item: item, blockID: block.blockId)
                let descriptor = A2UIArtifactDescriptor(
                    sessionID: block.threadId,
                    item: item,
                    blockID: block.blockId,
                    anchor: block.anchor,
                    relativePath: relativePath
                )
                a2uiEntries.removeAll { $0.0 == key }
                a2uiEntries.append((key, A2UIEntry(artifactID: block.artifactId, descriptor: descriptor, grantedAt: now)))
                if a2uiEntries.count > 256 { a2uiEntries.removeFirst() }
                grantedA2UI.append(descriptor)

            default:
                continue
            }
        }
        return grantedA2UI
    }

    func access(sessionID: SessionID, item: HTMLArtifact.Item, blockID: String) -> CodexHTMLAccess? {
        let key = Key(sessionID: sessionID, item: item, blockID: blockID)
        guard let id = entries.last(where: { $0.0 == key })?.1 else { return nil }
        return CodexHTMLAccess(binding: binding, artifactID: id)
    }

    func a2uiAccess(sessionID: SessionID, item: HTMLArtifact.Item, blockID: String) -> CodexHTMLAccess? {
        a2uiAccessRecord(sessionID: sessionID, item: item, blockID: blockID)?.access
    }

    func a2uiAccessRecord(sessionID: SessionID, item: HTMLArtifact.Item, blockID: String) -> A2UIAccessRecord? {
        guard allowsA2UI else { return nil }
        let key = Key(sessionID: sessionID, item: item, blockID: blockID)
        guard let entry = a2uiEntries.last(where: { $0.0 == key })?.1 else { return nil }
        return A2UIAccessRecord(
            access: CodexHTMLAccess(binding: binding, artifactID: entry.artifactID),
            grantedAt: entry.grantedAt
        )
    }

    /// CAS 驱逐：仅当目录里仍是已确认失效的旧 `artifactID` 时才删除，绝不误删期间并发到达的新授权。
    @discardableResult
    mutating func evictA2UIAccess(
        sessionID: SessionID,
        item: HTMLArtifact.Item,
        blockID: String,
        matchingArtifactID artifactID: String
    ) -> Bool {
        let key = Key(sessionID: sessionID, item: item, blockID: blockID)
        let before = a2uiEntries.count
        a2uiEntries.removeAll { $0.0 == key && $0.1.artifactID == artifactID }
        return a2uiEntries.count != before
    }

    @discardableResult
    mutating func revokeA2UITurn(sessionID: SessionID, turnID: TurnID) -> Bool {
        let before = a2uiEntries.count
        a2uiEntries.removeAll { $0.0.sessionID == sessionID && $0.0.item.turnID == turnID }
        return a2uiEntries.count != before
    }

    @discardableResult
    mutating func clearA2UI() -> Bool {
        guard !a2uiEntries.isEmpty else { return false }
        a2uiEntries.removeAll()
        return true
    }
}

extension CodexAppServerSessionRuntime {
    func readHTMLVisualization(
        sessionID: SessionID, item: HTMLArtifact.Item, blockID: String
    ) async throws -> HTMLPreviewDocument {
        try checkConnectionLifetime()
        guard runtimeProvider == "codex" else { throw HTMLPreviewFailure.unavailable }
        let active = try await ensureConnection()
        return try await active.withArtifactReadSlot {
            try await self.readHTMLVisualization(on: active, sessionID: sessionID, item: item, blockID: blockID)
        }
    }

    private func readHTMLVisualization(
        on active: CodexAppServerConnection, sessionID: SessionID, item: HTMLArtifact.Item, blockID: String
    ) async throws -> HTMLPreviewDocument {
        var access = await active.htmlAccess(sessionID: sessionID, item: item, blockID: blockID)
        for attempt in 0...1 {
            try checkConnectionLifetime()
            guard connection === active else { throw HTMLPreviewFailure.unavailable }
            if let current = access {
                let document = try await htmlReader.read(endpoint: endpoint, token: token, access: current)
                try checkConnectionLifetime()
                guard connection === active,
                      await active.htmlAccess(sessionID: sessionID, item: item, blockID: blockID)?.binding == current.binding
                else { throw HTMLPreviewFailure.unavailable }
                if let document { return document }
            }
            // Only absence / expiry is retryable. Re-read the requested turn on this socket,
            // never a raw path, another session, or a replacement connection.
            guard attempt == 0 else { break }
            let config = try await ensureConfig()
            guard connection === active, runtimeSupportsMethod("thread/items/list", in: config) else { break }
            let builder = CodexAppServerRequestBuilder(allowlistedProjects: config.projects)
            let result = try await active.send(builder.threadItemsList(
                threadID: sessionID, turnID: item.turnID, limit: 250, sortDirection: "desc"
            ))
            guard let page = result?.objectValue,
                  try Self.validatedHistoryItemPage(page, turnID: item.turnID).items.contains(where: {
                      $0["id"]?.stringValue == item.itemID && $0["type"]?.stringValue == "agentMessage"
                  }) else { break }
            let refreshed = await active.htmlAccess(sessionID: sessionID, item: item, blockID: blockID)
            guard let refreshed, refreshed != access else { break }
            access = refreshed
        }
        throw HTMLPreviewFailure.unavailable
    }
}

struct CodexHTMLReader {
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    var configuration: URLSessionConfiguration = .ephemeral

    /// A 404 can indicate an expired reference. Other errors must not trigger automatic replays.
    func read(endpoint: String, token: String, access: CodexHTMLAccess) async throws -> HTMLPreviewDocument? {
        let base = try EndpointTransportPolicy.validatedURL(endpoint)
        guard let url = URL(string: "/api/artifacts/read", relativeTo: base)?.absoluteURL else {
            throw HTMLPreviewFailure.unavailable
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(access.binding, forHTTPHeaderField: CodexHTMLAccess.header)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        MimiProtocolContract.applyClientHeaders(to: &request)
        request.httpBody = try JSONEncoder().encode(["artifactId": access.artifactID])
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var (stream, response) = try await session.bytes(for: request, delegate: NoRedirects())
        // A previous preview may still be releasing its slot. Retry only the same
        // bound reference once. A busy gateway must not cause a history replay.
        if let busy = response as? HTTPURLResponse, busy.url == url, busy.statusCode == 429 {
            stream.task.cancel()
            try await Task.sleep(for: .seconds(1))
            (stream, response) = try await session.bytes(for: request, delegate: NoRedirects())
        }
        guard let http = response as? HTTPURLResponse, http.url == url else { throw HTMLPreviewFailure.unavailable }
        if http.statusCode == 404 { return nil }
        if http.statusCode == 413 {
            // Older hosts enforce 1 MiB and do not report their limit.
            let limit = http.value(forHTTPHeaderField: "X-Mimi-Artifact-Max-Bytes")
            throw limit == String(HTMLPreviewDocument.maximumSize)
                ? HTMLPreviewFailure.tooLarge : HTMLPreviewFailure.hostSizeLimit
        }
        guard http.statusCode == 200, http.mimeType == "application/octet-stream",
              let version = http.value(forHTTPHeaderField: "X-Mimi-Content-Version") else {
            throw HTMLPreviewFailure.unavailable
        }
        guard http.expectedContentLength <= HTMLPreviewDocument.maximumSize else { throw HTMLPreviewFailure.tooLarge }
        var data = Data(capacity: Int(max(0, http.expectedContentLength)))
        for try await byte in stream {
            if data.count >= HTMLPreviewDocument.maximumSize { throw HTMLPreviewFailure.tooLarge }
            data.append(byte)
        }
        if http.expectedContentLength >= 0, http.value(forHTTPHeaderField: "Content-Encoding") == nil,
           data.count != http.expectedContentLength { throw HTMLPreviewFailure.invalid }
        let document = try HTMLPreviewDocument(bytes: data)
        guard document.version == version else { throw HTMLPreviewFailure.invalid }
        return document
    }
}
