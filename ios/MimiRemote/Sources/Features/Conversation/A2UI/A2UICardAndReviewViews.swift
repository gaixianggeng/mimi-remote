import A2UISwiftUI
import BasicCatalog
import SwiftUI

/// 承载单张隔离官方 A2UI 表单卡片：包含冲突处理区、官方 `Surface` 渲染、重置与「预览并加入草稿」入口。
struct A2UIFormCardView: View {
    let scope: A2UICardScope
    @ObservedObject var formStore: A2UIFormSessionStore
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var reviewSession: A2UIFrozenReviewSession?

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        Group {
            switch formStore.state(for: scope) {
            case .ready(let runtime):
                A2UIReadyFormCardBody(
                    runtime: runtime,
                    canOpenReview: canOpenReview(runtime: runtime),
                    onOpenReview: {
                        guard let snapshot = formStore.captureReviewSnapshot(
                            for: scope,
                            sessionStore: sessionStore
                        ) else { return }
                        reviewSession = A2UIFrozenReviewSession(snapshot: snapshot)
                    }
                )

            case .failed(let failure):
                A2UIFormFallbackView(
                    failure: failure,
                    blockOrdinal: scope.blockOrdinal,
                    tokens: tokens
                )

            case nil:
                EmptyView()
            }
        }
        .sheet(item: $reviewSession) { session in
            A2UIReviewSheetView(session: session, formStore: formStore)
                .environmentObject(sessionStore)
                .environmentObject(themeStore)
        }
    }

    private func canOpenReview(runtime: A2UICardRuntime) -> Bool {
        guard !runtime.hasUnresolvedConflicts, !runtime.document.fields.isEmpty else {
            return false
        }
        let lease = sessionStore.currentSelectionLease()
        guard lease.hostScope == scope.hostScope, lease.sessionID == scope.sessionID else {
            return false
        }
        return sessionStore.quoteDestination(for: lease) != nil
    }
}

private struct A2UIReadyFormCardBody: View {
    @ObservedObject var runtime: A2UICardRuntime
    let canOpenReview: Bool
    let onOpenReview: () -> Void
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)

        VStack(alignment: .leading, spacing: 14) {
            if !runtime.conflicts.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(runtime.conflicts) { conflict in
                        A2UIConflictBannerView(
                            conflict: conflict,
                            runtime: runtime,
                            tokens: tokens
                        )
                    }
                }
            }

            Surface(
                viewModel: runtime.surfaceViewModel,
                catalogs: [A2UIMimiCatalog.catalog, A2UIMimiVisualCatalog.catalog],
                defaultCatalogID: V10BasicCatalog.catalogURI
            )
            .environment(\.a2uiCardRuntime, runtime)
            .environment(\.a2uiAccent, runtime.document.visuals.coverTint.map { A2UISceneAccent($0, scheme: colorScheme) })
            .id("\(runtime.contentVersion)-\(runtime.surfaceViewModel.surfaceID)")
            .disabled(runtime.hasUnresolvedConflicts)
            .opacity(runtime.hasUnresolvedConflicts ? 0.6 : 1)

            if runtime.hasUnresolvedConflicts {
                Text(L10n.text("ui.a2ui_conflict_resolve_hint"))
                    .font(themeStore.uiFont(.footnote))
                    .foregroundStyle(tokens.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("a2ui.card.conflictHint.\(runtime.scope.blockOrdinal)")
            }

            HStack(spacing: 10) {
                if runtime.hasUserEdits {
                    Button {
                        runtime.resetToDefaults()
                    } label: {
                        Text(L10n.text("ui.a2ui_reset"))
                            .frame(minHeight: 30)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("a2ui.card.reset.\(runtime.scope.blockOrdinal)")
                }

                Spacer(minLength: 0)

                Button {
                    onOpenReview()
                } label: {
                    Text(L10n.text("ui.a2ui_review_button"))
                        .frame(minHeight: 30)
                }
                .buttonStyle(.borderedProminent)
                .tint(tokens.primaryAction)
                .foregroundStyle(tokens.primaryActionForeground)
                .disabled(!canOpenReview)
                .accessibilityIdentifier("a2ui.card.review.\(runtime.scope.blockOrdinal)")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tokens.planCardBackground, in: shape)
        .overlay {
            shape.strokeBorder(tokens.planCardBorder, lineWidth: 0.75)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("a2ui.card.\(runtime.scope.blockOrdinal)")
    }
}

private struct A2UIConflictBannerView: View {
    let conflict: A2UIFieldConflict
    @ObservedObject var runtime: A2UICardRuntime
    let tokens: ThemeTokens
    @EnvironmentObject private var themeStore: ThemeStore

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            switch conflict.kind {
            case .defaultChanged(_, let userValue, let newDefault):
                let kind = runtime.document.fieldByID[conflict.fieldID]?.kind
                let emptyLabel = L10n.text("ui.a2ui_empty_selection")
                let userDisplay = kind.map {
                    userValue.formattedText(for: $0, emptySelectionLabel: emptyLabel)
                } ?? ""
                let defaultDisplay = kind.map {
                    newDefault.formattedText(for: $0, emptySelectionLabel: emptyLabel)
                } ?? ""

                Text(L10n.format("ui.a2ui_conflict_default_title", conflict.label))
                    .font(themeStore.uiFont(.subheadline, weight: .semibold))
                    .foregroundStyle(tokens.primaryText)

                Text(L10n.format("ui.a2ui_conflict_default_detail", userDisplay, defaultDisplay))
                    .font(themeStore.uiFont(.footnote))
                    .foregroundStyle(tokens.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    Button {
                        runtime.resolveDefaultConflict(fieldID: conflict.fieldID, keepUserEdit: true)
                    } label: {
                        Text(L10n.text("ui.a2ui_conflict_keep_mine"))
                            .frame(minHeight: 30)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(tokens.primaryAction)
                    .foregroundStyle(tokens.primaryActionForeground)
                    .accessibilityIdentifier("a2ui.conflict.keep.\(conflict.fieldID)")

                    Button {
                        runtime.resolveDefaultConflict(fieldID: conflict.fieldID, keepUserEdit: false)
                    } label: {
                        Text(L10n.text("ui.a2ui_conflict_use_default"))
                            .frame(minHeight: 30)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("a2ui.conflict.useDefault.\(conflict.fieldID)")
                }

            case .semanticChanged(let reason, let previousUserDisplay, let newDefaultDisplay):
                Text(L10n.format("ui.a2ui_conflict_semantic_title", conflict.label))
                    .font(themeStore.uiFont(.subheadline, weight: .semibold))
                    .foregroundStyle(tokens.primaryText)

                if reason == .fieldRemoved || newDefaultDisplay == nil {
                    Text(L10n.format("ui.a2ui_conflict_removed_detail", previousUserDisplay))
                        .font(themeStore.uiFont(.footnote))
                        .foregroundStyle(tokens.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(
                        L10n.format(
                            "ui.a2ui_conflict_semantic_detail",
                            previousUserDisplay,
                            newDefaultDisplay ?? ""
                        )
                    )
                    .font(themeStore.uiFont(.footnote))
                    .foregroundStyle(tokens.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                }

                Button {
                    runtime.acceptSemanticConflict(fieldID: conflict.fieldID)
                } label: {
                    Text(L10n.text("ui.a2ui_conflict_accept_update"))
                        .frame(minHeight: 30)
                }
                .buttonStyle(.borderedProminent)
                .tint(tokens.primaryAction)
                .foregroundStyle(tokens.primaryActionForeground)
                .accessibilityIdentifier("a2ui.conflict.accept.\(conflict.fieldID)")
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tokens.elevatedSurface, in: shape)
        .overlay {
            shape.strokeBorder(tokens.warning.opacity(0.65), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("a2ui.conflict.\(conflict.fieldID)")
    }
}

/// 严格校验失败时的安全降级卡：明确告知未渲染，不输出任何半成品控件。
struct A2UIFormFallbackView: View {
    let failure: A2UIValidationFailure
    let blockOrdinal: Int
    let tokens: ThemeTokens
    var onRedoAsHTML: (() -> Void)? = nil
    @EnvironmentObject private var themeStore: ThemeStore

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(tokens.warning)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.text("ui.a2ui_fallback_title"))
                        .font(themeStore.uiFont(.subheadline, weight: .semibold))
                        .foregroundStyle(tokens.primaryText)

                    Text(verbatim: failure.localizedDescription)
                        .font(themeStore.uiFont(.footnote))
                        .foregroundStyle(tokens.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(onRedoAsHTML == nil ? "a2ui.card.fallback.text.\(blockOrdinal)" : "a2ui.card.fallback.\(blockOrdinal)")

            if let onRedoAsHTML {
                Divider()
                Button(action: onRedoAsHTML) {
                    Label(L10n.text("ui.a2ui_redo_html"), systemImage: "globe")
                        .font(themeStore.uiFont(.footnote, weight: .medium))
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .foregroundStyle(tokens.accent)
                .accessibilityIdentifier("conversation.a2ui.redoHTML.\(blockOrdinal)")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tokens.elevatedSurface, in: shape)
        .overlay {
            shape.strokeBorder(tokens.border, lineWidth: 0.75)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: onRedoAsHTML == nil ? .combine : .contain)
        .accessibilityIdentifier(onRedoAsHTML == nil ? "a2ui.card.fallback.\(blockOrdinal)" : "a2ui.card.fallback.container.\(blockOrdinal)")
    }
}

/// 单次离线网页重做核对会话：打开时冻结固定请求文案，绝不携带不可信文件内容、文件名或路径。
@MainActor
final class A2UIRedoHTMLReviewSession: Identifiable {
    let id = UUID()
    let cardScope: A2UICardScope
    let conversationScope: A2UIConversationScope
    let destination: ConversationQuoteDestination
    let quote: ConversationQuote
    let prompt: String

    init(
        cardScope: A2UICardScope,
        conversationScope: A2UIConversationScope,
        destination: ConversationQuoteDestination,
        prompt: String = A2UIP0Prompt.redoHTMLPrompt()
    ) {
        self.cardScope = cardScope
        self.conversationScope = conversationScope
        self.destination = destination
        self.quote = ConversationQuote(selection: conversationScope.selection)
        self.prompt = prompt
    }

    func isCurrent(in controller: A2UIConversationController, sessionStore: SessionStore) -> Bool {
        controller.redoDestination(
            for: cardScope,
            in: conversationScope,
            sessionStore: sessionStore
        ) == destination
    }

    /// 仅把固定重做请求追加到当前会话草稿一次，永不自动发送或批准。
    func confirmAppend(in controller: A2UIConversationController, sessionStore: SessionStore) throws {
        guard !quote.committed else { return }
        guard isCurrent(in: controller, sessionStore: sessionStore) else {
            throw ConversationQuoteFailure.unavailable
        }
        try quote.append(to: sessionStore, destination: destination, text: prompt)
    }
}

/// 离线网页重做请求核对弹窗：不提供格式切换或备注输入，确认前再次核对当前会话与卡片授权。
struct A2UIRedoHTMLReviewSheetView: View {
    let session: A2UIRedoHTMLReviewSession
    @ObservedObject var controller: A2UIConversationController
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicType

    @State private var errorMessage: String?
    @State private var contentHeight: CGFloat?

    private var isSessionCurrent: Bool {
        session.isCurrent(in: controller, sessionStore: sessionStore)
    }

    private var detents: Set<PresentationDetent> {
        if dynamicType.isAccessibilitySize {
            return [.large]
        }
        return [.height(max(320, (contentHeight ?? 310) + 76)), .large]
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(verbatim: session.prompt)
                        .font(themeStore.uiFont(.body))
                        .foregroundStyle(tokens.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(tokens.elevatedSurface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .accessibilityIdentifier("a2ui.review.summary")

                    Text(L10n.text("ui.a2ui_redo_html_hint"))
                        .font(themeStore.uiFont(.footnote))
                        .foregroundStyle(tokens.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)

                    if !isSessionCurrent {
                        Text(L10n.text("ui.a2ui_stale_snapshot"))
                            .font(themeStore.uiFont(.footnote, weight: .medium))
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("a2ui.review.staleError")
                    } else if let errorMessage {
                        Text(verbatim: errorMessage)
                            .font(themeStore.uiFont(.footnote))
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("a2ui.review.error")
                    }
                }
                .padding(18)
                .frame(maxWidth: 620, alignment: .leading)
                .frame(maxWidth: .infinity)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { contentHeight = $0 }
            }
            .scrollDismissesKeyboard(.interactively)
            .background(tokens.surface)
            .navigationTitle(L10n.text("ui.a2ui_redo_html_review"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("ui.cancel"), systemImage: "xmark") {
                        dismiss()
                    }
                    .labelStyle(.iconOnly)
                    .accessibilityIdentifier("a2ui.review.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.text("ui.a2ui_redo_html_append")) {
                        do {
                            try session.confirmAppend(in: controller, sessionStore: sessionStore)
                            dismiss()
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(tokens.primaryAction)
                    .foregroundStyle(tokens.primaryActionForeground)
                    .disabled(!isSessionCurrent)
                    .accessibilityIdentifier("a2ui.review.append")
                }
            }
        }
        .presentationSizing(DesktopSheetSizing(height: contentHeight.map { max(320, $0 + 76) }))
        .presentationDetents(detents)
        .onChange(of: isSessionCurrent, initial: true) { _, current in
            if !current {
                errorMessage = L10n.text("ui.a2ui_stale_snapshot")
            }
        }
    }
}

/// 预览与确认追加草稿表单：只展示打开时冻结的 `A2UIFrozenReviewSnapshot`，
/// 确认时再次核对作用域、`quoteDestination`、`contentVersion` 与 `editGeneration`。
struct A2UIReviewSheetView: View {
    let session: A2UIFrozenReviewSession
    @ObservedObject var formStore: A2UIFormSessionStore
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicType

    @State private var asJSON = false
    @State private var note = ""
    @State private var errorMessage: String?
    @State private var contentHeight: CGFloat?

    private var isSnapshotCurrent: Bool {
        session.isCurrent(in: formStore, sessionStore: sessionStore)
    }

    private var detents: Set<PresentationDetent> {
        if dynamicType.isAccessibilitySize || session.snapshot.fieldCount > 3 {
            return [.large]
        }
        return [.height(max(320, (contentHeight ?? 320) + 76)), .large]
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Picker(L10n.text("ui.a2ui_format"), selection: $asJSON) {
                        Text(L10n.text("ui.a2ui_format_text")).tag(false)
                        Text(verbatim: "JSON").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("a2ui.review.format")

                    VStack(alignment: .leading, spacing: 14) {
                        Text(verbatim: session.summary(asJSON: asJSON))
                            .font(asJSON ? .callout.monospaced() : themeStore.uiFont(.body))
                            .foregroundStyle(tokens.primaryText)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("a2ui.review.summary")

                        Divider()

                        TextField(L10n.text("ui.a2ui_note_placeholder"), text: $note, axis: .vertical)
                            .lineLimit(2...6)
                            .foregroundStyle(tokens.primaryText)
                            .accessibilityIdentifier("a2ui.review.comment")
                    }
                    .padding(16)
                    .background(tokens.elevatedSurface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                    Text(L10n.text("ui.a2ui_review_hint"))
                        .font(themeStore.uiFont(.footnote))
                        .foregroundStyle(tokens.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)

                    if !isSnapshotCurrent {
                        Text(L10n.text("ui.a2ui_stale_snapshot"))
                            .font(themeStore.uiFont(.footnote, weight: .medium))
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("a2ui.review.staleError")
                    } else if let errorMessage {
                        Text(verbatim: errorMessage)
                            .font(themeStore.uiFont(.footnote))
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("a2ui.review.error")
                    }
                }
                .padding(18)
                .frame(maxWidth: 620, alignment: .leading)
                .frame(maxWidth: .infinity)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { contentHeight = $0 }
            }
            .scrollDismissesKeyboard(.interactively)
            .background(tokens.surface)
            .navigationTitle(L10n.text("ui.a2ui_review_title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("ui.cancel"), systemImage: "xmark") {
                        dismiss()
                    }
                    .labelStyle(.iconOnly)
                    .accessibilityIdentifier("a2ui.review.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.text("ui.html_add_to_draft")) {
                        do {
                            try session.confirmAppend(
                                asJSON: asJSON,
                                note: note,
                                formStore: formStore,
                                sessionStore: sessionStore
                            )
                            dismiss()
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(tokens.primaryAction)
                    .foregroundStyle(tokens.primaryActionForeground)
                    .disabled(!isSnapshotCurrent)
                    .accessibilityIdentifier("a2ui.review.append")
                }
            }
        }
        .presentationSizing(DesktopSheetSizing(height: contentHeight.map { max(320, $0 + 76) }))
        .presentationDetents(detents)
        .onChange(of: formStore.stateVersion) { _, _ in
            if !isSnapshotCurrent {
                errorMessage = L10n.text("ui.a2ui_stale_snapshot")
            }
        }
    }
}
