import SwiftUI

struct HTMLFeedback: Identifiable {
    let id = UUID()
    let selection: SessionSelectionLease
    let destination: ConversationQuoteDestination
    let name: String
    let metadata: HTMLPreviewMetadata?
    let image: UIImage?
    let annotate: Bool

    var summary: String {
        var parts = [name]
        if let label = metadata?.sceneLabel, !label.isEmpty { parts.append(label) }
        for selection in metadata?.selections ?? [] {
            let label = HTMLArtifact.cleanLabel(selection)
            if !label.isEmpty && !parts.contains(label) { parts.append(label) }
        }
        for control in (metadata?.controls ?? []).prefix(4) {
            let label = HTMLArtifact.cleanLabel(control.label)
            guard !label.isEmpty else { continue }
            let value = control.value.formatted(.number.precision(.fractionLength(0...3)))
            parts.append("\(label) \(value)\(HTMLArtifact.cleanLabel(control.unit))")
        }
        let details = parts.joined(separator: " · ")
        return image == nil
            ? L10n.format("ui.html_text_citation", details)
            : L10n.format("ui.html_image_citation", details)
    }
}

/// A static captured frame, not the live page, stays on screen throughout drawing, review and retry.
struct HTMLFeedbackView: View {
    @EnvironmentObject private var store: SessionStore
    @EnvironmentObject private var theme: ThemeStore
    @Environment(\.colorScheme) private var scheme
    @Environment(\.horizontalSizeClass) private var sizeClass
    let feedback: HTMLFeedback
    let canCommit: () -> Bool
    let onCancel: () -> Void
    let onCommit: () -> Void
    @State private var quote: ConversationQuote
    @State private var image: UIImage?
    @State private var text: String
    @State private var comment = ""
    @State private var editing: Bool
    @State private var saving = false
    @State private var errorMessage: String?

    private var draftText: String {
        [text, comment].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }

    init(
        feedback: HTMLFeedback, canCommit: @escaping () -> Bool,
        onCancel: @escaping () -> Void, onCommit: @escaping () -> Void
    ) {
        self.feedback = feedback
        self.canCommit = canCommit
        self.onCancel = onCancel
        self.onCommit = onCommit
        _quote = State(initialValue: ConversationQuote(selection: feedback.selection))
        _image = State(initialValue: feedback.image)
        _text = State(initialValue: feedback.summary)
        _editing = State(initialValue: feedback.annotate)
    }

    var body: some View {
        if editing, let image {
            ImageAnnotationEditor(image: image) {
                editing = false
            } onDone: { marked in
                self.image = marked
                editing = false
            }
        } else {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if let image {
                            Image(uiImage: image)
                                .resizable().scaledToFit()
                                .frame(maxWidth: .infinity, maxHeight: sizeClass == .regular ? 660 : 360)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                                .accessibilityLabel(L10n.text("ui.html_frame"))
                            Button {
                                editing = true
                            } label: {
                                Label(L10n.text("ui.annotate_image"), systemImage: "pencil.tip.crop.circle")
                                    .frame(minHeight: 40)
                            }
                            .accessibilityIdentifier("conversation.html.edit")
                        } else {
                            Text(L10n.text("ui.html_text_only_hint")).foregroundStyle(.secondary)
                        }
                        VStack(alignment: .leading, spacing: 12) {
                            TextField(L10n.text("ui.html_caption"), text: $text, axis: .vertical)
                                .font(theme.uiFont(.subheadline))
                                .foregroundStyle(theme.tokens(for: scheme).secondaryText)
                                .accessibilityLabel(L10n.text("ui.html_caption"))
                                .accessibilityIdentifier("conversation.html.summary")
                            Divider()
                            TextField(L10n.text("ui.html_comment"), text: $comment, axis: .vertical)
                                .lineLimit(2...8)
                                .foregroundStyle(theme.tokens(for: scheme).primaryText)
                                .accessibilityIdentifier("conversation.html.comment")
                        }
                        .padding(14)
                        .background(theme.tokens(for: scheme).elevatedSurface, in: RoundedRectangle(cornerRadius: 12))
                        Text(L10n.text("ui.html_edit_hint"))
                            .font(theme.uiFont(.footnote))
                            .foregroundStyle(theme.tokens(for: scheme).secondaryText)
                        if let errorMessage {
                            Text(verbatim: errorMessage).font(.footnote).foregroundStyle(.red)
                                .accessibilityIdentifier("conversation.html.error")
                        }
                    }
                    .frame(maxWidth: 620, alignment: .leading)
                    .padding()
                    .frame(maxWidth: .infinity)
                }
                .scrollDismissesKeyboard(.interactively)
                .background(theme.tokens(for: scheme).surface)
                .navigationTitle(L10n.text("ui.html_feedback"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(L10n.text("ui.cancel"), action: onCancel)
                            .keyboardShortcut(.cancelAction)
                            .accessibilityIdentifier("conversation.html.cancel")
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(L10n.text("ui.html_add_to_draft"), action: append)
                            .buttonStyle(.borderedProminent)
                            .tint(theme.tokens(for: scheme).primaryAction)
                            .foregroundStyle(theme.tokens(for: scheme).primaryActionForeground)
                            .disabled(draftText.isEmpty && image == nil)
                            .accessibilityIdentifier("conversation.html.append")
                    }
                }
                .disabled(saving || quote.committed)
                .overlay { if saving { ProgressView() } }
            }
        }
    }

    private func append() {
        guard !saving else { return }
        let content = draftText
        saving = true
        errorMessage = nil
        Task { @MainActor in
            defer { saving = false }
            do {
                let attachment: PreparedImageAttachment?
                if let image {
                    attachment = try await Task.detached(priority: .userInitiated) {
                        guard let bytes = image.pngData() else { throw ConversationQuoteFailure.invalidImage }
                        return try ImageAttachmentEncoder.prepare(bytes)
                    }.value
                } else {
                    attachment = nil
                }
                guard canCommit() else { throw ConversationQuoteFailure.unavailable }
                try quote.append(to: store, destination: feedback.destination, text: content, image: attachment)
                onCommit()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

struct HTMLSliderPanel: View {
    @Environment(\.verticalSizeClass) private var verticalSize
    let session: HTMLWebSession
    let compact: Bool

    var body: some View {
        let count = min(3, max(1, session.metadata?.controls.count ?? 0))
        let height = CGFloat(count * 84 + (compact ? 16 : 24))
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                ForEach(session.metadata?.controls ?? []) { control in
                    HTMLSlider(control: control, session: session)
                }
            }
            .padding(.horizontal, 20).padding(.vertical, compact ? 14 : 20)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(idealWidth: 320)
        .frame(height: compact ? min(height, verticalSize == .compact ? 106 : 208) : height)
    }
}

struct HTMLSlider: View {
    let control: HTMLPreviewMetadata.Control
    let session: HTMLWebSession
    var inline = false
    @State private var position: Double?

    var body: some View {
        let name = HTMLArtifact.cleanLabel(control.label)
        let value = position ?? control.value
        let formatted = value.formatted(.number.precision(.fractionLength(0...3))) + HTMLArtifact.cleanLabel(control.unit)
        let slider = Slider(value: Binding(get: { value }, set: { position = $0 }),
                            in: control.min...control.max, step: control.step)
            .accessibilityLabel(name)
            .accessibilityValue(formatted)
            .task(id: position) {
                guard let position else { return }
                do { try await Task.sleep(for: .milliseconds(32)) } catch { return }
                await session.update("slider", index: control.id, value: position)
            }
            .onDisappear {
                guard let position, position != control.value else { return }
                Task { await session.update("slider", index: control.id, value: position) }
            }
        if inline {
            HStack(spacing: 10) {
                Text(verbatim: name).lineLimit(1).truncationMode(.tail)
                slider.frame(minWidth: 84)
                Text(verbatim: formatted).monospacedDigit().foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.7)
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(verbatim: name)
                    Spacer()
                    Text(verbatim: formatted).monospacedDigit().foregroundStyle(.secondary)
                }
                slider
            }
        }
    }
}
