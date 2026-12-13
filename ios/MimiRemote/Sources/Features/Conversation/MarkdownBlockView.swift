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
    case historyMedia(id: String)
    case unsupported(String)

    var id: String {
        switch self {
        case .dataURL(_, let digest):
            return "data:\(digest)"
        case .remoteURL(let url):
            return "remote:\(url.absoluteString)"
        case .localPath(let path):
            return "local:\(path)"
        case .historyMedia(let id):
            return "historyMedia:\(id)"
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
        if let id = historyMediaID(from: trimmed) {
            return .historyMedia(id: id)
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

    private static func historyMediaID(from value: String) -> String? {
        let prefix = "agentd-history-media://"
        guard value.hasPrefix(prefix) else {
            return nil
        }
        let id = String(value.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        return id.isEmpty ? nil : id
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
    }
}

// 文件预览每次仍需重新核权。仅记住已展示过的卡片尺寸，避免滑回时又从 120pt 开始布局。
@MainActor
final class ConversationImageLayoutCache {
    static let shared = ConversationImageLayoutCache()

    struct Key: Hashable {
        let media: MediaRequestIdentity
        let maximumHeight: CGFloat
        let maximumWidth: CGFloat?
        let fillsWidth: Bool
    }

    private var sizes: [Key: CGSize] = [:]

    func size(for key: Key) -> CGSize? { sizes[key] }

    func record(_ size: CGSize, for key: Key) {
        guard size.width > 0, size.height > 0 else { return }
        if sizes.count >= 128, sizes[key] == nil, let evicted = sizes.keys.first {
            sizes.removeValue(forKey: evicted)
        }
        sizes[key] = size
    }
}

private struct ConversationImagePreviewContent: View {
    @EnvironmentObject private var sessionStore: SessionStore
    @Environment(\.conversationTimelineIsScrolling) private var isTimelineScrolling
    @Environment(\.conversationMediaLayoutWillChange) private var mediaLayoutWillChange
    @Environment(\.conversationDeferredMedia) private var mediaReadyDuringScroll
    @Environment(\.presentConversationImageGallery) private var presentConversationImageGallery
    @Environment(\.conversationImageGalleryContext) private var galleryContext
    @State private var embeddedImage: UIImage?
    @State private var localImage: UIImage?
    @State private var localFileURL: URL?
    @State private var fallbackGalleryPresentation: ScopedImageGalleryPresentation?
    @State private var isLoadingLocalImage = false
    @State private var reservedImageSize: CGSize?
    private let layoutKey: ConversationImageLayoutCache.Key
    @State private var loadError: String?
    @State private var pendingResult: ImageLoadResult?
    @State private var retryGeneration = 0

    private struct ImageLoadResult {
        let id = UUID()
        let image: UIImage?
        var fileURL: URL?
        var error: String?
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
        let key = ConversationImageLayoutCache.Key(
            media: MediaRequestIdentity(profileID: profileID, resourceID: source.id),
            maximumHeight: maxHeight, maximumWidth: contentSizedMaxWidth, fillsWidth: fillsAvailableWidth
        )
        layoutKey = key
        let cachedImage: UIImage?
        switch source {
        case .dataURL:
            cachedImage = DataURLImageDecoder.cachedImage(
                cacheKey: source.id,
                profileID: profileID,
                maxPixelSize: 1_600
            )
        case .remoteURL:
            cachedImage = RemoteURLImageLoader.cachedImage(
                cacheKey: source.id,
                profileID: profileID,
                maxPixelSize: 1_600
            )
        case .localPath, .historyMedia:
            cachedImage = nil
            _reservedImageSize = State(initialValue: ConversationImageLayoutCache.shared.size(for: key))
        case .unsupported:
            cachedImage = nil
        }
        _embeddedImage = State(initialValue: cachedImage)
        // 冷加载首帧直接使用占位，缓存命中首帧直接显示图片，避免复用行先闪错误卡再变高。
        _isLoadingLocalImage = State(initialValue: cachedImage == nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            content
            if showsCaption, let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                Text(title)
                    .font(style.captionFont)
                    .foregroundStyle(style.secondaryColor)
                    .lineLimit(2)
                    .truncationMode(.middle)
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
            pendingResult = nil
            await loadSourceIfNeeded()
        }
        // 请求可能跨越手势起止，必须在最新的视图环境里决定是否可以发布。
        .onChange(of: pendingResult?.id) { _, _ in publishPendingImage() }
        .onChange(of: isTimelineScrolling) { _, scrolling in
            if !scrolling { publishPendingImage() }
        }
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
                    imageView(Image(uiImage: image), sourceSize: image.size)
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
                    imageView(Image(uiImage: image), sourceSize: image.size)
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
        case .historyMedia(let id):
            historyMediaContent(id: id)
        case .unsupported(let value):
            fallback(L10n.text("ui.this_image_address_is_not_supported_yet"), detail: compactSource(value))
        }
    }

    @MainActor
    private func loadSourceIfNeeded() async {
        let expectedSourceID = source.id
        switch source {
        case .dataURL(let value, _):
            loadError = nil
            if let cached = DataURLImageDecoder.cachedImage(
                cacheKey: expectedSourceID,
                profileID: profileID,
                maxPixelSize: 1_600
            ) {
                if embeddedImage == nil { acceptImageResult(ImageLoadResult(image: cached)) }
                return
            }
            HostSwitchSignpost.event("first_media_request")
            let image = await DataURLImageDecoder.image(
                from: value,
                cacheKey: expectedSourceID,
                profileID: profileID,
                maxPixelSize: 1_600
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
            loadError = nil
            if let cached = RemoteURLImageLoader.cachedImage(
                cacheKey: expectedSourceID,
                profileID: profileID,
                maxPixelSize: 1_600
            ) {
                if embeddedImage == nil { acceptImageResult(ImageLoadResult(image: cached)) }
                return
            }
            HostSwitchSignpost.event("first_media_request")
            let image = await RemoteURLImageLoader.image(
                from: url,
                cacheKey: expectedSourceID,
                profileID: profileID,
                maxPixelSize: 1_600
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
                    imageView(Image(uiImage: localImage), sourceSize: localImage.size)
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

    private func historyMediaContent(id: String) -> some View {
        Group {
            if let localImage {
                Button {
                    openImageGallery()
                } label: {
                    imageView(Image(uiImage: localImage), sourceSize: localImage.size)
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

    private func imageView(_ image: Image, sourceSize: CGSize? = nil) -> some View {
        renderedImage(image, sourceSize: sourceSize)
            // 单图与多图统一成中性媒体卡：4pt 内边距把图像从描边内缩，
            // 白底截图不再顶死边框，圆角也能稳稳咬住内容，避免“图与框对不齐”。
            .padding(4)
            .background(
                style.tableBackground,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(style.dividerColor, lineWidth: 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                if filePlaceholderHeight != nil {
                    ConversationImageLayoutCache.shared.record(size, for: layoutKey)
                }
            }
    }

    @ViewBuilder
    private func renderedImage(_ image: Image, sourceSize: CGSize?) -> some View {
        if let fittedSize = contentSizedImageSize(for: sourceSize) {
            // 单图必须先得到明确的渲染尺寸，再添加背景和描边。只用 scaledToFit 会让
            // Image 的像素缩小、布局视图却继续占满父容器，最终留下整行灰色空白。
            image
                .resizable()
                .scaledToFit()
                .frame(width: fittedSize.width, height: fittedSize.height)
        } else {
            image
                .resizable()
                .scaledToFit()
                // 普通 Markdown 图片保持原有布局；用户多图消息继续使用统一宽度画布。
                .frame(
                    maxWidth: fillsAvailableWidth ? .infinity : nil,
                    maxHeight: maxHeight,
                    alignment: fillsAvailableWidth ? .center : contentAlignment
                )
        }
    }

    private func contentSizedImageSize(for sourceSize: CGSize?) -> CGSize? {
        guard let contentSizedMaxWidth,
              let sourceSize,
              sourceSize.width > 0,
              sourceSize.height > 0
        else {
            return nil
        }

        // 8pt 是媒体卡左右各 4pt 的内边距；小图不放大，避免低清附件被无意义拉伸。
        let maximumImageWidth = max(1, contentSizedMaxWidth - 8)
        let scale = min(
            1,
            maximumImageWidth / sourceSize.width,
            maxHeight / sourceSize.height
        )
        return CGSize(
            width: sourceSize.width * scale,
            height: sourceSize.height * scale
        )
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
        .frame(maxWidth: fillsAvailableWidth ? .infinity : nil, minHeight: reservedImageSize?.height ?? 120)
        .background(resolvedStatusStyle.tableBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(resolvedStatusStyle.dividerColor, lineWidth: 1)
        }
    }

    private func fallback(_ title: String, detail: String, actionTitle: String? = nil) -> some View {
        let resolvedStatusStyle = statusStyle ?? style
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
        .frame(
            maxWidth: fillsAvailableWidth ? .infinity : nil,
            minHeight: filePlaceholderHeight,
            alignment: .leading
        )
        .background(resolvedStatusStyle.tableBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(resolvedStatusStyle.dividerColor, lineWidth: 1)
        }
    }

    @MainActor
    private var filePlaceholderHeight: CGFloat? {
        switch source {
        case .localPath, .historyMedia: 120
        default: nil
        }
    }

    private func loadFileImage() async {
        let isHistory: Bool
        let target: String
        switch source {
        case .localPath(let path):
            target = path.trimmingCharacters(in: .whitespacesAndNewlines)
            isHistory = false
        case .historyMedia(let id):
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
                url = try await sessionStore.previewHistoryMedia(id: target)
            } else {
                url = try await sessionStore.previewImageFile(path: target, variant: .preview).url
            }
            guard !Task.isCancelled, sessionStore.mediaProfileScope == profileID else {
                return
            }
            let image = await DataURLImageDecoder.image(
                fromFileURL: url,
                cacheKey: url.absoluteString,
                profileID: profileID,
                maxPixelSize: 1_600
            )
            guard !Task.isCancelled, sessionStore.mediaProfileScope == profileID else {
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
            guard !Task.isCancelled, sessionStore.mediaProfileScope == profileID else { return }
            acceptImageResult(ImageLoadResult(
                image: nil,
                error: isHistory ? userFacingHistoryMediaError(error) : userFacingPreviewError(error)
            ))
        }
    }

    private func acceptImageResult(_ result: ImageLoadResult) {
        pendingResult = result
        ConversationScrollDiagnostics.shared.record("media_ready", "decoded=\(result.image != nil)")
    }

    private func publishPendingImage() {
        guard let result = pendingResult, sessionStore.mediaProfileScope == profileID else { return }
        if isTimelineScrolling {
            mediaReadyDuringScroll()
            return
        }
        // 图片任务不受 List 投影冻结约束。将高度变化推迟到手势结束，并在改变状态前建锚。
        let previousImage = localImage ?? embeddedImage
        if previousImage == nil, !isLoadingLocalImage, result.image == nil, loadError == result.error {
            pendingResult = nil
            return
        }
        if previousImage == nil || previousImage?.size != result.image?.size {
            mediaLayoutWillChange()
        }
        // 保位由时间线按正文位置完成，避免 SwiftUI 在同一事务再用估计行高移动视口。
        var transaction = Transaction()
        transaction.scrollContentOffsetAdjustmentBehavior = .disabled
        withTransaction(transaction) { presentImage(result) }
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
        pendingResult = nil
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
