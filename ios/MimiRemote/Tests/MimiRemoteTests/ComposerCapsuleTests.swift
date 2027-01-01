import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

@MainActor
final class ComposerCapsuleTests: XCTestCase {
    func testRunningIPadComposerFitsShortModelToVisibleCapsule() async throws {
        let suite = "RunningIPadComposer.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(RunningTurnDelivery.queued.rawValue, forKey: RunningTurnDelivery.defaultStorageKey)
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore()
        )
        let project = AgentProject(id: "project", name: "Test", path: "/test")
        let session = AgentSession(
            id: "running", projectID: project.id, project: project.name, dir: project.path,
            title: "Layout", status: "running", source: "codex", runtimeProvider: "codex",
            resumeID: nil, createdAt: nil, updatedAt: nil, activeTurnID: "active"
        )
        store.webSocketStatus = .connected
        store.projects = [project]
        store.sessions = [session]
        store.selectedProjectID = project.id
        store.selectedSessionID = session.id
        store.sessionControlStateByID[session.id] = .takenOver
        store.appServerModelOptions = [
            CodexAppServerModelOption(
                id: "short", title: "Pi", runtimeProvider: "codex", isDefault: true,
                supportedReasoningEfforts: ["medium"], defaultReasoningEffort: "medium"
            )
        ]
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let theme = ThemeStore(defaults: defaults)
        let capsule = UIHostingController(rootView: ComposerModelCapsule(title: "Pi", effort: "Medium")
            .environmentObject(theme))
        let reference = capsule.sizeThatFits(in: CGSize(width: 320, height: 120))
        for width: CGFloat in [820, 600] {
            let model = ComposerModelEntryTriggerBridge()
            let root = ComposerView(availableWidth: width)
                .environmentObject(store)
                .environmentObject(store.conversationStore)
                .environmentObject(theme)
                .environment(\.horizontalSizeClass, .regular)
                .environment(\.colorScheme, .dark)
                .environment(\.composerModelEntryTriggerBridge, model)
                .defaultAppStorage(defaults)
                .frame(width: width)
                .padding(12)
                .background(Color(white: 0.07))
            let host = UIHostingController(rootView: root)
            host.safeAreaRegions = []
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: width + 24, height: 200)
            window.overrideUserInterfaceStyle = .dark
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            host.view.layoutIfNeeded()
            let deadline = ContinuousClock.now + .seconds(3)
            while model.triggerFrameInGlobal.isEmpty, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            let frame = model.triggerFrameInGlobal
            XCTAssertGreaterThanOrEqual(frame.width, ConversationMetrics.hitTarget)
            XCTAssertEqual(frame.width, reference.width, accuracy: 1, "短模型与推理强度不应占满整个模型名预算")
            XCTAssertGreaterThanOrEqual(frame.height, ConversationMetrics.hitTarget)
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = "composer-\(Int(width))"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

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

    func testGlassHoldDoesNotResetAndReleaseBeforeActionContinuesFromVisibleGap() throws {
        let pulse = PhoneComposerPulse()
        let id = pulse.beginPress(at: 0)
        let hold = try XCTUnwrap(pulse.motion)
        for time in [0.078, 0.079, 0.2, 3.0] {
            XCTAssertEqual(hold.gap(at: time), 1.6, accuracy: 0.001)
        }
        pulse.endPress(id, at: 3)
        let release = try XCTUnwrap(pulse.motion)
        XCTAssertEqual(release.phase, .release)
        XCTAssertEqual(release.gap(at: 3), 1.6, accuracy: 0.001)
        pulse.trigger(.submit, at: 3.008)
        let sent = try XCTUnwrap(pulse.motion)
        XCTAssertEqual(sent.phase, .pulse(.submit))
        XCTAssertEqual(sent.gap(at: 3.008), release.gap(at: 3.008), accuracy: 0.001)
        XCTAssertLessThan(sent.gap(at: 3.008), 2)
        XCTAssertEqual(sent.timeline.duration, 0.460, accuracy: 0.001)
        XCTAssertEqual(sent.gap(at: 4), 10)
    }

    func testPhoneGlassInterruptionsContinueFromPresentationGap() throws {
        let pulse = PhoneComposerPulse()
        pulse.trigger(.entry, at: 0)
        let entry = try XCTUnwrap(pulse.motion)
        let id = pulse.beginPress(at: 0.27)
        let hold = try XCTUnwrap(pulse.motion)
        XCTAssertEqual(hold.gap(at: 0.27), entry.gap(at: 0.27), accuracy: 0.001)
        pulse.trigger(.submit, at: 0.29)
        let sent = try XCTUnwrap(pulse.motion)
        XCTAssertEqual(sent.gap(at: 0.29), hold.gap(at: 0.29), accuracy: 0.001)
        pulse.endPress(id, at: 0.30)
        XCTAssertEqual(pulse.motion?.id, sent.id)
        let next = pulse.beginPress(at: 0.42)
        pulse.endPress(id, at: 0.43)
        XCTAssertEqual(pulse.motion?.id, next)
        pulse.endPress(next, at: 0.47)
        XCTAssertEqual(pulse.motion?.gap(at: 1), 10)
    }

    func testPhoneGlassReboundStaysClearOfFusionDistance() throws {
        let pulse = PhoneComposerPulse()
        for kind in [PhoneComposerPulse.Kind.entry, .submit] {
            pulse.trigger(kind, at: 0)
            let motion = try XCTUnwrap(pulse.motion)
            let peak = kind == .submit ? 0.320 : 0.262
            XCTAssertGreaterThan(motion.gap(at: peak), 13)
            for time in stride(from: peak, through: motion.end, by: 0.001) {
                XCTAssertGreaterThanOrEqual(motion.gap(at: time), PhoneComposerPulse.Motion.fusionDistance + 0.8)
            }
        }
    }

    func testPhoneKeepsTurnFeedbackInPlaceBetweenReceiptAndSubscription() {
        XCTAssertEqual(PhoneTurnPresentation.resolve(status: .disconnected, readiness: .sending), .connecting)
        XCTAssertEqual(PhoneTurnPresentation.resolve(status: .connecting, readiness: nil), .connecting)
        XCTAssertEqual(PhoneTurnPresentation.resolve(status: .connected, readiness: nil), .stop)
    }

    func testPhoneRetainsStatusRowOnDisconnectOrFailure() {
        for readiness in [ConversationReadiness.disconnected, .reconnecting, .failed, .loadingHistory] {
            XCTAssertEqual(PhoneTurnPresentation.resolve(status: .disconnected, readiness: readiness), .statusRow)
        }
        XCTAssertEqual(PhoneTurnPresentation.resolve(status: .disconnected, readiness: nil), .statusRow)
        for status in [WebSocketStatus.failed("Offline"), .agyAdapterFailed("Failed")] {
            XCTAssertEqual(PhoneTurnPresentation.resolve(status: status, readiness: .sending), .statusRow)
        }
    }

    func testPhoneSubmitClearsMultilineTextAndKeepsOnlyExistingGlassFocus() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        let editor = CommandSubmitTextView(frame: CGRect(x: 0, y: 0, width: 250, height: 96))
        host.view.addSubview(editor)
        let bridge = ComposerTextSubmitBridge()
        bridge.attach(editor)
        bridge.resetTextAfterSubmit(to: "", keepingFocus: true)
        XCTAssertFalse(editor.isFirstResponder, "没有焦点时发送不能弹出键盘")

        XCTAssertTrue(editor.becomeFirstResponder())
        editor.insertText("第一行\n第二行🧩")
        bridge.resetTextAfterSubmit(to: "", keepingFocus: true)
        XCTAssertTrue(editor.isFirstResponder)
        XCTAssertEqual(editor.selectedRange, NSRange(location: 0, length: 0))
        editor.insertText("下一条")
        XCTAssertEqual(editor.text, "下一条")
        bridge.resetTextAfterSubmit(to: "", keepingFocus: false)
        XCTAssertFalse(editor.isFirstResponder)
        XCTAssertEqual(editor.text, "")
    }

    func testDesktopRunningSessionKeepsAddButtonStableAndLockedModelAboveEditor() async throws {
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
            source: "agy",
            runtimeProvider: "agy",
            resumeID: "s-agy-desktop",
            createdAt: Date(timeIntervalSince1970: 1_785_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_785_000_000),
            canAcceptDirectInput: false,
            claudeOwner: ClaudeSessionOwner(entrypoint: "desktop", kind: "desktop", status: "busy", pid: 777)
        )
        sessionStore.projects = [project]
        sessionStore.sidebarProjects = [project]
        sessionStore.sessions = [session]
        sessionStore.selectedProjectID = project.id
        sessionStore.selectedSessionID = session.id

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)

        func renderComposer(keyboardVisible: Bool) async throws -> (add: CGRect, model: CGRect, height: CGFloat) {
            let add = ComposerModelEntryTriggerBridge()
            let model = ComposerModelEntryTriggerBridge()
            let root = ComposerView(availableWidth: 374)
                .padding(.horizontal, 8)
                .environmentObject(sessionStore)
                .environmentObject(conversationStore)
                .environmentObject(theme)
                .environment(\.phoneConversationKeyboardVisible, keyboardVisible)
                .environment(\.phoneConversationDetailIsActive, true)
                .environment(\.horizontalSizeClass, .compact)
                .environment(\.colorScheme, .dark)
                .environment(\.composerAddContentEntryTriggerBridge, add)
                .environment(\.composerModelEntryTriggerBridge, model)
                .defaultAppStorage(defaults)
            let host = UIHostingController(rootView: root)
            host.safeAreaRegions = []
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 390, height: 320)
            window.overrideUserInterfaceStyle = .dark
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            host.view.layoutIfNeeded()
            // 无 VoiceOver 的独立测试进程可能没有 SwiftUI 辅助节点，直接读取真实布局坐标。
            let deadline = ContinuousClock.now + .seconds(3)
            while (!add.isRegistered || (keyboardVisible && model.triggerFrameInGlobal.isEmpty)),
                  ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(add.isRegistered)
            XCTAssertFalse(model.isRegistered, "不可编辑模型不应注册打开模型选择器的动作")
            let height = host.sizeThatFits(in: window.bounds.size).height
            return (add.triggerFrameInGlobal, model.triggerFrameInGlobal, height)
        }

        let idle = try await renderComposer(keyboardVisible: false)
        XCTAssertEqual(idle.add.height, ConversationMetrics.collapsedComposerHeight, accuracy: 1)
        XCTAssertEqual(idle.add.width, idle.add.height, accuracy: 1)
        XCTAssertEqual(idle.height, idle.add.height, accuracy: 1, "空草稿不应被状态托盘撑高")
        XCTAssertTrue(idle.model.isEmpty)

        let expanded = try await renderComposer(keyboardVisible: true)
        XCTAssertEqual(expanded.add.size.height, idle.add.height, accuracy: 1)
        XCTAssertGreaterThan(expanded.model.width, 52, "锁定模型控件应完整显示图标与模型标题")
        XCTAssertEqual(expanded.add.minX, idle.add.minX, accuracy: 1)
        XCTAssertLessThanOrEqual(expanded.model.maxY, expanded.add.minY + 1)
        XCTAssertGreaterThanOrEqual(expanded.height, 3 * ConversationMetrics.hitTarget, "展开后应显示电脑状态、锁定模型和输入栏")
    }

    func testCollapsedComposerDiscoversTakeoverAndExpandsWhenComputerBecomesIdle() async throws {
        let project = AgentProject(id: "demo", name: "Demo", path: "/tmp/demo")
        var session = makeSession(id: "held", projectID: project.id, title: "Demo", status: "running", source: "claude")
        session.canAcceptDirectInput = false
        session.claudeOwner = ClaudeSessionOwner(entrypoint: "cli", kind: "interactive", status: "busy", pid: 1)
        let client = MockSessionStoreClient(projects: [project], sessions: [session], messagesResult: [])
        client.sessionSupportsThreadTakeoverResult = true
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }
        )
        store.projects = [project]
        store.sessions = [session]
        store.selectedSessionID = session.id
        XCTAssertNil(store.claudeTakeoverSupport)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let add = ComposerModelEntryTriggerBridge()
        let root = ComposerView(availableWidth: 374)
            .environmentObject(store)
            .environmentObject(store.conversationStore)
            .environmentObject(ThemeStore())
            .environment(\.composerAddContentEntryTriggerBridge, add)
            .environment(\.phoneConversationKeyboardVisible, false)
            .environment(\.phoneConversationDetailIsActive, true)
            .environment(\.horizontalSizeClass, .compact)
        let host = UIHostingController(rootView: root)
        host.safeAreaRegions = []
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 400)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        func assertExpanded(_ expanded: Bool, line: UInt = #line) async throws {
            host.view.layoutIfNeeded()
            // 是否出现状态托盘由整体高度判断。独立加号在所有状态都不应缩小。
            let diameter = ConversationMetrics.collapsedComposerHeight
            func hasTray() -> Bool { host.sizeThatFits(in: window.bounds.size).height > diameter + 1 }
            let deadline = ContinuousClock.now + .seconds(3)
            while (store.claudeTakeoverSupport == nil || !add.isRegistered || hasTray() != expanded),
                  ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(store.claudeTakeoverSupport?.supported, true, line: line)
            XCTAssertEqual(hasTray(), expanded, line: line)
            XCTAssertEqual(add.triggerFrameInGlobal.height, diameter, accuracy: 1, line: line)
        }

        try await assertExpanded(false)
        session.claudeOwner = ClaudeSessionOwner(entrypoint: "cli", kind: "interactive", status: "idle", pid: 1)
        store.sessions = [session]
        try await assertExpanded(true)
        XCTAssertEqual(store.selectedOwnershipNotice?.canTakeOver, true)

        session.claudeOwner = ClaudeSessionOwner(entrypoint: "cli", kind: "interactive", status: "busy", pid: 1)
        store.sessions = [session]
        try await assertExpanded(false)
        session.cwdMissing = true
        store.sessions = [session]
        try await assertExpanded(true)
    }
}
