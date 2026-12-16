import Foundation

/// 宿主级 `$events` 观察者。
///
/// ## 为什么必须独立于会话页面
///
/// `$events` 是**宿主级**通道（契约 D5）：别的会话、子 Agent、Harness Web 发出的
/// 审批与追问都从这一条流下来，而且**可能在用户从未打开对应会话时到达**。
/// 把它挂在会话页面上会同时错两件事：
///
/// 1. **跨会话审批收不到。** 页面只为自己的 sessionID 发 UI 事件，别的会话的
///    交互登记进 store 之后没人展示。
/// 2. **切页面会把共享连接拆掉。** 中继规定一条移动连接只绑定一个 `$events`
///    生命周期，而取消 `$events` 会**关闭整条连接**并拒绝在同一连接上重开。
///    每换一次会话就退订一次，等于每换一次会话就重连一次，还会和后台会话订阅
///    抢占那唯一的名额。
///
/// 因此这一层由 `HarnessSessionAPIClient`（宿主）持有，生命周期与宿主一致；
/// 页面只持有自己会话的 follow 观察引用。
///
/// ## 它做什么、不做什么
///
/// 只做两件事：把瀑布登记进共享的 `HarnessInteractionStore`、把交互事件发给
/// **宿主级** 观察者（`onEvent`）。它不持有会话时间线、不建 journal、不写 UI 状态
/// ——那些仍是页面客户端与 Store 的职责。
@MainActor
final class HarnessHostEventObserver {

    /// 宿主级事件出口。与页面客户端分开：页面断开不应中断这条订阅。
    var onEvent: (@MainActor (AgentEvent) -> Void)?
    /// 宿主级连接状态。终止观察的失败交给装配层提示；连接中间态不得改写页面状态。
    var onStatus: ((WebSocketStatus) -> Void)?
    /// 一次应答被明确拒绝。
    ///
    /// `AgentEvent` 没有"交互失败"这一态（Codex 侧同样走回调），所以拒绝原因
    /// 单独回传，由上层决定提示还是回退卡片状态。
    /// 一次应答没有以"接受"收场时的回传。
    ///
    /// 必须带上**结论**而不只是文案：`rejected` 要恢复按钮让用户重试，
    /// `unknown` 必须保持锁定（重发可能让一次已生效的审批执行两次）。
    /// 上层若只看文案就无法区分这两者。
    var onInteractionRejected: ((_ sessionID: String, _ eventID: String, _ outcome: String, _ message: String) -> Void)?

    private let runtime: HarnessSessionRuntime
    private let interactionStore: HarnessInteractionStore
    private let recovery: HarnessRecoveryCoordinator
    private let frameDecoder: HarnessFrameDecoder

    /// `$events` 订阅的 streamId。整个宿主只有这一个。
    private(set) var eventsStreamID: String?
    private var consumeTask: Task<Void, Never>?
    private var runtimeGeneration: UInt64?
    private struct CarrierRetirement {
        let generation: UInt64
        let task: Task<Void, Never>
    }
    private var carrierRetirement: CarrierRetirement?
    /// 宿主代次。start/stop 各推进一次，用于拒绝迟到回调。
    private var generation: UInt64 = 0

    init(
        runtime: HarnessSessionRuntime,
        interactionStore: HarnessInteractionStore,
        recovery: HarnessRecoveryCoordinator,
        frameDecoder: HarnessFrameDecoder = HarnessFrameDecoder()
    ) {
        self.runtime = runtime
        self.interactionStore = interactionStore
        self.recovery = recovery
        self.frameDecoder = frameDecoder
    }

    /// 开始观察。幂等：已经在观察时不重复开订阅。
    ///
    /// 幂等是承重的——中继拒绝同一连接上的第二个 `$events`，重复调用会让宿主
    /// 拿一个必然失败的请求去换掉一条正在工作的订阅。
    /// 但幂等只应对"确实还在跑"的任务：观察循环退出时必须清掉自己的标记，
    /// 否则一次不可重试的失败之后，宿主再也起不来（标记还在，判断成重复启动）。
    func start() {
        guard consumeTask == nil else { return }
        generation &+= 1
        let lease = generation
        let retirement = carrierRetirement?.task
        consumeTask = Task { [weak self] in
            await retirement?.value
            await self?.observe(lease: lease)
            // 按自身租约清理：只有这个任务仍是当前任务时才清。
            // 无条件清会踩掉 `start()` 刚建的新任务，让新订阅再也无人管理。
            await self?.finishObservation(lease: lease)
        }
    }

    /// 观察循环结束后的收尾。只清属于自己的运行标记。
    private func finishObservation(lease: UInt64) {
        guard generation == lease else { return }
        consumeTask = nil
        eventsStreamID = nil
        runtimeGeneration = nil
    }

    /// 停止观察并退订。
    ///
    /// 只在宿主退役（切 host、凭据失效、App 关闭）时调用。**页面切换不得调用它**：
    /// 那正是"`$events` 绑在会话页面上"要修掉的形态。
    func stop() async {
        generation &+= 1
        consumeTask?.cancel()
        consumeTask = nil
        let connection = eventsStreamID == nil ? nil : runtimeGeneration
        eventsStreamID = nil
        runtimeGeneration = nil
        await waitForCarrierRetirement(beginCarrierRetirement(connection))
    }

    private func beginCarrierRetirement(_ connection: UInt64?) -> CarrierRetirement? {
        if let retirement = carrierRetirement, connection == nil || connection == retirement.generation {
            return retirement
        }
        guard let connection else { return nil }
        let previousRetirement = carrierRetirement?.task
        let task = Task { [runtime] in
            await previousRetirement?.value
            await runtime.retireHostEventsConnection(expectedGeneration: connection)
        }
        let retirement = CarrierRetirement(generation: connection, task: task)
        carrierRetirement = retirement
        return retirement
    }

    private func waitForCarrierRetirement(_ retirement: CarrierRetirement?) async {
        guard let retirement else { return }
        await retirement.task.value
        if carrierRetirement?.generation == retirement.generation { carrierRetirement = nil }
    }

    // MARK: - 观察循环

    private func observe(lease: UInt64) async {
        while isCurrent(lease: lease), !Task.isCancelled {
            var attemptedConnectionGeneration: UInt64?
            do {
                let connectionGeneration = try await runtime.connect()
                guard isCurrent(lease: lease) else { return }
                runtimeGeneration = connectionGeneration
                // 旧代次的卡片不得替新连接做决定；上游会在新连接上重投仍 pending 的。
                interactionStore.dropStaleGeneration(connectionGeneration)

                let streamID = await runtime.nextStreamID()
                try checkObservationCurrent(lease)
                attemptedConnectionGeneration = connectionGeneration
                eventsStreamID = streamID
                try await runtime.openStream(
                    streamID: streamID,
                    endpoint: HarnessWireEndpoint.events,
                    expectedGeneration: connectionGeneration
                )
                try await waitForReady(
                    streamID: streamID,
                    runtimeGeneration: connectionGeneration,
                    lease: lease
                )
                try checkObservationCurrent(lease)
                recovery.recordSuccess()
                onStatus?(.connected)

                try await consume(
                    streamID: streamID,
                    runtimeGeneration: connectionGeneration,
                    lease: lease
                )
            } catch is CancellationError {
                return
            } catch {
                guard isCurrent(lease: lease), !Task.isCancelled else { return }
                await waitForCarrierRetirement(beginCarrierRetirement(attemptedConnectionGeneration))
                guard isCurrent(lease: lease), !Task.isCancelled else { return }
                let transport = error as? HarnessTransportError ?? .closed
                switch recovery.decide(for: transport) {
                case .retry:
                    onStatus?(.connecting)
                    guard await recovery.waitForNextAttempt() else { return }
                case .pausedInBackground:
                    onStatus?(.failed(transport.diagnosticSummary))
                    return
                case .surface(let reason):
                    onStatus?(.failed(reason))
                    return
                }
            }
        }
    }

    private func waitForReady(
        streamID: String,
        runtimeGeneration: UInt64,
        lease: UInt64
    ) async throws {
        while true {
            let frame = try await nextFrame(
                streamID: streamID,
                runtimeGeneration: runtimeGeneration,
                lease: lease
            )
            try checkObservationCurrent(lease)
            switch frame {
            case .ready:
                return
            case .carrierError(let remote):
                throw HarnessTransportError.carrier(remote)
            case .carrierEnd:
                throw HarnessTransportError.closed
            default:
                try apply(frame)
            }
        }
    }

    private func consume(
        streamID: String,
        runtimeGeneration: UInt64,
        lease: UInt64
    ) async throws {
        while isCurrent(lease: lease), !Task.isCancelled {
            let frame = try await nextFrame(
                streamID: streamID,
                runtimeGeneration: runtimeGeneration,
                lease: lease
            )
            try checkObservationCurrent(lease)
            switch frame {
            case .carrierError(let remote):
                throw HarnessTransportError.carrier(remote)
            case .carrierEnd:
                throw HarnessTransportError.closed
            default:
                try apply(frame)
            }
        }
        throw CancellationError()
    }

    /// 从 runtime 的有界邮箱事件驱动取一帧，并交由后台 actor 脱离主线程解码。
    private func nextFrame(
        streamID: String,
        runtimeGeneration: UInt64,
        lease: UInt64
    ) async throws -> HarnessFrameDecoder.DecodedHostEventFrame {
        try checkObservationCurrent(lease)
        switch try await runtime.nextFrame(streamID: streamID, expectedGeneration: runtimeGeneration) {
        case .frame(let carrier):
            try checkObservationCurrent(lease)
            let decoded = try await frameDecoder.decodeHostEvent(carrier: carrier)
            try checkObservationCurrent(lease)
            return decoded
        case .continuityLost:
            // 丢帧检查与页面 follow 同等重要：待处理集合的状态完整性依赖**每一帧**。
            // 漏掉一条 waterfall 会让用户看不到一次授权请求；漏掉一条 cancel 或回执
            // 会让卡片停在错误状态。因此这里不能"继续消费一个已经不完整的状态"，
            // 必须如实失败并让上层重开订阅。
            throw HarnessTransportError.continuityLost("dropped frames on \(streamID)")
        case .closed:
            try checkObservationCurrent(lease)
            throw HarnessTransportError.closed
        }
    }

    private func isCurrent(lease: UInt64) -> Bool {
        generation == lease
    }

    private func checkObservationCurrent(_ lease: UInt64) throws {
        guard isCurrent(lease: lease), !Task.isCancelled else { throw CancellationError() }
    }

    // MARK: - 帧处理

    /// 处理一帧已离主线程解码的 `$events` 帧。
    ///
    /// 不做会话归属过滤——**这是这一层与页面客户端的根本区别**。瀑布按事件自身的
    /// `agentId` 归属（契约 §2.8：Harness 的 agent 注册表 id 等于会话 id），
    /// 登记与展示都按那个身份走，而不是按"当前打开的是哪个会话"。
    private func apply(_ frame: HarnessFrameDecoder.DecodedHostEventFrame) throws {
        switch frame {
        case .ready, .ignored, .carrierError, .carrierEnd:
            return

        case .waterfall(let waterfall):
            if let validation = HarnessInteractionAnswer.validate(waterfall: waterfall) {
                throw HarnessTransportError.unsupportedInteraction(validation.localizedMessage)
            }
            guard let eventID = waterfall.eventId?.trimmedNonEmpty,
                  let event = waterfall.event,
                  let request = waterfall.request,
                  let targetSessionID = waterfall.agentId?.trimmedNonEmpty,
                  let generation = runtimeGeneration else {
                throw HarnessTransportError.malformedResponse("waterfall has no attributable session")
            }
            _ = interactionStore.deliver(
                eventID: eventID,
                sessionID: targetSessionID,
                event: event,
                request: request,
                generation: generation
            )
            let context = HarnessInteractionProjection.Context(
                eventID: eventID,
                sessionID: targetSessionID,
                generation: generation
            )
            onEvent?(event == HarnessWireWaterfallEvent.approvalRequest
                ? HarnessInteractionProjection.approvalRequest(context, request: request)
                : HarnessInteractionProjection.questionRequest(context, request: request))

        case .cancel(let eventID):
            guard let generation = runtimeGeneration else {
                throw HarnessTransportError.malformedResponse("interaction cancel is missing eventId")
            }
            let existing = interactionStore.interaction(eventID: eventID)
            guard interactionStore.cancelExternally(eventID: eventID, generation: generation) else {
                return
            }
            guard let existing else { return }
            onEvent?(HarnessInteractionProjection.resolved(
                HarnessInteractionProjection.Context(
                    eventID: eventID,
                    sessionID: existing.sessionID,
                    generation: generation
                ),
                isQuestion: existing.isQuestion
            ))

        case .responded(let value):
            applyRespondAck(value)
        }
    }

    /// 应用一帧应答回执。**这是撤卡的唯一依据。**
    ///
    /// 中继在"上游已接受 / 明确拒绝 / 已由他端终结 / 结果未知"时发这一帧。
    /// 四种结论的动作**互不相同**，因此不能只看一个布尔值：
    ///
    /// - 接受 → 撤卡；
    /// - 他端终结 → 撤卡，但不声称本端回答获胜；
    /// - 明确拒绝 → 放回，允许用户改条件后重试；
    /// - 结果未知 → **保持锁定**，不重发、也不当成"没执行"。这一点最关键：
    ///   上游可能已经接受了这次应答，只是响应丢了；判成可重试会重复执行一次审批。
    private func applyRespondAck(_ value: HarnessStreamValue) {
        guard let eventID = value.raw["eventId"]?.stringValue?.trimmedNonEmpty,
              let generation = runtimeGeneration,
              let pending = interactionStore.interaction(eventID: eventID) else { return }

        let context = HarnessInteractionProjection.Context(
            eventID: eventID,
            sessionID: pending.sessionID,
            generation: generation
        )
        let outcome = value.raw["outcome"]?.stringValue?.trimmedNonEmpty

        switch outcome {
        case HarnessRespondOutcome.accepted, HarnessRespondOutcome.settled:
            // 两者都终结这张卡。`settled` 只额外说明"不是本端回答赢了"，
            // 但对卡片而言结果相同：不再可应答。
            interactionStore.resolve(eventID: eventID)
            onEvent?(HarnessInteractionProjection.resolved(context, isQuestion: pending.isQuestion))
            return

        case HarnessRespondOutcome.rejected:
            // 明确拒绝 = 没生效，放回让用户重试。
            interactionStore.releaseAfterExplicitFailure(eventID: eventID)
            onInteractionRejected?(
                pending.sessionID, eventID,
                HarnessRespondOutcome.rejected, Self.respondErrorMessage(value)
            )

        case HarnessRespondOutcome.unknown:
            // 结果未知：锁定并等待对账/重投。这里**不**调用
            // `releaseAfterExplicitFailure`，否则一次可能已生效的审批会被重复执行。
            interactionStore.markResponseUnknown(
                eventID: eventID,
                detail: Self.respondErrorMessage(value)
            )
            onInteractionRejected?(
                pending.sessionID, eventID,
                HarnessRespondOutcome.unknown, Self.respondErrorMessage(value)
            )

        default:
            // 认不出的结论不猜。保持现状（仍是 submitting），并如实提示——
            // 猜"接受"会撤掉一张可能还待处理的卡，猜"拒绝"会诱发重复提交。
            // 按 unknown 上报：上层不得据此解锁重发。
            onInteractionRejected?(
                pending.sessionID, eventID,
                HarnessRespondOutcome.unknown, Self.respondErrorMessage(value)
            )
        }
    }

    /// 从回执里取可读的错误文案。
    private static func respondErrorMessage(_ value: HarnessStreamValue) -> String {
        value.raw["error"]?["message"]?.stringValue?.trimmedNonEmpty
            ?? value.raw["error"]?["code"]?.stringValue?.trimmedNonEmpty
            ?? L10n.text("harness.interaction_response_rejected")
    }
}

// MARK: - 离主线程帧解码器（PR-2b）

/// 脱离 `@MainActor` 执行的 Harness 帧解码器。
///
/// 使用独立 `actor`（运行在 Swift 并发协作线程池，而非主线程），
/// 将载体判别与 `HarnessJSONValue` → 强类型 DTO 解码全部移出主线程，
/// 同时以 `HarnessJSONValueDecoder` 直接解码，消除 `JSONEncoder` → `JSONDecoder` 二次编解码。
actor HarnessFrameDecoder {
    enum DecodedHostEventFrame {
        case ready
        case waterfall(HarnessWaterfallRequest)
        case cancel(eventID: String)
        case responded(HarnessStreamValue)
        case ignored
        case carrierError(HarnessRemoteError)
        case carrierEnd
    }

    enum DecodedFollowFrame {
        case durableEvent(HarnessDurableEvent)
        case assistantStream(HarnessAssistantStreamFrame)
        case carrierError(HarnessRemoteError)
        case carrierEnd
    }

    enum DecodedFollowBatchItem {
        case frame(DecodedFollowFrame)
        case failure(Error)
    }

    private let onDecodeInvocation: (@Sendable () -> Void)?

    init(onDecodeInvocation: (@Sendable () -> Void)? = nil) {
        self.onDecodeInvocation = onDecodeInvocation
    }

    func decodeHostEvent(carrier: HarnessCarrierFrame) throws -> DecodedHostEventFrame {
        onDecodeInvocation?()
        guard let decoded = try HarnessCarrierDecoder.decode(frame: carrier) else {
            throw HarnessTransportError.malformedResponse("unattributable Harness carrier frame")
        }
        switch decoded.frame {
        case .carrierError(let remote):
            return .carrierError(remote)
        case .carrierEnd:
            return .carrierEnd
        case .value(let value):
            switch value.type {
            case HarnessWireFrame.ready:
                return .ready
            case HarnessWireFrame.waterfall:
                let waterfall = try HarnessJSONValueDecoder.decode(
                    HarnessWaterfallRequest.self,
                    from: value.raw,
                    label: "waterfall"
                )
                return .waterfall(waterfall)
            case HarnessWireFrame.cancel:
                guard let eventID = value.raw["eventId"]?.stringValue?.trimmedNonEmpty else {
                    throw HarnessTransportError.malformedResponse("interaction cancel is missing eventId")
                }
                return .cancel(eventID: eventID)
            case HarnessWireFrame.responded:
                return .responded(value)
            default:
                return .ignored
            }
        }
    }

    func decodeOpeningSnapshot(carrier: HarnessCarrierFrame) throws -> HarnessSnapshot {
        onDecodeInvocation?()
        guard let decoded = try HarnessCarrierDecoder.decode(frame: carrier) else {
            throw HarnessTransportError.malformedResponse("unattributable Harness carrier frame")
        }
        switch decoded.frame {
        case .value(let value) where value.type == HarnessWireFrame.snapshot:
            return try HarnessJSONValueDecoder.decode(
                HarnessSnapshot.self,
                from: value.raw,
                label: "opening snapshot"
            )
        case .value(let value):
            throw HarnessTransportError.malformedResponse(
                "session/follow first frame is \(value.type), expected snapshot"
            )
        case .carrierError(let remote):
            throw HarnessTransportError.carrier(remote)
        case .carrierEnd:
            throw HarnessTransportError.closed
        }
    }

    func decodeFollowBatch(carriers: [HarnessCarrierFrame]) -> [DecodedFollowBatchItem] {
        onDecodeInvocation?()
        return carriers.map { carrier in
            do {
                return .frame(try decodeFollowCarrier(carrier))
            } catch {
                return .failure(error)
            }
        }
    }

    private func decodeFollowCarrier(_ carrier: HarnessCarrierFrame) throws -> DecodedFollowFrame {
        guard let decoded = try HarnessCarrierDecoder.decode(frame: carrier) else {
            throw HarnessTransportError.malformedResponse("unattributable Harness carrier frame")
        }
        switch decoded.frame {
        case .carrierError(let remote):
            return .carrierError(remote)
        case .carrierEnd:
            return .carrierEnd
        case .value(let value):
            switch value.type {
            case HarnessWireFrame.durableEvent:
                guard let event = value.raw["event"] else {
                    throw HarnessTransportError.malformedResponse("durable frame is missing event")
                }
                return .durableEvent(try HarnessJSONValueDecoder.decode(
                    HarnessDurableEvent.self,
                    from: event,
                    label: "durable event"
                ))
            case HarnessWireFrame.assistantStream:
                guard let nested = value.raw["frame"], nested.objectValue != nil else {
                    throw HarnessTransportError.malformedResponse("assistant-stream frame is missing")
                }
                return .assistantStream(try HarnessJSONValueDecoder.decode(
                    HarnessAssistantStreamFrame.self,
                    from: nested,
                    label: "assistant-stream frame"
                ))
            default:
                throw HarnessTransportError.malformedResponse(
                    "unsupported session/follow value: \(value.type)"
                )
            }
        }
    }
}

// MARK: - 直接从 HarnessJSONValue 解码（消除二次 JSON 编解码）

/// 直接遍历 `HarnessJSONValue` 的 `Swift.Decoder`，无需先 `JSONEncoder().encode` 再 `JSONDecoder().decode`。
struct HarnessJSONValueDecoder: Decoder {
    let value: HarnessJSONValue
    let codingPath: [CodingKey]
    let userInfo: [CodingUserInfoKey: Any] = [:]

    static func decode<T: Decodable>(
        _ type: T.Type,
        from value: HarnessJSONValue,
        label: String
    ) throws -> T {
        do {
            if type == HarnessJSONValue.self, let direct = value as? T {
                return direct
            }
            return try T(from: HarnessJSONValueDecoder(value: value, codingPath: []))
        } catch {
            throw HarnessTransportError.malformedResponse("\(label) is invalid: \(error)")
        }
    }

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
        guard case .object(let object) = value else {
            throw DecodingError.typeMismatch(
                [String: Any].self,
                DecodingError.Context(
                    codingPath: codingPath,
                    debugDescription: "Expected JSON object"
                )
            )
        }
        return KeyedDecodingContainer(KeyedContainer<Key>(object: object, codingPath: codingPath))
    }

    func unkeyedContainer() throws -> UnkeyedDecodingContainer {
        guard case .array(let array) = value else {
            throw DecodingError.typeMismatch(
                [Any].self,
                DecodingError.Context(
                    codingPath: codingPath,
                    debugDescription: "Expected JSON array"
                )
            )
        }
        return UnkeyedContainer(array: array, codingPath: codingPath)
    }

    func singleValueContainer() throws -> SingleValueDecodingContainer {
        SingleValueContainer(value: value, codingPath: codingPath)
    }

    private struct IndexKey: CodingKey {
        let stringValue: String
        let intValue: Int?

        init(stringValue: String) {
            self.stringValue = stringValue
            self.intValue = nil
        }

        init(intValue: Int) {
            self.stringValue = "Index \(intValue)"
            self.intValue = intValue
        }
    }

    private struct SingleValueContainer: SingleValueDecodingContainer {
        let value: HarnessJSONValue
        let codingPath: [CodingKey]

        func decodeNil() -> Bool {
            if case .null = value { return true }
            return false
        }

        func decode(_ type: Bool.Type) throws -> Bool {
            guard case .bool(let flag) = value else {
                throw typeMismatch(type)
            }
            return flag
        }

        func decode(_ type: String.Type) throws -> String {
            guard case .string(let text) = value else {
                throw typeMismatch(type)
            }
            return text
        }

        func decode(_ type: Double.Type) throws -> Double {
            try decodeDouble(for: type)
        }

        func decode(_ type: Float.Type) throws -> Float {
            let number = try decodeDouble(for: type)
            let result = Float(number)
            guard result.isFinite else {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(
                        codingPath: codingPath,
                        debugDescription: "Number \(number) cannot be represented as Float"
                    )
                )
            }
            return result
        }

        func decode(_ type: Int.Type) throws -> Int { try decodeInteger(type) }
        func decode(_ type: Int8.Type) throws -> Int8 { try decodeInteger(type) }
        func decode(_ type: Int16.Type) throws -> Int16 { try decodeInteger(type) }
        func decode(_ type: Int32.Type) throws -> Int32 { try decodeInteger(type) }
        func decode(_ type: Int64.Type) throws -> Int64 { try decodeInteger(type) }
        func decode(_ type: UInt.Type) throws -> UInt { try decodeInteger(type) }
        func decode(_ type: UInt8.Type) throws -> UInt8 { try decodeInteger(type) }
        func decode(_ type: UInt16.Type) throws -> UInt16 { try decodeInteger(type) }
        func decode(_ type: UInt32.Type) throws -> UInt32 { try decodeInteger(type) }
        func decode(_ type: UInt64.Type) throws -> UInt64 { try decodeInteger(type) }

        func decode<T: Decodable>(_ type: T.Type) throws -> T {
            if type == HarnessJSONValue.self, let direct = value as? T {
                return direct
            }
            if type == [HarnessJSONValue].self, case .array(let array) = value, let direct = array as? T {
                return direct
            }
            if type == [String: HarnessJSONValue].self, case .object(let dict) = value, let direct = dict as? T {
                return direct
            }
            return try T(from: HarnessJSONValueDecoder(value: value, codingPath: codingPath))
        }

        private func decodeDouble<T>(for type: T.Type) throws -> Double {
            guard case .number(let number) = value else {
                throw typeMismatch(type)
            }
            guard number.isFinite else {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(
                        codingPath: codingPath,
                        debugDescription: "Non-finite number \(number) is not valid JSON"
                    )
                )
            }
            return number
        }

        private func decodeInteger<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
            let number = try decodeDouble(for: type)
            guard number.rounded(.towardZero) == number,
                  let exact = T(exactly: number) else {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(
                        codingPath: codingPath,
                        debugDescription: "Number \(number) cannot be represented as \(type)"
                    )
                )
            }
            return exact
        }

        private func typeMismatch<T>(_ type: T.Type) -> DecodingError {
            DecodingError.typeMismatch(
                type,
                DecodingError.Context(
                    codingPath: codingPath,
                    debugDescription: "Expected \(type) value"
                )
            )
        }
    }

    private struct KeyedContainer<Key: CodingKey>: KeyedDecodingContainerProtocol {
        let object: [String: HarnessJSONValue]
        let codingPath: [CodingKey]

        var allKeys: [Key] {
            object.keys.compactMap(Key.init(stringValue:))
        }

        func contains(_ key: Key) -> Bool {
            object[key.stringValue] != nil
        }

        func decodeNil(forKey key: Key) throws -> Bool {
            let entry = try requireEntry(forKey: key)
            if case .null = entry { return true }
            return false
        }

        func decode(_ type: Bool.Type, forKey key: Key) throws -> Bool {
            try single(forKey: key).decode(type)
        }

        func decode(_ type: String.Type, forKey key: Key) throws -> String {
            try single(forKey: key).decode(type)
        }

        func decode(_ type: Double.Type, forKey key: Key) throws -> Double {
            try single(forKey: key).decode(type)
        }

        func decode(_ type: Float.Type, forKey key: Key) throws -> Float {
            try single(forKey: key).decode(type)
        }

        func decode(_ type: Int.Type, forKey key: Key) throws -> Int {
            try single(forKey: key).decode(type)
        }

        func decode(_ type: Int8.Type, forKey key: Key) throws -> Int8 {
            try single(forKey: key).decode(type)
        }

        func decode(_ type: Int16.Type, forKey key: Key) throws -> Int16 {
            try single(forKey: key).decode(type)
        }

        func decode(_ type: Int32.Type, forKey key: Key) throws -> Int32 {
            try single(forKey: key).decode(type)
        }

        func decode(_ type: Int64.Type, forKey key: Key) throws -> Int64 {
            try single(forKey: key).decode(type)
        }

        func decode(_ type: UInt.Type, forKey key: Key) throws -> UInt {
            try single(forKey: key).decode(type)
        }

        func decode(_ type: UInt8.Type, forKey key: Key) throws -> UInt8 {
            try single(forKey: key).decode(type)
        }

        func decode(_ type: UInt16.Type, forKey key: Key) throws -> UInt16 {
            try single(forKey: key).decode(type)
        }

        func decode(_ type: UInt32.Type, forKey key: Key) throws -> UInt32 {
            try single(forKey: key).decode(type)
        }

        func decode(_ type: UInt64.Type, forKey key: Key) throws -> UInt64 {
            try single(forKey: key).decode(type)
        }

        func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T {
            let entry = try requireEntry(forKey: key)
            if type == HarnessJSONValue.self, let direct = entry as? T {
                return direct
            }
            return try T(from: HarnessJSONValueDecoder(value: entry, codingPath: codingPath + [key]))
        }

        func nestedContainer<NestedKey: CodingKey>(
            keyedBy type: NestedKey.Type,
            forKey key: Key
        ) throws -> KeyedDecodingContainer<NestedKey> {
            let entry = try requireEntry(forKey: key)
            return try HarnessJSONValueDecoder(value: entry, codingPath: codingPath + [key])
                .container(keyedBy: type)
        }

        func nestedUnkeyedContainer(forKey key: Key) throws -> UnkeyedDecodingContainer {
            let entry = try requireEntry(forKey: key)
            return try HarnessJSONValueDecoder(value: entry, codingPath: codingPath + [key])
                .unkeyedContainer()
        }

        func superDecoder() throws -> Decoder {
            let key = IndexKey(stringValue: "super")
            return HarnessJSONValueDecoder(
                value: object[key.stringValue] ?? .null,
                codingPath: codingPath + [key]
            )
        }

        func superDecoder(forKey key: Key) throws -> Decoder {
            HarnessJSONValueDecoder(
                value: object[key.stringValue] ?? .null,
                codingPath: codingPath + [key]
            )
        }

        private func requireEntry(forKey key: Key) throws -> HarnessJSONValue {
            guard let entry = object[key.stringValue] else {
                throw DecodingError.keyNotFound(
                    key,
                    DecodingError.Context(
                        codingPath: codingPath,
                        debugDescription: "No value associated with key \(key.stringValue)"
                    )
                )
            }
            return entry
        }

        private func single(forKey key: Key) throws -> SingleValueContainer {
            SingleValueContainer(
                value: try requireEntry(forKey: key),
                codingPath: codingPath + [key]
            )
        }
    }

    private struct UnkeyedContainer: UnkeyedDecodingContainer {
        let array: [HarnessJSONValue]
        let codingPath: [CodingKey]
        var currentIndex: Int = 0

        var count: Int? { array.count }
        var isAtEnd: Bool { currentIndex >= array.count }

        mutating func decodeNil() throws -> Bool {
            let entry = try requireCurrent()
            if case .null = entry {
                currentIndex += 1
                return true
            }
            return false
        }

        mutating func decode(_ type: Bool.Type) throws -> Bool { try nextSingle { try $0.decode(type) } }
        mutating func decode(_ type: String.Type) throws -> String { try nextSingle { try $0.decode(type) } }
        mutating func decode(_ type: Double.Type) throws -> Double { try nextSingle { try $0.decode(type) } }
        mutating func decode(_ type: Float.Type) throws -> Float { try nextSingle { try $0.decode(type) } }
        mutating func decode(_ type: Int.Type) throws -> Int { try nextSingle { try $0.decode(type) } }
        mutating func decode(_ type: Int8.Type) throws -> Int8 { try nextSingle { try $0.decode(type) } }
        mutating func decode(_ type: Int16.Type) throws -> Int16 { try nextSingle { try $0.decode(type) } }
        mutating func decode(_ type: Int32.Type) throws -> Int32 { try nextSingle { try $0.decode(type) } }
        mutating func decode(_ type: Int64.Type) throws -> Int64 { try nextSingle { try $0.decode(type) } }
        mutating func decode(_ type: UInt.Type) throws -> UInt { try nextSingle { try $0.decode(type) } }
        mutating func decode(_ type: UInt8.Type) throws -> UInt8 { try nextSingle { try $0.decode(type) } }
        mutating func decode(_ type: UInt16.Type) throws -> UInt16 { try nextSingle { try $0.decode(type) } }
        mutating func decode(_ type: UInt32.Type) throws -> UInt32 { try nextSingle { try $0.decode(type) } }
        mutating func decode(_ type: UInt64.Type) throws -> UInt64 { try nextSingle { try $0.decode(type) } }

        mutating func decode<T: Decodable>(_ type: T.Type) throws -> T {
            let entry = try requireCurrent()
            let result: T
            if type == HarnessJSONValue.self, let direct = entry as? T {
                result = direct
            } else {
                let path = codingPath + [IndexKey(intValue: currentIndex)]
                result = try T(from: HarnessJSONValueDecoder(value: entry, codingPath: path))
            }
            currentIndex += 1
            return result
        }

        mutating func nestedContainer<NestedKey: CodingKey>(
            keyedBy type: NestedKey.Type
        ) throws -> KeyedDecodingContainer<NestedKey> {
            let entry = try requireCurrent()
            let path = codingPath + [IndexKey(intValue: currentIndex)]
            let container = try HarnessJSONValueDecoder(value: entry, codingPath: path)
                .container(keyedBy: type)
            currentIndex += 1
            return container
        }

        mutating func nestedUnkeyedContainer() throws -> UnkeyedDecodingContainer {
            let entry = try requireCurrent()
            let path = codingPath + [IndexKey(intValue: currentIndex)]
            let container = try HarnessJSONValueDecoder(value: entry, codingPath: path)
                .unkeyedContainer()
            currentIndex += 1
            return container
        }

        mutating func superDecoder() throws -> Decoder {
            let entry = try requireCurrent()
            let path = codingPath + [IndexKey(intValue: currentIndex)]
            currentIndex += 1
            return HarnessJSONValueDecoder(value: entry, codingPath: path)
        }

        private func requireCurrent() throws -> HarnessJSONValue {
            guard !isAtEnd else {
                throw DecodingError.valueNotFound(
                    Any.self,
                    DecodingError.Context(
                        codingPath: codingPath + [IndexKey(intValue: currentIndex)],
                        debugDescription: "Unkeyed container is at end"
                    )
                )
            }
            return array[currentIndex]
        }

        private mutating func nextSingle<T>(_ body: (SingleValueContainer) throws -> T) throws -> T {
            let entry = try requireCurrent()
            let path = codingPath + [IndexKey(intValue: currentIndex)]
            let result = try body(SingleValueContainer(value: entry, codingPath: path))
            currentIndex += 1
            return result
        }
    }
}
