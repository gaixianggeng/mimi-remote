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

    func testDesktopRunningSessionStaysSingleLineUntilExpandedAndKeepsUniformLockedModelSpacing() async throws {
        let suite = "DesktopRunningComposer.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set("dark", forKey: "appearance.theme.mode")
        let theme = ThemeStore(defaults: defaults)
        let appStore = makeIsolatedAppStore()
        let conversationStore = ConversationStore()
        let sessionStore = SessionStore(
            appStore: appStore,
            conversationStore: conversationStore,
            logStore: LogStore()
        )
        let project = AgentProject(id: "p-agy", name: "mimi-remote", path: "/tmp/mimi")
        let session = AgentSession(
            id: "s-agy-desktop",
            projectID: project.id,
            project: project.name,
            dir: project.path,
            title: "AGY Desktop Running",
            status: "running",
            source: "antigravity",
            runtimeProvider: "antigravity",
            resumeID: "s-agy-desktop",
            createdAt: Date(timeIntervalSince1970: 1_785_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_785_000_000),
            canAcceptDirectInput: false,
            claudeOwner: ClaudeSessionOwner(entrypoint: "antigravity", kind: "desktop", status: "busy", pid: 777)
        )
        sessionStore.projects = [project]
        sessionStore.sidebarProjects = [project]
        sessionStore.sessions = [session]
        sessionStore.selectedProjectID = project.id
        sessionStore.selectedSessionID = session.id

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)

        func renderComposer(keyboardVisible: Bool) async throws -> (window: UIWindow, host: UIViewController) {
            let root = ComposerView(availableWidth: 374)
                .padding(.horizontal, 8)
                .environmentObject(sessionStore)
                .environmentObject(conversationStore)
                .environmentObject(theme)
                .environment(\.phoneConversationKeyboardVisible, keyboardVisible)
                .environment(\.phoneConversationDetailIsActive, true)
                .environment(\.horizontalSizeClass, .compact)
                .environment(\.colorScheme, .dark)
                .defaultAppStorage(defaults)
            let host = UIHostingController(rootView: root)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 390, height: 320)
            window.overrideUserInterfaceStyle = .dark
            window.rootViewController = host
            window.makeKeyAndVisible()
            host.view.frame = window.bounds
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(150))
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            return (window, host)
        }

        func accessibilityIdentifier(of object: NSObject) -> String? {
            if let identifiable = object as? UIAccessibilityIdentification,
               let identifier = identifiable.accessibilityIdentifier,
               !identifier.isEmpty {
                return identifier
            }
            let selector = #selector(getter: UIAccessibilityIdentification.accessibilityIdentifier)
            guard object.responds(to: selector),
                  let rawValue = object.perform(selector)?.takeUnretainedValue() as? String,
                  !rawValue.isEmpty else {
                return nil
            }
            return rawValue
        }

        func findAccessibilityFrame(withIdentifier id: String, in root: UIView) -> CGRect? {
            var visited = Set<ObjectIdentifier>()
            func search(_ object: NSObject) -> CGRect? {
                guard visited.insert(ObjectIdentifier(object)).inserted else { return nil }
                if let view = object as? UIView, view.isHidden || view.alpha <= 0.01 || view.accessibilityElementsHidden {
                    return nil
                }
                if accessibilityIdentifier(of: object) == id {
                    let frame = object.accessibilityFrame
                    if !frame.isEmpty { return frame }
                    if let view = object as? UIView {
                        return view.convert(view.bounds, to: nil)
                    }
                    return frame
                }
                if let elements = object.accessibilityElements {
                    for case let child as NSObject in elements {
                        if let match = search(child) { return match }
                    }
                }
                let count = object.accessibilityElementCount()
                if count != NSNotFound && count > 0 {
                    for index in 0..<count {
                        if let child = object.accessibilityElement(at: index) as? NSObject,
                           let match = search(child) {
                            return match
                        }
                    }
                }
                if let view = object as? UIView {
                    for child in view.subviews {
                        if let match = search(child) { return match }
                    }
                }
                return nil
            }
            return search(root)
        }

        // 未输入（无键盘、空草稿）时保持单行收起，不展示展开后的不可编辑模型按钮或状态托盘。
        let idle = try await renderComposer(keyboardVisible: false)
        defer { idle.window.isHidden = true }
        let idleAddFrame = try XCTUnwrap(findAccessibilityFrame(withIdentifier: "composer.addContent", in: idle.host.view))
        XCTAssertEqual(idleAddFrame.height, ConversationMetrics.collapsedComposerHeight, accuracy: 2.0)
        XCTAssertNil(findAccessibilityFrame(withIdentifier: "composer.model.unavailable", in: idle.host.view))
        XCTAssertNil(findAccessibilityFrame(withIdentifier: "composer.statusSummary", in: idle.host.view))

        // 键盘弹出展开后，「+」和锁定模型胶囊并排且间距均匀（与常规模型胶囊的 4pt 工具栏间距一致）。
        let expanded = try await renderComposer(keyboardVisible: true)
        defer { expanded.window.isHidden = true }
        let addFrame = try XCTUnwrap(findAccessibilityFrame(withIdentifier: "composer.addContent", in: expanded.host.view))
        let modelFrame = try XCTUnwrap(findAccessibilityFrame(withIdentifier: "composer.model.unavailable", in: expanded.host.view))
        XCTAssertGreaterThan(modelFrame.width, 52, "锁定模型控件应完整显示图标与「模型」胶囊，而非退化为居中窄圆")
        XCTAssertEqual(modelFrame.minX - addFrame.maxX, 4, accuracy: 2.5)
    }
}
