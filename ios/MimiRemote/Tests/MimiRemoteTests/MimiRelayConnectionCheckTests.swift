import XCTest
@testable import MimiRemote

@MainActor
final class MimiRelayConnectionCheckTests: XCTestCase {
    typealias Check = MimiRelayConnectionCheck

    func testRequiresCellularAvailabilityAndCurrentDefaultRoute() {
        func network(
            available: Bool = true, satisfied: Bool = true, wifi: Bool = false,
            ethernet: Bool = false, cellular: Bool = true
        ) -> Check.Network {
            .classify(
                cellularAvailable: available, satisfied: satisfied, usesWiFi: wifi,
                usesEthernet: ethernet, usesCellular: cellular
            )
        }

        XCTAssertEqual(network(), .cellular)
        XCTAssertEqual(network(wifi: true), .wifi)
        XCTAssertEqual(network(available: false), .unavailable)
        XCTAssertEqual(network(satisfied: false), .other)
        XCTAssertEqual(network(ethernet: true), .other)
        XCTAssertEqual(network(cellular: false), .other)

        var check = Check()
        for blocked in [Check.Network.checking, .wifi, .other, .unavailable] {
            check.updateNetwork(blocked)
            check.start()
            XCTAssertNil(check.attempt)
        }
    }

    func testReturningToCellularDoesNotAcceptSuccessFromPreviousAttempt() throws {
        var check = Check()
        check.updateNetwork(.cellular)
        check.start()
        let first = try XCTUnwrap(check.attempt)
        check.start()
        XCTAssertEqual(check.attempt, first)
        check.updateNetwork(.wifi)
        check.updateNetwork(.cellular)
        check.start()
        let second = try XCTUnwrap(check.attempt)
        check.finish(.connected(.direct), attempt: first)
        XCTAssertNil(check.result)
        XCTAssertEqual(check.attempt, second)
        check.finish(.failed, attempt: second)
        XCTAssertEqual(check.result, .failed)
        check.start()
        XCTAssertNil(check.result)
        check.finish(.connected(.derp), attempt: try XCTUnwrap(check.attempt))
        XCTAssertEqual(check.result, .connected(.derp))
    }

    func testCompletedCheckSurvivesControlCenterAndWiFiUntilDismissed() throws {
        var check = Check()
        check.updateNetwork(.cellular)
        check.start()
        XCTAssertFalse(check.canPerformAction)
        check.finish(.connected(.direct), attempt: try XCTUnwrap(check.attempt))
        for network in [Check.Network.checking, .wifi, .other, .unavailable, .cellular, .wifi] {
            check.updateNetwork(network)
            check.connectionChanged()
            XCTAssertEqual(check.network, network)
            XCTAssertTrue(check.canPerformAction)
            check.start()
            XCTAssertNil(check.attempt)
            XCTAssertEqual(check.result, .connected(.direct))
        }
        check.reset()
        XCTAssertFalse(check.canPerformAction)
        XCTAssertNil(check.result)
    }

    func testRequiresMatchingInstalledComputerEvenAfterSuccessfulPing() async {
        let wrong = await Check.run(expectedInstallationID: "desk", isCurrent: { true }) {
            self.diagnostic()
        } identify: { "laptop" }
        XCTAssertEqual(wrong, .wrongComputer)
        let missing = await Check.run(expectedInstallationID: nil, isCurrent: { true }) {
            XCTFail("No known computer")
            return nil
        } identify: { nil }
        XCTAssertEqual(missing, .wrongComputer)
        let failed = await Check.run(expectedInstallationID: "desk", isCurrent: { true }) {
            self.diagnostic()
        } identify: { throw URLError(.timedOut) }
        XCTAssertEqual(failed, .failed)
    }

    func testNoPreviousMeasurementOrChangedRouteCanAuthorizeSuccess() async {
        var current = true
        let changed = await Check.run(expectedInstallationID: "desk", isCurrent: { current }) {
            current = false
            return self.diagnostic()
        } identify: {
            XCTFail("Do not send credentials after a route change")
            return "desk"
        }
        XCTAssertEqual(changed, .changed)
        current = true
        let late = await Check.run(expectedInstallationID: "desk", isCurrent: { current }) {
            self.diagnostic()
        } identify: {
            current = false
            return "desk"
        }
        XCTAssertEqual(late, .changed)
        let noMeasurement = await Check.run(expectedInstallationID: "desk", isCurrent: { true }) {
            nil
        } identify: { "desk" }
        XCTAssertEqual(noMeasurement, .changed)
    }

    func testOnlyFreshSuccessfulPathEvidenceNamesTheTransport() async {
        let cases: [(String, Bool, ManagedConnectionEventPath)] = [
            ("direct", true, .direct), ("derp", true, .derp), ("peer-relay", true, .peerRelay),
            ("direct", false, .unknown), ("other", true, .unknown)
        ]
        for (path, succeeded, expected) in cases {
            let result = await Check.run(expectedInstallationID: "desk", isCurrent: { true }) {
                self.diagnostic(path: path, succeeded: succeeded)
            } identify: { " Desk " }
            XCTAssertEqual(result, .connected(expected))
        }
    }

    private func diagnostic(path: String = "direct", succeeded: Bool = true) -> TailcatPathDiagnostic {
        TailcatPathDiagnostic(
            id: UUID(), checkedAt: Date(), path: path, latencyMillis: nil, derpRegionCode: nil,
            succeeded: succeeded, requestLatencyMillis: nil, requestSucceeded: nil
        )
    }
}
