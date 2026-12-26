import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

@MainActor
final class SettingsRowStyleTests: XCTestCase {
    func testStandardRowUses52PointMinimumHeight() {
        XCTAssertEqual(measuredHeight(kind: .standard, dynamicTypeSize: .large), 52, accuracy: 0.5)
    }

    func testDescriptiveAndAccessibilityRowsUse76PointMinimumHeight() {
        XCTAssertEqual(measuredHeight(kind: .descriptive, dynamicTypeSize: .large), 76, accuracy: 0.5)
        XCTAssertEqual(measuredHeight(kind: .standard, dynamicTypeSize: .accessibility1), 76, accuracy: 0.5)
    }

    func testLongContentCanGrowBeyondMinimumHeight() {
        let view = Text(String(repeating: "设置说明 ", count: 30))
            .fixedSize(horizontal: false, vertical: true)
            .settingsRow(.descriptive)
            .environment(\.dynamicTypeSize, .accessibility3)

        XCTAssertGreaterThan(measuredHeight(view), 76)
    }

    func testDiagnosticGroupsKeepActionableItemsFirstAndPreserveServiceOrder() {
        let checks = [
            DoctorDiagnosticCheck(name: "codex", ok: true, level: nil, message: "", fix: nil),
            DoctorDiagnosticCheck(name: "tailscale", ok: false, level: "warning", message: "", fix: nil),
            DoctorDiagnosticCheck(name: "projects", ok: false, level: "error", message: "", fix: nil),
            DoctorDiagnosticCheck(name: "runtime", ok: true, level: nil, message: "", fix: nil)
        ]
        let report = DoctorDiagnosticReport(ok: false, version: "", listen: "", checks: checks)
        XCTAssertEqual(report.summaryStatus, .failed)
        XCTAssertEqual(report.groups.map(\.status), [.failed, .warning, .passed])
        XCTAssertEqual(report.groups.map { $0.checks.map(\.name) }, [["projects"], ["tailscale"], ["codex", "runtime"]])
        XCTAssertNotNil(report.groups.first?.checks.first?.displayFix)

        let available = DoctorDiagnosticReport(ok: true, version: "", listen: "", checks: Array(checks.prefix(2)))
        XCTAssertEqual(available.summaryStatus, .warning)
        XCTAssertEqual(available.groups.map(\.status), [.warning, .passed])
        let passed = DoctorDiagnosticReport(ok: true, version: "", listen: "", checks: [checks[0]])
        XCTAssertEqual(passed.summaryStatus, .passed)
        XCTAssertEqual(passed.groups.map(\.status), [.passed])
    }

    func testCapabilityOriginOmitsPrivateEndpointDetails() {
        XCTAssertEqual(
            CapabilityListPresentation.serviceOrigin("https://example.invalid:8443/workspace?name=demo#section"),
            "https://example.invalid:8443"
        )
        XCTAssertNil(CapabilityListPresentation.serviceOrigin("not a URL"))
        XCTAssertNil(CapabilityListPresentation.serviceOrigin(nil))
    }

    func testOnlyCompletedCapabilityLookupCanShowEmptyResult() {
        let empty = CapabilityListResponse(path: nil, skills: [], mcpServers: [])
        let loading = CapabilityListPresentation(list: nil, isRefreshing: true, error: "old error")
        XCTAssertFalse(loading.showsEmptyResult)
        XCTAssertNil(loading.failureTitle)
        XCTAssertEqual(loading.workspacePath(selectedPath: "next"), "next")
        XCTAssertTrue(CapabilityListPresentation(list: empty, isRefreshing: false, error: nil).showsEmptyResult)
        for list in [nil, empty] {
            let failed = CapabilityListPresentation(list: list, isRefreshing: false, error: "offline")
            XCTAssertFalse(failed.showsEmptyResult)
            XCTAssertEqual(failed.failureTitle, L10n.text("ui.capabilities_load_failed"))
        }
        let skill = SkillCapability(name: "demo", description: nil, scope: "user", path: "demo", enabled: true)
        let cached = CapabilityListResponse(path: nil, skills: [skill], mcpServers: [])
        let stale = CapabilityListPresentation(list: cached, isRefreshing: false, error: "offline")
        XCTAssertNil(stale.workspacePath(selectedPath: "next"))
        XCTAssertEqual(stale.failureTitle, L10n.text("ui.capabilities_last_result"))
        XCTAssertTrue(stale.hasItems)
        XCTAssertFalse(stale.showsEmptyResult)
    }

    private func measuredHeight(
        kind: SettingsRowKind,
        dynamicTypeSize: DynamicTypeSize
    ) -> CGFloat {
        measuredHeight(
            Color.clear
                .frame(height: 1)
                .settingsRow(kind)
                .environment(\.dynamicTypeSize, dynamicTypeSize)
        )
    }

    private func measuredHeight<V: View>(_ view: V) -> CGFloat {
        let controller = UIHostingController(rootView: view)
        return controller.sizeThatFits(in: CGSize(width: 320, height: 2_000)).height
    }
}
