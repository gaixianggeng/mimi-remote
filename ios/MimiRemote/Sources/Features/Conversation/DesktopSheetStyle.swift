import SwiftUI

/// iPad form sheets use presentation sizing, while compact sheets use detents.
struct DesktopSheetSizing: PresentationSizing {
    let height: CGFloat?

    func proposedSize(for root: PresentationSizingRoot, context: PresentationSizingContext) -> ProposedViewSize {
        var size = FormPresentationSizing.form.proposedSize(for: root, context: context)
        if let height { size.height = min(size.height ?? height, height) }
        return size
    }
}

extension ThemeTokens {
    var desktopSecondary: Color {
        if preset == .codex && resolvedScheme == .light {
            return Color(red: 103 / 255.0, green: 99 / 255.0, blue: 97 / 255.0)
        }
        return conversationSecondaryText
    }
}

enum DesktopHandoffStep: Int, CaseIterable {
    case computer = 1, selection, result

    var label: String {
        switch self {
        case .computer: L10n.text("ui.desktop_step_computer")
        case .selection: L10n.text("ui.desktop_step_selection")
        case .result: L10n.text("ui.desktop_step_result")
        }
    }

    var announcement: String {
        L10n.format("ui.desktop_step_current", rawValue, Self.allCases.count, label)
    }
}

/// The steps describe progress only. Going back cannot undo a desktop quit.
struct DesktopHandoffSteps: View {
    let current: DesktopHandoffStep
    let tokens: ThemeTokens

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 7) {
                ForEach(DesktopHandoffStep.allCases, id: \.self) { step in
                    let completed = step.rawValue < current.rawValue
                    let active = step == current
                    if step != .computer {
                        Capsule()
                            .fill(step.rawValue <= current.rawValue ? tokens.accentText : tokens.border)
                            .frame(minWidth: 12, maxWidth: .infinity, minHeight: 2, maxHeight: 2)
                    }
                    HStack(spacing: 5) {
                        ZStack {
                            if active {
                                Circle().fill(tokens.primaryAction)
                            } else {
                                Circle().strokeBorder(lineWidth: 1.5)
                            }
                            if completed {
                                Image(systemName: "checkmark").font(.caption2.bold())
                            } else {
                                Text(String(step.rawValue)).font(.caption.bold())
                                    .foregroundStyle(active ? tokens.primaryActionForeground : tokens.desktopSecondary)
                            }
                        }
                        .frame(width: 22, height: 22)
                        Text(step.label).font(.subheadline.weight(active ? .bold : .regular))
                    }
                    .fixedSize()
                    .foregroundStyle(active || completed ? tokens.accentText : tokens.desktopSecondary)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.format("ui.desktop_step_compact", current.rawValue, DesktopHandoffStep.allCases.count, current.label))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(tokens.accentText)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 5) {
                    ForEach(DesktopHandoffStep.allCases, id: \.self) { step in
                        Capsule().fill(step.rawValue <= current.rawValue ? tokens.accentText : tokens.border)
                            .frame(height: 4)
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(current.announcement)
        .accessibilityIdentifier("desktopHandoff.step")
        .onChange(of: current) { _, step in
            AccessibilityNotification.Announcement(step.announcement).post()
        }
    }
}

struct DesktopSheetGroup<Content: View>: View {
    @Environment(\.colorSchemeContrast) private var contrast
    let tokens: ThemeTokens
    @ViewBuilder var content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        VStack(alignment: .leading, spacing: 0, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(tokens.primaryText)
            .background(tokens.surface, in: shape)
            .overlay {
                shape.strokeBorder(contrast == .increased ? tokens.secondaryText : tokens.border,
                                   lineWidth: contrast == .increased ? 1.5 : 0.75)
                    .allowsHitTesting(false)
            }
    }
}

struct DesktopSheetHeading: View {
    let title: String
    let detail: String
    let tokens: ThemeTokens

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title)
                .font(.title2.bold())
                .foregroundStyle(tokens.primaryText)
                .accessibilityAddTraits(.isHeader)
            if !detail.isEmpty {
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(tokens.desktopSecondary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Two paths share one origin. The same branch shape is used by the action
/// in the composer, with endpoints here to emphasize the separate sessions.
private struct DesktopBranch: Shape {
    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width, rect.height) / 32
        var path = Path()
        for y: CGFloat in [5, 27] {
            path.move(to: CGPoint(x: 1, y: 16))
            path.addCurve(to: CGPoint(x: 23, y: y),
                          control1: CGPoint(x: 14, y: 16), control2: CGPoint(x: 11, y: y))
            path.addEllipse(in: CGRect(x: 23, y: y - 3.5, width: 7, height: 7))
        }
        return path.applying(CGAffineTransform(scaleX: scale, y: scale))
    }
}

struct DesktopForkContent: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicType
    @FocusState private var editing: Bool
    @Binding var title: String
    @Binding var separateWorktree: Bool
    let hasPending: Bool
    private var tokens: ThemeTokens { themeStore.tokens(for: colorScheme) }

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            if !dynamicType.isAccessibilitySize && !editing {
                HStack(spacing: 6) {
                    Image(systemName: "iphone").font(.system(size: 35, weight: .regular))
                    DesktopBranch()
                        .stroke(style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .frame(width: 31, height: 31)
                }
                .foregroundStyle(tokens.primaryText)
                .frame(maxWidth: .infinity)
                .accessibilityHidden(true)
            }
            DesktopSheetHeading(
                title: L10n.text("ui.desktop_fork_title"),
                detail: L10n.text("ui.desktop_fork_why"), tokens: tokens
            )
            DesktopSheetGroup(tokens: tokens) {
                HStack(spacing: 10) {
                    Image(systemName: "text.bubble").frame(width: 22).accessibilityHidden(true)
                    TextField(L10n.text("ui.session_name"), text: $title)
                        .textFieldStyle(.plain)
                        .focused($editing)
                        .submitLabel(.done)
                        .accessibilityIdentifier("desktopFork.title")
                        .onChange(of: title) { _, value in
                            if value.utf8.count > 256 { title = DesktopForkTitle.limited(value) }
                        }
                    Button { editing = true } label: {
                        Image(systemName: "pencil")
                            .foregroundStyle(tokens.desktopSecondary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.text("ui.edit"))
                }
                .font(.body.weight(.medium))
                .padding(.leading, 14)
                .padding(.trailing, 4)
                .frame(minHeight: 54)
                Divider().padding(.leading, 46)
                Menu {
                    Picker(L10n.text("ui.desktop_fork_files"), selection: $separateWorktree) {
                        Text(L10n.text("ui.desktop_fork_share")).tag(false)
                        Text(L10n.text("ui.desktop_fork_worktree")).tag(true)
                    }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "folder").frame(width: 22)
                        if dynamicType.isAccessibilitySize {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(L10n.text("ui.desktop_fork_files"))
                                directoryValue
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            Text(L10n.text("ui.desktop_fork_files"))
                            Spacer(minLength: 0)
                            directoryValue.multilineTextAlignment(.trailing)
                        }
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.footnote.weight(.semibold)).foregroundStyle(tokens.desktopSecondary)
                    }
                    .font(.body.weight(.medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .frame(minHeight: 54)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("desktopFork.directory")
                .onChange(of: separateWorktree) { _, _ in editing = false }
            }
            VStack(alignment: .leading, spacing: 9) {
                hint("checkmark", L10n.text("ui.desktop_fork_boundary"))
                hint("arrow.triangle.branch", L10n.text(hasPending ? "ui.desktop_fork_pending" : "ui.desktop_fork_original"))
                if separateWorktree {
                    hint("folder", L10n.text("ui.desktop_fork_worktree_detail"))
                }
            }
        }
    }

    private var directoryValue: some View {
        Text(L10n.text(separateWorktree ? "ui.desktop_fork_worktree" : "ui.desktop_fork_share"))
            .font(.subheadline)
            .foregroundStyle(tokens.desktopSecondary)
    }

    private func hint(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).frame(width: 18).accessibilityHidden(true)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.footnote)
        .foregroundStyle(tokens.desktopSecondary)
    }
}
