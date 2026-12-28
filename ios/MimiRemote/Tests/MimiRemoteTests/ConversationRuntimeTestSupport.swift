import XCTest
import Combine
import Security
import SwiftUI
import UIKit
import SnapshotTesting
@testable import MimiRemote

extension XCTestCase {
    /// 为普通单元/UI 测试提供与 App 运行态完全隔离的 AppStore。
    ///
    /// 生产 AppStore 默认读取 UserDefaults.standard 和系统 Keychain；测试不能依赖
    /// 这些跨测试、跨工作区的持久状态。每次调用都创建新的 suite 和内存 Keychain，
    /// 并通过 XCTest teardown 删除 suite，避免测试结束后留下测试专属持久域。
    @MainActor
    func makeIsolatedAppStore() -> AppStore {
        let suiteName = "MimiRemoteTests.AppStore.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            fatalError("无法创建隔离测试 UserDefaults suite: \(suiteName)")
        }
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        return AppStore(
            defaults: defaults,
            tokenStore: TokenStore(keychain: TestKeychainOperations())
        )
    }

    /// 完整拉取首屏 Turn 的 Item 分页，供仍需验证完整历史投影的测试使用。
    func fullyLoadedHistoryMessages(
        from page: HistoryMessagesPage,
        sessionID: SessionID,
        client: CodexAppServerSessionAPIClient
    ) async throws -> [CodexHistoryMessage] {
        var messages = page.messages
        var indexByID = Dictionary(uniqueKeysWithValues: messages.enumerated().map { ($1.id, $0) })

        for initialContinuation in page.itemContinuations {
            var continuation: HistoryTurnItemsContinuation? = initialContinuation
            while let current = continuation {
                let itemPage = try await client.historyTurnItemsPage(
                    sessionID: sessionID,
                    continuation: current
                )
                for message in itemPage.messages {
                    if let index = indexByID[message.id] {
                        messages[index] = message
                    } else {
                        indexByID[message.id] = messages.count
                        messages.append(message)
                    }
                }
                continuation = itemPage.continuation
            }
        }

        return messages.enumerated().sorted { lhs, rhs in
            switch (lhs.element.timelineOrdinal, rhs.element.timelineOrdinal) {
            case let (left?, right?) where left != right:
                return left < right
            default:
                return lhs.offset < rhs.offset
            }
        }.map(\.element)
    }
}

// 直连 app-server、连接档案与通用 fixture 支持。
// 冷启动重试用的客户端：前 N 次 projects() 抛错模拟隧道未就绪，之后成功返回。
final class CredentialRejectingBootstrapClient: SessionStoreAPIClient {
    private let status: Int
    private let credentialFingerprint: String?
    private(set) var projectsCallCount = 0

    init(status: Int, credentialFingerprint: String? = nil) {
        self.status = status
        self.credentialFingerprint = credentialFingerprint
    }

    func projects() async throws -> [AgentProject] {
        projectsCallCount += 1
        throw AgentAPIError.credentialsInvalid(
            status: status,
            credentialFingerprint: credentialFingerprint
        )
    }

    func sessions(projectID: String?, cursor: String?, limit: Int?) async throws -> [AgentSession] {
        throw MockError.unimplemented
    }

    func session(id: String, afterSeq: EventSequence?) async throws -> SessionResponse {
        throw MockError.unimplemented
    }

    func createSession(_ payload: CreateSessionRequest) async throws -> CreateSessionResponse {
        throw MockError.unimplemented
    }

    func stopSession(id: String) async throws {
        throw MockError.unimplemented
    }

    func messages(sessionID: String, before: String?, limit: Int?) async throws -> [CodexHistoryMessage] {
        []
    }
}

final class FlakyBootstrapClient: SessionStoreAPIClient {
    private let failuresBeforeSuccess: Int
    private let sessionFailuresBeforeSuccess: Int
    private let projectsResult: [AgentProject]
    private let sessionsResult: [AgentSession]
    private(set) var projectsCallCount = 0
    private(set) var sessionsCallCount = 0

    init(
        failuresBeforeSuccess: Int,
        sessionFailuresBeforeSuccess: Int = 0,
        projects: [AgentProject],
        sessions: [AgentSession]
    ) {
        self.failuresBeforeSuccess = failuresBeforeSuccess
        self.sessionFailuresBeforeSuccess = sessionFailuresBeforeSuccess
        self.projectsResult = projects
        self.sessionsResult = sessions
    }

    func projects() async throws -> [AgentProject] {
        projectsCallCount += 1
        if projectsCallCount <= failuresBeforeSuccess {
            throw AgentAPIError.server(status: 503, message: "tunnel not ready")
        }
        return projectsResult
    }

    func sessions(projectID: String?, cursor: String?, limit: Int?) async throws -> [AgentSession] {
        sessionsCallCount += 1
        if sessionsCallCount <= sessionFailuresBeforeSuccess {
            // 模拟 agentd HTTP 已就绪、但 app-server gateway 上游还没接受连接的冷启动窗口。
            throw CodexAppServerSessionRuntimeError.gatewayUnavailable
        }
        return sessionsResult
    }

    func session(id: String, afterSeq: EventSequence?) async throws -> SessionResponse {
        throw MockError.unimplemented
    }

    func createSession(_ payload: CreateSessionRequest) async throws -> CreateSessionResponse {
        throw MockError.unimplemented
    }

    func stopSession(id: String) async throws {
        throw MockError.unimplemented
    }

    func messages(sessionID: String, before: String?, limit: Int?) async throws -> [CodexHistoryMessage] {
        []
    }
}

enum MockError: Error {
    case unimplemented
    case timeout
}

enum FakeCodexAppServerTransportError: LocalizedError {
    case receiveFailed

    var errorDescription: String? {
        "fake app-server receive failed"
    }
}

final class CredentialRejectingCodexAppServerTransport: CodexAppServerTransport {
    private let status: Int

    init(status: Int) {
        self.status = status
    }

    func connect(url: URL, token: String) async throws {
        throw AgentAPIError.credentialsInvalid(status: status)
    }

    func send(_ text: String) async throws {
        throw AgentAPIError.credentialsInvalid(status: status)
    }

    func receive() async throws -> String? {
        throw AgentAPIError.credentialsInvalid(status: status)
    }

    func close() async {}
}

final class FakeCodexAppServerTransport: CodexAppServerTransport {
    private let sentStore = FakeCodexAppServerSentStore()
    private let lifecycleStore = FakeCodexAppServerLifecycleStore()
    private let historyItemsStore = FakeCodexHistoryItemsStore()
    private var receiveContinuation: AsyncThrowingStream<String, Error>.Continuation?
    private var receiveIterator: AsyncThrowingStream<String, Error>.Iterator

    init() {
        var continuation: AsyncThrowingStream<String, Error>.Continuation?
        let stream = AsyncThrowingStream<String, Error> {
            continuation = $0
        }
        self.receiveContinuation = continuation
        self.receiveIterator = stream.makeAsyncIterator()
    }

    func connect(url: URL, token: String) async throws {}

    func send(_ text: String) async throws {
        await sentStore.append(text)
        guard let request = try? decodeAppServerRequest(text),
              let params = request.params?.objectValue else {
            return
        }
        if request.method == "thread/turns/list",
           params["cursor"] == nil,
           let threadID = params["threadId"]?.stringValue,
           let turns = historyItemsStore.turns(threadID: threadID) {
            let response = CodexAppServerResponse(
                id: request.id,
                result: .object(["data": .array(turns), "nextCursor": .null]),
                error: nil
            )
            if let data = try? JSONEncoder().encode(response) {
                receiveContinuation?.yield(String(decoding: data, as: UTF8.self))
            }
            return
        }
        guard request.method == "thread/items/list",
              let turnID = params["turnId"]?.stringValue,
              let items = historyItemsStore.items(turnID: turnID) else { return }
        let entries = items.map { item in
            CodexAppServerJSONValue.object(["turnId": .string(turnID), "item": item])
        }
        let response = CodexAppServerResponse(
            id: request.id,
            result: .object(["data": .array(entries), "nextCursor": .null]),
            error: nil
        )
        if let data = try? JSONEncoder().encode(response) {
            receiveContinuation?.yield(String(decoding: data, as: UTF8.self))
        }
    }

    func receive() async throws -> String? {
        try await receiveIterator.next()
    }

    func close() async {
        await lifecycleStore.recordClose()
        receiveContinuation?.finish()
    }

    func enqueue(_ text: String) {
        if let data = text.data(using: .utf8),
           let response = try? JSONDecoder().decode(CodexAppServerResponse.self, from: data),
           let result = response.result {
            registerEmbeddedHistoryItems(in: result)
        }
        receiveContinuation?.yield(text)
    }

    func failReceive(_ error: Error = FakeCodexAppServerTransportError.receiveFailed) {
        receiveContinuation?.finish(throwing: error)
    }

    func sentMessages() async -> [String] {
        await sentStore.snapshot()
    }

    func closeCallCount() async -> Int {
        await lifecycleStore.closeCallCount
    }

    func registerHistoryItems(turnID: TurnID, items: [CodexAppServerJSONValue]) {
        historyItemsStore.register(turnID: turnID, items: items)
    }

    func clearHistoryItems(turnID: TurnID) {
        historyItemsStore.remove(turnID: turnID)
    }

    private func registerEmbeddedHistoryItems(in result: CodexAppServerJSONValue) {
        let resultObject = result.objectValue
        let thread = resultObject?["thread"]?.objectValue
        let turns = resultObject?["data"]?.arrayValue ?? thread?["turns"]?.arrayValue ?? []
        if let threadID = thread?["id"]?.stringValue, !turns.isEmpty {
            historyItemsStore.register(threadID: threadID, turns: turns)
        }
        for turn in turns {
            guard let object = turn.objectValue,
                  let turnID = object["id"]?.stringValue,
                  let items = object["items"]?.arrayValue else {
                continue
            }
            historyItemsStore.register(turnID: turnID, items: items)
        }
    }
}

private final class FakeCodexHistoryItemsStore: @unchecked Sendable {
    private let lock = NSLock()
    private var itemsByTurnID: [TurnID: [CodexAppServerJSONValue]] = [:]
    private var turnsByThreadID: [SessionID: [CodexAppServerJSONValue]] = [:]

    func register(turnID: TurnID, items: [CodexAppServerJSONValue]) {
        lock.lock()
        itemsByTurnID[turnID] = items
        lock.unlock()
    }

    func items(turnID: TurnID) -> [CodexAppServerJSONValue]? {
        lock.lock()
        defer { lock.unlock() }
        return itemsByTurnID[turnID]
    }

    func remove(turnID: TurnID) {
        lock.lock()
        itemsByTurnID.removeValue(forKey: turnID)
        lock.unlock()
    }

    func register(threadID: SessionID, turns: [CodexAppServerJSONValue]) {
        lock.lock()
        turnsByThreadID[threadID] = turns.map { turn in
            guard var object = turn.objectValue else { return turn }
            object.removeValue(forKey: "items")
            object["itemsView"] = .string("notLoaded")
            return .object(object)
        }
        lock.unlock()
    }

    func turns(threadID: SessionID) -> [CodexAppServerJSONValue]? {
        lock.lock()
        defer { lock.unlock() }
        return turnsByThreadID[threadID]
    }
}

final class FakeCodexAppServerTransportPool {
    private let lock = NSLock()
    private var transports: [FakeCodexAppServerTransport] = []

    func make() -> CodexAppServerTransport {
        let transport = FakeCodexAppServerTransport()
        lock.lock()
        transports.append(transport)
        lock.unlock()
        return transport
    }

    func transport(at index: Int) -> FakeCodexAppServerTransport? {
        lock.lock()
        defer {
            lock.unlock()
        }
        guard transports.indices.contains(index) else {
            return nil
        }
        return transports[index]
    }
}

final class SequencedDirectConfigProvider {
    private let lock = NSLock()
    private let configs: [CodexAppServerConfigResponse]
    private var index = 0

    init(_ configs: [CodexAppServerConfigResponse]) {
        self.configs = configs
    }

    var callCount: Int {
        lock.lock()
        defer {
            lock.unlock()
        }
        return index
    }

    func next() async throws -> CodexAppServerConfigResponse {
        takeNext()
    }

    private func takeNext() -> CodexAppServerConfigResponse {
        lock.lock()
        defer {
            lock.unlock()
        }
        let config = configs[min(index, max(0, configs.count - 1))]
        index += 1
        return config
    }
}

actor FakeCodexAppServerSentStore {
    private var messages: [String] = []

    func append(_ text: String) {
        messages.append(text)
    }

    func snapshot() -> [String] {
        messages
    }
}

actor FakeCodexAppServerLifecycleStore {
    private(set) var closeCallCount = 0

    func recordClose() {
        closeCallCount += 1
    }
}

func waitForFakeAppServerTransport(
    in pool: FakeCodexAppServerTransportPool,
    index: Int,
    file: StaticString = #filePath,
    line: UInt = #line
) async throws -> FakeCodexAppServerTransport {
    for _ in 0..<200 {
        if let transport = pool.transport(at: index) {
            return transport
        }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTFail("Timed out waiting for app-server transport \(index)", file: file, line: line)
    throw MockError.unimplemented
}

func waitForFakeAppServerMessages(
    _ transport: FakeCodexAppServerTransport,
    count: Int,
    file: StaticString = #filePath,
    line: UInt = #line
) async throws -> [String] {
    for _ in 0..<200 {
        let messages = await transport.sentMessages()
        if messages.count >= count {
            return messages
        }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTFail("Timed out waiting for \(count) app-server messages", file: file, line: line)
    return await transport.sentMessages()
}

/// 直连夹具在 refreshAll 后也会立即补会话库。先完整响应它，后续发送断言仍按精确位置检查。
/// 单 Runtime API 适配器沿用协议默认实现，三个渠道的全局查询均落到同一 Codex transport。
@MainActor
func finishDirectInitialSessionLibraryRefresh(
    store: SessionStore,
    transport: FakeCodexAppServerTransport,
    after startIndex: Int,
    result: String = #"{"data":[],"nextCursor":null}"#,
    responseIsEmpty: Bool = true,
    file: StaticString = #filePath,
    line: UInt = #line
) async throws -> Int {
    let pagesPerRuntime = responseIsEmpty ? 2 : 1
    let requestCount = RuntimeFeatureSupport.runtimeProviders.count * pagesPerRuntime
    for offset in 0..<requestCount {
        let messages = try await waitForFakeAppServerMessages(transport, count: startIndex + offset + 1, file: file, line: line)
        let request = try decodeAppServerRequest(messages[startIndex + offset])
        XCTAssertEqual(request.method, "thread/list", file: file, line: line)
        XCTAssertNil(request.params?.objectValue?["cwd"], file: file, line: line)
        XCTAssertEqual(request.params?.objectValue?["limit"]?.intValue, 50, file: file, line: line)
        XCTAssertEqual(request.params?.objectValue?["useStateDbOnly"]?.boolValue,
                       offset % pagesPerRuntime == 0, file: file, line: line)
        transportResponse(transport, id: request.id, result: result)
    }
    if let job = store.sessionLibraryIndexRefreshJob { await job.task.value }
    let messageCount = await transport.sentMessages().count
    XCTAssertEqual(messageCount, startIndex + requestCount, file: file, line: line)
    return requestCount
}

func waitForFakeAppServerRequest(
    _ transport: FakeCodexAppServerTransport,
    method: String,
    after startIndex: Int = 0,
    file: StaticString = #filePath,
    line: UInt = #line
) async throws -> CodexAppServerRequest {
    // 轮询预算从 2s 放宽到 4s：CI 负载下 fake transport 的请求投递偶发超时，
    // 与产品逻辑无关。
    for _ in 0..<400 {
        let messages = await transport.sentMessages()
        if startIndex < messages.count {
            for text in messages[startIndex...] {
                guard let request = try? decodeAppServerRequest(text) else {
                    continue
                }
                if request.method == method {
                    return request
                }
            }
        }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTFail("Timed out waiting for app-server request \(method)", file: file, line: line)
    throw MockError.unimplemented
}

func assertInitializeEnablesExperimentalAPI(
    _ initialize: CodexAppServerRequest,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    XCTAssertEqual(initialize.method, "initialize", file: file, line: line)
    let params = initialize.params?.objectValue
    let capabilities = params?["capabilities"]?.objectValue
    // collaborationMode 是 app-server 的 experimental turn/start 字段；
    // 初始化时必须声明 experimentalApi，否则计划模式会被真实服务端拒绝或降级。
    XCTAssertEqual(capabilities?["experimentalApi"]?.boolValue, true, file: file, line: line)
    XCTAssertEqual(capabilities?["mimiDynamicTaskToolsV1"]?.boolValue, true, file: file, line: line)
    XCTAssertEqual(capabilities?["requestAttestation"]?.boolValue, false, file: file, line: line)
}

func waitForFakeAppServerResponse(
    _ transport: FakeCodexAppServerTransport,
    id: CodexAppServerRequestID,
    file: StaticString = #filePath,
    line: UInt = #line
) async throws -> CodexAppServerResponse {
    for _ in 0..<200 {
        let messages = await transport.sentMessages()
        for text in messages {
            guard
                let response = try? AgentAPIClient.decoder.decode(
                    CodexAppServerResponse.self,
                    from: Data(text.utf8)
                ),
                response.id == id,
                response.result != nil || response.error != nil
            else {
                continue
            }
            return response
        }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTFail("Timed out waiting for app-server response \(id)", file: file, line: line)
    throw MockError.unimplemented
}

func connectFakeAppServer(
    _ connection: CodexAppServerConnection,
    transport: FakeCodexAppServerTransport
) async throws {
    let connectTask = Task {
        try await connection.connect(url: try XCTUnwrap(URL(string: "ws://127.0.0.1:7777/api/app-server/ws")), token: "test-token")
    }
    let initializeMessages = try await waitForFakeAppServerMessages(transport, count: 1)
    let initialize = try decodeAppServerRequest(initializeMessages[0])
    assertInitializeEnablesExperimentalAPI(initialize)
    transport.enqueue(#"{"id":\#(try jsonFragment(for: initialize.id)),"result":{"userAgent":"fake-codex","platformFamily":"macos"}}"#)
    try await connectTask.value

    let connectedMessages = try await waitForFakeAppServerMessages(transport, count: 2)
    let initialized = try AgentAPIClient.decoder.decode(
        CodexAppServerNotification.self,
        from: Data(connectedMessages[1].utf8)
    )
    XCTAssertEqual(initialized.method, "initialized")
}

func waitForRuntimeConnectionToBecomeUnavailable(
    _ runtime: CodexAppServerSessionRuntime,
    file: StaticString = #filePath,
    line: UInt = #line
) async throws {
    for _ in 0..<200 {
        let ready = await runtime.hasReadyConnectionForTesting()
        if !ready {
            return
        }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTFail("Timed out waiting for app-server runtime connection to become unavailable", file: file, line: line)
}

func waitForThreadSearchQueries(
    _ gate: ThreadSearchResponseGate,
    count: Int,
    file: StaticString = #filePath,
    line: UInt = #line
) async throws {
    for _ in 0..<100 {
        if gate.queries.count >= count {
            return
        }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTFail("Timed out waiting for \(count) thread/search requests", file: file, line: line)
}

func makeDirectAppServerConfig(
    project: AgentProject,
    gatewayAvailable: Bool = true,
    allowedMethods: [String]? = nil,
    transport: String = "ws",
    channels: [CodexAppServerChannelMetadata] = []
) -> CodexAppServerConfigResponse {
    let defaultAllowedMethods = [
        "initialize", "initialized", "thread/list", "thread/start", "thread/read",
        "thread/turns/list", "thread/items/list", "turn/start", "turn/interrupt"
    ]
    var resolvedAllowedMethods = allowedMethods ?? defaultAllowedMethods
    if resolvedAllowedMethods.contains("thread/turns/list"),
       !resolvedAllowedMethods.contains("thread/items/list") {
        resolvedAllowedMethods.append("thread/items/list")
    }
    return CodexAppServerConfigResponse(
        gatewayWSURL: gatewayAvailable ? "ws://127.0.0.1:7777/api/app-server/ws" : "",
        runtime: CodexAppServerRuntimeMetadata(
            type: "codex_app_server",
            transport: transport,
            managed: true,
            gatewayAvailable: gatewayAvailable,
        upstreamConfigured: gatewayAvailable,
        running: gatewayAvailable,
        initialized: false,
        pendingRequests: 0
        ),
        channels: channels,
        projects: [project],
        policy: CodexAppServerPolicyMetadata(
            allowedMethods: resolvedAllowedMethods,
            projectsSource: "agentd_allowlist"
        )
    )
}

/// 默认方法集对应 #411 之前的 agentd：Claude 渠道没有 thread/items/list。
/// 新 agentd 会声明该方法，测试用 `methods:` 覆盖。
func makeClaudeChannelMetadata(
    methods: [String]? = nil,
    id: String = "claude",
    runtimeID: String? = "claude"
) -> CodexAppServerChannelMetadata {
    CodexAppServerChannelMetadata(
        id: id,
        runtimeID: runtimeID,
        title: "Claude Code",
        provider: "anthropic",
        type: "claude_code_bridge",
        protocolName: "app_server_jsonrpc_stdio_v1",
        gatewayWSURL: "ws://127.0.0.1:7777/api/app-server/ws?runtime=claude",
        gatewayAvailable: true,
        managed: false,
        experimental: true,
        lifecycle: "per_connection",
        bridge: nil,
        // 顶层 policy.allowed_methods 里的 thread/items/list 对 Claude 渠道不作数，
        // 只看这里声明了什么。
        methods: methods ?? [
            "initialize", "initialized", "thread/list", "thread/start", "thread/resume",
            "thread/read", "thread/turns/list", "turn/start", "turn/steer", "turn/interrupt",
            "model/list", "account/rateLimits/read"
        ],
        capabilities: ["history": true, "streaming": true]
    )
}

/// 新 agentd 会在 Codex 启用时显式发布该 channel。只要 `channels` 非空，
/// 测试夹具就必须按真实配置列出 Codex，不再借顶层旧字段暗示它存在。
func makeCodexChannelMetadata() -> CodexAppServerChannelMetadata {
    CodexAppServerChannelMetadata(
        id: "codex",
        runtimeID: "codex",
        title: "Codex",
        provider: "openai",
        type: "codex_app_server",
        protocolName: "app_server_jsonrpc_ws",
        enabled: true,
        gatewayWSURL: "ws://127.0.0.1:7777/api/app-server/ws",
        gatewayAvailable: true,
        managed: false,
        experimental: nil,
        lifecycle: "shared_ssh",
        bridge: nil,
        methods: nil,
        capabilities: nil
    )
}

func appServerThreadListResult(_ rows: [String], nextCursor: String?) -> String {
    let encodedCursor = nextCursor.map { #","nextCursor":"\#($0)""# } ?? #","nextCursor":null"#
    return #"{"data":[\#(rows.joined(separator: ","))]\#(encodedCursor)}"#
}

func appServerThreadJSON(
    id: String,
    cwd: String,
    source: String,
    updatedAt: Int,
    statusType: String = "idle"
) -> String {
    """
    {"id":"\(id)","sessionId":"\(id)","preview":"\(id)","ephemeral":false,"modelProvider":"openai","createdAt":\(updatedAt - 10),"updatedAt":\(updatedAt),"status":{"type":"\(statusType)"},"path":null,"cwd":"\(cwd)","cliVersion":"0.0.0","source":"\(source)","threadSource":"user","name":"\(id)","turns":[]}
    """
}

func decodeAppServerRequest(_ text: String) throws -> CodexAppServerRequest {
    try AgentAPIClient.decoder.decode(CodexAppServerRequest.self, from: Data(text.utf8))
}

func decodeAppServerNotification(_ text: String) throws -> CodexAppServerNotification {
    try AgentAPIClient.decoder.decode(CodexAppServerNotification.self, from: Data(text.utf8))
}

func loadDirectAppServerEventStreamFixture(
    named fixtureName: String,
    file: StaticString = #filePath,
    line: UInt = #line
) throws -> [AgentEvent] {
    // 实体机无法访问 Mac 的源码绝对路径，因此优先读取测试 Bundle；
    // 源码路径仅作为本地旧工程的兼容回退，避免设备回归产生假失败。
    let fixturePath = URL(fileURLWithPath: fixtureName)
    let bundledFixtureURL = Bundle(for: ConversationDataFlowTests.self).url(
        forResource: fixturePath.deletingPathExtension().lastPathComponent,
        withExtension: fixturePath.pathExtension
    )
    let testFileURL = URL(fileURLWithPath: String(describing: file))
    let sourceFixtureURL = testFileURL
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures")
        .appendingPathComponent(fixtureName)
    let fixtureURL = bundledFixtureURL ?? sourceFixtureURL
    let content = try String(contentsOf: fixtureURL, encoding: .utf8)
    var projector = CodexAppServerEventProjector()
    var events: [AgentEvent] = []

    for (index, rawLine) in content.split(whereSeparator: \.isNewline).enumerated() {
        let lineText = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lineText.isEmpty else {
            continue
        }
        let message = try AgentAPIClient.decoder.decode(CodexAppServerMessage.self, from: Data(lineText.utf8))
        let event: AgentEvent?
        switch message {
        case .notification(let notification):
            event = projector.project(notification)
        case .serverRequest(let request):
            event = projector.project(request)
        case .response:
            event = nil
        }
        guard let event else {
            XCTFail("fixture 第 \(index + 1) 行无法投影为 AgentEvent: \(lineText)", file: file, line: line)
            throw MockError.unimplemented
        }
        events.append(event)
    }

    return events
}

func jsonFragment(for id: CodexAppServerRequestID) throws -> String {
    let data = try JSONEncoder().encode(id)
    return String(decoding: data, as: UTF8.self)
}

func transportResponse(_ transport: FakeCodexAppServerTransport, id: CodexAppServerRequestID, result: String) {
    if let value = try? AgentAPIClient.decoder.decode(CodexAppServerJSONValue.self, from: Data(result.utf8)) {
        for turn in value.objectValue?["data"]?.arrayValue?.compactMap(\.objectValue) ?? [] {
            guard let turnID = turn["id"]?.stringValue,
                  let items = turn["items"]?.arrayValue else { continue }
            transport.registerHistoryItems(turnID: turnID, items: items)
        }
    }
    let encodedID = (try? jsonFragment(for: id)) ?? "null"
    transport.enqueue(#"{"id":\#(encodedID),"result":\#(result)}"#)
}

func transportErrorResponse(_ transport: FakeCodexAppServerTransport, id: CodexAppServerRequestID, code: Int, message: String) {
    let encodedID = (try? jsonFragment(for: id)) ?? "null"
    let encodedMessage = (try? String(decoding: JSONEncoder().encode(message), as: UTF8.self)) ?? #""app-server error""#
    transport.enqueue(#"{"id":\#(encodedID),"error":{"code":\#(code),"message":\#(encodedMessage)}}"#)
}

func historyPolicyError(
    reason: String,
    retryAfterMs: Int? = nil,
    responseBytes: Int? = nil,
    maxResponseBytes: Int? = nil,
    method: String = "thread/turns/list",
    itemsView: String? = nil
) -> Error {
    let resolvedItemsView = itemsView ?? (reason == "history_response_too_large" ? "full" : "summary")
    var data: [String: CodexAppServerJSONValue] = [
        "reason": .string(reason),
        "method": .string(method),
        "threadId": .string("codex_history_policy_test"),
        "itemsView": .string(resolvedItemsView)
    ]
    if let retryAfterMs {
        data["retryAfterMs"] = .int(Int64(retryAfterMs))
        data["retryAfterSeconds"] = .int(Int64(max(1, (retryAfterMs + 999) / 1_000)))
    }
    if let responseBytes {
        data["responseBytes"] = .int(Int64(responseBytes))
    }
    if let maxResponseBytes {
        data["maxResponseBytes"] = .int(Int64(maxResponseBytes))
    }
    let message: String
    switch reason {
    case "history_response_too_large":
        message = "\(method) history response 过大，gateway 已阻断；请降低 limit/itemsView 或改用分页读取"
    default:
        message = "\(method) 同一 thread/method 正在临时限流，请稍后重试或降低 limit/itemsView"
    }
    return CodexAppServerConnectionError.appServer(CodexAppServerError(
        code: -32080,
        message: message,
        data: .object(data)
    ))
}

func sessionListPolicyError(retryAfterMs: Int) -> Error {
    CodexAppServerConnectionError.appServer(CodexAppServerError(
        code: -32080,
        message: "thread/list 同一 thread/method 正在临时限流，请稍后重试或降低 limit/itemsView（itemsView=list）",
        data: .object([
            "reason": .string("history_budget_limited"),
            "method": .string("thread/list"),
            "itemsView": .string("list"),
            "retryAfterMs": .int(Int64(retryAfterMs)),
            "retryAfterSeconds": .int(Int64(max(1, (retryAfterMs + 999) / 1_000)))
        ])
    ))
}

struct ConnectedProfileFixture {
    let suiteName: String
    let defaults: UserDefaults
    let appStore: AppStore
    let store: SessionStore
    let session: AgentSession
    let socket: MockWebSocketClient
}

actor PreparedConnectionGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var didStart = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            didStart = true
            let waiters = startWaiters
            startWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
    }

    func waitUntilStarted() async {
        if didStart { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

@MainActor
func makeConnectedProfileFixture(testName: String) async throws -> ConnectedProfileFixture {
    let suiteName = "ConversationDataFlowTests.ProfileState.\(testName).\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defaults.removePersistentDomain(forName: suiteName)
    let profiles = [
        ConnectionProfile(id: "mac-a", displayName: "Mac A", endpoint: "http://100.64.0.10:8787", lastSuccessfulAt: nil),
        ConnectionProfile(id: "mac-b", displayName: "Mac B", endpoint: "http://100.64.0.20:8787", lastSuccessfulAt: nil)
    ]
    defaults.set(try JSONEncoder().encode(profiles), forKey: "agentd.connectionProfiles.v1")
    defaults.set("mac-a", forKey: "agentd.activeConnectionProfileID.v1")
    defaults.set(profiles[0].endpoint, forKey: "agentd.endpoint")
    let keychain = TestKeychainOperations()
    keychain.setData(Data("token-a".utf8), account: "agentd-profile.mac-a")
    keychain.setData(Data("token-b".utf8), account: "agentd-profile.mac-b")
    let appStore = AppStore(defaults: defaults, tokenStore: TokenStore(keychain: keychain))
    appStore.connectionStatus = .connected("旧 Mac")
    let project = makeProject(id: "proj_profile_state_\(testName)")
    let session = makeSession(
        id: "sess_profile_state_\(testName)",
        projectID: project.id,
        title: "旧 Mac 会话",
        status: "running",
        source: "codex"
    )
    let client = MockSessionStoreClient(projects: [project], sessions: [session])
    var sockets: [MockWebSocketClient] = []
    let store = SessionStore(
        appStore: appStore,
        conversationStore: ConversationStore(),
        logStore: LogStore(),
        clientFactory: { client },
        webSocketFactory: {
            let socket = MockWebSocketClient()
            sockets.append(socket)
            return socket
        }
    )
    await store.refreshAll(autoAttach: false)
    store.takeOverSession(session)
    await store.selectSession(session)
    let socket = try XCTUnwrap(sockets.first)
    socket.emitStatus(.connected)
    try await waitForWebSocketStatus(.connected, store: store)
    return ConnectedProfileFixture(
        suiteName: suiteName,
        defaults: defaults,
        appStore: appStore,
        store: store,
        session: session,
        socket: socket
    )
}

func makeProject(id: String) -> AgentProject {
    AgentProject(id: id, name: id, path: "/tmp/\(id)")
}

func makeWorktreeCleanupItem(
    project: AgentProject,
    workspaceID: String,
    name: String,
    eligible: Bool,
    blockers: [WorktreeCleanupBlocker] = []
) -> WorktreeCleanupItem {
    let path = "/tmp/mimi-worktrees/\(project.id)/\(name)"
    let workspace = AgentWorkspace(
        id: workspaceID,
        name: name,
        path: path,
        rootProjectID: project.id,
        rootProjectName: project.name,
        rootProjectPath: project.path
    )
    return WorktreeCleanupItem(
        workspace: workspace,
        worktree: WorktreeDescriptor(
            path: path,
            repositoryPath: project.path,
            base: "main",
            branch: "mimi/\(name)",
            gitState: eligible ? "clean" : "dirty",
            rootProjectID: project.id,
            rootProjectName: project.name,
            rootProjectPath: project.path
        ),
        createdAt: Date(timeIntervalSince1970: 1_700_000_000),
        lastUsedAt: Date(timeIntervalSince1970: 1_700_086_400),
        eligible: eligible,
        blockers: blockers
    )
}

func makeWorktreeCleanupResponse(
    items: [WorktreeCleanupItem],
    candidatePaths: [String],
    deletedPaths: [String] = [],
    failedPath: String? = nil,
    error: String? = nil
) -> WorktreeCleanupResponse {
    WorktreeCleanupResponse(
        dryRun: deletedPaths.isEmpty && failedPath == nil && error == nil,
        planID: "wtc_test_plan",
        policy: WorktreeCleanupPolicy(
            autoDelete: false,
            candidateAfterDays: 30,
            keepLatestPerProject: 3
        ),
        generatedAt: Date(timeIntervalSince1970: 1_800_000_000),
        worktrees: items,
        candidatePaths: candidatePaths,
        deletedPaths: deletedPaths,
        failedPath: failedPath,
        error: error
    )
}

func makeChildWorkspace(id: String, name: String, root: AgentProject) -> AgentWorkspace {
    AgentWorkspace(
        id: id,
        name: name,
        path: "\(root.path)/\(name)",
        rootProjectID: root.id,
        rootProjectName: root.name,
        rootProjectPath: root.path,
        lastOpenedAt: Date(timeIntervalSince1970: 10)
    )
}

func makeRecentWorkspaceStore(workspaces: [AgentWorkspace], endpoint: String) -> RecentWorkspaceStore {
    let suiteName = "RecentWorkspaceStoreTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName) ?? .standard
    defaults.removePersistentDomain(forName: suiteName)
    let store = RecentWorkspaceStore(defaults: defaults)
    store.save(workspaces, endpoint: endpoint)
    return store
}

func makeSessionListPreferenceStore() -> SessionListPreferenceStore {
    let suiteName = "SessionListPreferenceStoreTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName) ?? .standard
    defaults.removePersistentDomain(forName: suiteName)
    return SessionListPreferenceStore(defaults: defaults)
}

func makeSessionControlStateStore() -> SessionControlStateStore {
    let suiteName = "SessionControlStateStoreTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName) ?? .standard
    defaults.removePersistentDomain(forName: suiteName)
    return SessionControlStateStore(defaults: defaults)
}

func makeSessionReminderStore() -> SessionReminderStore {
    let suiteName = "SessionReminderStoreTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName) ?? .standard
    defaults.removePersistentDomain(forName: suiteName)
    return SessionReminderStore(defaults: defaults)
}

func makeCreateSessionResponse(session: AgentSession, firstMessageJSON: String? = nil) throws -> CreateSessionResponse {
    let firstMessageField = firstMessageJSON.map { ",\n      \($0)" } ?? ""
    let json = """
    {
      "session": {
        "id": "\(session.id)",
        "project_id": "\(session.projectID)",
        "project": "\(session.project)",
        "dir": "\(session.dir)",
        "title": "\(session.title)",
        "status": "\(session.status)",
        "source": "\(session.source)",
        "resume_id": "\(session.resumeID ?? "")",
        "created_at": "2026-06-01T10:00:00Z",
        "updated_at": "2026-06-01T10:00:01Z"
      },
      "ws_url": "/api/app-server/ws?thread_id=\(session.id)"\(firstMessageField)
    }
    """
    return try AgentAPIClient.decoder.decode(CreateSessionResponse.self, from: Data(json.utf8))
}

func makeSessionResponse(session: AgentSession, recentOutput: String?, lastSeq: EventSequence? = nil) throws -> SessionResponse {
    let escapedRecentOutput: String
    if let recentOutput {
        let data = try JSONEncoder().encode(recentOutput)
        escapedRecentOutput = String(decoding: data, as: UTF8.self)
    } else {
        escapedRecentOutput = "null"
    }
    let encodedLastSeq = lastSeq.map(String.init) ?? "null"
    let json = """
    {
      "session": {
        "id": "\(session.id)",
        "project_id": "\(session.projectID)",
        "project": "\(session.project)",
        "dir": "\(session.dir)",
        "title": "\(session.title)",
        "status": "\(session.status)",
        "source": "\(session.source)",
        "resume_id": "\(session.resumeID ?? "")",
        "created_at": "2026-06-01T10:00:00Z",
        "updated_at": "2026-06-01T10:00:01Z"
      },
      "recent_output": \(escapedRecentOutput),
      "last_seq": \(encodedLastSeq)
    }
    """
    return try AgentAPIClient.decoder.decode(SessionResponse.self, from: Data(json.utf8))
}

func makeSession(
    id: String,
    projectID: String,
    title: String,
    status: String,
	source: String,
	runtimeProvider: String? = nil,
	resumeID: String? = nil,
    preview: String? = nil,
    activeTurnID: TurnID? = nil,
    updatedAt: Date = Date(timeIntervalSince1970: 2),
    recencyAt: Date? = nil
) -> AgentSession {
    AgentSession(
        id: id,
        projectID: projectID,
        project: projectID,
        dir: "/tmp/\(projectID)",
        title: title,
	status: status,
	source: source,
	runtimeProvider: runtimeProvider,
	resumeID: resumeID,
        createdAt: Date(timeIntervalSince1970: 1),
        updatedAt: updatedAt,
        recencyAt: recencyAt,
        preview: preview,
        activeTurnID: activeTurnID
    )
}

@MainActor
func conversationTimelineScrollView(in rootView: UIView) -> UIScrollView? {
    var candidates: [UIScrollView] = []

    func collect(from view: UIView) {
        if let scrollView = view as? UIScrollView,
           scrollView.bounds.width >= rootView.bounds.width * 0.75,
           scrollView.contentSize.height > scrollView.bounds.height + 80 {
            candidates.append(scrollView)
        }
        view.subviews.forEach(collect)
    }

    collect(from: rootView)
    // Composer 里也可能包含 UIScrollView；时间线的内容高度最大，按此稳定选中 List。
    return candidates.max { lhs, rhs in
        lhs.contentSize.height < rhs.contentSize.height
    }
}

@MainActor
func distanceFromBottom(_ scrollView: UIScrollView) -> CGFloat {
    let maximumOffsetY = max(
        -scrollView.adjustedContentInset.top,
        scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
    )
    return abs(maximumOffsetY - scrollView.contentOffset.y)
}

@MainActor
func isViewEffectivelyVisible(_ view: UIView, within rootView: UIView) -> Bool {
    var currentView: UIView? = view
    while let candidate = currentView {
        if candidate.isHidden || candidate.alpha <= 0.01 || candidate.layer.opacity <= 0.01 {
            return false
        }
        if candidate === rootView {
            return true
        }
        currentView = candidate.superview
    }
    return false
}

@MainActor
func conversationTimelineIsStabilizing(in rootView: UIView) -> Bool {
    func findMarker(from view: UIView) -> UIView? {
        if view.accessibilityIdentifier == ConversationTimelineView.stabilizingCoverAccessibilityIdentifier {
            return view
        }
        for subview in view.subviews {
            if let marker = findMarker(from: subview) {
                return marker
            }
        }
        return nil
    }

    guard let marker = findMarker(from: rootView) else {
        return false
    }
    return isViewEffectivelyVisible(marker, within: rootView)
}

enum SnapshotTestEnvironment {
    static let requiredSimulatorName = "iPad Pro 13-inch (M5)"

    static func requireFixedSimulator() throws {
        let actualName = ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"]
            ?? UIDevice.current.name
        guard actualName == requiredSimulatorName else {
            throw NSError(
                domain: "MimiRemoteSnapshotEnvironment",
                code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "视觉快照必须在 \(requiredSimulatorName) 运行；当前目标是 \(actualName)。"
                ]
            )
        }
    }
}

extension Snapshotting where Format == UIImage {
    /// 先按原精度比整图，再对同一次渲染的关键区域分别比图。不能让大片空白抵消小图标或文字的差异。
    func checkingRegions(_ regions: [CGRect]) -> Self {
        guard !regions.isEmpty else { return self }
        let compare = diffing.diffV2
        var strategy = self
        strategy.diffing.diffV2 = { reference, actual in
            if let failure = compare(reference, actual) { return failure }
            for region in regions {
                func crop(_ image: UIImage) -> UIImage? {
                    guard CGRect(origin: .zero, size: image.size).contains(region),
                          let part = image.cgImage?.cropping(to: region.applying(
                            CGAffineTransform(scaleX: image.scale, y: image.scale)
                          ).integral) else { return nil }
                    return UIImage(cgImage: part, scale: image.scale, orientation: .up)
                }
                guard let expected = crop(reference), let observed = crop(actual) else {
                    return ("无法从快照中截取关键区域 \(region)", [])
                }
                if let (message, attachments) = compare(expected, observed) {
                    return ("快照关键区域 \(region) 不符：\(message)", attachments)
                }
            }
            return nil
        }
        return strategy
    }
}

@MainActor
class SimplifiedChineseSnapshotTestCase: XCTestCase, HostedAccessibilityQuerying {
    private var hadStoredAppLanguage = false
    private var previousAppLanguageRawValue: String?
    private var didOverrideAppLanguage = false
    private var previousTimeZone: (defaultZone: TimeZone, processOverride: String?)?

    private var snapshotHostWindow: UIWindow?

    /// 只挂载一次。实际控件完整可见且连续两次布局位置相同后，用同一帧做几何断言和比图。
    func renderVisibleSnapshot(
        of view: some View, size: CGSize, scheme: ColorScheme, sizeClass: UserInterfaceSizeClass,
        increasedContrast: Bool = false, visible: [String], ready: (UIView, [CGRect]) -> Bool,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> (image: UIImage, frames: [CGRect], navigationBottom: CGFloat?) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = try XCTUnwrap(scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)
        let previous = scene.keyWindow
        let host = UIHostingController(rootView: view.environment(\.accessibilityEnabled, true))
        host.safeAreaRegions = []
        host.traitOverrides.accessibilityContrast = increasedContrast ? .high : .normal
        host.traitOverrides.horizontalSizeClass = sizeClass == .regular ? .regular : .compact
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
        let bounds = CGRect(origin: .zero, size: size)
        window.frame = bounds
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }

        // 先完成同步挂载，让首屏的异步加载有机会启动，再检查连续两帧。首帧可能尚未出现加载指示器。
        host.view.frame = bounds
        window.layoutIfNeeded()
        let targets = Set(visible)
        let deadline = ContinuousClock.now + .seconds(4)
        await Task.yield()
        var lastFrames: [CGRect]?
        var stableFrames: [CGRect]?
        var frames: [CGRect] = []
        while true {
            window.frame = bounds
            host.view.frame = bounds
            window.layoutIfNeeded()
            let elements = findAccessibilityElements(identifiers: targets, in: window)
            frames = visible.map { id -> CGRect in
                guard let element = elements[id] else { return .zero }
                return window.convert(element.accessibilityFrame, from: window.screen.coordinateSpace)
            }
            let settled = frames.allSatisfy { !$0.isEmpty && bounds.contains($0) } && ready(host.view, frames)
            if settled, frames == lastFrames {
                stableFrames = frames
                break
            }
            if ContinuousClock.now >= deadline { break }
            lastFrames = settled ? frames : nil
            try await Task.sleep(for: .milliseconds(16))
        }
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            XCTAssertTrue(host.view.drawHierarchy(in: bounds, afterScreenUpdates: true), file: file, line: line)
        }
        if stableFrames == nil { add(XCTAttachment(image: image)) }
        let layout = try XCTUnwrap(stableFrames, "控件布局未就绪：\(Array(zip(visible, frames)))", file: file, line: line)
        return (image, layout, InAppNoticePlacement.topNavigationBarsBottom(in: window))
    }

    override func setUp() async throws {
        try await super.setUp()
        // 纯快照测试有时先于 SwiftUI 的根窗口启动；为已连接的 Scene 提供绘图宿主。
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while UIApplication.shared.connectedScenes.isEmpty && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if scenes.contains(where: { $0.windows.contains(where: \.isKeyWindow) }) { return }
        let scene = try XCTUnwrap(scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        snapshotHostWindow = window
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        try SnapshotTestEnvironment.requireFixedSimulator()
        let defaults = UserDefaults.standard
        hadStoredAppLanguage = defaults.object(forKey: AppLanguage.preferenceKey) != nil
        previousAppLanguageRawValue = defaults.string(forKey: AppLanguage.preferenceKey)
        defaults.set(AppLanguage.simplifiedChinese.rawValue, forKey: AppLanguage.preferenceKey)
        didOverrideAppLanguage = true
    }

    override func tearDownWithError() throws {
        snapshotHostWindow?.isHidden = true
        snapshotHostWindow = nil
        if let previousTimeZone {
            if let processOverride = previousTimeZone.processOverride {
                setenv("TZ", processOverride, 1)
            } else {
                unsetenv("TZ")
            }
            tzset()
            CFTimeZoneResetSystem()
            NSTimeZone.default = previousTimeZone.defaultZone
            self.previousTimeZone = nil
        }
        if didOverrideAppLanguage {
            let defaults = UserDefaults.standard
            if hadStoredAppLanguage {
                defaults.set(previousAppLanguageRawValue, forKey: AppLanguage.preferenceKey)
            } else {
                defaults.removeObject(forKey: AppLanguage.preferenceKey)
            }
            didOverrideAppLanguage = false
        }
        try super.tearDownWithError()
    }

    /// 已有会话快照按东八区录制。固定进程时区，让托管机的时间标签与基线一致。
    func pinSnapshotTimeZoneToShanghai() {
        previousTimeZone = (.current, getenv("TZ").map { String(cString: $0) })
        setenv("TZ", "Asia/Shanghai", 1)
        tzset()
        if let zone = CFTimeZoneCreateWithName(nil, "Asia/Shanghai" as CFString, true) {
            CFTimeZoneSetDefault(zone)
        }
        NSTimeZone.default = TimeZone(identifier: "Asia/Shanghai")!
        XCTAssertEqual(TimeZone.current.identifier, "Asia/Shanghai")
    }
}

@MainActor
func assertStabilizedConversationSnapshot<Content: View>(
    of view: Content,
    size: CGSize,
    precision: Float = 0.98,
    scheme: ColorScheme = .light,
    contrast: UIAccessibilityContrast? = nil,
    named: String? = nil,
    checking regions: (UIWindow) throws -> [CGRect] = { _ in [] },
    warmUpRenderer: Bool = false,
    waitForStableGlass: Bool = false,
    file: StaticString = #filePath,
    testName: String = #function,
    line: UInt = #line
) async throws {
    let host = UIHostingController(rootView: view)
    host.safeAreaRegions = []
    if let contrast { host.traitOverrides.accessibilityContrast = contrast }
    let windowScene = try XCTUnwrap(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    )
    // 小于设备的窗口可能折射边界外的内容。隔开测试宿主，只让真实玻璃
    // 采样固定背景和当前会话，不改变被测窗口尺寸、画面边缘或比较精度。
    let previousKeyWindow = windowScene.keyWindow
    let backdrop = UIWindow(windowScene: windowScene)
    backdrop.frame = windowScene.coordinateSpace.bounds
    backdrop.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
    backdrop.rootViewController = UIViewController()
    backdrop.rootViewController?.view.backgroundColor = .systemBackground
    backdrop.isHidden = false
    let window = UIWindow(windowScene: windowScene)
    window.overrideUserInterfaceStyle = backdrop.overrideUserInterfaceStyle
    window.frame = CGRect(origin: .zero, size: size)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
        window.isHidden = true
        backdrop.isHidden = true
        previousKeyWindow?.makeKey()
    }

    host.view.frame = window.bounds
    host.view.setNeedsLayout()
    host.view.layoutIfNeeded()
    // 等首屏遮罩消失，并让原生文字和滚动位置连续两个显示周期保持稳定。
    let deadline = ContinuousClock.now + .seconds(8)
    var previousBounds: CGRect?
    repeat {
        try await Task.sleep(for: .milliseconds(16))
        host.view.layoutIfNeeded()
        let bounds = conversationTimelineScrollView(in: host.view)?.bounds ?? host.view.bounds
        if conversationTimelineIsStabilizing(in: host.view) {
            previousBounds = nil
        } else if previousBounds == bounds {
            break
        } else {
            previousBounds = bounds
        }
        guard ContinuousClock.now < deadline else {
            return XCTFail("会话快照必须等时间线完成首屏定位后再截图", file: file, line: line)
        }
    } while true
    let renderer = UIGraphicsImageRenderer(size: size)
    func drawSnapshot() -> UIImage {
        renderer.image { _ in
            XCTAssertTrue(host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true), file: file, line: line)
        }
    }
    if warmUpRenderer { _ = drawSnapshot() }
    var image = drawSnapshot()
    if waitForStableGlass {
        // 首帧和第一次采样可能都早于玻璃阴影的合成。首帧只触发绘制，
        // 之后跨周期比较原始像素，不用基线挑选通过的帧。
        var previous: CFData?
        while true {
            try await Task.sleep(for: .milliseconds(300))
            image = drawSnapshot()
            let current = try XCTUnwrap(image.cgImage?.dataProvider?.data, file: file, line: line)
            if let previous, CFEqual(previous, current) { break }
            previous = current
            guard ContinuousClock.now < deadline else {
                return XCTFail("托盘材质未稳定", file: file, line: line)
            }
        }
    }
    let checkedRegions = try regions(window)
    assertSnapshot(
        of: image,
        as: .image(precision: precision).checkingRegions(checkedRegions),
        named: named,
        file: file,
        testName: testName,
        line: line
    )
}

@MainActor
func waitForConversationTimelineAtBottom(
    in rootView: UIView,
    tolerance: CGFloat = 4,
    timeout: TimeInterval = 5,
    file: StaticString = #filePath, line: UInt = #line,
    ready: (UIScrollView) -> Bool = { _ in true }
) async throws -> UIScrollView {
    let deadline = ContinuousClock.now + .seconds(timeout)
    var settled: UIScrollView?

    repeat {
        rootView.layoutIfNeeded()
        if let scrollView = conversationTimelineScrollView(in: rootView),
           distanceFromBottom(scrollView) <= tolerance,
           isViewEffectivelyVisible(scrollView, within: rootView),
           !conversationTimelineIsStabilizing(in: rootView), ready(scrollView) {
            settled = scrollView
            break
        }
        try await Task.sleep(for: .milliseconds(50))
    } while ContinuousClock.now < deadline

    return try XCTUnwrap(settled, "未等到时间线更新、可见且距底部不超过 \(tolerance)pt", file: file, line: line)
}
