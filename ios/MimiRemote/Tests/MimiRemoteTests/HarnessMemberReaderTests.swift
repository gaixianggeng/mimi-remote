import SwiftUI
import XCTest
@testable import MimiRemote

@MainActor
final class HarnessMemberReaderTests: XCTestCase {
    private let target = HarnessMemberAddress(parent: "parent", child: "leaf", mode: "continuable", created: 100)
    private let stream = FakeHarnessStreamTransport()
    private let rpc = FakeHarnessRPCTransport()

    private func event(_ seq: Int, _ kind: String = "assistant/message") -> HarnessJSONValue {
        .object(["type": .string("event"), "event": .object([
            "type": .string(kind), "seq": .number(Double(seq)),
            "data": .object(["text": .string("Reply \(seq)")])
        ])])
    }

    private func baseline(
        _ from: Int, to: Int, cursor: Int = 6, for member: HarnessMemberAddress? = nil
    ) -> HarnessJSONValue {
        let address = member ?? target
        return .object(["type": .string("snapshot"), "address": address.wire, "memberCreatedAt": .number(Double(address.created)),
                 "memberFloor": .number(2), "cursor": .number(Double(cursor)), "hasMore": .bool(from > 3),
                 "records": .array((from...to).map { event($0) })])
    }

    private func push(_ value: HarnessJSONValue, id: String) {
        stream.push(.init(type: "item", streamId: id, value: value, error: nil))
    }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw HarnessTransportError.timedOut
    }

    private func opened(after index: Int = 0) async throws -> String {
        try await wait { self.stream.sentFrames.count > index }
        guard case .open(let id, let endpoint, let args) = stream.sentFrames[index] else {
            throw HarnessTransportError.closed
        }
        XCTAssertEqual(endpoint, HarnessWireEndpoint.sessionFollow)
        XCTAssertEqual(args, target.arguments())
        XCTAssertNil(args?["request"]?["assistantStream"])
        XCTAssertNil(args?["request"]?["activate"])
        XCTAssertNil(args?["request"]?["address"]?["sessionId"])
        return id
    }

    private func runtime() -> HarnessSessionRuntime {
        HarnessSessionRuntime(configuration: .init(endpoint: "fixture", token: "fixture"),
                              transports: .init(rpc: rpc, stream: stream))
    }

    func testRejectsInheritedMissingChangedOrDiscontinuousWindows() throws {
        let first = baseline(5, to: 6)
        let valid = try HarnessMemberWindow(first, address: target)
        XCTAssertTrue(valid.hasMore)
        XCTAssertThrowsError(try HarnessMemberWindow(baseline(2, to: 6), address: target))
        XCTAssertThrowsError(try HarnessMemberWindow(baseline(3, to: 4, cursor: 7), address: target, previous: valid))
        XCTAssertThrowsError(try HarnessMemberWindow(baseline(4, to: 5), address: target, previous: valid))
        for (key, bad) in [("memberCreatedAt", HarnessJSONValue.number(101)), ("memberFloor", .null),
                           ("memberFloor", .number(2.5)), ("address", .null), ("hasMore", .bool(false))] {
            var fields = try XCTUnwrap(first.objectValue)
            fields[key] = bad
            XCTAssertThrowsError(try HarnessMemberWindow(.object(fields), address: target))
        }
        for mode in ["unknown", "external", "one-shot"] {
            let other = HarnessMemberAddress(parent: "parent", child: "leaf", mode: mode, created: 100)
            XCTAssertThrowsError(try HarnessMemberWindow(first, address: other))
        }
        XCTAssertNil(try HarnessMemberActivity.read(event(9, "user/message"), at: 9))
        XCTAssertNil(try HarnessMemberActivity.read(event(9, "tool/call"), at: 9)?.text)
    }

    func testFollowPageLiveGapAndNewSnapshotKeepParentConnection() async throws {
        let host = runtime()
        let reader = HarnessMemberReader(runtime: host)
        let generation = try await host.connect()
        try await host.openStream(streamID: "parent", endpoint: HarnessWireEndpoint.sessionFollow,
                                  expectedGeneration: generation)
        let follow = Task { await reader.follow(target) { true } }
        defer { follow.cancel() }
        let id = try await opened(after: 1)
        push(baseline(5, to: 6), id: id)
        try await wait { reader.phase == .following }
        let earlier = baseline(3, to: 4)
        rpc.handler = { _ in .success(earlier) }
        reader.earlier()
        reader.earlier()
        push(event(7), id: id)
        try await wait { reader.activities.count == 5 }
        XCTAssertEqual(reader.activities.map(\.id), [3, 4, 5, 6, 7])
        XCTAssertFalse(reader.hasMore)
        XCTAssertEqual(rpc.requests.count, 1)
        XCTAssertEqual(rpc.requests.first?.method, HarnessWireMethod.sessionPage)
        XCTAssertEqual(rpc.requests.first?.args, target.arguments(page: (6, 5)))
        push(event(9), id: id)
        try await wait { reader.phase == .unavailable }
        await follow.value
        XCTAssertTrue(reader.activities.isEmpty)
        let active = await host.openStreamIDs()
        XCTAssertEqual(active, ["parent"])
        let index = stream.sentFrames.count
        let retry = Task { await reader.follow(target) { true } }
        defer { retry.cancel() }
        let second = try await opened(after: index)
        XCTAssertNotEqual(id, second)
        push(event(8), id: id)
        push(baseline(9, to: 10, cursor: 10), id: second)
        try await wait { reader.phase == .following }
        XCTAssertEqual(reader.activities.map(\.id), [9, 10])
        reader.stop()
        await retry.value
        XCTAssertTrue(reader.activities.isEmpty)
        let retained = await host.openStreamIDs()
        XCTAssertEqual(retained, ["parent"])
        await host.shutdown()
    }

    func testRevokedAndUnsupportedStreamsDoNotOpenAnOrdinarySession() async throws {
        let host = runtime()
        let reader = HarnessMemberReader(runtime: host)
        await reader.follow(target) { false }
        XCTAssertTrue(stream.sentFrames.isEmpty)
        let follow = Task { await reader.follow(target) { true } }
        defer { follow.cancel() }
        let id = try await opened()
        push(.object(["type": .string("snapshot"), "cursor": .number(6)]), id: id)
        try await wait { reader.phase == .unavailable }
        await follow.value
        XCTAssertTrue(rpc.requests.isEmpty)
        XCTAssertTrue(reader.activities.isEmpty)
        XCTAssertEqual(stream.sentFrames.count, 2)
        await host.shutdown()
    }

    func testConnectionLossReopensOnceAndDenialPermanentlyRetiresThatLease() async throws {
        let host = runtime()
        let reader = HarnessMemberReader(runtime: host)
        let follow = Task { await reader.follow(target) { true } }
        defer { follow.cancel() }
        let initial = try await opened()
        push(baseline(5, to: 6), id: initial)
        try await wait { reader.phase == .following }
        stream.releasePendingWaiters()
        try await wait { reader.activities.isEmpty }
        try await wait { self.stream.connectCount == 2 && self.stream.sentFrames.count >= 2 }
        let newID = try await opened(after: stream.sentFrames.count - 1)
        XCTAssertNotEqual(initial, newID)
        XCTAssertFalse(reader.needsParentRefresh)
        push(baseline(9, to: 10, cursor: 10), id: newID)
        try await wait { reader.phase == .following }
        XCTAssertEqual(reader.activities.map(\.id), [9, 10])
        stream.push(.init(type: "error", streamId: newID, value: nil,
                          error: .init(code: "harness/rejected", message: nil, details: nil)))
        try await wait { reader.phase == .unavailable }
        await follow.value
        XCTAssertTrue(reader.activities.isEmpty)
        XCTAssertTrue(reader.needsParentRefresh)
        XCTAssertEqual(stream.connectCount, 2)
        await host.shutdown()
    }

    func testSwitchToSiblingWhileEarlierPageIsInFlightKeepsOnlyNewTranscript() async throws {
        let host = runtime()
        let reader = HarnessMemberReader(runtime: host)
        let generation = try await host.connect()
        try await host.openStream(streamID: "parent", endpoint: HarnessWireEndpoint.sessionFollow,
                                  expectedGeneration: generation)
        let first = Task { await reader.follow(target) { true } }
        defer { first.cancel() }
        let a = try await opened(after: 1)
        push(baseline(5, to: 6), id: a)
        try await wait { reader.phase == .following }
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let previous = baseline(3, to: 4)
        rpc.handler = { _ in
            _ = gate.wait(timeout: .now() + 3)
            return .success(previous)
        }
        reader.earlier()
        try await wait { self.rpc.requests.count == 1 }
        let sibling = HarnessMemberAddress(parent: target.parent, child: "second", mode: "one-shot", created: 200)
        let second = Task { await reader.follow(sibling) { true } }
        defer { second.cancel() }
        try await wait {
            self.stream.sentFrames.contains { frame in
                if case .open(_, _, let args) = frame { return args == sibling.arguments() }
                return false
            }
        }
        let b = try XCTUnwrap(stream.sentFrames.compactMap { frame -> String? in
            if case .open(let id, _, let args) = frame, args == sibling.arguments() { return id }
            return nil
        }.first)
        XCTAssertTrue(reader.activities.isEmpty)
        push(baseline(9, to: 10, cursor: 10, for: sibling), id: b)
        try await wait { reader.phase == .following }
        gate.signal()
        await first.value
        push(event(7), id: a)
        push(event(11), id: b)
        try await wait { reader.activities.last?.id == 11 }
        XCTAssertEqual(reader.activities.map(\.id), [9, 10, 11])
        XCTAssertFalse(reader.paging)
        reader.stop()
        await second.value
        let retained = await host.openStreamIDs()
        XCTAssertEqual(retained, ["parent"])
        for id in [a, b] {
            XCTAssertEqual(stream.sentFrames.filter { $0 == .cancel(streamID: id) }.count, 1)
        }
        await host.shutdown()
    }

    func testLatePageAfterRevocationCannotPublish() async throws {
        let host = runtime()
        let reader = HarnessMemberReader(runtime: host)
        let follow = Task { await reader.follow(target) { true } }
        defer { follow.cancel() }
        let id = try await opened()
        push(baseline(5, to: 6), id: id)
        try await wait { reader.phase == .following }
        let gate = DispatchSemaphore(value: 0)
        let page = baseline(3, to: 4)
        rpc.handler = { _ in
            _ = gate.wait(timeout: .now() + 3)
            return .success(page)
        }
        reader.earlier()
        try await wait { self.rpc.requests.count == 1 }
        reader.stop()
        gate.signal()
        await follow.value
        XCTAssertTrue(reader.activities.isEmpty)
        XCTAssertFalse(reader.paging)
        XCTAssertEqual(reader.phase, .unavailable)
        await host.shutdown()
    }

    func testWindowProcessingSamples() throws {
        var samples = ["records,iteration,nanoseconds"]
        for size in [24, 240] {
            let value = baseline(3, to: size + 2, cursor: size + 2)
            for index in 0..<200 {
                let start = DispatchTime.now().uptimeNanoseconds
                let window = try HarnessMemberWindow(value, address: target)
                let elapsed = DispatchTime.now().uptimeNanoseconds - start
                XCTAssertEqual(window.rows.count, size)
                samples.append("\(size),\(index),\(elapsed)")
            }
        }
        let file = XCTAttachment(string: samples.joined(separator: "\n"))
        file.name = "reader-samples"
        file.lifetime = .keepAlways
        add(file)
    }

    func testActivityLightAndDark() throws {
        for scheme in [ColorScheme.light, .dark] {
            let card = VStack(alignment: .leading, spacing: 16) {
                Label("Reviewer", systemImage: "lock.fill").font(.headline)
                HarnessMemberActivityRow(row: .init(id: 3, kind: "turn/start", text: nil))
                HarnessMemberActivityRow(row: .init(id: 4, kind: "tool/call", text: nil))
                HarnessMemberActivityRow(row: .init(id: 5, kind: "tool/result", text: nil))
                HarnessMemberActivityRow(row: .init(id: 6, kind: "assistant/message",
                    text: "已核对两个模块，重连后保留当前成员的执行进度。"))
            }
            .padding().frame(width: 390).background(Color(uiColor: .systemBackground))
            .environment(\.colorScheme, scheme)
            let renderer = ImageRenderer(content: card)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.uiImage)
            XCTAssertGreaterThan(image.size.height, 120)
            let sample = XCTAttachment(image: image)
            sample.name = "progress-reader-\(scheme == .dark ? "dark" : "light")"
            sample.lifetime = .keepAlways
            add(sample)
        }
    }
}
