import SwiftUI

/// Only the visible part of a completed command is eligible. The history output viewer
/// keeps its own authorization and never runs as a side effect of preparing a quote.
struct ConversationOutputQuote: Identifiable {
    let id = UUID()
    let selection: SessionSelectionLease
    let destination: ConversationQuoteDestination
    let status: String
    let excerpt: String
    let truncated: Bool

    init?(payload: ConversationActivityPayload, visible: String, folded: Bool,
          selection: SessionSelectionLease, destination: ConversationQuoteDestination) {
        guard payload.category == .runCommand, !payload.isInProgress,
              let exitCode = payload.exitCode, exitCode != 0 else { return nil }
        let limit = 8_000
        let prefix = String(visible.prefix(limit))
        self.selection = selection
        self.destination = destination
        let title = ConversationActivityPresentationText.isRawCommandTitle(payload)
            ? L10n.text("ui.command_execution") : String(payload.displayTitle.prefix(100))
        status = Self.redact(title) + " · " + L10n.format("ui.exit_code_value", exitCode)
        excerpt = Self.redact(prefix)
        truncated = folded || prefix.utf8.count < visible.utf8.count || payload.historyOutputID != nil ||
            (payload.outputByteCount ?? 0) > visible.utf8.count
    }

    // Remove complete sensitive lines (including wrapped private-key blocks) before editing.
    // Users can inspect and further trim the excerpt before it enters the local draft.
    private static let sensitive = try! NSRegularExpression(
        pattern: #"(?i)(?:bearer\s+\S|(?:authorization|cookie|token|password|passwd|api[-_]?key|secret|credential|access[-_]?key)["']?\s*[:=]|(?:sk-|gh[pousr]_|github_pat_)[\w-]{12,}|https?://[^/\s]+:[^/\s]+@)"#
    )

    static func redact(_ raw: String) -> String {
        var inKey = false
        return raw.components(separatedBy: .newlines).compactMap { line -> String? in
            if inKey {
                if line.contains("-----END ") && line.contains("PRIVATE KEY-----") { inKey = false }
                return nil
            }
            if line.contains("-----BEGIN ") && line.contains("PRIVATE KEY-----") {
                inKey = true
                return "[…]"
            }
            if sensitive.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil { return "[…]" }
            return line
        }.joined(separator: "\n")
    }

    func text(for excerpt: String) -> String {
        let label = truncated ? status + " · " + L10n.text("ui.output_partial") : status
        return label + "\n" + Self.redact(excerpt).split(separator: "\n", omittingEmptySubsequences: false)
            .map { "> " + $0 }.joined(separator: "\n")
    }
}

struct ConversationOutputQuoteView: View {
    @EnvironmentObject private var store: SessionStore
    @Environment(\.dismiss) private var dismiss
    @State private var quote: ConversationQuote
    @State private var excerpt: String
    @State private var selected: TextSelection?
    @State private var errorMessage: String?
    let source: ConversationOutputQuote

    init(_ source: ConversationOutputQuote) {
        self.source = source
        _quote = State(initialValue: ConversationQuote(selection: source.selection))
        _excerpt = State(initialValue: source.excerpt)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text(verbatim: source.status).font(.headline)
                if source.truncated { Text(L10n.text("ui.output_partial")).font(.footnote).foregroundStyle(.secondary) }
                Text(L10n.text("ui.output_review_hint")).font(.callout)
                TextEditor(text: $excerpt, selection: $selected)
                    .font(.system(.body, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("conversation.output.excerpt")
                if let selected, case .selection(let range) = selected.indices, !range.isEmpty,
                   range.lowerBound >= excerpt.startIndex, range.upperBound <= excerpt.endIndex,
                   let start = range.lowerBound.samePosition(in: excerpt),
                   let end = range.upperBound.samePosition(in: excerpt) {
                    let part = String(excerpt[start..<end])
                    Button(L10n.text("ui.output_keep_selection")) {
                        self.selected = nil
                        excerpt = part
                    }
                    .buttonStyle(.bordered)
                }
                if let errorMessage { Text(verbatim: errorMessage).font(.footnote).foregroundStyle(.red) }
            }
            .padding()
            .navigationTitle(L10n.text("ui.output_quote"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L10n.text("ui.cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.text("ui.html_add_to_draft")) {
                        do {
                            try quote.append(to: store, destination: source.destination, text: source.text(for: excerpt))
                            dismiss()
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                    .disabled(excerpt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("conversation.output.append")
                }
            }
        }
        .onChange(of: store.currentSelectionLease()) { _, lease in
            if lease != source.selection { dismiss() }
        }
    }
}
