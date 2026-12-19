import SnapshotTesting
import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

@MainActor
final class DesktopQueueSnapshotTests: SimplifiedChineseSnapshotTestCase {
    func testDesktopSettingsOnLandscapePad() async throws {
        let image = try await render(width: 832, scheme: .dark) {
            DesktopQueueComposer(
                state: DesktopQueueState(
                    available: true,
                    settings: DesktopQueueSettings(model: "gpt-6", access: .fullAccess, reasoningEffort: .medium)
                ),
                modelOptions: [CodexAppServerModelOption(id: "gpt-6", title: "GPT-6", runtimeProvider: "codex")],
                onEdit: { _ in }, onSend: {}, onCheck: {}
            )
            DesktopQueueComposer(
                state: DesktopQueueState(
                    available: true, settings: DesktopQueueSettings(model: "gpt-6.3-astra", access: .workspaceWrite)
                ),
                onEdit: { _ in }, onSend: {}, onCheck: {}
            )
        }
        assertSnapshot(of: image, as: .image(precision: 0.98))
    }

    func testPhoneDesktopModeDark() async throws {
        let settings = DesktopQueueSettings(model: "GPT-6.3-Astra", access: .fullAccess, reasoningEffort: .medium)
        let image = try await render(width: 390, scheme: .dark) {
            DesktopQueueComposer(
                state: DesktopQueueState(available: true, settings: settings),
                onEdit: { _ in }, onSend: {}, onCheck: {}
            )
        }
        assertSnapshot(of: image, as: .image(precision: 0.98))
    }

    func testQueuedMessageOnPhoneDark() async throws {
        let message = ConversationMessage(
            clientMessageID: "queued", role: .user, content: "什么进度",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000), sendStatus: .sent, userDelivery: .desktopQueued
        )
        let queued = DesktopQueueState(
            available: true, pendingText: message.content, pendingID: "queued", delivery: .queued
        )
        let showsStatus = queued.statusBubbleID(in: [message]) == message.id
        let image = try await render(width: 390, scheme: .dark) {
            MessageRow(
                message: message, themeVersion: 0,
                layout: ConversationLayout(containerWidth: 390, horizontalSizeClass: .compact),
                showsActiveDeliveryStatus: showsStatus, showsCrossSessionOrigin: false,
                skills: [], retry: { _ in }, stop: {}, previewFile: { URL(fileURLWithPath: $0) }
            )
            .environment(\.conversationRepeatedTimestamp, true)
            DesktopQueueComposer(
                state: queued, showsStatusInBubble: showsStatus,
                onEdit: { _ in }, onSend: {}, onCheck: {}
            )
        }
        assertSnapshot(of: image, as: .image(precision: 0.98))
    }

    func testLargeTextAndLongDraft() async throws {
        let image = try await render(width: 320, scheme: .dark) {
            DesktopQueueComposer(
                state: DesktopQueueState(
                    available: true, text: "检查提交，整理今天的进展并列出尚未完成的工作。",
                    settings: DesktopQueueSettings(model: "GPT-6.3-Astra", access: .sandboxDisabled, reasoningEffort: .medium)
                ),
                onEdit: { _ in }, onSend: {}, onCheck: {}
            )
            .dynamicTypeSize(.accessibility1)
            .environment(\.phoneConversationKeyboardVisible, true)
        }
        assertSnapshot(of: image, as: .image(precision: 0.98))
    }

    func testInputSendingAndQueuedOnPhone() async throws {
        let text = "帮我检查一下今天的提交"
        let image = try await render(width: 390, scheme: .light) {
            DesktopQueueComposer(
                state: DesktopQueueState(
                    available: true, text: text, settings: DesktopQueueSettings(model: "GPT-6", access: .fullAccess)
                ),
                onEdit: { _ in }, onSend: {}, onCheck: {}
            )
            DesktopQueueComposer(
                state: DesktopQueueState(available: true, pendingText: text, pendingID: "sending"),
                onEdit: { _ in }, onSend: {}, onCheck: {}
            )
            DesktopQueueComposer(
                state: DesktopQueueState(available: true, pendingText: text, pendingID: "queued", delivery: .queued),
                onEdit: { _ in }, onSend: {}, onCheck: {}
            )
        }
        assertSnapshot(of: image, as: .image(precision: 0.98))
    }

    func testRecoveryOnNarrowPhoneDark() async throws {
        let text = "继续上一步"
        let image = try await render(width: 320, scheme: .dark) {
            DesktopQueueComposer(
                state: DesktopQueueState(
                    available: true, text: text, settings: DesktopQueueSettings(model: "gpt-6.3-astra", access: nil)
                ),
                onEdit: { _ in }, onSend: {}, onCheck: {}
            )
            DesktopQueueComposer(
                state: DesktopQueueState(available: true, text: text, delivery: .rejected),
                onEdit: { _ in }, onSend: {}, onCheck: {}
            )
            DesktopQueueComposer(
                state: DesktopQueueState(available: true, pendingText: text, pendingID: "pending", delivery: .unconfirmed),
                onEdit: { _ in }, onSend: {}, onCheck: {},
                recovery: (L10n.text("ui.desktop_queue_dismiss"), {})
            )
        }
        assertSnapshot(of: image, as: .image(precision: 0.98))
    }

    private func render<Content: View>(
        width: CGFloat, scheme: ColorScheme, @ViewBuilder content: () -> Content
    ) async throws -> UIImage {
        let suite = "DesktopQueueSnapshotTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let theme = ThemeStore(defaults: defaults)
        theme.mode = scheme == .light ? .light : .dark
        let view = VStack(spacing: 16, content: content)
            .padding(16)
            .frame(width: width)
            .background(theme.tokens(for: scheme).conversationCanvasBackground)
            .environmentObject(theme)
            .environment(\.colorScheme, scheme)
            .environment(\.phoneConversationKeyboardVisible, width < 600 ? false : nil)
        // 输入框的文字和玻璃材质需要真实窗口才能一起绘制。
        let host = UIHostingController(rootView: view)
        host.safeAreaRegions = []
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = scheme == .light ? .light : .dark
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previous?.makeKey()
        }
        let size = host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
        window.frame = CGRect(origin: .zero, size: size)
        host.view.frame = window.bounds
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(250))
        return UIGraphicsImageRenderer(size: size).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
    }
}
