import SwiftUI

struct A2UIInlineCard: View {
    let key: HTMLPreviewKey
    @Environment(\.conversationHTMLContext) private var context
    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject private var theme: ThemeStore
    private var typography = A2UITypography()
    @EnvironmentObject private var store: SessionStore
    @State private var review: A2UIReview?
    @State private var comparing = false

    private var colors: ThemeTokens { theme.tokens(for: scheme) }

    var body: some View {
        if let context {
            let panels = context.previews.controls
            let panel = panels.panel(for: key, in: context.scope)
            let enabled = context.scope.permits(key.artifact)
            let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
            VStack(alignment: .leading, spacing: 12) {
                header(panel, enabled: enabled, busy: panels.busy)
                if let panel, panel.isExpanded {
                    if let problem = panel.problem {
                        Text(problem.description)
                            .font(theme.uiFont(size: typography.footnote))
                            .foregroundStyle(colors.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("conversation.controls.problem")
                    } else if let form = panel.form {
                        Divider()
                        A2UIControlNode(id: "root", panel: panel)
                            .disabled(panel.loading)
                        footer(panel, form)
                            .disabled(panel.loading)
                    }
                }
            }
            .buttonStyle(.plain)
            .tint(colors.accent)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .frame(maxWidth: 580, alignment: .leading)
            .background(colors.elevatedSurface, in: shape)
            .overlay { shape.strokeBorder(colors.border) }
            .accessibilityElement(children: .contain)
            .modifier(AutomaticConversationPreview(key: key))
            .sheet(item: $review) { item in
                A2UIReviewView(review: item, panels: panels)
            }
            .sheet(isPresented: $comparing) {
                if let before = panel?.previous, let current = panel?.form {
                    ConversationVersionComparison(versions: .selections(before, current))
                }
            }
            .onChange(of: panel?.request.id) {
                comparing = false
                review = nil
            }
        }
    }

    private func header(_ panel: A2UIPanel?, enabled: Bool, busy: Bool) -> some View {
        let ready = panel?.form != nil && panel?.problem == nil && panel?.loading != true
        let expanded = panel?.isExpanded == true
        return HStack(spacing: 8) {
            Button {
                if let panel, ready { panel.isExpanded.toggle() }
                else { open() }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "slider.horizontal.3")
                        .font(theme.uiFont(size: typography.body, weight: .medium))
                        .foregroundStyle(colors.accent)
                        .frame(width: 36, height: 36)
                        .background(colors.selectionFill, in: RoundedRectangle(cornerRadius: 11))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.text("ui.a2ui_title"))
                            .font(theme.uiFont(size: typography.subheadline, weight: .semibold))
                            .foregroundStyle(colors.primaryText)
                        Text(verbatim: key.artifact.name)
                            .font(theme.uiFont(size: typography.caption)).foregroundStyle(colors.secondaryText)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if panel?.loading == true {
                        ProgressView().controlSize(.small)
                    } else if ready {
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.footnote.weight(.medium)).foregroundStyle(colors.secondaryText)
                    } else {
                        Text(L10n.text(!enabled ? "ui.a2ui_offline" : (panel == nil ? "ui.a2ui_open" : "ui.retry")))
                            .font(theme.uiFont(size: typography.subheadline, weight: .medium)).foregroundStyle(colors.accent)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(minHeight: 48).contentShape(Rectangle())
            }
            .disabled(!enabled || panel?.loading == true || (!ready && busy))
            .accessibilityValue(ready ? L10n.text(expanded ? "ui.a2ui_expanded" : "ui.a2ui_collapsed") : "")
            .accessibilityIdentifier("conversation.controls.open")
            if ready && expanded {
                Button(action: open) {
                    Image(systemName: "arrow.clockwise")
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .foregroundStyle(colors.accent)
                .disabled(busy)
                .accessibilityLabel(L10n.text("ui.refresh"))
                .accessibilityIdentifier("conversation.controls.refresh")
            }
        }
    }

    @ViewBuilder
    private func footer(_ panel: A2UIPanel, _ form: A2UIForm) -> some View {
        let destination = store.quoteDestination(for: panel.request.selection)
        if panel.previous != nil || !form.surface.fields.isEmpty {
            Divider()
            if !form.surface.fields.isEmpty && (!form.canQuote || destination == nil) {
                Text(L10n.text(destination == nil ? "ui.html_quote_unavailable" : "ui.a2ui_incomplete"))
                    .font(theme.uiFont(size: typography.footnote)).foregroundStyle(colors.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    actions(panel, form, destination)
                }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 8) {
                    actions(panel, form, destination)
                }
            }
            .font(theme.uiFont(size: typography.subheadline, weight: .medium))
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    @ViewBuilder
    private func actions(_ panel: A2UIPanel, _ form: A2UIForm, _ destination: ConversationQuoteDestination?) -> some View {
        if panel.previous != nil {
            Button { comparing = true } label: {
                HStack(spacing: 5) {
                    Image(systemName: "rectangle.split.2x1").accessibilityHidden(true)
                    Text(L10n.text("ui.a2ui_compare"))
                }
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .foregroundStyle(colors.accent)
            .accessibilityIdentifier("conversation.controls.compare")
        }
        if !form.edits.isEmpty || !form.conflicts.isEmpty {
            Button { panel.form = A2UIForm(form.surface) } label: {
                Text(L10n.text("ui.a2ui_reset"))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .foregroundStyle(colors.secondaryText)
            .accessibilityIdentifier("conversation.controls.reset")
        }
        if !form.surface.fields.isEmpty, let destination {
            Button {
                review = A2UIReview(panel: panel, snapshot: form, destination: destination)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "quote.opening").accessibilityHidden(true)
                    Text(L10n.text("ui.a2ui_review"))
                }
                .frame(minHeight: 32)
            }
            .buttonStyle(.borderedProminent).controlSize(.regular)
            .tint(colors.primaryAction)
            .foregroundStyle(colors.primaryActionForeground)
            .disabled(!form.canQuote)
            .accessibilityIdentifier("conversation.controls.review")
        }
    }

    private func open() {
        guard let context else { return }
        context.previews.controls.open(key, in: context.scope, store: store)
    }
}
