import Foundation

struct HarnessMemberOwner: Hashable {
    let host: HostScope
    let bundle: ObjectIdentifier
}

struct HarnessMemberAddress: Hashable {
    let parent: String
    let child: String
    let mode: String
    let created: Int

    var valid: Bool {
        guard created >= 0, parent != child, mode == "one-shot" || mode == "continuable" else { return false }
        return [parent, child].allSatisfy { !$0.isEmpty && $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    var wire: HarnessJSONValue {
        .object(["kind": .string("subagent"), "mode": .string(mode),
                 "parentSessionId": .string(parent), "childSessionId": .string(child)])
    }

    func arguments(page: (through: Int, before: Int)? = nil) -> HarnessJSONValue {
        var request: [String: HarnessJSONValue] = [
            "address": wire, "memberCreatedAt": .number(Double(created)), "maxMessages": .number(24)
        ]
        if let page {
            request["throughSeq"] = .number(Double(page.through))
            request["beforeSeq"] = .number(Double(page.before))
        }
        return .object(["request": .object(request)])
    }
}

// A child has an isolated transcript. No global journal, submission state,
// assistant deltas, tool arguments, attachments or approval handlers.
struct HarnessMemberActivity: Identifiable, Equatable {
    let id: Int
    let kind: String
    let text: String?

    static func read(_ row: HarnessJSONValue, at expected: Int) throws -> Self? {
        guard row["type"]?.stringValue == "event", let event = row["event"],
              HarnessProgressFact.number(event["seq"]) == expected,
              let type = event["type"]?.stringValue else { throw HarnessTransportError.closed }
        switch type {
        case "assistant/message":
            guard let text = event["data"]?["text"]?.stringValue?.trimmedNonEmpty else { return nil }
            return Self(id: expected, kind: type, text: text)
        case "turn/start", "turn/end", "tool/call", "tool/result":
            return Self(id: expected, kind: type, text: nil)
        default:
            return nil
        }
    }
}

struct HarnessMemberWindow {
    let cursor: Int
    let floor: Int
    let first: Int
    let rows: [HarnessMemberActivity]
    var hasMore: Bool { first > floor + 1 }

    init(_ value: HarnessJSONValue, address: HarnessMemberAddress, previous: Self? = nil) throws {
        guard address.valid, value["address"] == address.wire,
              HarnessProgressFact.number(value["memberCreatedAt"]) == address.created,
              let cursor = HarnessProgressFact.number(value["cursor"]),
              let floor = HarnessProgressFact.number(value["memberFloor"]), floor <= cursor,
              let records = value["records"]?.arrayValue else { throw HarnessTransportError.closed }
        let end: Int
        if let previous {
            guard cursor == previous.cursor, floor == previous.floor, previous.hasMore,
                  !records.isEmpty else { throw HarnessTransportError.closed }
            end = previous.first
        } else {
            guard value["type"]?.stringValue == "snapshot" else { throw HarnessTransportError.closed }
            end = cursor + 1
        }
        let first = end - records.count
        guard first > floor, value["hasMore"]?.boolValue == (first > floor + 1),
              !records.isEmpty || cursor == floor else { throw HarnessTransportError.closed }
        self.first = first
        self.cursor = cursor
        self.floor = floor
        rows = try records.enumerated().compactMap { index, row in
            try HarnessMemberActivity.read(row, at: first + index)
        }
    }
}

@MainActor
final class HarnessMemberReader: ObservableObject {
    enum Phase { case loading, following, unavailable }
    @Published private(set) var phase: Phase = .loading
    @Published private(set) var activities: [HarnessMemberActivity] = []
    @Published private(set) var paging = false
    @Published private(set) var hasMore = false

    private let runtime: HarnessSessionRuntime
    private var window: HarnessMemberWindow?
    private var generation: UInt64?
    private var lease: String?
    private var address: HarnessMemberAddress?
    private var pageTask: Task<Void, Never>?
    private var current: () -> Bool = { false }
    private(set) var needsParentRefresh = false

    init(runtime: HarnessSessionRuntime) { self.runtime = runtime }

    func follow(_ target: HarnessMemberAddress, current: @escaping () -> Bool) async {
        guard !Task.isCancelled else { return }
        stop()
        needsParentRefresh = false
        guard current(), target.valid else { return }
        self.current = current
        let run = UUID()
        observation = run
        for attempt in 0...1 {
            guard observation == run, current(), !Task.isCancelled else { break }
            phase = .loading
            let id = await runtime.nextStreamID()
            guard observation == run, current(), !Task.isCancelled else { break }
            lease = id
            address = target
            let recoverable = await consume(id: id, target: target)
            let retry = active(id) && attempt == 0 && recoverable
            if lease == id {
                clearTranscript()
                phase = retry ? .loading : .unavailable
            }
            await runtime.cancelStream(streamID: id)
            guard retry, observation == run else { break }
            try? await Task.sleep(for: .milliseconds(450))
        }
        if observation == run { invalidate() }
    }

    private var observation: UUID?

    // Only a transport loss is retried. A denied, unsupported or ambiguous
    // stream must stay closed until the user explicitly reopens it.
    private func consume(id: String, target: HarnessMemberAddress) async -> Bool {
        do {
            let connection = try await runtime.connect()
            guard active(id) else { return false }
            generation = connection
            try await runtime.openStream(streamID: id, endpoint: HarnessWireEndpoint.sessionFollow,
                                         args: target.arguments(), expectedGeneration: connection)
            var next: Int?
            while active(id) {
                let delivery = try await runtime.nextFrame(streamID: id, expectedGeneration: connection)
                guard active(id) else { return false }
                guard case .frame(let frame) = delivery, await runtime.isConnectionCurrent(connection)
                else { return true }
                guard active(id), frame.streamId == id else { return false }
                if frame.type == "error", let error = frame.error {
                    let reconnect = HarnessTransportError.carrier(error).shouldReconnect
                    needsParentRefresh = !reconnect
                    return reconnect
                }
                guard frame.type == "item", let value = frame.value else { return false }
                if let expected = next {
                    if let activity = try HarnessMemberActivity.read(value, at: expected) {
                        activities.append(activity)
                    }
                    next = expected + 1
                } else {
                    let baseline = try HarnessMemberWindow(value, address: target)
                    window = baseline
                    activities = baseline.rows
                    hasMore = baseline.hasMore
                    next = baseline.cursor + 1
                    phase = .following
                }
            }
        } catch {
            return false
        }
        return false
    }

    func earlier() {
        guard let id = lease, let connection = generation, let target = address, active(id),
              let page = window, page.hasMore, !paging else { return }
        paging = true
        pageTask = Task { [weak self, runtime] in
            do {
                try Task.checkCancellation()
                let value = try await runtime.call(
                    method: HarnessWireMethod.sessionPage,
                    args: target.arguments(page: (page.cursor, page.first))
                )
                let earlier = try HarnessMemberWindow(value, address: target, previous: page)
                guard await runtime.isConnectionCurrent(connection), let self, self.active(id)
                else { throw HarnessTransportError.closed }
                self.window = earlier
                self.hasMore = earlier.hasMore
                self.activities.insert(contentsOf: earlier.rows, at: 0)
                self.paging = false
            } catch {
                guard let self, self.lease == id else { return }
                if let failure = error as? HarnessTransportError, !failure.shouldReconnect, self.active(id) {
                    self.needsParentRefresh = true
                }
                self.stop()
            }
        }
    }

    private func active(_ id: String) -> Bool {
        !Task.isCancelled && lease == id && current()
    }

    private func clearTranscript() {
        lease = nil
        address = nil
        generation = nil
        window = nil
        pageTask?.cancel()
        pageTask = nil
        paging = false
        hasMore = false
        activities = []
    }

    private func invalidate() {
        observation = nil
        current = { false }
        clearTranscript()
        phase = .unavailable
    }

    func stop() {
        let id = lease
        invalidate()
        if let id { Task { [runtime] in await runtime.cancelStream(streamID: id) } }
    }
}
