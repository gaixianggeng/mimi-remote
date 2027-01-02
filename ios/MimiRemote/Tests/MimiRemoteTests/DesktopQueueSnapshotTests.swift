import SnapshotTesting
import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

@MainActor
final class DesktopQueueSnapshotTests: SimplifiedChineseSnapshotTestCase {
    func testFullAccessPhoneComposerExpandsWithoutLosingThePermissionAction() async throws {
        try await checkFullAccessPhoneComposer(style: .classic)
    }

    func testPhoneGlassKeepsPermissionWarningAndButtonSizeWhenEditing() async throws {
        try await checkFullAccessPhoneComposer(style: .glass)
    }

    private func checkFullAccessPhoneComposer(style: ThemeInterfaceStyle) async throws {
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { throw MockError.unimplemented }, webSocketFactory: { MockWebSocketClient() }
        )
        let session = makeSession(
            id: "composer", projectID: "Mimi Remote", title: "会话布局", status: "history",
            source: "codex", runtimeProvider: "codex"
        )
        store.sessions = [session]
        store.selectedSessionID = session.id
        store.sessionControlStateByID[session.id] = .takenOver
        store.activePermissionProfileBySessionID[session.id] = .init(id: ":danger-full-access")
        store.appServerModelOptions = [
            CodexAppServerModelOption(
                id: "gpt-6.3-astra", title: "GPT-6.3-Astra", isDefault: true,
                supportedReasoningEfforts: ["ultra"], defaultReasoningEffort: "ultra"
            )
        ]
        var heights: [CGFloat] = []
        for editing in [false, true] {
            let image = try await render(width: 402, scheme: .light, padding: 8, style: style, inspect: { window in
                let controls = self.findAccessibilityElements(
                    identifiers: ["composer.addContent", "composer.voice", "composer.permission", "composer.options"],
                    in: window
                )
                let add = try XCTUnwrap(controls["composer.addContent"]).accessibilityFrame
                let voice = try XCTUnwrap(controls["composer.voice"]).accessibilityFrame
                let key = style == .glass ? "composer.options" : "composer.permission"
                let permissionControl = try XCTUnwrap(controls[key])
                let permission = permissionControl.accessibilityFrame
                if style == .glass {
                    let value = try XCTUnwrap(permissionControl.accessibilityValue)
                    XCTAssertTrue(value.contains(ComposerPermissionMode.fullAccess.title))
                    XCTAssertGreaterThanOrEqual(permission.width, 44)
                    XCTAssertGreaterThanOrEqual(permission.minX, add.maxX)
                }
                XCTAssertEqual(add.midY, voice.midY, accuracy: 1)
                XCTAssertEqual(add.width, voice.width, accuracy: 1)
                XCTAssertEqual(voice.height, style == .classic && editing ? 44 : 48, accuracy: 1)
                let bounds = window.convert(window.bounds, to: window.screen.coordinateSpace)
                XCTAssertEqual(add.minX - bounds.minX, bounds.maxX - voice.maxX, accuracy: 1)
                XCTAssertLessThanOrEqual(permission.maxX, voice.minX)
            }) {
                ComposerView(availableWidth: 386)
                    .environment(\.accessibilityEnabled, true)
                    .environmentObject(store)
                    .environmentObject(store.conversationStore)
                    .environment(\.horizontalSizeClass, .compact)
                    .environment(\.phoneConversationKeyboardVisible, editing)
            }
            heights.append(image.size.height)
            let attachment = XCTAttachment(image: image)
            attachment.name = "composer-\(style.rawValue)-\(editing ? "open" : "closed")"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        XCTAssertEqual(store.activePermissionProfileBySessionID[session.id]?.id, ":danger-full-access")
        if style == .glass {
            XCTAssertEqual(heights[1], heights[0], accuracy: 1)
        } else {
            XCTAssertGreaterThan(heights[1], heights[0])
        }
    }

    func testVoiceRecoveryActionMovesBelowTheNoticeWhenSpaceIsLimited() async throws {
        for width: CGFloat in [402, 320] {
            let image = try await render(width: width, scheme: width == 402 ? .light : .dark, padding: 8) {
                ComposerVoiceErrorRow(
                    message: L10n.text("ui.apple_voice_input_stopped_please_try_again"),
                    isTranscribing: false, retry: nil, useCodex: {}, dismiss: {}
                )
                .dynamicTypeSize(width == 402 ? .large : .xxxLarge)
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = "voice-recovery-\(Int(width))"
            attachment.lifetime = .keepAlways
            add(attachment)
            let contentHeight = image.size.height - 16
            if width == 402 {
                XCTAssertEqual(contentHeight, ConversationMetrics.hitTarget, accuracy: 0.5)
            } else {
                XCTAssertGreaterThanOrEqual(contentHeight, ConversationMetrics.hitTarget * 2)
            }
        }
    }

    func testReplyTimeSharesFileRowAtPhoneWidths() async throws {
        let edit = ConversationMessage(
            role: .system, kind: .fileChangeSummary, content: "更新文件",
            activityPayload: ConversationActivityPayload(
                category: .editFile, displayTitle: "更新文件", filePaths: ["Guide.md", "Notes.md"],
                fileChanges: [
                    ConversationFileChangeEntry(path: "Guide.md", kind: .update, addedLines: 50, removedLines: 7, diff: ""),
                    ConversationFileChangeEntry(path: "Notes.md", kind: .update, addedLines: 7, removedLines: 3, diff: "")
                ]
            )
        )
        let summary = TurnFileChangesSummary.build(
            for: .init(messageIDs: [edit.id]), messagesByID: [edit.id: edit]
        )
        for (width, scheme) in [(402.0, ColorScheme.light), (320.0, ColorScheme.dark)] {
            let image = try await render(width: width, scheme: scheme, padding: 20) {
                TurnFilesCapsuleBar(
                    summary: summary, maxWidth: width - 40, previewingPath: nil, previewError: nil,
                    onOpenChangesSheet: {}, onPreviewReference: { _ in }
                )
                .environment(\.conversationTimestampPlacement, .fileCaption(
                    text: "15:14", isFallback: false, details: "完成于 15:14"
                ))
            }
            XCTAssertEqual(image.size.height, 40 + ConversationMetrics.hitTarget, accuracy: 1)
            let attachment = XCTAttachment(image: image)
            attachment.name = "reply-time-\(Int(width))"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    func testInterruptedTurnAboveDesktopQueueAtPhoneWidths() async throws {
        let edit = ConversationMessage(
            turnID: "fixture", role: .system, kind: .fileChangeSummary, content: "修改布局",
            activityPayload: ConversationActivityPayload(
                category: .editFile, displayTitle: "修改布局", filePaths: ["Layout.swift"],
                fileChanges: [
                    ConversationFileChangeEntry(
                        path: "Layout.swift", kind: .update, addedLines: 9, removedLines: 6, diff: ""
                    )
                ]
            )
        )
        let group = ConversationProcessGroup(messages: [edit], lifecycle: .interrupted, isExpanded: false)
        let summary = TurnFileChangesSummary.build(
            for: .init(messageIDs: [edit.id]), messagesByID: [edit.id: edit]
        )
        for (width, scheme) in [(402.0, ColorScheme.light), (320.0, ColorScheme.dark)] {
            let layout = ConversationLayout(containerWidth: width, horizontalSizeClass: .compact)
            let image = try await render(width: width, scheme: scheme, padding: 8) {
                VStack(alignment: .leading, spacing: 12) {
                    TurnFilesCapsuleBar(
                        summary: summary, maxWidth: width - 40, previewingPath: nil, previewError: nil,
                        onOpenChangesSheet: {}, onPreviewReference: { _ in },
                        process: ConversationProcessGroupRow(
                            group: group, layout: layout, showsDetailedTranscript: false, toggle: {}, inline: true
                        )
                    )
                    ConversationImagePlaceholder(
                        font: .footnote, foreground: .secondary, background: .primary.opacity(0.055)
                    )
                    .frame(height: ConversationImagePreview.thumbnailHeight)
                }
                .padding(.horizontal, 12)
                DesktopQueueComposer(
                    state: DesktopQueueState(
                        available: true,
                        settings: DesktopQueueSettings(model: "GPT-6.3-Astra", access: .fullAccess, reasoningEffort: .ultra)
                    ),
                    computerName: "Mac Studio", showsSync: true,
                    onEdit: { _ in }, onSend: {}, onCheck: {}, present: { _ in }
                )
            }
            XCTAssertEqual(image.size.width, width, accuracy: 0.5)
            XCTAssertGreaterThan(image.size.height, ConversationImagePreview.thumbnailHeight + 3 * 44)
            let attachment = XCTAttachment(image: image)
            attachment.name = "interrupted-phone-\(Int(width))"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    func testDesktopSettingsOnLandscapePad() async throws {
        let image = try await render(width: 832, scheme: .dark) {
            DesktopQueueComposer(
                state: DesktopQueueState(
                    available: true,
                    settings: DesktopQueueSettings(model: "gpt-6", access: .fullAccess, reasoningEffort: .medium)
                ),
                computerName: "Mac Studio",
                modelOptions: [CodexAppServerModelOption(id: "gpt-6", title: "GPT-6", runtimeProvider: "codex")],
                onEdit: { _ in }, onSend: {}, onCheck: {},
                present: { _ in }
            )
            DesktopQueueComposer(
                state: DesktopQueueState(
                    available: true, settings: DesktopQueueSettings(model: "gpt-6.3-astra", access: .workspaceWrite)
                ),
                onEdit: { _ in }, onSend: {}, onCheck: {},
                present: { _ in }
            )
        }
        assertSnapshot(of: image, as: .image(precision: 0.98))
    }

    func testPhoneDesktopSettingsAndSendShareOneRow() async throws {
        for width: CGFloat in [402, 390, 320] {
            let layout = ConversationLayout(containerWidth: width, horizontalSizeClass: .compact)
            let image = try await render(
                width: width, scheme: width == 402 ? .light : .dark, padding: layout.composerHorizontalInset,
                inspect: { window in
                    let controls = try await self.phoneControls(in: window, width: width)
                    XCTAssertTrue(controls[3].accessibilityLabel?.contains("GPT-6.3-Astra · Ultra") == true)
                    XCTAssertTrue(controls[4].accessibilityLabel?.contains("完全文件访问") == true)
                    XCTAssertTrue(controls[4].accessibilityLabel?.contains("免审批") == true)
                    XCTAssertEqual(controls[5].accessibilityLabel, "排到下一轮")
                    let frames = controls.map {
                        window.convert($0.accessibilityFrame, from: window.screen.coordinateSpace)
                    }
                    for frame in frames {
                        XCTAssertGreaterThanOrEqual(frame.height, ConversationMetrics.hitTarget)
                        XCTAssertGreaterThanOrEqual(frame.width, ConversationMetrics.hitTarget)
                        XCTAssertGreaterThanOrEqual(frame.minX, layout.composerHorizontalInset)
                        XCTAssertLessThanOrEqual(frame.maxX, width - layout.composerHorizontalInset)
                    }
                    for row in [frames.prefix(3), frames.suffix(3)] {
                        for (left, right) in zip(row, row.dropFirst()) {
                            XCTAssertEqual(left.midY, right.midY, accuracy: 1, "width \(width)")
                            XCTAssertLessThanOrEqual(left.maxX, right.minX + 0.5, "width \(width)")
                        }
                    }
                    XCTAssertLessThan(frames[0].maxY, frames[3].minY)
                }
            ) {
                longModelComposer(running: true)
                    // 全量测试宿主没有外部辅助技术客户端，需让 SwiftUI 主动生成无障碍节点。
                    .environment(\.accessibilityEnabled, true)
            }
            if width == 402 {
                assertSnapshot(of: image, as: .image(precision: 0.98))
            } else {
                let attachment = XCTAttachment(image: image)
                attachment.name = "desktop-settings-\(Int(width))"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
        }
    }

    private func phoneControls(in window: UIWindow, width: CGFloat) async throws -> [NSObject] {
        let identifiers = ["computer", "more", "fork", "model", "access", "send"].map { "desktopQueue.\($0)" }
        let deadline = ContinuousClock.now + .seconds(3)
        while true {
            window.layoutIfNeeded()
            let controls = findAccessibilityElements(identifiers: Set(identifiers), in: window)
            if identifiers.allSatisfy({ controls[$0]?.accessibilityFrame.isEmpty == false }) || ContinuousClock.now >= deadline {
                return try identifiers.map { id in
                    try XCTUnwrap(controls[id], "\(width) pt 未找到 \(id)")
                }
            }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    func testPhoneDesktopEmptyDraftSendsToIdleComputer() async throws {
        let image = try await render(width: 402, scheme: .light, padding: 8) {
            longModelComposer(running: false)
        }
        assertSnapshot(of: image, as: .image(precision: 0.98))
    }

    func testNarrowPhoneShowsFullAccessAtLargestTextSize() async throws {
        let image = try await render(width: 320, scheme: .light, padding: 6) {
            longModelComposer(running: true).dynamicTypeSize(.accessibility5)
        }
        assertSnapshot(of: image, as: .image(precision: 0.98))
    }

    private func longModelComposer(running: Bool) -> some View {
        DesktopQueueComposer(
            state: DesktopQueueState(
                available: true, text: running ? "先跑一下测试" : "",
                settings: DesktopQueueSettings(model: "GPT-6.3-Astra", access: .fullAccess, reasoningEffort: .ultra)
            ),
            computerName: "MacBook", showsSync: running, running: running,
            onEdit: { _ in }, onSend: {}, onCheck: {}, present: { _ in }
        )
    }

    func testPhoneDesktopModeDark() async throws {
        let settings = DesktopQueueSettings(model: "GPT-6.3-Astra", access: .fullAccess, reasoningEffort: .medium)
        let image = try await render(width: 390, scheme: .dark) {
            DesktopQueueComposer(
                state: DesktopQueueState(available: true, settings: settings),
                computerName: "Mac Studio",
                showsSync: true,
                onEdit: { _ in }, onSend: {}, onCheck: {},
                present: { _ in }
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
            .environment(\.conversationTimestampPlacement, .repeated)
            DesktopQueueComposer(
                state: queued,
                onEdit: { _ in }, onSend: {}, onCheck: {},
                present: { _ in }
            )
        }
        assertSnapshot(of: image, as: .image(precision: 0.98))
    }

    private func controlledPhoneStore() -> SessionStore {
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { throw MockError.unimplemented }, webSocketFactory: { MockWebSocketClient() }
        )
        let project = makeProject(id: "workspace")
        store.appStore.token = "fixture"
        let session = makeSession(
            id: "active", projectID: project.id, title: "回复", status: "running", source: "codex",
            resumeID: "thread", activeTurnID: "current"
        )
        store.projects = [project]
        store.sessions = [session]
        store.selectedProjectID = project.id
        store.selectedSessionID = session.id
        store.sessionControlStateByID[session.id] = .takenOver
        store.connectedSessionID = session.id
        store.connectedHostScope = store.appStore.activeHostScope
        store.webSocketStatus = .connected
        XCTAssertTrue(store.canSendInSelectedSession)
        return store
    }

    func testControlledReplyWithDraftOnPhone() async throws {
        let store = controlledPhoneStore()
        store.appendComposerDraftText("也检查一下深色模式", to: .session(try XCTUnwrap(store.selectedSessionID)))
        // 草稿恢复后会出现追加操作栏，按最终高度截图，避免按空编辑器的高度裁切。
        let image = try await render(width: 390, scheme: .light, style: .glass, remeasureAfterLayout: true) {
            ComposerView(availableWidth: 358)
                .environmentObject(store)
                .transaction { $0.disablesAnimations = true }
                .environment(\.phoneConversationKeyboardVisible, true)
                .environment(\.horizontalSizeClass, .compact)
        }
        assertSnapshot(of: image, as: .image(precision: 0.98))
    }

    func testGlassRunningControlsKeepFullTargetsAndWrapAtLargeSizes() async throws {
        let store = controlledPhoneStore()
        store.appendComposerDraftText("继续", to: .session(try XCTUnwrap(store.selectedSessionID)))
        for size in [DynamicTypeSize.large, .accessibility5] {
            let image = try await render(
                width: 320, scheme: .dark, padding: 8, style: .glass, remeasureAfterLayout: true,
                inspect: { window in
                    let controls = self.findAccessibilityElements(
                        identifiers: ["composer.controllable", "composer.deliveryChoice", "composer.stopCurrentReply",
                                      "composer.send"], in: window
                    )
                    func frame(_ id: String) throws -> CGRect {
                        let element = try XCTUnwrap(controls["composer.\(id)"], id)
                        return window.convert(element.accessibilityFrame, from: window.screen.coordinateSpace)
                    }
                    let status = try frame("controllable")
                    let delivery = try frame("deliveryChoice")
                    let stop = try frame("stopCurrentReply")
                    let send = try frame("send")
                    for button in [delivery, stop] {
                        XCTAssertGreaterThanOrEqual(button.height, 44)
                        XCTAssertGreaterThanOrEqual(button.width, 44)
                        XCTAssertGreaterThanOrEqual(button.minX, 8)
                        XCTAssertLessThanOrEqual(button.maxX, 312)
                        XCTAssertLessThanOrEqual(button.maxY, send.minY + 0.5)
                    }
                    XCTAssertFalse(delivery.intersects(stop))
                    if size.isAccessibilitySize {
                        XCTAssertLessThanOrEqual(status.maxY, delivery.minY)
                        XCTAssertLessThanOrEqual(delivery.maxY, stop.minY)
                    } else {
                        XCTAssertEqual(send.minY - 8, 36 + 4, accuracy: 0.5)
                        XCTAssertEqual(status.midY, delivery.midY, accuracy: 0.5)
                        XCTAssertEqual(status.midY, stop.midY, accuracy: 0.5)
                        XCTAssertLessThan(status.maxX, delivery.minX)
                        XCTAssertGreaterThanOrEqual(stop.minX - delivery.maxX, 5)
                    }
                }
            ) {
                ComposerView(availableWidth: 304)
                    .environmentObject(store)
                    .environment(\.accessibilityEnabled, true)
                    .environment(\.phoneConversationKeyboardVisible, true)
                    .environment(\.horizontalSizeClass, .compact)
                    .dynamicTypeSize(size)
                    .transaction { $0.disablesAnimations = true }
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = "running-controls-\(size)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    func testGlassRunningControlsStayCompactAboveMultilineDraft() async throws {
        let store = controlledPhoneStore()
        let draft = "也检查一下深色模式，\n看看键盘展开时，\n最后一行是否清晰。"
        store.appendComposerDraftText(draft, to: .session(try XCTUnwrap(store.selectedSessionID)))
        let image = try await render(
            width: 390, scheme: .light, style: .glass, remeasureAfterLayout: true,
            inspect: { window in
                let editor = try XCTUnwrap(self.findAccessibilityElement(in: window) {
                    $0 is CommandSubmitTextView
                } as? CommandSubmitTextView)
                XCTAssertEqual(editor.text, draft)
                let frame = editor.convert(editor.bounds, to: window)
                XCTAssertEqual(frame.minY - 16 - PhoneComposerPresentation.verticalInset, 36 + 4, accuracy: 0.5)
                let first = editor.caretRect(for: editor.beginningOfDocument)
                let last = editor.caretRect(for: editor.endOfDocument)
                let line = try XCTUnwrap(editor.font).lineHeight
                XCTAssertEqual(last.minY - first.minY, 2 * line, accuracy: 1)
                XCTAssertEqual(first.minY - editor.bounds.minY, editor.bounds.maxY - last.maxY, accuracy: 1)
            }
        ) {
            ComposerView(availableWidth: 358)
                .environmentObject(store)
                .environment(\.phoneConversationKeyboardVisible, true)
                .environment(\.horizontalSizeClass, .compact)
                .transaction { $0.disablesAnimations = true }
        }
        let attachment = XCTAttachment(data: try XCTUnwrap(image.pngData()), uniformTypeIdentifier: "public.png")
        attachment.name = "running-controls-multiline"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testGlassRunningControlsLeaveRoomForGoalAndVoiceReview() async throws {
        let store = controlledPhoneStore()
        let id = try XCTUnwrap(store.selectedSessionID)
        store.saveComposerDraft(
            ComposerDraftSnapshot(text: "核对语音草稿", attachments: [], voiceDraftNeedsReview: true),
            for: .session(id)
        )
        var session = try XCTUnwrap(store.selectedSession)
        session.goal = ThreadGoal(threadID: id, objective: "检查状态", status: .active)
        store.sessions = [session]
        _ = try await render(
            width: 390, scheme: .light, style: .glass, remeasureAfterLayout: true,
            inspect: { window in
                let controls = self.findAccessibilityElements(
                    identifiers: ["composer.stopCurrentReply", "composer.statusSummary", "composer.textInput"], in: window
                )
                let stop = try XCTUnwrap(controls["composer.stopCurrentReply"]).accessibilityFrame
                let goal = try XCTUnwrap(controls["composer.statusSummary"]).accessibilityFrame
                let voice = try XCTUnwrap(self.findAccessibilityElement(in: window) {
                    $0.accessibilityLabel == L10n.text("ui.voice_draft_to_be_confirmed")
                }).accessibilityFrame
                let input = try XCTUnwrap(controls["composer.textInput"]).accessibilityFrame
                XCTAssertLessThanOrEqual(stop.maxY, goal.minY)
                XCTAssertLessThanOrEqual(goal.maxY, voice.minY)
                XCTAssertLessThanOrEqual(voice.maxY, input.minY)
            }
        ) {
            ComposerView(availableWidth: 358)
                .environmentObject(store)
                .environment(\.accessibilityEnabled, true)
                .environment(\.phoneConversationKeyboardVisible, true)
                .environment(\.horizontalSizeClass, .compact)
                .transaction { $0.disablesAnimations = true }
        }
    }

    func testPhoneComposerActionPlacement() async throws {
        try await checkPhoneComposerActions(style: .classic)
    }

    func testGlassPhoneKeepsOfflineFeedbackWithKeyboardDismissed() async throws {
        let store = controlledPhoneStore()
        for status in [WebSocketStatus.disconnected, .failed("Offline")] {
            store.webSocketStatus = status
            _ = try await render(width: 320, scheme: .dark, padding: 8, style: .glass, inspect: { window in
                let controls = self.findAccessibilityElements(
                    identifiers: ["composer.stopCurrentReply", "composer.controllable"], in: window
                )
                let status = try XCTUnwrap(controls["composer.controllable"]).accessibilityFrame
                let stop = try XCTUnwrap(controls["composer.stopCurrentReply"]).accessibilityFrame
                XCTAssertLessThanOrEqual(status.maxY, stop.minY)
            }) {
                ComposerView(availableWidth: 304)
                    .environmentObject(store)
                    .environmentObject(store.conversationStore)
                    .environment(\.horizontalSizeClass, .compact)
                    .environment(\.phoneConversationKeyboardVisible, false)
                    .environment(\.accessibilityEnabled, true)
            }
        }
    }

    func testGlassPhonePreservesModeAlongsideFullAccess() async throws {
        for mode in [ComposerSendMode.plan, .goal] {
            let store = controlledPhoneStore()
            let id = try XCTUnwrap(store.selectedSessionID)
            store.activePermissionProfileBySessionID[id] = .init(id: ":danger-full-access")
            store.saveComposerSendMode(mode, for: .session(id))
            let image = try await render(width: 320, scheme: .dark, padding: 8, style: .glass, inspect: { window in
                let nodes = self.findAccessibilityElements(identifiers: ["composer.options"], in: window)
                let control = try XCTUnwrap(nodes["composer.options"])
                let value = try XCTUnwrap(control.accessibilityValue)
                XCTAssertTrue(value.contains(ComposerPermissionMode.fullAccess.title))
                XCTAssertTrue(value.contains(L10n.text(mode == .plan ? "ui.planning_mode" : "ui.target_task")))
                XCTAssertGreaterThanOrEqual(control.accessibilityFrame.width, 44)
            }) {
                ComposerView(availableWidth: 304)
                    .environmentObject(store)
                    .environmentObject(store.conversationStore)
                    .environment(\.horizontalSizeClass, .compact)
                    .environment(\.phoneConversationKeyboardVisible, true)
                    .environment(\.accessibilityEnabled, true)
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = "full-access-\(mode.rawValue)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    func testGlassPhoneComposerActionPlacement() async throws {
        try await checkPhoneComposerActions(style: .glass)
    }

    private func checkPhoneComposerActions(style: ThemeInterfaceStyle) async throws {
        let suite = "PhoneComposer.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(RunningTurnDelivery.guided.rawValue, forKey: RunningTurnDelivery.defaultStorageKey)
        let store = controlledPhoneStore()
        let id = try XCTUnwrap(store.selectedSessionID)
        store.appServerModelOptions = [
            CodexAppServerModelOption(
                id: "gpt-6.3-astra", title: "GPT-6.3-Astra", isDefault: true,
                supportedReasoningEfforts: ["ultra"], defaultReasoningEffort: "ultra"
            )
        ]
        store.activePermissionProfileBySessionID[id] = .init(id: ":danger-full-access")
        let usage = AppServerTokenUsageSample.Breakdown(inputTokens: 56_000, outputTokens: 0, totalTokens: 56_000)
        store.recordContextWindowUsage(.init(total: usage, last: usage, modelContextWindow: 100_000), sessionID: id)
        for width: CGFloat in [402, 368, 320] {
            let image = try await render(width: width, scheme: .dark, padding: 8, style: style, inspect: { window in
                let keys = [
                    "addContent", "model", "permission", "stopCurrentReply", "options",
                    "contextWindow", "textInput", "controllable"
                ]
                let controls = self.findAccessibilityElements(identifiers: Set(keys.map { "composer.\($0)" }), in: window)
                func frame(_ name: String) throws -> CGRect {
                    let node = try XCTUnwrap(controls["composer.\(name)"], "\(width) pt 缺少 \(name)")
                    return window.convert(node.accessibilityFrame, from: window.screen.coordinateSpace)
                }
                let add = try frame("addContent")
                let stop = try frame("stopCurrentReply")
                XCTAssertEqual(stop.midY, add.midY, accuracy: 1)
                XCTAssertEqual(width - stop.maxX, add.minX, accuracy: 1)
                let editor = try frame("textInput")
                if style == .glass {
                    let options = try frame("options")
                    XCTAssertEqual(add.width, stop.width, accuracy: 1)
                    XCTAssertGreaterThanOrEqual(stop.width, 44)
                    XCTAssertLessThanOrEqual(add.maxX, editor.minX)
                    XCTAssertLessThanOrEqual(editor.maxX, options.minX)
                    XCTAssertLessThanOrEqual(options.maxX, stop.minX)
                    XCTAssertEqual(options.midY, editor.midY, accuracy: 1)
                    XCTAssertNil(controls["composer.controllable"], "停止键可用时不重复插入状态行")
                    return
                }
                let model = try frame("model")
                XCTAssertEqual(model.minX - add.maxX, 4, accuracy: 1)
                XCTAssertEqual(model.midY, add.midY, accuracy: 1)
                let status = try frame("controllable")
                XCTAssertGreaterThanOrEqual(status.minY - 8, 10)
                XCTAssertEqual(status.minX, editor.minX, accuracy: 2)
                XCTAssertEqual(try frame("options").midY, editor.midY, accuracy: 1)
                if width >= 368 {
                    let permission = try frame("permission")
                    XCTAssertEqual(permission.minX - model.maxX, 8, accuracy: 1)
                    XCTAssertEqual(permission.midY, add.midY, accuracy: 1)
                    XCTAssertLessThanOrEqual(permission.maxX, stop.minX)
                    XCTAssertEqual(try frame("contextWindow").midY, editor.midY, accuracy: 1)
                }
            }) {
                ComposerView(availableWidth: width - 16)
                    .environmentObject(store)
                    .environmentObject(store.conversationStore)
                    .environment(\.horizontalSizeClass, .compact)
                    .environment(\.phoneConversationKeyboardVisible, true)
                    .environment(\.accessibilityEnabled, true)
                    .defaultAppStorage(defaults)
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = "running-\(style.rawValue)-\(Int(width))"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    func testPausedAndOfflineDraftsOnPhone() async throws {
        let state = DesktopQueueState(
            available: true, text: "补充一个边界用例", pendingText: "跑一遍测试", pendingID: "latest",
            delivery: .queued, settings: DesktopQueueSettings(model: "GPT-6", access: .workspaceWrite),
            earlierReceipts: [.init(id: "first", text: "检查一下变更")], interruptedTurnID: "last"
        )
        let image = try await render(width: 390, scheme: .light) {
            DesktopQueueComposer(state: state, onEdit: { _ in }, onSend: {}, onCheck: {}, present: { _ in })
            DesktopQueueComposer(state: state, offline: true, onEdit: { _ in }, onSend: {}, onCheck: {}, present: { _ in })
        }
        assertSnapshot(of: image, as: .image(precision: 0.98))
    }

    func testLargeTextAndLongDraft() async throws {
        let image = try await render(width: 320, scheme: .dark, remeasureAfterLayout: true) {
            DesktopQueueComposer(
                state: DesktopQueueState(
                    available: true, text: "检查提交，\n整理今天的进展并列出尚未完成的工作。",
                    settings: DesktopQueueSettings(model: "GPT-6.3-Astra", access: .sandboxDisabled, reasoningEffort: .medium)
                ),
                computerName: "Studio Desktop Computer in Home Office",
                onEdit: { _ in }, onSend: {}, onCheck: {},
                present: { _ in }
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
                    available: true, text: text,
                    settings: DesktopQueueSettings(model: "GPT-6.3-Astra", access: .fullAccess, reasoningEffort: .ultra)
                ),
                computerName: "Mac Studio",
                showsSync: true,
                onEdit: { _ in }, onSend: {}, onCheck: {},
                present: { _ in }
            )
            DesktopQueueComposer(
                state: DesktopQueueState(available: true, pendingText: text, pendingID: "sending"),
                onEdit: { _ in }, onSend: {}, onCheck: {},
                present: { _ in }
            )
            DesktopQueueComposer(
                state: DesktopQueueState(available: true, pendingText: text, pendingID: "queued", delivery: .queued),
                onEdit: { _ in }, onSend: {}, onCheck: {},
                present: { _ in }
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
                onEdit: { _ in }, onSend: {}, onCheck: {},
                present: { _ in }
            )
            DesktopQueueComposer(
                state: DesktopQueueState(available: true, text: text, delivery: .rejected),
                onEdit: { _ in }, onSend: {}, onCheck: {},
                present: { _ in }
            )
            DesktopQueueComposer(
                state: DesktopQueueState(available: true, pendingText: text, pendingID: "pending", delivery: .unconfirmed),
                onEdit: { _ in }, onSend: {}, onCheck: {},
                recovery: (L10n.text("ui.desktop_queue_dismiss"), {}),
                present: { _ in }
            )
        }
        assertSnapshot(of: image, as: .image(precision: 0.98))
    }

    func testForkAndManualSteerOnPhone() async throws {
        let image = try await render(width: 390, scheme: .dark) {
            DesktopForkContent(title: .constant("mimi · 发布前检查"), separateWorktree: .constant(false), hasPending: true)
            HStack {
                Text("什么进度")
                Spacer()
                QueuedTurnSteerButton {}
            }
        }
        assertSnapshot(of: image, as: .image(precision: 0.98))
    }

    private func recoveryBatch(for lease: HostSessionLease, selected: Int) -> DesktopRecoveryBatch {
        let candidates = ["发布前检查", "检查工作区改动", "优化消息展示"].enumerated().map { index, title in
            let id = index == 0 ? "source" : "other-\(index)"
            let session = makeSession(id: id, projectID: "Mobile", title: title, status: "history", source: "codex")
            return DesktopCandidate(session: session, snapshot: DesktopTurnSnapshot(
                sessionID: id, cwd: session.dir, turnID: "turn", interruptedAt: Date(timeIntervalSince1970: 2),
                goal: index == 1 ? .active : nil,
                firstQueued: index == 0 ? .init(id: "queued", clientID: "input", preview: "什么进度") : nil,
                supportsQueueStart: true
            ))
        }
        let rows = candidates.enumerated().map { index, candidate in
            DesktopRecoveryBatch.Row(candidate: candidate, newlyInterrupted: true, selected: index < selected)
        }
        return DesktopRecoveryBatch(source: lease, rows: rows, partial: false)
    }

    func testExitPreviewAndRecoveryOnPhone() async throws {
        let lease = HostSessionLease(
            hostScope: HostScope(profileID: "test", installationID: "test", generation: 1), sessionID: "source"
        )
        let batch = recoveryBatch(for: lease, selected: 2)
        let image = try await render(width: 390, scheme: .light) {
            DesktopHandoffSteps(current: .computer, tokens: ThemeStore.tokens(colorScheme: .light))
            DesktopQuitContent(plan: DesktopHandoffPlan(
                lease: lease, candidates: [], partial: false,
                response: DesktopHandoffResponse(state: "ready", confirmationID: "preview")
            ))
            Divider()
            DesktopHandoffSteps(current: .selection, tokens: ThemeStore.tokens(colorScheme: .light))
            DesktopRecoveryContent(batch: batch, onToggle: { _ in }, onSelectAll: { _ in }, onChangeAction: { _, _ in })
        }
        assertSnapshot(of: image, as: .image(precision: 0.98))
    }

    func testForkSheetOnPhoneDark() async throws {
        let image = try await renderSheet(.fork, width: 390, height: 510)
        assertSnapshot(of: image, as: .image(precision: 0.98))
    }

    func testRecoverySheetOnPhoneDark() async throws {
        let image = try await renderSheet(.recovery, width: 390, height: 660)
        assertSnapshot(of: image, as: .image(precision: 0.98))
    }

    func testRecoveryDoneOnPhoneLight() async throws {
        let image = try await renderSheet(
            .recovery, width: 390, height: 458, scheme: .light, states: [.started, .started, .started]
        )
        assertSnapshot(of: image, as: .image(precision: 0.98))
    }

    func testRecoveryResultsWithRetryOnPad() async throws {
        let image = try await renderSheet(
            .recovery, width: 540, height: 704, preset: .meadow, states: [.started, .unknown, .failed]
        )
        assertSnapshot(of: image, as: .image(precision: 0.98))
    }

    func testRecoveryResultDistinguishesUnconfirmedAndSkippedSessions() {
        let lease = HostSessionLease(
            hostScope: HostScope(profileID: "test", installationID: "test", generation: 1), sessionID: "source"
        )
        var batch = recoveryBatch(for: lease, selected: 2)
        XCTAssertEqual(DesktopRecoveryPhase(batch), .choosing)
        batch.rows[0].state = .starting
        XCTAssertEqual(DesktopRecoveryPhase(batch), .resuming)
        batch.rows[0].state = .started
        batch.progress = .init(current: 2, total: 2)
        XCTAssertEqual(DesktopRecoveryPhase(batch), .resuming)
        batch.progress = nil
        batch.rows[1].state = .finished
        XCTAssertEqual(DesktopRecoveryPhase(batch), .resumed(1))
        for state in [DesktopRecoveryBatch.Row.State.changed, .unknown, .busy, .failed] {
            batch.rows[1].state = state
            XCTAssertEqual(DesktopRecoveryPhase(batch), .attention(resumed: 1, review: 1))
        }
        batch.rows[0].state = .finished
        batch.rows[1].state = .finished
        XCTAssertEqual(DesktopRecoveryPhase(batch), .finished)
        batch.rows = []
        XCTAssertEqual(DesktopRecoveryPhase(batch), .empty)
    }

    func testRecoveryAtAccessibilitySizeOnSmallPhone() async throws {
        let image = try await render(width: 320, scheme: .light) {
            let lease = HostSessionLease(
                hostScope: HostScope(profileID: "test", installationID: "test", generation: 1), sessionID: "source"
            )
            VStack(alignment: .leading, spacing: 18) {
                DesktopHandoffSteps(current: .selection, tokens: ThemeStore.tokens(colorScheme: .light))
                DesktopRecoveryContent(
                    batch: recoveryBatch(for: lease, selected: 3),
                    onToggle: { _ in }, onSelectAll: { _ in }, onChangeAction: { _, _ in }
                )
            }
            .dynamicTypeSize(.accessibility1)
        }
        assertSnapshot(of: image, as: .image(precision: 0.98))
    }

    private func renderSheet(
        _ action: DesktopConversationSheet.Action, width: CGFloat, height: CGFloat,
        scheme: ColorScheme = .dark, preset: ThemePreset = .codex, states: [DesktopRecoveryBatch.Row.State] = []
    ) async throws -> UIImage {
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { throw MockError.unimplemented }, webSocketFactory: { MockWebSocketClient() }
        )
        let lease = HostSessionLease(hostScope: store.appStore.activeHostScope, sessionID: "source")
        var batch = recoveryBatch(for: lease, selected: 3)
        for (index, state) in states.enumerated() { batch.rows[index].state = state }
        store.sessions = batch.rows.map(\.candidate.session)
        store.selectedSessionID = lease.sessionID
        store.desktopQueues[lease] = DesktopQueueState(
            available: true, pendingText: "什么进度", pendingID: "queued", delivery: .queued
        )
        if action == .recovery { store.desktopRecovery = batch }
        return try await render(width: width, scheme: scheme, padding: 0, preset: preset) {
            DesktopContinuationSheet(presentation: .init(action: action, lease: lease))
                .environmentObject(store)
                .environment(\.horizontalSizeClass, width > 500 ? .regular : .compact)
                .frame(width: width, height: height)
        }
    }

    private func render<Content: View>(
        width: CGFloat, scheme: ColorScheme, padding: CGFloat = 16, preset: ThemePreset = .codex,
        style: ThemeInterfaceStyle? = nil,
        remeasureAfterLayout: Bool = false, inspect: ((UIWindow) async throws -> Void)? = nil,
        @ViewBuilder content: () -> Content
    ) async throws -> UIImage {
        let suite = "DesktopQueueSnapshotTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let theme = ThemeStore(defaults: defaults)
        theme.preset = preset
        if let style { theme.interfaceStyle = style }
        theme.mode = scheme == .light ? .light : .dark
        let view = VStack(spacing: 16, content: content)
            .padding(padding)
            .frame(width: width)
            .background(theme.tokens(for: scheme).conversationCanvasBackground)
            .environmentObject(theme)
            .environment(\.colorScheme, scheme)
            .environment(\.phoneConversationKeyboardVisible, width < 600 ? false : nil)
        // 输入框的文字和玻璃材质需要真实窗口才能一起绘制。
        let host = UIHostingController(rootView: view)
        host.safeAreaRegions = []
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = try XCTUnwrap(scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = scheme == .light ? .light : .dark
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previous?.makeKey()
        }
        let proposal = CGSize(width: width, height: .greatestFiniteMagnitude)
        var size = host.sizeThatFits(in: proposal)
        window.frame = CGRect(origin: .zero, size: size)
        host.view.frame = window.bounds
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(250))
        if remeasureAfterLayout {
            // 等待真实窗口中的多行文本和已恢复草稿的操作栏确定高度。
            size = host.sizeThatFits(in: proposal)
            window.frame = CGRect(origin: .zero, size: size)
            host.view.frame = window.bounds
            window.layoutIfNeeded()
        }
        try await inspect?(window)
        return UIGraphicsImageRenderer(size: size).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
    }
}
