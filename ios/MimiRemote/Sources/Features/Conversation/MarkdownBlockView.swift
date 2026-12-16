import SwiftUI
import UIKit

struct MarkdownBlockView: View {
    @Environment(\.layoutDirection) private var layoutDirection
    @EnvironmentObject private var themeStore: ThemeStore
    let block: MarkdownBlock
    let style: MarkdownStyle
    var selectable = false
    var blockPath: [Int] = []

    private enum ListMetrics {
        // 有序列表另按最大序号测量宽度，与可选正文共用悬挂缩进。
        static let markerContentSpacing: CGFloat = 6
        static let bulletMarkerWidth: CGFloat = 16
        static let taskMarkerWidth: CGFloat = 20
    }

    var body: some View {
        blockView(block)
    }

    @ViewBuilder
    private func blockView(_ block: MarkdownBlock) -> some View {
        switch block.kind {
        case let .paragraph(inline):
            inlineText(inline)
        case let .heading(level, inline):
            inlineText(inline, font: style.headingFont(level: level), headingLevel: level)
                .padding(.top, level <= 2 ? 4 : 2)
        case let .bulletList(items, tight):
            listStack(items: items, tight: tight) { _, item in
                if let checked = item.checkbox {
                    taskCheckbox(checked, width: ListMetrics.taskMarkerWidth)
                } else {
                    Text("•")
                        .font(style.bodyFont.weight(.semibold))
                        .foregroundStyle(style.secondaryColor)
                        .frame(width: ListMetrics.bulletMarkerWidth, alignment: .trailing)
                }
            }
        case let .orderedList(start, items, tight):
            // 序号使用等宽数字，最长的末项即可决定整列宽度。
            let last = start + max(0, items.count - 1)
            let markerWidth = textStyle.resolvedListMarkerWidth(markers: ["\(last)."], ordered: true)
                - ListMetrics.markerContentSpacing
            listStack(items: items, tight: tight) { index, item in
                if let checked = item.checkbox {
                    taskCheckbox(checked, width: markerWidth)
                } else {
                    Text("\(start + index).")
                        .font(style.bodyFont)
                        .foregroundStyle(style.secondaryColor)
                        .monospacedDigit()
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(minWidth: markerWidth, alignment: .trailing)
                }
            }
        case let .taskList(items):
            taskList(items)
        case let .blockquote(blocks):
            blockquote(blocks)
        case let .codeBlock(language, code):
            if selectable {
                MessageSelectableText(content: .markdown([block]), style: textStyle)
            } else {
                codeBlock(language: language, code: code)
            }
        case let .proposedPlan(blocks, isComplete):
            proposedPlan(blocks: blocks, isComplete: isComplete)
        case let .image(reference):
            ConversationImagePreview(
                source: .markdown(reference.source),
                title: reference.displayText,
                style: style,
                blockPath: blockPath
            )
        case let .table(header, rows, alignments):
            table(header: header, rows: rows, alignments: alignments)
        case .thematicBreak:
            Divider()
                .overlay(style.dividerColor)
        }
    }

    @ViewBuilder
    private func inlineText(
        _ inline: MarkdownInlineText,
        font: Font? = nil,
        headingLevel: Int? = nil,
        bold: Bool = false,
        column: MarkdownColumnAlignment? = nil
    ) -> some View {
        if selectable {
            let nativeFont = headingLevel.map { textStyle.headingFont(level: $0) } ?? textStyle.font(weight: bold ? .semibold : .regular)
            MessageSelectableText(
                content: .attributed(textStyle.inline(
                    inline, font: nativeFont, alignment: nativeAlignment(for: column)
                )),
                style: textStyle,
                fillsWidth: column != nil
            )
        } else {
            let text = Text(styledInlineText(inline))
                .font(font ?? style.bodyFont)
                .foregroundStyle(style.textColor)
                .tint(style.linkColor)
                .lineSpacing(style.textLineSpacing)
                .fixedSize(horizontal: false, vertical: true)

            switch column {
            case .trailing:
                text.multilineTextAlignment(.trailing).frame(maxWidth: .infinity, alignment: .trailing)
            case .center:
                text.multilineTextAlignment(.center).frame(maxWidth: .infinity)
            case .leading:
                text.frame(maxWidth: .infinity, alignment: .leading)
            case nil:
                text
            }
        }
    }

    private var textStyle: MessageTextStyle {
        MessageTextStyle(markdown: style, fontPreset: themeStore.uiFontPreset, codeFontPreset: themeStore.codeFontPreset)
    }

    private func styledInlineText(_ inline: MarkdownInlineText) -> AttributedString {
        var attributed = inline.attributed
        // MarkdownParser 用 inlinePresentationIntent 标记行内 code；显式覆盖 code run
        // 的字体，才能让行内代码与 fenced code 一样从原先的 14pt 提升到 15pt。
        for run in attributed.runs where run.inlinePresentationIntent?.contains(.code) == true {
            attributed[run.range].font = style.codeFont
        }
        if style.underlinesLinks {
            for run in attributed.runs where run.link != nil {
                attributed[run.range].underlineStyle = .single
            }
        }
        return attributed
    }

    private func listStack<Marker: View>(
        items: [MarkdownListItem],
        tight: Bool,
        @ViewBuilder marker: @escaping (Int, MarkdownListItem) -> Marker
    ) -> some View {
        VStack(alignment: .leading, spacing: tight ? style.textLineSpacing : style.blockSpacing) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                HStack(alignment: .top, spacing: ListMetrics.markerContentSpacing) {
                    marker(index, item)
                    VStack(alignment: .leading, spacing: tight ? 3 : style.blockSpacing) {
                        ForEach(Array(item.blocks.enumerated()), id: \.element.id) { childIndex, child in
                            MarkdownBlockView(
                                block: child,
                                style: style,
                                selectable: selectable,
                                blockPath: blockPath + [index, childIndex]
                            )
                        }
                    }
                }
            }
        }
    }

    private func taskList(_ items: [MarkdownTaskListItem]) -> some View {
        VStack(alignment: .leading, spacing: style.textLineSpacing) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                HStack(alignment: .top, spacing: ListMetrics.markerContentSpacing) {
                    taskCheckbox(item.checked, width: ListMetrics.taskMarkerWidth)

                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(item.blocks.enumerated()), id: \.element.id) { childIndex, child in
                            MarkdownBlockView(
                                block: child,
                                style: style,
                                selectable: selectable,
                                blockPath: blockPath + [index, childIndex]
                            )
                        }
                    }
                }
            }
        }
    }

    private func taskCheckbox(_ checked: Bool, width: CGFloat = 20) -> some View {
        Image(systemName: checked ? "checkmark.square.fill" : "square")
            .font(style.bodyFont)
            .foregroundStyle(checked ? style.linkColor : style.secondaryColor)
            .frame(width: width, alignment: .trailing)
    }

    private func blockquote(_ blocks: [MarkdownBlock]) -> some View {
        Group {
            if selectable {
                MessageMarkdownBody(blocks: blocks, style: style, blockPathPrefix: blockPath)
            } else {
                VStack(alignment: .leading, spacing: style.blockSpacing) {
                    ForEach(Array(blocks.enumerated()), id: \.element.id) { childIndex, child in
                        MarkdownBlockView(block: child, style: style, blockPath: blockPath + [childIndex])
                    }
                }
            }
        }
        .padding(.leading, 14)
        .padding(.vertical, 2)
        .overlay(alignment: .leading) {
            Capsule()
                .fill(style.quoteBar)
                .frame(width: 2)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func codeBlock(language: String?, code: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                if let language {
                    Text(language)
                        .font(style.captionFont)
                        .foregroundStyle(style.codeForeground.opacity(0.72))
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                Button {
                    UIPasteboard.general.string = code
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(style.codeForeground.opacity(0.72))
                .help(L10n.text("ui.copy_code"))
                .accessibilityLabel(L10n.text("ui.copy_code"))
            }

            ScrollView(.horizontal, showsIndicators: true) {
                Text(code)
                    .font(style.codeFont)
                    .foregroundStyle(style.codeForeground)
                    .lineSpacing(1.5)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(8)
        .background(style.codeBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func proposedPlan(blocks: [MarkdownBlock], isComplete: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: "list.clipboard")
                    .font(style.captionFont.weight(.semibold))
                    .foregroundStyle(style.linkColor)
                Text(L10n.text("ui.plan"))
                    .font(style.captionFont.weight(.semibold))
                    .foregroundStyle(style.secondaryColor)
                if !isComplete {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(style.linkColor)
                }
            }

            if selectable {
                MessageMarkdownBody(blocks: blocks, style: style, blockPathPrefix: blockPath)
            } else {
                VStack(alignment: .leading, spacing: style.blockSpacing) {
                    ForEach(Array(blocks.enumerated()), id: \.element.id) { childIndex, child in
                        MarkdownBlockView(block: child, style: style, blockPath: blockPath + [childIndex])
                    }
                }
            }
        }
        .padding(9)
        .background(style.planCardBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(style.planCardBorder)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func table(
        header: [MarkdownInlineText],
        rows: [[MarkdownInlineText]],
        alignments: [MarkdownColumnAlignment]
    ) -> some View {
        let widths = tableColumnWidths(header: header, rows: rows)
        return ScrollView(.horizontal, showsIndicators: true) {
            Grid(alignment: .topLeading, horizontalSpacing: 16, verticalSpacing: 10) {
                GridRow {
                    ForEach(header.indices, id: \.self) { index in
                        inlineText(
                            header[index], font: style.bodyFont.weight(.semibold), bold: true,
                            column: index < alignments.count ? alignments[index] : .leading
                        )
                        .frame(width: widths[index])
                    }
                }

                Divider()
                    .overlay(style.textColor.opacity(0.14))
                    .gridCellColumns(max(widths.count, 1))

                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        ForEach(widths.indices, id: \.self) { index in
                            inlineText(
                                index < row.count ? row[index] : .empty,
                                column: index < alignments.count ? alignments[index] : .leading
                            )
                            .frame(width: widths[index])
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(style.tableBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // 三列短值在 284pt 正文宽度内即可读完。长说明先换行，宽表仍然可以横向滚动。
    private func tableColumnWidths(header: [MarkdownInlineText], rows: [[MarkdownInlineText]]) -> [CGFloat] {
        let count = rows.reduce(header.count) { max($0, $1.count) }
        let limit = min(260, style.scaled(224))
        var widths = Array(repeating: min(limit, style.scaled(76)), count: count)
        func measure(_ row: [MarkdownInlineText], font: UIFont) {
            for (index, cell) in row.enumerated() where widths[index] < limit {
                // 极长的日志或 URL 必然换行，只测足以填满列宽的前缀。
                let sample = String(cell.plain.prefix(64))
                let width = (sample as NSString).size(withAttributes: [.font: font]).width
                widths[index] = min(limit, max(widths[index], ceil(width)))
            }
        }
        measure(header, font: textStyle.font(weight: .semibold))
        let font = textStyle.font()
        for row in rows { measure(row, font: font) }
        return widths
    }

    // 可选择文字占满单元格，需要把对齐规则交给 TextKit 的段落样式。
    private func nativeAlignment(for column: MarkdownColumnAlignment?) -> NSTextAlignment {
        switch column {
        case .leading: layoutDirection == .leftToRight ? .left : .right
        case .trailing: layoutDirection == .leftToRight ? .right : .left
        case .center: .center
        case nil: .natural
        }
    }
}

enum ConversationImageSource: Hashable, Identifiable {
    case dataURL(value: String, digest: String)
    case remoteURL(URL)
    case localPath(String)
    case historyMedia(id: String, fallbackPath: String? = nil)
    case unsupported(String)

    var id: String {
        switch self {
        case .dataURL(_, let digest):
            return "data:\(digest)"
        case .remoteURL(let url):
            return "remote:\(url.absoluteString)"
        case .localPath(let path):
            return "local:\(path)"
        case .historyMedia(let id, let path):
            return "historyMedia:\(id)" + (path.map { "#\($0)" } ?? "")
        case .unsupported(let value):
            return "unsupported:\(value)"
        }
    }

    static func input(_ item: CodexAppServerUserInput) -> ConversationImageSource? {
        switch item {
        case .image(let url, _):
            return markdown(url)
        case .localImage(let path, _):
            return .localPath(path.trimmingCharacters(in: .whitespacesAndNewlines))
        case .uploadedFile(let file):
            guard let firstPage = file.pageImageDataURLs.first else {
                return nil
            }
            return markdown(firstPage)
        case .text, .skill, .mention:
            return nil
        }
    }

    static func markdown(_ source: String) -> ConversationImageSource {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .unsupported(source)
        }
        if trimmed.range(of: "data:image/", options: [.anchored, .caseInsensitive]) != nil {
            return .dataURL(value: trimmed, digest: stableDigest(trimmed))
        }
        if let media = historyMediaSource(from: trimmed) {
            return media
        }
        if let localPath = localFilePath(from: trimmed) {
            return .localPath(localPath)
        }
        if let url = URL(string: trimmed),
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            return .remoteURL(url)
        }
        return .unsupported(trimmed)
    }

    private static func localFilePath(from value: String) -> String? {
        if value.hasPrefix("/") {
            return value
        }
        guard let url = URL(string: value),
              url.scheme?.lowercased() == "file",
              !url.path.isEmpty
        else {
            return nil
        }
        return url.path
    }

    private static func historyMediaSource(from value: String) -> Self? {
        let prefix = "agentd-history-media://"
        guard value.hasPrefix(prefix) else {
            return nil
        }
        let parts = String(value.dropFirst(prefix.count)).components(separatedBy: "#path=")
        let id = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return nil }
        let path = parts.count == 2 ? parts[1].removingPercentEncoding.flatMap(localFilePath) : nil
        return .historyMedia(id: id, fallbackPath: path)
    }

    private static func stableDigest(_ value: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(hash, radix: 16)
    }
}

struct ConversationImagePreview: View {
    // 画廊单独加载大图。列表只解码一份适合 3x 屏幕的缩略图。
    static let thumbnailPixels = 1_080
    static let thumbnailHeight: CGFloat = 208
    static let thumbnailWidth: CGFloat = 360

    @EnvironmentObject private var sessionStore: SessionStore

    let source: ConversationImageSource
    let title: String?
    let style: MarkdownStyle
    let statusStyle: MarkdownStyle?
    var maxHeight: CGFloat = 280
    var showsCaption = true
    var fillsAvailableWidth = false
    var contentAlignment: Alignment = .leading
    var contentSizedMaxWidth: CGFloat?
    var blockPath: [Int]?
    var galleryPresentationOverride: ConversationImageGalleryPresentation?

    init(
        source: ConversationImageSource,
        title: String?,
        style: MarkdownStyle,
        statusStyle: MarkdownStyle? = nil,
        maxHeight: CGFloat = 280,
        showsCaption: Bool = true,
        fillsAvailableWidth: Bool = false,
        contentAlignment: Alignment = .leading,
        contentSizedMaxWidth: CGFloat? = nil,
        blockPath: [Int]? = nil,
        galleryPresentationOverride: ConversationImageGalleryPresentation? = nil
    ) {
        self.source = source
        self.title = title
        self.style = style
        self.statusStyle = statusStyle
        self.maxHeight = maxHeight
        self.showsCaption = showsCaption
        self.fillsAvailableWidth = fillsAvailableWidth
        self.contentAlignment = contentAlignment
        self.contentSizedMaxWidth = contentSizedMaxWidth
        self.blockPath = blockPath
        self.galleryPresentationOverride = galleryPresentationOverride
    }

    var body: some View {
        let profileID = sessionStore.mediaProfileScope
        let identity = MediaRequestIdentity(
            profileID: profileID,
            resourceID: source.id
        )

        ConversationImagePreviewContent(
            profileID: profileID,
            source: source,
            title: title,
            style: style,
            statusStyle: statusStyle,
            maxHeight: maxHeight,
            showsCaption: showsCaption,
            fillsAvailableWidth: fillsAvailableWidth,
            contentAlignment: contentAlignment,
            contentSizedMaxWidth: contentSizedMaxWidth,
            blockPath: blockPath,
            galleryPresentationOverride: galleryPresentationOverride
        )
        // Profile 改变时重建媒体叶子状态，旧 Mac 的 UIImage/预览状态不会闪现在新 Mac。
        .id(identity)
        .id(sessionStore.appStore.activeHostScope)
    }
}

private struct ConversationImagePreviewContent: View {
    @EnvironmentObject private var sessionStore: SessionStore
    @Environment(\.presentConversationImageGallery) private var presentConversationImageGallery
    @Environment(\.conversationImageGalleryContext) private var galleryContext
    @Environment(\.conversationMediaLayoutWillChange) private var willChangeLayout
    @Environment(\.conversationTimelineIsScrolling) private var scrolling
    @Environment(\.conversationDeferredMedia) private var deferLayout
    @State private var embeddedImage: UIImage?
    @State private var localImage: UIImage?
    @State private var localFileURL: URL?
    @State private var fallbackGalleryPresentation: ScopedImageGalleryPresentation?
    @State private var isLoadingLocalImage = false
    @State private var loadError: String?
    @State private var retryGeneration = 0
    @State private var missingLayout: MissingLayout?

    private enum MissingLayout {
        case pending, compact
    }

    private struct ImageLoadResult {
        let image: UIImage?
        var fileURL: URL?
        var error: String?
        var isUnavailable = false
    }

    let profileID: String
    let source: ConversationImageSource
    let title: String?
    let style: MarkdownStyle
    let statusStyle: MarkdownStyle?
    var maxHeight: CGFloat = 280
    var showsCaption = true
    var fillsAvailableWidth = false
    var contentAlignment: Alignment = .leading
    var contentSizedMaxWidth: CGFloat?
    var blockPath: [Int]?
    var galleryPresentationOverride: ConversationImageGalleryPresentation?

    init(
        profileID: String,
        source: ConversationImageSource,
        title: String?,
        style: MarkdownStyle,
        statusStyle: MarkdownStyle? = nil,
        maxHeight: CGFloat = 280,
        showsCaption: Bool = true,
        fillsAvailableWidth: Bool = false,
        contentAlignment: Alignment = .leading,
        contentSizedMaxWidth: CGFloat? = nil,
        blockPath: [Int]? = nil,
        galleryPresentationOverride: ConversationImageGalleryPresentation? = nil
    ) {
        self.profileID = profileID
        self.source = source
        self.title = title
        self.style = style
        self.statusStyle = statusStyle
        self.maxHeight = maxHeight
        self.showsCaption = showsCaption
        self.fillsAvailableWidth = fillsAvailableWidth
        self.contentAlignment = contentAlignment
        self.contentSizedMaxWidth = contentSizedMaxWidth
        self.blockPath = blockPath
        self.galleryPresentationOverride = galleryPresentationOverride
        let cachedImage: UIImage?
        switch source {
        case .dataURL:
            cachedImage = DataURLImageDecoder.cachedImage(
                cacheKey: source.id,
                profileID: profileID,
                maxPixelSize: ConversationImagePreview.thumbnailPixels
            )
        case .remoteURL:
            cachedImage = RemoteURLImageLoader.cachedImage(
                cacheKey: source.id,
                profileID: profileID,
                maxPixelSize: ConversationImagePreview.thumbnailPixels
            )
        case .localPath, .historyMedia:
            cachedImage = nil
        case .unsupported:
            cachedImage = nil
        }
        _embeddedImage = State(initialValue: cachedImage)
        // 冷加载首帧直接使用占位，缓存命中首帧直接显示图片，避免复用行先闪错误卡再变高。
        _isLoadingLocalImage = State(initialValue: cachedImage == nil)
    }

    var body: some View {
        let width = min(ConversationImagePreview.thumbnailWidth, contentSizedMaxWidth ?? .infinity)
        let height = min(ConversationImagePreview.thumbnailHeight, maxHeight)
        VStack(alignment: .leading, spacing: 6) {
            if missingLayout == .compact {
                unavailableImage
            } else {
                // 透明占位决定行高和图注宽度，缩略图按所在消息或文件网格的对齐方式显示。
                Color.clear
                    .frame(minWidth: 0, maxWidth: fillsAvailableWidth ? .infinity : width)
                    .frame(height: height)
                    .overlay(alignment: contentAlignment) {
                        if missingLayout == .pending {
                            unavailableImage
                                .onChange(of: scrolling, initial: true) { _, active in
                                    if active {
                                        deferLayout()
                                    } else {
                                        willChangeLayout()
                                        missingLayout = .compact
                                    }
                                }
                        } else {
                            content
                        }
                    }
                if showsCaption, let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                    Text(title)
                        .font(style.captionFont)
                        .foregroundStyle(style.secondaryColor)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
            }
        }
        .frame(maxWidth: fillsAvailableWidth ? .infinity : nil, alignment: contentAlignment)
        .fullScreenCover(item: $fallbackGalleryPresentation) { presentation in
            ConversationImageGalleryViewer(presentation: presentation, sessionStore: sessionStore) {
                fallbackGalleryPresentation = nil
            }
            .presentationBackground(.clear)
        }
        .task(id: ImageLoadAttempt(media: mediaRequestIdentity, retry: retryGeneration)) {
            await loadSourceIfNeeded()
        }
    }

    private var unavailableImage: some View {
        let surface = statusStyle ?? style
        let path: String? = switch source {
        case .localPath(let value): value
        case .historyMedia(_, let fallback): fallback
        default: nil
        }
        return HStack(spacing: 6) {
            Label(L10n.text("ui.image_expired"), systemImage: "photo.badge.exclamationmark")
                .layoutPriority(1)
            if let path {
                Text(URL(fileURLWithPath: path).lastPathComponent)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .font(style.captionFont)
        .foregroundStyle(surface.secondaryColor)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(surface.tableBackground, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }

    private func openImageGallery() {
        let presentation: ConversationImageGalleryPresentation?
        if let galleryPresentationOverride {
            presentation = galleryPresentationOverride
        } else if let blockPath, let galleryContext {
            presentation = galleryContext.presentation(
                forBlockPath: blockPath,
                fallbackSource: source,
                fallbackTitle: title
            )
        } else {
            presentation = ConversationImageGalleryCollector.singlePresentation(
                source: source,
                title: title
            )
        }
        guard let presentation else {
            return
        }
        if let presentConversationImageGallery {
            presentConversationImageGallery(presentation)
        } else {
            fallbackGalleryPresentation = ScopedImageGalleryPresentation(selection: presentation, hostScope: sessionStore.appStore.activeHostScope)
        }
    }

    private var mediaRequestIdentity: MediaRequestIdentity {
        MediaRequestIdentity(profileID: profileID, resourceID: source.id)
    }

    private struct ImageLoadAttempt: Hashable {
        let media: MediaRequestIdentity
        let retry: Int
    }

    @ViewBuilder
    private var content: some View {
        switch source {
        case .dataURL:
            if let image = embeddedImage {
                Button {
                    openImageGallery()
                } label: {
                    imageView(image)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.text("ui.preview_picture"))
            } else if isLoadingLocalImage {
                loadingPlaceholder
            } else {
                fallback(L10n.text("ui.image_data_cannot_be_decoded"), detail: "data:image/...")
            }
        case .remoteURL(let url):
            if let image = embeddedImage {
                Button {
                    openImageGallery()
                } label: {
                    imageView(image)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.text("ui.preview_picture"))
            } else if isLoadingLocalImage {
                loadingPlaceholder
            } else {
                fallback(loadError ?? L10n.text("ui.image_loading_failed"), detail: url.absoluteString)
            }
        case .localPath(let path):
            localImageContent(path: path)
        case .historyMedia:
            historyMediaContent
        case .unsupported(let value):
            fallback(L10n.text("ui.this_image_address_is_not_supported_yet"), detail: compactSource(value))
        }
    }

    @MainActor
    private func loadSourceIfNeeded() async {
        let expectedSourceID = source.id
        switch source {
        case .dataURL(let value, _):
            guard embeddedImage == nil else { return }
            loadError = nil
            if let cached = DataURLImageDecoder.cachedImage(
                cacheKey: expectedSourceID,
                profileID: profileID,
                maxPixelSize: ConversationImagePreview.thumbnailPixels
            ) {
                acceptImageResult(ImageLoadResult(image: cached))
                return
            }
            HostSwitchSignpost.event("first_media_request")
            let image = await DataURLImageDecoder.image(
                from: value,
                cacheKey: expectedSourceID,
                profileID: profileID,
                maxPixelSize: ConversationImagePreview.thumbnailPixels
            )
            guard !Task.isCancelled,
                  source.id == expectedSourceID,
                  sessionStore.mediaProfileScope == profileID
            else {
                return
            }
            acceptImageResult(ImageLoadResult(image: image))
            if image != nil {
                HostSwitchSignpost.event("first_media_decoded")
            }
        case .remoteURL(let url):
            guard embeddedImage == nil else { return }
            loadError = nil
            if let cached = RemoteURLImageLoader.cachedImage(
                cacheKey: expectedSourceID,
                profileID: profileID,
                maxPixelSize: ConversationImagePreview.thumbnailPixels
            ) {
                acceptImageResult(ImageLoadResult(image: cached))
                return
            }
            HostSwitchSignpost.event("first_media_request")
            let image = await RemoteURLImageLoader.image(
                from: url,
                cacheKey: expectedSourceID,
                profileID: profileID,
                maxPixelSize: ConversationImagePreview.thumbnailPixels
            )
            guard !Task.isCancelled,
                  source.id == expectedSourceID,
                  sessionStore.mediaProfileScope == profileID
            else {
                return
            }
            acceptImageResult(ImageLoadResult(
                image: image,
                error: image == nil ? L10n.text("ui.image_loading_failed") : nil
            ))
            if image != nil {
                HostSwitchSignpost.event("first_media_decoded")
            }
        case .localPath, .historyMedia:
            await loadFileImage()
        case .unsupported:
            break
        }
    }

    private func localImageContent(path: String) -> some View {
        Group {
            if let localImage {
                Button {
                    openImageGallery()
                } label: {
                    imageView(localImage)
                }
                .buttonStyle(.plain)
                .disabled(localFileURL == nil)
                .accessibilityLabel(L10n.text("ui.preview_picture"))
            } else if isLoadingLocalImage {
                loadingPlaceholder
            } else {
                Button {
                    // 重用 SwiftUI 管理的任务：离开页面或切换主机会取消旧请求。
                    retryGeneration += 1
                } label: {
                    fallback(loadError ?? L10n.text("ui.image_not_loaded_yet"),
                             detail: URL(fileURLWithPath: path).lastPathComponent,
                             actionTitle: L10n.text("ui.retry"))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.text("ui.retry"))
                .accessibilityHint(loadError ?? L10n.text("ui.image_not_loaded_yet"))
            }
        }
    }

    private var historyMediaContent: some View {
        Group {
            if let localImage {
                Button {
                    openImageGallery()
                } label: {
                    imageView(localImage)
                }
                .buttonStyle(.plain)
                .disabled(localFileURL == nil)
                .accessibilityLabel(L10n.text("ui.preview_historical_pictures"))
            } else if isLoadingLocalImage {
                loadingPlaceholder
            } else {
                Button {
                    retryGeneration += 1
                } label: {
                    fallback(loadError == nil ? L10n.text("ui.historical_images_not_loaded") : L10n.text("ui.failed_to_load_historical_images"), detail: loadError ?? L10n.text("ui.click_to_load"))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.text("ui.load_historical_images"))
            }
        }
    }

    private func imageView(_ image: UIImage) -> some View {
        let card = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let surface = statusStyle ?? style
        return Image(uiImage: image)
            .resizable()
            .scaledToFit()
            .background(surface.tableBackground)
            .clipShape(card)
            .overlay { card.strokeBorder(surface.dividerColor, lineWidth: 1).allowsHitTesting(false) }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
    }

    private var loadingPlaceholder: some View {
        let resolvedStatusStyle = statusStyle ?? style
        return HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(L10n.text("ui.picture_loading"))
                .font(style.captionFont)
        }
        .foregroundStyle(resolvedStatusStyle.secondaryColor)
        .padding(10)
        .background(resolvedStatusStyle.tableBackground, in: RoundedRectangle(cornerRadius: 8))
    }

    private func fallback(_ title: String, detail: String, actionTitle: String? = nil) -> some View {
        let resolvedStatusStyle = statusStyle ?? style
        let card = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: "photo")
                .font(style.captionFont.weight(.semibold))
                .foregroundStyle(resolvedStatusStyle.textColor)
            Text(detail)
                .font(style.captionFont)
                .foregroundStyle(resolvedStatusStyle.secondaryColor)
                .lineLimit(2)
                .truncationMode(.middle)
            if let actionTitle {
                Text(actionTitle)
                    .font(style.captionFont.weight(.semibold))
                    .foregroundStyle(.tint)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(resolvedStatusStyle.tableBackground)
        .clipShape(card)
        .overlay { card.strokeBorder(resolvedStatusStyle.dividerColor, lineWidth: 1).allowsHitTesting(false) }
        .contentShape(Rectangle())
    }

    private func loadFileImage() async {
        let host = sessionStore.appStore.activeHostScope
        let isHistory: Bool
        let target: String
        var fallbackPath: String?
        switch source {
        case .localPath(let path):
            target = path.trimmingCharacters(in: .whitespacesAndNewlines)
            isHistory = false
        case .historyMedia(let id, let path):
            fallbackPath = path
            target = id.trimmingCharacters(in: .whitespacesAndNewlines)
            isHistory = true
        default:
            return
        }
        guard !target.isEmpty else {
            acceptImageResult(ImageLoadResult(image: nil, error: L10n.text(isHistory
                ? "ui.the_historical_image_id_is_empty_and_cannot"
                : "ui.the_local_path_is_empty_and_the_image")))
            return
        }
        // 缩略图与画廊各自请求授权；同一路径可能在两次请求之间换成另一张图。
        // 初次显示已有占位。重新校验时保留原卡片，避免错误和占位之间反复变高。
        ConversationScrollDiagnostics.shared.record("media_request", "history=\(isHistory) cached=\(localImage != nil)")
        do {
            HostSwitchSignpost.event("first_media_request")
            let url: URL
            if isHistory {
                url = try await sessionStore.previewHistoryMedia(id: target, fallbackPath: fallbackPath)
            } else {
                url = try await sessionStore.previewImageFile(path: target, variant: .preview).url
            }
            guard !Task.isCancelled, sessionStore.appStore.activeHostScope == host,
                  sessionStore.mediaProfileScope == profileID else {
                return
            }
            // 先由主机重新授权。落盘 URL 包含内容摘要，同图回到屏幕时无需再次解码和替换。
            if localImage != nil, localFileURL == url { return }
            let image = await DataURLImageDecoder.image(
                fromFileURL: url,
                cacheKey: url.absoluteString,
                profileID: profileID,
                maxPixelSize: ConversationImagePreview.thumbnailPixels
            )
            guard !Task.isCancelled, sessionStore.appStore.activeHostScope == host,
                  sessionStore.mediaProfileScope == profileID else {
                return
            }
            acceptImageResult(ImageLoadResult(
                image: image,
                fileURL: image == nil ? nil : url,
                error: image == nil ? L10n.text(isHistory
                    ? "ui.historical_pictures_were_read_but_could_not_be"
                    : "ui.the_file_was_read_but_could_not_be") : nil
            ))
            if image != nil { HostSwitchSignpost.event("first_media_decoded") }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, sessionStore.appStore.activeHostScope == host,
                  sessionStore.mediaProfileScope == profileID else { return }
            let missing: Bool
            if case AgentAPIError.server(404, _) = error, isHistory, fallbackPath == nil {
                missing = true
            } else {
                missing = (error as? FileAccessAPIError)?.code == .fileNotFound
            }
            acceptImageResult(ImageLoadResult(
                image: nil,
                error: isHistory ? userFacingHistoryMediaError(error) : userFacingPreviewError(error),
                isUnavailable: missing
            ))
        }
    }

    private func acceptImageResult(_ result: ImageLoadResult) {
        guard !Task.isCancelled, sessionStore.mediaProfileScope == profileID else { return }
        let missing = result.isUnavailable && !fillsAvailableWidth
        if localImage == nil, embeddedImage == nil, !isLoadingLocalImage,
           result.image == nil, loadError == result.error, (missingLayout != nil) == missing { return }
        // 等高预览就绪时照常显示。只有确实缺失的图片才在滚动结束后收起，避免改变阅读位置。
        if missingLayout == .compact && !missing { willChangeLayout() }
        ConversationScrollDiagnostics.shared.record("media_ready", "decoded=\(result.image != nil)")
        var transaction = Transaction()
        transaction.disablesAnimations = true
        transaction.scrollContentOffsetAdjustmentBehavior = .disabled
        withTransaction(transaction) {
            missingLayout = missing ? (missingLayout ?? .pending) : nil
            presentImage(result)
        }
    }

    private func presentImage(_ result: ImageLoadResult) {
        switch source {
        case .localPath, .historyMedia:
            localImage = result.image
            localFileURL = result.fileURL
        default:
            embeddedImage = result.image
        }
        isLoadingLocalImage = false
        loadError = result.error
        ConversationScrollDiagnostics.shared.record("media_present", "width=\(Int(result.image?.size.width ?? 0)) height=\(Int(result.image?.size.height ?? 0))")
    }

    private func userFacingPreviewError(_ error: Error) -> String {
        FilePreviewErrorPresentation.message(for: error)
    }

    private func userFacingHistoryMediaError(_ error: Error) -> String {
        if case AgentAPIError.server(let status, _) = error, status == 404 {
            return L10n.text("ui.the_historical_image_cache_has_expired_please_refresh")
        }
        if case AgentAPIError.server(let status, _) = error, status == 405 {
            return L10n.text("ui.the_current_agentd_version_does_not_support_on")
        }
        return userFacingPreviewError(error)
    }

    private func compactSource(_ value: String) -> String {
        if value.range(of: "data:image/", options: [.anchored, .caseInsensitive]) != nil {
            return "data:image/..."
        }
        if ConversationImageSource.markdown(value).id.hasPrefix("historyMedia:") {
            return "agentd-history-media://..."
        }
        return value
    }

}
