import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

@MainActor
final class ConnectionProfileRenameTests: XCTestCase {
    func testLegacyNamesUseSavedOrderBeforeMenuAndSettingsSort() throws {
        let suite = "LegacyDuplicateNames.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let data = Data("""
        [
          {"id":"z","displayName":"Studio","endpoint":"http://127.0.0.1:8781","lastSuccessfulAt":4},
          {"id":"m","displayName":"Studio","endpoint":"http://studio.local:8787","lastSuccessfulAt":1},
          {"id":"b","displayName":"Studio","endpoint":"http://127.0.0.1:8782","lastSuccessfulAt":2},
          {"id":"a","displayName":"Studio","endpoint":"http://127.0.0.1:8783","lastSuccessfulAt":3}
        ]
        """.utf8)
        defaults.set(data, forKey: "agentd.connectionProfiles.v1")
        let profiles = AppStore.loadConnectionProfiles(from: defaults)
        let model = ConnectionProfileSettingsModel(profiles: profiles, activeProfileID: "b")
        let menu = HostSwitchMenuOption.menuProfiles(profiles)
        let names = ConnectionProfileDisplayNames(profiles)

        XCTAssertEqual(menu.map(\.id), ["m", "b", "a", "z"])
        XCTAssertEqual(menu.compactMap { names[$0.id] }, ["Studio", "Studio (2)", "Studio (3)", "Studio"])
        XCTAssertEqual(model.current?.displayName, "Studio (2)")
        XCTAssertEqual(model.current?.methodTitle, HostSwitchConnectionMethod.local.displayTitle)
        XCTAssertEqual(model.others.map(\.id), ["z", "a", "m"])
        XCTAssertEqual(model.others.map(\.displayName), ["Studio", "Studio (3)", "Studio"])
        XCTAssertNotEqual(model.others.last?.methodTitle, model.current?.methodTitle)
        XCTAssertNil(names["missing"])
        XCTAssertNil(names[nil])
        XCTAssertEqual(profiles.map(\.displayName), Array(repeating: "Studio", count: 4))
        XCTAssertEqual(defaults.data(forKey: "agentd.connectionProfiles.v1"), data)
        XCTAssertNil(defaults.data(forKey: "agentd.connectionProfiles.v2"))
    }

    func testOrdinalsReserveLiteralNamesOnlyForTheSameMethod() {
        var profiles = ["a", "b", "c"].map { makeProfile(id: $0, displayName: "Studio") }
        profiles.append(makeProfile(id: "d", displayName: "Studio (2)"))
        profiles.append(makeProfile(id: "e", displayName: "Studio (3)"))
        let names = ConnectionProfileDisplayNames(profiles)
        XCTAssertEqual(profiles.compactMap { names[$0.id] }, [
            "Studio", "Studio (4)", "Studio (5)", "Studio (2)", "Studio (3)"
        ])
        let current = ConnectionProfileSettingsModel(profiles: profiles, activeProfileID: "b").current
        XCTAssertEqual(current?.displayName, "Studio (4)")
        XCTAssertEqual(current?.profile.displayName, "Studio")

        profiles[3].displayName = "Office"
        profiles[4] = ConnectionProfile(
            id: "e", displayName: "Studio (3)", endpoint: "https://other.example.invalid", lastSuccessfulAt: nil
        )
        let updated = ConnectionProfileDisplayNames(profiles)
        XCTAssertEqual(updated["b"], "Studio (2)")
        XCTAssertEqual(updated["c"], "Studio (3)")
        XCTAssertEqual(updated["e"], "Studio (3)")
        XCTAssertNotNil(updated.methodTitle(for: "e"))
        XCTAssertNotEqual(updated.methodTitle(for: "e"), updated.methodTitle(for: "c"))
        let model = ConnectionProfileSettingsModel(profiles: profiles, activeProfileID: "e")
        let automatic = model.others.first { $0.id == "c" }
        XCTAssertEqual(model.current?.displayName, automatic?.displayName)
        XCTAssertNotEqual(model.current?.standaloneName, automatic?.standaloneName)
        XCTAssertEqual(updated.standaloneName(for: "b"), "Studio (2)")
        XCTAssertEqual(updated.standaloneName(for: "d"), "Office")
        XCTAssertNil(updated.standaloneName(for: nil))
        XCTAssertNil(updated.standaloneName(for: "removed"))
    }

    func testStandaloneNamesReserveLiteralMethodSuffixesRegardlessOfSavedOrder() {
        let direct = makeProfile(id: "a", displayName: "Studio")
        let web = ConnectionProfile(
            id: "b", displayName: "Studio", endpoint: "https://desktop.example.invalid", lastSuccessfulAt: nil
        )
        let literal = makeProfile(id: "c", displayName: "Studio · HTTPS")
        let numbered = makeProfile(id: "d", displayName: "Studio · HTTPS (2)")
        for profiles in [[direct, web, literal, numbered], [numbered, literal, web, direct]] {
            let model = ConnectionProfileSettingsModel(profiles: profiles, activeProfileID: "b")
            XCTAssertEqual(model.current?.displayName, "Studio")
            XCTAssertEqual(model.current?.standaloneName, "Studio · HTTPS (3)")
            XCTAssertEqual(model.current?.profile.displayName, "Studio")
            let names = ConnectionProfileDisplayNames(profiles)
            XCTAssertEqual(names.standaloneName(for: "c"), literal.displayName)
            XCTAssertEqual(names.standaloneName(for: "d"), numbered.displayName)
            XCTAssertEqual(Set(profiles.compactMap { names.standaloneName(for: $0.id) }).count, profiles.count)
        }
    }

    func testPreviousLineCannotImpersonateLiteralNamesAcrossRoutes() {
        func web(_ id: String) -> ConnectionProfile {
            ConnectionProfile(id: id, displayName: "Studio", endpoint: "https://studio.example", lastSuccessfulAt: nil)
        }
        let local = makeProfile(id: "local", displayName: "Studio (2)")
        let literal = makeProfile(id: "target", displayName: "Studio (2) · HTTPS")
        let profiles = [web("first"), web("b"), local, literal]
        let names = ConnectionProfileDisplayNames(profiles)
        let previous = HostSwitchPreviousHost(profileID: "b", displayName: "Studio", method: .https)
        let failure = HostSwitchFailure.make(
            targetProfileID: literal.id, targetName: literal.displayName, targetRoute: .lan, targetMethod: .local,
            error: URLError(.timedOut), previous: previous, previousStillConnected: true,
            hasActiveMimiEntitlement: false
        ).resolvingDisplayNames(in: profiles)
        XCTAssertEqual(failure.targetName, literal.displayName)
        XCTAssertEqual(failure.summary.previous?.method, .https)
        XCTAssertEqual(failure.summary.previous?.methodTitle, "HTTPS (2)")
        XCTAssertTrue(failure.summary.previousLine?.contains("Studio (2) · HTTPS (2)") == true)
        XCTAssertTrue(failure.summary.accessibilityText.contains("HTTPS (2)"))
        XCTAssertEqual(names.methodTitle(for: "b"), "HTTPS (2)")
        XCTAssertEqual(names.standaloneName(for: "b"), "Studio (2) · HTTPS (2)")

        // 即使原名互不相同，附加实际线路后的整行也不能重用另一台电脑的名称。
        let via = L10n.format("ui.host_switch_effective_method", "HTTPS")
        let pair = [web("b"), makeProfile(id: "d", displayName: "Studio · HTTPS")]
        let more = pair + [makeProfile(id: "extra", displayName: "Studio · \(via)")]
        for sample in [pair, more, Array(more.reversed())] {
            let labels = ConnectionProfileDisplayNames(sample)
            let resolved = previous.resolvingDisplayName(in: labels)
            let description = "\(resolved.displayName) · \(resolved.methodTitle)"
            XCTAssertFalse(sample.compactMap { labels.standaloneName(for: $0.id) }.contains(description))
            XCTAssertEqual(resolved.method, .https)
            XCTAssertEqual(resolved.displayName, "Studio")
        }
    }

    func testSwitchFailureResolvesBothNamesForAlertInlineRowAndVoiceOver() {
        var profiles = ["a", "b", "c"].map { makeProfile(id: $0, displayName: "Studio") }
        let failure = HostSwitchFailure.make(
            targetProfileID: "c",
            targetName: "Studio",
            targetRoute: .tailscale,
            targetMethod: .tailscale,
            error: URLError(.timedOut),
            previous: HostSwitchPreviousHost(profileID: "b", displayName: "Studio", method: .mimiRelay),
            previousStillConnected: true,
            hasActiveMimiEntitlement: false
        )
        let numbered = failure.resolvingDisplayNames(in: profiles)
        XCTAssertEqual(numbered.targetProfileID, "c")
        XCTAssertEqual(numbered.title, L10n.format("ui.host_switch_failed_title", "Studio (3)"))
        XCTAssertTrue(numbered.alertMessage.contains("Studio (2)"))
        XCTAssertTrue(numbered.summary.accessibilityText.contains("Studio (2)"))
        XCTAssertEqual(numbered.summary.previous?.method, .mimiRelay)
        XCTAssertTrue(numbered.summary.previousStillConnected)
        XCTAssertEqual(numbered.guidance, failure.guidance)
        XCTAssertEqual(failure.resolvingDisplayNames(in: []), failure)

        profiles[0].displayName = "Office"
        let updated = failure.resolvingDisplayNames(in: profiles)
        XCTAssertEqual(updated.targetName, "Studio (2)")
        XCTAssertEqual(updated.summary.previous?.displayName, "Studio")
        profiles[1].displayName = "Travel"
        let unique = failure.resolvingDisplayNames(in: profiles)
        XCTAssertEqual(unique.targetName, "Studio")
        XCTAssertEqual(unique.summary.previous?.displayName, "Travel")
        XCTAssertFalse(unique.summary.accessibilityText.contains("(2)"))
    }

    func testPreviousHostAfterRelayFallbackDoesNotLookLikeTheBuiltInTarget() {
        let profiles = [
            ConnectionProfile(id: "a", displayName: "Studio", endpoint: "https://a.example",
                              lastSuccessfulAt: nil, connectionRoute: .managedTailcat),
            ConnectionProfile(id: "b", displayName: "Studio", endpoint: "https://b.example",
                              lastSuccessfulAt: nil, connectionRoute: .customTailcat)
        ]
        let names = ConnectionProfileDisplayNames(profiles)
        let previous = HostSwitchPreviousHost(profileID: "a", displayName: "Studio", method: .builtIn)
        let failure = HostSwitchFailure.make(
            targetProfileID: "b",
            targetName: "Studio",
            targetRoute: .customTailcat,
            targetMethod: .builtIn,
            error: ConnectionProfileError.installationIdentityMismatch(profileName: "Studio"),
            previous: previous,
            previousStillConnected: true,
            hasActiveMimiEntitlement: false
        ).resolvingDisplayNames(in: profiles)

        let saved = "Studio · \(HostSwitchConnectionMethod.mimiRelay.displayTitle)"
        XCTAssertEqual(previous.resolvingDisplayName(in: names).displayName, saved)
        XCTAssertEqual(failure.summary.previous?.displayName, saved)
        XCTAssertEqual(failure.summary.previous?.method, .builtIn)
        let via = L10n.format("ui.host_switch_effective_method", HostSwitchConnectionMethod.builtIn.displayTitle)
        XCTAssertTrue(failure.summary.accessibilityText.contains(HostSwitchConnectionMethod.mimiRelay.displayTitle))
        XCTAssertTrue(failure.summary.accessibilityText.contains(via))
        XCTAssertFalse(failure.summary.accessibilityText.contains("·"))
        XCTAssertTrue(failure.summary.previousLine?.contains(via) == true)
        XCTAssertTrue(failure.alertMessage.contains(saved))
        XCTAssertEqual(failure.targetName, names.standaloneName(for: "b"))
        XCTAssertTrue(failure.guidance.contains(names.standaloneName(for: "b") ?? "missing"))
        let unchanged = HostSwitchPreviousHost(profileID: "a", displayName: "Studio", method: .mimiRelay)
        XCTAssertEqual(unchanged.resolvingDisplayName(in: names).displayName, "Studio")
    }

    func testIdentityMismatchGuidanceFollowsTargetNameOnly() {
        var profiles = ["a", "b"].map { makeProfile(id: $0, displayName: "Studio") }
        func failure(_ error: ConnectionProfileError) -> HostSwitchFailure {
            HostSwitchFailure.make(
                targetProfileID: "b",
                targetName: "Studio",
                targetRoute: .tailscale,
                targetMethod: .tailscale,
                error: error,
                previous: nil,
                previousStillConnected: false,
                hasActiveMimiEntitlement: false
            )
        }

        let mismatch = failure(.installationIdentityMismatch(profileName: "Studio"))
        let numbered = mismatch.resolvingDisplayNames(in: profiles)
        XCTAssertEqual(numbered.guidance, L10n.format("ui.mac_installation_identity_mismatch", "Studio (2)"))
        XCTAssertTrue(numbered.alertMessage.contains(numbered.guidance))
        profiles[1].displayName = "Office"
        let renamed = mismatch.resolvingDisplayNames(in: profiles)
        XCTAssertEqual(renamed.guidance, L10n.format("ui.mac_installation_identity_mismatch", "Office"))

        let duplicate = failure(.duplicateInstallation(profileName: "Studio"))
        XCTAssertEqual(duplicate.resolvingDisplayNames(in: profiles).guidance, duplicate.guidance)
    }

    func testPresentationKeepsOneRouteUntilExplicitDismissal() {
        let first = makeProfile(id: "mac-a", displayName: "Mac A")
        let second = makeProfile(id: "mac-b", displayName: "Mac B")
        var presentation = ConnectionProfileRenamePresentationState()

        presentation.present(first)
        XCTAssertEqual(
            presentation.route,
            ConnectionProfileRenameRoute(profile: first)
        )

        presentation.present(second)
        XCTAssertEqual(presentation.route?.profileID, first.id, "已有 Sheet 时不能替换其编辑目标")

        presentation.dismiss()
        XCTAssertNil(presentation.route)
        presentation.present(second)
        XCTAssertEqual(presentation.route?.profileID, second.id)
    }

    func testMarkedTextEditingChangedImmediatelyUpdatesDraftValidation() {
        let box = RenameDraftBox(ConnectionProfileRenameDraft(displayName: ""))
        let field = ConnectionProfileNameTextField(
            placeholder: "电脑名称",
            text: Binding(
                get: { box.draft.displayName },
                set: { box.draft.updateDisplayName($0) }
            ),
            onSubmit: {}
        )
        let coordinator = ConnectionProfileNameTextField.Coordinator(field)
        let textField = MarkedTextField()
        textField.text = "win"

        XCTAssertNotNil(textField.markedTextRange, "用例必须模拟输入法尚未提交的可见文本")
        coordinator.textDidChange(textField)

        XCTAssertEqual(box.draft.displayName, "win")
        XCTAssertNil(box.draft.validationMessage)
        XCTAssertTrue(box.draft.canSubmit)
    }

    func testDraftValidationTracksEmptyValidAndTooLongNames() {
        var draft = ConnectionProfileRenameDraft(displayName: "旧名称")
        XCTAssertTrue(draft.canSubmit)

        draft.updateDisplayName("   \n")
        XCTAssertEqual(
            draft.validationMessage,
            ConnectionProfileError.invalidDisplayName.localizedDescription
        )
        XCTAssertFalse(draft.canSubmit)

        draft.updateDisplayName("win")
        XCTAssertNil(draft.validationMessage)
        XCTAssertTrue(draft.canSubmit)

        draft.updateDisplayName(String(repeating: "a", count: AppStore.connectionProfileDisplayNameLimit + 1))
        XCTAssertEqual(
            draft.validationMessage,
            ConnectionProfileError.displayNameTooLong(
                maximum: AppStore.connectionProfileDisplayNameLimit
            ).localizedDescription
        )
        XCTAssertFalse(draft.canSubmit)
    }

    func testSaveAndCancelActionsControlDismissalWithoutCrossWriting() {
        var draft = ConnectionProfileRenameDraft(displayName: "新 Mac")
        var savedNames: [String] = []

        XCTAssertTrue(draft.perform(.cancel) { savedNames.append($0) })
        XCTAssertTrue(savedNames.isEmpty, "取消不能修改原名称")

        XCTAssertTrue(draft.perform(.save) { savedNames.append($0) })
        XCTAssertEqual(savedNames, ["新 Mac"])

        draft.updateDisplayName("   ")
        XCTAssertFalse(draft.perform(.save) { savedNames.append($0) })
        XCTAssertEqual(savedNames, ["新 Mac"], "无效名称不能进入保存回调")
    }

    func testSaveFailureKeepsDraftAndEditingClearsError() {
        var draft = ConnectionProfileRenameDraft(displayName: "仍需保留")

        XCTAssertFalse(draft.perform(.save) { _ in throw RenameFailure() })
        XCTAssertEqual(draft.displayName, "仍需保留")
        XCTAssertEqual(draft.submitError, "保存失败")

        draft.updateDisplayName("继续编辑")
        XCTAssertNil(draft.submitError)
        XCTAssertEqual(draft.displayName, "继续编辑")
    }

    private func makeProfile(id: String, displayName: String) -> ConnectionProfile {
        ConnectionProfile(
            id: id,
            displayName: displayName,
            endpoint: "http://100.64.0.10:8787",
            lastSuccessfulAt: nil
        )
    }
}

private final class RenameDraftBox {
    var draft: ConnectionProfileRenameDraft

    init(_ draft: ConnectionProfileRenameDraft) {
        self.draft = draft
    }
}

private struct RenameFailure: LocalizedError {
    var errorDescription: String? { "保存失败" }
}

private final class MarkedTextField: UITextField {
    private let simulatedMarkedTextRange = SimulatedTextRange()

    override var markedTextRange: UITextRange? {
        simulatedMarkedTextRange
    }
}

private final class SimulatedTextPosition: UITextPosition {}

private final class SimulatedTextRange: UITextRange {
    private let lowerBound = SimulatedTextPosition()
    private let upperBound = SimulatedTextPosition()

    override var start: UITextPosition { lowerBound }
    override var end: UITextPosition { upperBound }
    override var isEmpty: Bool { false }
}
