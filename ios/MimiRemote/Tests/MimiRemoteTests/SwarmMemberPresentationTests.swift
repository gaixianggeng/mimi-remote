import XCTest
@testable import MimiRemote

final class SwarmMemberPresentationTests: XCTestCase {
    func testExtractsSwarmMemberAttributionFromApprovalTexts() {
        XCTAssertEqual(
            SwarmMemberPresentation.memberLabel(
                from: "Agent requests command",
                "[Swarm @explorer] pwd"
            ),
            "@explorer"
        )
        XCTAssertEqual(
            SwarmMemberPresentation.memberLabel(from: "plain approval"),
            nil
        )
        XCTAssertEqual(
            SwarmMemberPresentation.firstAttribution(in: "[Swarm explorer] Run tests"),
            "@explorer"
        )
    }

    func testDisplayNamePrefersNicknameThenHandleInStatusMessage() {
        let named = SessionContextSubagent(
            id: "child-1",
            nickname: "@coder",
            status: "running",
            statusMessage: "@coder: reading files"
        )
        XCTAssertEqual(SwarmMemberPresentation.displayName(for: named), "@coder")

        let fromMessage = SessionContextSubagent(
            id: "child-2",
            status: "running",
            statusMessage: "@reviewer awaiting approval"
        )
        XCTAssertEqual(SwarmMemberPresentation.displayName(for: fromMessage), "@reviewer")

        let spawnAgentFallback = SessionContextSubagent(
            id: "child-3",
            nickname: "spawnAgent",
            status: "running",
            statusMessage: "@explorer running"
        )
        XCTAssertEqual(SwarmMemberPresentation.displayName(for: spawnAgentFallback), "@explorer")
        XCTAssertEqual(
            SwarmMemberPresentation.preferredNickname(
                tool: "spawnAgent",
                statusMessage: "@coder reading"
            ),
            "@coder"
        )
        XCTAssertTrue(SwarmMemberPresentation.isProvisionalReceiverID("swarm-pending:item-1"))
        XCTAssertFalse(SwarmMemberPresentation.isProvisionalReceiverID("child-1"))
    }

    func testStatusHelpersCoverRequiredStates() {
        XCTAssertTrue(SwarmMemberPresentation.isRunning(status: "running"))
        XCTAssertTrue(SwarmMemberPresentation.isAwaitingApproval(status: nil, statusMessage: "@w awaiting approval"))
        XCTAssertTrue(SwarmMemberPresentation.isCompleted(status: "completed"))
        XCTAssertTrue(SwarmMemberPresentation.isFailed(status: "errored"))
        XCTAssertTrue(SwarmMemberPresentation.isCancelled(status: "interrupted", statusMessage: nil))
        XCTAssertTrue(SwarmMemberPresentation.shouldCollapse(memberCount: 3))
        XCTAssertFalse(SwarmMemberPresentation.shouldCollapse(memberCount: 2))
    }
}
