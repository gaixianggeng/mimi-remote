import SwiftUI

struct HTMLVersionComparison: Identifiable {
    let id = UUID()
    let before: UIImage
    let current: UIImage
}

/// Static snapshots only. Never reload an earlier page or send changes from a comparison.
struct ConversationVersionComparison: View {
    let pair: HTMLVersionComparison
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject private var theme: ThemeStore

    var body: some View {
        NavigationStack {
            HTMLComparisonImages(pair: pair)
                .background(theme.tokens(for: scheme).surface)
                .navigationTitle(L10n.text("ui.html_comparison"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(L10n.text("ui.done")) { dismiss() }
                            .accessibilityIdentifier("conversation.versions.done")
                    }
                }
        }
        .presentationSizing(ComparisonSheetSize())
        .presentationDetents([.large])
    }
}

private struct ComparisonSheetSize: PresentationSizing {
    func proposedSize(for root: PresentationSizingRoot, context: PresentationSizingContext) -> ProposedViewSize {
        var size = PagePresentationSizing.page.proposedSize(for: root, context: context)
        size.width = min(880, size.width ?? 880)
        return size
    }
}

/// Keep the two viewports visible together, even on a phone. In the single-image
/// modes the picker stays in place so switching versions does not move the page.
private struct HTMLComparisonImages: View {
    private enum Display { case before, both, current }
    let pair: HTMLVersionComparison
    @State private var display: Display = .both
    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject private var theme: ThemeStore

    var body: some View {
        VStack(spacing: 16) {
            Picker(L10n.text("ui.html_comparison"), selection: $display) {
                Text(L10n.text("ui.html_before")).tag(Display.before)
                Text(L10n.text("ui.html_both")).tag(Display.both)
                Text(L10n.text("ui.html_now")).tag(Display.current)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 460)
            .accessibilityIdentifier("conversation.versions.mode")
            Group {
                if display == .both {
                    HStack(alignment: .top, spacing: 12) {
                        thumbnail(.before, title: L10n.text("ui.html_before"), image: pair.before)
                        thumbnail(.current, title: L10n.text("ui.html_now"), image: pair.current)
                    }
                } else {
                    Image(uiImage: display == .before ? pair.before : pair.current)
                        .resizable().scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .accessibilityLabel(L10n.text(display == .before ? "ui.html_before" : "ui.html_now"))
                        .accessibilityIdentifier("conversation.versions.focus")
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(16)
    }

    private func thumbnail(_ mode: Display, title: String, image: UIImage) -> some View {
        let colors = theme.tokens(for: scheme)
        return Button { display = mode } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 4) {
                    Text(verbatim: title).font(theme.uiFont(.subheadline, weight: .medium))
                    Spacer(minLength: 0)
                    Image(systemName: "arrow.up.left.and.arrow.down.right").font(.footnote)
                }
                .foregroundStyle(colors.primaryText)
                Image(uiImage: image).resizable().scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(colors.border) }
            }
            .frame(minWidth: 0, maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityIdentifier(mode == .before ? "conversation.versions.previous" : "conversation.versions.current")
    }
}
