import SwiftUI
import UIKit

extension NSAttributedString.Key {
    /// 行内代码背景由自定义 LayoutManager 按字形边界绘制圆角胶囊，避免 UIKit 默认 `.backgroundColor`
    /// 在列表项续行把阴影铺满整个左侧 `headIndent` 空白槽。
    static let mimiInlineCodeBackground = NSAttributedString.Key("com.mimi.inlineCodeBackground")
}

enum MessageTextContent: Equatable {
    case plain(String)
    case markdown([MarkdownBlock])
    case foldedDiffCodeBlock(language: String?, displayedCode: String, fullCode: String)
    case provisionalStreamingParagraph(String)
    case attributed(NSAttributedString)

    func document(style: MessageTextStyle) -> MessageTextDocument {
        switch self {
        case let .plain(text): return .plain(text, style: style)
        case let .markdown(blocks): return .markdown(blocks, style: style)
        case let .foldedDiffCodeBlock(language, displayedCode, fullCode):
            return .codeBlock(language: language, displayedCode: displayedCode, copyCode: fullCode, style: style)
        case let .provisionalStreamingParagraph(text):
            return MessageTextDocument(text: style.unformattedMarkdownParagraph(text), codeBlocks: [])
        case let .attributed(text): return MessageTextDocument(text: text, codeBlocks: [])
        }
    }
}

struct MessageTextDocument {
    struct CodeBlock {
        static let inset: CGFloat = 12
        let headerHeight: CGFloat

        let indent: CGFloat
        let range: NSRange
        let text: String
        let language: String?
    }

    struct FoldableDiffBlock: Equatable {
        let blockID: Int
        let language: String?
        let folding: ConversationFoldedOutput

        func textContent(isExpanded: Bool) -> MessageTextContent {
            .foldedDiffCodeBlock(
                language: language,
                displayedCode: folding.displayedText(isExpanded: isExpanded),
                fullCode: folding.fullText
            )
        }
    }

    let text: NSAttributedString
    let codeBlocks: [CodeBlock]

    static func plain(_ text: String, style: MessageTextStyle) -> Self {
        Self(text: NSAttributedString(string: text, attributes: style.attributes()), codeBlocks: [])
    }

    static func markdown(_ blocks: [MarkdownBlock], style: MessageTextStyle) -> Self {
        var builder = MessageTextDocumentBuilder(style: style)
        builder.append(blocks)
        return Self(text: builder.text, codeBlocks: builder.codeBlocks)
    }

    static func foldableDiffBlock(for block: MarkdownBlock) -> FoldableDiffBlock? {
        guard case .codeBlock(let language, let code) = block.kind,
              ConversationOutputFoldingPolicy.isDiffLanguage(language)
                  || ConversationOutputFoldingPolicy.containsUnifiedDiffHunk(code) else {
            return nil
        }
        let folding = ConversationOutputFoldingPolicy.evaluate(code, kind: .diff)
        guard folding.isFoldable else {
            return nil
        }
        return FoldableDiffBlock(blockID: block.id, language: language, folding: folding)
    }

    static func codeBlock(
        language: String?,
        displayedCode: String,
        copyCode: String? = nil,
        style: MessageTextStyle
    ) -> Self {
        var builder = MessageTextDocumentBuilder(style: style)
        builder.appendCode(displayedCode, language: language, copyText: copyCode, indent: 0)
        return Self(text: builder.text, codeBlocks: builder.codeBlocks)
    }

    static func foldedDiffCodeBlock(
        language: String?,
        code: String,
        isExpanded: Bool,
        style: MessageTextStyle
    ) -> (document: Self, folding: ConversationFoldedOutput) {
        let folding = ConversationOutputFoldingPolicy.evaluate(code, kind: .diff)
        let displayedCode = folding.displayedText(isExpanded: isExpanded)
        return (
            codeBlock(
                language: language,
                displayedCode: displayedCode,
                copyCode: folding.fullText,
                style: style
            ),
            folding
        )
    }
}

struct MessageTextStyle: Equatable {
    let markdown: MarkdownStyle
    var fontPreset: ThemeUIFontPreset = .system
    var codeFontPreset: ThemeCodeFontPreset = .systemMono

    var foreground: UIColor { UIColor(markdown.textColor) }
    var secondaryForeground: UIColor { UIColor(markdown.secondaryColor) }
    var linkColor: UIColor { UIColor(markdown.linkColor) }

    func headingFont(level: Int) -> UIFont {
        font(size: markdown.headingSize(level: level), weight: level <= 2 ? .bold : .semibold)
    }

    func listMarkerFont(ordered: Bool) -> UIFont {
        if ordered && fontPreset == .system {
            return .monospacedDigitSystemFont(ofSize: markdown.scaled(markdown.bodySize), weight: .regular)
        }
        return font(weight: ordered ? .regular : .semibold)
    }

    /// 序号/符号列宽按同列表最大标记字形宽度自适应，同时保留 30pt（有序）/ 22pt（无序）最小基线，
    /// 避免三位序号（如 `100.`）或大字号下超出 tabStop 把正文挤到下一行。
    func resolvedListMarkerWidth(markers: [String], ordered: Bool) -> CGFloat {
        let baseWidth: CGFloat = ordered ? 30 : 22
        let numberFont = listMarkerFont(ordered: true)
        let symbolFont = listMarkerFont(ordered: false)
        let maxGlyphWidth = markers.reduce(CGFloat(0)) { currentMax, marker in
            let font = marker.last == "." ? numberFont : symbolFont
            let width = (marker as NSString).size(withAttributes: [.font: font]).width
            return max(currentMax, width)
        }
        return max(baseWidth, ceil(maxGlyphWidth) + markerGap)
    }

    private var markerGap: CGFloat { max(6, ceil(markdown.scaled(6))) }

    // 保持正文与续行的位置，数字按句点右对齐，圆点和复选框共用一条中线。
    func listMarkerOffset(_ marker: String, font: UIFont, columnWidth: CGFloat) -> CGFloat {
        let glyphWidth = (marker as NSString).size(withAttributes: [.font: font]).width
        let spare = max(0, columnWidth - markerGap - ceil(glyphWidth))
        return marker.last == "." ? spare : spare / 2
    }

    func font(size: CGFloat? = nil, weight: UIFont.Weight = .regular, code: Bool = false) -> UIFont {
        let pointSize = markdown.scaled(size ?? markdown.bodySize)
        if code {
            return codeFontPreset.uiFont(size: pointSize, weight: weight)
        }
        let font = UIFont.systemFont(ofSize: pointSize, weight: weight)
        let design: UIFontDescriptor.SystemDesign
        switch fontPreset {
        case .system: design = .default
        case .rounded: design = .rounded
        case .serif: design = .serif
        }
        return font.fontDescriptor.withDesign(design).map { UIFont(descriptor: $0, size: pointSize) } ?? font
    }

    func attributes(
        font: UIFont? = nil,
        foreground: UIColor? = nil,
        indent: CGFloat = 0,
        spacingBefore: CGFloat = 0,
        spacingAfter: CGFloat? = nil,
        alignment: NSTextAlignment = .natural
    ) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineSpacing = markdown.textLineSpacing
        paragraph.paragraphSpacingBefore = spacingBefore
        paragraph.paragraphSpacing = spacingAfter ?? markdown.blockSpacing
        paragraph.firstLineHeadIndent = indent
        paragraph.headIndent = indent
        return [.font: font ?? self.font(), .foregroundColor: foreground ?? self.foreground, .paragraphStyle: paragraph]
    }

    func inline(
        _ inline: MarkdownInlineText,
        font: UIFont? = nil,
        indent: CGFloat = 0,
        spacingBefore: CGFloat = 0,
        spacingAfter: CGFloat? = nil,
        alignment: NSTextAlignment = .natural
    ) -> NSAttributedString {
        let result = NSMutableAttributedString(string: "")
        for run in inline.attributed.runs {
            var runFont = font ?? self.font()
            var attributes = attributes(
                font: runFont,
                indent: indent,
                spacingBefore: spacingBefore,
                spacingAfter: spacingAfter,
                alignment: alignment
            )
            let intent = run.inlinePresentationIntent
            if intent?.contains(.code) == true {
                runFont = self.font(size: 15, code: true)
                // 行内代码沿用正文前景。部分浅色主题的围栏代码底色很深，不能直接挪给行内文字。
                attributes[.mimiInlineCodeBackground] = foreground.withAlphaComponent(0.075)
            }
            var traits = runFont.fontDescriptor.symbolicTraits
            if intent?.contains(.stronglyEmphasized) == true { traits.insert(.traitBold) }
            if intent?.contains(.emphasized) == true { traits.insert(.traitItalic) }
            if let descriptor = runFont.fontDescriptor.withSymbolicTraits(traits) {
                runFont = UIFont(descriptor: descriptor, size: runFont.pointSize)
            }
            attributes[.font] = runFont
            if intent?.contains(.strikethrough) == true { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = run.link {
                attributes[.link] = link
                attributes[.foregroundColor] = linkColor
                if markdown.underlinesLinks { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            }
            result.append(NSAttributedString(string: String(inline.attributed[run.range].characters), attributes: attributes))
        }
        return result
    }

    func unformattedMarkdownParagraph(_ text: String) -> NSAttributedString {
        inline(MarkdownInlineText(attributed: AttributedString(text), plain: text, hasFormatting: false))
    }
}

private struct MessageTextDocumentBuilder {
    let style: MessageTextStyle
    let text = NSMutableAttributedString(string: "")
    var codeBlocks: [MessageTextDocument.CodeBlock] = []

    mutating func append(_ blocks: [MarkdownBlock], indent: CGFloat = 0) {
        for block in blocks {
            append(block, indent: indent)
        }
    }

    private mutating func append(_ block: MarkdownBlock, indent: CGFloat) {
        switch block.kind {
        case .paragraph(let inline):
            appendParagraph(style.inline(inline, indent: indent))
        case .heading(let level, let inline):
            // 章节标题保持上宽下紧：非首段增加前段距与上文分离，下段距收紧以归属紧随内容。
            let spacingBefore: CGFloat = text.length > 0 ? (level <= 2 ? 10 : 6) : 0
            let spacingAfter: CGFloat = min(style.markdown.blockSpacing, 6)
            appendParagraph(style.inline(
                inline,
                font: style.headingFont(level: level),
                indent: indent,
                spacingBefore: spacingBefore,
                spacingAfter: spacingAfter
            ))
        case .bulletList(let items, let tight):
            appendList(items, start: nil, tight: tight, indent: indent)
        case .orderedList(let start, let items, let tight):
            appendList(items, start: start, tight: tight, indent: indent)
        case .taskList(let items):
            let markers = items.map { $0.checked ? "☑" : "☐" }
            let markerWidth = style.resolvedListMarkerWidth(markers: markers, ordered: false)
            for (index, item) in items.enumerated() {
                appendListItem(
                    item.blocks,
                    marker: markers[index],
                    markerWidth: markerWidth,
                    tight: index + 1 < items.count || item.blocks.count > 1,
                    indent: indent
                )
            }
        case .codeBlock(let language, let code):
            appendCode(code, language: language, indent: indent)
        case .table, .image, .blockquote, .proposedPlan, .thematicBreak:
            break
        }
    }

    private func appendParagraph(_ paragraph: NSAttributedString) {
        if text.length > 0 {
            var separatorAttributes = text.attributes(at: text.length - 1, effectiveRange: nil)
            separatorAttributes.removeValue(forKey: .mimiInlineCodeBackground)
            separatorAttributes.removeValue(forKey: .backgroundColor)
            text.append(NSAttributedString(string: "\n", attributes: separatorAttributes))
        }
        text.append(paragraph)
    }

    private mutating func appendList(_ items: [MarkdownListItem], start: Int?, tight: Bool, indent: CGFloat) {
        let markers = items.enumerated().map { index, item in
            item.checkbox.map { $0 ? "☑" : "☐" } ?? start.map { "\($0 + index)." } ?? "•"
        }
        let isOrdered = start != nil && markers.contains { $0.last == "." }
        let markerWidth = style.resolvedListMarkerWidth(markers: markers, ordered: isOrdered)
        for (index, item) in items.enumerated() {
            // 紧凑间距只用于列表内部，最后一项与后续正文之间恢复完整段距。
            appendListItem(
                item.blocks,
                marker: markers[index],
                markerWidth: markerWidth,
                tight: tight && index + 1 < items.count,
                indent: indent
            )
        }
    }

    private mutating func appendListItem(
        _ blocks: [MarkdownBlock],
        marker: String,
        markerWidth: CGFloat,
        tight: Bool,
        indent: CGFloat
    ) {
        let isOrdered = marker.last == "."
        let markerColor: UIColor = marker == "☑" ? style.linkColor : style.secondaryForeground
        let markerFont = style.listMarkerFont(ordered: isOrdered)
        let markerAttributes = style.attributes(
            font: markerFont,
            foreground: markerColor,
            indent: indent
        )
        if case .paragraph(let inline) = blocks.first?.kind {
            let item = NSMutableAttributedString(string: marker + "\t", attributes: markerAttributes)
            item.append(style.inline(inline))
            let paragraph = NSMutableParagraphStyle()
            paragraph.firstLineHeadIndent = indent + style.listMarkerOffset(marker, font: markerFont, columnWidth: markerWidth)
            paragraph.headIndent = indent + markerWidth
            paragraph.tabStops = [NSTextTab(textAlignment: .left, location: indent + markerWidth)]
            paragraph.lineSpacing = style.markdown.textLineSpacing
            paragraph.paragraphSpacing = tight ? style.markdown.textLineSpacing : style.markdown.blockSpacing
            item.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: item.length))
            appendParagraph(item)
            append(Array(blocks.dropFirst()), indent: indent + markerWidth)
        } else {
            appendParagraph(NSAttributedString(string: marker, attributes: markerAttributes))
            append(blocks, indent: indent + markerWidth)
        }
    }

    mutating func appendCode(_ code: String, language: String?, copyText: String? = nil, indent: CGFloat) {
        // 代码仍是同一份可选文字。页眉用无文字附件留位，复制时不混入语言标签和按钮。
        let header = NSTextAttachment()
        let labelHeight = style.font(size: 13, weight: .medium, code: true).lineHeight
        let headerHeight = max(ConversationMetrics.hitTarget, ceil(labelHeight) + 8)
        header.bounds = CGRect(x: 0, y: 0, width: 1, height: headerHeight)
        let content = NSMutableAttributedString(attachment: header)
        let paragraph = NSMutableParagraphStyle()
        let inset = MessageTextDocument.CodeBlock.inset
        paragraph.firstLineHeadIndent = indent + inset
        paragraph.headIndent = indent + inset
        paragraph.tailIndent = -inset
        paragraph.lineSpacing = 1.5
        paragraph.paragraphSpacing = 0
        let attributes: [NSAttributedString.Key: Any] = [
            .font: style.font(size: 15, code: true),
            .foregroundColor: UIColor(style.markdown.codeForeground),
            .paragraphStyle: paragraph
        ]
        content.append(NSAttributedString(string: "\n" + code.trimmingCharacters(in: .newlines), attributes: attributes))
        content.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: content.length))
        let lastParagraph = paragraph.mutableCopy() as! NSMutableParagraphStyle
        lastParagraph.paragraphSpacing = style.markdown.blockSpacing + 10
        let lastLine = (content.string as NSString).paragraphRange(for: NSRange(location: content.length - 1, length: 0))
        content.addAttribute(.paragraphStyle, value: lastParagraph, range: lastLine)
        appendParagraph(content)
        codeBlocks.append(.init(
            headerHeight: headerHeight,
            indent: indent,
            range: NSRange(location: text.length - content.length, length: content.length),
            text: copyText ?? code,
            language: language
        ))
    }
}
