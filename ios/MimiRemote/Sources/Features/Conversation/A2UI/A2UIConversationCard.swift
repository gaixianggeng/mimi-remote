import SwiftUI

/// 对话消息内联展示的官方 A2UI 卡片外壳。
///
/// 保持原始助手正文与 `.a2ui.jsonl` 文件链接完整可见；仅在服务端通过当前连接签发
/// `A2UIArtifactDescriptor` 时渲染，所有加载、缓存与取消均归 `A2UIConversationController` 托管。
struct A2UIConversationCard: View {
    let descriptor: A2UIArtifactDescriptor
    let messageID: String
    @Environment(\.conversationA2UIContext) private var context

    var body: some View {
        Group {
            if let context, context.scope.isEligible {
                A2UIConversationCardBody(
                    descriptor: descriptor,
                    messageID: messageID,
                    scope: context.scope,
                    controller: context.controller
                )
            }
        }
        .modifier(AutomaticA2UIPreview(descriptor: descriptor, messageID: messageID))
    }
}

private struct A2UIConversationCardBody: View {
    let descriptor: A2UIArtifactDescriptor
    let messageID: String
    let scope: A2UIConversationScope
    @ObservedObject var controller: A2UIConversationController
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicType
    @State private var redoReview: A2UIRedoHTMLReviewSession?

    private var cardScope: A2UICardScope {
        controller.cardScope(for: descriptor, messageID: messageID, in: scope)
    }

    private var presentationState: A2UICardPresentationState {
        controller.state(for: cardScope, in: scope)
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        Group {
            switch presentationState {
            case .collapsed:
                collapsedCard(tokens: tokens)
            case .loading:
                loadingCard(tokens: tokens)
            case .ready:
                readyCard(tokens: tokens)
            case .validationFailed(let failure):
                validationFailedCard(failure: failure, tokens: tokens)
            case .fetchFailed(let failure):
                fetchFailedCard(failure: failure, tokens: tokens)
            }
        }
        .frame(maxWidth: 580, alignment: .leading)
        .sheet(item: $redoReview) { session in
            A2UIRedoHTMLReviewSheetView(session: session, controller: controller)
                .environmentObject(sessionStore)
                .environmentObject(themeStore)
        }
    }

    private func collapsedCard(tokens: ThemeTokens) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return VStack(spacing: 0) {
            Button {
                controller.open(
                    descriptor,
                    messageID: messageID,
                    in: scope,
                    sessionStore: sessionStore,
                    automatic: false
                )
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "slider.horizontal.3")
                        .font(themeStore.uiFont(.body, weight: .medium))
                        .foregroundStyle(tokens.accent)
                        .frame(width: 34, height: 34)
                        .background(tokens.selectionFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: descriptor.displayName)
                            .font(themeStore.uiFont(.subheadline, weight: .semibold))
                            .foregroundStyle(tokens.primaryText)
                            .lineLimit(dynamicType.isAccessibilitySize ? nil : 1)
                            .truncationMode(.middle)
                        Text(L10n.text("ui.a2ui_card_subtitle"))
                            .font(themeStore.uiFont(.caption))
                            .foregroundStyle(tokens.secondaryText)
                    }

                    Spacer(minLength: 0)

                    HStack(spacing: 4) {
                        Text(L10n.text("ui.a2ui_expand"))
                        Image(systemName: "chevron.down")
                            .imageScale(.small)
                    }
                    .font(themeStore.uiFont(.footnote, weight: .medium))
                    .foregroundStyle(tokens.accent)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(minHeight: 54, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("conversation.a2ui.expand.\(descriptor.anchor)")
        }
        .background(tokens.elevatedSurface, in: shape)
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(tokens.border, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
    }

    private func loadingCard(tokens: ThemeTokens) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return VStack(alignment: .leading, spacing: 0) {
            cardHeader(tokens: tokens, showsRefresh: false)
            Divider()
            HStack(spacing: 10) {
                ProgressView()
                Text(L10n.text("ui.a2ui_loading"))
                    .font(themeStore.uiFont(.footnote))
                    .foregroundStyle(tokens.secondaryText)
            }
            .padding(14)
        }
        .background(tokens.elevatedSurface, in: shape)
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(tokens.border, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("conversation.a2ui.loading.\(descriptor.anchor)")
    }

    private func readyCard(tokens: ThemeTokens) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return VStack(alignment: .leading, spacing: 0) {
            cardHeader(tokens: tokens, showsRefresh: true)
            if let refreshError = controller.refreshError(for: cardScope) {
                Divider()
                HStack(spacing: 8) {
                    Image(systemName: "clock.arrow.circlepath")
                        .foregroundStyle(tokens.warning)
                        .accessibilityHidden(true)
                    Text(verbatim: refreshError.localizedDescription)
                        .font(themeStore.uiFont(.caption))
                        .foregroundStyle(tokens.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button(L10n.text("ui.retry")) {
                        controller.refresh(
                            descriptor,
                            messageID: messageID,
                            in: scope,
                            sessionStore: sessionStore
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityIdentifier("conversation.a2ui.refreshRetry.\(descriptor.anchor)")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(tokens.surface.opacity(0.6))
            }
            Divider()
            A2UIFormCardView(scope: cardScope, formStore: controller.formStore)
                .padding(10)
        }
        .background(tokens.elevatedSurface, in: shape)
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(tokens.border, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("conversation.a2ui.ready.\(descriptor.anchor)")
    }

    private func validationFailedCard(failure: A2UIValidationFailure, tokens: ThemeTokens) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let canRedo = controller.redoDestination(for: cardScope, in: scope, sessionStore: sessionStore) != nil
        return VStack(alignment: .leading, spacing: 0) {
            cardHeader(tokens: tokens, showsRefresh: true)
            Divider()
            A2UIFormFallbackView(
                failure: failure,
                blockOrdinal: descriptor.anchor,
                tokens: tokens,
                onRedoAsHTML: canRedo ? {
                    guard let destination = controller.redoDestination(
                        for: cardScope,
                        in: scope,
                        sessionStore: sessionStore
                    ) else {
                        return
                    }
                    redoReview = A2UIRedoHTMLReviewSession(
                        cardScope: cardScope,
                        conversationScope: scope,
                        destination: destination
                    )
                } : nil
            )
            .padding(10)
        }
        .background(tokens.elevatedSurface, in: shape)
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(tokens.border, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("conversation.a2ui.validationError.\(descriptor.anchor)")
    }

    private func fetchFailedCard(failure: A2UIArtifactFetchFailure, tokens: ThemeTokens) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return VStack(alignment: .leading, spacing: 0) {
            cardHeader(tokens: tokens, showsRefresh: false)
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: iconName(for: failure))
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(tokens.warning)
                        .accessibilityHidden(true)

                    Text(verbatim: failure.localizedDescription)
                        .font(themeStore.uiFont(.footnote))
                        .foregroundStyle(tokens.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("conversation.a2ui.errorMessage.\(descriptor.anchor)")
                }

                Button {
                    controller.refresh(
                        descriptor,
                        messageID: messageID,
                        in: scope,
                        sessionStore: sessionStore
                    )
                } label: {
                    Text(L10n.text("ui.retry"))
                        .frame(minWidth: 44, minHeight: 30)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("conversation.a2ui.retry.\(descriptor.anchor)")
            }
            .padding(14)
        }
        .background(tokens.elevatedSurface, in: shape)
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(tokens.border, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("conversation.a2ui.error.\(descriptor.anchor)")
    }

    private func cardHeader(tokens: ThemeTokens, showsRefresh: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "slider.horizontal.3")
                .font(themeStore.uiFont(.footnote, weight: .semibold))
                .foregroundStyle(tokens.accent)
                .accessibilityHidden(true)

            Text(verbatim: descriptor.displayName)
                .font(themeStore.uiFont(.footnote, weight: .semibold))
                .foregroundStyle(tokens.primaryText)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 0)

            if showsRefresh {
                Button {
                    controller.refresh(
                        descriptor,
                        messageID: messageID,
                        in: scope,
                        sessionStore: sessionStore
                    )
                } label: {
                    Group {
                        if controller.isRefreshing(cardScope) {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.body)
                        }
                    }
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(tokens.secondaryText)
                .disabled(controller.isRefreshing(cardScope))
                .accessibilityLabel(L10n.text("ui.refresh"))
                .accessibilityIdentifier("conversation.a2ui.refresh.\(descriptor.anchor)")
            }

            Button {
                controller.collapse(cardScope)
            } label: {
                Image(systemName: "chevron.up")
                    .font(.body)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(tokens.secondaryText)
            .accessibilityLabel(L10n.text("ui.a2ui_collapse"))
            .accessibilityIdentifier("conversation.a2ui.collapse.\(descriptor.anchor)")
        }
        .padding(.leading, 14)
        .padding(.trailing, 4)
    }

    private func iconName(for failure: A2UIArtifactFetchFailure) -> String {
        switch failure {
        case .tooLarge:
            return "doc.badge.ellipsis"
        case .busy:
            return "clock.arrow.circlepath"
        case .fileNotFound:
            return "doc.questionmark"
        case .unauthorized:
            return "lock.slash"
        case .corrupted, .unavailable:
            return "exclamationmark.triangle"
        }
    }
}

/// 仅对真实可见的最新正常完成回复自动展开服务端授权的 A2UI 卡片，
/// 复用 `ConversationPreviewTarget.latestReply` 排除失败、中断与流式进行中回合。
private struct AutomaticA2UIPreview: ViewModifier {
    let descriptor: A2UIArtifactDescriptor
    let messageID: String
    @Environment(\.automaticPreviewMessageID) private var latest
    @Environment(\.conversationA2UIContext) private var context
    @Environment(\.scenePhase) private var phase
    @EnvironmentObject private var sessionStore: SessionStore
    @State private var visible = false

    private struct Target: Equatable {
        let descriptor: A2UIArtifactDescriptor
        let messageID: String
        let scope: A2UIConversationScope
    }

    private var target: Target? {
        guard visible,
              phase == .active,
              latest == messageID,
              let context,
              context.scope.isEligible else {
            return nil
        }
        return Target(descriptor: descriptor, messageID: messageID, scope: context.scope)
    }

    func body(content: Content) -> some View {
        content
            .onAppear { visible = true }
            .onScrollVisibilityChange(threshold: 0.04) { visible = $0 }
            .onDisappear { visible = false }
            .task(id: target) {
                guard let target, let context else { return }
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                guard !Task.isCancelled,
                      sessionStore.a2uiConversationScope == target.scope,
                      sessionStore.canDisplayA2UI(scope: target.scope, sessionID: target.descriptor.sessionID),
                      sessionStore.isA2UIDescriptorAuthorized(target.descriptor) else {
                    return
                }
                context.controller.open(
                    target.descriptor,
                    messageID: target.messageID,
                    in: target.scope,
                    sessionStore: sessionStore,
                    automatic: true
                )
            }
    }
}
