import Darwin
import SwiftUI
import UIKit

struct MessageTextActions {
    var copyText: String
    var retry: (() -> Void)?
    var stop: (() -> Void)?
    var menuPresentationChanged: ((Bool) -> Void)?
}

private struct MessageTextActionsKey: EnvironmentKey {
    static let defaultValue: MessageTextActions? = nil
}

extension EnvironmentValues {
    var messageTextActions: MessageTextActions? {
        get { self[MessageTextActionsKey.self] }
        set { self[MessageTextActionsKey.self] = newValue }
    }
}

struct MessageSelectableText: UIViewRepresentable {
    @Environment(\.messageTextActions) private var actions
    @Environment(\.openURL) private var openURL
    let content: MessageTextContent
    let style: MessageTextStyle
    var fillsWidth = true

    func makeUIView(context: Context) -> MessageTextView {
        MessageTextView()
    }

    func updateUIView(_ textView: MessageTextView, context: Context) {
        textView.messageActions = actions
        textView.openLink = { openURL($0) }
        textView.apply(content: content, style: style)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: MessageTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        return uiView.measuredSize(width: width, fillsWidth: fillsWidth)
    }
}

enum MessageTextSelectionPolicy {
    static func preservedRange(_ range: NSRange, previous: String, updated: String) -> NSRange? {
        let previousText = previous as NSString
        let updatedText = updated as NSString
        let end = NSMaxRange(range)
        guard range.location != NSNotFound, range.length > 0,
              end <= previousText.length, end <= updatedText.length,
              previousText.substring(to: end) == updatedText.substring(to: end) else { return nil }
        return range
    }

    static func copyText(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{fffc}\n", with: "")
            .replacingOccurrences(of: "\u{fffc}", with: "")
    }
}

final class InlineCodeLayoutManager: NSLayoutManager {
    func inlineCodeBackgroundRects(forGlyphRange glyphsToShow: NSRange, at origin: CGPoint) -> [(rect: CGRect, color: UIColor)] {
        guard let storage = textStorage,
              let container = textContainers.first,
              glyphsToShow.length > 0 else { return [] }
        let charRange = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        guard charRange.length > 0 else { return [] }

        var results: [(CGRect, UIColor)] = []
        storage.enumerateAttribute(.mimiInlineCodeBackground, in: charRange, options: []) { value, range, _ in
            guard let color = value as? UIColor else { return }
            let runGlyphRange = self.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            guard runGlyphRange.length > 0 else { return }
            let codeFont = storage.attribute(.font, at: range.location, effectiveRange: nil) as? UIFont

            self.enumerateLineFragments(forGlyphRange: runGlyphRange) { lineRect, usedRect, _, lineGlyphRange, _ in
                let clipped = NSIntersectionRange(runGlyphRange, lineGlyphRange)
                guard clipped.length > 0 else { return }
                let glyphRect = self.boundingRect(forGlyphRange: clipped, in: container)
                // TextKit 对带 headIndent 的列表续行会把 glyphRect.minX 拉回 0；
                // 用该行首字形实际位置与行内可见区域求交，仅包裹真正的文字宽度。
                let startX = lineRect.minX + self.location(forGlyphAt: clipped.location).x
                let minX = max(glyphRect.minX, startX, usedRect.minX)
                let maxX = min(glyphRect.maxX, usedRect.maxX)
                guard maxX > minX else { return }

                let horizontalPadding: CGFloat = 2
                let clampedX = max(origin.x, origin.x + minX - horizontalPadding)
                let rightEdge = min(origin.x + lineRect.maxX, origin.x + maxX + horizontalPadding)
                let pillHeight = codeFont.map { min(usedRect.height, ceil($0.lineHeight) + 1) } ?? usedRect.height
                // 混排行的正文和代码字号不同，用代码基线放置底纹，避免偏向标题顶部。
                let baseline = lineRect.minY + self.location(forGlyphAt: clipped.location).y
                let top = codeFont.map { baseline - $0.ascender - 0.5 } ?? usedRect.minY
                let pillRect = CGRect(
                    x: clampedX,
                    y: origin.y + max(usedRect.minY, min(top, usedRect.maxY - pillHeight)),
                    width: max(1, rightEdge - clampedX),
                    height: max(1, pillHeight)
                )
                results.append((pillRect, color))
            }
        }
        return results
    }

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: CGPoint) {
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
        for item in inlineCodeBackgroundRects(forGlyphRange: glyphsToShow, at: origin) {
            item.color.setFill()
            UIBezierPath(roundedRect: item.rect, cornerRadius: 4).fill()
        }
    }
}

final class MessageTextView: UITextView, UITextViewDelegate, UIEditMenuInteractionDelegate, UIGestureRecognizerDelegate {
    var messageActions: MessageTextActions?
    var openLink: ((URL) -> Void)?
    private(set) var isSelectingMessageText = false
    private var isMessageMenuPresented = false
    private var pendingSelection = false
    private var pressLocation = CGPoint.zero
    private var codeBlocks: [MessageTextDocument.CodeBlock] = []
    private var messageStyle: MessageTextStyle?
    private(set) var contentRevision: UInt = 0
    private var renderedContent: MessageTextContent?
    private var codeBackgrounds: [UIView] = []
    private var codeLabels: [UILabel] = []
    private var codeCopyButtons: [UIButton] = []
    private struct Measurement {
        let width: CGFloat
        let fillsWidth: Bool
        let containerSize: CGSize
        let size: CGSize
    }

    private var measurement: Measurement?
    // 表格的一屏可能有几十个原生文本视图。菜单和选区手势等实际使用时再安装。
    private lazy var messageMenu: UIEditMenuInteraction = {
        let menu = UIEditMenuInteraction(delegate: self)
        addInteraction(menu)
        return menu
    }()
    private lazy var messagePress = UILongPressGestureRecognizer(target: self, action: #selector(showMessageMenu(_:)))
    private lazy var linkTap = UITapGestureRecognizer(target: self, action: #selector(openTappedLink(_:)))
    private lazy var outsideTap: UITapGestureRecognizer = {
        let tap = UITapGestureRecognizer(target: self, action: #selector(dismissSelection))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        return tap
    }()

    #if DEBUG
    private(set) var provisionalAppendCountForTesting = 0
    private(set) var measurementCountForTesting = 0
    #endif

    init() {
        let storage = NSTextStorage()
        let layout = InlineCodeLayoutManager()
        let container = NSTextContainer(size: .zero)
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        super.init(frame: .zero, textContainer: container)
        backgroundColor = .clear
        isEditable = false
        isSelectable = false
        isScrollEnabled = false
        contentInsetAdjustmentBehavior = .never
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        textContainerInset = .zero
        textContainer.lineFragmentPadding = 0
        delegate = self
        addGestureRecognizer(messagePress)
        addGestureRecognizer(linkTap)
        linkTap.require(toFail: messagePress)
        accessibilityIdentifier = "conversation.message.text"
        accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: L10n.text("ui.copy")) { [weak self] _ in
                self?.copyMessage()
                return true
            },
            UIAccessibilityCustomAction(name: L10n.text("ui.select_text")) { [weak self] _ in
                self?.beginSelection()
                return true
            }
        ]
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func apply(content: MessageTextContent, style: MessageTextStyle) {
        // SwiftUI 会为尺寸探测和状态更新多次计算 body。正文与样式不变时，
        // 沿用当前 TextKit 文档，避免重复构建整段富文本、重设代码控件和触发布局。
        guard renderedContent != content || messageStyle != style else { return }
        contentRevision &+= 1
        if !appendProvisionalParagraph(content, style: style) {
            apply(content.document(style: style), style: style)
        }
        renderedContent = content
    }

    private func appendProvisionalParagraph(_ content: MessageTextContent, style: MessageTextStyle) -> Bool {
        guard !isSelectingMessageText, !isMessageMenuPresented, !pendingSelection, !isFirstResponder,
              messageStyle == style,
              case .provisionalStreamingParagraph(var previous) = renderedContent,
              case .provisionalStreamingParagraph(var updated) = content else { return false }

        // The exact prefix proves the byte offset even after a skipped UI
        // update. A joining grapheme must be formatted as part of the paragraph.
        let prefixByteCount = previous.utf8.count
        let isExactAppend = updated.withUTF8 { updatedBytes in
            previous.withUTF8 { previousBytes in
                guard !previousBytes.isEmpty, updatedBytes.count > previousBytes.count,
                      let oldBytes = previousBytes.baseAddress, let newBytes = updatedBytes.baseAddress else { return false }
                return memcmp(oldBytes, newBytes, previousBytes.count) == 0
            }
        }
        guard isExactAppend else { return false }
        let bytes = updated.utf8
        let suffixStart = bytes.index(bytes.startIndex, offsetBy: prefixByteCount)
        guard let boundary = suffixStart.samePosition(in: updated) else { return false }
        measurement = nil
        textStorage.append(style.unformattedMarkdownParagraph(String(updated[boundary...])))
        invalidateIntrinsicContentSize()
        setNeedsLayout()
        #if DEBUG
        provisionalAppendCountForTesting += 1
        #endif
        return true
    }

    func apply(_ updated: MessageTextDocument, style: MessageTextStyle) {
        measurement = nil
        renderedContent = nil
        if messageStyle != style {
            messageStyle = style
            tintColor = style.linkColor
            var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: style.linkColor]
            if style.markdown.underlinesLinks { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            linkTextAttributes = attributes
        }
        let preserved = isSelectingMessageText
            ? MessageTextSelectionPolicy.preservedRange(selectedRange, previous: textStorage.string, updated: updated.text.string)
            : nil
        let changed = !textStorage.isEqual(to: updated.text)
        codeBlocks = updated.codeBlocks
        if changed {
            // 流式追加继续使用同一个 TextKit 文档；已有选区只在其前面的文字未变时保留。
            if isSelectingMessageText && preserved == nil { dismissSelection() }
            attributedText = updated.text
            if let preserved { selectedRange = preserved }
            invalidateIntrinsicContentSize()
        }
        updateCodeControls()
        setNeedsLayout()
    }

    func measuredSize(width: CGFloat, fillsWidth: Bool) -> CGSize {
        // 同一轮预布局和显示经常提出相同宽度。只保留当前文档最近一次的实测值，
        // 短提问试排可能改变容器宽度，UIKit 重新排版后也要按实际容器校验。
        if let measurement, measurement.width == width, measurement.fillsWidth == fillsWidth,
           measurement.containerSize == textContainer.size {
            return measurement.size
        }
        #if DEBUG
        measurementCountForTesting += 1
        #endif
        let size = measureDocument(width: width, fillsWidth: fillsWidth)
        restoreDisplayWidth()
        measurement = Measurement(width: width, fillsWidth: fillsWidth, containerSize: textContainer.size, size: size)
        return size
    }

    private func measureDocument(width: CGFloat, fillsWidth: Bool) -> CGSize {
        let target = CGSize(width: width, height: .greatestFiniteMagnitude)
        if textContainer.size != target { textContainer.size = target }
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)
        if !fillsWidth, let balanced = balancedPromptSize(originalBounds: used) {
            return balanced
        }
        let endsInCode = codeBlocks.last?.range.upperBound == textStorage.length
        return CGSize(
            width: fillsWidth ? width : max(1, min(width, ceil(used.maxX))),
            height: max(1, ceil(used.maxY) + (endsInCode ? 10 : 0))
        )
    }

    /// 短提问只剩几个字另起一行时试排一次。只收窄气泡，不改原文、手动换行或选区。
    private func balancedPromptSize(originalBounds: CGRect) -> CGSize? {
        guard messageStyle?.markdown.role == .user,
              case .plain(let prompt)? = renderedContent,
              layoutManager.numberOfGlyphs > 0 else { return nil }

        var line = NSRange()
        let first = layoutManager.lineFragmentUsedRect(forGlyphAt: 0, effectiveRange: &line)
        let next = NSMaxRange(line)
        guard next < layoutManager.numberOfGlyphs else { return nil }
        let last = layoutManager.lineFragmentUsedRect(forGlyphAt: next, effectiveRange: &line)
        guard NSMaxRange(line) == layoutManager.numberOfGlyphs,
              last.width > 0, last.width * 3 < first.width,
              prompt.rangeOfCharacter(from: .newlines) == nil else { return nil }

        // 均分字形宽度，留半个字给标点和取整。长单词或混排导致增行时回退。
        let originalSize = textContainer.size
        let width = ceil((first.width + last.width) / 2 + first.height / 3)
        guard width < originalSize.width else { return nil }
        textContainer.size.width = width
        layoutManager.ensureLayout(for: textContainer)
        let balanced = layoutManager.usedRect(for: textContainer)
        if ceil(balanced.maxY) == ceil(originalBounds.maxY), balanced.maxX <= width {
            return CGSize(width: width, height: ceil(balanced.maxY))
        }
        textContainer.size = originalSize
        layoutManager.ensureLayout(for: textContainer)
        return nil
    }

    /// SwiftUI 可能在视图已落位后再试排更宽的尺寸，而不重新设置 frame。
    /// 试排结果只供父布局使用，屏幕上的字形和选区始终按当前可见宽度排列。
    private func restoreDisplayWidth() {
        let width = bounds.width - textContainerInset.left - textContainerInset.right
        guard width > 0, width.isFinite, textContainer.size.width != width else { return }
        textContainer.size.width = width
        layoutManager.ensureLayout(for: textContainer)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        restoreDisplayWidth()
        layoutCodeControls()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            updateMessageMenuPresentation(false)
            endSelection()
        }
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { endSelection() }
        return resigned
    }

    override func copy(_ sender: Any?) {
        guard selectedRange.length > 0, NSMaxRange(selectedRange) <= textStorage.length else { return }
        UIPasteboard.general.string = MessageTextSelectionPolicy.copyText((textStorage.string as NSString).substring(with: selectedRange))
    }

    @objc private func showMessageMenu(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began, textStorage.length > 0 else { return }
        window?.endEditing(true)
        pressLocation = gesture.location(in: self)
        messageMenu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: pressLocation))
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration, suggestedActions: [UIMenuElement]) -> UIMenu? {
        if isSelectingMessageText {
            return UIMenu(children: suggestedActions.isEmpty ? [UIAction(title: L10n.text("ui.copy")) { [weak self] _ in self?.copy(nil) }] : suggestedActions)
        }
        var items: [UIMenuElement] = [
            UIAction(title: L10n.text("ui.copy"), image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in self?.copyMessage() },
            UIAction(title: L10n.text("ui.select_text"), image: UIImage(systemName: "text.cursor")) { [weak self] _ in self?.pendingSelection = true }
        ]
        if let retry = messageActions?.retry {
            items.append(UIAction(title: L10n.text("ui.try_again"), image: UIImage(systemName: "arrow.clockwise")) { _ in retry() })
        }
        if let stop = messageActions?.stop {
            items.append(UIAction(title: L10n.text("ui.stop"), image: UIImage(systemName: "stop.circle"), attributes: .destructive) { _ in stop() })
        }
        return UIMenu(children: items)
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, willPresentMenuFor configuration: UIEditMenuConfiguration, animator: any UIEditMenuInteractionAnimating) {
        animator.addAnimations { [weak self] in
            guard let self else { return }
            self.updateMessageMenuPresentation(!self.isSelectingMessageText)
        }
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, willDismissMenuFor configuration: UIEditMenuConfiguration, animator: any UIEditMenuInteractionAnimating) {
        animator.addAnimations { [weak self] in
            self?.updateMessageMenuPresentation(false)
        }
        animator.addCompletion { [weak self] in
            guard let self, self.pendingSelection else { return }
            self.pendingSelection = false
            self.beginSelection()
        }
    }

    func beginSelection() {
        guard textStorage.length > 0 else { return }
        updateMessageMenuPresentation(false)
        // 只切换原生手势与选区，正文、字号、布局和视图身份始终不变。
        isSelectingMessageText = true
        isSelectable = true
        messagePress.isEnabled = false
        linkTap.isEnabled = false
        becomeFirstResponder()
        selectedRange = wordRange(at: pressLocation)
        var ancestor = superview
        while let view = ancestor {
            if view is UIScrollView {
                view.addGestureRecognizer(outsideTap)
                break
            }
            ancestor = view.superview
        }
        messageMenu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: pressLocation))
    }

    @objc private func dismissSelection() {
        resignFirstResponder()
        endSelection()
    }

    private func endSelection() {
        guard isSelectingMessageText else { return }
        isSelectingMessageText = false
        pendingSelection = false
        selectedRange = NSRange(location: 0, length: 0)
        isSelectable = false
        messagePress.isEnabled = true
        linkTap.isEnabled = true
        outsideTap.view?.removeGestureRecognizer(outsideTap)
        messageMenu.dismissMenu()
    }

    private func updateMessageMenuPresentation(_ presented: Bool) {
        guard isMessageMenuPresented != presented else { return }
        isMessageMenuPresented = presented
        messageActions?.menuPresentationChanged?(presented)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer === outsideTap else { return true }
        return touch.view?.isDescendant(of: self) != true
    }

    private func wordRange(at point: CGPoint) -> NSRange {
        let source = textStorage.string as NSString
        let index = min(layoutManager.characterIndex(for: point, in: textContainer, fractionOfDistanceBetweenInsertionPoints: nil), source.length - 1)
        var result = source.rangeOfComposedCharacterSequence(at: index)
        var nearestDistance = Int.max
        source.enumerateSubstrings(in: NSRange(location: 0, length: source.length), options: [.byWords, .substringNotRequired]) { _, range, _, stop in
            let distance = max(range.location - index, index - NSMaxRange(range) + 1, 0)
            if distance < nearestDistance {
                result = range
                nearestDistance = distance
            }
            if distance == 0 || range.location > index { stop.pointee = true }
        }
        return result
    }

    private func copyMessage() {
        UIPasteboard.general.string = messageActions?.copyText ?? MessageTextSelectionPolicy.copyText(textStorage.string)
    }

    @objc private func openTappedLink(_ gesture: UITapGestureRecognizer) {
        guard textStorage.length > 0 else { return }
        let point = gesture.location(in: self)
        let index = layoutManager.characterIndex(for: point, in: textContainer, fractionOfDistanceBetweenInsertionPoints: nil)
        guard index < textStorage.length,
              let url = textStorage.attribute(.link, at: index, effectiveRange: nil) as? URL else { return }
        let glyph = layoutManager.glyphRange(forCharacterRange: NSRange(location: index, length: 1), actualCharacterRange: nil)
        guard layoutManager.boundingRect(forGlyphRange: glyph, in: textContainer).insetBy(dx: -3, dy: -3).contains(point) else { return }
        openLink?(url)
    }

    func textView(_ textView: UITextView, shouldInteractWith URL: URL, in characterRange: NSRange, interaction: UITextItemInteraction) -> Bool {
        openLink?(URL)
        return false
    }

    private func updateCodeControls() {
        while codeBackgrounds.count > codeBlocks.count {
            codeBackgrounds.removeLast().removeFromSuperview()
            codeLabels.removeLast().removeFromSuperview()
            codeCopyButtons.removeLast().removeFromSuperview()
        }
        while codeBackgrounds.count < codeBlocks.count {
            let background = UIView()
            background.isUserInteractionEnabled = false
            background.layer.cornerRadius = 10
            background.layer.cornerCurve = .continuous
            insertSubview(background, at: 0)
            codeBackgrounds.append(background)
            let label = UILabel()
            addSubview(label)
            codeLabels.append(label)
            let button = UIButton(type: .system)
            button.setImage(UIImage(systemName: "doc.on.doc"), for: .normal)
            button.setPreferredSymbolConfiguration(UIImage.SymbolConfiguration(pointSize: 14), forImageIn: .normal)
            button.accessibilityLabel = L10n.text("ui.copy_code")
            button.addTarget(self, action: #selector(copyCode(_:)), for: .touchUpInside)
            addSubview(button)
            codeCopyButtons.append(button)
        }
        guard let style = messageStyle else { return }
        for (index, block) in codeBlocks.enumerated() {
            codeBackgrounds[index].backgroundColor = UIColor(style.markdown.codeBackground)
            codeLabels[index].text = block.language
            codeLabels[index].font = style.font(size: 13, weight: .medium, code: true)
            codeLabels[index].textColor = UIColor(style.markdown.codeForeground).withAlphaComponent(0.75)
            codeCopyButtons[index].tintColor = UIColor(style.markdown.codeForeground).withAlphaComponent(0.75)
        }
    }

    private func layoutCodeControls() {
        for (index, block) in codeBlocks.enumerated() {
            let glyphs = layoutManager.glyphRange(forCharacterRange: block.range, actualCharacterRange: nil)
            let rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
            // 代码位于列表内时，底板和语言标签跟随文字缩进，避开左边的序号列。
            let header = block.headerHeight
            let inset = MessageTextDocument.CodeBlock.inset
            let copyX = max(0, bounds.width - header)
            let leading = min(block.indent, copyX)
            codeBackgrounds[index].frame = CGRect(
                x: leading, y: rect.minY, width: bounds.width - leading, height: rect.height + 10
            )
            codeLabels[index].frame = CGRect(
                x: leading + inset, y: rect.minY, width: max(0, copyX - leading - inset), height: header
            )
            codeCopyButtons[index].frame = CGRect(x: copyX, y: rect.minY, width: header, height: header)
        }
    }

    @objc private func copyCode(_ sender: UIButton) {
        guard let index = codeCopyButtons.firstIndex(of: sender), codeBlocks.indices.contains(index) else { return }
        UIPasteboard.general.string = codeBlocks[index].text
    }
}
