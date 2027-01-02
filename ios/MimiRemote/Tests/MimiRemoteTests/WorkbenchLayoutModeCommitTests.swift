import Observation
import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

/// #755：跨 860pt 换树不能落在系统尺寸过渡里，换树前要交接输入框的焦点与面板。
@MainActor
final class WorkbenchLayoutModeCommitTests: XCTestCase {
    private var scheduled: [@MainActor () -> Void] = []

    func testInspectorWidthChangeKeepsFocusedEditorAndMarkedText() throws {
        let suite = "ComposerInspector.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = makeShortcutStore()
        let session = makeSampleSession(id: "inspector", title: "Inspector")
        store.sessionsByID[session.id] = session
        store.selectedSessionID = session.id
        store.sessionControlStateByID[session.id] = .takenOver
        let theme = ThemeStore(defaults: defaults)
        func root(_ width: CGFloat) -> some View {
            ComposerView(availableWidth: 680, initialComposerCollapsed: false)
                .modifier(InspectorWidthHarness(width: width))
                .environmentObject(store)
                .environmentObject(store.contextStore)
                .environmentObject(theme)
                .defaultAppStorage(defaults)
                .transaction { $0.disablesAnimations = true }
        }
        let hosted = makeHostedView(root(1032))
        defer { hosted.teardown() }
        let input = try XCTUnwrap(editor(in: hosted.host.view))
        XCTAssertTrue(input.becomeFirstResponder())
        input.setMarkedText("duqu", selectedRange: NSRange(location: 4, length: 0))
        input.delegate?.textViewDidChange?(input)
        hosted.pump()
        XCTAssertNotNil(input.markedTextRange)
        // 两端均为双栏导航，仅右侧详情检视器的呈现方式变化。
        for width: CGFloat in [1376, 1032, 1180, 1179] {
            hosted.host.rootView = root(width)
            hosted.pump()
            let next = try XCTUnwrap(editor(in: hosted.host.view))
            XCTAssertTrue(next === input, "不应因未打开的检视器替换编辑器")
            XCTAssertTrue(next.isFirstResponder)
            let marked = try XCTUnwrap(next.markedTextRange)
            XCTAssertEqual(next.text(in: marked), "duqu")
        }
        input.insertText("读取")
        hosted.pump()
        XCTAssertEqual(input.text, "读取")
    }

    func testPhoneEditorBalancesInsetsFromFirstLineThroughScrolling() throws {
        let suite = "PhoneEditor.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = ThemeStore(defaults: defaults)
        theme.interfaceStyle = .glass
        let store = makeShortcutStore()
        let hosted = makeHostedView(
            ComposerView(availableWidth: 374)
                .environmentObject(store)
                .environmentObject(theme)
                .environment(\.phoneConversationKeyboardVisible, true)
                .environment(\.horizontalSizeClass, .compact)
                .defaultAppStorage(defaults)
                .frame(width: 374)
                .transaction { $0.disablesAnimations = true }
        )
        defer { hosted.teardown() }
        let input = try XCTUnwrap(editor(in: hosted.host.view))
        XCTAssertTrue(input.becomeFirstResponder())
        let line = try XCTUnwrap(input.font).lineHeight
        let inset = input.textContainerInset
        XCTAssertEqual(inset.top, inset.bottom, accuracy: 0.01)
        XCTAssertEqual(inset.top + line + inset.bottom, 44, accuracy: 0.01)
        XCTAssertEqual(input.bounds.height, 44, accuracy: 0.5)
        for text in ["One", "\nTwo", "\nThree"] {
            input.insertText(text)
            hosted.pump()
            hosted.pump()
            let first = input.caretRect(for: input.beginningOfDocument)
            let last = input.caretRect(for: input.endOfDocument)
            XCTAssertEqual(first.minY - input.bounds.minY, input.bounds.maxY - last.maxY, accuracy: 1)
            XCTAssertEqual(input.textContainerInset, inset)
            XCTAssertEqual(input.bounds.height, 44 + last.minY - first.minY, accuracy: 1)
        }
        input.insertText(String(repeating: " long wrapped draft", count: 30))
        hosted.pump()
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        repeat { hosted.pump() } while input.isScrollAnimating && ProcessInfo.processInfo.systemUptime < deadline
        let limit = ComposerTextLayoutPolicy.maximumHeight(isPhone: true, usesCompactMetrics: true, fontLineHeight: line)
        XCTAssertEqual(input.bounds.height, limit, accuracy: 0.5)
        XCTAssertGreaterThan(input.contentOffset.y, 0)
        XCTAssertGreaterThanOrEqual(input.bounds.maxY - input.caretRect(for: input.endOfDocument).maxY, inset.bottom - 1)
    }

    func testComposerRecomputesHeightAtNewWidthWithoutTyping() throws {
        let draft = String(repeating: "0123456789", count: 62)
        let bridge = ComposerTextSubmitBridge()
        var heights: [CGFloat] = []
        func root(_ width: CGFloat) -> some View {
            ComposerTextView(
                text: .constant(draft),
                submitBridge: bridge,
                font: .monospacedDigitSystemFont(ofSize: 17, weight: .regular),
                textColor: .label,
                tintColor: .systemBlue,
                externalTextRevision: 0,
                focusRequestID: .constant(nil),
                minHeight: 44,
                maxHeight: 248,
                onSubmit: { false },
                onContentHeightChange: { heights.append($0) },
                onCompositionStateChange: { _ in },
                onVoiceShortcutPressChanged: { _ in },
                skillAutocompleteActive: false,
                onSkillQueryChange: { _ in },
                onSkillAutocompleteMove: { _ in },
                onSkillAutocompleteCommit: {},
                onSkillAutocompleteDismiss: {}
            )
            .frame(width: width, height: 128)
        }
        let hosted = makeHostedView(root(604))
        defer { hosted.teardown() }
        let input = try XCTUnwrap(editor(in: hosted.host.view))
        XCTAssertTrue(input.becomeFirstResponder())
        let selection = NSRange(location: 530, length: 3)
        input.selectedRange = selection
        for width: CGFloat in [604, 844, 604, 844] {
            let prior = input.contentSize
            hosted.host.rootView = root(width)
            hosted.pump()
            // 真正的旋转动画中 TextKit 可能先更新 bounds，contentSize 仍保留上一方向的高度。
            // 有时宽度已同步，有时整个 contentSize 都滞后一轮。
            input.contentSize = CGSize(width: width == 844 ? width : prior.width, height: prior.height)
            input.onContentLayoutChanged?(input)
            hosted.pump()
            XCTAssertTrue(editor(in: hosted.host.view) === input)
            XCTAssertEqual(input.bounds.width, width, accuracy: 0.5)
            let fitting = input.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
            let expected = min(248, ceil(fitting.height))
            XCTAssertEqual(try XCTUnwrap(heights.last), expected, accuracy: 0.5, "未输入新字符时就应使用当前宽度")
            XCTAssertEqual(input.selectedRange, selection)
        }
        XCTAssertGreaterThan(try XCTUnwrap(heights.first), try XCTUnwrap(heights.last))
    }

    func testRetiringComposerCannotReleaseReplacementKeyboard() {
        let keyboard = PadComposerKeyboard()
        let old = UUID()
        let next = UUID()
        keyboard.setEditing(true, for: old)
        keyboard.updateDockedTop(386)
        keyboard.setEditing(true, for: next)
        keyboard.setEditing(false, for: old)
        XCTAssertEqual(keyboard.owner, next)
        XCTAssertEqual(keyboard.dockedTop, 386)
        keyboard.setEditing(false, for: next)
        XCTAssertNil(keyboard.owner)
    }

    func testFloatingLayoutUsesVisibleHeightOnlyForDockedComposerKeyboard() {
        let keyboard = PadComposerKeyboard()
        let id = UUID()
        keyboard.updateDockedTop(386)
        XCTAssertNil(keyboard.visibleHeight(from: 32), "搜索框等其他焦点继续由系统避让")
        keyboard.setEditing(true, for: id)
        XCTAssertEqual(keyboard.visibleHeight(from: 32), 354)
        XCTAssertEqual(keyboard.visibleHeight(from: 80), 306, "窗口顶部有提示条")
        keyboard.updateDockedTop(nil)
        XCTAssertNil(keyboard.visibleHeight(from: 32))
        keyboard.updateDockedTop(386)
        keyboard.setEditing(false, for: id)
        XCTAssertNil(keyboard.visibleHeight(from: 32))
    }

    func testDockedKeyboardSizesFloatingSidebarWithoutShorteningDetail() {
        let keyboard = PadComposerKeyboard()
        let id = UUID()
        var sidebar = CGRect.zero
        var detail = CGRect.zero
        func root(_ height: CGFloat) -> some View {
            Color.clear.overlay(alignment: .top) {
                FloatingSidebarAnimatedScene(sidebarWidth: 120) {
                    Color.clear.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { detail = $0 }
                } sidebar: {
                    Color.clear
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { sidebar = $0 }
                        .modifier(FloatingSidebarKeyboardHeight(top: 32))
                }
                .environment(\.padComposerKeyboard, keyboard)
                .frame(height: height)
                .padding(.top, 32)
            }
        }
        let hosted = makeHostedView(root(704))
        defer { hosted.teardown() }
        hosted.host.safeAreaRegions = []
        hosted.pump()
        XCTAssertEqual(sidebar.maxY, 736, accuracy: 1)
        keyboard.setEditing(true, for: id)
        keyboard.updateDockedTop(386)
        // 首次聚焦只缩短了快捷栏、正常避让和转屏后导航栈溢出三种提案都不能同时裁小详情。
        for height: CGFloat in [649, 354, 864, 704] {
            hosted.host.rootView = root(height)
            hosted.pump()
            XCTAssertEqual(sidebar.minY, 32, accuracy: 1)
            XCTAssertEqual(sidebar.maxY, 386, accuracy: 1)
            XCTAssertEqual(detail.height, height, accuracy: 1)
        }
        keyboard.setEditing(false, for: id)
        hosted.pump()
        XCTAssertEqual(sidebar.maxY, 736, accuracy: 1)
    }

    func testDuplicateKeyboardFrameAndFocusDoNotInvalidateLayout() {
        let keyboard = PadComposerKeyboard()
        let id = UUID()
        keyboard.setEditing(true, for: id)
        keyboard.updateDockedTop(386)
        withObservationTracking {
            _ = keyboard.visibleHeight(from: 32)
            _ = keyboard.padding(detailBottom: 896)
        } onChange: {
            XCTFail("同一帧的 will/did 两次通知不应反复刷新布局")
        }
        keyboard.setEditing(true, for: id)
        keyboard.setEditing(false, for: UUID())
        keyboard.updateDockedTop(386)
    }

    func testPadComposerUsesDetailBottomEvenWhenNavigationExtendsPastTheWindow() {
        let keyboard = PadComposerKeyboard()
        keyboard.updateDockedTop(386)
        XCTAssertEqual(keyboard.padding(detailBottom: 736), 350)
        keyboard.updateDockedTop(803)
        XCTAssertEqual(keyboard.padding(detailBottom: 1138), 335)
        keyboard.updateDockedTop(386)
        XCTAssertEqual(keyboard.padding(detailBottom: 896), 510, "转回横屏时导航栈比窗口有效底边低 160pt")
        XCTAssertEqual(keyboard.padding(detailBottom: 386), 0, "系统已避开键盘")
        XCTAssertEqual(keyboard.padding(detailBottom: 370), 0)
        keyboard.updateDockedTop(nil)
        XCTAssertEqual(keyboard.padding(detailBottom: 736), 0)
    }

    private struct MiniComposer {
        let input: CommandSubmitTextView
        let list: UICollectionView
        let keyboard: PadComposerKeyboard
        let pump: () -> Void
        let gap: (CGFloat) -> CGFloat
        let toolbar: CGFloat
        let teardown: () -> Void
    }

    private func makeMiniComposer(
        store: SessionStore,
        theme: ThemeStore,
        defaults: UserDefaults,
        width: CGFloat = 858
    ) throws -> MiniComposer {
        let keyboard = PadComposerKeyboard()
        let hosted = makeHostedView(
            Color.clear.overlay(alignment: .top) {
                ConversationView()
                    .environmentObject(store)
                    .environmentObject(store.conversationStore)
                    .environmentObject(theme)
                    .environment(\.padComposerKeyboard, keyboard)
                    .defaultAppStorage(defaults)
                    .environment(\.horizontalSizeClass, .regular)
                    .dynamicTypeSize(.large)
                    .frame(width: width, height: 650)
                    .padding(.top, 86)
                    .transaction { $0.disablesAnimations = true }
            }
        )
        var ready = false
        defer {
            if !ready { hosted.teardown() }
        }
        hosted.host.safeAreaRegions = []
        hosted.pump()
        let input = try XCTUnwrap(editor(in: hosted.host.view))
        let list = try XCTUnwrap(timeline(in: hosted.host.view))
        XCTAssertTrue(input.becomeFirstResponder())
        keyboard.updateDockedTop(386)
        hosted.pump()
        func gap(_ top: CGFloat) -> CGFloat {
            top - input.convert(input.bounds, to: hosted.window).maxY
        }
        let toolbar = gap(386)
        XCTAssertGreaterThanOrEqual(toolbar, ConversationMetrics.hitTarget)
        ready = true
        return MiniComposer(
            input: input, list: list, keyboard: keyboard, pump: hosted.pump,
            gap: gap, toolbar: toolbar, teardown: hosted.teardown
        )
    }

    private func withRunningMiniComposer(width: CGFloat, check: (MiniComposer) throws -> Void) throws {
        let suite = "ConversationKeyboard.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = ThemeStore(defaults: defaults)
        let store = makeShortcutStore()
        theme.applyDeviceDefaultFontScale(isPad: true, screenSize: CGSize(width: 744, height: 1133))
        let session = AgentSession(
            id: "pad-running", projectID: "project-a", project: "Demo", dir: "/demo",
            title: "Running", status: "running", source: "claude", runtimeProvider: "claude",
            resumeID: nil, createdAt: nil, updatedAt: nil, activeTurnID: "current",
            rateLimit: RateLimitSummary(limitName: "Codex", primaryUsedPercent: 85, primaryResetsAt: 1_799_999_999)
        )
        store.sessions = [session]
        store.selectedSessionID = session.id
        store.sessionControlStateByID[session.id] = .takenOver
        let mini = try makeMiniComposer(store: store, theme: theme, defaults: defaults, width: width)
        defer { mini.teardown() }
        try check(mini)
    }

    func testMiniRunningComposerShowsThirdLineWithoutCoveringHistory() throws {
        try withRunningMiniComposer(width: 858) { mini in
            let input = mini.input
            let list = mini.list
            input.insertText("Olive garden\nRiver bank")
            mini.pump()
            mini.pump()
            let twoLines = input.bounds.height
            input.insertText("\n")
            mini.pump()
            mini.pump()
            let line = try XCTUnwrap(input.font).lineHeight
            XCTAssertGreaterThanOrEqual(input.bounds.height - twoLines, line * 0.5)
            XCTAssertGreaterThanOrEqual(input.bounds.height + 1, input.contentSize.height, "三行草稿还有空间时不裁首行")
            input.insertText(String(repeating: "olive river garden ", count: 60))
            mini.pump()
            mini.pump()
            let available = list.bounds.height - list.adjustedContentInset.top - list.adjustedContentInset.bottom
            XCTAssertGreaterThanOrEqual(available, 80)
            XCTAssertEqual(mini.gap(386), mini.toolbar, accuracy: 1)
        }
    }

    func testMiniTallKeyboardShowsTwoLinesWhileKeepingHistoryAndCaretVisible() throws {
        try withRunningMiniComposer(width: 833) { mini in
            let input = mini.input
            mini.keyboard.updateDockedTop(316)
            mini.pump()
            let line = ceil(try XCTUnwrap(input.font).lineHeight)
            let parts = ["Olive garden\nRiver bank", "\nSilver lake", String(repeating: " garden lake", count: 60)]
            for (index, text) in parts.enumerated() {
                input.insertText(text)
                mini.pump()
                let deadline = ProcessInfo.processInfo.systemUptime + 1
                repeat {
                    mini.pump()
                } while input.isScrollAnimating && ProcessInfo.processInfo.systemUptime < deadline
                XCTAssertFalse(input.isScrollAnimating)
                XCTAssertGreaterThanOrEqual(input.bounds.height + 1, 2 * line)
                XCTAssertEqual(input.text, parts.prefix(index + 1).joined())
                if index == 0 {
                    // 顶部留白可以滚走，首行正文必须仍在视口内。
                    XCTAssertLessThanOrEqual(input.contentOffset.y, input.textContainerInset.top + 1)
                    let start = input.caretRect(for: input.beginningOfDocument)
                    XCTAssertGreaterThanOrEqual(start.minY, input.bounds.minY - 1)
                }
                let end = input.caretRect(for: input.endOfDocument)
                XCTAssertLessThanOrEqual(end.maxY, input.bounds.maxY + 1)
                XCTAssertEqual(mini.gap(316), mini.toolbar, accuracy: 1)
                let history = mini.list.bounds.inset(by: mini.list.adjustedContentInset)
                XCTAssertGreaterThanOrEqual(history.height, 48)
            }
        }
    }

    func testLongDraftKeepsTimelineAndCaretAboveDockedKeyboard() throws {
        let suite = "ConversationKeyboard.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = ThemeStore(defaults: defaults)
        let store = makeShortcutStore()
        let session = makeSampleSession(id: "pad-long-draft", title: "Rotation")
        store.sessionsByID[session.id] = session
        store.selectedSessionID = session.id
        store.sessionControlStateByID[session.id] = .takenOver
        let mini = try makeMiniComposer(store: store, theme: theme, defaults: defaults)
        defer { mini.teardown() }
        let input = mini.input
        let list = mini.list
        let draft = String(repeating: "olive river garden ", count: 96)
        input.insertText(draft)
        // mini 横屏仅余 300pt。收起、恢复及改变键盘高度时，编辑框本身的宽度不变。
        for top: CGFloat? in [386, nil, 534, 386] {
            mini.keyboard.updateDockedTop(top)
            mini.pump()
            let deadline = ProcessInfo.processInfo.systemUptime + 1
            repeat {
                mini.pump()
            } while input.isScrollAnimating && ProcessInfo.processInfo.systemUptime < deadline
            XCTAssertTrue(input.isFirstResponder)
            XCTAssertEqual(input.text, draft)
            guard let top else {
                XCTAssertEqual(input.bounds.height, 300, accuracy: 1, "浮动或收起键盘时释放编辑区限高")
                continue
            }
            let available = list.bounds.height - list.adjustedContentInset.top - list.adjustedContentInset.bottom
            XCTAssertGreaterThanOrEqual(available, 87, "键盘上方必须还看得见两行消息及时间")
            XCTAssertEqual(mini.gap(top), mini.toolbar, accuracy: 1)
            let end = try XCTUnwrap(input.selectedTextRange?.end)
            let caret = input.caretRect(for: end)
            XCTAssertGreaterThanOrEqual(caret.minY, input.bounds.minY - 1)
            XCTAssertLessThanOrEqual(caret.maxY, input.bounds.maxY + 1)
        }

        func settleScroll() {
            let deadline = ProcessInfo.processInfo.systemUptime + 1
            // 键盘过渡期间 UIKit 可能在下一轮布局才滚动到光标。
            // 连续三次布局的视口都不动后，再设置或断言阅读位置。
            var stablePasses = 0
            while stablePasses < 3 && ProcessInfo.processInfo.systemUptime < deadline {
                let previousBounds = input.bounds
                mini.pump()
                let settled = !input.isScrollAnimating && input.bounds == previousBounds
                stablePasses = settled ? stablePasses + 1 : 0
            }
            XCTAssertEqual(stablePasses, 3, "键盘过渡后编辑区的尺寸和滚动位置应当稳定")
            XCTAssertFalse(input.isScrollAnimating)
        }

        mini.keyboard.updateDockedTop(534)
        mini.pump()
        settleScroll()
        // 像用户开始拖动一样，先结束前一次键盘过渡的滚动，再建立可核对的阅读位置。
        input.stopScrollingAndZooming()
        input.setContentOffset(CGPoint(x: 0, y: 42), animated: false)
        mini.pump()
        XCTAssertEqual(input.contentOffset.y, 42, accuracy: 1)
        mini.keyboard.updateDockedTop(386)
        mini.pump()
        mini.pump()
        XCTAssertEqual(input.contentOffset.y, 42, accuracy: 1, "正在回看草稿时不能强行拉到文末光标")
        // 键盘完成过渡后才来的一次自动滚动不应破坏阅读。用户另移选区仍能正常滚动。
        let bottom = CGPoint(x: 0, y: input.contentSize.height - input.bounds.height)
        input.setContentOffset(bottom, animated: true)
        settleScroll()
        XCTAssertEqual(input.contentOffset.y, 42, accuracy: 1)
        input.selectedRange = NSRange(location: 0, length: 0)
        input.setContentOffset(.zero, animated: true)
        settleScroll()
        XCTAssertEqual(input.contentOffset.y, 0, accuracy: 1)
    }

    func testPadConversationKeepsEditorAtKeyboardWhenNavigationBottomMoves() throws {
        let suite = "ConversationKeyboard.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = ThemeStore(defaults: defaults)
        let store = makeShortcutStore()
        let session = makeSampleSession(id: "pad-keyboard", title: "Rotation")
        store.sessionsByID[session.id] = session
        store.selectedSessionID = session.id
        store.sessionControlStateByID[session.id] = .takenOver
        let keyboard = PadComposerKeyboard()
        func root(_ height: CGFloat) -> some View {
            Color.clear.overlay(alignment: .top) {
                ConversationView()
                    .environmentObject(store)
                    .environmentObject(store.conversationStore)
                    .environmentObject(theme)
                    .environment(\.padComposerKeyboard, keyboard)
                    .defaultAppStorage(defaults)
                    .frame(height: height)
            }
        }

        let hosted = makeHostedView(root(736))
        defer { hosted.teardown() }
        // 固定输入给详情的可用高度，独立模拟旋转造成的导航栈越界，避免依赖模拟器是否连接硬件键盘。
        hosted.host.safeAreaRegions = []
        hosted.pump()
        let input = try XCTUnwrap(editor(in: hosted.host.view))
        let list = try XCTUnwrap(timeline(in: hosted.host.view))
        func editorY() -> CGFloat { input.convert(input.bounds, to: hosted.window).minY }
        func visibleBottom() -> CGFloat {
            list.convert(list.bounds, to: hosted.window).maxY - list.adjustedContentInset.bottom
        }
        let restingY = editorY()
        XCTAssertTrue(input.becomeFirstResponder())
        keyboard.updateDockedTop(386)
        hosted.pump()
        let editingY = editorY()
        let readingBottom = visibleBottom()
        XCTAssertEqual(restingY - editingY, 350, accuracy: 1)
        XCTAssertLessThan(readingBottom, editingY)

        for height: CGFloat in [896, 736, 896, 736] {
            hosted.host.rootView = root(height)
            hosted.pump()
            XCTAssertTrue(input.isFirstResponder)
            XCTAssertEqual(editorY(), editingY, accuracy: 1)
            XCTAssertEqual(visibleBottom(), readingBottom, accuracy: 1)
        }
        XCTAssertTrue(input.resignFirstResponder())
        hosted.pump()
        XCTAssertEqual(editorY(), restingY, accuracy: 1, "失焦时即使键盘仍属于另一个输入框，也不再推高详情")
    }

    func testPadComposerOwnsKeyboardOnlyDuringEditingAcrossLayoutHandoff() {
        let pad = ConversationKeyboardAvoidance.resolve(isPad: true, usesPhoneChrome: false, hasDesktopQueue: false)
        XCTAssertEqual(pad, .padComposer)
        XCTAssertFalse(pad.handlesKeyboard(editing: false))
        XCTAssertTrue(pad.handlesKeyboard(editing: true))

        let queue = ConversationKeyboardAvoidance.resolve(isPad: true, usesPhoneChrome: false, hasDesktopQueue: true)
        XCTAssertEqual(queue, .desktopQueue)
        XCTAssertTrue(queue.handlesKeyboard(editing: false), "电脑模式继续由队列自己的输入框避让")
        for hasQueue in [true, false] {
            let phone = ConversationKeyboardAvoidance.resolve(
                isPad: false, usesPhoneChrome: true, hasDesktopQueue: hasQueue
            )
            XCTAssertEqual(phone, .system)
            XCTAssertFalse(phone.handlesKeyboard(editing: true))
        }
        XCTAssertEqual(
            ConversationKeyboardAvoidance.resolve(isPad: false, usesPhoneChrome: false, hasDesktopQueue: false),
            .system
        )
    }

    func testPadComposerDockedKeyboardUsesCurrentWindowAfterRotation() {
        let landscape = CGRect(x: 0, y: 0, width: 1158, height: 756)
        let portrait = CGRect(x: 0, y: 0, width: 756, height: 1158)
        let horizontal = CGRect(x: 0, y: 386, width: 1158, height: 370)
        let vertical = CGRect(x: 0, y: 803, width: 756, height: 355)
        func inset(_ bounds: CGRect, _ keyboard: CGRect) -> CGFloat {
            DesktopKeyboardInset.height(window: bounds, bottomSafeArea: 20, keyboard: keyboard)
        }
        XCTAssertEqual(inset(landscape, horizontal), 350)
        XCTAssertEqual(inset(portrait, horizontal), 0, "上一方向的键盘没有贴住新窗口底边")
        XCTAssertEqual(inset(portrait, vertical), 335)
        XCTAssertEqual(inset(landscape, vertical), 0)
        XCTAssertEqual(inset(landscape, horizontal), 350)
        XCTAssertEqual(inset(landscape, .zero), 0)
    }

    func testRestoredIPadKeyboardWithoutHeightRequiresExplicitShowAndCurrentWindow() {
        let window = CGRect(x: 0, y: 0, width: 1376, height: 1032)
        let restored = CGRect(x: 0, y: 534, width: 1376, height: 0)
        func inset(_ frame: CGRect, show: Bool = true, active: Bool = true, local: Bool = true) -> CGFloat {
            DesktopKeyboardInset.height(
                window: window, bottomSafeArea: 20, keyboard: frame,
                isActiveWindow: active, isLocal: local, isPadKeyboardShow: show
            )
        }
        XCTAssertEqual(inset(restored), 478, "浮层退出后停靠键盘恢复，顶边仍有效")
        XCTAssertEqual(inset(restored, show: false), 0, "普通零高帧不能把键盘重新顶起")
        XCTAssertEqual(inset(restored, active: false), 0)
        XCTAssertEqual(inset(restored, local: false), 0)
        XCTAssertEqual(inset(CGRect(x: 0, y: 534, width: 1032, height: 0)), 0, "上一方向的宽度")
        XCTAssertEqual(inset(CGRect(x: 210, y: 534, width: 340, height: 0)), 0, "浮动键盘")
        XCTAssertEqual(inset(restored.offsetBy(dx: -110, dy: 0)), 0, "另一个窗口")
        XCTAssertEqual(inset(restored.offsetBy(dx: 0, dy: 498)), 0, "收起在屏幕外")
        XCTAssertEqual(inset(restored.offsetBy(dx: 0, dy: -534)), 0, "无有效顶边")
    }

    func testPadComposerIgnoresOtherWindowsAndUndockedKeyboards() {
        let window = CGRect(x: 0, y: 0, width: 812, height: 1050)
        let keyboard = CGRect(x: -50, y: 730, width: 940, height: 390)
        func inset(_ frame: CGRect, active: Bool = true, local: Bool = true) -> CGFloat {
            DesktopKeyboardInset.height(
                window: window, bottomSafeArea: 24, keyboard: frame, isActiveWindow: active, isLocal: local
            )
        }
        XCTAssertEqual(inset(keyboard), 296, "只取当前窗口与停靠键盘的重叠，扣一次安全区")
        XCTAssertEqual(inset(keyboard, active: false), 0)
        XCTAssertEqual(inset(keyboard, local: false), 0)
        XCTAssertEqual(inset(CGRect(x: 390, y: 800, width: 330, height: 250)), 0, "浮动键盘")
        XCTAssertEqual(inset(CGRect(x: 0, y: 390, width: 812, height: 260)), 0, "未停靠的分离键盘")
        XCTAssertEqual(inset(CGRect(x: 0, y: 1026, width: 812, height: 24)), 0, "只有底部安全区")
        XCTAssertEqual(inset(CGRect(x: 0, y: 984, width: 812, height: 66)), 42, "外接键盘只避让实际快捷栏")
    }

    private func makeGate() -> WorkbenchLayoutModeCommitGate {
        WorkbenchLayoutModeCommitGate { [unowned self] action in
            scheduled.append(action)
        }
    }

    private func runScheduled() {
        let actions = scheduled
        scheduled.removeAll()
        actions.forEach { $0() }
    }

    func testDeferredWideTreeGivesNarrowWindowTheFullEditorWidth() {
        for width: CGFloat in [472, 784, 859, 860, 1032] {
            let layout = WorkbenchLayout(
                containerWidth: width, horizontalSizeClass: width < 760 ? .compact : .regular,
                isPad: true, keepsCompactNavigation: false
            )
            XCTAssertTrue(layout.usesFloatingSidebarSurface, "组词期间保留原来的导航树")
            XCTAssertEqual(layout.hasRoomForFloatingSidebar, width >= 860)
        }
    }

    func testCommitWaitsForNextTurnWithoutSizeTransition() {
        let gate = makeGate()
        var commits = 0

        gate.request { commits += 1 }
        XCTAssertEqual(commits, 0, "尺寸变化的那一轮只重排旧树，不能同步换树")

        runScheduled()
        XCTAssertEqual(commits, 1)
    }

    func testCommitWaitsUntilSizeTransitionEnds() {
        let gate = makeGate()
        var commits = 0

        let endTransition = gate.sizeTransitionWillBegin()
        gate.request { commits += 1 }
        runScheduled()
        XCTAssertEqual(commits, 0, "过渡仍在进行时换树，新会话页会被收尾布局再动画一次")

        endTransition()
        XCTAssertEqual(commits, 1)
    }

    func testOnlyLatestRequestCommitsWhenCrossingBackAndForth() {
        let gate = makeGate()
        var committed: [Bool] = []

        gate.request { committed.append(true) }
        gate.request { committed.append(false) }
        runScheduled()

        XCTAssertEqual(committed, [false])
    }

    func testOverlappingTransitionsCommitAfterTheLastOneEnds() {
        let gate = makeGate()
        var commits = 0

        let endFirst = gate.sizeTransitionWillBegin()
        let endSecond = gate.sizeTransitionWillBegin()
        gate.request { commits += 1 }
        runScheduled()

        endFirst()
        endFirst()
        XCTAssertEqual(commits, 0, "重复的结束回调不能提前放行")

        endSecond()
        XCTAssertEqual(commits, 1)
    }

    func testTransitionEndWithoutRequestDoesNothing() {
        let gate = makeGate()
        var commits = 0

        gate.sizeTransitionWillBegin()()
        gate.request { commits += 1 }
        runScheduled()

        XCTAssertEqual(commits, 1)
    }

    func testSidebarCompletionRebaselinesAfterCommittedCompactLayout() throws {
        let scope = HostScope(profileID: "host", installationID: "installation", generation: 1)
        let pending = SessionLifecycleObservation(id: "pending", phase: .waiting)
        let finished = SessionLifecycleObservation(id: pending.id, phase: .completion)
        let liveWaiting = SessionLifecycleObservation(id: "live", phase: .waiting)
        let liveFinished = SessionLifecycleObservation(id: liveWaiting.id, phase: .completion)
        var expiryActions: [@MainActor () -> Void] = []
        var cancelledExpiries: [Int] = []
        let highlights = SessionSidebarHighlightCoordinator { expire in
            let index = expiryActions.count
            expiryActions.append(expire)
            return { cancelledExpiries.append(index) }
        }
        let gate = makeGate()

        func observe(_ observations: [SessionLifecycleObservation], compact: Bool = false) {
            highlights.synchronize(SessionSidebarLifecycleInput(
                usesCompactNavigation: compact, hostScope: scope, observations: observations
            ))
        }

        observe([pending, liveWaiting])
        let endNarrowing = gate.sizeTransitionWillBegin()
        gate.request { observe([], compact: true) }
        runScheduled()

        // 提议缩窄时宽屏仍在显示，必须继续处理实时完成。
        observe([pending, liveFinished])
        XCTAssertTrue(highlights.isHighlighted(liveFinished.id, in: scope))
        let previousExpiry = try XCTUnwrap(expiryActions.first)

        endNarrowing()
        XCTAssertNil(highlights.highlightedSessionID)
        XCTAssertEqual(cancelledExpiries, [0])
        // 紧凑布局期间经过旧高亮截止时间，另一个会话也已经完成。
        observe([finished, liveFinished], compact: true)
        previousExpiry()
        XCTAssertNil(highlights.highlightedSessionID)
        XCTAssertEqual(expiryActions.count, 1)

        gate.request { observe([finished, liveFinished]) }
        runScheduled()
        XCTAssertNil(highlights.highlightedSessionID, "恢复宽屏时先以当前终态建立基线")

        observe([pending, liveFinished])
        observe([finished, liveFinished])
        XCTAssertTrue(highlights.isHighlighted(finished.id, in: scope))
        XCTAssertEqual(expiryActions.count, 2)
        let currentExpiry = try XCTUnwrap(expiryActions.last)
        currentExpiry()
        XCTAssertNil(highlights.highlightedSessionID)
    }

    func testSupersededCompactProposalKeepsTheWideSidebarBaseline() {
        let scope = HostScope(profileID: "host", installationID: "installation", generation: 1)
        let waiting = SessionLifecycleObservation(id: "session", phase: .waiting)
        let completed = SessionLifecycleObservation(id: waiting.id, phase: .completion)
        let highlights = SessionSidebarHighlightCoordinator { _ in {} }
        let gate = makeGate()

        highlights.synchronize(SessionSidebarLifecycleInput(
            usesCompactNavigation: false, hostScope: scope, observations: [waiting]
        ))
        let endTransition = gate.sizeTransitionWillBegin()
        gate.request {
            highlights.synchronize(SessionSidebarLifecycleInput(
                usesCompactNavigation: true, hostScope: scope, observations: []
            ))
        }
        // 过渡尚未结束，宽度已经回到已提交的宽屏布局。
        gate.request {}
        runScheduled()
        endTransition()

        highlights.synchronize(SessionSidebarLifecycleInput(
            usesCompactNavigation: false, hostScope: scope, observations: [completed]
        ))
        XCTAssertTrue(highlights.isHighlighted(completed.id, in: scope))
    }

    func testHandoffRestoresFocusAndPanelForSameScopeOnce() {
        let handoff = ComposerLayoutHandoff()
        let scope = ComposerDraftScopeKey.session("session-a")
        let snapshot = ComposerLayoutHandoff.Snapshot(scope: scope, isEditing: true, panel: .model)
        handoff.register(UUID()) { snapshot }

        handoff.capture()

        XCTAssertEqual(handoff.consume(scope: scope), snapshot)
        XCTAssertNil(handoff.consume(scope: scope), "同一次换树只恢复一次")
    }

    func testHandoffPreservesFocusedCaretAndSelectionThroughEditorReplacement() throws {
        let suite = "ComposerHandoff.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = ThemeStore(defaults: defaults)
        let store = makeShortcutStore()
        let session = makeSampleSession(id: "rotation", title: "Rotation")
        store.sessionsByID[session.id] = session
        store.selectedSessionID = session.id
        store.sessionControlStateByID[session.id] = .takenOver
        let gate = makeGate()
        let handoff = gate.composerHandoff
        func root(_ id: Int) -> some View {
            ComposerView(availableWidth: 398)
                .id(id)
                .environmentObject(store)
                .environmentObject(theme)
                .environment(\.composerLayoutHandoff, handoff)
                .defaultAppStorage(defaults)
        }
        let hosted = makeHostedView(root(0))
        defer { hosted.teardown() }
        func replacementEditor(after previous: CommandSubmitTextView, id: Int) throws -> CommandSubmitTextView {
            // 新树先以单行高度出现，之后异步接手焦点和正文高度。只等这两个布局条件，
            // 不依赖固定一帧，也不把选区或滚动结果当作等待条件。
            let height = previous.bounds.height
            hosted.host.rootView = root(id)
            let deadline = ProcessInfo.processInfo.systemUptime + 2
            repeat {
                hosted.pump()
                if let next = editor(in: hosted.host.view), next !== previous, next.isFirstResponder,
                   abs(next.bounds.height - height) <= 1 {
                    return next
                }
            } while ProcessInfo.processInfo.systemUptime < deadline
            XCTFail("新的草稿编辑器未接手焦点或未恢复同宽下的编辑高度")
            return try XCTUnwrap(editor(in: hosted.host.view))
        }
        var active = try XCTUnwrap(editor(in: hosted.host.view))
        XCTAssertTrue(active.becomeFirstResponder())
        // UIKit 已经开始组词，回写 SwiftUI 前跨过分界也不能把旧编辑器换掉。
        active.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0))
        active.delegate?.textViewDidChange?(active)
        var commits: [Int] = []
        gate.request { commits.append(1) }
        runScheduled()
        hosted.pump()
        XCTAssertTrue(handoff.hasActiveComposition)
        XCTAssertNotNil(active.markedTextRange)
        XCTAssertTrue(commits.isEmpty)
        let end = gate.sizeTransitionWillBegin()
        gate.request { commits.append(2) }
        runScheduled()
        end()
        XCTAssertTrue(commits.isEmpty)
        active.insertText("你好")
        active.delegate?.textViewDidChange?(active)
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while scheduled.isEmpty, ProcessInfo.processInfo.systemUptime < deadline {
            hosted.pump()
        }
        XCTAssertFalse(scheduled.isEmpty, "组词结束后应重新调度布局切换")
        XCTAssertTrue(commits.isEmpty)
        runScheduled()
        XCTAssertFalse(handoff.hasActiveComposition)
        XCTAssertEqual(commits, [2])
        XCTAssertEqual(active.text, "你好")
        let draft = "编辑🧩\n继续验证草稿" + String(repeating: "长草稿 0123456789 ", count: 125)
        active.text = draft
        active.delegate?.textViewDidChange?(active)
        hosted.pump()
        let ranges = [
            NSRange(location: draft.utf16.count, length: 0),
            NSRange(location: 850, length: 0),
            (draft as NSString).range(of: "🧩")
        ]
        for (index, range) in ranges.enumerated() {
            active.selectedRange = range
            hosted.pump()
            let originalEnd = try XCTUnwrap(active.selectedTextRange?.end)
            let y = max(0, active.caretRect(for: originalEnd).maxY - active.bounds.height)
            active.setContentOffset(CGPoint(x: 0, y: y), animated: false)
            active.layoutIfNeeded()
            let original = active.caretRect(for: originalEnd)
            XCTAssertTrue(active.bounds.intersects(original), "原选区 \(original) 应在 \(active.bounds) 内")
            handoff.capture()
            let replacement = try replacementEditor(after: active, id: index + 1)
            XCTAssertFalse(active === replacement)
            XCTAssertTrue(replacement.isFirstResponder)
            XCTAssertEqual(replacement.text, draft)
            XCTAssertEqual(replacement.selectedRange, range)
            let end = try XCTUnwrap(replacement.selectedTextRange?.end)
            let rect = replacement.caretRect(for: end)
            XCTAssertTrue(replacement.bounds.intersects(rect), "位置 \(range.location) 的选区末端 \(rect) 应在 \(replacement.bounds) 内")
            active = replacement
        }
        active.selectedRange = NSRange(location: draft.utf16.count - 8, length: 5)
        active.setContentOffset(.zero, animated: false)
        active.layoutIfNeeded()
        handoff.capture()
        let reading = try replacementEditor(after: active, id: ranges.count + 1)
        XCTAssertEqual(reading.selectedRange, NSRange(location: draft.utf16.count - 8, length: 5))
        XCTAssertEqual(reading.contentOffset.y, -reading.adjustedContentInset.top, accuracy: 1,
                       "主动上滚阅读时，切换布局不能把视口拖回文末选区")
        // 系统窗口换树后，键盘结束重排时还会再次要求显示原来离屏的选区。
        let tail = CGPoint(x: 0, y: reading.contentSize.height - reading.bounds.height)
        func scrollToEnd() {
            reading.setContentOffset(tail, animated: true)
            let deadline = ProcessInfo.processInfo.systemUptime + 2
            repeat {
                hosted.pump()
            } while reading.isScrollAnimating && ProcessInfo.processInfo.systemUptime < deadline
            XCTAssertFalse(reading.isScrollAnimating)
        }
        reading.setContentOffset(reading.contentOffset, animated: true)
        scrollToEnd()
        XCTAssertEqual(reading.contentOffset.y, -reading.adjustedContentInset.top, accuracy: 1)
        reading.selectedRange = NSRange(location: draft.utf16.count, length: 0)
        scrollToEnd()
        XCTAssertEqual(reading.contentOffset.y, tail.y, accuracy: 1)
        reading.selectedRange = NSRange(location: draft.utf16.count - 8, length: 5)
        handoff.capture()
        store.reserveSelectionIntent()
        let changed = try replacementEditor(after: reading, id: ranges.count + 2)
        XCTAssertEqual(changed.text, draft)
        XCTAssertEqual(changed.selectedRange.length, 0, "同名草稿的导航意图已经改变，不沿用旧选区")
    }

    func testHandoffKeepsLongDraftReadingPositionWithoutRestoringFocus() throws {
        let suite = "DraftReading.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = ThemeStore(defaults: defaults)
        let store = makeShortcutStore()
        let session = makeSampleSession(id: "reading", title: "Reading")
        store.sessionsByID[session.id] = session
        store.selectedSessionID = session.id
        store.sessionControlStateByID[session.id] = .takenOver
        let handoff = ComposerLayoutHandoff()
        func root(_ id: Int) -> some View {
            ComposerView(availableWidth: id.isMultiple(of: 2) ? 900 : 472)
                .id(id)
                .environmentObject(store)
                .environmentObject(theme)
                .environment(\.composerLayoutHandoff, handoff)
                .defaultAppStorage(defaults)
        }
        let hosted = makeHostedView(root(0))
        defer { hosted.teardown() }
        hosted.host.traitOverrides.userInterfaceIdiom = .pad
        hosted.pump()
        var input = try XCTUnwrap(editor(in: hosted.host.view))
        XCTAssertTrue(input.becomeFirstResponder())
        let draft = (1...240).map { "第\($0)行继续核对草稿内容" }.joined(separator: " ")
        input.text = draft
        input.delegate?.textViewDidChange?(input)
        hosted.pump()
        XCTAssertTrue(input.resignFirstResponder())
        hosted.pump()

        for index in 1...3 {
            let offset = draft.utf16.count / (index + 1)
            let marker = try XCTUnwrap(input.position(from: input.beginningOfDocument, offset: offset))
            let y = input.caretRect(for: marker).minY - 30
            input.setContentOffset(CGPoint(x: 0, y: y), animated: false)
            input.layoutIfNeeded()
            XCTAssertTrue(input.bounds.intersects(input.caretRect(for: marker)))
            handoff.capture()
            if index == 3 { store.reserveSelectionIntent() }
            hosted.host.rootView = root(index)
            let deadline = ProcessInfo.processInfo.systemUptime + 2
            repeat {
                hosted.pump()
                if let next = editor(in: hosted.host.view), next !== input, next.bounds.height > 80 { break }
            } while ProcessInfo.processInfo.systemUptime < deadline
            let next = try XCTUnwrap(editor(in: hosted.host.view))
            XCTAssertFalse(next === input)
            XCTAssertEqual(next.text, draft)
            XCTAssertFalse(next.isFirstResponder)
            let position = try XCTUnwrap(next.position(from: next.beginningOfDocument, offset: offset))
            XCTAssertEqual(next.bounds.intersects(next.caretRect(for: position)), index < 3)
            input = next
        }
    }

    func testEditingInNarrowWindowClearsPreviousCollapseAndReleasesLayoutOnExit() throws {
        let suite = "ComposerResize.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = makeShortcutStore()
        let session = makeSampleSession(id: "resize", title: "Resize")
        store.sessionsByID[session.id] = session
        store.selectedSessionID = session.id
        store.sessionControlStateByID[session.id] = .takenOver
        let theme = ThemeStore(defaults: defaults)
        let gate = makeGate()
        func composer(width: CGFloat, initial: Bool = false) -> some View {
            ComposerView(availableWidth: width, initialComposerCollapsed: initial)
                .id(initial)
                .environmentObject(store)
                .environmentObject(theme)
                .environment(\.composerLayoutHandoff, gate.composerHandoff)
                .defaultAppStorage(defaults)
                .transaction { $0.disablesAnimations = true }
        }
        let hosted = makeHostedView(composer(width: 700, initial: true))
        defer { hosted.teardown() }
        XCTAssertNil(editor(in: hosted.host.view))
        gate.composerHandoff.capture()
        hosted.host.rootView = composer(width: 700)
        hosted.pump()
        XCTAssertNil(editor(in: hosted.host.view), "主动收起后若立即切换导航，输入卡仍应保持收起")
        hosted.host.rootView = composer(width: 400)
        hosted.pump()
        let active = try XCTUnwrap(editor(in: hosted.host.view))
        XCTAssertTrue(active.becomeFirstResponder())
        active.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0))
        active.delegate?.textViewDidChange?(active)
        hosted.pump()
        hosted.host.rootView = composer(width: 600)
        hosted.pump()
        XCTAssertTrue(editor(in: hosted.host.view) === active)
        XCTAssertTrue(active.isFirstResponder)
        XCTAssertNotNil(active.markedTextRange)

        var commits = 0
        gate.request { commits += 1 }
        runScheduled()
        XCTAssertEqual(commits, 0)
        // 收起箭头先结束编辑，随即停用旧编辑器，下一轮的组词回调已被取消。
        XCTAssertTrue(active.resignFirstResponder())
        active.retireFromComposer()
        hosted.pump()
        runScheduled()
        XCTAssertEqual(commits, 1)
        runScheduled()
        XCTAssertEqual(commits, 1)
    }

    func testLayoutSelectionSkipsUnfocusedMarkedOrReplacedText() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        window.rootViewController = controller
        let editor = CommandSubmitTextView(frame: controller.view.bounds, textContainer: nil)
        controller.view.addSubview(editor)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let bridge = ComposerTextSubmitBridge()
        bridge.attach(editor)
        let store = makeShortcutStore()
        let lease = store.currentSelectionLease()
        XCTAssertNil(bridge.layoutSelection(for: lease))
        XCTAssertTrue(editor.becomeFirstResponder())
        editor.text = "éx"
        editor.selectedRange = NSRange(location: 1, length: 0)
        let selection = try XCTUnwrap(bridge.layoutSelection(for: lease))
        bridge.rememberSelectionBeforeCollapse(lease: lease, contentRevision: 4)
        XCTAssertNil(bridge.consumeCollapsedSelection(contentRevision: 5))
        XCTAssertNil(bridge.consumeCollapsedSelection(contentRevision: 4))
        bridge.rememberSelectionBeforeCollapse(lease: lease, contentRevision: 5)
        XCTAssertEqual(bridge.consumeCollapsedSelection(contentRevision: 5), selection)
        XCTAssertNil(bridge.consumeCollapsedSelection(contentRevision: 5))
        editor.selectedRange = NSRange(location: 0, length: 0)
        let undo = editor.undoManager
        let couldUndo = undo?.canUndo
        let pending = ComposerTextSubmitBridge.PendingLayoutSelection(
            requestID: UUID(), revision: 1, selection: selection, store: store
        )
        pending.restore(in: editor, revision: 2)
        XCTAssertEqual(editor.selectedRange.location, 0)
        pending.restore(in: editor, revision: 1)
        XCTAssertEqual(editor.selectedRange, selection.range)
        XCTAssertTrue(editor.undoManager === undo)
        XCTAssertEqual(editor.undoManager?.canUndo, couldUndo)
        editor.selectedRange = NSRange(location: 0, length: 0)
        store.reserveSelectionIntent()
        pending.restore(in: editor, revision: 1)
        XCTAssertEqual(editor.selectedRange.location, 0)
        for changed in ["yx", "e\u{301}x"] {
            editor.text = changed
            editor.selectedRange = NSRange(location: 0, length: 0)
            selection.restore(in: editor)
            XCTAssertEqual(editor.selectedRange.location, 0)
            XCTAssertTrue(editor.text.utf16.elementsEqual(changed.utf16))
        }
        editor.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0))
        XCTAssertNil(bridge.layoutSelection(for: lease))
        selection.restore(in: editor)
        XCTAssertNotNil(editor.markedTextRange)
        editor.unmarkText()
        editor.resignFirstResponder()
        editor.text = selection.text
        editor.selectedRange = NSRange(location: 0, length: 0)
        selection.restore(in: editor)
        XCTAssertEqual(editor.selectedRange.location, 0)
    }

    func testHandoffIgnoresOtherScopeAndClearsRecord() {
        let handoff = ComposerLayoutHandoff()
        handoff.register(UUID()) {
            ComposerLayoutHandoff.Snapshot(
                scope: .session("session-a"),
                isEditing: true,
                panel: nil
            )
        }

        handoff.capture()

        XCTAssertNil(handoff.consume(scope: .session("session-b")))
        XCTAssertNil(handoff.consume(scope: .session("session-a")), "之后切回原会话不能再弹出键盘")
    }

    func testHandoffSkipsIdleComposerAndExpiredRecord() {
        let handoff = ComposerLayoutHandoff()
        let scope = ComposerDraftScopeKey.session("session-a")
        var snapshot = ComposerLayoutHandoff.Snapshot(scope: scope, isEditing: false, panel: nil)
        handoff.register(UUID()) { snapshot }

        handoff.capture()
        XCTAssertNil(handoff.consume(scope: scope), "没有焦点也没有面板时无需交接")

        snapshot = ComposerLayoutHandoff.Snapshot(scope: scope, isEditing: false, panel: .addContent)
        let capturedAt = Date()
        handoff.capture(now: capturedAt)
        XCTAssertNil(
            handoff.consume(
                scope: scope,
                now: capturedAt.addingTimeInterval(ComposerLayoutHandoff.restoreWindow + 1)
            )
        )
    }

    func testHandoffPicksEditingComposerAmongRegistered() {
        let handoff = ComposerLayoutHandoff()
        let editing = ComposerLayoutHandoff.Snapshot(
            scope: .session("session-a"),
            isEditing: true,
            panel: nil
        )
        let sheetComposer = UUID()
        handoff.register(UUID()) { editing }
        handoff.register(sheetComposer) {
            ComposerLayoutHandoff.Snapshot(scope: .newSession(projectID: "p"), isEditing: false, panel: nil)
        }

        handoff.capture()
        XCTAssertEqual(handoff.consume(scope: editing.scope), editing)

        // sheet 里的输入框离开后，会话输入框的登记仍在。
        handoff.unregister(sheetComposer)
        handoff.capture()
        XCTAssertEqual(handoff.consume(scope: editing.scope), editing)
    }

    func testWorkspaceBrowseSelectionBoxRecordDoesNotInvalidateOwningShellView() {
        let controller = BrowseSelectionShellHarnessController()
        let host = makeHostedView(BrowseSelectionShellHarnessView(controller: controller))
        defer { host.teardown() }

        let initialBodyCount = controller.bodyEvaluationCount
        XCTAssertGreaterThan(initialBodyCount, 0)

        controller.selectWorkspace("workspace-second")
        controller.selectWorkspace("workspace-third")
        controller.selectWorkspace(nil)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        XCTAssertEqual(
            controller.bodyEvaluationCount,
            initialBodyCount,
            "切页写入非发布引用盒子不得触发 Shell body 失效"
        )
        XCTAssertEqual(controller.currentBoxWorkspaceID, "workspace-third")
    }

    func testWorkspaceBrowseSelectionBoxRestoresAcrossCompactPhoneNavigationAndSessionReturn() {
        let controller = BrowseSelectionShellHarnessController(
            usesCompactNavigation: true,
            isShowingSessionDetail: false
        )
        let host = makeHostedView(BrowseSelectionShellHarnessView(controller: controller))
        defer { host.teardown() }

        let projectIDs = ["workspace-first", "workspace-second", "workspace-third"]
        controller.selectWorkspace("workspace-second")
        // 模拟目录短暂为空时子视图回调 nil：盒子必须保留原选择。
        controller.selectWorkspace(nil)

        // 手机端进入会话详情（或离开工作区根视图），再返回重建工作区根视图。
        controller.isShowingSessionDetail = true
        host.pump()
        controller.isShowingSessionDetail = false
        host.pump()

        XCTAssertEqual(controller.lastRestoredInitialWorkspaceID, "workspace-second")
        XCTAssertEqual(
            WorkspaceBrowseSelectionState.resolvedWorkspaceID(
                current: nil,
                retainedCurrent: nil,
                remembered: controller.lastRestoredInitialWorkspaceID,
                activeProjectID: "workspace-third",
                projectIDs: projectIDs
            ),
            "workspace-second"
        )
    }

    func testWorkspaceBrowseSelectionBoxRestoresAcrossWideScreenRotationAndSessionReturn() {
        let controller = BrowseSelectionShellHarnessController(
            usesCompactNavigation: false,
            isShowingSessionDetail: false
        )
        let host = makeHostedView(BrowseSelectionShellHarnessView(controller: controller))
        defer { host.teardown() }

        let projectIDs = ["workspace-first", "workspace-second", "workspace-third"]
        controller.selectWorkspace("workspace-third")

        // 宽屏进入会话详情替换工作区根视图，返回后应恢复原工作区。
        controller.isShowingSessionDetail = true
        host.pump()
        controller.isShowingSessionDetail = false
        host.pump()
        XCTAssertEqual(controller.lastRestoredInitialWorkspaceID, "workspace-third")

        // 旋转/分屏跨 860pt 在宽屏与紧凑树之间来回重建，Shell 的引用盒子继续保留选择。
        controller.usesCompactNavigation = true
        host.pump()
        XCTAssertEqual(controller.lastRestoredInitialWorkspaceID, "workspace-third")

        controller.selectWorkspace("workspace-second")
        controller.usesCompactNavigation = false
        host.pump()
        XCTAssertEqual(controller.lastRestoredInitialWorkspaceID, "workspace-second")
        XCTAssertEqual(
            WorkspaceBrowseSelectionState.resolvedWorkspaceID(
                current: nil,
                retainedCurrent: nil,
                remembered: controller.lastRestoredInitialWorkspaceID,
                activeProjectID: "workspace-first",
                projectIDs: projectIDs
            ),
            "workspace-second"
        )
    }

    func testWorkspaceBrowseSelectionBoxResetsOnHostSwitch() {
        let controller = BrowseSelectionShellHarnessController(
            usesCompactNavigation: false,
            isShowingSessionDetail: false
        )
        let host = makeHostedView(BrowseSelectionShellHarnessView(controller: controller))
        defer { host.teardown() }

        controller.selectWorkspace("workspace-second")
        XCTAssertEqual(controller.currentBoxWorkspaceID, "workspace-second")

        // 切换 Host：重置引用盒子并触发 Shell 刷新，新工作区树不再沿用旧 Host 的工作区 ID。
        controller.switchHost()
        host.pump()

        XCTAssertNil(controller.currentBoxWorkspaceID)
        XCTAssertNil(controller.lastRestoredInitialWorkspaceID)
        XCTAssertEqual(
            WorkspaceBrowseSelectionState.resolvedWorkspaceID(
                current: nil,
                retainedCurrent: nil,
                remembered: controller.lastRestoredInitialWorkspaceID,
                activeProjectID: nil,
                projectIDs: ["host-b-first", "workspace-second"]
            ),
            "host-b-first"
        )
    }

    func testDraftOpenCommitsVisibleCanvasBeforeLatePagerWriteback() throws {
        for mode in CompactCanvasMode.allCases {
            for alreadySettled in [false, true] {
                let original: CompactCanvasMode = alreadySettled ? mode : (mode == .all ? .workspace : .all)
                var state = WorkbenchNavigationState(route: original == .all ? .sessions : .workspaces)
                if let sync = state.compactCanvasCommit(for: mode) {
                    XCTAssertNil(state.reduce(sync, usesCompactNavigation: true, selectedSessionID: nil))
                }
                let commit = SessionSelectionCommit(sequence: 1, projectID: "A", sessionID: "draft", reason: .userOpen)
                state.reduce(.selectionCommitted(commit), usesCompactNavigation: true,
                             selectedSessionID: "draft", usesPhoneIntegratedBottomChrome: true)
                XCTAssertNil(state.compactCanvasCommit(for: mode))
                XCTAssertNil(state.compactCanvasCommit(for: original))
                XCTAssertEqual(state.route, .session(id: "draft", source: mode.rootPage))
                XCTAssertEqual(state.compactSingleCanvasPath, [.session("draft")])
            }
        }
    }

    func testWorkspaceAndAllRoundTripBetweenWideAndCompactWithoutForgettingLastProject() {
        let selection = WorkspaceBrowseSelectionBox()
        var state = WorkbenchNavigationState()
        selection.record("A")
        state.reduce(.open(.workspaces, source: nil), usesCompactNavigation: false, selectedSessionID: nil)
        state.reduce(.synchronize(state.route), usesCompactNavigation: true, selectedSessionID: nil)
        XCTAssertEqual(state.compactCanvasMode, .workspace)
        XCTAssertEqual(selection.workspaceID, "A")
        selection.record("B")
        state.reduce(.synchronize(state.route), usesCompactNavigation: false, selectedSessionID: nil)
        XCTAssertEqual(selection.wideWorkspaceID(for: state.route), "B")
        state.reduce(.synchronize(state.route), usesCompactNavigation: true, selectedSessionID: nil)
        XCTAssertEqual(state.compactCanvasMode, .workspace)
        XCTAssertEqual(selection.workspaceID, "B")
        if let commit = state.compactCanvasCommit(for: .all) {
            state.reduce(commit, usesCompactNavigation: false, selectedSessionID: nil)
        }
        XCTAssertEqual(selection.wideWorkspaceID(for: state.route), "all")
        XCTAssertEqual(selection.workspaceID, "B")
    }

    func testSixthShortcutSkipsOverflowingDutyRow() {
        let layout = WorkbenchLayout(containerWidth: 1200, horizontalSizeClass: .regular, isPad: true)
        let running = (1...6).map { makeSampleSession(id: "run-\($0)", title: "Running") }
        let recent = makeSampleSession(id: "recent", title: "Recent")
        let shortcuts = WorkbenchSidebarShortcutCache().shortcuts(
            layout: layout, hasConfiguredHost: true, sessionStore: makeShortcutStore(), now: Date()
        ) {
            [SessionSidebarSection(kind: .running, sessions: running),
             SessionSidebarSection(kind: .recent, sessions: [recent])]
        }
        XCTAssertEqual(shortcuts.map(\.id), ["run-1", "run-2", "run-3", "run-4", "run-5", "recent"])
    }

    func testCompactPhoneSkipsSidebarShortcuts() {
        let phone = WorkbenchLayout(containerWidth: 400, horizontalSizeClass: .compact, isPad: false, isPhone: true)
        let store = makeShortcutStore()
        let shortcuts = WorkbenchSidebarShortcutCache().shortcuts(
            layout: phone, hasConfiguredHost: true, sessionStore: store, now: Date()
        ) {
            XCTFail("iPhone 紧凑导航不得生成侧栏快捷键")
            return []
        }
        XCTAssertTrue(shortcuts.isEmpty)
        XCTAssertEqual(store.workspaceProjectionCacheMetrics.openedWorkspaceSessionLibraryMissCount, 0)
    }

    func testCompactPadSharesWidePadShortcutOrderAndOnlyRebuildsWhenNeeded() {
        let splitPad = WorkbenchLayout(containerWidth: 600, horizontalSizeClass: .compact, isPad: true)
        let portraitMini = WorkbenchLayout(containerWidth: 768, horizontalSizeClass: .regular, isPad: true)
        let widePad = WorkbenchLayout(containerWidth: 1200, horizontalSizeClass: .regular, isPad: true)
        XCTAssertTrue(splitPad.usesCompactNavigation)
        XCTAssertTrue(portraitMini.usesCompactNavigation)
        XCTAssertFalse(widePad.usesCompactNavigation)

        let store = makeShortcutStore()
        let now = Date(timeIntervalSince1970: 1_700_000_100)
        var waiting = makeSampleSession(id: "waiting", title: "Waiting")
        waiting.status = SessionStatus.waitingForInput.rawValue
        var running = makeSampleSession(id: "running", title: "Running")
        running.status = SessionStatus.running.rawValue
        let justCompleted = makeSampleSession(id: "completed", title: "Completed")
        let pinned = makeSampleSession(id: "pinned", title: "Pinned")
        let recent = (10...21).map { makeSampleSession(id: "recent-\($0)", title: "Session \($0)") }
        store.sessions = [waiting, running, justCompleted, pinned] + recent
        store.toggleSessionPinned(pinned)
        store.setHistoryCompletionObservedAtBySessionID([justCompleted.id: now])

        let cache = WorkbenchSidebarShortcutCache()
        var rebuilds = 0
        func shortcuts(_ layout: WorkbenchLayout, at date: Date) -> [WorkbenchCommandActions.SidebarShortcut] {
            cache.shortcuts(layout: layout, hasConfiguredHost: true, sessionStore: store, now: date) {
                rebuilds += 1
                return SessionListPresentation.sidebarSections(
                    sessions: SessionStore.sortedSessions(store.openedWorkspaceSessionLibrarySessions),
                    pinnedIDs: store.pinnedSessionIDs,
                    completionObservedAtByID: store.historyCompletionObservedAtBySessionID,
                    now: date
                )
            }
        }
        let compact = shortcuts(splitPad, at: now)
        XCTAssertEqual(compact.map(\.id), ["waiting", "running", "pinned", "completed",
                                             "recent-21", "recent-20", "recent-19", "recent-18", "recent-17"])
        XCTAssertEqual(shortcuts(portraitMini, at: now.addingTimeInterval(1)), compact)
        XCTAssertEqual(shortcuts(widePad, at: now.addingTimeInterval(2)), compact)
        XCTAssertEqual(rebuilds, 1)

        store.sessions[0].title = "Updated"
        store.setHistoryCompletionObservedAtBySessionID([justCompleted.id: now])
        let updated = shortcuts(splitPad, at: now.addingTimeInterval(3))
        XCTAssertEqual(updated.first?.title, "Updated")
        XCTAssertEqual(updated.map(\.id), compact.map(\.id))
        XCTAssertEqual(rebuilds, 2)

        let afterCompletionExpiry = now.addingTimeInterval(SessionListPresentation.sidebarJustCompletedWindow + 1)
        XCTAssertEqual(Array(shortcuts(splitPad, at: afterCompletionExpiry).prefix(3).map(\.id)),
                       ["waiting", "running", "pinned"])
        XCTAssertEqual(rebuilds, 3)
    }

    func testSidebarSnapshotSharesCountsAndInvalidatesAcrossScopeAndTimeChanges() {
        let cache = WorkbenchSidebarShortcutCache()
        let store = makeShortcutStore()
        let now = Date(timeIntervalSince1970: 1_700_000_100)
        let sample = makeSampleSession(id: "one", title: "Original")
        store.sessions = [sample]
        let layout = WorkbenchLayout(containerWidth: 1200, horizontalSizeClass: .regular, isPad: true)
        var builds = 0
        func sections(at time: Date) -> [SessionSidebarSection] {
            builds += 1
            return SessionListPresentation.sidebarSections(
                store.openedWorkspaceSessionLibrarySessions,
                completionObservedAtByID: store.historyCompletionObservedAtBySessionID,
                now: time
            )
        }
        func snapshot(_ time: Date) -> WorkbenchSidebarShortcutCache.Snapshot {
            cache.snapshot(sessionStore: store, now: time) { sections(at: time) }
        }
        XCTAssertEqual(snapshot(now).workspaceCounts, ["project-a": 1])
        let keys = cache.shortcuts(
            layout: layout, hasConfiguredHost: true, sessionStore: store, now: now, monitorSections: { sections(at: now) }
        )
        XCTAssertEqual(keys.map(\.id), ["one"])
        XCTAssertEqual(builds, 1)
        store.controlledGlobalSessionIDs = [sample.id]
        XCTAssertEqual(store.sessionLibrarySessions(workspaceID: "all").count, 1)
        XCTAssertTrue(snapshot(now).workspaceCounts.isEmpty)
        XCTAssertTrue(snapshot(now).sections.isEmpty)
        XCTAssertEqual(builds, 2)
        store.recordWorkspaceDirectorySessionPage(
            [sample], in: store.recentWorkspaces[0], runtimeProvider: "codex", replacing: true
        )
        XCTAssertEqual(snapshot(now).workspaceCounts, ["project-a": 1])
        XCTAssertEqual(builds, 3)
        store.setHistoryCompletionObservedAtBySessionID([sample.id: now])
        let expires = now.addingTimeInterval(SessionListPresentation.sidebarJustCompletedWindow)
        XCTAssertEqual(snapshot(now).sections.map(\.kind), [.justCompleted])
        XCTAssertEqual(snapshot(expires).sections.map(\.kind), [.justCompleted])
        XCTAssertEqual(snapshot(expires.addingTimeInterval(1)).sections.map(\.kind), [.recent])
        XCTAssertEqual(snapshot(now).sections.map(\.kind), [.justCompleted])
        XCTAssertEqual(snapshot(now.addingTimeInterval(-1)).sections.map(\.kind), [.recent])
        XCTAssertEqual(snapshot(now).sections.map(\.kind), [.justCompleted])
        let other = makeShortcutStore()
        XCTAssertTrue(cache.snapshot(sessionStore: other, now: now, monitorSections: { [] }).workspaceCounts.isEmpty)
    }

    func testCompactNavigationSkipsSidebarLifecycleObservations() {
        let sampleSessions = (1...12).map { index in
            makeSampleSession(id: "session-\(index)", title: "Session \(index)")
        }

        var compactObservationCalls = 0
        let compactObservations = WorkbenchShellSidebarComputationPolicy.sidebarLifecycleObservations(
            usesCompactNavigation: true
        ) {
            compactObservationCalls += 1
            return sampleSessions.map { SessionLifecycleObservation(session: $0, foregroundActivity: nil) }
        }
        XCTAssertTrue(compactObservations.isEmpty)
        XCTAssertEqual(compactObservationCalls, 0, "紧凑导航不得全量映射 sidebarLifecycleObservations")

        var regularObservationCalls = 0
        let regularObservations = WorkbenchShellSidebarComputationPolicy.sidebarLifecycleObservations(
            usesCompactNavigation: false
        ) {
            regularObservationCalls += 1
            return sampleSessions.map { SessionLifecycleObservation(session: $0, foregroundActivity: nil) }
        }
        XCTAssertEqual(regularObservationCalls, 1)
        XCTAssertEqual(regularObservations.count, sampleSessions.count)
    }

    func testCompactSelectedTabPersistenceBoxDoesNotInvalidateOwningShellView() throws {
        let suiteName = "WorkbenchLayoutModeCommitTests.tabPersistence.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let controller = CompactTabPersistenceShellHarnessController(defaults: defaults)
        let host = makeHostedView(CompactTabPersistenceShellHarnessView(controller: controller))
        defer { host.teardown() }

        let initialBodyCount = controller.bodyEvaluationCount
        XCTAssertGreaterThan(initialBodyCount, 0)

        controller.recordTab(.workspaces)
        controller.recordTab(.devices)
        controller.recordTab(.me)
        controller.recordTab(.sessions)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        XCTAssertEqual(
            controller.bodyEvaluationCount,
            initialBodyCount,
            "切 Tab 静默写入非发布持久化盒子不得触发 Shell body 失效"
        )
        XCTAssertEqual(
            CompactSelectedTabPersistenceBox(defaults: defaults).restoredTab(),
            .sessions
        )
    }

    func testCompactSelectedTabPersistenceBoxRestoresSelectedTabAcrossRelaunchAndSynchronize() throws {
        let suiteName = "WorkbenchLayoutModeCommitTests.tabRestore.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let initialBox = CompactSelectedTabPersistenceBox(defaults: defaults)
        XCTAssertNil(initialBox.restoredTab())

        for savedTab in CompactWorkbenchTab.allCases {
            initialBox.record(savedTab)

            // 模拟进程重启后新建 Shell 与新持久化盒子，从 UserDefaults 读取上次选中的 Tab。
            let relaunchedBox = CompactSelectedTabPersistenceBox(defaults: defaults)
            let restoredTab = relaunchedBox.restoredTab()
            XCTAssertEqual(restoredTab, savedTab)

            var navigationState = WorkbenchNavigationState()
            navigationState.reduce(
                .synchronize(.session(id: "s-1", source: .sessions), preferredCompactTab: restoredTab),
                usesCompactNavigation: true,
                selectedSessionID: "s-1",
                usesPhoneIntegratedBottomChrome: true
            )
            XCTAssertEqual(navigationState.compactSelectedTab, savedTab)
            XCTAssertEqual(navigationState.route, .session(id: "s-1", source: .sessions))
        }

        defaults.set("invalid-tab-raw-value", forKey: CompactSelectedTabPersistenceBox.defaultStorageKey)
        XCTAssertNil(CompactSelectedTabPersistenceBox(defaults: defaults).restoredTab())
    }

    func testCompactSelectedTabPersistenceBoxMigratesLegacySceneValueOnceWithoutOverridingDefaults() throws {
        let suiteName = "WorkbenchLayoutModeCommitTests.tabLegacyMigration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // 无效旧值不得写入 UserDefaults。
        let invalidBox = CompactSelectedTabPersistenceBox(defaults: defaults)
        XCTAssertNil(invalidBox.restoredTab(legacyRawValue: "unknown-tab"))
        XCTAssertNil(defaults.string(forKey: CompactSelectedTabPersistenceBox.defaultStorageKey))

        // 升级首启：UserDefaults 为空时迁移旧版 @SceneStorage 值（例如停留在「设备」覆盖后台会话）。
        let upgradeBox = CompactSelectedTabPersistenceBox(defaults: defaults)
        let migratedTab = upgradeBox.restoredTab(legacyRawValue: CompactWorkbenchTab.devices.rawValue)
        XCTAssertEqual(migratedTab, .devices)
        XCTAssertEqual(
            defaults.string(forKey: CompactSelectedTabPersistenceBox.defaultStorageKey),
            CompactWorkbenchTab.devices.rawValue
        )

        var navigationState = WorkbenchNavigationState()
        navigationState.reduce(
            .synchronize(.session(id: "s-1", source: .sessions), preferredCompactTab: migratedTab),
            usesCompactNavigation: true,
            selectedSessionID: "s-1",
            usesPhoneIntegratedBottomChrome: true
        )
        XCTAssertEqual(navigationState.compactSelectedTab, .devices)
        XCTAssertEqual(navigationState.route, .session(id: "s-1", source: .sessions))

        // 用户切换到工作区后再次重启：即使旧版 @SceneStorage 仍残留 "devices"，新存储必须优先。
        upgradeBox.record(.workspaces)
        let relaunchedBox = CompactSelectedTabPersistenceBox(defaults: defaults)
        XCTAssertEqual(
            relaunchedBox.restoredTab(legacyRawValue: CompactWorkbenchTab.devices.rawValue),
            .workspaces
        )
    }

    func testCompactTabInteractiveSwitchTriggersSingleShellBodyPassWithoutSecondPersistenceInvalidation() throws {
        let suiteName = "WorkbenchLayoutModeCommitTests.tabSinglePass.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let controller = CompactTabPersistenceShellHarnessController(defaults: defaults)
        let host = makeHostedView(CompactTabPersistenceShellHarnessView(controller: controller))
        defer { host.teardown() }

        let initialBodyCount = controller.bodyEvaluationCount

        controller.switchCompactTab(.devices)
        host.pump()
        XCTAssertEqual(
            controller.bodyEvaluationCount,
            initialBodyCount + 1,
            "切到设备 Tab 只应触发视觉提交 1 轮 body，不得被持久化回写触发第 2 轮"
        )
        XCTAssertEqual(CompactSelectedTabPersistenceBox(defaults: defaults).restoredTab(), .devices)

        controller.switchCompactTab(.workspaces)
        host.pump()
        XCTAssertEqual(
            controller.bodyEvaluationCount,
            initialBodyCount + 2,
            "切到工作区 Tab 只应触发视觉提交 1 轮 body，不得被持久化回写触发第 2 轮"
        )
        XCTAssertEqual(CompactSelectedTabPersistenceBox(defaults: defaults).restoredTab(), .workspaces)
    }

    private func makeSampleSession(id: SessionID, title: String) -> AgentSession {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        return AgentSession(
            id: id,
            projectID: "project-a",
            project: "Demo",
            dir: "/tmp/demo",
            title: title,
            status: SessionStatus.idle.rawValue,
            source: "codex",
            resumeID: nil,
            createdAt: now,
            updatedAt: now
        )
    }

    private func makeShortcutStore() -> SessionStore {
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(),
            logStore: LogStore(), clientFactory: { throw CancellationError() }
        )
        store.recentWorkspaces = [AgentWorkspace(project: AgentProject(id: "project-a", name: "Demo", path: "/tmp/demo"))]
        return store
    }

    private func timeline(in view: UIView) -> UICollectionView? {
        if let list = view as? UICollectionView, list.collectionViewLayout is ConversationTimelineCollectionLayout {
            return list
        }
        for child in view.subviews {
            if let list = timeline(in: child) { return list }
        }
        return nil
    }

    private func editor(in view: UIView) -> CommandSubmitTextView? {
        if let input = view as? CommandSubmitTextView { return input }
        for child in view.subviews {
            if let input = editor(in: child) { return input }
        }
        return nil
    }

    private func makeHostedView<Content: View>(
        _ view: Content
    ) -> (window: UIWindow, host: UIHostingController<Content>, pump: () -> Void, teardown: () -> Void) {
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 800)
        let host = UIHostingController(rootView: view)
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
            window.frame = bounds
        } else {
            window = UIWindow(frame: bounds)
        }
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = bounds
        let pump: () -> Void = {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        }
        pump()
        let teardown: () -> Void = {
            window.rootViewController = nil
            window.isHidden = true
        }
        return (window, host, pump, teardown)
    }
}

@MainActor
private final class BrowseSelectionShellHarnessController: ObservableObject {
    @Published var usesCompactNavigation: Bool
    @Published var isShowingSessionDetail: Bool
    @Published var hostSwitchGeneration = 0

    var bodyEvaluationCount = 0
    var lastRestoredInitialWorkspaceID: String?
    private weak var observedBox: WorkspaceBrowseSelectionBox?

    init(usesCompactNavigation: Bool = true, isShowingSessionDetail: Bool = false) {
        self.usesCompactNavigation = usesCompactNavigation
        self.isShowingSessionDetail = isShowingSessionDetail
    }

    var currentBoxWorkspaceID: String? {
        observedBox?.workspaceID
    }

    func recordBodyEvaluation(box: WorkspaceBrowseSelectionBox) {
        bodyEvaluationCount += 1
        observedBox = box
    }

    func selectWorkspace(_ id: String?) {
        observedBox?.record(id)
    }

    func switchHost() {
        observedBox?.reset()
        hostSwitchGeneration += 1
    }
}

private struct InspectorWidthHarness: ViewModifier {
    let width: CGFloat
    @Namespace private var namespace

    func body(content: Content) -> some View {
        content.sessionInspectorPresentation(
            isPresented: .constant(false),
            layout: WorkbenchLayout(containerWidth: width, horizontalSizeClass: .regular, isPad: true),
            transitionContext: nil,
            presentationNamespace: namespace,
            relatedSubagent: .constant(nil),
            parentSessionID: .constant(nil),
            onOpenSubagent: { _ in },
            onCloseRelatedSubagent: {},
            onRequestDismiss: {},
            onDismiss: {}
        )
    }
}

private struct BrowseSelectionShellHarnessView: View {
    @ObservedObject var controller: BrowseSelectionShellHarnessController
    @State private var workspaceBrowseSelection = WorkspaceBrowseSelectionBox()

    var body: some View {
        let _ = controller.recordBodyEvaluation(box: workspaceBrowseSelection)

        Group {
            if controller.isShowingSessionDetail {
                Color.clear
            } else if controller.usesCompactNavigation {
                BrowseSelectionRestoringLeafView(
                    initialWorkspaceID: workspaceBrowseSelection.workspaceID,
                    onRestore: { controller.lastRestoredInitialWorkspaceID = $0 }
                )
                .id("compact-\(controller.hostSwitchGeneration)")
            } else {
                BrowseSelectionRestoringLeafView(
                    initialWorkspaceID: workspaceBrowseSelection.workspaceID,
                    onRestore: { controller.lastRestoredInitialWorkspaceID = $0 }
                )
                .id("regular-\(controller.hostSwitchGeneration)")
            }
        }
    }
}

private struct BrowseSelectionRestoringLeafView: View {
    let initialWorkspaceID: String?
    let onRestore: (String?) -> Void

    var body: some View {
        let _ = onRestore(initialWorkspaceID)
        Color.clear
    }
}

@MainActor
private final class CompactTabPersistenceShellHarnessController {
    let defaults: UserDefaults
    var bodyEvaluationCount = 0
    private weak var observedStorage: CompactSelectedTabPersistenceBox?
    private var tabSwitchHandler: ((CompactWorkbenchTab) -> Void)?

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    func recordBodyEvaluation(
        storage: CompactSelectedTabPersistenceBox,
        onSwitchTab: @escaping (CompactWorkbenchTab) -> Void
    ) {
        bodyEvaluationCount += 1
        observedStorage = storage
        tabSwitchHandler = onSwitchTab
    }

    func recordTab(_ tab: CompactWorkbenchTab) {
        observedStorage?.record(tab)
    }

    func switchCompactTab(_ tab: CompactWorkbenchTab) {
        tabSwitchHandler?(tab)
    }
}

private struct CompactTabPersistenceShellHarnessView: View {
    let controller: CompactTabPersistenceShellHarnessController
    @State private var navigationState = WorkbenchNavigationState()
    @State private var bindingScheduler = WorkbenchNavigationBindingScheduler()
    @State private var compactSelectedTabStorage: CompactSelectedTabPersistenceBox

    init(controller: CompactTabPersistenceShellHarnessController) {
        self.controller = controller
        _compactSelectedTabStorage = State(
            initialValue: CompactSelectedTabPersistenceBox(defaults: controller.defaults)
        )
    }

    var body: some View {
        let _ = controller.recordBodyEvaluation(storage: compactSelectedTabStorage) { tab in
            bindingScheduler.commit(
                on: .compactTab,
                visualUpdate: { () -> WorkbenchNavigationState in
                    var nextState = navigationState
                    nextState.reduce(
                        .compactTabChanged(tab),
                        usesCompactNavigation: true,
                        selectedSessionID: nil,
                        usesPhoneIntegratedBottomChrome: true
                    )
                    if nextState != navigationState {
                        navigationState = nextState
                    }
                    return nextState
                },
                deferredSideEffect: { (committedState: WorkbenchNavigationState) in
                    guard navigationState == committedState else { return }
                    compactSelectedTabStorage.record(committedState.compactSelectedTab)
                }
            )
        }
        Text(navigationState.compactSelectedTab.rawValue)
    }
}
