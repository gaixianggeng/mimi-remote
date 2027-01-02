import AppKit
import XCTest
@testable import MimiRemoteMac

final class ClaudeDesktopLinkTests: XCTestCase {
    private let desktop = SessionOpenTarget.claudeDesktop
    private let terminal = SessionOpenTarget.terminal(.terminal)

    private func session(
        id: String = UUID().uuidString,
        cwd: String = FileManager.default.temporaryDirectory.path,
        activity: DesktopSession.Activity = .idle,
        holder: DesktopSession.Holder? = nil,
        provider: ClaudeProvider = .officialCandidate,
        visible: Bool? = true
    ) -> DesktopSession {
        DesktopSession(
            threadID: id, runtime: .claude, title: "示例", projectName: "示例", cwd: cwd,
            updatedAt: nil, activity: activity, holder: holder, claudeProvider: provider,
            claudeDesktopHistoryVisible: visible
        )
    }

    func testManagedLinkPolicyRejectsDisabledOrUnrecognizedValues() {
        XCTAssertFalse(ClaudeDesktopLink.managedDeepLinksDisabled([:]))
        XCTAssertFalse(ClaudeDesktopLink.managedDeepLinksDisabled(["disableDeepLinkRegistration": false]))
        XCTAssertTrue(ClaudeDesktopLink.managedDeepLinksDisabled(["disableDeepLinkRegistration": true]))
        XCTAssertTrue(ClaudeDesktopLink.managedDeepLinksDisabled(["disableDeepLinkRegistration": "unexpected"]))
    }

    func testResumeHasExactlyOneUUIDParameter() throws {
        let id = UUID().uuidString.lowercased()
        let url = try XCTUnwrap(ClaudeDesktopLink.resumeURL(threadID: id))
        XCTAssertEqual(url.absoluteString, "claude://resume?session=\(id)")
        for invalid in ["", "invalid", id + "&q=text", id + "\0", " " + id, id.replacingOccurrences(of: "-", with: "")] {
            XCTAssertNil(ClaudeDesktopLink.resumeURL(threadID: invalid))
            for target in [terminal, desktop] {
                XCTAssertNotNil(ClaudeHandoffEligibility.unavailableReason(for: session(id: invalid), target: target, desktop: .available))
            }
        }
    }

    func testVersionRequiresParseableMinimumWithNoMaximum() {
        XCTAssertFalse(ClaudeDesktopLink.supportsVersion(nil))
        for version in ["", "1.1", "1..9669", "1.1.9669-beta", "1.1.9668", "1.0.10000", "0.99.99999", "6.6395.x"] {
            XCTAssertFalse(ClaudeDesktopLink.supportsVersion(version), version)
        }
        for version in ["1.1.9669", "1.1.9670", "1.2.0", "6.6395.0", "9.0.0", "100.0.0.24"] {
            XCTAssertTrue(ClaudeDesktopLink.supportsVersion(version), version)
        }
    }

    func testDesktopRequiresInstallationRegisteredHandlerAndPermittedDeepLinks() {
        func probe(
            installed: Bool = true,
            version: String? = "6.6395.0",
            handler: String? = SessionOpenTarget.claudeDesktopBundleID,
            blocked: Bool = false
        ) -> ClaudeDesktopAvailability {
            ClaudeDesktopLink.evaluate(installed: installed, version: version, handlerBundleID: handler, policyDisabled: blocked)
        }
        XCTAssertEqual(probe(), .available)
        XCTAssertEqual(probe(installed: false), .notInstalled)
        XCTAssertEqual(probe(version: nil), .unsupportedVersion)
        XCTAssertEqual(probe(version: "1.1.9668"), .unsupportedVersion)
        XCTAssertEqual(probe(handler: nil), .invalidHandler)
        XCTAssertEqual(probe(handler: "org.example.other"), .invalidHandler)
        XCTAssertEqual(probe(blocked: true), .disabledByPolicy)
    }

    func testNoPreferenceOrBlockedDesktopPreferenceChoosesAvailableTerminal() {
        let installed = Set([desktop.bundleID, terminal.bundleID, TerminalApp.ghostty.bundleID])
        let candidates = SessionOpenTarget.candidates(for: .claude, installedBundleIDs: installed)
        func preferred(_ stored: String?, _ availability: ClaudeDesktopAvailability, _ item: DesktopSession) -> SessionOpenTarget? {
            SessionOpenTarget.preferred(
                stored: stored, candidates: candidates, installedBundleIDs: installed,
                claudeDesktopAllowed: desktop.unavailableReason(for: item, installedBundleIDs: installed, claudeDesktop: availability) == nil
            )
        }
        XCTAssertEqual(preferred(nil, .available, session()), .terminal(.ghostty))
        XCTAssertEqual(preferred("", .available, session()), .terminal(.ghostty))
        XCTAssertEqual(preferred(terminal.storageValue, .available, session()), terminal)
        XCTAssertEqual(preferred(desktop.storageValue, .available, session()), desktop)
        for availability in [ClaudeDesktopAvailability.notInstalled, .unsupportedVersion, .invalidHandler, .disabledByPolicy] {
            XCTAssertEqual(preferred(desktop.storageValue, availability, session()), .terminal(.ghostty))
        }
        for provider in [ClaudeProvider.customEndpoint, .thirdPartyProvider] {
            XCTAssertEqual(preferred(desktop.storageValue, .available, session(provider: provider)), .terminal(.ghostty))
        }
        let onlyDesktop = Set([desktop.bundleID])
        XCTAssertEqual(SessionOpenTarget.candidates(for: .claude, installedBundleIDs: onlyDesktop), [desktop, terminal])
        XCTAssertEqual(SessionOpenTarget.preferred(stored: nil, candidates: [desktop, terminal], installedBundleIDs: onlyDesktop), terminal)
    }

    func testThirdPartyAndUnsharedHistoryExplainTerminalFallback() throws {
        let installed = Set([desktop.bundleID, terminal.bundleID])
        for provider in [ClaudeProvider.customEndpoint, .thirdPartyProvider] {
            let item = session(provider: provider)
            let reason = try XCTUnwrap(desktop.unavailableReason(for: item, installedBundleIDs: installed, claudeDesktop: .available))
            XCTAssertTrue(desktop.menuTitle(for: item, reason: reason).contains("第三方"))
            XCTAssertTrue(desktop.menuTitle(for: item, reason: reason).contains("在终端继续"))
            XCTAssertNil(terminal.unavailableReason(for: item, installedBundleIDs: installed))
            XCTAssertEqual(terminal.menuTitle(for: item, reason: nil), "在终端继续")
        }
        for visible: Bool? in [false, nil] {
            let item = session(visible: visible)
            XCTAssertNotNil(desktop.unavailableReason(for: item, installedBundleIDs: installed, claudeDesktop: .available))
            XCTAssertNil(terminal.unavailableReason(for: item, installedBundleIDs: installed))
        }
    }

    func testManagedTurnMayReachConfirmationButExternalHoldersCannot() {
        for target in [desktop, terminal] {
            for activity in [DesktopSession.Activity.running, .waitingForInput, .waitingForApproval, .idle, .failed] {
                XCTAssertNil(ClaudeHandoffEligibility.unavailableReason(for: session(activity: activity), target: target, desktop: .available))
            }
            for owner in [DesktopSession.Holder.claudeDesktop, .claudeTerminal, .otherClaudeProcess] {
                XCTAssertNotNil(ClaudeHandoffEligibility.unavailableReason(for: session(holder: owner), target: target, desktop: .available))
            }
            for cwd in ["", "relative", "~/project", "/invalid\0"] {
                XCTAssertNotNil(ClaudeHandoffEligibility.unavailableReason(for: session(cwd: cwd), target: target, desktop: .available))
            }
        }
    }

    func testListParsesProviderHistoryAndAccessWithoutInferringLogin() throws {
        var fields: [String: Any] = [
            "id": UUID().uuidString, "cwd": FileManager.default.temporaryDirectory.path,
            "claudeProvider": "customEndpoint", "claudeDesktopHistoryVisible": true
        ]
        let item = try XCTUnwrap(DesktopSessionParser.session(from: fields, runtime: .claude))
        XCTAssertEqual(item.claudeProvider, .customEndpoint)
        XCTAssertEqual(item.claudeDesktopHistoryVisible, true)
        fields["claudeProvider"] = "newProvider"
        fields.removeValue(forKey: "claudeDesktopHistoryVisible")
        let old = try XCTUnwrap(DesktopSessionParser.session(from: fields, runtime: .claude))
        XCTAssertEqual(old.claudeProvider, .unknown)
        XCTAssertNil(old.claudeDesktopHistoryVisible)
        for annotation in [["readOnly": true], ["cwdMissing": true]] {
            fields["mimiRemote"] = annotation
            fields["claudeDesktopHistoryVisible"] = true
            let restricted = try XCTUnwrap(DesktopSessionParser.session(from: fields, runtime: .claude))
            for target in [desktop, terminal] {
                XCTAssertNotNil(ClaudeHandoffEligibility.unavailableReason(for: restricted, target: target, desktop: .available))
            }
        }
    }

    @MainActor
    func testLoginPromptRequiresExplicitImportChoiceAndDefaultsToCancellation() {
        for provider in [ClaudeProvider.officialCandidate, .unknown] {
            XCTAssertTrue(desktop.menuTitle(for: session(provider: provider), reason: nil).contains("需确认登录"))
        }
        XCTAssertEqual(ClaudeHandoffConfirmation.loginChoice(forResponse: .alertFirstButtonReturn), .cancel)
        XCTAssertEqual(ClaudeHandoffConfirmation.loginChoice(forResponse: .alertSecondButtonReturn), .terminal)
        XCTAssertEqual(ClaudeHandoffConfirmation.loginChoice(forResponse: .alertThirdButtonReturn), .checkLogin)
        let fourth = NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + 3)
        XCTAssertEqual(ClaudeHandoffConfirmation.loginChoice(forResponse: fourth), .attemptImport)
        XCTAssertEqual(ClaudeHandoffConfirmation.loginChoice(forResponse: .abort), .cancel)
    }
}
