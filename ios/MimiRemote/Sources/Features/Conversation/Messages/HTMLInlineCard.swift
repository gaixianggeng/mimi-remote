import SwiftUI

struct HTMLInlineCard: View {
    let key: HTMLPreviewKey
    let preferred: Bool
    let hasFollowingContent: Bool
    var systemPreview: (() -> Void)? = nil
    @Environment(\.conversationHTMLContext) private var context

    var body: some View {
        Group {
            if let context, let player = context.previews.player, player.request.key == key,
               player.request.scope == context.scope, context.scope.permits(key.artifact) {
                HTMLInlinePreview(player: player, previews: context.previews,
                                  hasFollowingContent: hasFollowingContent, systemPreview: systemPreview)
                    .id(player.request.id)
            } else {
                HTMLPreviewCard(key: key, systemPreview: systemPreview)
            }
        }
        .modifier(AutomaticConversationPreview(key: key, preferred: preferred))
    }
}

private struct HTMLInlinePreview: View {
    let player: HTMLPreviewPlayer
    let previews: ConversationHTMLPreviews
    let hasFollowingContent: Bool
    @ScaledMetric(relativeTo: .body) private var contextHeight: CGFloat = 96
    let systemPreview: (() -> Void)?
    @EnvironmentObject private var store: SessionStore
    @EnvironmentObject private var theme: ThemeStore
    @Environment(\.colorScheme) private var scheme
    @Environment(\.horizontalSizeClass) private var horizontalSize
    @Environment(\.dynamicTypeSize) private var dynamicType
    @State private var feedback: HTMLFeedback?
    @State private var comparing: HTMLVersionComparison?
    @State private var capturing = false

    private var request: HTMLPreviewRequest { player.request }
    private var session: HTMLWebSession { player.session }
    private var tokens: ThemeTokens { theme.tokens(for: scheme) }
    private var viewportHeight: CGFloat {
        session.fittedHeight(in: previews.timelineHeight, context: hasFollowingContent ? contextHeight : 52)
    }
    private var isCurrent: Bool {
        previews.player === player && previews.presented == nil && store.canDisplayHTML(request)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        VStack(spacing: 0) {
            viewport
                .allowsHitTesting(!capturing && !previews.switching)
            if let notice = player.notice {
                Text(verbatim: notice)
                    .font(.footnote).foregroundStyle(tokens.secondaryText)
                    .padding(.horizontal, 12).padding(.vertical, 6)
            }
            Divider()
            tools
                .disabled(capturing || previews.switching || !isCurrent)
        }
        .frame(maxWidth: 580, alignment: .leading)
        .background(tokens.inputBackground, in: shape)
        .clipShape(shape)
        .overlay { shape.strokeBorder(tokens.border).allowsHitTesting(false) }
        .padding(.horizontal, horizontalSize == .compact ? -8 : 0)
        .padding(.bottom, hasFollowingContent ? -ConversationMetrics.paragraphSpacing / 2 : 0)
        .tint(tokens.accent)
        .accessibilityElement(children: .contain)
        .onAppear {
            guard isCurrent else { return }
            player.start(in: store, previous: previews.lastView(request.key, in: request.scope), tokens: tokens)
        }
        .onChange(of: session.metadata?.controls.isEmpty) { _, empty in
            if empty != false { player.showsSliders = false }
        }
        .fullScreenCover(item: $feedback, onDismiss: { player.reviewing = false }) { item in
            HTMLFeedbackView(
                feedback: item,
                canCommit: { isCurrent && feedback?.id == item.id && session.ready },
                onCancel: { feedback = nil }, onCommit: { feedback = nil }
            )
            .environmentObject(store)
            .environmentObject(theme)
            .background(tokens.surface.ignoresSafeArea())
        }
        .sheet(item: $comparing, onDismiss: { player.reviewing = false }) { pair in
            ConversationVersionComparison(pair: pair)
        }
    }

    @ViewBuilder
    private var viewport: some View {
        if let problem = session.failure {
            VStack(alignment: .leading, spacing: 10) {
                Text(problem.localizedDescription)
                    .font(theme.uiFont(.footnote)).foregroundStyle(tokens.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                if problem.allowsRetry {
                    Button(action: reload) {
                        Text(L10n.text("ui.retry"))
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("conversation.html.inline.retry")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
        } else if let surface = player.surface, isCurrent {
            AgyHTMLWebView(surface: surface, inline: true)
                .id(ObjectIdentifier(surface))
                .frame(height: viewportHeight)
                .task(id: session.ready) { await session.followInlineSize() }
                .onChange(of: session.retriedStartup, initial: true) { _, _ in player.retryStartup() }
                .overlay { if !session.ready { ProgressView() } }
        } else {
            Color.clear
                .frame(height: viewportHeight)
                .overlay { if isCurrent { ProgressView() } }
        }
    }

    @ViewBuilder
    private var tools: some View {
        if session.ready, player.showsSliders, let controls = session.metadata?.controls, !controls.isEmpty {
            if controls.count == 1, let control = controls.first, !dynamicType.isAccessibilitySize {
                HStack(spacing: 8) {
                    HTMLAdjustment(control: control, session: session, inline: true)
                        .id(control.id)
                    icon("checkmark", "ui.done", "adjust") { player.showsSliders = false }
                        .foregroundStyle(tokens.accent)
                }
                .padding(.leading, 12).padding(.trailing, 4)
                .font(theme.uiFont(.footnote, weight: .medium))
                .buttonStyle(.plain)
            } else {
                HTMLAdjustmentPanel(session: session, compact: true)
                Divider()
                toolbar
            }
        } else {
            toolbar
        }
    }

    private var toolbar: some View {
        HStack(spacing: 0) {
            if session.ready, let data = session.metadata, data.variants.count > 1 {
                scene(data, step: -1)
                Text(verbatim: "\(data.scene + 1) / \(data.variants.count)")
                    .monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
                    .accessibilityValue(data.sceneLabel ?? "")
                scene(data, step: 1)
            } else if let systemPreview {
                Button(action: systemPreview) {
                    Text(verbatim: request.artifact.name)
                        .lineLimit(1).truncationMode(.middle)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(L10n.format("ui.preview_value", request.artifact.name))
                .accessibilityHint(L10n.text("ui.html_system_preview"))
            } else {
                Text(verbatim: player.title).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
            if session.ready {
                if session.metadata?.controls.isEmpty == false {
                    icon("slider.horizontal.3", "ui.html_adjust", "adjust") { player.showsSliders.toggle() }
                        .foregroundStyle(player.showsSliders ? tokens.accent : tokens.secondaryText)
                }
                if let destination = store.quoteDestination(for: request.selection) {
                    icon("quote.opening", destination.acceptsImage ? "ui.html_quote_frame" : "ui.html_quote_text", "quote") {
                        capture(destination, annotate: false)
                    }
                }
            }
            menu
            if session.ready { expand }
        }
        .font(theme.uiFont(.footnote, weight: .medium))
        .foregroundStyle(tokens.secondaryText)
        .padding(.leading, session.metadata?.variants.count ?? 0 > 1 ? 0 : 14)
        .padding(.trailing, 8)
        .buttonStyle(.plain)
    }

    private var expand: some View {
        Button {
            guard isCurrent else { return }
            previews.open(request.key, in: request.scope)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                if !dynamicType.isAccessibilitySize, (session.metadata?.variants.count ?? 0) < 2 {
                    Text(L10n.text("ui.html_expand")).fixedSize()
                }
            }
            .font(theme.uiFont(.footnote, weight: .semibold))
            .padding(.horizontal, 10)
            .frame(minWidth: 44, minHeight: 30)
            .foregroundStyle(tokens.primaryActionForeground)
            .background(tokens.primaryAction, in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(L10n.text("ui.html_enlarge"))
        .accessibilityIdentifier("conversation.html.inline.expand")
    }

    private var menu: some View {
        Menu {
            if session.ready, let destination = store.quoteDestination(for: request.selection), destination.acceptsImage {
                Button(L10n.text("ui.html_mark"), systemImage: "pencil.tip.crop.circle") {
                    capture(destination, annotate: true)
                }
                .accessibilityIdentifier("conversation.html.inline.annotate")
            }
            if session.ready, let before = previews.previousThumbnail(for: request, excluding: player.version) {
                Button(L10n.text("ui.html_comparison"), systemImage: "rectangle.split.2x1") { compare(before) }
                    .accessibilityIdentifier("conversation.html.inline.compare")
            }
            if session.failure?.allowsRetry != false {
                Button(L10n.text("ui.refresh"), systemImage: "arrow.clockwise", action: reload)
                    .accessibilityIdentifier("conversation.html.inline.refresh")
            }
            if let systemPreview {
                Button(L10n.text("ui.html_system_preview"), systemImage: "doc", action: systemPreview)
            }
            Button(L10n.text("ui.html_collapse"), systemImage: "chevron.up") {
                previews.collapse(player)
            }
            .accessibilityIdentifier("conversation.html.inline.collapse")
        } label: {
            Image(systemName: "ellipsis").font(theme.uiFont(.body)).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(L10n.text("ui.more_actions"))
        .accessibilityIdentifier("conversation.html.inline.more")
    }

    private func scene(_ metadata: HTMLPreviewMetadata, step: Int) -> some View {
        let next = metadata.scene + step
        return icon(step > 0 ? "chevron.right" : "chevron.left",
                    step > 0 ? "ui.html_next" : "ui.html_previous", step > 0 ? "next" : "previous") {
            Task { await session.update("scene", index: next) }
        }
        .disabled(!metadata.variants.indices.contains(next))
    }

    private func icon(_ symbol: String, _ label: String, _ id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(theme.uiFont(.body)).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(L10n.text(label))
        .accessibilityIdentifier("conversation.html.inline." + id)
    }

    private func reload() {
        guard isCurrent else { return }
        previews.activate(request.key, in: request.scope, automatic: false, reload: true)
    }

    private func compare(_ before: UIImage) {
        guard isCurrent, !capturing else { return }
        capturing = true
        Task { @MainActor in
            defer { capturing = false }
            do {
                let current = try await session.snapshot(thumbnail: true)
                guard isCurrent, previews.previousThumbnail(for: request, excluding: player.version) === before else { return }
                player.reviewing = true
                comparing = HTMLVersionComparison(before: before, current: current)
            } catch { player.notice = L10n.text("ui.image_annotation_failed") }
        }
    }

    private func capture(_ destination: ConversationQuoteDestination, annotate: Bool) {
        guard isCurrent, !capturing else { return }
        capturing = true
        Task { @MainActor in
            defer { capturing = false }
            do {
                await session.update("capture")
                guard isCurrent, session.ready else { return }
                let image = destination.acceptsImage ? try await session.snapshot() : nil
                guard isCurrent, store.quoteDestination(for: request.selection) == destination else { return }
                player.reviewing = true
                feedback = HTMLFeedback(selection: request.selection, destination: destination,
                                        name: request.artifact.isVisualization ? player.title : request.artifact.name,
                                        metadata: session.metadata, image: image, annotate: annotate)
            } catch { player.notice = L10n.text("ui.image_annotation_failed") }
        }
    }
}
