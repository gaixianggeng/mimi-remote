import SwiftUI

struct NotificationDetailPresentation {
    let intent: UUID
    let reading: NotificationReading?
    let reference: String?
    let close: () -> Void
    let retry: () -> Void
}

/// 复用会话排版，但不构造消息或输入框。纯文本不会解析链接、远程图片、表单或工具动作。
struct NotificationSessionReadingView: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @EnvironmentObject private var sessionStore: SessionStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    private var typography = ConversationTypography()
    let detail: NotificationDetailPresentation
    let isPhone: Bool

    init(detail: NotificationDetailPresentation, isPhone: Bool) {
        self.detail = detail
        self.isPhone = isPhone
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let positioningID = detail.reading?.positioningID
        GeometryReader { proxy in
            let layout = ConversationLayout(containerWidth: proxy.size.width, horizontalSizeClass: horizontalSizeClass)
            ScrollView {
                if let reading = detail.reading, let text = reading.reply?.text {
                    reply(text, reading: reading, tokens: tokens)
                        .frame(maxWidth: layout.assistantBubbleMaxWidth, alignment: .leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(layout.messageRowInsets)
                } else {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach([0.72, 0.92, 0.48], id: \.self) { fraction in
                            Capsule().fill(tokens.secondaryText.opacity(0.12))
                                .frame(width: layout.assistantBubbleMaxWidth * fraction, height: 12)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(layout.messageRowInsets)
                    .accessibilityHidden(true)
                }
            }
            .onScrollPhaseChange { _, phase, context in
                guard let reading = detail.reading, sessionStore.notificationNavigation.reading?.id == reading.id else { return }
                if phase == .idle {
                    let geometry = context.geometry
                    sessionStore.notificationNavigation.reading?.scrollOffset = max(0, geometry.contentOffset.y + geometry.contentInsets.top)
                }
                sessionStore.notificationNavigation.reading?.isScrolling = phase != .idle
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                status(tokens: tokens)
                    .frame(width: min(layout.composerAvailableWidth, layout.composerMaxWidth))
                    .padding(.top, layout.composerTopPadding)
                    .padding(.bottom, isPhone ? PhoneComposerPresentation.dockBottomPadding(
                        bottomSafeAreaInset: proxy.safeAreaInsets.bottom, isKeyboardVisible: false
                    ) : layout.composerBottomPadding)
            }
        }
        .background(tokens.conversationCanvasBackground.ignoresSafeArea())
        .task(id: positioningID) {
            // 历史已到但目标行被折叠或详情未挂载时，保留正在读的回复，并允许手动进入会话。
            guard let positioningID else { return }
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, sessionStore.notificationNavigation.reading?.positioningID == positioningID else { return }
            sessionStore.notificationNavigation.reading?.phase = .historyAvailable
        }
        .onDisappear {
            // 旋转换布局时，销毁中的 ScrollView 可能不再送达 idle。
            guard let reading = detail.reading, sessionStore.notificationNavigation.reading?.id == reading.id,
                  reading.isScrolling else { return }
            sessionStore.notificationNavigation.reading?.isScrolling = false
        }
        .onAppear {
            NotificationRouteDiagnostics.record(
                stage: NotificationRouteDiagnostics.Stage.reading, outcome: "detail_visible", correlation: detail.reference
            )
        }
    }

    private func reply(_ text: String, reading: NotificationReading, tokens: ThemeTokens) -> some View {
        let style = MarkdownStyle.make(role: .assistant, colorScheme: colorScheme,
                                       fontScale: typography.scale(preference: themeStore.fontScale), tokens: tokens)
        // 正式消息由段落样式提供段距，纯文本也只保留一个段落分隔符。
        let paragraphs = text.split(whereSeparator: \.isNewline).joined(separator: "\n")
        return VStack(alignment: .leading, spacing: ConversationMetrics.paragraphSpacing) {
            if !reading.isTarget {
                Label(L10n.text("ui.notification_saved_reply"), systemImage: "clock")
                    .font(themeStore.uiFont(.subheadline, weight: .semibold))
                    .foregroundStyle(tokens.secondaryText)
            }
            MessagePlainText(text: paragraphs, style: style, fillsWidth: true)
                .fixedSize(horizontal: false, vertical: true)
                .allowsHitTesting(false)
                .privacySensitive()
                .accessibilityIdentifier("conversation.notification.reply")
                .onAppear {
                    NotificationRouteDiagnostics.record(
                        stage: NotificationRouteDiagnostics.Stage.reading,
                        outcome: reading.isTarget ? "target_visible" : "previous_visible",
                        reason: reading.fromCache ? "local" : "host", correlation: detail.reference,
                        elapsedMilliseconds: NotificationRouteDiagnostics.elapsedMilliseconds(since: reading.authorizedAt)
                    )
                }
        }
    }

    private func status(tokens: ThemeTokens) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "lock").accessibilityLabel(L10n.text("ui.read_only"))
            switch detail.reading?.phase {
            case .retry:
                Text(L10n.text("ui.notification_sync_failed"))
                Spacer(minLength: 0)
                Button(action: detail.retry) {
                    Label(L10n.text("ui.retry"), systemImage: "arrow.clockwise")
                        .frame(minWidth: ConversationMetrics.hitTarget, minHeight: ConversationMetrics.hitTarget)
                        .contentShape(Rectangle())
                }
                .foregroundStyle(tokens.accentText)
            case .historyAvailable:
                Button(action: detail.close) {
                    Label(L10n.text("ui.open_in_session"), systemImage: "arrow.right")
                        .frame(minHeight: ConversationMetrics.hitTarget).contentShape(Rectangle())
                }
                .foregroundStyle(tokens.accentText)
                Spacer(minLength: 0)
            case .syncing, .positioning, nil:
                if let reading = detail.reading, reading.reply != nil {
                    Text(reading.isTarget ? L10n.text("ui.notification_sync_history") : L10n.text("ui.notification_sync_reply"))
                } else {
                    Text(L10n.text("ui.loading_session_records"))
                }
                Spacer(minLength: 0)
                ProgressView().controlSize(.small)
            }
        }
        .font(themeStore.uiFont(.subheadline))
        .foregroundStyle(tokens.secondaryText)
        .buttonStyle(.borderless)
        .frame(minHeight: ConversationMetrics.hitTarget)
        .padding(.horizontal, ConversationMetrics.phoneInset)
        .padding(.vertical, ConversationMetrics.composerSpacing)
        .modifier(ComposerCardSurfaceModifier(
            shape: RoundedRectangle(cornerRadius: 26, style: .continuous), tokens: tokens, colorScheme: colorScheme,
            reduceTransparency: reduceTransparency, increasedContrast: contrast == .increased, usesFloatingGlass: true,
            voiceAccentBorderColor: nil, solidBorderColor: tokens.border, borderWidth: 1, presentsInGlassContainer: !isPhone
        ))
    }
}
