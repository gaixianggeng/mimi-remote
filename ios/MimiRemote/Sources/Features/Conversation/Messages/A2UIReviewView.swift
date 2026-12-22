import SwiftUI

@MainActor
struct A2UIReview: Identifiable {
    let id = UUID()
    let panel: A2UIPanel
    let snapshot: A2UIForm
    let destination: ConversationQuoteDestination
    let quote: ConversationQuote
    private let capturedAt = A2UICountdown.Instant.now

    func summary(asJSON: Bool) -> String? {
        snapshot.summary(asJSON: asJSON, at: capturedAt)
    }

    init(panel: A2UIPanel, snapshot: A2UIForm, destination: ConversationQuoteDestination) {
        self.panel = panel
        self.snapshot = snapshot
        self.destination = destination
        quote = ConversationQuote(selection: panel.request.selection)
    }

    func append(asJSON: Bool, comment: String, panels: ConversationA2UIPanels, to store: SessionStore) throws {
        guard panels.accepts(panel, snapshot: snapshot, store: store),
              let summary = summary(asJSON: asJSON) else { throw ConversationQuoteFailure.unavailable }
        let note = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        try quote.append(to: store, destination: destination, text: note.isEmpty ? summary : summary + "\n" + note)
    }
}

struct A2UIReviewView: View {
    let review: A2UIReview
    let panels: ConversationA2UIPanels
    @EnvironmentObject private var theme: ThemeStore
    private var typography = A2UITypography()
    @EnvironmentObject private var store: SessionStore
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicType
    @State private var asJSON = false
    @State private var comment = ""
    @State private var problem: String?
    @State private var contentHeight: CGFloat?

    private var detents: Set<PresentationDetent> {
        if dynamicType.isAccessibilitySize || review.snapshot.surface.fields.count > 3 { return [.large] }
        return [.height(max(320, (contentHeight ?? 310) + 76)), .large]
    }

    var body: some View {
        let colors = theme.tokens(for: scheme)
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Picker(L10n.text("ui.a2ui_format"), selection: $asJSON) {
                        Text(L10n.text("ui.a2ui_text")).tag(false)
                        Text(verbatim: "JSON").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("conversation.controls.format")
                    VStack(alignment: .leading, spacing: 16) {
                        Text(verbatim: review.summary(asJSON: asJSON) ?? "")
                            .font(asJSON ? .callout.monospaced() : theme.uiFont(size: typography.body))
                            .foregroundStyle(colors.primaryText)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("conversation.controls.summary")
                        Divider()
                        TextField(L10n.text("ui.a2ui_note"), text: $comment, axis: .vertical)
                            .lineLimit(2...8)
                            .foregroundStyle(colors.primaryText)
                            .accessibilityIdentifier("conversation.controls.comment")
                    }
                    .padding(16)
                    .background(colors.elevatedSurface, in: RoundedRectangle(cornerRadius: 16))
                    Text(L10n.text("ui.a2ui_review_hint"))
                        .font(theme.uiFont(size: typography.footnote))
                        .foregroundStyle(colors.secondaryText)
                    if let problem { Text(verbatim: problem).foregroundStyle(.red) }
                }
                .padding(18)
                .frame(maxWidth: 620, alignment: .leading)
                .frame(maxWidth: .infinity)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { contentHeight = $0 }
            }
            .scrollDismissesKeyboard(.interactively)
            .background(colors.surface)
            .navigationTitle(L10n.text("ui.html_feedback"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("ui.cancel"), systemImage: "xmark") { dismiss() }
                        .labelStyle(.iconOnly)
                        .accessibilityIdentifier("conversation.controls.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.text("ui.html_add_to_draft")) {
                        do {
                            try review.append(asJSON: asJSON, comment: comment, panels: panels, to: store)
                            dismiss()
                        } catch { problem = error.localizedDescription }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(colors.primaryAction).foregroundStyle(colors.primaryActionForeground)
                    .accessibilityIdentifier("conversation.controls.append")
                }
            }
        }
        .presentationSizing(DesktopSheetSizing(height: contentHeight.map { max(320, $0 + 76) }))
        .presentationDetents(detents)
        .onChange(of: store.canDisplayHTML(review.panel.request), initial: true) { _, current in
            if !current { dismiss() }
        }
    }
}
