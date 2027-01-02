import Foundation

enum TurnSendOutcome: Equatable {
    case accepted(turnID: TurnID?)
    case serverQueued(submissionID: String, startedTurnID: TurnID?)
    case guidanceAccepted
    case acceptedTerminal(turnID: TurnID?)
    case acceptedSuperseded(
        turnID: TurnID?,
        activeTurnID: TurnID
    )
    case acceptedThreadClosed(turnID: TurnID?)
    case activeTurnConflict(activeTurnID: TurnID, message: String)
    case rejected(message: String)
    case uncertain(message: String)
}

enum TurnDeliveryMode: Equatable {
    case direct
    case sharedServerQueue
}

/// 控制命令（中断当前轮次、结束会话）的失败结果。
///
/// `staleTarget` 表示远端已经不认识这条命令的目标：thread 或 turn 不存在，或者该轮次已经结束。
/// 这类失败重试不可能成功，调用方必须把本地运行状态收敛掉；只弹一条错误会让会话永久停在
/// 「执行中」并保留停止控件（gh-509）。
struct ControlCommandFailure: Equatable {
    enum Kind: Equatable {
        /// 远端不存在该 thread / turn，或该轮次已经结束。
        case staleTarget
        /// 网络、超时、权限、协议等其它失败：保留原有的错误提示与恢复路径。
        case other
    }

    let kind: Kind
    let message: String
    /// 这条控制命令原本针对的轮次。
    ///
    /// 中断命令是**异步**投递失败的：回调到达时，本地活跃轮次可能已经正常结束、并被队列里的
    /// 下一个轮次取代。带上原始目标，调用方才能确认「要收敛的还是当初下发命令的那个轮次」，
    /// 而不是拿当前活跃轮次去合成结束（PR #517 评审）。
    /// 以 thread 为目标的命令（结束会话）为 `nil`，表示不限定具体轮次。
    let expectedTurnID: TurnID?

    init(kind: Kind, message: String, expectedTurnID: TurnID? = nil) {
        self.kind = kind
        self.message = message
        self.expectedTurnID = expectedTurnID
    }

    var isStaleTarget: Bool {
        kind == .staleTarget
    }

    /// 判定一次控制命令失败是否属于「远端已经不认识目标」。
    ///
    /// app-server 不同版本回的 code 不一致（实测 -32600，旧 mock 用 -32000），与仓库既有的
    /// `isNoRolloutFoundError` 保持同一取舍：只认消息文本、不锁 code，避免漏判。
    static func classify(_ error: Error, expectedTurnID: TurnID? = nil) -> ControlCommandFailure {
        if let connectionError = error as? CodexAppServerConnectionError,
           case .appServer(let appServerError) = connectionError {
            return ControlCommandFailure(
                kind: isStaleTargetMessage(appServerError.message) ? .staleTarget : .other,
                message: error.localizedDescription,
                expectedTurnID: expectedTurnID
            )
        }
        return ControlCommandFailure(
            kind: .other,
            message: error.localizedDescription,
            expectedTurnID: expectedTurnID
        )
    }

    /// 只匹配「目标不存在或已经结束」这一类语义：消息必须同时提到 thread / turn / rollout，
    /// 并且明确表达不存在或已结束。这样「already has an active writer」等其它 -32600
    /// 仍然走原有错误路径，不会被误判成陈旧目标。
    static func isStaleTargetMessage(_ message: String) -> Bool {
        let normalized = message.lowercased()
        let mentionsTarget = normalized
            .split { !$0.isLetter && !$0.isNumber }
            .contains { $0 == "thread" || $0 == "turn" || $0 == "rollout" }
        guard mentionsTarget else {
            return false
        }
        return staleTargetPhrases.contains { normalized.contains($0) }
    }

    private static let staleTargetPhrases = [
        "not found",
        "no rollout found",
        "does not exist",
        "doesn't exist",
        "not exist",
        "no active turn"
    ]
}

protocol SessionWebSocketClient: AnyObject {
    var turnDeliveryMode: TurnDeliveryMode { get }
    /// 紧接着会在同一 MainActor 任务内按序交付订阅时积压的事件。
    var onWillReplayEvents: (@MainActor () -> Void)? { get set }
    var onEvent: (@MainActor (AgentEvent) -> Void)? { get set }
    var onStatus: ((WebSocketStatus) -> Void)? { get set }
    var onSendAccepted: ((ClientMessageID?) -> Void)? { get set }
    var onSendFailure: ((ClientMessageID?, String) -> Void)? { get set }
    var onTurnSendOutcome: ((ClientMessageID?, TurnSendOutcome) -> Void)? { get set }
    /// 引导在 RPC 前发现目标 turn 已结束，即将用同一 client ID 改发 turn/start。
    /// 在 turn/start 发出前回调，调用方据此把本地回显移出旧 turn，新回合回显才能对上。
    var onGuidanceFallbackToTurnStart: ((ClientMessageID?) -> Void)? { get set }
    var onApprovalDecisionFailure: ((String, String) -> Void)? { get set }
    /// (requestID, 展示文案, expired)。expired 表示对端已经不认识这条请求，
    /// 重试不可能成功，调用方必须撤掉卡片而不是把它放回去。
    var onUserInputResponseFailure: ((String, String, Bool) -> Void)? { get set }
    /// 控制命令失败。`staleTarget` 必须被调用方收敛掉本地运行状态，不能只提示错误（gh-509）。
    var onControlFailure: ((ControlCommandFailure) -> Void)? { get set }

    func connect(sessionID: SessionID)
    func connect(sessionID: SessionID, replayBufferedEvents: Bool)
    func connect(sessionID: SessionID, replayBufferedEvents: Bool, afterSequence: EventSequence?)
    func connect(sessionID: SessionID, replayBufferedEvents: Bool, afterSequence: EventSequence?, historyReplayBoundary: HistoryReplayBoundary?)
    func disconnect()
    func sendInput(_ text: String, clientMessageID: ClientMessageID?) -> Bool
    func sendTurn(_ payload: CodexAppServerTurnPayload, clientMessageID: ClientMessageID?) -> Bool
    func sendGuidance(_ payload: CodexAppServerTurnPayload, clientMessageID: ClientMessageID?, expectedTurnID: TurnID) -> Bool
    func sendCtrlC(expectedTurnID: TurnID) -> Bool
    func sendApprovalDecision(approvalID: String, decision: String, message: String?) -> Bool
    func sendUserInputResponse(requestID: String, answers: [String: [String]]) -> Bool
    func cancelUserInput(requestID: String) -> Bool
    func acknowledgeAppliedEvent(_ event: AgentEvent)
}

extension SessionWebSocketClient {
    var turnDeliveryMode: TurnDeliveryMode { .direct }
    func cancelUserInput(requestID: String) -> Bool { false }
    var onWillReplayEvents: (@MainActor () -> Void)? {
        get { nil }
        set {}
    }

    func connect(sessionID: SessionID, replayBufferedEvents: Bool) {
        connect(sessionID: sessionID)
    }

    /// 历史页已经落到 Store 后才传递读取前沿；不支持原生序号的实现沿用原连接语义。
    func connect(sessionID: SessionID, replayBufferedEvents: Bool, afterSequence: EventSequence?) {
        connect(sessionID: sessionID, replayBufferedEvents: replayBufferedEvents)
    }

    func acknowledgeAppliedEvent(_ event: AgentEvent) {}

    func connect(sessionID: SessionID, replayBufferedEvents: Bool, afterSequence: EventSequence?, historyReplayBoundary: HistoryReplayBoundary?) {
        connect(sessionID: sessionID, replayBufferedEvents: replayBufferedEvents, afterSequence: afterSequence)
    }
}

enum WebSocketMessageLimits {
    static let maximumInboundMessageBytes = 64 * 1024 * 1024

    static func apply(to task: URLSessionWebSocketTask, maximumMessageSize: Int = maximumInboundMessageBytes) {
        task.maximumMessageSize = max(1, maximumMessageSize)
    }
}

protocol CodexAppServerTransport: AnyObject {
    func connect(url: URL, token: String) async throws
    func connect(url: URL, token: String, htmlBinding: String?) async throws
    func connect(url: URL, token: String, htmlBinding: String?, artifactCapabilities: String?) async throws
    func send(_ text: String) async throws
    func receive() async throws -> String?
    func sendPing(timeout: TimeInterval) async throws
    func close() async
}

extension CodexAppServerTransport {
    func connect(url: URL, token: String, htmlBinding: String?) async throws {
        try await connect(url: url, token: token)
    }

    func connect(url: URL, token: String, htmlBinding: String?, artifactCapabilities: String?) async throws {
        try await connect(url: url, token: token, htmlBinding: htmlBinding)
    }

    func sendPing(timeout: TimeInterval) async throws {}
}

/// 将 WebSocket 心跳或握手通知的完成、本地超时与任务取消收敛到单次续体恢复。
private final class CodexWebSocketWriteResumer: @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: Result<Void, Error>?
    private var continuation: CheckedContinuation<Void, Error>?

    func park(_ continuation: CheckedContinuation<Void, Error>) {
        let readyOutcome: Result<Void, Error>?
        lock.lock()
        if let outcome {
            readyOutcome = outcome
        } else {
            self.continuation = continuation
            readyOutcome = nil
        }
        lock.unlock()
        if let readyOutcome {
            continuation.resume(with: readyOutcome)
        }
    }

    func finish(_ result: Result<Void, Error>) {
        let parked: CheckedContinuation<Void, Error>?
        lock.lock()
        guard outcome == nil else {
            lock.unlock()
            return
        }
        outcome = result
        parked = continuation
        continuation = nil
        lock.unlock()
        parked?.resume(with: result)
    }
}

final class URLSessionCodexAppServerTransport: CodexAppServerTransport {
    private let session: URLSession
    private let maximumMessageSize: Int
    private let stateLock = NSLock()
    private var task: URLSessionWebSocketTask?
    private var credentialFingerprint: String?

    init(
        session: URLSession = .shared,
        maximumMessageSize: Int = WebSocketMessageLimits.maximumInboundMessageBytes
    ) {
        self.session = session
        self.maximumMessageSize = max(1, maximumMessageSize)
    }

    private func activeTaskSnapshot() -> (task: URLSessionWebSocketTask, credentialFingerprint: String?)? {
        stateLock.withLock {
            guard let task else { return nil }
            return (task, credentialFingerprint)
        }
    }

    static func makeConnectRequest(url: URL, token: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        MimiProtocolContract.applyClientHeaders(to: &request)
        MimiClientPresence.apply(to: &request, token: token)
        return request
    }

    func connect(url: URL, token: String) async throws {
        try await connect(url: url, token: token, htmlBinding: nil, artifactCapabilities: nil)
    }

    func connect(url: URL, token: String, htmlBinding: String?) async throws {
        try await connect(url: url, token: token, htmlBinding: htmlBinding, artifactCapabilities: nil)
    }

    func connect(url: URL, token: String, htmlBinding: String?, artifactCapabilities: String?) async throws {
        var request = Self.makeConnectRequest(url: url, token: token)
        request.setValue(htmlBinding, forHTTPHeaderField: CodexHTMLAccess.header)
        request.setValue(artifactCapabilities, forHTTPHeaderField: CodexHTMLAccess.capabilitiesHeader)
        let nextFingerprint = connectionCredentialFingerprint(token)
        let nextTask = session.webSocketTask(with: request)
        WebSocketMessageLimits.apply(to: nextTask, maximumMessageSize: maximumMessageSize)
        let replacedTask = stateLock.withLock { () -> URLSessionWebSocketTask? in
            let previous = task
            task = nextTask
            credentialFingerprint = nextFingerprint
            return previous
        }
        replacedTask?.cancel(with: .goingAway, reason: nil)
        nextTask.resume()
    }

    func send(_ text: String) async throws {
        guard let snapshot = activeTaskSnapshot() else {
            throw CodexAppServerConnectionError.disconnected
        }
        do {
            try await snapshot.task.send(.string(text))
        } catch {
            throw Self.mappedTaskError(
                error,
                response: snapshot.task.response,
                credentialFingerprint: snapshot.credentialFingerprint
            )
        }
    }

    func receive() async throws -> String? {
        guard let snapshot = activeTaskSnapshot() else {
            throw CodexAppServerConnectionError.disconnected
        }
        let message: URLSessionWebSocketTask.Message
        do {
            message = try await snapshot.task.receive()
        } catch {
            throw Self.mappedTaskError(
                error,
                response: snapshot.task.response,
                credentialFingerprint: snapshot.credentialFingerprint
            )
        }
        switch message {
        case .string(let text):
            return text
        case .data(let data):
            return String(data: data, encoding: .utf8)
        @unknown default:
            return nil
        }
    }

    /// 有界 WebSocket Ping 探活。半开 NAT/DERP 链路下 `sendPing` 回调可能永不触发，
    /// 必须与本地超时和 Task 取消竞态收敛，避免探测本身形成新的挂起点。
    func sendPing(timeout: TimeInterval) async throws {
        guard let snapshot = activeTaskSnapshot() else {
            throw CodexAppServerConnectionError.disconnected
        }
        let currentTask = snapshot.task
        let capturedFingerprint = snapshot.credentialFingerprint
        let boundedTimeout = max(0.05, timeout)
        let resumer = CodexWebSocketWriteResumer()
        let timeoutWorkItem = DispatchWorkItem {
            resumer.finish(.failure(URLError(.timedOut)))
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + boundedTimeout, execute: timeoutWorkItem)
        defer { timeoutWorkItem.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                resumer.park(continuation)
                if Task.isCancelled {
                    resumer.finish(.failure(CancellationError()))
                    return
                }
                currentTask.sendPing { error in
                    if let error {
                        resumer.finish(.failure(Self.mappedTaskError(
                            error,
                            response: currentTask.response,
                            credentialFingerprint: capturedFingerprint
                        )))
                    } else {
                        resumer.finish(.success(()))
                    }
                }
            }
        } onCancel: {
            timeoutWorkItem.cancel()
            resumer.finish(.failure(CancellationError()))
        }
    }

    func close() async {
        let existingTask = stateLock.withLock { () -> URLSessionWebSocketTask? in
            let current = task
            task = nil
            credentialFingerprint = nil
            return current
        }
        existingTask?.cancel(with: .goingAway, reason: nil)
    }

    static func mappedTaskError(
        _ error: Error,
        response: URLResponse?,
        credentialFingerprint: String? = nil
    ) -> Error {
        // URLSessionWebSocketTask.resume() 不等待 HTTP Upgrade 完成；401/403 通常在首个
        // send/receive 才抛出。此时必须读取握手响应并保留类型，不能只上传输层字符串。
        if let status = (response as? HTTPURLResponse)?.statusCode,
           status == 401 || status == 403 {
            return AgentAPIError.credentialsInvalid(
                status: status,
                credentialFingerprint: credentialFingerprint
            )
        }
        if let http = response as? HTTPURLResponse,
           http.statusCode == 426 {
            let serverRevision = http.value(
                forHTTPHeaderField: MimiProtocolContract.serverRevisionHeader
            ) ?? "unknown"
            let minimumClientRevision = http.value(
                forHTTPHeaderField: MimiProtocolContract.minimumClientRevisionHeader
            ) ?? "unknown"
            return AgentAPIError.server(
                status: http.statusCode,
                message: L10n.format(
                    "ui.agentd_websocket_protocol_incompatible_values",
                    serverRevision,
                    minimumClientRevision,
                    MimiProtocolContract.currentRevision
                )
            )
        }
        return error
    }
}

enum CodexAppServerConnectionError: LocalizedError, CredentialInvalidatingError {
    case disconnected
    case notInitialized
    case duplicateRequestID(CodexAppServerRequestID)
    case timeout(method: String, id: CodexAppServerRequestID)
    case outcomeUnknown(method: String, id: CodexAppServerRequestID, cause: String)
    case appServer(CodexAppServerError)
    case decoding(Error)
    case transport(Error)

    var invalidatesCredentials: Bool {
        if case .transport(let error) = self {
            return isCredentialInvalidatingError(error)
        }
        return false
    }

    var rejectedCredentialFingerprint: String? {
        if case .transport(let error) = self {
            return credentialFingerprintRejectedByError(error)
        }
        return nil
    }

    var errorDescription: String? {
        switch self {
        case .disconnected:
            return L10n.text("ui.app_server_websocket_not_connected")
        case .notInitialized:
            return L10n.text("ui.app_server_has_not_yet_completed_initialize_initialized")
        case .duplicateRequestID(let id):
            return L10n.format("ui.duplicate_json_rpc_request_id_value", id)
        case .timeout(let method, let id):
            return L10n.format("ui.app_server_request_timeout_value_value", method, id)
        case .outcomeUnknown(let method, let id, let cause):
            return L10n.format("ui.app_server_request_outcome_unknown_value_value_value", method, id, cause)
        case .appServer(let error):
            if error.data?.objectValue?["reason"]?.stringValue == "codex_upstream_unavailable" {
                return L10n.text("ui.codex_upstream_unavailable")
            }
            return error.localizedDescription
        case .decoding(let error):
            return L10n.format("ui.app_server_message_parsing_failed_value", error.localizedDescription)
        case .transport(let error):
            return L10n.format("ui.app_server_websocket_transfer_failed_value", error.localizedDescription)
        }
    }
}

private enum PendingCodexAppServerResponsePhase {
    case registered
    case writeStarted(at: ContinuousClock.Instant)

    var writeStartedAt: ContinuousClock.Instant? {
        guard case .writeStarted(let instant) = self else { return nil }
        return instant
    }
}

/// URLSession 只在一整帧到齐后才交给 receive。网关写大帧期间无法插入 Pong，
/// 首次漏掉 Pong 时按最早在途请求固定上界，后续请求不能滚动延长同一段静默。
struct CodexAppServerFrameGrace {
    private var deadline: ContinuousClock.Instant?

    mutating func protectsPendingFrame(
        oldestWrite: ContinuousClock.Instant?,
        now: ContinuousClock.Instant
    ) -> Bool {
        guard let oldestWrite else { return false }
        // 与 appServerGatewayLargeFrameMaxWriteWindow 一致；不修改 RPC 自身的超时。
        let limit = deadline ?? oldestWrite.advanced(by: .seconds(75))
        deadline = limit
        return now < limit
    }

    func retryDelay(interval: Duration, now: ContinuousClock.Instant) -> Duration {
        guard let deadline, now < deadline else { return .zero }
        return min(interval, now.duration(to: deadline))
    }
}

/// 仅观测：`thread/list` RPC 的发送与归因状态盒子（仅在编码成功进入 `transport.send` 时创建，
/// 由 `pendingResponses` 与 `sendEncodedRequest` 共同持有，随两者生命周期自动释放，无需持久化字典）。
private final class ThreadListObservationBox {
    enum State {
        case sendingInFlight
        case sendCompleted
        case awaitingSendResult
        case settled
    }

    var state: State

    init(state: State) {
        self.state = state
    }
}

private struct PendingCodexAppServerResponse {
    let method: String
    let threadID: String?
    let localTurnPageID: UUID?
    let continuation: CheckedContinuation<CodexAppServerJSONValue?, Error>
    let timeoutTask: Task<Void, Never>
    let preservesCancellation: Bool
    var phase: PendingCodexAppServerResponsePhase
    var expectedThreadSettings: [String: CodexAppServerJSONValue]? = nil
    var settingsApplied = false
    var acknowledgedResponse: CodexAppServerResponse? = nil
    var rpcContext: WorkspaceSwipeSignpost.RPCContext? = nil
    var rpcSignpostToken: WorkspaceSwipeSignpost.IntervalToken? = nil
    /// `nil` 表示尚未真正进入 `transport.send`（未发送）。
    var threadListObservation: ThreadListObservationBox? = nil
}

/// JSON-RPC 请求 id 的全进程分配器：每条连接都从上一条连接用完的地方继续，
/// 绝不从 1 重来。
///
/// Claude 常驻 bridge 的回放环里可能还留着上一条连接未被消费的响应帧。id 一旦
/// 被复用，那条陈旧响应就会兑现新连接里编号相同的请求——而 `model/list` 与
/// `thread/list` 的结果都是 `{data, nextCursor}`，模型目录会被原样投影成最近
/// 会话列表（MIM-120）。响应帧里没有 method，客户端事后无从分辨，只能靠 id 不
/// 复用来根除。
///
/// 起点按进程随机：App 重启后 bridge 那边仍是同一个常驻会话，固定起点同样会撞。
private enum CodexAppServerRequestIDAllocator {
    private static let lock = NSLock()
    // 上界留足余量，保证 id 始终落在 JSON number 的精确整数区间内。
    nonisolated(unsafe) private static var next: Int64 = .random(in: 1...(1 << 40))

    static func allocate() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        let id = next
        next &+= 1
        return id
    }
}

/// 仅供本地通知泵使用。网络帧只能解码成普通通知，无法伪造响应屏障。
enum CodexAppServerNotificationDelivery {
    case notification(CodexAppServerNotification)
    case orderedResponse(CodexAppServerRequestID, pageID: UUID?)
}

actor CodexAppServerConnection {
    nonisolated let stateID = UUID()
    nonisolated let stateCreatedAt = DispatchTime.now().uptimeNanoseconds
    private var htmlCatalog: CodexHTMLCatalog?
    private struct ChunkedTurnPage {
        let id: UUID
        let sessionID: SessionID
        var newerTurns: Set<TurnID> = []
    }
    private var chunkedTurnPages: [ChunkedTurnPage] = []
    private var artifactReadOwner: UUID?
    private var cancelActiveArtifactRead: (() -> Void)?
    private var artifactReadWaiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    private var a2uiEventHandler: (@Sendable (A2UIArtifactEvent) -> Void)?
    private let transport: CodexAppServerTransport
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let requestTimeoutNanoseconds: UInt64
    private let heartbeatInterval: TimeInterval?
    private let pingTimeout: TimeInterval
    private let readOnlyTimeoutProbeTimeout: TimeInterval
    private var pendingResponses: [CodexAppServerRequestID: PendingCodexAppServerResponse] = [:]
    private var confirmedThreadSettings: [String: [String: CodexAppServerJSONValue]] = [:]
    private var receiveTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private enum ProbeResult { case verified, deferred, failed }
    private var activeLivenessProbe: (id: UInt64, task: Task<ProbeResult, Never>)?
    private var nextLivenessProbeID: UInt64 = 0
    private var connectionEpoch: UInt64 = 0
    private var frameGrace = CodexAppServerFrameGrace()
    private var lastInboundActivity: ContinuousClock.Instant = .now {
        didSet { frameGrace = CodexAppServerFrameGrace() }
    }
    private enum TransportState {
        case idle
        case opening(Task<Void, Error>)
        case connected
        case closing(epoch: UInt64, task: Task<Void, Never>)
    }
    private var transportState: TransportState = .idle
    private var isConnected: Bool {
        if case .connected = transportState { return true }
        return false
    }
    private var isInitialized = false
    private var handshakeReplayHandler: (@Sendable () -> Void)?
    private var handshakeReplayFrames = 0
    private var handshakeReplayBytes = 0
    private var notificationContinuation: AsyncStream<CodexAppServerNotificationDelivery>.Continuation?
    private var ordersAgySnapshots = false
    private var serverRequestContinuation: AsyncStream<CodexAppServerServerRequest>.Continuation?
    private static let readOnlyTimeoutProbeMethods: Set<String> = [
        "thread/list",
        "thread/read",
        "model/list",
        "skills/list",
        "thread/turns/list",
        "thread/items/list"
    ]
    #if DEBUG
    var queuedArtifactReadCountForTesting: Int { artifactReadWaiters.count }
    private var beforeBeginSendingHookForTesting: (@Sendable () async -> Void)?
    private var onThreadListSendHandledForTesting: (@Sendable () -> Void)?
    #endif

    init(
        transport: CodexAppServerTransport = URLSessionCodexAppServerTransport(),
        encoder: JSONEncoder = JSONEncoder(),
        decoder: JSONDecoder = AgentAPIClient.decoder,
        requestTimeout: TimeInterval = 20,
        heartbeatInterval: TimeInterval? = 25,
        pingTimeout: TimeInterval = 5,
        readOnlyTimeoutProbeTimeout: TimeInterval = 3
    ) {
        self.transport = transport
        self.encoder = encoder
        self.decoder = decoder
        self.requestTimeoutNanoseconds = UInt64(max(0.1, requestTimeout) * 1_000_000_000)
        self.heartbeatInterval = heartbeatInterval.flatMap { $0 > 0 ? $0 : nil }
        self.pingTimeout = max(0.05, pingTimeout)
        self.readOnlyTimeoutProbeTimeout = max(0.05, readOnlyTimeoutProbeTimeout)
    }

    deinit {
        heartbeatTask?.cancel()
        activeLivenessProbe?.task.cancel()
        receiveTask?.cancel()
        notificationContinuation?.finish()
        serverRequestContinuation?.finish()
    }

    func notifications() -> AsyncCompactMapSequence<AsyncStream<CodexAppServerNotificationDelivery>, CodexAppServerNotification> {
        notificationDeliveries(orderAgySnapshots: false).compactMap { delivery in
            guard case .notification(let notification) = delivery else { return nil }
            return notification
        }
    }

    func notificationDeliveries(orderAgySnapshots: Bool) -> AsyncStream<CodexAppServerNotificationDelivery> {
        // delta、完成态、审批状态和快照屏障都不能丢弃。
        let (stream, continuation) = AsyncStream<CodexAppServerNotificationDelivery>.makeStream(bufferingPolicy: .unbounded)
        notificationContinuation = continuation
        ordersAgySnapshots = orderAgySnapshots
        return stream
    }

    func serverRequests() -> AsyncStream<CodexAppServerServerRequest> {
        var continuation: AsyncStream<CodexAppServerServerRequest>.Continuation?
        // 审批 request 必须逐条处理，丢掉旧 request 会导致 app-server 一直等待移动端响应。
        let stream = AsyncStream<CodexAppServerServerRequest>(bufferingPolicy: .unbounded) {
            continuation = $0
        }
        serverRequestContinuation = continuation
        return stream
    }

    func isReadyForRequests() -> Bool {
        guard let receiveTask else {
            return false
        }
        return isConnected && isInitialized && !receiveTask.isCancelled
    }

    /// 网关按连接限制并发数。HTML 与 A2UI 共用一个位置，轮到时再查授权，
    /// 等待 HTTP 响应期间仍可接收新授权、撤销和其他 WebSocket 消息。
    func withArtifactReadSlot<Value: Sendable>(
        _ read: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            guard isReadyForRequests() else { throw CodexAppServerConnectionError.disconnected }
            if artifactReadOwner == nil {
                artifactReadOwner = id
            } else {
                try await withCheckedThrowingContinuation { continuation in
                    artifactReadWaiters.append((id, continuation))
                }
            }
            defer { finishArtifactRead(id) }
            try Task.checkCancellation()
            guard artifactReadOwner == id else { throw CodexAppServerConnectionError.disconnected }

            let task = Task {
                try Task.checkCancellation()
                return try await read()
            }
            cancelActiveArtifactRead = { task.cancel() }
            let result = await task.result
            try Task.checkCancellation()
            guard artifactReadOwner == id else { throw CodexAppServerConnectionError.disconnected }
            return try result.get()
        } onCancel: {
            Task { await self.cancelArtifactRead(id) }
        }
    }

    private func cancelArtifactRead(_ id: UUID) {
        if id == artifactReadOwner {
            // 请求真正退出后再交接，避免取消与下一次读取重叠。
            cancelActiveArtifactRead?()
        } else if let index = artifactReadWaiters.firstIndex(where: { $0.id == id }) {
            artifactReadWaiters.remove(at: index).continuation.resume(throwing: CancellationError())
        }
    }

    private func finishArtifactRead(_ id: UUID) {
        guard artifactReadOwner == id else { return }
        cancelActiveArtifactRead = nil
        artifactReadOwner = artifactReadWaiters.first?.id
        if artifactReadOwner != nil {
            artifactReadWaiters.removeFirst().continuation.resume()
        }
    }

    private func invalidateArtifactReads() {
        chunkedTurnPages.removeAll()
        cancelActiveArtifactRead?()
        cancelActiveArtifactRead = nil
        artifactReadOwner = nil
        for waiter in artifactReadWaiters {
            waiter.continuation.resume(throwing: CodexAppServerConnectionError.disconnected)
        }
        artifactReadWaiters.removeAll()
    }

    func htmlAccess(sessionID: SessionID, item: HTMLArtifact.Item, blockID: String) -> CodexHTMLAccess? {
        guard isReadyForRequests() else { return nil }
        return htmlCatalog?.access(sessionID: sessionID, item: item, blockID: blockID)
    }

    func a2uiAccess(sessionID: SessionID, item: HTMLArtifact.Item, blockID: String) -> CodexHTMLAccess? {
        guard isReadyForRequests() else { return nil }
        return htmlCatalog?.a2uiAccess(sessionID: sessionID, item: item, blockID: blockID)
    }

    func a2uiAccessRecord(sessionID: SessionID, item: HTMLArtifact.Item, blockID: String) -> CodexHTMLCatalog.A2UIAccessRecord? {
        guard isReadyForRequests() else { return nil }
        return htmlCatalog?.a2uiAccessRecord(sessionID: sessionID, item: item, blockID: blockID)
    }

    @discardableResult
    func evictA2UIAccess(
        sessionID: SessionID,
        item: HTMLArtifact.Item,
        blockID: String,
        matchingArtifactID artifactID: String
    ) -> Bool {
        htmlCatalog?.evictA2UIAccess(
            sessionID: sessionID,
            item: item,
            blockID: blockID,
            matchingArtifactID: artifactID
        ) ?? false
    }

    func setA2UIEventHandler(_ handler: (@Sendable (A2UIArtifactEvent) -> Void)?) {
        a2uiEventHandler = handler
    }

    func clearA2UIGrants() {
        chunkedTurnPages.removeAll()
        guard let provider = htmlCatalog?.runtimeProvider else { return }
        _ = htmlCatalog?.clearA2UI()
        a2uiEventHandler?(.cleared(runtimeProvider: provider))
    }

    func negotiatedAllowsA2UI() -> Bool {
        htmlCatalog?.allowsA2UI == true
    }

    /// 只观察旧版 agy 在握手前补发的通知，既不丢帧，也不把已收取误作已消费。
    func watchHandshakeReplay(_ handler: @escaping @Sendable () -> Void) {
        handshakeReplayHandler = handler
        handshakeReplayFrames = 0
        handshakeReplayBytes = 0
    }

    private func observeHandshakeReplay(bytes: Int) {
        guard !isInitialized, let handler = handshakeReplayHandler else { return }
        handshakeReplayFrames += 1
        handshakeReplayBytes += bytes
        guard handshakeReplayFrames >= 64 || handshakeReplayBytes >= 128 * 1024 else { return }
        handshakeReplayHandler = nil
        handler()
    }

    /// `initializeTimeout` 只约束这次握手；nil 时沿用连接的常规请求超时。
    func connect(
        url: URL, token: String, initializeTimeout: TimeInterval? = nil,
        preservesInitializeCancellation: Bool = false,
        allowsA2UIArtifact: Bool = false
    ) async throws {
        startClosingTransport()
        invalidateArtifactReads()
        cancelLivenessTasks()
        connectionEpoch &+= 1
        let epoch = connectionEpoch
        receiveTask?.cancel()
        receiveTask = nil
        isInitialized = false
        failAllPending(with: CodexAppServerConnectionError.disconnected)
        if case .closing(_, let close) = transportState {
            await close.value
            guard connectionEpoch == epoch else { throw CodexAppServerConnectionError.disconnected }
        }
        let catalog = CodexHTMLCatalog(gateway: url, allowsA2UI: allowsA2UIArtifact)
        htmlCatalog = catalog
        let opening = Task { [transport] in
            try Task.checkCancellation()
            try await transport.connect(
                url: url, token: token, htmlBinding: catalog?.binding,
                artifactCapabilities: catalog?.capabilitiesHeader
            )
        }
        transportState = .opening(opening)
        do {
            try await withTaskCancellationHandler {
                try await opening.value
            } onCancel: {
                opening.cancel()
            }
            try Task.checkCancellation()
            guard connectionEpoch == epoch else { throw CodexAppServerConnectionError.disconnected }
            transportState = .connected
            lastInboundActivity = .now
            receiveTask = Task { [weak self] in
                await self?.receiveLoop(epoch: epoch)
            }
            try await initialize(
                epoch: epoch, initializeTimeout: initializeTimeout,
                preservesInitializeCancellation: preservesInitializeCancellation
            )
            guard isConnected, connectionEpoch == epoch else { throw CodexAppServerConnectionError.disconnected }
            handshakeReplayHandler = nil
            isInitialized = true
            lastInboundActivity = .now
            startHeartbeatLoopIfNeeded(epoch: epoch)
        } catch {
            if connectionEpoch == epoch { markDisconnected(with: error) }
            // 接收或写入失败可能已经唤醒了握手等待者。只等待本代的关闭，绝不补关新连接。
            if case .closing(epoch, let close) = transportState {
                await close.value
            }
            throw error
        }
    }

    private func initialize(
        epoch: UInt64, initializeTimeout: TimeInterval?, preservesInitializeCancellation: Bool
    ) async throws {
        let initializeParams = CodexAppServerJSONValue.objectValue([
            "clientInfo": .object([
                "name": .string("mimi_remote"),
                "title": .string("Mimi Remote"),
                "version": .string("0.1.0")
            ]),
            // app-server 要求客户端声明能力；这里保持最小能力集，避免移动端误触实验外的鉴权路径。
            "capabilities": .object([
                "experimentalApi": .bool(true),
                "mimiDynamicTaskToolsV1": .bool(true),
                "requestAttestation": .bool(false)
            ])
        ])
        let initializeID = nextRequestID()
        let budget = initializeTimeout.map { max(0.1, $0) } ?? Double(requestTimeoutNanoseconds) / 1e9
        let deadline = ContinuousClock.now.advanced(by: .seconds(budget))
        _ = try await sendRequestEnvelope(
            CodexAppServerRequest(id: initializeID, method: "initialize", params: initializeParams),
            allowBeforeInitialized: true,
            timeout: initializeTimeout,
            preservesCancellation: preservesInitializeCancellation
        )
        guard isConnected, connectionEpoch == epoch else { throw CodexAppServerConnectionError.disconnected }
        try await sendInitialized(before: deadline, initializeID: initializeID, epoch: epoch)
    }

    /// 心跳只在通知发完后开启。沿用 initialize 的剩余时间，避免半开连接挂住全部握手等待者。
    private func sendInitialized(
        before deadline: ContinuousClock.Instant, initializeID: CodexAppServerRequestID, epoch: UInt64
    ) async throws {
        let timeout = CodexAppServerConnectionError.timeout(method: "initialize", id: initializeID)
        guard ContinuousClock.now < deadline else { throw timeout }
        try Task.checkCancellation()
        let notification = CodexAppServerNotification(method: "initialized", params: .object([:]))
        let text = String(decoding: try encoder.encode(notification), as: UTF8.self)
        let completion = CodexWebSocketWriteResumer()
        let timer = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            completion.finish(.failure(timeout))
        }
        let write = Task { [transport] in
            do {
                try Task.checkCancellation()
                guard connectionEpoch == epoch else { throw CodexAppServerConnectionError.disconnected }
                try await transport.send(text)
                completion.finish(.success(()))
            } catch {
                completion.finish(.failure(CodexAppServerConnectionError.transport(error)))
            }
        }
        defer {
            timer.cancel()
            write.cancel()
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { completion.park($0) }
        } onCancel: {
            completion.finish(.failure(CancellationError()))
        }
    }

    func disconnect() async {
        markDisconnected(with: CodexAppServerConnectionError.disconnected)
        if case .closing(_, let close) = transportState {
            await close.value
        }
    }

    /// 主动探测只认实际 Pong。大帧宽限不延长调用方等待，也不冒充探活成功。
    func checkLiveness(timeout: TimeInterval? = nil) async -> Bool {
        guard isReadyForRequests() else { return false }
        return await runSingleFlightLivenessProbe(
            epoch: connectionEpoch,
            timeout: timeout ?? pingTimeout
        ) == .verified
    }

    /// 近期已有入站活动时直接确认连接健康；否则复用当前连接做一次有界 Ping，避免额外建新 socket。
    func isRecentlyActiveOrAlive(freshWindow: TimeInterval = 5, pingTimeout: TimeInterval = 3) async -> Bool {
        guard isReadyForRequests() else { return false }
        if lastInboundActivity.duration(to: .now) < .seconds(max(0, freshWindow)) {
            return true
        }
        return await runSingleFlightLivenessProbe(epoch: connectionEpoch, timeout: pingTimeout) == .verified
    }

    func send(
        _ request: CodexAppServerRequestSpec,
        timeout: TimeInterval? = nil,
        confirmThreadPermissions: Bool = false
    ) async throws -> CodexAppServerJSONValue? {
        guard isConnected else {
            throw CodexAppServerConnectionError.disconnected
        }
        guard isInitialized else {
            throw CodexAppServerConnectionError.notInitialized
        }
        let started = DispatchTime.now().uptimeNanoseconds
        let result = try await sendRequestEnvelope(
            request.request(id: nextRequestID()),
            allowBeforeInitialized: false,
            timeout: timeout,
            localTurnPageID: request.localTurnPageID,
            confirmThreadPermissions: confirmThreadPermissions
        )
        guard request.method == "thread/list" || request.method == "thread/read",
              var object = result?.objectValue, object["readStates"] != nil || object["readState"] != nil else {
            return result
        }
        // Stamp locally before crossing back into the runtime actor. An older
        // list may complete after a readState/changed notification.
        object["_mimiReadRequest"] = .int(Int64(started))
        object["_mimiReadConnection"] = .string(stateID.uuidString)
        return .object(object)
    }

    func sendNotification(_ notification: CodexAppServerNotification) async throws {
        try await sendEncoded(notification)
    }

    func respond(to request: CodexAppServerServerRequest, result: CodexAppServerJSONValue? = .object([:])) async throws {
        try await sendResponse(CodexAppServerResponse(id: request.id, result: result, error: nil))
    }

    func respond(to request: CodexAppServerServerRequest, error: CodexAppServerError) async throws {
        try await sendResponse(CodexAppServerResponse(id: request.id, result: nil, error: error))
    }

    func ingestTextForTesting(_ text: String) {
        handleInboundText(text)
    }

    #if DEBUG
    func setBeforeBeginSendingHookForTesting(_ hook: (@Sendable () async -> Void)?) {
        beforeBeginSendingHookForTesting = hook
    }

    func setOnThreadListSendHandledForTesting(_ hook: (@Sendable () -> Void)?) {
        onThreadListSendHandledForTesting = hook
    }
    #endif

    private func receiveLoop(epoch: UInt64) async {
        while !Task.isCancelled, connectionEpoch == epoch {
            do {
                let text = try await transport.receive()
                guard connectionEpoch == epoch else { return }
                guard let text else {
                    markDisconnected(with: CodexAppServerConnectionError.disconnected)
                    return
                }
                handleInboundText(text)
            } catch {
                guard connectionEpoch == epoch else { return }
                markDisconnected(with: CodexAppServerConnectionError.transport(error))
                return
            }
        }
    }

    private func startHeartbeatLoopIfNeeded(epoch: UInt64) {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        guard let interval = heartbeatInterval else { return }
        let timeout = pingTimeout
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let sleepDuration = await self?.nextHeartbeatSleepDuration(epoch: epoch, interval: interval) else {
                    return
                }
                if sleepDuration > .zero {
                    do {
                        try await Task.sleep(for: sleepDuration)
                    } catch {
                        return
                    }
                }
                guard !Task.isCancelled else { return }
                guard let shouldContinue = await self?.performHeartbeatCheckIfIdle(
                    epoch: epoch,
                    interval: interval,
                    timeout: timeout
                ), shouldContinue else {
                    return
                }
            }
        }
    }

    private func nextHeartbeatSleepDuration(epoch: UInt64, interval: TimeInterval) -> Duration? {
        guard isConnected, isInitialized, connectionEpoch == epoch else {
            return nil
        }
        let now = ContinuousClock.Instant.now
        let elapsed = lastInboundActivity.duration(to: now)
        let target = Duration.seconds(interval)
        if elapsed < target { return target - elapsed }
        // 漏 Pong 后上次活动时间仍然过期，必须留出重试间隔，避免空转。
        return frameGrace.retryDelay(interval: target, now: now)
    }

    private func performHeartbeatCheckIfIdle(epoch: UInt64, interval: TimeInterval, timeout: TimeInterval) async -> Bool {
        guard isConnected, isInitialized, connectionEpoch == epoch else {
            return false
        }
        if lastInboundActivity.duration(to: .now) < .seconds(interval) {
            return true
        }
        return await runSingleFlightLivenessProbe(epoch: epoch, timeout: timeout) != .failed
    }

    private func triggerReadOnlyTimeoutLivenessProbe() {
        guard isConnected, isInitialized else { return }
        let epoch = connectionEpoch
        let timeout = readOnlyTimeoutProbeTimeout
        if activeLivenessProbe != nil { return }
        Task { [weak self] in
            _ = await self?.runSingleFlightLivenessProbe(epoch: epoch, timeout: timeout)
        }
    }

    private func runSingleFlightLivenessProbe(epoch: UInt64, timeout: TimeInterval) async -> ProbeResult {
        guard isConnected, isInitialized, connectionEpoch == epoch else { return .failed }
        if let existing = activeLivenessProbe {
            return await existing.task.value
        }
        nextLivenessProbeID &+= 1
        let probeID = nextLivenessProbeID
        let transport = self.transport
        let activity = lastInboundActivity
        let probeTask = Task<ProbeResult, Never> { [weak self] in
            do {
                try await transport.sendPing(timeout: timeout)
                guard !Task.isCancelled else { return .failed }
                return await self?.recordLivenessProbeSucceeded(epoch: epoch, probeID: probeID) ?? .failed
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return .failed }
                return await self?.handleProbeFailure(error, epoch: epoch, activity: activity) ?? .failed
            }
        }
        activeLivenessProbe = (id: probeID, task: probeTask)
        let result = await probeTask.value
        if activeLivenessProbe?.id == probeID {
            activeLivenessProbe = nil
        }
        return result
    }

    private func recordLivenessProbeSucceeded(epoch: UInt64, probeID: UInt64) -> ProbeResult {
        guard isConnected, isInitialized, connectionEpoch == epoch else { return .failed }
        if activeLivenessProbe?.id == probeID {
            activeLivenessProbe = nil
        }
        lastInboundActivity = .now
        return .verified
    }

    private func handleProbeFailure(
        _ error: Error, epoch: UInt64, activity: ContinuousClock.Instant
    ) -> ProbeResult {
        guard isConnected, connectionEpoch == epoch else { return .failed }
        if (error as? URLError)?.code == .timedOut {
            // 探测期间可能已收到完整帧，或刚开始新的请求。取消、超时、已收到 ACK 的请求不再保护。
            if lastInboundActivity != activity { return .deferred }
            let oldestWrite = pendingResponses.values.compactMap { pending in
                pending.acknowledgedResponse == nil ? pending.phase.writeStartedAt : nil
            }.min()
            if frameGrace.protectsPendingFrame(oldestWrite: oldestWrite, now: .now) { return .deferred }
        }
        let wrapped = (error as? CodexAppServerConnectionError) ?? .transport(error)
        markDisconnected(with: wrapped)
        return .failed
    }

    private func cancelLivenessTasks() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        activeLivenessProbe?.task.cancel()
        activeLivenessProbe = nil
    }

    private func sendRequestEnvelope(
        _ request: CodexAppServerRequest,
        allowBeforeInitialized: Bool,
        timeout: TimeInterval? = nil,
        localTurnPageID: UUID? = nil,
        confirmThreadPermissions: Bool = false,
        preservesCancellation: Bool = false
    ) async throws -> CodexAppServerJSONValue? {
        guard isConnected else {
            throw CodexAppServerConnectionError.disconnected
        }
        guard allowBeforeInitialized || isInitialized else {
            throw CodexAppServerConnectionError.notInitialized
        }
        guard pendingResponses[request.id] == nil else {
            throw CodexAppServerConnectionError.duplicateRequestID(request.id)
        }

        let timeoutNanoseconds = timeout.map { UInt64(max(0.1, $0) * 1_000_000_000) } ?? requestTimeoutNanoseconds
        let isSessionListRPC = request.method == "thread/list"
        let capturedRPCContext = isSessionListRPC ? WorkspaceSwipeSignpost.rpcContext : nil
        if Task.isCancelled {
            if isSessionListRPC {
                WorkspaceSwipeSignpost.recordCancel(
                    layer: .pageTask,
                    mode: capturedRPCContext?.mode,
                    workspaceID: capturedRPCContext?.workspaceID,
                    runtime: capturedRPCContext?.runtime,
                    cause: .cancelledBeforeSend
                )
            }
            throw CancellationError()
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let timeoutTask = Task { [timeoutNanoseconds] in
                    try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                    self.timeoutRequest(id: request.id)
                }
                pendingResponses[request.id] = PendingCodexAppServerResponse(
                    method: request.method,
                    threadID: request.params?["threadId"]?.stringValue,
                    localTurnPageID: localTurnPageID,
                    continuation: continuation,
                    timeoutTask: timeoutTask,
                    preservesCancellation: preservesCancellation,
                    phase: .registered,
                    expectedThreadSettings: confirmThreadPermissions ? request.params?.objectValue : nil,
                    // 上游不为相同设置重复发通知。已有服务端快照匹配时只需等待 ACK，
                    // 否则新建后的首条消息和连续使用同一权限都会等到超时。
                    settingsApplied: confirmThreadPermissions && request.params?.objectValue.map { expected in
                        guard let threadID = expected["threadId"]?.stringValue,
                              let settings = confirmedThreadSettings[threadID] else { return false }
                        return threadPermissionsMatch(expected: expected, settings: settings)
                    } == true,
                    rpcContext: capturedRPCContext
                )
                // cancellation handler 可能先于 actor 上的注册任务执行。注册后再读一次当前
                // Task 状态，封住“handler 已返回、随后仍发送”的窗口。
                guard !Task.isCancelled else {
                    cancelPendingRequest(id: request.id)
                    return
                }
                Task {
                    #if DEBUG
                    if let hook = self.beforeBeginSendingHookForTesting {
                        await hook()
                    }
                    #endif
                    guard self.beginSendingRequest(id: request.id) else {
                        return
                    }
                    let epoch = self.connectionEpoch
                    do {
                        try await self.sendEncodedRequest(request)
                    } catch {
                        guard self.connectionEpoch == epoch else { return }
                        let wrapped = CodexAppServerConnectionError.transport(error)
                        self.failPendingRequest(id: request.id, error: wrapped)
                        self.markDisconnected(with: wrapped)
                    }
                }
            }
        } onCancel: {
            Task {
                await self.cancelPendingRequest(id: request.id)
            }
        }
    }

    private func beginSendingRequest(id: CodexAppServerRequestID) -> Bool {
        guard var pending = pendingResponses[id] else {
            return false
        }
        pending.phase = .writeStarted(at: .now)
        pendingResponses[id] = pending
        return true
    }

    private func markThreadListRPCSending(
        id: CodexAppServerRequestID,
        method: String
    ) -> (
        token: WorkspaceSwipeSignpost.IntervalToken?,
        rpcContext: WorkspaceSwipeSignpost.RPCContext?,
        observationBox: ThreadListObservationBox?
    ) {
        guard method == "thread/list" else { return (nil, nil, nil) }
        if var pending = pendingResponses[id] {
            let token = WorkspaceSwipeSignpost.beginRPC(
                method: pending.method,
                context: pending.rpcContext,
                fallbackRuntime: "unknown"
            )
            let box = ThreadListObservationBox(state: .sendingInFlight)
            pending.rpcSignpostToken = token
            pending.threadListObservation = box
            pendingResponses[id] = pending
            return (token, pending.rpcContext, box)
        }
        let token = WorkspaceSwipeSignpost.beginRPC(
            method: method,
            context: nil,
            fallbackRuntime: "unknown"
        )
        return (token, nil, nil)
    }

    private static func underlyingCancellationError(from error: Error) -> Error? {
        if isCancellationError(error) {
            return error
        }
        if case CodexAppServerConnectionError.transport(let underlying) = error,
           isCancellationError(underlying) {
            return underlying
        }
        return nil
    }

    /// 识别底层明确返回的取消，保留同时到达的真实失败和已发送请求的未知结果。
    nonisolated static func isExplicitCancellation(_ error: Error) -> Bool {
        var current = error
        for _ in 0..<8 {
            if isCancellationError(current) { return true }
            if case CodexAppServerConnectionError.transport(let underlying) = current {
                current = underlying
            } else if let underlying = (current as NSError).userInfo[NSUnderlyingErrorKey] as? Error {
                current = underlying
            } else {
                return false
            }
        }
        return isCancellationError(current)
    }

    private static func recordThreadListTransportCancel(
        token: WorkspaceSwipeSignpost.IntervalToken?,
        context: WorkspaceSwipeSignpost.RPCContext?,
        cancellationError: Error
    ) {
        WorkspaceSwipeSignpost.recordTransportCancelEndingRPC(
            token: token,
            mode: context?.mode,
            workspaceID: context?.workspaceID,
            runtime: context?.runtime ?? "unknown",
            cause: cancellationError is CancellationError ? .requestCancelled : .transportAborted
        )
    }

    private static func recordThreadListDeferredTransportCancel(
        token: WorkspaceSwipeSignpost.IntervalToken?,
        context: WorkspaceSwipeSignpost.RPCContext?,
        cancellationError: Error
    ) {
        WorkspaceSwipeSignpost.recordDeferredTransportCancel(
            token: token,
            mode: context?.mode,
            workspaceID: context?.workspaceID,
            runtime: context?.runtime ?? "unknown",
            cause: cancellationError is CancellationError ? .requestCancelled : .transportAborted
        )
    }

    private func cancelPendingRequest(id: CodexAppServerRequestID) {
        guard let pending = pendingResponses.removeValue(forKey: id) else {
            return
        }
        pending.timeoutTask.cancel()
        if pending.method == "thread/list", pending.threadListObservation?.state != .settled {
            pending.threadListObservation?.state = .settled
            // 仅移除本地 pending 并恢复等待者，未取消底层 `transport.send` 任务，故归类为 `local_wait`。
            let wasWriteStarted = pending.phase.writeStartedAt != nil
            WorkspaceSwipeSignpost.recordCancel(
                layer: .localWait,
                mode: pending.rpcContext?.mode,
                workspaceID: pending.rpcContext?.workspaceID,
                runtime: pending.rpcContext?.runtime,
                cause: wasWriteStarted ? .localWaitCancelled : .cancelledBeforeSend
            )
            WorkspaceSwipeSignpost.endRPC(pending.rpcSignpostToken, outcome: .localWaitCancelled)
        }
        switch pending.phase {
        case .writeStarted where !pending.preservesCancellation:
            pending.continuation.resume(throwing: CodexAppServerConnectionError.outcomeUnknown(
                method: pending.method,
                id: id,
                cause: L10n.text("ui.request_cancelled_after_sending")
            ))
        case .registered, .writeStarted:
            pending.continuation.resume(throwing: CancellationError())
        }
    }

    private func sendEncodedRequest(_ request: CodexAppServerRequest) async throws {
        let data = try encoder.encode(request)
        let payload = String(decoding: data, as: UTF8.self)
        // 仅在编码成功、真正调用 `transport.send` 时计入实发 RPC，编码失败不得计入。
        let isThreadList = request.method == "thread/list"
        let sendMark = markThreadListRPCSending(id: request.id, method: request.method)
        #if DEBUG
        defer {
            if isThreadList {
                onThreadListSendHandledForTesting?()
            }
        }
        #endif
        do {
            try await transport.send(payload)
            guard isThreadList else { return }
            if let box = sendMark.observationBox {
                switch box.state {
                case .sendingInFlight:
                    box.state = .sendCompleted
                case .awaitingSendResult:
                    // 连接已因非取消错误先收口并结束区间；send 正常返回时补记普通错误一次。
                    box.state = .settled
                    WorkspaceSwipeSignpost.recordDeferredRPCOutcome(sendMark.token, outcome: .err)
                case .sendCompleted, .settled:
                    break
                }
            } else {
                WorkspaceSwipeSignpost.endRPC(sendMark.token, outcome: .localWaitCancelled)
            }
        } catch {
            if isThreadList {
                if let box = sendMark.observationBox {
                    switch box.state {
                    case .sendingInFlight:
                        box.state = .settled
                        if let cancelError = Self.underlyingCancellationError(from: error) {
                            Self.recordThreadListTransportCancel(
                                token: sendMark.token,
                                context: sendMark.rpcContext,
                                cancellationError: cancelError
                            )
                        } else {
                            WorkspaceSwipeSignpost.endRPC(sendMark.token, outcome: .err)
                        }
                    case .awaitingSendResult:
                        // 连接已因非取消错误先收口并立即结束区间（activeIntervalCount 已归零）；
                        // 结合 send 的最终结果一次性补记归因，不再次结束区间。
                        box.state = .settled
                        if let cancelError = Self.underlyingCancellationError(from: error) {
                            Self.recordThreadListDeferredTransportCancel(
                                token: sendMark.token,
                                context: sendMark.rpcContext,
                                cancellationError: cancelError
                            )
                        } else {
                            WorkspaceSwipeSignpost.recordDeferredRPCOutcome(sendMark.token, outcome: .err)
                        }
                    case .sendCompleted, .settled:
                        // 已由响应、超时、local_wait 或明确取消断连收口，不得覆写或重复计数。
                        break
                    }
                } else {
                    WorkspaceSwipeSignpost.endRPC(sendMark.token, outcome: .localWaitCancelled)
                }
            } else {
                WorkspaceSwipeSignpost.endRPC(sendMark.token, outcome: .err)
            }
            throw error
        }
    }

    private func sendResponse(_ response: CodexAppServerResponse) async throws {
        try await sendEncoded(response)
    }

    /// notification 与 response 的发送此前各写了一遍相同流程：连接检查、编码、
    /// 失败时统一包装成 transport 错误并标记断连。这里只保留一份。
    private func sendEncoded<Value: Encodable>(_ value: Value) async throws {
        guard isConnected else {
            throw CodexAppServerConnectionError.disconnected
        }
        let data = try encoder.encode(value)
        let epoch = connectionEpoch
        do {
            try await transport.send(String(decoding: data, as: UTF8.self))
        } catch {
            let wrapped = CodexAppServerConnectionError.transport(error)
            if connectionEpoch == epoch { markDisconnected(with: wrapped) }
            throw wrapped
        }
    }

    private func handleInboundText(_ text: String) {
        lastInboundActivity = .now
        do {
            let frame = try decoder.decode(CodexInboundFrame.self, from: Data(text.utf8))
            switch frame.message {
            case .response(let response):
                if let pending = pendingResponses[response.id] {
                    revokeNonCompletedHistoryTurnsIfNeeded(response: response, pending: pending)
                    if !frame.blocks.isEmpty {
                        recordArtifactBlocks(frame, method: pending.method)
                    }
                }
                resolve(response)
            case .notification(let notification):
                if handshakeReplayHandler != nil, notification.replaySequence != nil {
                    observeHandshakeReplay(bytes: text.utf8.count)
                }
                revokeA2UITurnIfNeeded(for: notification)
                if !frame.blocks.isEmpty { recordArtifactBlocks(frame, method: nil) }
                confirmAppliedThreadPermissions(notification)
                notificationContinuation?.yield(.notification(notification))
            case .serverRequest(let request):
                serverRequestContinuation?.yield(request)
            }
        } catch {
            markDisconnected(with: CodexAppServerConnectionError.decoding(error))
        }
    }

    private func recordArtifactBlocks(_ frame: CodexInboundFrame, method: String?) {
        guard let provider = htmlCatalog?.runtimeProvider,
              let granted = htmlCatalog?.record(frame, method: method),
              !granted.isEmpty else {
            return
        }
        for descriptor in granted {
            noteNewerTurn(sessionID: descriptor.sessionID, turnID: descriptor.item.turnID)
        }
        a2uiEventHandler?(.granted(runtimeProvider: provider, descriptors: granted))
    }

    /// 镜像网关的实时吊销：回合进入 failed/interrupted 或收到非重试 error 时立即作废该回合的 A2UI 授权。
    private func revokeA2UITurnIfNeeded(for notification: CodexAppServerNotification) {
        guard let provider = htmlCatalog?.runtimeProvider,
              htmlCatalog?.allowsA2UI == true,
              let params = notification.params?.objectValue else { return }
        let threadID = params["threadId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let turnID = (params["turn"]?["id"]?.stringValue ?? params["turnId"]?.stringValue)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !threadID.isEmpty, !turnID.isEmpty else { return }

        switch notification.method {
        case "turn/started":
            noteNewerTurn(sessionID: threadID, turnID: turnID)
        case "error":
            guard params["willRetry"]?.boolValue != true else { return }
            noteNewerTurn(sessionID: threadID, turnID: turnID)
            _ = htmlCatalog?.revokeA2UITurn(sessionID: threadID, turnID: turnID)
            a2uiEventHandler?(.revokedTurn(runtimeProvider: provider, sessionID: threadID, turnID: turnID))
        case "turn/completed":
            let rawStatus = params["turn"]?["status"]?.stringValue ?? params["status"]?.stringValue
            let status = rawStatus?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !status.isEmpty else { return }
            noteNewerTurn(sessionID: threadID, turnID: turnID)
            guard status != "completed" else { return }
            _ = htmlCatalog?.revokeA2UITurn(sessionID: threadID, turnID: turnID)
            a2uiEventHandler?(.revokedTurn(runtimeProvider: provider, sessionID: threadID, turnID: turnID))
        default:
            break
        }
    }

    private func revokeNonCompletedHistoryTurnsIfNeeded(
        response: CodexAppServerResponse,
        pending: PendingCodexAppServerResponse
    ) {
        guard response.error == nil,
              let provider = htmlCatalog?.runtimeProvider,
              htmlCatalog?.allowsA2UI == true,
              let threadID = pending.threadID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !threadID.isEmpty,
              let result = response.result else { return }
        let turns: [CodexAppServerJSONValue]?
        switch pending.method {
        case "thread/turns/list":
            // 分页响应没有 threadId，按匹配的请求限定撤销范围。
            if let id = pending.localTurnPageID, result["mimiHistoryPage"] != nil {
                // 清单是状态的时间边界；REST 下载结束时可能已收到新授权。
                if chunkedTurnPages.count == 32 { chunkedTurnPages.removeFirst() }
                chunkedTurnPages.append(ChunkedTurnPage(id: id, sessionID: threadID))
                return
            }
            turns = result["data"]?.arrayValue
        case "thread/read", "thread/resume":
            if let id = result["thread"]?["id"]?.stringValue, !id.isEmpty, id != threadID { return }
            turns = result["thread"]?["turns"]?.arrayValue
        default:
            return
        }
        guard let turns else { return }
        for turn in turns {
            applyHistoryTurn(turn, sessionID: threadID, provider: provider)
        }
    }

    /// 分块页只用于撤销；不能从正文或重组结果中补造授权。清单按 WS 到达顺序登记，
    /// 后到的页先下载完时，只覆盖同一会话、同一回合的更早清单。
    func finishChunkedTurnPage(_ id: UUID, value: CodexAppServerJSONValue?) {
        guard let index = chunkedTurnPages.firstIndex(where: { $0.id == id }) else { return }
        let page = chunkedTurnPages.remove(at: index)
        guard !Task.isCancelled, isReadyForRequests(), let provider = htmlCatalog?.runtimeProvider,
              let object = value?.objectValue, let turns = object["data"]?.arrayValue, turns.count == 1,
              (try? CodexAppServerSessionRuntime.validatedHistoryTurnsPage(object)) != nil else { return }
        let turn = turns[0]
        for scope in [object["threadId"], turn["threadId"]] {
            if let scope, scope != .null, scope != .string(""), scope != .string(page.sessionID) { return }
        }
        applyHistoryTurn(turn, sessionID: page.sessionID, provider: provider, page: page, before: index)
    }

    private func applyHistoryTurn(
        _ turn: CodexAppServerJSONValue, sessionID: SessionID, provider: String,
        page: ChunkedTurnPage? = nil, before index: Int? = nil
    ) {
        guard let turnID = turn["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !turnID.isEmpty, page?.newerTurns.contains(turnID) != true,
              let status = turn["status"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !status.isEmpty else { return }
        noteNewerTurn(sessionID: sessionID, turnID: turnID, before: index)
        guard status != "completed" else { return }
        // 即使底层授权已因过期被驱逐，上层仍可能保留已加载的卡片或确认预览。
        htmlCatalog?.revokeA2UITurn(sessionID: sessionID, turnID: turnID)
        a2uiEventHandler?(.revokedTurn(runtimeProvider: provider, sessionID: sessionID, turnID: turnID))
    }

    private func noteNewerTurn(sessionID: SessionID, turnID: TurnID, before index: Int? = nil) {
        for i in (0..<(index ?? chunkedTurnPages.count)).reversed() where chunkedTurnPages[i].sessionID == sessionID {
            // 超出目录容量就放弃旧清单，不能遗忘较新的授权后再按旧状态撤销。
            if turnID.utf8.count > 256 || chunkedTurnPages[i].newerTurns.count >= 256 {
                chunkedTurnPages.remove(at: i)
            } else {
                chunkedTurnPages[i].newerTurns.insert(turnID)
            }
        }
    }

    private func resolve(_ response: CodexAppServerResponse) {
        if response.id == .null {
            markDisconnected(with: CodexAppServerConnectionError.appServer(
                response.error ?? CodexAppServerError(code: -32600, message: "JSON-RPC response id is null", data: nil)
            ))
            return
        }
        if let error = response.error,
           error.data?.objectValue?["response_to_server_request"]?.boolValue == true {
            // server request 的 response 是 fire-and-forget，不在 pendingResponses
            // 中。gateway 拒绝它时转成私有通知，让 runtime 恢复审批/输入卡片，
            // 避免界面显示“已发送”而实际 owning runtime 没有收到。
            let requestID: CodexAppServerJSONValue
            switch response.id {
            case .int(let value): requestID = .int(value)
            case .string(let value): requestID = .string(value)
            case .null: requestID = .null
            }
            var params = error.data?.objectValue ?? [:]
            params["requestId"] = requestID
            params["message"] = .string(error.message)
            notificationContinuation?.yield(.notification(CodexAppServerNotification(
                method: "_mimi/serverRequestResponse/rejected",
                params: .object(params)
            )))
            return
        }
        guard var pending = pendingResponses[response.id] else {
            return
        }
        if response.error == nil,
           ["thread/start", "thread/resume", "thread/fork"].contains(pending.method),
           let result = response.result?.objectValue,
           let threadID = result["thread"]?["id"]?.stringValue {
            var settings = result.filter { key, _ in
                ["cwd", "approvalPolicy", "approvalsReviewer", "activePermissionProfile"].contains(key)
            }
            settings["sandboxPolicy"] = result["sandbox"]
            confirmedThreadSettings[threadID] = settings
        }
        // settings/update 的空响应只确认入队。权限快照到达前继续使用原请求的
        // 超时、取消和断线处理，避免消息在权限尚未确认时进入共享队列。
        if response.error == nil, pending.expectedThreadSettings != nil, !pending.settingsApplied {
            pending.acknowledgedResponse = response
            pendingResponses[response.id] = pending
            return
        }
        // 具名 AGY 连接可能在 initialize 前收到数千条积压通知。RPC 已有回包时，
        // 通知泵仍可能在投影旧回合。按接收顺序排入屏障，沿用原请求的超时、取消和断线清理。
        if ordersAgySnapshots, pending.method == "thread/resume" || pending.method == "thread/turns/list" {
            guard pending.acknowledgedResponse == nil else { return }
            pending.acknowledgedResponse = response
            pendingResponses[response.id] = pending
            let pageID = response.error == nil ? pending.localTurnPageID : nil
            guard case .enqueued = notificationContinuation?.yield(.orderedResponse(response.id, pageID: pageID)) else {
                failPendingRequest(id: response.id, error: CodexAppServerConnectionError.disconnected)
                return
            }
            return
        }
        completeResponse(response)
    }

    func releaseOrderedResponse(_ id: CodexAppServerRequestID) {
        guard isConnected, !Task.isCancelled,
              let response = pendingResponses[id]?.acknowledgedResponse else { return }
        completeResponse(response)
    }

    private func completeResponse(_ response: CodexAppServerResponse) {
        guard let pending = pendingResponses.removeValue(forKey: response.id) else { return }
        pending.threadListObservation?.state = .settled
        pending.timeoutTask.cancel()
        if let error = response.error {
            WorkspaceSwipeSignpost.endRPC(
                pending.rpcSignpostToken,
                outcome: error.code == -32080 ? .rateLimited : .err
            )
            pending.continuation.resume(throwing: CodexAppServerConnectionError.appServer(error))
        } else {
            WorkspaceSwipeSignpost.endRPC(pending.rpcSignpostToken, outcome: .ok)
            pending.continuation.resume(returning: response.result)
        }
    }

    private func confirmAppliedThreadPermissions(_ notification: CodexAppServerNotification) {
        guard notification.method == "thread/settings/updated",
              let params = notification.params?.objectValue,
              let threadID = params["threadId"]?.stringValue,
              let settings = params["threadSettings"]?.objectValue else { return }
        confirmedThreadSettings[threadID] = settings
        for (id, var pending) in pendingResponses {
            guard let expected = pending.expectedThreadSettings,
                  expected["threadId"] == .string(threadID) else { continue }
            pending.settingsApplied = threadPermissionsMatch(expected: expected, settings: settings)
            pendingResponses[id] = pending
            // 通知可能先于 ACK 到达；两者都收到后才兑现原请求。
            if pending.settingsApplied, let response = pending.acknowledgedResponse { resolve(response) }
        }
    }

    private func threadPermissionsMatch(
        expected: [String: CodexAppServerJSONValue],
        settings: [String: CodexAppServerJSONValue]
    ) -> Bool {
        guard expected["cwd"] == nil || settings["cwd"] == expected["cwd"],
              ["approvalPolicy", "approvalsReviewer"].allSatisfy({ key in
                  expected[key] == nil || settings[key] == expected[key]
              }) else { return false }
        if let profile = expected["permissions"], settings["activePermissionProfile"]?["id"] != profile {
            return false
        }
        guard let sandbox = expected["sandboxPolicy"]?.objectValue else { return true }
        guard let actual = settings["sandboxPolicy"]?.objectValue,
              actual["type"] == sandbox["type"] else { return false }
        // full access 没有 networkAccess 字段；其余模式按协议补齐 false 默认值。
        if sandbox["type"] != .string("dangerFullAccess"),
           (actual["networkAccess"] ?? .bool(false)) != (sandbox["networkAccess"] ?? .bool(false)) {
            return false
        }
        if sandbox["type"] == .string("workspaceWrite") {
            // 上游会从 writableRoots 中去掉隐含可写的 cwd，比较时补回。
            let cwdRoots = [expected["cwd"]?.stringValue].compactMap { $0 }
            let expectedRoots = Set((sandbox["writableRoots"]?.arrayValue?.compactMap(\.stringValue) ?? []) + cwdRoots)
            let actualRoots = Set((actual["writableRoots"]?.arrayValue?.compactMap(\.stringValue) ?? []) + cwdRoots)
            guard expectedRoots == actualRoots,
                  ["excludeSlashTmp", "excludeTmpdirEnvVar"].allSatisfy({ key in
                      (actual[key] ?? .bool(false)) == (sandbox[key] ?? .bool(false))
                  }) else { return false }
        }
        return true
    }

    private func timeoutRequest(id: CodexAppServerRequestID) {
        guard let pending = pendingResponses.removeValue(forKey: id) else {
            return
        }
        pending.threadListObservation?.state = .settled
        WorkspaceSwipeSignpost.endRPC(pending.rpcSignpostToken, outcome: .err)
        switch pending.phase {
        case .registered:
            pending.continuation.resume(throwing: CodexAppServerConnectionError.timeout(method: pending.method, id: id))
        case .writeStarted:
            pending.continuation.resume(throwing: CodexAppServerConnectionError.outcomeUnknown(
                method: pending.method,
                id: id,
                cause: L10n.text("ui.request_timed_out_after_sending")
            ))
        }
        if Self.readOnlyTimeoutProbeMethods.contains(pending.method) {
            triggerReadOnlyTimeoutLivenessProbe()
        }
    }

    private func failPendingRequest(id: CodexAppServerRequestID, error: Error) {
        guard let pending = pendingResponses.removeValue(forKey: id) else {
            return
        }
        pending.threadListObservation?.state = .settled
        pending.timeoutTask.cancel()
        WorkspaceSwipeSignpost.endRPC(pending.rpcSignpostToken, outcome: .err)
        pending.continuation.resume(throwing: failureForPending(pending, id: id, underlying: error))
    }

    private func failAllPending(with error: Error) {
        confirmedThreadSettings.removeAll(keepingCapacity: false)
        let pending = pendingResponses
        pendingResponses.removeAll(keepingCapacity: false)
        for (id, item) in pending {
            item.timeoutTask.cancel()
            if item.method == "thread/list" {
                guard let box = item.threadListObservation else {
                    // 尚未进入 `transport.send`（实发数为 0），不得记 `transport` 取消，亦不误报 `page_task`；
                    // 明确取消错误按发送前取消（`cancelled_before_send`）归类并以非 transport 结果收口。
                    if Self.underlyingCancellationError(from: error) != nil {
                        WorkspaceSwipeSignpost.recordCancel(
                            layer: .localWait,
                            mode: item.rpcContext?.mode,
                            workspaceID: item.rpcContext?.workspaceID,
                            runtime: item.rpcContext?.runtime ?? "unknown",
                            cause: .cancelledBeforeSend
                        )
                        WorkspaceSwipeSignpost.endRPC(item.rpcSignpostToken, outcome: .localWaitCancelled)
                    } else {
                        WorkspaceSwipeSignpost.endRPC(item.rpcSignpostToken, outcome: .err)
                    }
                    item.continuation.resume(throwing: failureForPending(item, id: id, underlying: error))
                    continue
                }
                switch box.state {
                case .sendingInFlight:
                    if let cancelError = Self.underlyingCancellationError(from: error) {
                        box.state = .settled
                        Self.recordThreadListTransportCancel(
                            token: item.rpcSignpostToken,
                            context: item.rpcContext,
                            cancellationError: cancelError
                        )
                    } else {
                        // 发送仍在途且断连错误非取消：立即结束区间（activeIntervalCount 归零），
                        // 暂不累加结果计数，待 send 返回/抛错后通过共享盒子一次性归因。
                        box.state = .awaitingSendResult
                        WorkspaceSwipeSignpost.endRPCDeferringOutcome(item.rpcSignpostToken)
                    }
                case .sendCompleted:
                    box.state = .settled
                    if let cancelError = Self.underlyingCancellationError(from: error) {
                        Self.recordThreadListTransportCancel(
                            token: item.rpcSignpostToken,
                            context: item.rpcContext,
                            cancellationError: cancelError
                        )
                    } else {
                        WorkspaceSwipeSignpost.endRPC(item.rpcSignpostToken, outcome: .err)
                    }
                case .awaitingSendResult, .settled:
                    break
                }
            } else {
                WorkspaceSwipeSignpost.endRPC(item.rpcSignpostToken, outcome: .err)
            }
            item.continuation.resume(throwing: failureForPending(item, id: id, underlying: error))
        }
    }

    private func failureForPending(
        _ pending: PendingCodexAppServerResponse,
        id: CodexAppServerRequestID,
        underlying error: Error
    ) -> Error {
        guard case .writeStarted = pending.phase else {
            return error
        }
        // 凭证被拒是明确结论，不是"结果未知"：握手 401/403 时请求根本没有被接受。
        // 包成 outcomeUnknown 会同时丢掉 invalidatesCredentials 和被拒指纹，
        // 让上层把过期 token 当成可重试的网关故障而不是提示重新配对。
        if isCredentialInvalidatingError(error) {
            return error
        }
        // 在 initialize 阶段，网关可能以 id=null 明确拒绝建立通道。
        // 保留 bridgeStatus 等结构化原因，已开始写入的业务请求仍须按结果未知处理。
        if pending.method == "initialize", case CodexAppServerConnectionError.appServer = error {
            return error
        }
        // URLSession 可能在 initialize 已开始发送后才报告 HTTP Upgrade 被拒。
        // 426 明确表示握手未建立，保留类型供预检拦住迟到的业务响应。
        if pending.method == "initialize",
           case CodexAppServerConnectionError.transport(let underlying) = error,
           case AgentAPIError.server(status: 426, message: _) = underlying {
            return error
        }
        if pending.preservesCancellation, Self.isExplicitCancellation(error) {
            return error
        }
        return CodexAppServerConnectionError.outcomeUnknown(
            method: pending.method,
            id: id,
            cause: error.localizedDescription
        )
    }

    /// transport.close() 作用于执行时的 socket。先等在途建连退出，再关闭一次，下一代才能复用 transport。
    private func startClosingTransport() {
        let opening: Task<Void, Error>?
        switch transportState {
        case .idle, .closing:
            return
        case .opening(let task):
            task.cancel()
            opening = task
        case .connected:
            opening = nil
        }
        let close = Task { [transport] in
            _ = await opening?.result
            await transport.close()
        }
        transportState = .closing(epoch: connectionEpoch, task: close)
    }

    private func markDisconnected(with error: Error) {
        startClosingTransport()
        receiveTask?.cancel()
        receiveTask = nil
        invalidateArtifactReads()
        cancelLivenessTasks()
        connectionEpoch &+= 1
        let clearedProvider = htmlCatalog?.runtimeProvider
        htmlCatalog = nil
        handshakeReplayHandler = nil
        isInitialized = false
        failAllPending(with: error)
        finishInboundStreams()
        if let clearedProvider {
            a2uiEventHandler?(.cleared(runtimeProvider: clearedProvider))
        }
    }

    private func finishInboundStreams() {
        notificationContinuation?.finish()
        notificationContinuation = nil
        serverRequestContinuation?.finish()
        serverRequestContinuation = nil
    }

    private func nextRequestID() -> CodexAppServerRequestID {
        .int(CodexAppServerRequestIDAllocator.allocate())
    }
}
