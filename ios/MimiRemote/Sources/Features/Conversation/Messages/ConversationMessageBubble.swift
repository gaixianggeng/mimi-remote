import QuickLook
import SwiftUI

struct ConversationMessageContent: View {
    var typography = ConversationTypography()
    @Environment(\.conversationTimestampPlacement) private var timestampPlacement
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled

    private var showsTimestamp: Bool {
        timestampPlacement.showsInline(voiceOver: voiceOverEnabled)
    }

    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.presentConversationImageGallery) private var presentConversationImageGallery
    let message: ConversationMessage
    let layout: ConversationLayout
    let skills: [SkillCapability]
    let retry: (ConversationMessage) -> Void
    let stop: () -> Void
    let previewFile: (String) async throws -> URL
    var htmlProvider: ConversationTimelineProvider?
    var suppressesDocumentFileReferences = false
    @Environment(\.conversationHTMLContext) private var htmlContext
    @Environment(\.conversationA2UIContext) private var a2uiContext
    @State private var previewURL: URL?
    @State private var previewingPath: String?
    @State private var previewError: String?
    @State private var expandedFoldedBlockIDs: Set<Int> = []

    var body: some View {
        Group {
            if isQuestionReply {
                questionReplySurface
            } else if shouldRenderUserImages {
                userImageBubbleSurface
            } else if isAssistantDocument {
                assistantDocumentSurface
            } else if message.role == .user {
                userBubbleSurface
            } else {
                bubbleSurface
            }
        }
            .frame(maxWidth: maxContentWidth, alignment: contentAlignment)
            .quickLookPreview($previewURL)
            .onChange(of: message.id) { _, _ in
                expandedFoldedBlockIDs.removeAll()
            }
    }

    private var userImageBubbleSurface: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let style = MarkdownStyle.make(
            role: message.role,
            colorScheme: colorScheme,
            fontScale: typography.scale(preference: themeStore.fontScale),
            tokens: tokens
        )
        return userImageContent(style: style)
            .contentShape(.interaction, RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 12, style: .continuous))
            .messageContextMenu(
                for: message,
                hasSelectableBody: !userImageText.isEmpty,
                retry: {
                    retry(message)
                },
                stop: stop
            )
    }

    private var bubbleSurface: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        return bubbleChrome
            // 长按菜单必须锚定在实际气泡上，不能挂到外层全宽行，否则 iPad 上菜单预览会撑满整行。
            .contentShape(.interaction, shape)
            .contentShape(.contextMenuPreview, shape)
            .messageContextMenu(
                for: message,
                hasSelectableBody: !shouldRenderStructuredUserPayload || !structuredPayloadText.isEmpty,
                retry: {
                    retry(message)
                },
                stop: stop
            )
    }

    private var userBubbleSurface: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        return renderContent
            // 所有用户消息的时间与投递状态统一放在 MessageRow 气泡外下方单行展示，
            // 气泡本身只承载正文与附件卡片，避免结构化消息在气泡内额外挤出“发送于 xx:xx”。
            .foregroundStyle(foreground)
            .padding(.horizontal, ConversationMetrics.bubbleHorizontalPadding)
            .padding(.vertical, ConversationMetrics.bubbleVerticalPadding)
            .background(background, in: shape)
            .contentShape(.interaction, shape)
            .contentShape(.contextMenuPreview, shape)
            .messageContextMenu(
                for: message,
                hasSelectableBody: !shouldRenderStructuredUserPayload || !structuredPayloadText.isEmpty,
                retry: {
                    retry(message)
                },
                stop: stop
            )
            .fixedSize(horizontal: false, vertical: true)
    }

    /// 异步提问的答复在投影层已映射为独立类型，正文只有答案。用“已回答”标识与普通
    /// 用户请求区分，避免与紧随其后的引导消息看起来像两条独立请求。
    private var questionReplySurface: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: "arrowshape.turn.up.left")
                    .imageScale(.small)
                Text(L10n.text("ui.question_reply_label"))
            }
            .font(themeStore.uiFont(.caption, weight: .semibold))
            .foregroundStyle(themeStore.tokens(for: colorScheme).secondaryText)
            renderContent
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, ConversationMetrics.bubbleHorizontalPadding)
        .padding(.vertical, ConversationMetrics.bubbleVerticalPadding)
        .background(background, in: shape)
        .contentShape(.interaction, shape)
        .contentShape(.contextMenuPreview, shape)
        .messageContextMenu(for: message)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("conversation.message.questionReply")
        .fixedSize(horizontal: false, vertical: true)
    }

    private var assistantDocumentSurface: some View {
        let shape = Rectangle()
        let tokens = themeStore.tokens(for: colorScheme)

        return VStack(alignment: .leading, spacing: 6) {
            // 助手回复是持续生长的 Markdown 文档，不再额外包一层气泡。
            // 内容仍走原有 MessageRenderPlanCache，流式增量解析和稳定块复用保持不变。
            renderContent

            if showsTimestamp {
                MessageTimestampCaption(
                    text: message.displayTimestampText,
                    isFallback: message.isTimestampFallback,
                    details: message.timestampCaptionText
                )
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .foregroundStyle(tokens.conversationPrimaryText)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.interaction, shape)
        .contentShape(.contextMenuPreview, shape)
        .messageContextMenu(
            for: message,
            stop: stop
        )
        // 真机 smoke 需要区分助手正文和用户 prompt；identifier 不携带正文或 UUID，
        // 只增加稳定的测试定位信息，不改变 VoiceOver 的 label/value。
        .accessibilityIdentifier("conversation.message.assistant")
    }

    private var bubbleChrome: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        return contentWithTimestamp
            .foregroundStyle(foreground)
            .padding(.horizontal, message.role == .user ? ConversationMetrics.bubbleHorizontalPadding : 14)
            .padding(.vertical, message.role == .user ? ConversationMetrics.bubbleVerticalPadding : 10)
            .background(background, in: shape)
            .overlay {
                shape.strokeBorder(message.role == .user ? .clear : bubbleBorder, lineWidth: 1)
            }
    }

    private var contentWithTimestamp: some View {
        VStack(alignment: .trailing, spacing: 3) {
            renderContent
            MessageTimestampCaption(text: message.timestampCaptionText, isFallback: message.isTimestampFallback)
        }
    }

    @ViewBuilder
    private var renderContent: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let style = MarkdownStyle.make(
            role: message.role,
            colorScheme: colorScheme,
            fontScale: typography.scale(preference: themeStore.fontScale),
            tokens: tokens
        )
        let allowsHTML = htmlContext != nil && isAssistantDocument && message.sendStatus == .confirmed
            && htmlProvider != nil && htmlProvider != .deepseek
        let codexItem = allowsHTML && htmlProvider == .codex
            ? HTMLArtifact.Item(turnID: message.turnID, itemID: message.itemID) : nil
        let presentationContent = message.role == .user
            ? ConversationUserMessagePresentation.displayContent(from: message.content)
            : (message.role == .assistant ? ConversationMarkdownPresentation.displayContent(
                from: message.content, preservingVisualizations: codexItem != nil
            ) : message.content)
        if shouldRenderUserImages {
            userImageContent(style: style)
        } else if shouldRenderStructuredUserPayload {
            structuredUserContent(style: style)
        } else if shouldRenderMarkdownMessage {
            let plan = MessageRenderPlanCache.shared.plan(for: message, rendering: presentationContent)
            let files = fileReferences(in: presentationContent, renderedBlocks: plan.blocks)
            let htmlEnabled = allowsHTML && (presentationContent.contains("<mimi-visualization ")
                || presentationContent.range(of: ".html", options: .caseInsensitive) != nil)
            let artifacts = HTMLArtifactPresentation(
                blocks: plan.blocks,
                references: htmlEnabled ? files : [],
                codexItem: htmlEnabled ? codexItem : nil,
                workspace: htmlEnabled ? htmlContext?.workspace : nil,
                acceptsEmbeds: htmlProvider == .agy,
                allowsVisualization: htmlContext?.scope.allowsVisualization == true
            )
            let references = files.filter { !artifacts.paths.contains($0.path) }
            let visibleReferences: [ConversationFileReference] = suppressesDocumentFileReferences
                ? references.filter { ConversationFileReferenceDetector.isImagePath($0.path) }
                : references
            let context = ConversationImageGalleryCollector.context(from: artifacts.blocks, fileReferences: visibleReferences)
            let a2uiDescriptors: [A2UIArtifactDescriptor] = {
                guard Self.permitsA2UICards(for: message),
                      let a2uiContext,
                      a2uiContext.scope.isEligible else {
                    return []
                }
                return a2uiContext.descriptors(
                    for: a2uiContext.scope.selection.sessionID,
                    turnID: message.turnID,
                    itemID: message.itemID
                )
            }()
            if visibleReferences.isEmpty && a2uiDescriptors.isEmpty {
                markdownContent(
                    blocks: artifacts.blocks, style: style, context: context,
                    artifacts: artifacts.insertions,
                    preferredHTML: artifacts.preferredHTML,
                    isProvisionalPlainStreaming: plan.isProvisionalPlainStreaming
                )
            } else {
                VStack(alignment: .leading, spacing: style.blockSpacing) {
                    if !artifacts.blocks.isEmpty || !artifacts.insertions.isEmpty {
                        markdownContent(
                            blocks: artifacts.blocks, style: style, context: context,
                            artifacts: artifacts.insertions,
                            preferredHTML: artifacts.preferredHTML,
                            isProvisionalPlainStreaming: plan.isProvisionalPlainStreaming
                        )
                    }
                    ForEach(a2uiDescriptors) { descriptor in
                        A2UIConversationCard(descriptor: descriptor, messageID: htmlMessageID)
                    }
                    if !visibleReferences.isEmpty {
                        FileReferencePreviewStrip(
                            references: visibleReferences,
                            imageGallery: context,
                            style: style,
                            availableWidth: layout.assistantBubbleMaxWidth,
                            previewingPath: previewingPath,
                            previewError: previewError,
                            onPreview: { reference in
                                if let presentConversationImageGallery,
                                   let presentation = context.presentation(forFilePath: reference.path) {
                                    presentConversationImageGallery(presentation)
                                    return
                                }
                                Task { await preview(reference) }
                            }
                        )
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            MessagePlainText(text: presentationContent, style: style)
        }
    }

    private func userImageContent(style: MarkdownStyle) -> some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let text = userImageText
        let plan = userMarkdownPlan(for: text)
        let sources = userImageSources
        let context = ConversationImageGalleryCollector.context(from: plan?.blocks ?? [], userImages: sources)
        return VStack(alignment: .trailing, spacing: 8) {
            if !text.isEmpty {
                userTextContent(text, plan: plan, style: style, context: context)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, ConversationMetrics.bubbleHorizontalPadding)
                    .padding(.vertical, ConversationMetrics.bubbleVerticalPadding)
                    .background(tokens.userBubble, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }

            userImageGallery(sources: sources, style: style, context: context)

            userPayloadAccessories(style: style)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func userImageGallery(
        sources: [ConversationImageSource], style: MarkdownStyle, context: ConversationImageGalleryContext
    ) -> some View {
        let tokens = themeStore.tokens(for: colorScheme)
        // 图片网格位于用户气泡之外；加载/失败状态必须使用页面中性表面，
        // 避免气泡语义色渗入独立媒体状态卡。
        let statusStyle = MarkdownStyle.make(
            role: .assistant,
            colorScheme: colorScheme,
            fontScale: typography.scale(preference: themeStore.fontScale),
            tokens: tokens
        )
        if sources.count > 1 {
            LazyVGrid(
                columns: [
                    GridItem(.flexible(), spacing: 8),
                    GridItem(.flexible(), spacing: 8)
                ],
                alignment: .trailing,
                spacing: 8
            ) {
                ForEach(Array(sources.enumerated()), id: \.offset) { index, source in
                    ConversationImagePreview(
                        source: source,
                        title: nil,
                        style: style,
                        statusStyle: statusStyle,
                        maxHeight: 208,
                        showsCaption: false,
                        fillsAvailableWidth: true,
                        contentAlignment: .center,
                        galleryPresentationOverride: context.presentation(forRawIndex: index)
                    )
                    .frame(height: 220, alignment: .center)
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        } else {
            ForEach(Array(sources.enumerated()), id: \.offset) { index, source in
                // 单图沿用统一缩略图画布，保持用户消息右对齐。
                ConversationImagePreview(
                    source: source,
                    title: nil,
                    style: style,
                    statusStyle: statusStyle,
                    maxHeight: 320,
                    showsCaption: false,
                    contentAlignment: .trailing,
                    contentSizedMaxWidth: layout.userBubbleMaxWidth,
                    galleryPresentationOverride: context.presentation(forRawIndex: index)
                )
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    @ViewBuilder
    private func markdownContent(
        blocks: [MarkdownBlock], style: MarkdownStyle, context: ConversationImageGalleryContext?,
        artifacts: [Int: [HTMLArtifact]] = [:],
        preferredHTML: HTMLArtifact? = nil,
        isProvisionalPlainStreaming: Bool = false
    ) -> some View {
        let chunks = Self.markdownContentChunks(for: blocks, artifacts: artifacts)
        if chunks.count == 1, case .standard(_, let singleBlocks) = chunks[0] {
            MessageMarkdownBody(
                blocks: singleBlocks, style: style, fillsWidth: message.role == .assistant,
                galleryContext: context, isProvisionalPlainStreaming: isProvisionalPlainStreaming
            )
        } else {
            let galleryContext = context ?? ConversationImageGalleryCollector.context(from: blocks)
            VStack(alignment: .leading, spacing: style.blockSpacing) {
                ForEach(chunks) { chunk in
                    switch chunk {
                    case .artifact(let artifact, let index):
                        artifactCard(artifact, ordinal: index, preferred: artifact == preferredHTML)
                    case .standard(let startIndex, let runBlocks):
                        MessageMarkdownBody(
                            blocks: runBlocks,
                            style: style,
                            fillsWidth: message.role == .assistant,
                            blockIndexOffset: startIndex,
                            galleryContext: galleryContext
                        )
                    case .foldableDiff(let diff):
                        let isExpanded = expandedFoldedBlockIDs.contains(diff.blockID)
                        let textStyle = MessageTextStyle(
                            markdown: style,
                            fontPreset: themeStore.uiFontPreset,
                            codeFontPreset: themeStore.codeFontPreset
                        )
                        VStack(alignment: .leading, spacing: 4) {
                            MessageSelectableText(
                                content: diff.textContent(isExpanded: isExpanded),
                                style: textStyle,
                                fillsWidth: message.role == .assistant
                            )
                            ConversationFoldToggleButton(
                                isExpanded: isExpanded,
                                accessibilityIDPrefix: "conversation.message.diff.\(diff.blockID)"
                            ) {
                                if isExpanded {
                                    expandedFoldedBlockIDs.remove(diff.blockID)
                                } else {
                                    expandedFoldedBlockIDs.insert(diff.blockID)
                                }
                            }
                        }
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    enum MarkdownContentChunk: Identifiable {
        case standard(startIndex: Int, blocks: [MarkdownBlock])
        case foldableDiff(MessageTextDocument.FoldableDiffBlock)
        case artifact(HTMLArtifact, ordinal: Int)

        var id: String {
            switch self {
            case .artifact(_, let ordinal):
                return "artifact-\(ordinal)"
            case .standard(_, let blocks):
                return "standard-\(blocks.first?.id ?? 0)"
            case .foldableDiff(let diff):
                return "diff-\(diff.blockID)"
            }
        }
    }

    static func markdownContentChunks(
        for blocks: [MarkdownBlock], artifacts: [Int: [HTMLArtifact]] = [:]
    ) -> [MarkdownContentChunk] {
        var chunks: [MarkdownContentChunk] = []
        var standardStartIndex = 0
        var ordinal = 0
        for index in 0...blocks.count {
            let diff = index < blocks.count ? MessageTextDocument.foldableDiffBlock(for: blocks[index]) : nil
            guard diff != nil || artifacts[index] != nil else { continue }
            if standardStartIndex < index {
                chunks.append(.standard(
                    startIndex: standardStartIndex,
                    blocks: Array(blocks[standardStartIndex..<index])
                ))
            }
            for artifact in artifacts[index] ?? [] {
                chunks.append(.artifact(artifact, ordinal: ordinal))
                ordinal += 1
            }
            standardStartIndex = index
            if let diff {
                chunks.append(.foldableDiff(diff))
                standardStartIndex += 1
            }
        }
        if standardStartIndex < blocks.endIndex {
            chunks.append(.standard(
                startIndex: standardStartIndex,
                blocks: Array(blocks[standardStartIndex...])
            ))
        }
        return chunks
    }

    private var isAssistantDocument: Bool {
        message.role == .assistant && message.kind == .message
    }

    /// 纵深防御：在异步吊销事件送达之前，拒绝为进行中、失败或已中断的助手消息渲染任何 A2UI 卡片（含折叠态）。
    static func permitsA2UICards(for message: ConversationMessage) -> Bool {
        guard message.role == .assistant,
              message.kind == .message,
              message.sendStatus == .confirmed else {
            return false
        }
        switch message.turnLifecycle {
        case .failed, .interrupted, .inProgress:
            return false
        case .completed, .unknown, nil:
            return true
        }
    }

    private var isQuestionReply: Bool {
        message.role == .user && message.kind == .questionReply
    }

    private var shouldRenderMarkdownMessage: Bool {
        guard message.kind == .message else {
            return false
        }
        return message.role == .assistant
            || (message.role == .user && ConversationMarkdownPresentation.containsLink(in: userDisplayContent))
    }

    private var userDisplayContent: String {
        ConversationUserMessagePresentation.displayContent(from: message.content)
    }

    private var shouldRenderUserImages: Bool {
        message.role == .user
            && message.kind == .message
            && (!payloadImageItems.isEmpty || !contentImageReferences.isEmpty)
    }

    private var shouldRenderStructuredUserPayload: Bool {
        message.role == .user
            && message.kind == .message
            && (!payloadSkillItems.isEmpty || !payloadMentionItems.isEmpty || !payloadFileItems.isEmpty)
    }

    private func structuredUserContent(style: MarkdownStyle) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            let text = structuredPayloadText
            if !text.isEmpty {
                userTextContent(text, plan: userMarkdownPlan(for: text), style: style)
            }
            userPayloadAccessories(style: style)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func userMarkdownPlan(for text: String) -> MessageRenderPlan? {
        guard ConversationMarkdownPresentation.containsLink(in: text) else { return nil }
        return MessageRenderPlanCache.shared.plan(for: message, rendering: text)
    }

    @ViewBuilder
    private func userTextContent(
        _ text: String, plan: MessageRenderPlan?, style: MarkdownStyle, context: ConversationImageGalleryContext? = nil
    ) -> some View {
        if let plan {
            markdownContent(blocks: plan.blocks, style: style, context: context)
        } else {
            MessagePlainText(text: text, style: style)
        }
    }

    private var structuredPayloadText: String {
        if !payloadText.isEmpty {
            return payloadText
        }
        var text = message.content
        for item in payloadSkillItems + payloadMentionItems + payloadFileItems {
            text = text.replacingOccurrences(of: item.previewText, with: "")
        }
        return ConversationUserMessagePresentation.displayContent(from: text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @ViewBuilder
    private func userPayloadAccessories(style: MarkdownStyle) -> some View {
        ForEach(payloadSkillItems) { item in
            if case .skill(let name, let path) = item {
                let capability = skills.first { $0.path == path || $0.name == name }
                SkillInvocationCard(
                    metadata: SkillVisualMetadata(name: name, path: path, capability: capability),
                    sendStatus: message.sendStatus,
                    // 浅色用户气泡是中性浅底，必须使用主题深色文字；
                    // 只有深色主题继续使用原有的高对比白字样式。
                    usesUserBubbleContrast: themeStore.tokens(for: colorScheme).resolvedScheme == .dark
                )
                .environmentObject(themeStore)
            }
        }

        ForEach(payloadFileItems) { item in
            if case .uploadedFile(let file) = item {
                HStack(spacing: 10) {
                    Image(systemName: "doc")
                        .font(themeStore.uiFont(.headline, weight: .semibold))
                        .frame(width: 36, height: 36)
                        .background(
                            themeStore.tokens(for: colorScheme).selectionFill,
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(file.name)
                            .font(style.bodyFont.weight(.semibold))
                            .lineLimit(2)
                        Text(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))
                            .font(style.captionFont)
                            .foregroundStyle(style.secondaryColor)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(10)
                .background(
                    themeStore.tokens(for: colorScheme).elevatedSurface,
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
            }
        }

        let accessoryText = payloadAccessoryText
        if !accessoryText.isEmpty {
            Text(accessoryText)
                .font(style.captionFont)
                .foregroundStyle(style.secondaryColor)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var payloadImageItems: [CodexAppServerUserInput] {
        guard let payload = message.turnPayload else {
            return []
        }
        return payload.input.filter { ConversationImageSource.input($0) != nil }
    }

    private var contentImageReferences: [ConversationFileReference] {
        guard message.turnPayload == nil || payloadImageItems.isEmpty else {
            return []
        }
        return ConversationFileReferenceDetector.imageReferences(
            in: ConversationUserMessagePresentation.imageReferenceContent(from: message.content)
        )
    }

    private var userImageSources: [ConversationImageSource] {
        let payloadSources = payloadImageItems.compactMap(ConversationImageSource.input)
        if !payloadSources.isEmpty {
            return payloadSources
        }
        return contentImageReferences.map { .localPath($0.path) }
    }

    private var userImageText: String {
        if !payloadImageItems.isEmpty {
            return payloadText
        }
        return contentTextWithoutImagePaths
    }

    private var payloadText: String {
        guard let payload = message.turnPayload else {
            return ""
        }
        let text = payload.input.compactMap { item in
            if case .text(let text, _) = item {
                return text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return nil
        }
        .filter { !$0.isEmpty }
        .joined(separator: "\n")
        return ConversationUserMessagePresentation.displayContent(from: text)
    }

    private var contentTextWithoutImagePaths: String {
        var text = userDisplayContent
        for reference in contentImageReferences {
            let fileURL = URL(fileURLWithPath: reference.path).absoluteString
            let variants = [
                reference.path,
                reference.path.replacingOccurrences(of: " ", with: "\\ "),
                fileURL,
                fileURL.removingPercentEncoding ?? fileURL,
                L10n.format("ui.image_value", reference.name),
                L10n.text("ui.image_attachment")
            ]
            for variant in variants where !variant.isEmpty {
                text = text.replacingOccurrences(of: variant, with: "")
            }
        }
        text = strippedUserFileMentionPrompt(from: text)
        return text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "：:，,。.；;"))
    }

    private func strippedUserFileMentionPrompt(from text: String) -> String {
        for marker in ["## My request for Codex:", "## My request for Codex："] {
            if let range = text.range(of: marker, options: [.caseInsensitive]) {
                return String(text[range.upperBound...])
            }
        }
        return text
    }

    private var payloadAccessoryText: String {
        guard let payload = message.turnPayload else {
            return ""
        }
        return payload.input.compactMap { item in
            switch item {
            case .mention:
                return item.previewText
            case .text, .image, .localImage, .uploadedFile, .skill:
                return nil
            }
        }
        .joined(separator: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var payloadSkillItems: [CodexAppServerUserInput] {
        message.turnPayload?.input.filter { item in
            if case .skill = item { return true }
            return false
        } ?? []
    }

    private var payloadMentionItems: [CodexAppServerUserInput] {
        message.turnPayload?.input.filter { item in
            if case .mention = item { return true }
            return false
        } ?? []
    }

    private var payloadFileItems: [CodexAppServerUserInput] {
        message.turnPayload?.input.filter { item in
            if case .uploadedFile = item { return true }
            return false
        } ?? []
    }

    private func fileReferences(in content: String, renderedBlocks: [MarkdownBlock]) -> [ConversationFileReference] {
        guard isAssistantDocument, message.sendStatus != .sending else {
            return []
        }
        return ConversationFileReferencePresentation.references(in: content, renderedBlocks: renderedBlocks)
    }

    private var htmlMessageID: String { message.stableID ?? message.id.uuidString }

    @ViewBuilder
    private func artifactCard(_ artifact: HTMLArtifact, ordinal: Int, preferred: Bool) -> some View {
        let key = HTMLPreviewKey(messageID: htmlMessageID, artifact: artifact, ordinal: ordinal)
        if case .file(let reference, false) = artifact {
            HTMLInlineCard(key: key, preferred: preferred) { Task { await preview(reference) } }
                .disabled(previewingPath != nil)
            if let previewError {
                Text(previewError).foregroundStyle(.red).font(.caption)
            }
        } else {
            HTMLInlineCard(key: key, preferred: preferred)
        }
    }

    private func preview(_ reference: ConversationFileReference) async {
        previewingPath = reference.path
        previewError = nil
        defer {
            if previewingPath == reference.path {
                previewingPath = nil
            }
        }
        do {
            previewURL = try await previewFile(reference.path)
        } catch {
            previewError = userFacingPreviewError(error)
        }
    }

    private func userFacingPreviewError(_ error: Error) -> String {
        FilePreviewErrorPresentation.message(for: error)
    }

    private var contentAlignment: Alignment {
        message.role == .user ? .trailing : .leading
    }

    private var maxContentWidth: CGFloat {
        message.role == .user ? layout.userBubbleMaxWidth : layout.assistantBubbleMaxWidth
    }

    private var background: Color {
        let tokens = themeStore.tokens(for: colorScheme)
        switch message.role {
        case .user:
            return tokens.userBubble
        default:
            return tokens.assistantBubble
        }
    }

    private var bubbleBorder: Color {
        let tokens = themeStore.tokens(for: colorScheme)
        return tokens.border.opacity(message.role == .assistant ? 0.58 : 0.54)
    }

    private var foreground: Color {
        let tokens = themeStore.tokens(for: colorScheme)
        return message.role == .user ? userBubbleForeground : tokens.conversationPrimaryText
    }

    private var userBubbleForeground: Color {
        themeStore.tokens(for: colorScheme).userBubbleForeground
    }
}

enum ConversationFileReferencePresentation {
    static func references(in text: String, renderedBlocks: [MarkdownBlock]) -> [ConversationFileReference] {
        var imagePaths = Set<String>()
        func collectImages(_ blocks: [MarkdownBlock]) {
            for block in blocks {
                switch block.kind {
                case .image(let reference):
                    if case .localPath = ConversationImageSource.markdown(reference.source) {
                        imagePaths.formUnion(ConversationFileReferenceDetector.imageReferences(in: reference.source, limit: 1).map(\.path))
                    }
                case .blockquote(let children), .proposedPlan(let children, _):
                    collectImages(children)
                case .bulletList(let items, _), .orderedList(_, let items, _):
                    items.forEach { collectImages($0.blocks) }
                case .taskList(let items):
                    items.forEach { collectImages($0.blocks) }
                default:
                    break
                }
            }
        }
        collectImages(renderedBlocks)
        // 图片卡已有预览入口；只在展示层去重，不改变与 agentd 共用的识别/授权规则。
        // 先排除图片再应用原有 5 项上限，避免多张图片挤掉后面的 PDF/CSV。
        // 不展示超出 agentd 单段正文 64 项授权扫描窗口的引用。
        let scanLimit = min(64, 5 + imagePaths.count)
        return Array(ConversationFileReferenceDetector.references(in: text, limit: scanLimit)
            .filter { !imagePaths.contains($0.path) }
            .prefix(5))
    }
}
