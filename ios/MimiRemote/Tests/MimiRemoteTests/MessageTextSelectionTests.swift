import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

@MainActor
final class MessageTextSelectionTests: XCTestCase {
    func testComposerKeepsVisibleCaretAfterSidebarReflow() async throws {
        try await withResizingComposer { input in
            let draft = input.text ?? ""
            let length = (draft as NSString).length
            for selection in [
                NSRange(location: length, length: 0),
                NSRange(location: length * 2 / 3, length: 0),
                NSRange(location: length - 15, length: 5)
            ] {
                input.frame.size = CGSize(width: 844, height: 271)
                input.selectedRange = selection
                input.layoutIfNeeded()
                let position = try XCTUnwrap(input.selectedTextRange?.end)
                let initial = input.caretRect(for: position)
                let bottom = max(0, input.contentSize.height - input.bounds.height)
                input.setContentOffset(CGPoint(x: 0, y: min(bottom, max(0, initial.maxY - 255))), animated: false)
                input.layoutIfNeeded()
                XCTAssertTrue(input.bounds.contains(input.caretRect(for: position)))

                input.frame.size = CGSize(width: 594, height: 300)
                input.layoutIfNeeded()
                await Task.yield()
                input.layoutIfNeeded()
                let caret = input.caretRect(for: try XCTUnwrap(input.selectedTextRange?.end))
                XCTAssertGreaterThanOrEqual(caret.minY, input.bounds.minY - 1)
                XCTAssertLessThanOrEqual(caret.maxY, input.bounds.maxY + 1)
                XCTAssertEqual(input.selectedRange, selection)
                XCTAssertEqual(input.text, draft)
                XCTAssertTrue(input.isFirstResponder)
            }
        }
    }

    func testComposerSidebarReflowRespectsReadingPositionAndSelection() async throws {
        try await withResizingComposer { input in
            let length = (input.text as NSString).length
            for selection in [
                NSRange(location: length, length: 0),
                NSRange(location: length - 15, length: 12)
            ] {
                input.frame.size = CGSize(width: 844, height: 271)
                input.selectedRange = selection
                input.layoutIfNeeded()
                input.setContentOffset(.zero, animated: false)
                input.layoutIfNeeded()
                let position = try XCTUnwrap(input.selectedTextRange?.end)
                XCTAssertGreaterThan(input.caretRect(for: position).minY, input.bounds.maxY)
                input.frame.size = CGSize(width: 594, height: 300)
                input.layoutIfNeeded()
                await Task.yield()
                input.layoutIfNeeded()
                XCTAssertEqual(input.selectedRange, selection)
                XCTAssertLessThanOrEqual(abs(input.contentOffset.y + input.adjustedContentInset.top), 1)
            }
        }
    }

    func testComposerKeepsMiddleReadingLineWhenSidebarOrWindowWidthChanges() async throws {
        try await withResizingComposer { input in
            let draft = (1...240).map { "第\($0)行继续核对草稿内容" }.joined(separator: " ")
            input.text = draft
            let length = (draft as NSString).length
            let marker = try XCTUnwrap(input.position(from: input.beginningOfDocument, offset: length / 2))
            let lineHeight = try XCTUnwrap(input.font).lineHeight
            for selection in [NSRange(location: length, length: 0), NSRange(location: 0, length: 4)] {
                input.frame.size = CGSize(width: 594, height: 220)
                input.selectedRange = selection
                input.layoutIfNeeded()
                let y = input.caretRect(for: marker).minY - lineHeight * 1.5
                input.setContentOffset(CGPoint(x: 0, y: y), animated: false)
                input.layoutIfNeeded()
                XCTAssertTrue(input.bounds.contains(input.caretRect(for: marker)))
                for width: CGFloat in [844, 594, 638, 594, 844, 594] {
                    input.frame.size.width = width
                    input.layoutIfNeeded()
                    await Task.yield()
                    input.layoutIfNeeded()
                    let rect = input.caretRect(for: marker)
                    XCTAssertGreaterThanOrEqual(rect.minY, input.bounds.minY - 1)
                    XCTAssertLessThanOrEqual(rect.minY, input.bounds.minY + lineHeight * 3)
                    XCTAssertEqual(input.selectedRange, selection)
                    XCTAssertEqual(input.text, draft)
                    XCTAssertTrue(input.isFirstResponder)
                }
            }
        }
    }

    func testComposerKeepsReadingPositionWithoutReopeningKeyboard() async throws {
        try await withResizingComposer { input in
            input.traitOverrides.userInterfaceIdiom = .pad
            input.updateTraitsIfNeeded()
            let draft = input.text ?? ""
            let length = (draft as NSString).length
            input.selectedRange = NSRange(location: length, length: 0)
            XCTAssertTrue(input.resignFirstResponder())
            input.frame.size = CGSize(width: 450, height: 220)
            input.layoutIfNeeded()

            for offset in [length / 2, length / 3] {
                let marker = try XCTUnwrap(input.position(from: input.beginningOfDocument, offset: offset))
                let y = input.caretRect(for: marker).minY - 40
                input.setContentOffset(CGPoint(x: 0, y: y), animated: false)
                input.layoutIfNeeded()
                XCTAssertTrue(input.bounds.contains(input.caretRect(for: marker)))
                for width: CGFloat in [604, 844, 604, 450] {
                    input.frame.size.width = width
                    input.layoutIfNeeded()
                    await Task.yield()
                    input.layoutIfNeeded()
                    XCTAssertTrue(input.bounds.intersects(input.caretRect(for: marker)))
                    XCTAssertFalse(input.isFirstResponder)
                    XCTAssertEqual(input.text, draft)
                }
            }
        }
    }

    func testComposerPreservesReadingThroughLateWindowScrollAndLetsUserMoveCaret() async throws {
        try await withResizingComposer { input in
            let length = (input.text as NSString).length
            input.selectedRange = NSRange(location: length, length: 0)
            input.frame.size = CGSize(width: 450, height: 220)
            input.layoutIfNeeded()
            let marker = try XCTUnwrap(input.position(from: input.beginningOfDocument, offset: length / 2))
            let middleY = input.caretRect(for: marker).minY - 50
            input.setContentOffset(CGPoint(x: 0, y: middleY), animated: false)
            input.frame.size.width = 510
            input.layoutIfNeeded()
            let target = CGPoint(x: 0, y: input.contentSize.height - input.bounds.height)
            input.setContentOffset(target, animated: true)
            try await waitForComposerScroll(input)
            input.layoutIfNeeded()
            XCTAssertTrue(input.bounds.contains(input.caretRect(for: marker)))
            XCTAssertEqual(input.selectedRange, NSRange(location: length, length: 0))

            input.frame.size.width = 450
            input.layoutIfNeeded()
            input.selectedRange = NSRange(location: 0, length: 0)
            input.setContentOffset(.zero, animated: true)
            try await waitForComposerScroll(input)
            XCTAssertEqual(input.contentOffset.y, 0, accuracy: 1)
            XCTAssertEqual(input.selectedRange.location, 0)
        }
    }

    private func waitForComposerScroll(_ input: CommandSubmitTextView) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            try await Task.sleep(for: .milliseconds(16))
        } while input.isScrollAnimating && ContinuousClock.now < deadline
        XCTAssertFalse(input.isScrollAnimating)
    }

    func testComposerReflowPreservesMarkedTextAndRepeatedCaretChanges() async throws {
        try await withResizingComposer { input in
            let draft = input.text ?? ""
            input.selectedRange = NSRange(location: (draft as NSString).length, length: 0)
            input.layoutIfNeeded()
            let end = try XCTUnwrap(input.selectedTextRange?.end)
            input.contentOffset.y = max(0, input.caretRect(for: end).maxY - 255)
            input.layoutIfNeeded()
            XCTAssertTrue(input.bounds.contains(input.caretRect(for: end)))
            for width in [594, 844, 594, 844] {
                input.bounds.size.width = CGFloat(width)
                input.layoutIfNeeded()
                await Task.yield()
                input.layoutIfNeeded()
                let caret = input.caretRect(for: try XCTUnwrap(input.selectedTextRange?.end))
                XCTAssertTrue(input.bounds.insetBy(dx: -1, dy: -1).contains(caret), "caret \(caret) outside \(input.bounds)")
                XCTAssertEqual(input.text, draft)
            }

            input.setMarkedText("pin", selectedRange: NSRange(location: 3, length: 0))
            let marked = try XCTUnwrap(input.markedTextRange)
            XCTAssertEqual(input.text(in: marked), "pin")
            let selection = input.selectedRange
            input.frame.size.width = 594
            input.layoutIfNeeded()
            await Task.yield()
            XCTAssertEqual(input.text(in: try XCTUnwrap(input.markedTextRange)), "pin")
            XCTAssertEqual(input.selectedRange, selection)
            XCTAssertEqual(input.text, draft + "pin")
            XCTAssertTrue(input.isFirstResponder)
            input.unmarkText()
        }
    }

    func testComposerKeepsPendingPinyinVisibleAcrossRepeatedReflow() async throws {
        try await withResizingComposer { input in
            let draft = input.text ?? ""
            input.selectedRange = NSRange(location: (draft as NSString).length, length: 0)
            let pinyin = "nihao"
            input.setMarkedText(pinyin, selectedRange: NSRange(location: pinyin.utf16.count, length: 0))
            input.layoutIfNeeded()
            let selection = input.selectedRange
            let initialEnd = try XCTUnwrap(input.selectedTextRange?.end)
            input.contentOffset.y = max(0, input.caretRect(for: initialEnd).maxY - 255)
            input.layoutIfNeeded()
            XCTAssertTrue(input.bounds.contains(input.caretRect(for: initialEnd)))

            for width in [604, 844, 594] {
                input.frame.size.width = CGFloat(width)
                input.layoutIfNeeded()
                await Task.yield()
                input.layoutIfNeeded()
                let end = try XCTUnwrap(input.selectedTextRange?.end)
                let caret = input.caretRect(for: end)
                XCTAssertTrue(input.bounds.insetBy(dx: -1, dy: -1).contains(caret), "caret \(caret) outside \(input.bounds)")
                XCTAssertEqual(input.text(in: try XCTUnwrap(input.markedTextRange)), pinyin)
                XCTAssertEqual(input.text, draft + pinyin)
                XCTAssertEqual(input.selectedRange, selection)
                XCTAssertTrue(input.isFirstResponder)
            }
            input.insertText("你好")
            XCTAssertNil(input.markedTextRange)
            XCTAssertEqual(input.text, draft + "你好")
        }
    }

    private func withResizingComposer(
        _ check: (CommandSubmitTextView) async throws -> Void
    ) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        window.rootViewController = controller
        let input = CommandSubmitTextView(frame: CGRect(x: 0, y: 100, width: 844, height: 271))
        input.font = .systemFont(ofSize: 18)
        input.textContainer.lineFragmentPadding = 0
        input.text = String(repeating: "输入到这里继续编辑长草稿", count: 100)
        controller.view.addSubview(input)
        window.makeKeyAndVisible()
        defer {
            input.resignFirstResponder()
            window.isHidden = true
        }
        XCTAssertTrue(input.becomeFirstResponder())
        input.layoutIfNeeded()
        try await check(input)
    }

    func testWiderComposerLayoutProbePreservesVisibleReplyWrapping() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let view = MessageTextView()
        let content = String(repeating: "检查控制栏变化时的回复换行。", count: 4)
        view.apply(content: .provisionalStreamingParagraph(content), style: style)
        let visible = view.measuredSize(width: 284, fillsWidth: true)
        view.frame = CGRect(origin: .zero, size: visible)
        window.addSubview(view)
        view.layoutIfNeeded()
        let wider = view.measuredSize(width: 820, fillsWidth: true)
        XCTAssertLessThan(wider.height, visible.height)
        XCTAssertEqual(view.textContainer.size.width, view.bounds.width)
        view.layoutManager.ensureLayout(for: view.textContainer)
        XCTAssertEqual(ceil(view.layoutManager.usedRect(for: view.textContainer).height), visible.height)
    }

    func testLongHistoryAnswerKeepsCompleteTextAndReportsRenderingCost() {
        for repetitions in [40, 320] {
            let content = String(repeating: "## 一段较长的回复\n\n这里保留完整的说明、**重点**和[链接](https://example.com)，用于检查长回答的首次解析与布局。\n\n- 第一个步骤\n- 第二个步骤\n\n```swift\nlet message = \"完整内容 🌿\"\n```\n\n", count: repetitions) + "最终答案结束标记"
            let start = ProcessInfo.processInfo.systemUptime
            let blocks = MarkdownParser.shared.parse(content).blocks
            let parsedAt = ProcessInfo.processInfo.systemUptime
            let document = MessageTextDocument.markdown(blocks, style: style)
            let builtAt = ProcessInfo.processInfo.systemUptime
            let view = MessageTextView()
            view.apply(document, style: style)
            let size = view.measuredSize(width: 360, fillsWidth: true)
            let laidOutAt = ProcessInfo.processInfo.systemUptime
            XCTAssertTrue(document.text.string.hasSuffix("最终答案结束标记"))
            XCTAssertEqual(document.codeBlocks.count, repetitions)
            XCTAssertTrue(size.height.isFinite && size.height > 0)
            print("History answer fixture: bytes=\(content.utf8.count), parse=\(parsedAt - start)s, document=\(builtAt - parsedAt)s, layout=\(laidOutAt - builtAt)s")
        }
    }

    func testRepeatedTextMeasurementReusesOnlyCurrentWidthAndDocument() {
        let view = MessageTextView()
        let body = String(repeating: "文字和表格同时进入屏幕。", count: 15)
        view.apply(content: .provisionalStreamingParagraph(body), style: style)
        let initial = view.measuredSize(width: 300, fillsWidth: true)
        for _ in 0..<12 {
            XCTAssertEqual(view.measuredSize(width: 300, fillsWidth: true), initial)
        }
        XCTAssertEqual(view.measurementCountForTesting, 1)
        let narrow = view.measuredSize(width: 140, fillsWidth: true)
        XCTAssertGreaterThan(narrow.height, initial.height)
        view.apply(content: .provisionalStreamingParagraph(body + body), style: style)
        XCTAssertGreaterThan(view.measuredSize(width: 140, fillsWidth: true).height, narrow.height)
        view.apply(content: .plain("短"), style: style)
        XCTAssertLessThan(view.measuredSize(width: 140, fillsWidth: true).height, narrow.height)
        XCTAssertLessThan(view.measuredSize(width: 140, fillsWidth: false).width, 140)
        XCTAssertEqual(view.measurementCountForTesting, 5)
        view.textContainer.size.width = 90
        _ = view.measuredSize(width: 140, fillsWidth: false)
        XCTAssertEqual(view.measurementCountForTesting, 6)
    }

    func testMeasuringAnotherWidthDoesNotClipAlreadyDisplayedText() {
        let text = String(repeating: "窄屏翻页后应当仍能看到每一行，", count: 6) + "末尾"
        for fillsWidth in [true, false] {
            let view = MessageTextView()
            view.apply(content: .plain(text), style: style)
            let size = view.measuredSize(width: 210, fillsWidth: fillsWidth)
            view.frame = CGRect(origin: .zero, size: size)
            view.layoutIfNeeded()
            let manager = view.layoutManager
            let index = manager.numberOfGlyphs - 1
            let expected = manager.lineFragmentUsedRect(forGlyphAt: index, effectiveRange: nil)
            XCTAssertGreaterThan(expected.minY, 0)

            let wide = view.measuredSize(width: 1200, fillsWidth: fillsWidth)
            XCTAssertLessThan(wide.height, size.height)
            let lastLine = manager.lineFragmentUsedRect(forGlyphAt: index, effectiveRange: nil)
            XCTAssertEqual(lastLine, expected)
            XCTAssertLessThanOrEqual(lastLine.maxX, view.bounds.width)
            XCTAssertLessThanOrEqual(lastLine.maxY, view.bounds.height)
        }
    }

    func testRepeatedContentKeepsSelectionAndStyleChangesStillRebuildText() throws {
        let view = MessageTextView()
        let content = MessageTextContent.markdown(MarkdownParser.shared.parse("正文 **重点** 与[链接](https://example.com)。").blocks)
        view.apply(content: content, style: style)
        let originalSize = view.measuredSize(width: 360, fillsWidth: true)
        view.frame = CGRect(origin: .zero, size: originalSize)
        let window = host(view)
        defer { view.resignFirstResponder(); window.isHidden = true }
        view.beginSelection()
        let selection = NSRange(location: 0, length: 2)
        view.selectedRange = selection
        view.apply(content: content, style: style)
        XCTAssertEqual(view.selectedRange, selection)
        XCTAssertTrue(view.isSelectingMessageText)
        XCTAssertEqual(view.measuredSize(width: 360, fillsWidth: true), originalSize)
        let originalFont = try XCTUnwrap(view.textStorage.attribute(.font, at: 0, effectiveRange: nil) as? UIFont)

        var enlarged = MessageTextStyle(markdown: .make(role: .assistant, colorScheme: .dark, fontScale: 1.4))
        enlarged.fontPreset = .serif
        view.apply(content: content, style: enlarged)
        let enlargedFont = try XCTUnwrap(view.textStorage.attribute(.font, at: 0, effectiveRange: nil) as? UIFont)
        XCTAssertGreaterThan(enlargedFont.pointSize, originalFont.pointSize)
        XCTAssertNotEqual(enlargedFont.fontDescriptor, originalFont.fontDescriptor)
        XCTAssertTrue(view.textStorage.string.contains("重点"))
        view.apply(content: .plain("新会话的正文"), style: enlarged)
        XCTAssertEqual(view.textStorage.string, "新会话的正文", "复用原生视图时不能显示前一条消息")
        XCTAssertFalse(view.isSelectingMessageText)
    }

    private var style: MessageTextStyle {
        MessageTextStyle(markdown: .make(role: .assistant, colorScheme: .light))
    }

    func testRichTextKeepsFormattingAndLinksInOneSelectableDocument() throws {
        let document = markdown("""
        ## 标题

        正文 **重点** 与 [链接](https://example.com)。

        - 第一项
        - 第二项

        ```swift
        let value = 42
        ```
        """)
        let source = document.text.string as NSString
        let boldRange = source.range(of: "重点")
        let boldFont = try XCTUnwrap(document.text.attribute(.font, at: boldRange.location, effectiveRange: nil) as? UIFont)
        XCTAssertTrue(boldFont.fontDescriptor.symbolicTraits.contains(.traitBold))
        let linkRange = source.range(of: "链接")
        XCTAssertEqual(document.text.attribute(.link, at: linkRange.location, effectiveRange: nil) as? URL, URL(string: "https://example.com"))
        XCTAssertTrue(source.contains("•\t第一项\n•\t第二项"))
        XCTAssertEqual(document.codeBlocks.count, 1)
        XCTAssertFalse(source.contains("**"))
        XCTAssertFalse(source.contains("```"))
        XCTAssertTrue(MessageTextSelectionPolicy.copyText(document.text.string).contains("let value = 42"))
        XCTAssertFalse(MessageTextSelectionPolicy.copyText(document.text.string).contains("\u{fffc}"))
    }

    func testOrderedListMarkersUseSecondaryColorAndHeadingsAddTopSpacing() throws {
        let document = markdown("""
        # 每日摘要

        这是一段导语说明。

        ## AI 资讯

        1. **首个重点结论。** 后接常规字重正文。
        2. **第二条结论。** 序号应当使用次级灰，突出加粗导语。
        """)
        let source = document.text.string as NSString

        let firstHeadingRange = source.range(of: "每日摘要")
        let firstHeadingParagraph = try XCTUnwrap(
            document.text.attribute(.paragraphStyle, at: firstHeadingRange.location, effectiveRange: nil) as? NSParagraphStyle
        )
        let firstHeadingFont = try XCTUnwrap(
            document.text.attribute(.font, at: firstHeadingRange.location, effectiveRange: nil) as? UIFont
        )
        XCTAssertEqual(firstHeadingParagraph.paragraphSpacingBefore, 0, "首行标题不应增加多余顶部留白")
        XCTAssertLessThan(firstHeadingParagraph.paragraphSpacing, style.markdown.blockSpacing)
        XCTAssertEqual(firstHeadingFont.pointSize, 25)
        XCTAssertTrue(firstHeadingFont.fontDescriptor.symbolicTraits.contains(.traitBold))

        let sectionHeadingRange = source.range(of: "AI 资讯")
        let sectionHeadingParagraph = try XCTUnwrap(
            document.text.attribute(.paragraphStyle, at: sectionHeadingRange.location, effectiveRange: nil) as? NSParagraphStyle
        )
        XCTAssertEqual(sectionHeadingParagraph.paragraphSpacingBefore, 10, "章节二级标题应与上文拉开呼吸间距")

        let markerRange = source.range(of: "1.")
        let markerColor = try XCTUnwrap(
            document.text.attribute(.foregroundColor, at: markerRange.location, effectiveRange: nil) as? UIColor
        )
        let leadRange = source.range(of: "首个重点结论。")
        let leadColor = try XCTUnwrap(
            document.text.attribute(.foregroundColor, at: leadRange.location, effectiveRange: nil) as? UIColor
        )
        let leadFont = try XCTUnwrap(
            document.text.attribute(.font, at: leadRange.location, effectiveRange: nil) as? UIFont
        )
        let markerFont = try XCTUnwrap(
            document.text.attribute(.font, at: markerRange.location, effectiveRange: nil) as? UIFont
        )
        XCTAssertEqual(markerFont.pointSize, 18)
        XCTAssertEqual(leadFont.pointSize, markerFont.pointSize)
        XCTAssertEqual(markerColor, style.secondaryForeground)
        XCTAssertEqual(leadColor, style.foreground)
        XCTAssertTrue(leadFont.fontDescriptor.symbolicTraits.contains(.traitBold))
    }

    func testMultiDigitOrderedListMarkersKeepBodyOnSameLineAndAlignHangingIndent() throws {
        let sourceMarkdown = """
        98. 检查序号与正文的间距，正文应该保持一致的悬挂缩进。
        99. 第二项验证下一行正文，尤其是文字较多时如何换行。
        100. 三位数字开头的项目需要与上一行正文对齐，并且在折行之后继续维持同一条悬挂缩进基准线。
        """
        let view = MessageTextView()
        let content = MessageTextContent.markdown(MarkdownParser.shared.parse(sourceMarkdown).blocks)
        view.apply(content: content, style: style)
        let size = view.measuredSize(width: 320, fillsWidth: true)
        view.frame = CGRect(origin: .zero, size: size)
        view.layoutIfNeeded()

        let text = view.textStorage.string as NSString
        let range98 = text.range(of: "98.")
        let range99 = text.range(of: "99.")
        let range100 = text.range(of: "100.")
        let range100Body = text.range(of: "三位数字")
        XCTAssertNotEqual(range100.location, NSNotFound)
        XCTAssertNotEqual(range100Body.location, NSNotFound)

        let paragraph98 = try XCTUnwrap(
            view.textStorage.attribute(.paragraphStyle, at: range98.location, effectiveRange: nil) as? NSParagraphStyle
        )
        let paragraph99 = try XCTUnwrap(
            view.textStorage.attribute(.paragraphStyle, at: range99.location, effectiveRange: nil) as? NSParagraphStyle
        )
        let paragraph100 = try XCTUnwrap(
            view.textStorage.attribute(.paragraphStyle, at: range100.location, effectiveRange: nil) as? NSParagraphStyle
        )
        // 同列表内的 98.、99.、100. 必须共享按最大序号宽度计算出的同一悬挂缩进。
        XCTAssertGreaterThan(paragraph100.headIndent, 30, "三位序号列宽必须超过旧固定 30pt")
        XCTAssertEqual(paragraph98.headIndent, paragraph100.headIndent, accuracy: 0.1)
        XCTAssertEqual(paragraph99.headIndent, paragraph100.headIndent, accuracy: 0.1)

        // 真实排版验证：100. 与其正文首字「三位数字」必须位于同一行，不得被挤到下一行。
        let layoutManager = view.layoutManager
        let glyph100 = layoutManager.glyphIndexForCharacter(at: range100.location)
        let glyph100Body = layoutManager.glyphIndexForCharacter(at: range100Body.location)
        let line100 = layoutManager.lineFragmentRect(forGlyphAt: glyph100, effectiveRange: nil)
        let line100Body = layoutManager.lineFragmentRect(forGlyphAt: glyph100Body, effectiveRange: nil)
        XCTAssertEqual(line100.minY, line100Body.minY, accuracy: 0.5, "三位序号 100. 必须与正文保持同行")

        // 折行续行的首个字形应严格对齐悬挂缩进位置。
        let bodyStartLocation = layoutManager.location(forGlyphAt: glyph100Body)
        XCTAssertEqual(bodyStartLocation.x, paragraph100.headIndent, accuracy: 1.5, "正文起点应对齐列表 tabStop 悬挂缩进")
    }

    func testOrderedAndBulletListMarkersAdaptWidthAtLargeFontScale() throws {
        let largeStyle = MessageTextStyle(
            markdown: .make(role: .assistant, colorScheme: .light, fontScale: 1.6)
        )
        let sourceMarkdown = """
        99. 大字号下两位序号不能把正文挤到下一行。
        100. 大字号下三位序号同样应保持与正文同行并正确对齐。

        - 大字号下无序列表项目符号同样保持同行悬挂缩进。
        """
        let view = MessageTextView()
        let content = MessageTextContent.markdown(MarkdownParser.shared.parse(sourceMarkdown).blocks)
        view.apply(content: content, style: largeStyle)
        let size = view.measuredSize(width: 340, fillsWidth: true)
        view.frame = CGRect(origin: .zero, size: size)
        view.layoutIfNeeded()

        let text = view.textStorage.string as NSString
        let range99 = text.range(of: "99.")
        let range99Body = text.range(of: "大字号下两位")
        let range100 = text.range(of: "100.")
        let range100Body = text.range(of: "大字号下三位")
        let rangeBullet = text.range(of: "•")
        let rangeBulletBody = text.range(of: "大字号下无序")
        XCTAssertNotEqual(range99.location, NSNotFound)
        XCTAssertNotEqual(range100.location, NSNotFound)
        XCTAssertNotEqual(rangeBullet.location, NSNotFound)

        let paragraph100 = try XCTUnwrap(
            view.textStorage.attribute(.paragraphStyle, at: range100.location, effectiveRange: nil) as? NSParagraphStyle
        )
        XCTAssertGreaterThan(paragraph100.headIndent, 50, "1.6x 大字号三位序号列宽应随字形宽度自适应扩大")

        let lm = view.layoutManager
        XCTAssertEqual(
            lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: range99.location), effectiveRange: nil).minY,
            lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: range99Body.location), effectiveRange: nil).minY,
            accuracy: 0.5,
            "大字号下 99. 与正文必须同行"
        )
        XCTAssertEqual(
            lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: range100.location), effectiveRange: nil).minY,
            lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: range100Body.location), effectiveRange: nil).minY,
            accuracy: 0.5,
            "大字号下 100. 与正文必须同行"
        )
        XCTAssertEqual(
            lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: rangeBullet.location), effectiveRange: nil).minY,
            lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: rangeBulletBody.location), effectiveRange: nil).minY,
            accuracy: 0.5,
            "大字号下无序项目符号与正文必须同行"
        )
    }

    func testLongMarkdownAndCompactReturnToTailRenderInPhoneWidth() throws {
        let suiteName = "MessageTextSelectionTests.grokbot.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let themeStore = ThemeStore(defaults: defaults)
        let tokens = themeStore.tokens(for: .light)
        let markdownStyle = MarkdownStyle.make(role: .assistant, colorScheme: .light, tokens: tokens)
        let longReply = """
        **AI 热门资讯和工具日报 · 2026年11月22日**

        这份整理的是过去大约 24 到 36 小时里社区互动比较高的讨论，数字都来自原帖，没经官方确认的传言单独标出来了。

        ## AI 资讯

        1. **模型推理与缓存优化获得开发者积极反馈。** 官方表示新版本主打编程、科学与知识工作，在同类任务上成本降低约 50% 到 80%，[发布说明](https://example.com/release) · [社区点评](https://example.com/discussion)。
        2. **IDE 同步扩大缓存并重置使用额度。** 工程团队表示缓存改进以后，同样的额度能多完成约 22% 的任务，[缓存说明](https://example.com/cache) · [额度重置](https://example.com/quota)。
        3. **多模型对比评测引发持续热议。** 开发者重点关注长上下文代码重构与端侧响应速度。
        """
        let blocks = MarkdownParser.shared.parse(longReply).blocks
        let metrics = ConversationReturnToTailButtonMetrics.resolve(isCompactPhone: true)

        let preview = ZStack(alignment: .bottom) {
            tokens.conversationCanvasBackground.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 14) {
                Text("\(L10n.text("ui.today")) 10:55")
                    .font(themeStore.uiFont(.caption2, weight: .medium))
                    .foregroundStyle(tokens.tertiaryText)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 8)
                MessageMarkdownBody(blocks: blocks, style: markdownStyle, fillsWidth: true)
                    .environmentObject(themeStore)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 96)

            VStack(spacing: 6) {
                Image(systemName: metrics.symbolName)
                    .font(.system(size: metrics.symbolSize, weight: metrics.symbolWeight))
                    .foregroundStyle(tokens.primaryText)
                    .frame(width: metrics.visualDiameter, height: metrics.visualDiameter)
                    .background { WorkbenchChromeMaterial(shape: Circle(), tokens: tokens) }
                    .overlay { Circle().stroke(Color.black.opacity(0.10), lineWidth: 0.75) }
                    .shadow(color: Color.black.opacity(0.07), radius: 5, y: 2)
                    .frame(width: metrics.hitDiameter, height: metrics.hitDiameter)

                HStack(spacing: 8) {
                    Image(systemName: "plus")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(tokens.conversationPrimaryText)
                        .frame(width: 34, height: 34)
                        .background(Color.black.opacity(0.055), in: Circle())
                    Text(L10n.format("ui.ask_context_value", "mimi-remote"))
                        .font(themeStore.uiFont(.body))
                        .foregroundStyle(tokens.conversationTertiaryText)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: "mic")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(tokens.conversationPrimaryText)
                        .frame(width: 36, height: 36)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(tokens.inputBackground, in: Capsule(style: .continuous))
                .overlay { Capsule(style: .continuous).strokeBorder(Color.black.opacity(0.09), lineWidth: 0.75) }
                .shadow(color: Color.black.opacity(0.06), radius: 6, y: 2)
                .padding(.horizontal, 8)
            }
            .padding(.bottom, 16)
        }
        .frame(width: 402, height: 760)
        .environment(\.colorScheme, .light)

        let controller = UIHostingController(rootView: preview)
        let bounds = CGRect(x: 0, y: 0, width: 402, height: 760)
        controller.view.frame = bounds
        let window = UIWindow(frame: bounds)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        controller.view.layoutIfNeeded()

        let textView = try XCTUnwrap(messageTextView(in: controller.view))
        XCTAssertTrue(textView.textStorage.string.contains("AI 资讯"))
        XCTAssertTrue(textView.textStorage.string.contains("1.\t"))
        attachImage(of: controller.view, name: "grokbot-long-markdown-and-return-to-tail")
    }

    func testPlainAndMarkdownParagraphsHaveSameTypography() throws {
        let content = "同样的正文，保持相同的行距。\n第二行继续阅读。"
        let plain = MessageTextDocument.plain(content, style: style)
        let rich = markdown(content)
        let plainParagraph = try XCTUnwrap(plain.text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        let richParagraph = try XCTUnwrap(rich.text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        let bodyFont = try XCTUnwrap(plain.text.attribute(.font, at: 0, effectiveRange: nil) as? UIFont)
        XCTAssertEqual(bodyFont.pointSize, 18)
        XCTAssertEqual(plainParagraph.lineSpacing, 6)
        XCTAssertEqual(plainParagraph.paragraphSpacing, 16)
        XCTAssertEqual(plainParagraph.paragraphSpacing, richParagraph.paragraphSpacing)
        XCTAssertEqual(plainParagraph.lineSpacing, richParagraph.lineSpacing)
        XCTAssertEqual(plain.text.attribute(.font, at: 0, effectiveRange: nil) as? UIFont, rich.text.attribute(.font, at: 0, effectiveRange: nil) as? UIFont)
    }

    func testNestedListKeepsTightSiblingsAndRestoresParagraphSpacingAfterFinalItem() throws {
        let document = markdown("""
        - 第一组
          - 子项甲
          - 子项乙
        - 第二组
          - 子项丙

        列表之后
        """)
        // 含多块内容的外层分组为宽松列表，内层相邻项才是紧凑列表。
        for (item, expected) in [("第一组", 16.0), ("子项甲", 6.0), ("子项乙", 16.0), ("子项丙", 16.0)] {
            let range = (document.text.string as NSString).range(of: item)
            let paragraph = try XCTUnwrap(
                document.text.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle
            )
            XCTAssertEqual(paragraph.paragraphSpacing, CGFloat(expected), item)
        }
    }

    func testReadingWidthAndTurnGapsIncludeExistingRowInsets() {
        let layout = ConversationLayout(containerWidth: 390, horizontalSizeClass: .compact)
        XCTAssertEqual(layout.horizontalInset, 20)
        XCTAssertEqual(layout.assistantBubbleMaxWidth, 350)
        XCTAssertEqual(layout.assistantSideSpacer, 0)
        let narrow = ConversationLayout(containerWidth: 344, horizontalSizeClass: .compact)
        XCTAssertEqual(narrow.horizontalInset, 12)
        XCTAssertEqual(narrow.assistantBubbleMaxWidth, 308)

        let first = ConversationMessage(turnID: "a", role: .user, content: "提问")
        let reply = ConversationMessage(turnID: "a", role: .assistant, content: "答复")
        let next = ConversationMessage(turnID: "b", role: .user, content: "新问题")
        let rows: [ConversationTimelineItem] = [.message(first), .message(reply), .message(next)]
        let firstInsets = layout.timelineRowInsets(at: 0, in: rows, hasTimestamp: false)
        let replyInsets = layout.timelineRowInsets(at: 1, in: rows, hasTimestamp: false)
        let nextInsets = layout.timelineRowInsets(at: 2, in: rows, hasTimestamp: false)
        XCTAssertEqual(firstInsets.bottom + replyInsets.top, 16)
        XCTAssertEqual(replyInsets.bottom + nextInsets.top, 24)
        let separated = layout.timelineRowInsets(at: 2, in: rows, hasTimestamp: true)
        XCTAssertEqual(replyInsets.bottom + separated.top, 12)
        let expanded: [ConversationTimelineItem] = [.activity(reply), .message(next)]
        XCTAssertEqual(layout.timelineRowInsets(at: 0, in: expanded, hasTimestamp: false).bottom, 0)
        XCTAssertEqual(layout.timelineRowInsets(at: 1, in: expanded, hasTimestamp: false).top, 24)
    }

    func testCommentaryAndFinalStreamingUseTheirOwnScaledTypography() throws {
        let view = MessageTextView()
        for (isCommentary, pointSize) in [(true, 20.0), (false, 22.5)] {
            let markdown = MarkdownStyle.make(
                role: .assistant, colorScheme: .light, fontScale: 1.25, isCommentary: isCommentary
            )
            let textStyle = MessageTextStyle(markdown: markdown)
            view.apply(content: .provisionalStreamingParagraph("第一段"), style: textStyle)
            view.apply(content: .provisionalStreamingParagraph("第一段追加"), style: textStyle)
            let attributes = view.textStorage.attributes(at: 3, effectiveRange: nil)
            let font = try XCTUnwrap(attributes[.font] as? UIFont)
            let paragraph = try XCTUnwrap(attributes[.paragraphStyle] as? NSParagraphStyle)
            XCTAssertEqual(font.pointSize, CGFloat(pointSize), accuracy: 0.01)
            XCTAssertEqual(attributes[.foregroundColor] as? UIColor, isCommentary ? style.secondaryForeground : style.foreground)
            XCTAssertEqual(paragraph.lineSpacing, 6)
            XCTAssertEqual(paragraph.paragraphSpacing, 16)
            XCTAssertEqual(textStyle.listMarkerFont(ordered: false).pointSize, font.pointSize)
        }
    }

    func testWrappedInlineCodeInBulletListDoesNotBleedIntoIndentGutter() throws {
        let sample = """
        - 实测 `agy 1.5.11` 的 `Other` 对话（Antigravity Desktop 产生、落盘在 `~/.gemini/antigravity/conversations/<id>.db`）通过 `--app-data-dir antigravity` 可以完整回放历史。
          - 放行 `~/.gemini/antigravity-cli/conversations/<id>.db`（标记 `source: "cli"`）与 `~/.gemini/antigravity/conversations/<id>.db`（标记 `source: { custom: "other" }`）。
        """
        let view = MessageTextView()
        let content = MessageTextContent.markdown(MarkdownParser.shared.parse(sample).blocks)
        view.apply(content: content, style: style)
        let size = view.measuredSize(width: 300, fillsWidth: true)
        view.frame = CGRect(origin: .zero, size: size)
        view.layoutIfNeeded()

        let layout = try XCTUnwrap(view.layoutManager as? InlineCodeLayoutManager)
        let fullGlyphs = layout.glyphRange(for: view.textContainer)
        let rects = layout.inlineCodeBackgroundRects(forGlyphRange: fullGlyphs, at: .zero)
        XCTAssertGreaterThanOrEqual(rects.count, 8, "折行后的行内代码应按行拆成多个紧贴字形的背景胶囊")
        for entry in rects {
            // 第一级列表 headIndent = 22，嵌套列表 headIndent = 44；任何胶囊左缘都不能越过缩进槽贴到 0。
            XCTAssertGreaterThanOrEqual(entry.rect.minX, 19, "行内代码背景不应向左溢出到列表项目符号缩进槽：\(entry.rect)")
            XCTAssertLessThanOrEqual(entry.rect.maxX, 300.5)
        }
        // 验证不存在原始 .backgroundColor（避免 TextKit 默认整行铺底回归）。
        var hasLegacyBackground = false
        view.textStorage.enumerateAttribute(.backgroundColor, in: NSRange(location: 0, length: view.textStorage.length), options: []) { value, _, _ in
            if value != nil { hasLegacyBackground = true }
        }
        XCTAssertFalse(hasLegacyBackground)
    }

    func testCopyUsesVisibleBodyWithoutInternalDirectivesOrMarkdownSyntax() {
        let message = ConversationMessage(role: .assistant, content: """
        **已完成**，[说明](https://example.com)。

        ::git-stage{cwd="/tmp/example"}
        """)
        XCTAssertEqual(message.visibleCopyText, "已完成，说明。")
    }

    func testStructuredBlocksKeepTheirOriginalContainers() {
        let blocks = MarkdownParser.shared.parse("""
        > 引用内容

        ---

        | 标题 | 值 |
        | --- | --- |
        | 条目 | 内容 |

        <proposed_plan>
        计划内容
        </proposed_plan>
        """).blocks
        XCTAssertEqual(blocks.count, 4)
        XCTAssertTrue(blocks.allSatisfy { !$0.supportsContinuousTextSelection })
    }

    func testNativeSelectionDoesNotReplaceOrResizeRichContent() {
        let view = MessageTextView()
        let document = markdown("""
        ## 一条回复

        这段正文可以选择其中几个字，气泡和排版保持不变。

        - 选中片段
        - 复制内容

        ```swift
        let message = "Hello"
        ```
        """)
        view.apply(document, style: style)
        let size = view.measuredSize(width: 360, fillsWidth: true)
        view.frame = CGRect(origin: .zero, size: size)
        let window = host(view)
        defer {
            view.resignFirstResponder()
            window.isHidden = true
        }
        view.layoutIfNeeded()
        let originalText = NSAttributedString(attributedString: view.attributedText)
        let originalGlyphBounds = view.layoutManager.usedRect(for: view.textContainer)

        attachImage(of: view, name: "rich-message-before-selection")
        view.beginSelection()
        view.selectedRange = (view.textStorage.string as NSString).range(of: "正文可以选择其中几个字")
        view.layoutIfNeeded()

        XCTAssertTrue(view.isSelectingMessageText)
        XCTAssertFalse(view.isEditable)
        XCTAssertTrue(view.attributedText.isEqual(to: originalText))
        XCTAssertEqual(view.measuredSize(width: 360, fillsWidth: true), size)
        XCTAssertEqual(view.layoutManager.usedRect(for: view.textContainer), originalGlyphBounds)
        view.copy(nil)
        XCTAssertEqual(UIPasteboard.general.string, "正文可以选择其中几个字")
        attachImage(of: view, name: "rich-message-during-selection")
    }

    func testStreamingAppendPreservesSelectionAndReceivesNewText() {
        let view = MessageTextView()
        let initial = "正文里有 🌿 和需要复制的片段。"
        view.apply(.plain(initial, style: style), style: style)
        view.frame = CGRect(x: 0, y: 0, width: 360, height: 200)
        let window = host(view)
        defer {
            view.resignFirstResponder()
            window.isHidden = true
        }
        view.beginSelection()
        let range = (initial as NSString).range(of: "需要复制的片段")
        view.selectedRange = range

        view.apply(.plain(initial + "\n后续内容继续生成。", style: style), style: style)

        XCTAssertTrue(view.isSelectingMessageText)
        XCTAssertEqual(view.selectedRange, range)
        XCTAssertTrue(view.text.contains("后续内容继续生成"))
        view.copy(nil)
        XCTAssertEqual(UIPasteboard.general.string, "需要复制的片段")
    }

    func testProvisionalStreamingParagraphMatchesFullAttributedTextAndWrapping() {
        let optimized = MessageTextView()
        let full = MessageTextView()
        var text = String(repeating: "Long answer with 中文, accents and emoji 🌿. ", count: 90)
        optimized.apply(content: .provisionalStreamingParagraph(text), style: style)
        full.apply(content: provisionalMarkdown(text), style: style)
        assertSameTextLayout(optimized, full)

        let updates: [(suffix: String, appendSeparately: Bool)] = [
            ("换行边界 near the edge ", true),
            ("👩", true), ("\u{200D}💻", false),
            (" café", true), ("\u{301}", false),
            (" العربية", true),
            (" 🇨", true), ("🇳", false),
            (" \r", true), ("\n", false),
        ]
        for (suffix, appendSeparately) in updates {
            let previousAppends = optimized.provisionalAppendCountForTesting
            text += suffix
            optimized.apply(content: .provisionalStreamingParagraph(text), style: style)
            full.apply(content: provisionalMarkdown(text), style: style)
            XCTAssertEqual(optimized.provisionalAppendCountForTesting, previousAppends + (appendSeparately ? 1 : 0))
            assertSameTextLayout(optimized, full, context: suffix.debugDescription)
        }
    }

    func testProvisionalStreamingParagraphRebuildsOnRewriteStyleAndMarkdown() throws {
        let view = MessageTextView()
        let full = MessageTextView()
        view.apply(content: .provisionalStreamingParagraph("Café 🌿"), style: style)
        // A canonically equivalent prefix may have different byte offsets.
        let rewritten = "Cafe\u{301} 🌿 tail"
        view.apply(content: .provisionalStreamingParagraph(rewritten), style: style)
        full.apply(content: provisionalMarkdown(rewritten), style: style)
        assertSameTextLayout(view, full)

        let enlarged = MessageTextStyle(markdown: .make(role: .assistant, colorScheme: .dark, fontScale: 1.25))
        let enlargedText = rewritten + " continued"
        view.apply(content: .provisionalStreamingParagraph(enlargedText), style: enlarged)
        full.apply(content: provisionalMarkdown(enlargedText), style: enlarged)
        assertSameTextLayout(view, full)

        let markdownContent = MessageTextContent.markdown(MarkdownParser.shared.parse(
            enlargedText + " with [a link](https://example.com).\n\n```swift\nlet value = 1\n```"
        ).blocks)
        view.apply(content: markdownContent, style: enlarged)
        full.apply(content: markdownContent, style: enlarged)
        assertSameTextLayout(view, full, comparesCodeHeader: true)
        let linkRange = (view.textStorage.string as NSString).range(of: "a link")
        XCTAssertNotEqual(linkRange.location, NSNotFound)
        if linkRange.location != NSNotFound {
            let previewURL = try XCTUnwrap(view.textStorage.attribute(.link, at: linkRange.location, effectiveRange: nil) as? URL)
            XCTAssertEqual(previewURL, URL(string: "https://example.com"))
        }
        XCTAssertEqual(view.provisionalAppendCountForTesting, 0)
    }

    func testProvisionalStreamingParagraphUsesFullUpdateDuringMenuAndSelection() {
        let view = MessageTextView()
        let initial = "正文里有 🌿 和需要复制的片段。"
        view.apply(content: .provisionalStreamingParagraph(initial), style: style)
        view.frame = CGRect(x: 0, y: 0, width: 360, height: 200)
        let window = host(view)
        defer {
            view.resignFirstResponder()
            window.isHidden = true
        }

        let interaction = UIEditMenuInteraction(delegate: view)
        let configuration = UIEditMenuConfiguration(identifier: nil, sourcePoint: .zero)
        view.editMenuInteraction(interaction, willPresentMenuFor: configuration, animator: ImmediateMenuAnimator())
        let whileMenu = initial + " 菜单显示时追加。"
        view.apply(content: .provisionalStreamingParagraph(whileMenu), style: style)
        view.editMenuInteraction(interaction, willDismissMenuFor: configuration, animator: ImmediateMenuAnimator())

        view.beginSelection()
        let selection = (initial as NSString).range(of: "需要复制的片段")
        view.selectedRange = selection
        let whileSelecting = whileMenu + " 选中文本时继续追加。"
        view.apply(content: .provisionalStreamingParagraph(whileSelecting), style: style)
        XCTAssertEqual(view.provisionalAppendCountForTesting, 0)
        XCTAssertTrue(view.isSelectingMessageText)
        XCTAssertEqual(view.selectedRange, selection)
        XCTAssertEqual(view.textStorage.string, whileSelecting)
        view.copy(nil)
        XCTAssertEqual(UIPasteboard.general.string, "需要复制的片段")
    }

    func testProvisionalStreamingParagraphReportsNativeRenderingCost() {
        let paragraph = "A long paragraph about measuring rendering cost, with ordinary text and 中文. "
        for targetBytes in [4_096, 32_768, 131_072] {
            let initial = String(repeating: paragraph, count: targetBytes / paragraph.utf8.count + 1)
            let updates = (0...18).map { index in
                initial + String(repeating: " Another few words.", count: index)
            }
            let baseline = updates.map(provisionalMarkdown)
            let candidate = updates.map(MessageTextContent.provisionalStreamingParagraph)
            _ = streamingParagraphTimings(baseline, expectedAppends: 0)
            _ = streamingParagraphTimings(candidate, expectedAppends: updates.count - 1)
            var fullSamples: [StreamingParagraphTiming] = []
            var appendSamples: [StreamingParagraphTiming] = []
            for round in 0..<4 {
                for useAppend in [round.isMultiple(of: 2), !round.isMultiple(of: 2)] {
                    if useAppend {
                        appendSamples += streamingParagraphTimings(candidate, expectedAppends: updates.count - 1)
                    } else {
                        fullSamples += streamingParagraphTimings(baseline, expectedAppends: 0)
                    }
                }
            }
            print("TextKit streaming bytes=\(initial.utf8.count) samples=\(fullSamples.count) full=\(summarize(fullSamples)) append=\(summarize(appendSamples))")
        }
    }

    private func provisionalMarkdown(_ text: String) -> MessageTextContent {
        let inline = MarkdownInlineText(attributed: AttributedString(text), plain: text, hasFormatting: false)
        return .markdown([MarkdownBlock(id: 0, sourceByteRange: 0..<text.utf8.count, kind: .paragraph(inline))])
    }

    private func assertSameTextLayout(
        _ optimized: MessageTextView, _ full: MessageTextView,
        comparesCodeHeader: Bool = false, context: String = "",
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertTrue(optimized.textStorage.string.utf8.elementsEqual(full.textStorage.string.utf8), context, file: file, line: line)
        if comparesCodeHeader {
            let range = (full.textStorage.string as NSString).range(of: "\u{FFFC}")
            XCTAssertNotEqual(range.location, NSNotFound, file: file, line: line)
            if range.location != NSNotFound {
                let actual = NSMutableAttributedString(attributedString: optimized.textStorage)
                let expected = NSMutableAttributedString(attributedString: full.textStorage)
                let actualHeader = actual.attribute(.attachment, at: range.location, effectiveRange: nil) as? NSTextAttachment
                let expectedHeader = expected.attribute(.attachment, at: range.location, effectiveRange: nil) as? NSTextAttachment
                XCTAssertNotNil(actualHeader, file: file, line: line)
                XCTAssertNotNil(expectedHeader, file: file, line: line)
                XCTAssertEqual(actualHeader?.bounds, expectedHeader?.bounds, file: file, line: line)
                actual.removeAttribute(.attachment, range: range)
                expected.removeAttribute(.attachment, range: range)
                XCTAssertTrue(actual.isEqual(to: expected), file: file, line: line)
            }
        } else {
            XCTAssertTrue(optimized.textStorage.isEqual(to: full.textStorage), context, file: file, line: line)
        }
        let widths: [CGFloat] = [580, 180, 360, 580]
        for width in widths {
            XCTAssertEqual(optimized.measuredSize(width: width, fillsWidth: true), full.measuredSize(width: width, fillsWidth: true), file: file, line: line)
            XCTAssertEqual(
                optimized.layoutManager.usedRect(for: optimized.textContainer),
                full.layoutManager.usedRect(for: full.textContainer), file: file, line: line
            )
        }
    }

    private struct StreamingParagraphTiming {
        let apply: TimeInterval
        let layout: TimeInterval
    }

    private func streamingParagraphTimings(
        _ inputs: [MessageTextContent], expectedAppends: Int
    ) -> [StreamingParagraphTiming] {
        let view = MessageTextView()
        view.apply(content: inputs[0], style: style)
        _ = view.measuredSize(width: 360, fillsWidth: true)
        let textStyle = style
        let timings = inputs.dropFirst().map { input in
            let start = ProcessInfo.processInfo.systemUptime
            view.apply(content: input, style: textStyle)
            let applied = ProcessInfo.processInfo.systemUptime
            _ = view.measuredSize(width: 360, fillsWidth: true)
            return StreamingParagraphTiming(apply: applied - start, layout: ProcessInfo.processInfo.systemUptime - applied)
        }
        XCTAssertEqual(view.provisionalAppendCountForTesting, expectedAppends)
        return timings
    }

    private func summarize(_ timings: [StreamingParagraphTiming]) -> String {
        func percentile(_ fraction: Double, _ values: [TimeInterval]) -> Double {
            let sorted = values.sorted()
            return sorted[max(0, Int(ceil(fraction * Double(sorted.count))) - 1)] * 1_000
        }
        let totals = timings.map { $0.apply + $0.layout }
        return String(
            format: "applyP50=%.3fms layoutP50=%.3fms totalP50=%.3fms totalP95=%.3fms",
            percentile(0.5, timings.map(\.apply)), percentile(0.5, timings.map(\.layout)),
            percentile(0.5, totals), percentile(0.95, totals)
        )
    }

    func testReplacingSelectedContentDismissesSelectionInsteadOfCopyingWrongRange() {
        let view = MessageTextView()
        view.apply(.plain("原本选中的文字", style: style), style: style)
        view.frame = CGRect(x: 0, y: 0, width: 360, height: 200)
        let window = host(view)
        defer {
            view.resignFirstResponder()
            window.isHidden = true
        }
        view.beginSelection()
        view.selectedRange = NSRange(location: 2, length: 3)

        view.apply(.plain("已替换正文", style: style), style: style)

        XCTAssertFalse(view.isSelectingMessageText)
        XCTAssertFalse(view.isSelectable)
    }

    func testSelectionCanCrossParagraphListAndCodeWithoutCopyingCodeHeader() {
        let document = markdown("开头正文。\n\n- 列表内容\n\n```swift\nlet value = 1\n```")
        let view = MessageTextView()
        view.apply(document, style: style)
        view.isSelectable = true
        view.selectedRange = NSRange(location: 0, length: view.textStorage.length)
        view.copy(nil)
        XCTAssertEqual(UIPasteboard.general.string, "开头正文。\n•\t列表内容\nlet value = 1")
    }

    func testTwoLineUserPromptAvoidsOrphanAndRespectsExplicitBreak() throws {
        let user = MessageTextStyle(markdown: .make(role: .user, colorScheme: .light))
        let prompt = String(repeating: "山", count: 18)
        let firstLine = String(prompt.prefix(16))
        let width = ceil((firstLine as NSString).size(withAttributes: [.font: user.font()]).width) + 1
        let view = MessageTextView()

        func lineWidths() -> [CGFloat] {
            var widths: [CGFloat] = []
            let glyphs = view.layoutManager.glyphRange(for: view.textContainer)
            view.layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { _, used, _, _, _ in
                widths.append(used.width)
            }
            return widths
        }

        view.apply(content: .plain(prompt), style: user)
        let original = view.measuredSize(width: width, fillsWidth: true)
        let size = view.measuredSize(width: width, fillsWidth: false)
        let lines = lineWidths()
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(size.height, original.height, accuracy: 1)
        XCTAssertLessThan(size.width, width)
        let first = try XCTUnwrap(lines.first)
        let last = try XCTUnwrap(lines.last)
        XCTAssertGreaterThan(last, first / 2, "自动折行不应把最后两个字单独留在下一行")
        XCTAssertEqual(view.textStorage.string, prompt)
        XCTAssertEqual(view.measuredSize(width: width, fillsWidth: false), size)

        let explicit = firstLine + "\n" + String(prompt.suffix(2))
        view.apply(content: .plain(explicit), style: user)
        let manual = view.measuredSize(width: width, fillsWidth: false)
        XCTAssertEqual(lineWidths().count, 2)
        XCTAssertGreaterThan(manual.width, size.width)
        XCTAssertEqual(view.textStorage.string, explicit)
    }

    func testParagraphsAfterTableKeepWrappingAfterWideMeasurement() throws {
        let blocks = MarkdownParser.shared.parse("""
        | 变更 | 状态 |
        | --- | --- |
        | 更新界面 | 已验证 |

        **变更已完成。** 请查看[说明](https://example.com)中列出的步骤，并检查手机竖屏下的表格和文字能否完整显示。

        表格可以横向滚动，但后面的段落要按当前屏幕宽度自然换行。即使测量时使用了比手机更宽的尺寸，这一段的所有文字也应该在屏幕内显示。

        验证结束。
        """).blocks
        let suite = "AfterTableTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = MessageMarkdownBody(blocks: blocks, style: style.markdown)
            .environmentObject(ThemeStore(defaults: defaults))
            .frame(width: 362)
        let controller = UIHostingController(rootView: root)
        controller.safeAreaRegions = []
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 600))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        controller.view.layoutIfNeeded()

        let body = try XCTUnwrap(messageTextView(in: controller.view, containing: "验证结束。"))
        XCTAssertEqual(body.bounds.width, 362, accuracy: 0.5)
        // 最后一次提案比显示区域宽，父视图仍沿用之前的手机布局，不再触发 frame 变化。
        let wide = body.measuredSize(width: 1_600, fillsWidth: true)
        XCTAssertLessThan(wide.height, body.bounds.height)
        let used = body.layoutManager.usedRect(for: body.textContainer)
        XCTAssertEqual(body.textContainer.size.width, body.bounds.width, accuracy: 0.5)
        XCTAssertLessThanOrEqual(used.maxX, body.bounds.width + 0.5)
        XCTAssertEqual(ceil(used.maxY), body.bounds.height, accuracy: 1)
        attachImage(of: controller.view, name: "table-and-wrapped-paragraphs")
    }

    func testSelectableTableHonorsMarkdownColumnAlignment() throws {
        let blocks = MarkdownParser.shared.parse("""
        | 名称 | 数值 | 状态 |
        | :--- | ---: | :---: |
        | A | 42 | ok |
        | B | 1280 | warn |
        """).blocks
        let suite = "MessageTableTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = MessageMarkdownBody(blocks: blocks, style: style.markdown)
            .environmentObject(ThemeStore(defaults: defaults))
            .environment(\.layoutDirection, .leftToRight)
            .frame(width: 308)
        let controller = UIHostingController(rootView: root)
        controller.safeAreaRegions = []
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 344, height: 480))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        controller.view.layoutIfNeeded()

        // 从真实表格取单元格，不能只验证解析器或外层 SwiftUI 的对齐方式。
        func cell(_ value: String, in view: UIView) -> MessageTextView? {
            if let text = view as? MessageTextView, text.textStorage.string == value { return text }
            for child in view.subviews {
                if let found = cell(value, in: child) { return found }
            }
            return nil
        }
        let expectedColumns: [(String, NSTextAlignment)] = [
            ("名称", .left), ("数值", .right), ("状态", .center),
            ("A", .left), ("42", .right), ("ok", .center)
        ]
        for (value, expected) in expectedColumns {
            let text = try XCTUnwrap(cell(value, in: controller.view), value)
            let paragraph = try XCTUnwrap(text.textStorage.attribute(
                .paragraphStyle, at: 0, effectiveRange: nil
            ) as? NSParagraphStyle)
            XCTAssertEqual(paragraph.alignment, expected, value)
        }
        let number = try XCTUnwrap(cell("1280", in: controller.view))
        number.beginSelection()
        defer { _ = number.resignFirstResponder() }
        number.selectedRange = NSRange(location: 0, length: 2)
        XCTAssertTrue(number.isSelectingMessageText)
        XCTAssertEqual(number.selectedRange, NSRange(location: 0, length: 2))
    }

    func testNestedCodeHeaderTracksListIndentAndPreservesSource() throws {
        let document = markdown("""
        - 示例

          ```swift
          let answer = 42
          ```
        """)
        let view = MessageTextView()
        view.apply(document, style: style)
        let size = view.measuredSize(width: 320, fillsWidth: true)
        view.frame = CGRect(origin: .zero, size: size)
        let window = host(view)
        defer { window.isHidden = true }
        view.layoutIfNeeded()

        let block = try XCTUnwrap(document.codeBlocks.first)
        let list = try XCTUnwrap(document.text.attribute(
            .paragraphStyle, at: 0, effectiveRange: nil
        ) as? NSParagraphStyle)
        let code = try XCTUnwrap(document.text.attribute(
            .paragraphStyle, at: block.range.location, effectiveRange: nil
        ) as? NSParagraphStyle)
        let label = try XCTUnwrap(view.subviews.compactMap { $0 as? UILabel }.first { $0.text == "swift" })
        let copy = try XCTUnwrap(view.subviews.compactMap { $0 as? UIButton }.first {
            $0.accessibilityLabel == L10n.text("ui.copy_code")
        })
        XCTAssertGreaterThan(list.headIndent, 0)
        XCTAssertEqual(block.indent, list.headIndent, accuracy: 1)
        XCTAssertGreaterThan(code.headIndent, list.headIndent)
        XCTAssertEqual(label.frame.minX, code.headIndent, accuracy: 1)
        XCTAssertEqual(label.frame.midY, copy.frame.midY, accuracy: 1)
        XCTAssertLessThanOrEqual(label.frame.maxX, copy.frame.minX + 1)
        XCTAssertGreaterThanOrEqual(copy.bounds.height, ConversationMetrics.hitTarget)
        XCTAssertEqual(block.text.trimmingCharacters(in: .newlines), "let answer = 42")
        let selected = (document.text.string as NSString).substring(with: block.range)
        XCTAssertEqual(MessageTextSelectionPolicy.copyText(selected), "let answer = 42")
    }

    func testShortUserTextKeepsContentSizedBubble() {
        let view = MessageTextView()
        view.apply(.plain("好的", style: style), style: style)
        let size = view.measuredSize(width: 360, fillsWidth: false)
        XCTAssertLessThan(size.width, 100)
        XCTAssertGreaterThan(size.height, 15)
    }

    func testSelectionFromCodeHeaderStartsAtVisibleWord() {
        let view = MessageTextView()
        view.apply(markdown("```swift\nlet value = 1\n```"), style: style)
        view.frame = CGRect(x: 0, y: 0, width: 360, height: 150)
        let window = host(view)
        defer {
            view.resignFirstResponder()
            window.isHidden = true
        }
        view.beginSelection()
        view.copy(nil)
        XCTAssertEqual(UIPasteboard.general.string, "let")
    }

    func testMessageMenuLiftFollowsPresentationWithoutChangingTextLayout() {
        let view = MessageTextView()
        let document = markdown("正文 **保持排版**，只让消息表面浮起。")
        view.apply(document, style: style)
        let originalSize = view.measuredSize(width: 360, fillsWidth: true)
        let originalText = NSAttributedString(attributedString: view.attributedText)
        var presentations: [Bool] = []
        view.messageActions = MessageTextActions(copyText: "正文", menuPresentationChanged: { presentations.append($0) })
        let interaction = UIEditMenuInteraction(delegate: view)
        let configuration = UIEditMenuConfiguration(identifier: nil, sourcePoint: .zero)

        view.editMenuInteraction(interaction, willPresentMenuFor: configuration, animator: ImmediateMenuAnimator())
        XCTAssertEqual(presentations, [true])
        XCTAssertTrue(view.attributedText.isEqual(to: originalText))
        XCTAssertEqual(view.measuredSize(width: 360, fillsWidth: true), originalSize)

        view.editMenuInteraction(interaction, willDismissMenuFor: configuration, animator: ImmediateMenuAnimator())
        XCTAssertEqual(presentations, [true, false])
        XCTAssertFalse(view.isSelectingMessageText)
    }

    func testEnteringSelectionSettlesLiftAndDoesNotLiftFragmentMenu() {
        let view = MessageTextView()
        view.apply(.plain("选择正文片段", style: style), style: style)
        view.frame = CGRect(x: 0, y: 0, width: 360, height: 150)
        let window = host(view)
        defer {
            view.resignFirstResponder()
            window.isHidden = true
        }
        var presentations: [Bool] = []
        view.messageActions = MessageTextActions(copyText: "选择正文片段", menuPresentationChanged: { presentations.append($0) })
        let interaction = UIEditMenuInteraction(delegate: view)
        let configuration = UIEditMenuConfiguration(identifier: nil, sourcePoint: .zero)

        view.editMenuInteraction(interaction, willPresentMenuFor: configuration, animator: ImmediateMenuAnimator())
        view.beginSelection()
        view.editMenuInteraction(interaction, willPresentMenuFor: configuration, animator: ImmediateMenuAnimator())

        XCTAssertEqual(presentations, [true, false])
        XCTAssertTrue(view.isSelectingMessageText)
    }

    func testRemovingMessageViewResetsMenuLift() {
        let view = MessageTextView()
        let window = host(view)
        defer { window.isHidden = true }
        var presentations: [Bool] = []
        view.messageActions = MessageTextActions(copyText: "正文", menuPresentationChanged: { presentations.append($0) })
        view.editMenuInteraction(
            UIEditMenuInteraction(delegate: view),
            willPresentMenuFor: UIEditMenuConfiguration(identifier: nil, sourcePoint: .zero),
            animator: ImmediateMenuAnimator()
        )

        view.removeFromSuperview()

        XCTAssertEqual(presentations, [true, false])
    }

    private final class ImmediateMenuAnimator: NSObject, UIEditMenuInteractionAnimating {
        func addAnimations(_ animations: @escaping () -> Void) { animations() }
        func addCompletion(_ completion: @escaping () -> Void) { completion() }
    }

    func testMenuLiftMovesOnlyDisplayAndRespectsReducedMotion() async throws {
        let resting = try await liftedTextFrame(isPresented: false, reduceMotion: false)
        let lifted = try await liftedTextFrame(isPresented: true, reduceMotion: false)
        let reduced = try await liftedTextFrame(isPresented: true, reduceMotion: true)

        XCTAssertLessThan(lifted.minY, resting.minY)
        XCTAssertGreaterThan(lifted.width, resting.width)
        XCTAssertLessThanOrEqual(lifted.width - resting.width, 8.1)
        XCTAssertEqual(reduced.minY, resting.minY, accuracy: 0.1)
        XCTAssertEqual(reduced.width, resting.width, accuracy: 0.1)
    }

    private func liftedTextFrame(isPresented: Bool, reduceMotion: Bool) async throws -> CGRect {
        let suite = "MessageMenuLiftTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = MessagePlainText(text: "消息浮起时保持原有排版。", style: style.markdown, fillsWidth: true)
            .frame(width: 300, height: 60)
            .modifier(MessageMenuLift(isPresented: isPresented, role: .assistant, reduceMotion: reduceMotion))
            .environmentObject(ThemeStore(defaults: defaults))
        let controller = UIHostingController(rootView: root)
        controller.safeAreaRegions = []
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        controller.view.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 100_000_000)
        controller.view.layoutIfNeeded()
        let textView = try XCTUnwrap(messageTextView(in: controller.view))
        return textView.convert(textView.bounds, to: window)
    }

    private func messageTextView(in view: UIView, containing fragment: String? = nil) -> MessageTextView? {
        if let text = view as? MessageTextView, fragment.map({ text.textStorage.string.contains($0) }) ?? true {
            return text
        }
        return view.subviews.lazy.compactMap { self.messageTextView(in: $0, containing: fragment) }.first
    }

    private func markdown(_ source: String) -> MessageTextDocument {
        .markdown(MarkdownParser.shared.parse(source).blocks, style: style)
    }

    private func host(_ view: UIView) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        let controller = UIViewController()
        controller.view.backgroundColor = .systemBackground
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.addSubview(view)
        controller.view.layoutIfNeeded()
        return window
    }

    private func attachImage(of view: UIView, name: String) {
        let image = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
            UIColor.systemBackground.setFill()
            UIRectFill(view.bounds)
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
