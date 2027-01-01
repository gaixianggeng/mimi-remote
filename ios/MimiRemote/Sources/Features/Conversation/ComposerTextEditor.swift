import SwiftUI
import UIKit

struct TextSelectionPolicy {
    static func rangeAfterExternalTextSync(previousText: String, nextText: String, previousRange: NSRange) -> NSRange {
        let previousLength = utf16Length(of: previousText)
        let nextLength = utf16Length(of: nextText)
        let caretWasAtPreviousEnd = previousRange.length == 0 && previousRange.location >= previousLength
        if caretWasAtPreviousEnd {
            return NSRange(location: nextLength, length: 0)
        }
        return clampedRange(previousRange, in: nextText)
    }

    static func clampedRange(_ range: NSRange, in text: String) -> NSRange {
        let length = utf16Length(of: text)
        let location = min(max(0, range.location), length)
        let remaining = max(0, length - location)
        return NSRange(location: location, length: min(max(0, range.length), remaining))
    }

    private static func utf16Length(of text: String) -> Int {
        (text as NSString).length
    }
}

struct ComposerTextSubmitSnapshot {
    let text: String
    let isComposing: Bool
}

struct ComposerReadingAnchor: Equatable {
    let location: Int
    let distanceFromTop: CGFloat
}

struct ComposerLayoutSelection: Equatable {
    let lease: SessionSelectionLease
    let text: String
    let range: NSRange
    let readingAnchor: ComposerReadingAnchor?

    func restore(in editor: CommandSubmitTextView, requestFocus: Bool = false) {
        // 只接手相同正文上的 UTF-16 位置，不能用规范等价的 String 比较替代。
        guard editor.isFirstResponder || requestFocus, !editor.isRetiredFromComposer, !editor.hasMarkedText,
              let current = editor.text, current.utf16.elementsEqual(text.utf16),
              range == TextSelectionPolicy.clampedRange(range, in: current) else { return }
        UIView.performWithoutAnimation {
            // 先交还选区再聚焦，否则 UIKit 会先按默认文末位置开始滚动，覆盖新视口。
            editor.selectedRange = range
            if requestFocus { editor.becomeFirstResponder() }
            guard editor.isFirstResponder else { return }
            editor.layoutIfNeeded()
            // TextKit 此时可能已按初始单行高度启动滚动。换树后的首轮排版会重新测高，
            // 必须先结束这次自动滚动，否则其后续帧会覆盖下方按实际尺寸恢复的视口。
            if editor.isScrollAnimating { editor.stopScrollingAndZooming() }
            editor.restoreViewport(readingAnchor: readingAnchor)
            if requestFocus, readingAnchor != nil { editor.rememberReadingAfterHandoff() }
        }
    }
}

final class ComposerTextSubmitBridge {
    struct PendingLayoutSelection {
        let requestID: UUID
        let revision: Int
        let selection: ComposerLayoutSelection
        weak var store: SessionStore?

        @MainActor
        func restore(in editor: CommandSubmitTextView, revision: Int?, requestFocus: Bool = false) {
            // 等待焦点请求期间可能已切换电脑或重新选择会话，恢复选区前再核对一次。
            guard self.revision == revision, store?.isSelectionLeaseCurrent(selection.lease) == true else { return }
            selection.restore(in: editor, requestFocus: requestFocus)
        }
    }

    private weak var textView: CommandSubmitTextView?
    var latestInputRevision: UInt64 = 0
    var pendingLayoutSelection: PendingLayoutSelection?
    var collapsedSelection: (contentRevision: UInt64, value: ComposerLayoutSelection)?

    func rememberSelectionBeforeCollapse(lease: SessionSelectionLease, contentRevision: UInt64) {
        collapsedSelection = layoutSelection(for: lease).map { (contentRevision, $0) }
    }

    func consumeCollapsedSelection(contentRevision: UInt64) -> ComposerLayoutSelection? {
        defer { collapsedSelection = nil }
        guard collapsedSelection?.contentRevision == contentRevision else { return nil }
        return collapsedSelection?.value
    }

    private var activeTextView: CommandSubmitTextView? {
        guard let textView, !textView.isRetiredFromComposer else {
            return nil
        }
        return textView
    }

    func attach(_ textView: CommandSubmitTextView) {
        self.textView = textView
    }

    /// 外壳换树前读取：旧编辑器此时仍在窗口里，焦点是真实状态（#755）。
    var isEditing: Bool {
        activeTextView?.isFirstResponder == true
    }

    var hasActiveComposition: Bool {
        isEditing && activeTextView?.hasMarkedText == true
    }

    func layoutSelection(
        for lease: SessionSelectionLease, includeReading: Bool = false
    ) -> ComposerLayoutSelection? {
        guard let editor = activeTextView, !editor.hasMarkedText else { return nil }
        if !editor.isFirstResponder {
            guard includeReading, editor.traitCollection.userInterfaceIdiom == .pad, editor.window != nil,
                  editor.contentOffset.y > -editor.adjustedContentInset.top + 1 else { return nil }
        }
        return ComposerLayoutSelection(
            lease: lease, text: editor.text ?? "", range: editor.selectedRange,
            readingAnchor: editor.readingAnchor
        )
    }

    // 未聚焦的长稿换树只交还阅读位置。等新输入区装入草稿后再核对，不能请求焦点或写回选区。
    func restoreReadingPosition(_ selection: ComposerLayoutSelection, store: SessionStore) {
        guard let anchor = selection.readingAnchor else { return }
        DispatchQueue.main.async { [weak self, weak store] in
            guard let editor = self?.activeTextView, !editor.isFirstResponder, !editor.hasMarkedText,
                  editor.canRestoreViewport, store?.isSelectionLeaseCurrent(selection.lease) == true,
                  let text = editor.text, text.utf16.elementsEqual(selection.text.utf16) else { return }
            editor.layoutIfNeeded()
            editor.restoreViewport(readingAnchor: anchor)
        }
    }

    /// 恢复面板时用来找当前窗口的呈现链。
    var hostWindow: UIWindow? {
        textView?.window
    }

    func snapshotForSubmit() -> ComposerTextSubmitSnapshot? {
        guard let textView = activeTextView else {
            return nil
        }
        return ComposerTextSubmitSnapshot(
            text: textView.text ?? "",
            isComposing: textView.hasMarkedText
        )
    }

    func hasNonWhitespaceTextForSubmit() -> Bool {
        guard let text = activeTextView?.text else {
            return false
        }
        return text.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.inverted) != nil
    }

    func finalSnapshotForSubmit() -> ComposerTextSubmitSnapshot? {
        guard let textView = activeTextView else {
            return nil
        }
        // 最终发送采用“单击即确认”的策略：先让输入法提交 marked text，再读取
        // UITextView 的权威文本，避免 SwiftUI 草稿仍停留在上一次已确认内容。
        commitMarkedTextIfNeeded(in: textView)
        return ComposerTextSubmitSnapshot(
            text: textView.text ?? "",
            isComposing: textView.hasMarkedText
        )
    }

    func resignFirstResponder() {
        activeTextView?.resignFirstResponder()
    }

    func resetTextAfterSubmit(to text: String, keepingFocus: Bool) {
        guard let textView = activeTextView else { return }
        textView.text = text
        textView.selectedRange = NSRange(location: (text as NSString).length, length: 0)
        if !keepingFocus { textView.resignFirstResponder() }
    }

    func prepareForRemoval(text: String) {
        guard let textView = activeTextView else { return }
        // 先退休旧编辑器，再清空/失焦。iPhone 发送后会立即替换整个输入卡片，
        // 输入法和 TextKit 仍可能补发 delegate 回调；这些回调不得把已发送文本写回草稿。
        textView.retireFromComposer()
        textView.text = text
        textView.selectedRange = NSRange(location: (text as NSString).length, length: 0)
        textView.resignFirstResponder()
    }

    func replaceText(in range: NSRange, with replacement: String) -> String? {
        guard let textView = activeTextView else {
            return nil
        }
        // Skill 自动补全会直接改写 TextKit；先结束旧的组合态，防止替换后
        // markedTextRange 残留，造成按钮状态与最终提交快照分叉。
        commitMarkedTextIfNeeded(in: textView)
        guard range.location >= 0,
              NSMaxRange(range) <= ((textView.text ?? "") as NSString).length
        else {
            return nil
        }
        textView.textStorage.replaceCharacters(in: range, with: replacement)
        textView.selectedRange = NSRange(location: range.location + (replacement as NSString).length, length: 0)
        textView.delegate?.textViewDidChange?(textView)
        return textView.text
    }

    private func commitMarkedTextIfNeeded(in textView: CommandSubmitTextView) {
        guard textView.hasMarkedText else {
            return
        }
        textView.unmarkText()
    }
}

enum ComposerFocusRequestPolicy {
    static func requestToConsume(pending: UUID?, lastHandled: UUID?) -> UUID? {
        guard let pending, pending != lastHandled else {
            return nil
        }
        return pending
    }

    static func pendingRequest(afterConsuming consumed: UUID, current: UUID?) -> UUID? {
        // becomeFirstResponder 异步执行期间可能来了一个更新的请求，旧回调不能把新 token 一起清掉。
        current == consumed ? nil : current
    }
}

struct ComposerTextView: UIViewRepresentable {
    @Binding var text: String
    let submitBridge: ComposerTextSubmitBridge
    let font: UIFont
    let textColor: UIColor
    let tintColor: UIColor
    let externalTextRevision: Int
    var contentRevision: UInt64 = 0
    @Binding var focusRequestID: UUID?
    let minHeight: CGFloat
    let maxHeight: CGFloat
    var textContainerInset: UIEdgeInsets = .zero
    let onSubmit: () -> Bool
    let onContentHeightChange: (CGFloat) -> Void
    let onCompositionStateChange: (Bool) -> Void
    let onVoiceShortcutPressChanged: (Bool) -> Void
    let skillAutocompleteActive: Bool
    let onSkillQueryChange: (ComposerSkillQuery?) -> Void
    let onSkillAutocompleteMove: (Int) -> Void
    let onSkillAutocompleteCommit: () -> Void
    let onSkillAutocompleteDismiss: () -> Void
    /// 只报告从空白到可见文字的用户输入，包含输入法尚未上屏的组词。
    var onFirstVisibleInput: (() -> Void)? = nil
    /// ⌘V 或长按「粘贴」时将纯图片作为附件交给输入框。未提供回调时沿用系统粘贴行为。
    var onPasteImages: (([Data]) -> Void)? = nil
    var onEditingStateChange: ((Bool) -> Void)? = nil

    func makeUIView(context: Context) -> CommandSubmitTextView {
        let textView = CommandSubmitTextView()
        textView.onRetireFromComposer = { [weak coordinator = context.coordinator] in
            coordinator?.retireFromComposer()
        }
        textView.text = text
        context.coordinator.lastSyncedText = text
        context.coordinator.lastAppliedExternalRevision = externalTextRevision
        submitBridge.attach(textView)
        textView.onCommandSubmit = onSubmit
        textView.onContentLayoutChanged = { textView in
            context.coordinator.reportContentHeight(for: textView, widthChanged: true)
        }
        textView.onVoiceShortcutPressChanged = onVoiceShortcutPressChanged
        textView.isSkillAutocompleteActive = skillAutocompleteActive
        textView.onSkillAutocompleteMove = onSkillAutocompleteMove
        textView.onSkillAutocompleteCommit = onSkillAutocompleteCommit
        textView.onSkillAutocompleteDismiss = onSkillAutocompleteDismiss
        textView.onPasteImages = onPasteImages
        textView.backgroundColor = .clear
        textView.font = font
        textView.textColor = textColor
        textView.tintColor = tintColor
        textView.isScrollEnabled = true
        textView.alwaysBounceVertical = false
        textView.showsVerticalScrollIndicator = true
        textView.textContainerInset = textContainerInset
        textView.textContainer.lineFragmentPadding = 0
        textView.keyboardDismissMode = .interactive
        textView.smartDashesType = .no
        textView.smartQuotesType = .no
        textView.smartInsertDeleteType = .no
        textView.autocorrectionType = .no
        textView.spellCheckingType = .no
        textView.accessibilityLabel = L10n.text("ui.enter_tasks_or_follow_up_instructions")
        // 真机端到端验收需要稳定定位真实输入控件；identifier 只服务可访问性与 UI 测试，
        // 不改变 UITextView 的焦点、提交或草稿同步语义。
        textView.accessibilityIdentifier = "composer.textInput"
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        consumeFocusRequestIfNeeded(for: textView, coordinator: context.coordinator)
        // 初始属性配置可能触发 TextKit 内部回调；最后再接入 delegate，避免把创建阶段
        // 误判成用户输入并反向发布 SwiftUI Binding。
        textView.delegate = context.coordinator
        return textView
    }

    func updateUIView(_ uiView: CommandSubmitTextView, context: Context) {
        synchronize(uiView, coordinator: context.coordinator)
    }

    func synchronize(_ uiView: CommandSubmitTextView, coordinator: Coordinator) {
        // 换树后第一轮快速输入时，SwiftUI 可能晚一帧送达旧草稿。回写它既会倒退正文，
        // 也会在同步保护期间吞掉紧跟着的键入。新修订仍可正常清空、恢复或追加文本。
        guard contentRevision >= submitBridge.latestInputRevision else { return }
        // updateUIView 本身运行在 SwiftUI 的视图更新事务中。整段同步都标记为系统驱动，
        // 即使某个 UIKit setter 同步触发 delegate，也不能在同一事务里反向修改 Binding。
        coordinator.performSwiftUISynchronization {
            coordinator.parent = self
            uiView.onRetireFromComposer = { [weak coordinator] in
                coordinator?.retireFromComposer()
            }
            submitBridge.attach(uiView)
            uiView.onCommandSubmit = onSubmit
            uiView.onPasteImages = onPasteImages
            uiView.onContentLayoutChanged = { textView in
                coordinator.reportContentHeight(for: textView, widthChanged: true)
            }
            uiView.onVoiceShortcutPressChanged = onVoiceShortcutPressChanged
            uiView.isSkillAutocompleteActive = skillAutocompleteActive
            uiView.onSkillAutocompleteMove = onSkillAutocompleteMove
            uiView.onSkillAutocompleteCommit = onSkillAutocompleteCommit
            uiView.onSkillAutocompleteDismiss = onSkillAutocompleteDismiss
            consumeFocusRequestIfNeeded(for: uiView, coordinator: coordinator)
            coordinator.updateCompositionState(uiView.hasMarkedText)
            let shouldForceExternalTextSync = coordinator.lastAppliedExternalRevision != externalTextRevision

            // 字体/颜色只在真正变化时赋值：UITextView 的 font setter 会让 TextKit 对整段文本重新排版，
            // 打字时（尤其是中文 marked text 合成期间）每次按键都重设会打断输入法合成并造成可感知卡顿。
            var needsContentHeightReport = false
            if uiView.font != font {
                uiView.font = font
                needsContentHeightReport = true
            }
            if uiView.textColor != textColor {
                uiView.textColor = textColor
            }
            if uiView.tintColor != tintColor {
                uiView.tintColor = tintColor
            }
            if uiView.textContainerInset != textContainerInset {
                uiView.textContainerInset = textContainerInset
                needsContentHeightReport = true
            }

            if uiView.hasMarkedText, coordinator.lastSyncedText == text, !shouldForceExternalTextSync {
                // 中文/日文等输入法会先把拼音或假名放在 marked text 中。此时外层草稿仍是
                // 上一次已确认文本，不能把 SwiftUI 状态回灌到 UITextView，否则首个字母会被提交成正文。
                if needsContentHeightReport {
                    coordinator.reportContentHeight(for: uiView)
                }
                return
            }

            guard coordinator.lastSyncedText != text || shouldForceExternalTextSync else {
                if needsContentHeightReport {
                    coordinator.reportContentHeight(for: uiView)
                }
                return
            }

            // 外部清空/恢复草稿时才同步 UIKit 文本；用户正常输入由 delegate 单向写回，
            // 避免中文 marked text 和光标位置在 SwiftUI 重算时被反复重置。
            let previousText = uiView.text ?? ""
            // 提交桥已同步清空过编辑器。此时只推进修订，避免再触发一轮 TextKit 排版和选区通知。
            // 输入法组词仍需显式收敛；规范等价但 UTF-16 不同的外部文本也要真正替换。
            if uiView.hasMarkedText || !previousText.utf16.elementsEqual(text.utf16) {
                let selectedRange = uiView.selectedRange
                uiView.text = text
                uiView.selectedRange = TextSelectionPolicy.rangeAfterExternalTextSync(
                    previousText: previousText,
                    nextText: text,
                    previousRange: selectedRange
                )
            }
            coordinator.lastSyncedText = text
            coordinator.resetVisibleInput(text)
            coordinator.lastAppliedExternalRevision = externalTextRevision
            coordinator.updateCompositionState(false)
            coordinator.reportContentHeight(for: uiView)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    private func consumeFocusRequestIfNeeded(
        for textView: CommandSubmitTextView,
        coordinator: Coordinator
    ) {
        guard let requestID = ComposerFocusRequestPolicy.requestToConsume(
            pending: focusRequestID,
            lastHandled: coordinator.lastHandledFocusRequestID
        ) else {
            return
        }
        coordinator.lastHandledFocusRequestID = requestID
        let requestBinding = _focusRequestID
        let selection = submitBridge.pendingLayoutSelection
        submitBridge.pendingLayoutSelection = nil
        DispatchQueue.main.async { [weak textView, weak coordinator] in
            // 此时新树已经同步完草稿。旧回调不能抢走更新的请求、外部改稿或用户自己点选的位置。
            guard requestBinding.wrappedValue == requestID else { return }
            if let textView, !textView.isFirstResponder, !textView.isRetiredFromComposer {
                if let selection, selection.requestID == requestID {
                    selection.restore(in: textView, revision: coordinator?.lastAppliedExternalRevision, requestFocus: true)
                }
                if !textView.isFirstResponder { textView.becomeFirstResponder() }
            }
            // token 属于父 View，是跨 UIView 重建的一次性事实；消费后立即清空。
            // 即使当前 UITextView 已在转场中销毁，也不能把旧请求留给下一个实例。
            requestBinding.wrappedValue = ComposerFocusRequestPolicy.pendingRequest(
                afterConsuming: requestID,
                current: requestBinding.wrappedValue
            )
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: ComposerTextView
        var lastSyncedText = ""
        var lastAppliedExternalRevision = 0
        var lastHandledFocusRequestID: UUID?
        private(set) var isSynchronizingFromSwiftUI = false
        private var lastReportedContentHeight: CGFloat = 0
        private var pendingContentHeight: CGFloat?
        private var isContentHeightReportScheduled = false
        private var isComposingText = false
        private var pendingCompositionState: Bool?
        private var isCompositionStateReportScheduled = false
        private var lastSkillQuery: ComposerSkillQuery?
        private weak var pendingSkillEditor: UITextView?
        private var isSkillQueryReportScheduled = false
        private var isRetiredFromComposer = false
        private var hasVisibleInput = false

        init(_ parent: ComposerTextView) {
            self.parent = parent
            super.init()
            resetVisibleInput(parent.text)
        }

        func resetVisibleInput(_ text: String) {
            hasVisibleInput = text.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.inverted) != nil
        }

        private func observeInput(_ text: String) {
            guard let notify = parent.onFirstVisibleInput else { return }
            let wasVisible = hasVisibleInput
            resetVisibleInput(text)
            if !wasVisible && hasVisibleInput { notify() }
        }

        func performSwiftUISynchronization(_ updates: () -> Void) {
            let wasAlreadySynchronizing = isSynchronizingFromSwiftUI
            isSynchronizingFromSwiftUI = true
            defer {
                // 保留外层保护状态，让未来嵌套同步也不会提前开放 delegate 回写。
                isSynchronizingFromSwiftUI = wasAlreadySynchronizing
            }
            updates()
        }

        func textViewDidChange(_ textView: UITextView) {
            guard !isRetiredFromComposer,
                  !isSynchronizingFromSwiftUI,
                  (textView as? CommandSubmitTextView)?.isRetiredFromComposer != true
            else {
                return
            }
            let currentText = textView.text ?? ""
            observeInput(currentText)
            let hasMarkedText = textView.hasMarkedText
            updateCompositionState(hasMarkedText)
            if !hasMarkedText {
                syncCommittedTextIfNeeded(currentText, force: false)
            }
            updateSkillQuery(for: textView)
            reportContentHeight(for: textView)
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard !isRetiredFromComposer,
                  !isSynchronizingFromSwiftUI,
                  (textView as? CommandSubmitTextView)?.isRetiredFromComposer != true
            else {
                return
            }
            let hasMarkedText = textView.hasMarkedText
            updateCompositionState(hasMarkedText)
            if hasMarkedText {
                if !hasVisibleInput { observeInput(textView.text ?? "") }
            } else {
                // 部分输入法结束 marked text 时只触发 selection 变化；这里补一次收敛。
                let currentText = textView.text ?? ""
                if parent.onFirstVisibleInput != nil, currentText != lastSyncedText || currentText.isEmpty {
                    observeInput(currentText)
                }
                syncCommittedTextIfNeeded(currentText, force: false)
            }
            updateSkillQuery(for: textView)
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            guard !isRetiredFromComposer, !isSynchronizingFromSwiftUI else { return }
            parent.onEditingStateChange?(true)
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            guard !isRetiredFromComposer,
                  !isSynchronizingFromSwiftUI,
                  (textView as? CommandSubmitTextView)?.isRetiredFromComposer != true
            else {
                return
            }
            updateCompositionState(false)
            // 失焦是最后兜底边界，保证 UIKit 文本不会滞留在旧 draft 之外。
            syncCommittedTextIfNeeded(textView.text ?? "", force: true)
            updateSkillQuery(for: nil)
            parent.onEditingStateChange?(false)
        }

        func updateCompositionState(_ isComposing: Bool) {
            guard !isRetiredFromComposer else {
                return
            }
            guard isComposingText != isComposing else {
                return
            }
            isComposingText = isComposing
            pendingCompositionState = isComposing
            guard !isCompositionStateReportScheduled else {
                return
            }
            isCompositionStateReportScheduled = true
            // updateUIView 也会检查 marked text；状态回写放到下一拍，避免在 SwiftUI 更新周期内直接改 @State。
            DispatchQueue.main.async { [weak self] in
                guard let self else {
                    return
                }
                self.isCompositionStateReportScheduled = false
                guard !self.isRetiredFromComposer else {
                    return
                }
                guard let isComposing = self.pendingCompositionState else {
                    return
                }
                self.pendingCompositionState = nil
                self.parent.onCompositionStateChange(isComposing)
            }
        }

        func reportContentHeight(for textView: UITextView, widthChanged: Bool = false) {
            guard !isRetiredFromComposer,
                  (textView as? CommandSubmitTextView)?.isRetiredFromComposer != true
            else {
                return
            }
            let height = visibleContentHeight(for: textView, widthChanged: widthChanged)
            guard abs(lastReportedContentHeight - height) > 0.5 else {
                // 快速拖动分屏可能在同一轮布局里恢复原高度，取消排队中的过期测量。
                pendingContentHeight = nil
                return
            }
            pendingContentHeight = height
            guard !isContentHeightReportScheduled else {
                return
            }
            isContentHeightReportScheduled = true
            // UIKit 布局回调可能发生在 SwiftUI 更新周期里，异步并合并回写可避免
            // 长语音草稿编辑时 size/状态更新形成一串主线程抖动。
            DispatchQueue.main.async { [weak self] in
                guard let self else {
                    return
                }
                self.isContentHeightReportScheduled = false
                guard !self.isRetiredFromComposer else {
                    return
                }
                guard let height = self.pendingContentHeight else {
                    return
                }
                self.pendingContentHeight = nil
                guard abs(self.lastReportedContentHeight - height) > 0.5 else {
                    return
                }
                self.lastReportedContentHeight = height
                self.parent.onContentHeightChange(height)
            }
        }

        private func syncCommittedTextIfNeeded(_ currentText: String, force: Bool) {
            guard force || currentText != lastSyncedText || currentText != parent.text else {
                return
            }
            lastSyncedText = currentText
            if parent.text != currentText {
                parent.text = currentText
            }
        }

        private func updateSkillQuery(for textView: UITextView?) {
            pendingSkillEditor = textView
            guard !isSkillQueryReportScheduled else { return }
            isSkillQueryReportScheduled = true
            // 一次键入常有选区和正文两次回调。等两者稳定后才扫描一次，失焦和组词期间清空候选。
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isRetiredFromComposer else { return }
                self.isSkillQueryReportScheduled = false
                let editor = self.pendingSkillEditor
                self.pendingSkillEditor = nil
                let query = editor.flatMap { view -> ComposerSkillQuery? in
                    guard !view.hasMarkedText else { return nil }
                    return ComposerSkillQuery.match(text: view.text ?? "", selectedRange: view.selectedRange)
                }
                guard query != self.lastSkillQuery else { return }
                self.lastSkillQuery = query
                self.parent.onSkillQueryChange(query)
            }
        }

        func retireFromComposer() {
            isRetiredFromComposer = true
            pendingContentHeight = nil
            pendingCompositionState = nil
            lastSkillQuery = nil
            pendingSkillEditor = nil
        }

        private func visibleContentHeight(for textView: UITextView, widthChanged: Bool) -> CGFloat {
            // 转屏布局时 contentSize 可能仍是上一方向的高度，即使宽度已经更新。
            // 只在宽度变化时按当前宽度重测，逐字输入仍直接读取 TextKit 的测量值。
            let contentHeight = ceil(textView.contentSize.height)
            if !widthChanged, contentHeight > 0 {
                return clampedVisibleHeight(contentHeight)
            }
            let width = max(textView.bounds.width, 1)
            let fittingSize = CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
            return clampedVisibleHeight(ceil(textView.sizeThatFits(fittingSize).height))
        }

        private func clampedVisibleHeight(_ height: CGFloat) -> CGFloat {
            min(max(height, parent.minHeight), parent.maxHeight)
        }
    }
}

extension UITextView {
    var hasMarkedText: Bool {
        markedTextRange != nil
    }
}

@MainActor
protocol ComposerImagePasteboard {
    var hasImages: Bool { get }
    var hasStrings: Bool { get }
    var images: [UIImage]? { get }
}

extension UIPasteboard: ComposerImagePasteboard {}

final class CommandSubmitTextView: UITextView {
    var onCommandSubmit: (() -> Bool)?
    var onContentLayoutChanged: ((CommandSubmitTextView) -> Void)?
    var onVoiceShortcutPressChanged: ((Bool) -> Void)?
    var onSkillAutocompleteMove: ((Int) -> Void)?
    var onSkillAutocompleteCommit: (() -> Void)?
    var onSkillAutocompleteDismiss: (() -> Void)?
    var onPasteImages: (([Data]) -> Void)?
    var pasteboardProvider: () -> any ComposerImagePasteboard = { UIPasteboard.general }
    var onRetireFromComposer: (() -> Void)?
    var isSkillAutocompleteActive = false
    private(set) var isRetiredFromComposer = false
    private var isVoiceShortcutPressed = false
    private var lastReportedLayoutSize: CGSize = .zero
    private struct Viewport {
        let selection: NSRange
        let readingAnchor: ComposerReadingAnchor?
        let wasEditing: Bool
    }

    private var viewportBeforeResize: Viewport?
    private var lastReadingAnchor: ComposerReadingAnchor?
    private var handoffReading: (selection: NSRange, length: Int, beganAt: TimeInterval)?

    fileprivate func rememberReadingAfterHandoff() {
        handoffReading = (selectedRange, textStorage.length, ProcessInfo.processInfo.systemUptime)
    }

    // 键盘在新编辑器接管后还可能异步请求把原选区滚到屏幕内。用户仍在同一段落
    // 回看时才忽略这种请求，实际拖动、改选区、输入和其他目标的滚动照常进行。
    override func setContentOffset(_ contentOffset: CGPoint, animated: Bool) {
        if animated, contentOffset != self.contentOffset, let handoffReading {
            if ProcessInfo.processInfo.systemUptime - handoffReading.beganAt <= ComposerLayoutHandoff.restoreWindow,
               handoffReading.selection == selectedRange, handoffReading.length == textStorage.length,
               !hasMarkedText, let caret = editableCaret, let lastReadingAnchor,
               readingAnchor == lastReadingAnchor,
               CGRect(origin: contentOffset, size: bounds.size).intersects(caretRect(for: caret)) {
                return
            }
            self.handoffReading = nil
        }
        super.setContentOffset(contentOffset, animated: animated)
    }

    override var frame: CGRect {
        willSet { captureViewportBeforeResize(to: newValue.size) }
    }

    override var bounds: CGRect {
        willSet { captureViewportBeforeResize(to: newValue.size) }
    }

    fileprivate var canRestoreViewport: Bool {
        !isRetiredFromComposer && !isTracking && !isDragging && !isDecelerating
    }

    private var editableCaret: UITextPosition? {
        guard isFirstResponder, canRestoreViewport else { return nil }
        return selectedTextRange?.end
    }

    // 换树和原地变宽都可能使 UIKit 重置视口。翻阅草稿时记住顶部字符，不跳回选区。
    fileprivate var readingAnchor: ComposerReadingAnchor? {
        let visible = bounds.inset(by: adjustedContentInset)
        guard !visible.isEmpty else { return nil }
        if isFirstResponder {
            guard let caret = selectedTextRange?.end, !visible.intersects(caretRect(for: caret)) else { return nil }
        }
        // 连续缩放时复用同一字符。每帧改取折行后的行首会逐行倒退。
        // 用户另行滚动后，这个字符相对视口的位置已变，应重新取样。
        if let lastReadingAnchor,
           let top = position(from: beginningOfDocument, offset: lastReadingAnchor.location),
           abs(caretRect(for: top).minY - visible.minY - lastReadingAnchor.distanceFromTop) < 1 {
            return lastReadingAnchor
        }
        let point = CGPoint(x: visible.minX + textContainerInset.left, y: visible.minY + 1)
        guard let top = closestPosition(to: point) else { return nil }
        return ComposerReadingAnchor(
            location: offset(from: beginningOfDocument, to: top),
            distanceFromTop: caretRect(for: top).minY - visible.minY
        )
    }

    fileprivate func restoreViewport(readingAnchor: ComposerReadingAnchor?) {
        let visible = bounds.inset(by: adjustedContentInset)
        lastReadingAnchor = readingAnchor
        if let readingAnchor, let top = position(from: beginningOfDocument, offset: readingAnchor.location) {
            if isScrollAnimating { stopScrollingAndZooming() }
            let target = caretRect(for: top).minY - readingAnchor.distanceFromTop - adjustedContentInset.top
            let bottom = contentSize.height - bounds.height + adjustedContentInset.bottom
            contentOffset.y = max(-adjustedContentInset.top, min(bottom, target))
        } else if let caret = editableCaret {
            let rect = caretRect(for: caret)
            if rect.maxY > visible.maxY {
                contentOffset.y += rect.maxY - visible.maxY
            } else if rect.minY < visible.minY {
                contentOffset.y -= visible.minY - rect.minY
            }
        }
    }

    // 手动翻阅时保留正在阅读的段落，其余情况跟随原本可见的选区末端。
    // 组词时也只滚动视口，不改候选文本、选区或焦点。
    private func captureViewportBeforeResize(to size: CGSize) {
        let changesWidth = abs(size.width - bounds.width) > 0.5
        // iPad 键盘升高也会单独压缩编辑区。只在缩小时交接视口，逐行增高仍由 UIKit 跟随输入。
        let shrinksEditor = size.height < bounds.height - 0.5 && isFirstResponder
            && traitCollection.userInterfaceIdiom == .pad
        guard changesWidth || shrinksEditor, bounds.width > 0,
              abs(bounds.width - lastReportedLayoutSize.width) <= 0.5,
              abs(bounds.height - lastReportedLayoutSize.height) <= 0.5 else { return }
        viewportBeforeResize = nil
        guard canRestoreViewport, !bounds.isEmpty else { return }
        // iPad 收起键盘后仍能在展开的输入区翻阅长稿。此时仅保存视口，不恢复焦点。
        if !isFirstResponder {
            guard traitCollection.userInterfaceIdiom == .pad, window != nil,
                  contentSize.height > bounds.height else { return }
        }
        viewportBeforeResize = Viewport(
            selection: selectedRange, readingAnchor: readingAnchor, wasEditing: isFirstResponder
        )
    }

    func retireFromComposer() {
        guard !isRetiredFromComposer else { return }
        isRetiredFromComposer = true
        onRetireFromComposer?()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let widthChanged = abs(bounds.width - lastReportedLayoutSize.width) > 0.5
        lastReportedLayoutSize = bounds.size
        guard widthChanged || viewportBeforeResize != nil else { return }
        let viewport = viewportBeforeResize
        viewportBeforeResize = nil
        if let viewport, viewport.selection == selectedRange,
           viewport.wasEditing == isFirstResponder, canRestoreViewport {
            restoreViewport(readingAnchor: viewport.readingAnchor)
            if viewport.wasEditing, let anchor = viewport.readingAnchor {
                if !widthChanged {
                    // 键盘动画结束时，系统可能再次请求显示原光标。沿用换树时的选区和段落校验，
                    // 用户已移动光标、滚动或继续输入时不再拦截。
                    rememberReadingAfterHandoff()
                }
                // 系统在窗口过渡结束时可能才开始把文末光标滚回视野。
                // 仅在本轮重排且选区、阅读位置和编辑状态仍一致时制止这次自动滚动。
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isScrollAnimating, self.editableCaret != nil,
                          self.selectedRange == viewport.selection, self.lastReadingAnchor == anchor else { return }
                    self.restoreViewport(readingAnchor: anchor)
                }
            }
        }
        if widthChanged {
            onContentLayoutChanged?(self)
        }
    }

    override var keyCommands: [UIKeyCommand]? {
        let submit = UIKeyCommand(
            title: L10n.text("ui.send"),
            action: #selector(handleCommandReturn),
            input: "\r",
            modifierFlags: .command,
            discoverabilityTitle: L10n.text("ui.send")
        )
        return (super.keyCommands ?? []) + [
            submit,
            UIKeyCommand(input: UIKeyCommand.inputUpArrow, modifierFlags: [], action: #selector(selectPreviousSkill)),
            UIKeyCommand(input: UIKeyCommand.inputDownArrow, modifierFlags: [], action: #selector(selectNextSkill)),
            UIKeyCommand(input: "\r", modifierFlags: [], action: #selector(commitSkillAutocomplete)),
            UIKeyCommand(input: "\t", modifierFlags: [], action: #selector(commitSkillAutocomplete)),
            UIKeyCommand(input: "\u{1B}", modifierFlags: [], action: #selector(dismissSkillAutocomplete))
        ]
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        switch action {
        case #selector(paste(_:)) where onPasteImages != nil && pasteboardProvider().hasImages:
            return true
        case #selector(selectPreviousSkill),
             #selector(selectNextSkill),
             #selector(commitSkillAutocomplete),
             #selector(dismissSkillAutocomplete):
            return isSkillAutocompleteActive
        default:
            return super.canPerformAction(action, withSender: sender)
        }
    }

    /// 只有图片、没有文字时才当作图片附件；同时带文字（例如从网页复制）仍按文字粘贴。
    /// 这是用户主动的粘贴动作，读取剪贴板不会触发系统授权提示。
    override func paste(_ sender: Any?) {
        let pasteboard = pasteboardProvider()
        guard let onPasteImages, pasteboard.hasImages, !pasteboard.hasStrings else {
            super.paste(sender)
            return
        }
        let images = (pasteboard.images ?? []).compactMap { $0.pngData() }
        guard !images.isEmpty else {
            super.paste(sender)
            return
        }
        onPasteImages(images)
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if containsVoiceShortcutPress(presses) {
            guard !isVoiceShortcutPressed else {
                return
            }
            isVoiceShortcutPressed = true
            onVoiceShortcutPressChanged?(true)
            return
        }
        super.pressesBegan(presses, with: event)
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if containsVoiceShortcutPress(presses) {
            finishVoiceShortcutPress()
            return
        }
        super.pressesEnded(presses, with: event)
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if containsVoiceShortcutPress(presses) {
            finishVoiceShortcutPress()
            return
        }
        super.pressesCancelled(presses, with: event)
    }

    @objc private func handleCommandReturn() {
        // 普通回车仍由 UITextView 插入换行；只有 Command + Return 走发送。
        _ = onCommandSubmit?()
    }

    @objc private func selectPreviousSkill() {
        onSkillAutocompleteMove?(-1)
    }

    @objc private func selectNextSkill() {
        onSkillAutocompleteMove?(1)
    }

    @objc private func commitSkillAutocomplete() {
        onSkillAutocompleteCommit?()
    }

    @objc private func dismissSkillAutocomplete() {
        onSkillAutocompleteDismiss?()
    }

    private func finishVoiceShortcutPress() {
        guard isVoiceShortcutPressed else {
            return
        }
        isVoiceShortcutPressed = false
        onVoiceShortcutPressChanged?(false)
    }

    private func containsVoiceShortcutPress(_ presses: Set<UIPress>) -> Bool {
        presses.contains { press in
            Self.isVoiceShortcutKey(press.key)
        }
    }

    private static func isVoiceShortcutKey(_ key: UIKey?) -> Bool {
        guard let key else {
            return false
        }
        switch key.keyCode {
        case .keyboardLANG1, .keyboardLANG2, .keyboardLANG3, .keyboardLANG4, .keyboardLANG5,
             .keyboardLANG6, .keyboardLANG7, .keyboardLANG8, .keyboardLANG9:
            // UIKit 没有公开 Fn/Globe 的专用 keyCode；部分硬件键盘会把输入法切换键上报为 LANG1...LANG9。
            return key.charactersIgnoringModifiers.isEmpty
        default:
            return false
        }
    }
}
