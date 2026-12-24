import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

@MainActor
final class ComposerCapsuleTests: XCTestCase {
    func testVoiceKeepsItsEndButtonWhilePartialTranscriptIsSendable() {
        XCTAssertEqual(PhoneComposerPresentation.trailingAction(
            canSubmitDraft: true, isStopPrimaryAction: false, isVoiceActive: true
        ), .voice)
        XCTAssertEqual(PhoneComposerPresentation.trailingAction(
            canSubmitDraft: true, isStopPrimaryAction: false, isVoiceActive: false
        ), .send)
    }

    func testModelCapsuleOnlyShortensKnownPrefixes() {
        XCTAssertEqual(ComposerModelCapsule.compactName("GPT-6.3-Astra"), "6.3 Astra")
        XCTAssertEqual(ComposerModelCapsule.compactName("gpt-5.6 Sol"), "5.6 Sol")
        XCTAssertEqual(ComposerModelCapsule.compactName("Claude Opus 5"), "Opus 5")
        XCTAssertEqual(ComposerModelCapsule.compactName("Custom-GPT-Claude"), "Custom-GPT-Claude")
        XCTAssertEqual(ComposerModelCapsule.compactName("GPT-"), "GPT-")
    }

    func testPermissionCapsuleShowsEffectiveRiskAndKeepsFullMenuLabels() {
        let full = ComposerPermissionMenuLabel.resolve(
            preservesThreadSettings: true, selectedMode: .readOnly,
            selectedProfileID: nil, activeProfileID: ":danger-full-access"
        )
        XCTAssertEqual(full.mode, .fullAccess)
        XCTAssertEqual(full.capsuleTitle(for: "codex"), "Turbo")
        XCTAssertEqual(full.menuTitle, ComposerPermissionMode.fullAccess.title)
        XCTAssertEqual(full.capsuleSymbol, "exclamationmark.shield")
        XCTAssertEqual(ComposerPermissionMenuLabel.nextProfile(":danger-full-access").mode, .fullAccess)
        XCTAssertEqual(ComposerPermissionMenuLabel.nextMode(.fullAccess).capsuleTitle(for: "agy"), "Turbo")
        XCTAssertFalse(full.matchesProfile(":danger-full-access"))

        let next = ComposerPermissionMenuLabel.resolve(
            preservesThreadSettings: false, selectedMode: .autoApprove,
            selectedProfileID: nil, activeProfileID: ":danger-full-access"
        )
        XCTAssertEqual(next.mode, .autoApprove)
        XCTAssertEqual(next.capsuleTitle(for: "codex"), "Auto")
        XCTAssertEqual(next.menuTitle, ComposerPermissionMode.autoApprove.title)
        XCTAssertNil(ComposerPermissionMenuLabel.inherited.mode)
        XCTAssertNil(ComposerPermissionMenuLabel.nextProfile("team-profile").mode)
        XCTAssertEqual(ComposerPermissionMenuLabel.nextProfile("team-profile").capsuleTitle(for: "codex"), "team-profile")
        XCTAssertTrue(ComposerPermissionMenuLabel.sessionProfile("team-profile").matchesProfile("team-profile"))
        XCTAssertFalse(ComposerPermissionMenuLabel.nextProfile("other").matchesProfile("team-profile"))
    }

    func testPermissionShortNamesDistinguishApprovalPolicies() {
        XCTAssertEqual(ComposerPermissionMode.requestApproval.shortTitle(for: "codex"), "Review")
        XCTAssertEqual(ComposerPermissionMode.readOnly.shortTitle(for: "codex"), "Read Only")
        XCTAssertEqual(ComposerPermissionMode.acceptEdits.shortTitle(for: "agy"), "Edits")
        let full = ComposerPermissionMenuLabel.sessionProfile(":danger-full-access")
        for runtime in ["codex", "claude", "antigravity"] {
            XCTAssertEqual(full.capsuleTitle(for: runtime), "Turbo")
            XCTAssertTrue(ComposerPermissionMode.fullAccess.submenuTitle(for: runtime).hasPrefix("Turbo · "))
            XCTAssertEqual(ComposerPermissionMode.fullAccess.menuDetail(for: runtime), L10n.text("ui.composer_turbo_detail"))
        }
        for runtime in ["deepseek", "dsh", "deepseek-harness", "unknown"] {
            XCTAssertEqual(full.capsuleTitle(for: runtime), "Full Access")
            XCTAssertEqual(ComposerPermissionMode.fullAccess.submenuTitle(for: runtime), L10n.text("ui.composer_full_access_option"))
            XCTAssertEqual(ComposerPermissionMode.fullAccess.menuDetail(for: runtime), L10n.text("ui.composer_full_access_detail"))
        }
    }

    func testFullAccessWarningReservesOnlyOneControlWhenCollapsed() throws {
        let suite = "ComposerCapsuleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = ThemeStore(defaults: defaults)
        let permission = ComposerPermissionMenuLabel.nextMode(.fullAccess)
        func measure(_ title: String, collapsed: Bool) -> CGSize {
            let capsule = ComposerPermissionCapsule(
                title: title, systemImage: permission.capsuleSymbol, risk: true,
                wrapsTitle: true, iconOnly: collapsed, showsChevron: true
            )
            let host = UIHostingController(rootView: capsule.environmentObject(theme))
            return host.sizeThatFits(in: CGSize(width: 260, height: 120))
        }
        let title = permission.capsuleTitle(for: "codex")
        let icon = measure(title, collapsed: true)
        XCTAssertEqual(icon.width, 44, accuracy: 0.5)
        XCTAssertEqual(icon.height, 44, accuracy: 0.5)
        let expanded = measure(title, collapsed: false)
        XCTAssertGreaterThan(expanded.width, icon.width)
        XCTAssertLessThan(expanded.width, measure("Full Access", collapsed: false).width)
        XCTAssertLessThan(expanded.width, measure(permission.menuTitle, collapsed: false).width)
        XCTAssertEqual(expanded.height, icon.height, accuracy: 0.5)
    }

    func testCapsulesKeepHitTargetsUnderWidthPressure() throws {
        let suite = "ComposerCapsuleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = ThemeStore(defaults: defaults)
        let labels = [
            AnyView(ComposerModelCapsule(title: "GPT-6.3-Astra", effort: "Ultra")),
            AnyView(ComposerPermissionCapsule(
                title: ComposerPermissionMenuLabel.nextMode(.fullAccess).capsuleTitle(for: "codex"),
                systemImage: ComposerPermissionMode.fullAccess.systemImage, risk: true, showsChevron: true
            ))
        ]
        for label in labels {
            let host = UIHostingController(rootView: label.environmentObject(theme))
            for width: CGFloat in [48, 120, 240] {
                let size = host.sizeThatFits(in: CGSize(width: width, height: 240))
                XCTAssertGreaterThanOrEqual(size.height, 44)
                XCTAssertGreaterThanOrEqual(size.width, 44)
                XCTAssertLessThanOrEqual(size.width, width + 0.5)
            }
        }
    }
}
