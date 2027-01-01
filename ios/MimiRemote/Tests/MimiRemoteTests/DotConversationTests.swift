import UIKit
import XCTest
@testable import MimiRemote

@MainActor
final class DotConversationTests: XCTestCase {
    func testDotDockUsesTemplateMarkAndNoSeparateFilterButton() throws {
        let mark = try XCTUnwrap(UIImage(named: "DotMark"))
        XCTAssertEqual(mark.renderingMode, .alwaysTemplate)
        for focused in [false, true] {
            XCTAssertFalse(CompactDockLayoutPolicy.showsFilterMenu(
                mode: .all, isSearchFocused: focused, dotEnabled: true
            ))
        }
        XCTAssertTrue(CompactDockLayoutPolicy.showsFilterMenu(
            mode: .all, isSearchFocused: false, dotEnabled: false
        ))
    }

    func testCompactDockKeepsSearchWhileFocusedOrShowingResults() {
        XCTAssertTrue(CompactDockLayoutPolicy.showsDot(isSearchFocused: false, hasQuery: false))
        XCTAssertFalse(CompactDockLayoutPolicy.showsDot(isSearchFocused: true, hasQuery: false))
        XCTAssertFalse(CompactDockLayoutPolicy.showsDot(isSearchFocused: true, hasQuery: true))
        XCTAssertFalse(CompactDockLayoutPolicy.showsDot(isSearchFocused: false, hasQuery: true))
    }

    func testSnapshotDecodesHistoryAndReplyReference() throws {
        let data = Data("""
        {"state":"ready","conversationId":"test","messages":[
          {"id":"question","role":"user","text":"Hello","createdAt":"2027-01-01T01:02:03Z","status":"replied"},
          {"id":"reply","role":"dot","text":"Noted","createdAt":"2027-01-01T01:02:04Z","status":"received","inReplyTo":"question"}
        ]}
        """.utf8)
        let value = try AgentAPIClient.decoder.decode(DotSnapshot.self, from: data)
        XCTAssertEqual(value.state, .ready)
        XCTAssertEqual(value.messages.map(\.id), ["question", "reply"])
        XCTAssertEqual(value.messages.last?.inReplyTo, value.messages.first?.id)
        XCTAssertEqual(value.messages.first?.status, .replied)
        XCTAssertEqual(value.messages.last?.role, .dot)
    }

    func testNoSendUntilSubscribedAndRefreshed() async {
        let model = DotConversationModel()
        let client = DotStub()
        model.draft = "sample"
        XCTAssertFalse(model.canSend)
        for state in [DotSnapshot.State.disconnected, .expired] {
            client.state = state
            await model.refresh(using: client)
            XCTAssertFalse(model.canSend)
            await model.send(using: client)
        }
        XCTAssertTrue(client.sent.isEmpty)
        client.state = .ready
        await model.refresh(using: client)
        XCTAssertTrue(model.canSend)
        model.pause()
        XCTAssertFalse(model.canSend)
        client.readError = URLError(.notConnectedToInternet)
        await model.refresh(using: client)
        XCTAssertFalse(model.canSend)
        XCTAssertEqual(model.problem, .offline)
        XCTAssertEqual(model.draft, "sample")
        client.readError = nil
        await model.refresh(using: client)
        XCTAssertTrue(model.canSend)
    }

    func testTrimsAndCountsScalarsBeforeSending() async {
        let model = DotConversationModel()
        let client = DotStub()
        await model.refresh(using: client)
        model.draft = " \n "
        XCTAssertFalse(model.canSend)
        model.draft = String(repeating: "e\u{301}", count: 2_001)
        XCTAssertTrue(model.tooLong)
        XCTAssertFalse(model.canSend)
        model.draft = "  sample\n"
        await model.send(using: client)
        XCTAssertEqual(client.sent.map(\.text), ["sample"])
        XCTAssertEqual(client.sent.first?.conversationID, "first")
        XCTAssertEqual(model.draft, "")
        XCTAssertEqual(model.snapshot?.messages.first?.id, client.sent.first?.id)
    }

    func testRestartRequiresExplicitReviewAndNoAutomaticRetry() async {
        let model = DotConversationModel()
        let client = DotStub()
        await model.refresh(using: client)
        model.draft = "draft"
        client.conversationID = "next"
        await model.refresh(using: client)
        await model.refresh(using: client)
        XCTAssertEqual(model.problem, .changed)
        XCTAssertFalse(model.canSend)
        XCTAssertEqual(model.draft, "draft")
        await model.send(using: client)
        XCTAssertTrue(client.sent.isEmpty)
        model.confirmNewConversation()
        await model.send(using: client)
        XCTAssertEqual(client.sent.first?.conversationID, "next")
    }

    func testLostResponseReconcilesWithoutSendingAgain() async {
        let model = DotConversationModel()
        let client = DotStub()
        await model.refresh(using: client)
        model.draft = "sample"
        client.loseResponse = true
        await model.send(using: client)
        XCTAssertEqual(model.draft, "")
        XCTAssertEqual(client.sent.count, 1)
        XCTAssertEqual(model.snapshot?.messages.count, 1)
        XCTAssertNil(model.problem)
    }

    func testManualRetryReusesIDAndNewDraftUsesFreshID() async {
        let model = DotConversationModel()
        let client = DotStub()
        await model.refresh(using: client)
        model.draft = "request"
        client.dropRequest = true
        await model.send(using: client)
        await model.refresh(using: client)
        XCTAssertEqual(model.problem, .unconfirmed)
        XCTAssertEqual(client.sent.count, 1)
        XCTAssertEqual(model.draft, "request")
        await model.send(using: client)
        XCTAssertEqual(client.sent.count, 2)
        XCTAssertEqual(client.sent.first?.id, client.sent.last?.id)
        let first = client.sent.first?.id
        model.draft = "other"
        client.dropRequest = false
        await model.send(using: client)
        XCTAssertNotEqual(first, client.sent.last?.id)
        XCTAssertNil(model.problem)
    }
}

private final class DotStub: DotConversationServing {
    struct Send {
        let conversationID: String
        let id: String
        let text: String
    }

    var state: DotSnapshot.State = .ready
    var conversationID = "first"
    var readError: Error?
    var dropRequest = false
    var loseResponse = false
    private(set) var sent: [Send] = []
    private var messages: [DotMessage] = []

    func dotSnapshot() async throws -> DotSnapshot {
        if let readError { throw readError }
        return DotSnapshot(state: state, conversationId: conversationID, messages: messages)
    }

    func sendDotMessage(conversationID: String, clientID: String, text: String) async throws -> DotSnapshot {
        sent.append(Send(conversationID: conversationID, id: clientID, text: text))
        if dropRequest { throw URLError(.timedOut) }
        messages.append(DotMessage(
            id: clientID, role: .user, text: text, createdAt: Date(), status: .delivered, inReplyTo: nil
        ))
        if loseResponse { throw URLError(.networkConnectionLost) }
        return try await dotSnapshot()
    }
}
