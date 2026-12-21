import SwiftUI

private extension DesktopRecoveryBatch.Row {
    var needsAttention: Bool {
        switch state {
        case .unknown, .busy, .failed, .changed: true
        case .ready, .started, .starting, .finished: false
        }
    }
}

enum DesktopRecoveryPhase: Hashable {
    case choosing, resuming, empty, attention(resumed: Int, review: Int), resumed(Int), finished

    init(_ batch: DesktopRecoveryBatch) {
        let rows = batch.rows
        if batch.submitting || rows.contains(where: { $0.state == .starting }) {
            self = .resuming
        } else if rows.isEmpty {
            self = .empty
        } else if rows.allSatisfy({ $0.state == .ready }) {
            self = .choosing
        } else {
            let count = rows.filter { $0.state == .started }.count
            let review = rows.filter(\.needsAttention).count
            if review > 0 {
                self = .attention(resumed: count, review: review)
            } else {
                self = count > 0 ? .resumed(count) : .finished
            }
        }
    }

    var showsResult: Bool { self != .choosing && self != .resuming }

    var title: String {
        switch self {
        case .choosing: L10n.text("ui.desktop_recovery_title")
        case .resuming: L10n.text("ui.desktop_recovery_resuming")
        case .empty: L10n.text("ui.desktop_recovery_empty")
        case .attention(0, let review): L10n.format("ui.desktop_recovery_attention", review)
        case .attention(let count, let review): L10n.format("ui.desktop_recovery_mixed", count, review)
        case .resumed(let count): L10n.format("ui.desktop_recovery_resumed", count)
        case .finished: L10n.text("ui.desktop_recovery_tasks_finished")
        }
    }
}

struct DesktopRecoveryContent: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicType
    private var tokens: ThemeTokens { themeStore.tokens(for: colorScheme) }
    typealias Row = DesktopRecoveryBatch.Row
    let batch: DesktopRecoveryBatch
    let onToggle: (SessionID) -> Void
    let onSelectAll: (Bool) -> Void
    let onChangeAction: (SessionID, DesktopResumeAction) -> Void
    private var phase: DesktopRecoveryPhase { DesktopRecoveryPhase(batch) }
    private var selectableCount: Int { batch.rows.filter(\.selectable).count }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                if phase.showsResult {
                    resultIcon
                        .font(.title)
                        .accessibilityHidden(true)
                }
                DesktopSheetHeading(title: phase.title, detail: message, tokens: tokens)
            }
            if !batch.rows.isEmpty {
                if selectableCount > 0 && !batch.submitting {
                    HStack {
                        Text(L10n.format("ui.desktop_recovery_count", batch.selection.count, selectableCount))
                            .accessibilityLabel(L10n.format("ui.desktop_recovery_selection", batch.selection.count, selectableCount))
                            .font(.subheadline.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(tokens.primaryText)
                        Spacer()
                        Button(L10n.text(batch.allSelected ? "ui.desktop_recovery_none" : "ui.desktop_recovery_all")) {
                            onSelectAll(!batch.allSelected)
                        }
                        .frame(minHeight: 44)
                        .foregroundStyle(tokens.accentText)
                        .accessibilityIdentifier("desktopRecovery.all")
                    }
                    .font(.subheadline)
                }
                DesktopSheetGroup(tokens: tokens) {
                    ForEach(batch.rows) { row in
                        if row.id != batch.rows.first?.id { Divider().padding(.leading, 48) }
                        recoveryRow(row)
                    }
                }
                if !batch.submitting && batch.selection.contains(where: { $0.action == .startQueued }) {
                    Text(L10n.text("ui.desktop_recovery_queue_hint"))
                        .font(.footnote).foregroundStyle(tokens.desktopSecondary)
                }
                if !batch.submitting && Set(batch.selection.map(\.candidate.snapshot.cwd)).count < batch.selection.count {
                    Label(L10n.text("ui.desktop_recovery_shared"), systemImage: "folder")
                        .font(.footnote).foregroundStyle(tokens.desktopSecondary)
                }
            }
            if batch.partial {
                Text(L10n.text("ui.desktop_handoff_partial"))
                    .font(.footnote).foregroundStyle(tokens.desktopSecondary)
            }
        }
    }

    @ViewBuilder
    private var resultIcon: some View {
        switch phase {
        case .attention: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(tokens.warning)
        case .empty: Image(systemName: "tray").foregroundStyle(tokens.desktopSecondary)
        case .resumed, .finished: Image(systemName: "checkmark.circle.fill").foregroundStyle(tokens.accentText)
        case .choosing, .resuming: EmptyView()
        }
    }

    private var message: String {
        guard selectableCount > 0 && !batch.submitting else { return "" }
        if phase.showsResult { return L10n.text("ui.desktop_recovery_results") }
        if batch.rows.allSatisfy({ !$0.newlyInterrupted }) { return L10n.text("ui.desktop_recovery_manual") }
        return L10n.text("ui.desktop_recovery_info")
    }

    private func recoveryRow(_ row: Row) -> some View {
        let snapshot = row.candidate.snapshot
        return VStack(alignment: .leading, spacing: 8) {
            if row.selectable && !batch.submitting {
                Button { onToggle(row.id) } label: { rowLabel(row) }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(row.selected ? .isSelected : [])
                    .accessibilityIdentifier("desktopRecovery.row")
            } else {
                rowLabel(row)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("desktopRecovery.status")
            }
            if row.selectable, !batch.submitting, let queued = snapshot.firstQueued {
                if snapshot.canStartFirstQueued {
                    Menu {
                        Picker(L10n.text("ui.desktop_recovery_mode"), selection: Binding(
                            get: { row.action },
                            set: { onChangeAction(row.id, $0) }
                        )) {
                            Text(L10n.text("ui.desktop_recovery_continue")).tag(DesktopResumeAction.continueTask)
                            Text(L10n.text("ui.desktop_recovery_queue")).tag(DesktopResumeAction.startQueued)
                        }
                    } label: { queuedLabel(row, queued: queued) }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("desktopRecovery.mode")
                    .padding(.leading, 36)
                } else {
                    queuedLabel(row, queued: queued).padding(.leading, 36)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func rowLabel(_ row: Row) -> some View {
        HStack(spacing: 12) {
            indicator(row)
            VStack(alignment: .leading, spacing: 3) {
                Text(row.candidate.session.title)
                    .font(.body.weight(.medium)).lineLimit(2)
                    .foregroundStyle(tokens.primaryText)
                Text(row.candidate.session.project)
                    .font(.caption).lineLimit(1).foregroundStyle(tokens.desktopSecondary)
                if let text = detail(row) {
                    Text(text).font(.footnote)
                        .foregroundStyle(row.needsAttention ? tokens.warning : tokens.desktopSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    private func queuedLabel(_ row: Row, queued: DesktopTurnSnapshot.Queued) -> some View {
        let preview = HStack(spacing: 5) {
            Image(systemName: "arrow.turn.down.right")
            Text(queued.preview.isEmpty ? L10n.text("ui.accessories_only") : queued.preview)
                .lineLimit(dynamicType.isAccessibilitySize ? 3 : 1)
        }
        let mode = HStack(spacing: 5) {
            if row.candidate.snapshot.canStartFirstQueued {
                Text(L10n.text(row.action == .continueTask ? "ui.desktop_recovery_continue" : "ui.desktop_recovery_queue"))
                Image(systemName: "chevron.up.chevron.down").font(.caption2.bold())
            }
        }
        let stacked = VStack(alignment: .leading, spacing: 6) {
            preview
            mode
        }
        return Group {
            if dynamicType.isAccessibilitySize {
                stacked
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        preview.frame(minWidth: 75, alignment: .leading)
                        Spacer(minLength: 0)
                        mode.fixedSize(horizontal: true, vertical: false)
                    }
                    stacked
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 10)
        .padding(.vertical, dynamicType.isAccessibilitySize ? 10 : 6)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .font(.footnote)
        .foregroundStyle(tokens.desktopSecondary)
        .background(tokens.elevatedSurface, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func indicator(_ row: Row) -> some View {
        Group {
            switch row.state {
            case .starting: ProgressView().controlSize(.small)
            case .started: Image(systemName: "play.circle.fill").foregroundStyle(tokens.accentText)
            case .finished: Image(systemName: "checkmark.circle").foregroundStyle(tokens.accentText)
            case .changed, .unknown: Image(systemName: "exclamationmark.circle").foregroundStyle(tokens.warning)
            case .ready, .failed, .busy:
                Image(systemName: row.selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(row.selected ? tokens.accentText : tokens.desktopSecondary)
            }
        }
        .font(.title3)
        .frame(width: 24)
        .accessibilityHidden(true)
    }

    private func detail(_ row: Row) -> String? {
        switch row.state {
        case .ready:
            if !row.newlyInterrupted { return L10n.text("ui.desktop_recovery_previous") }
            if row.candidate.snapshot.goal == .active { return L10n.text("ui.desktop_recovery_goal") }
            return nil
        case .starting: return L10n.text("ui.desktop_recovery_starting")
        case .started: return L10n.text("ui.desktop_recovery_started")
        case .finished: return L10n.text("ui.desktop_recovery_finished")
        case .busy: return L10n.text("ui.desktop_continue_busy")
        case .changed: return L10n.text("ui.desktop_continue_changed")
        case .unknown: return L10n.text("ui.desktop_continue_unknown")
        case .failed: return L10n.text("ui.desktop_recovery_failed")
        }
    }
}
