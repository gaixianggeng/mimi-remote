import Foundation

/// In memory only. The revision has no ordering and is meaningful only on the
/// connection that returned it. Use local request order to reject late pages.
struct CodexReadReceipt: Hashable, Sendable {
    enum Position: Hashable, Sendable {
        case read
        case manual
        case turn(String)
    }

    let position: Position
    let revision: String
    let connectionID: UUID
    let observed: UInt64
    // 快照请求可能横跨一次打开。另记本机投影时间，用于区分已经返回的旧页与打开后才看到的新标记。
    let projectedAt = DispatchTime.now().uptimeNanoseconds

    var unread: Bool { position != .read }

    init?(_ value: CodexAppServerJSONValue?, connectionID: UUID, observed: UInt64) {
        guard let revision = value?["revision"]?.stringValue, !revision.isEmpty else { return nil }
        let first = value?["firstUnread"]
        switch first {
        case .none, .null: position = .read
        default:
            switch first?["type"]?.stringValue {
            case "threadStart": position = .manual
            case "turn":
                guard let id = first?["turnId"]?.stringValue, !id.isEmpty else { return nil }
                position = .turn(id)
            default: return nil
            }
        }
        self.revision = revision
        self.connectionID = connectionID
        self.observed = observed
    }

    func sameVersion(as other: Self) -> Bool {
        connectionID == other.connectionID && revision == other.revision && position == other.position
    }
}

enum CodexDesktopTurn: Hashable, Sendable {
    case unknown
    case running(String)
    case ended(String)

    static func evidence(
        _ result: CodexAppServerJSONValue?, previous: Self?,
        confirmedRunningTurnID: String? = nil, now: Date,
        observedProgress: Bool = false
    ) -> Self {
        guard result?["writerHeldElsewhere"]?.boolValue == true,
              let last = result?["data"]?.arrayValue?.first,
              let id = last["id"]?.stringValue, !id.isEmpty,
              let status = last["status"]?.stringValue, let end = last["completedAt"] else { return .unknown }
        if end == .null {
            if previous == .ended(id) { return .ended(id) }
            guard status == "inProgress" || status == "interrupted" else { return .unknown }
            // An old incomplete turn alone is inconclusive. A long-running
            // task can also be confirmed by progress observed across checks,
            // or reconfirmed after foreground return if this connection already
            // verified the same open turn was running.
            if previous == .running(id) || confirmedRunningTurnID == id { return .running(id) }
            guard let start = last["startedAt"]?.intValue, start > 0 else { return .unknown }
            let age = now.timeIntervalSince1970 - Double(start)
            guard age >= -30, age <= 300 || observedProgress else { return .unknown }
            return .running(id)
        }
        guard ["completed", "failed", "interrupted"].contains(status),
              let timestamp = end.intValue, timestamp > 0 else { return .unknown }
        return .ended(id)
    }
}

extension CodexAppServerSessionRuntime {
    var supportsSessionState: Bool {
        guard runtimeProvider == "codex", let config else { return false }
        return runtimeSupportsMethod("thread/readState/update", in: config)
    }

    var activeStateConnectionID: UUID? {
        guard !isRetired, supportsSessionState else { return nil }
        return connection?.stateID
    }

    func receipt(
        _ raw: CodexAppServerJSONValue?, result: CodexAppServerJSONValue?
    ) -> CodexReadReceipt? {
        guard supportsSessionState, let connection,
              let stamp = result?["_mimiReadRequest"]?.intValue, stamp > 0,
              result?["_mimiReadConnection"]?.stringValue == connection.stateID.uuidString else { return nil }
        return CodexReadReceipt(raw, connectionID: connection.stateID, observed: UInt64(stamp))
    }

    func setReceiptObserver(_ observer: @escaping @Sendable (SessionID, CodexReadReceipt) -> Void) {
        receiptObserver = observer
    }

    func receiveReadReceipt(_ params: CodexAppServerJSONValue?) {
        guard supportsSessionState, let connection,
              let id = params?["threadId"]?.stringValue,
              let value = CodexReadReceipt(
                params?["readState"], connectionID: connection.stateID, observed: DispatchTime.now().uptimeNanoseconds
              ) else { return }
        receiptObserver?(id, value)
    }

    /// Only refresh receipts for known rows missed by the ordinary first page.
    /// Never merge list membership, cursors or content from this auxiliary read.
    func refreshVisibleReceipts(_ ids: [SessionID], on expected: UUID) async throws -> [SessionID: CodexReadReceipt] {
        guard !isRetired, supportsSessionState, let connection, connection.stateID == expected,
              !ids.isEmpty, ids.count <= 20 else { throw CancellationError() }
        let result = try await connection.send(.init(method: "thread/list", params: .object([
            "includedThreadIds": .array(ids.map { .string($0) }), "limit": .int(Int64(ids.count)),
            "useStateDbOnly": .bool(true), "mimiAppServerOnly": .bool(true)
        ])), timeout: 4)
        guard self.connection === connection, !isRetired else { throw CancellationError() }
        var receipts: [SessionID: CodexReadReceipt] = [:]
        for id in ids {
            receipts[id] = receipt(result?["readStates"]?[id], result: result)
        }
        return receipts
    }

    func probeDesktopTurn(_ id: String, on expected: UUID) async throws -> CodexAppServerJSONValue? {
        guard !isRetired, supportsSessionState, let connection, connection.stateID == expected else {
            throw CancellationError()
        }
        let response = try await connection.send(.init(method: "thread/turns/list", params: .object([
            "threadId": .string(id), "itemsView": .string("notLoaded"), "limit": .int(1),
            "sortDirection": .string("desc"), "mimiStatusProbe": .bool(true)
        ])), timeout: 4)
        guard !isRetired, self.connection === connection else { throw CancellationError() }
        return response
    }

    /// For automatic acknowledgement, make sure the last rendered reply still
    /// corresponds to the latest durable turn. The edit itself checks the revision.
    func editReceipt(
        id: String, seen: CodexReadReceipt, read: Bool, visibleTurn: String?
    ) async throws -> CodexReadReceipt {
        guard !isRetired, supportsSessionState, let connection, seen.connectionID == connection.stateID else {
            throw CancellationError()
        }
        if let visibleTurn {
            var response = try await probeDesktopTurn(id, on: seen.connectionID)
            // The final reply can render just before its completion is durable.
            // Recheck this same open turn once, before sending any edit.
            if let pending = response?["data"]?.arrayValue?.first,
               pending["id"]?.stringValue == visibleTurn, pending["completedAt"] == .null,
               let status = pending["status"]?.stringValue, status == "inProgress" || status == "interrupted" {
                try await Task.sleep(for: .milliseconds(800))
                response = try await probeDesktopTurn(id, on: seen.connectionID)
            }
            guard let last = response?["data"]?.arrayValue?.first,
                  last["id"]?.stringValue == visibleTurn, last["status"]?.stringValue == "completed",
                  (last["completedAt"]?.intValue ?? 0) > 0 else { throw CancellationError() }
        }
        try Task.checkCancellation()
        guard self.connection === connection, !isRetired else { throw CancellationError() }
        let start = DispatchTime.now().uptimeNanoseconds
        let response = try await connection.send(.init(method: "thread/readState/update", params: .object([
            "threadId": .string(id), "expectedRevision": .string(seen.revision),
            "operation": .object(["type": .string(read ? "read" : "unread")])
        ])))
        guard !isRetired, self.connection === connection,
              let result = CodexReadReceipt(response?["readState"], connectionID: seen.connectionID, observed: start),
              result.unread != read else { throw AgentAPIError.invalidResponse }
        return result
    }
}
