import SwiftUI

struct UserMessageFooterPresentation: Equatable {
    enum Status: Equatable {
        case sending, delivered, queued, unconfirmed, failed
        case text(String)

        var label: String {
            switch self {
            case .sending: L10n.text("ui.sending")
            case .delivered: L10n.text("ui.message_status_sent")
            case .queued: L10n.text("ui.message_status_queued")
            case .unconfirmed: L10n.text("ui.message_status_unconfirmed")
            case .failed: L10n.text("ui.sending_failed")
            case .text(let text): text
            }
        }
    }

    let status: Status?
    let timestampText: String?
    let isTimestampFallback: Bool
    let timestampDetails: String

    var statusText: String? { status?.label }
    var isFailure: Bool { status == .failed }

    var isEmpty: Bool {
        status == nil && timestampText == nil
    }

    var timestampAccessibilityLabel: String? {
        guard let timestampText else { return nil }
        return isTimestampFallback
            ? L10n.format("ui.message_time_full_estimate_value", timestampText)
            : L10n.format("ui.message_time_value", timestampText)
    }

    var accessibilityLabel: String {
        switch (statusText, timestampAccessibilityLabel) {
        case let (status?, time?):
            return "\(status), \(time)"
        case let (status?, nil):
            return status
        case let (nil, time?):
            return time
        case (nil, nil):
            return ""
        }
    }

    /// 统一收敛用户消息底部的投递状态与时间，避免气泡内外各显示一套状态或两行叠字。
    static func make(
        for message: ConversationMessage,
        showsActiveDeliveryStatus: Bool,
        showsTimestamp: Bool
    ) -> Self {
        Self(
            status: status(for: message, showsActiveDeliveryStatus: showsActiveDeliveryStatus),
            timestampText: showsTimestamp ? message.displayTimestampText : nil,
            isTimestampFallback: message.isTimestampFallback,
            timestampDetails: message.timestampCaptionText
        )
    }

    private static func status(
        for message: ConversationMessage,
        showsActiveDeliveryStatus: Bool
    ) -> Status? {
        let ordinary = message.role == .user && message.kind == .message
            && (message.userDelivery == nil || message.userDelivery == .queued)
        switch message.sendStatus {
        case .failed:
            return .failed
        case .sending:
            if ordinary { return .sending }
            if message.userDelivery == .guided || message.userDelivery == .injected {
                return .text(L10n.text("ui.message_status_steering"))
            }
            return .text(L10n.text("ui.sending"))
        case .uncertain:
            return message.userDelivery == .desktopQueued ? nil : .unconfirmed
        case .sent, .confirmed:
            // 回显和历史合并保留本次提交的 clientMessageID。回复出现后仍显示送达，
            // 不给没有投递标识的旧历史、提问答复或电脑排队占位补勾。
            if ordinary && (message.clientMessageID != nil || showsActiveDeliveryStatus) {
                return .delivered
            }
            if message.userDelivery == .injected {
                return .text(L10n.text("ui.message_status_steered"))
            }
            guard message.sendStatus == .sent, showsActiveDeliveryStatus else { return nil }
            let key = message.userDelivery == .desktopQueued ? "ui.message_status_desktop_queued" : "ui.message_status_sent"
            return .text(L10n.text(key))
        case .local:
            return message.userDelivery == .queued ? .queued : .text(L10n.text("ui.to_be_sent"))
        }
    }
}

struct MessageRow: View, Equatable {
    @ScaledMetric(relativeTo: .footnote) var captionSize: CGFloat = ConversationMetrics.metadataSize
    @ScaledMetric(relativeTo: .caption) private var timestampSize: CGFloat = 12
    @Environment(\.conversationTimestampPlacement) private var timestampPlacement
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    let message: ConversationMessage
    let themeVersion: Int
    let layout: ConversationLayout
    let showsActiveDeliveryStatus: Bool
    let showsCrossSessionOrigin: Bool
    let skills: [SkillCapability]
    let retry: (ConversationMessage) -> Void
    let stop: () -> Void
    let previewFile: (String) async throws -> URL
    var htmlProvider: ConversationTimelineProvider?
    var suppressesDocumentFileReferences = false
    var allowsSkillNameFallback = true

    // 只有内容 fingerprint / 状态变化时才重绘；长消息内容本身不参与这里的逐行比较。
    static func == (lhs: MessageRow, rhs: MessageRow) -> Bool {
        lhs.message.id == rhs.message.id
            && lhs.message.clientMessageID == rhs.message.clientMessageID
            && lhs.message.role == rhs.message.role
            && lhs.message.kind == rhs.message.kind
            && lhs.message.sendStatus == rhs.message.sendStatus
            && lhs.message.revision == rhs.message.revision
            && lhs.message.userDelivery == rhs.message.userDelivery
            && lhs.message.createdAt == rhs.message.createdAt
            && lhs.message.updatedAt == rhs.message.updatedAt
            && lhs.message.isTimestampFallback == rhs.message.isTimestampFallback
            && lhs.message.renderFingerprint == rhs.message.renderFingerprint
            && lhs.message.turnPayload == rhs.message.turnPayload
            && lhs.message.activityPayload == rhs.message.activityPayload
            && lhs.themeVersion == rhs.themeVersion
            && lhs.layout == rhs.layout
            && lhs.showsActiveDeliveryStatus == rhs.showsActiveDeliveryStatus
            && lhs.showsCrossSessionOrigin == rhs.showsCrossSessionOrigin
            && lhs.skills == rhs.skills
            && lhs.htmlProvider == rhs.htmlProvider
            && lhs.suppressesDocumentFileReferences == rhs.suppressesDocumentFileReferences
            && lhs.allowsSkillNameFallback == rhs.allowsSkillNameFallback
    }

    var body: some View {
        Group {
            switch message.role {
            case .user:
                userRow
            case .assistant:
                assistantRow
            case .system:
                systemRow
            }
        }
        .frame(maxWidth: .infinity, alignment: rowAlignment)
    }

    private var userRow: some View {
        HStack(spacing: 0) {
            Spacer(minLength: layout.messageSideSpacer)
            VStack(alignment: .trailing, spacing: 4) {
                if showsCrossSessionOrigin {
                    crossSessionOriginBadge
                }
                ConversationMessageContent(
                    message: message,
                    layout: layout,
                    skills: skills,
                    retry: retry,
                    stop: stop,
                    previewFile: previewFile,
                    allowsSkillNameFallback: allowsSkillNameFallback
                )
                userFooterCaption
                    .padding(.trailing, 3)
            }
        }
    }

    private var crossSessionOriginBadge: some View {
        Label(L10n.text("ui.created_from_another_conversation"), systemImage: "arrow.triangle.branch")
            .font(themeStore.uiFont(size: captionSize, weight: .semibold))
            .foregroundStyle(themeStore.tokens(for: colorScheme).conversationSecondaryText)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                themeStore.tokens(for: colorScheme).selectionFill,
                in: Capsule(style: .continuous)
            )
            .accessibilityElement(children: .combine)
    }

    private var assistantRow: some View {
        HStack(spacing: 0) {
            if message.kind == .commentary {
                ConversationCommentaryRow(message: message, layout: layout, stop: stop)
            } else {
                ConversationMessageContent(
                    message: message,
                    layout: layout,
                    skills: skills,
                    retry: retry,
                    stop: stop,
                    previewFile: previewFile,
                    htmlProvider: htmlProvider,
                    suppressesDocumentFileReferences: suppressesDocumentFileReferences
                )
            }
            Spacer(minLength: layout.assistantSideSpacer)
        }
    }

    private var systemRow: some View {
        Group {
            if isCenteredSystemNotice {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    SystemNotice(message: message, layout: layout)
                    Spacer(minLength: 0)
                }
            } else {
                HStack(spacing: 0) {
                    RuntimeSummaryCard(message: message, layout: layout)
                    Spacer(minLength: layout.messageSideSpacer)
                }
            }
        }
    }

    private var isCenteredSystemNotice: Bool {
        message.kind == .message
    }

    private var showsUserTimestamp: Bool {
        timestampPlacement.showsInline(voiceOver: voiceOverEnabled)
    }

    // 普通发送的图标固定在时间右侧；时间折叠时仍保留图标。
    @ViewBuilder
    private var userFooterCaption: some View {
        let footer = UserMessageFooterPresentation.make(
            for: message,
            showsActiveDeliveryStatus: showsActiveDeliveryStatus,
            showsTimestamp: showsUserTimestamp
        )
        let tokens = themeStore.tokens(for: colorScheme)
        // 底部元信息行位于气泡外且不叠 sending 透明度，统一使用常态时间前景色，避免发送中时间偏亮、完成后跳变。
        let timestampForeground = tokens.userMessageTimestampForeground(isSending: false)
        let resolvedTimestampForeground = footer.isTimestampFallback
            ? tokens.conversationTertiaryText
            : timestampForeground
        if footer.isFailure {
            HStack(spacing: 5) {
                Image(systemName: "exclamationmark.circle")
                    .accessibilityHidden(true)
                Text(L10n.text("ui.sending_failed"))
                // 队列发送可能还在核对回执，只通过队列自己的入口重试。
                if message.kind == .message, message.userDelivery == nil {
                    Button(L10n.text("ui.retry")) { retry(message) }
                        .buttonStyle(.borderless)
                        .foregroundStyle(tokens.primaryAction)
                        .fontWeight(.medium)
                }
                if let time = footer.timestampText {
                    Text(verbatim: "· " + time)
                        .monospacedDigit()
                        .foregroundStyle(resolvedTimestampForeground)
                        .accessibilityLabel(footer.timestampAccessibilityLabel ?? time)
                        .accessibilityValue(footer.timestampDetails)
                }
            }
            .font(themeStore.uiFont(size: timestampSize))
            .foregroundStyle(.red)
            .fixedSize(horizontal: false, vertical: true)
        } else if let status = footer.status {
            let iconOnly = status == .sending || status == .delivered
            HStack(spacing: 5) {
                if !iconOnly {
                    if status == .unconfirmed {
                        Image(systemName: "questionmark.circle")
                    } else if status == .queued {
                        Image(systemName: "clock")
                    }
                    Text(status.label)
                }
                if let time = footer.timestampText {
                    Text(verbatim: (iconOnly ? "" : "· ") + time)
                        .monospacedDigit()
                        .foregroundStyle(resolvedTimestampForeground)
                }
                if iconOnly {
                    MessageDeliveryMark(sending: status == .sending, size: timestampSize)
                }
            }
            .font(themeStore.uiFont(size: timestampSize))
            .foregroundStyle(tokens.conversationSecondaryText)
            .multilineTextAlignment(.trailing)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(footer.accessibilityLabel)
            .accessibilityValue(footer.timestampText == nil ? "" : footer.timestampDetails)
            .help(footer.accessibilityLabel)
        } else if let timestampText = footer.timestampText {
            MessageTimestampCaption(
                text: timestampText,
                isFallback: footer.isTimestampFallback,
                foreground: timestampForeground,
                details: footer.timestampDetails
            )
        }
    }

    private var rowAlignment: Alignment {
        switch message.role {
        case .user:
            return .trailing
        case .assistant:
            return .leading
        case .system:
            return isCenteredSystemNotice ? .center : .leading
        }
    }
}

private struct MessageDeliveryMark: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let sending: Bool
    let size: CGFloat

    var body: some View {
        Group {
            if sending {
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { context in
                    let phase = (context.date.timeIntervalSinceReferenceDate / 0.9).truncatingRemainder(dividingBy: 1)
                    let stroke = StrokeStyle(lineWidth: size / 8, lineCap: .round)
                    ZStack {
                        Circle().stroke(style: stroke).opacity(0.24)
                        Circle()
                            .trim(from: 0, to: 0.3)
                            .stroke(style: stroke)
                            .rotationEffect(.degrees(reduceMotion ? -90 : phase * 360))
                    }
                }
            } else {
                Image(systemName: "checkmark")
                    .font(.system(size: size, weight: .semibold))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
