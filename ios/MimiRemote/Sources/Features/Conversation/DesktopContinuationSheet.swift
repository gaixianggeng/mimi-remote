import SwiftUI

struct DesktopConversationSheet: Identifiable {
    enum Action { case fork, handoff, recovery }

    let id = UUID()
    let action: Action
    let lease: HostSessionLease
}

struct DesktopContinuationSheet: View {
    private enum Activity {
        case fork, quitting, checking, refreshing, resuming

        var title: String {
            switch self {
            case .fork: L10n.text("ui.desktop_fork_creating")
            case .quitting: L10n.text("ui.desktop_handoff_quitting")
            case .checking: L10n.text("ui.desktop_handoff_scanning")
            case .refreshing: L10n.text("ui.desktop_handoff_checking")
            case .resuming: L10n.text("ui.desktop_recovery_resuming")
            }
        }
    }

    @EnvironmentObject private var store: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    private var tokens: ThemeTokens { themeStore.tokens(for: colorScheme) }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicType
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var title = ""
    @State private var separateWorktree = false
    @State private var includeDraft = true
    @State private var noCompleteTurn = false
    @State private var excerpt = ""
    @State private var activity: Activity?
    private var busy: Bool { activity != nil }
    @State private var problem: String?
    @State private var plan: DesktopHandoffPlan?
    @State private var reviewing = false
    @State private var canRetryFork = true
    @State private var fittedHeight: CGFloat?
    @State private var bottomInset: CGFloat = 0
    @State private var handoffTask: Task<Void, Never>?
    let presentation: DesktopConversationSheet

    private var lease: HostSessionLease { presentation.lease }
    private var isFork: Bool { presentation.action == .fork }
    private var recovery: DesktopRecoveryBatch? {
        guard reviewing || presentation.action == .recovery, let batch = store.desktopRecovery,
              batch.source.hostScope == lease.hostScope else { return nil }
        return batch
    }
    private var phase: DesktopRecoveryPhase? { recovery.map(DesktopRecoveryPhase.init) }
    private var hasRecoveryActions: Bool {
        guard let recovery else { return true }
        return recovery.submitting || recovery.rows.isEmpty || recovery.rows.contains(where: \.selectable)
    }
    private var step: DesktopHandoffStep {
        guard let phase else { return activity == .checking ? .selection : .computer }
        return phase == .choosing ? .selection : .result
    }

    private var compactHeight: CGFloat? {
        guard !isFork, !dynamicType.isAccessibilitySize else { return nil }
        // A custom detent already adds the home indicator's safe area.
        return fittedHeight.map { max(240, $0 - bottomInset) } ?? (recovery == nil ? 270 : 560)
    }

    private var detents: Set<PresentationDetent> {
        guard !dynamicType.isAccessibilitySize else { return [.large] }
        if isFork && noCompleteTurn { return [.large] }
        return [.height(compactHeight ?? 575), .large]
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if isFork && noCompleteTurn {
                        Text(L10n.text("ui.desktop_fork_title")).font(.title2.bold())
                    } else if isFork {
                        DesktopForkContent(
                            title: $title, separateWorktree: $separateWorktree,
                            hasPending: store.desktopQueues[lease]?.pendingID != nil
                        )
                        .disabled(busy)
                        if store.desktopQueues[lease]?.text.isEmpty == false ||
                            !store.composerDraft(for: .session(lease.sessionID)).isEmpty {
                            Toggle(L10n.text("ui.desktop_move_draft"), isOn: $includeDraft)
                                .disabled(busy)
                                .accessibilityIdentifier("desktopFork.includeDraft")
                            if includeDraft, separateWorktree,
                               !store.composerDraft(for: .session(lease.sessionID)).attachments.isEmpty {
                                Text(L10n.text("ui.desktop_keep_attachments")).font(.footnote)
                            }
                        }
                    } else if let activity, activity != .resuming {
                        waiting(activity.title)
                    } else if let recovery {
                        DesktopRecoveryContent(
                            batch: recovery,
                            onToggle: toggle,
                            onSelectAll: { store.desktopRecovery?.selectAll($0) },
                            onChangeAction: changeAction
                        )
                    } else if let plan {
                        DesktopQuitContent(plan: plan)
                    } else if problem == nil {
                        waiting(L10n.text("ui.desktop_handoff_checking"))
                    }
                    if let problem {
                        Text(problem).font(.callout).foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("desktopHandoff.problem")
                    }
                    if isFork && noCompleteTurn && !busy {
                        if store.sessions.contains(where: \.isLocalDraft) {
                            Text(L10n.text("ui.desktop_existing_draft")).font(.footnote)
                        } else if !excerpt.isEmpty, store.canOpenDesktopSideChat(for: lease) {
                            Text(L10n.text("ui.desktop_excerpt_detail")).font(.footnote)
                            Text(excerpt).font(.callout).textSelection(.enabled)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 22)
                .padding(.top, 8)
                .padding(.bottom, isFork ? 16 : 8)
            }
            // Each new step starts at the top, even after a long list on the previous one.
            .id(phase)
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                // Includes the step indicator, navigation bar and visible actions.
                ceil(geometry.contentSize.height + geometry.contentInsets.top + geometry.contentInsets.bottom)
            } action: { _, height in
                guard !isFork, height > 0, activity != .resuming else { return }
                fittedHeight = height
            }
            .transition(.opacity)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: phase)
            .safeAreaInset(edge: .top, spacing: 0) {
                if !isFork {
                    DesktopHandoffSteps(current: step, tokens: tokens)
                        .padding(.horizontal, 22)
                        .padding(.vertical, 12)
                        .background(tokens.background)
                }
            }
            .background(tokens.background.ignoresSafeArea())
            .scrollDismissesKeyboard(.interactively)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !busy, phase?.showsResult == true {
                    ToolbarItem(placement: .confirmationAction) {
                        Button { dismiss() } label: {
                            Text(L10n.text("ui.done"))
                                .foregroundStyle(tokens.primaryActionForeground)
                        }
                        .workbenchProminentActionStyle()
                        .tint(tokens.primaryAction)
                        .accessibilityIdentifier("desktopHandoff.done")
                    }
                } else if !busy {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(L10n.text(recovery == nil ? "ui.cancel" : "ui.desktop_recovery_later")) { dismiss() }
                            .foregroundStyle(tokens.accentText)
                            .accessibilityIdentifier("desktopHandoff.cancel")
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: isFork ? nil : 0) {
                VStack(spacing: 10) {
                    if let progress = recovery?.progress {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text(L10n.format("ui.desktop_recovery_progress", progress.current, progress.total))
                                .monospacedDigit()
                                .font(.headline)
                                .foregroundStyle(tokens.accentText)
                        }
                        .frame(minHeight: 44)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("desktopRecovery.progress")
                    } else if let activity {
                        if isFork { ProgressView(activity.title).frame(minHeight: 44) }
                    } else {
                        actions
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 20)
                .padding(.vertical, hasRecoveryActions ? 12 : 0)
                .background(tokens.background)
            }
        }
        .interactiveDismissDisabled(busy)
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { bottomInset = $0 }
        .tint(tokens.accentText)
        .presentationSizing(DesktopSheetSizing(height: compactHeight))
        .presentationDetents(detents)
        .presentationDragIndicator(.visible)
        .task {
            switch presentation.action {
            case .fork:
                title = DesktopForkTitle.suggested(store.sessionsByID[lease.sessionID]?.title ?? "")
            case .handoff: await prepare()
            case .recovery: break
            }
        }
        .onChange(of: store.appStore.activeHostScope) { _, scope in
            if scope != lease.hostScope { dismiss() }
        }
        .onDisappear { handoffTask?.cancel() }
        .onChange(of: phase) { _, newPhase in
            if let newPhase, newPhase.showsResult {
                AccessibilityNotification.Announcement(newPhase.title).post()
            }
        }
    }

    private func waiting(_ label: String) -> some View {
        ProgressView(label)
            .controlSize(.large)
            .font(.headline)
            .foregroundStyle(tokens.primaryText)
            .frame(maxWidth: .infinity, minHeight: 116)
            .accessibilityIdentifier("desktopHandoff.progress")
    }

    @ViewBuilder
    private var actions: some View {
        if isFork {
            if noCompleteTurn {
                if !excerpt.isEmpty, store.canOpenDesktopSideChat(for: lease) {
                    actionButton(L10n.text("ui.desktop_side_chat"), identifier: "desktopFork.sideChat") {
                        do {
                            try store.openDesktopSideChat(lease, excerpt: excerpt)
                            dismiss()
                        } catch {
                            problem = error.localizedDescription
                        }
                    }
                }
                Button(L10n.text("ui.desktop_back_to_fork")) {
                    noCompleteTurn = false
                    problem = nil
                }
            } else {
                actionButton(L10n.text("ui.desktop_fork_confirm"), identifier: "desktopFork.confirm") {
                    perform(.fork) {
                        try await store.forkDesktopSession(
                            lease, title: title, separateWorktree: separateWorktree, includeDraft: includeDraft
                        )
                        dismiss()
                    }
                }
                .disabled(DesktopForkTitle.limited(title).isEmpty || !canRetryFork)
            }
        } else if let recovery {
            if recovery.rows.contains(where: \.selectable) {
                let selected = recovery.selection
                let retry = !selected.isEmpty && selected.allSatisfy { $0.state == .failed || $0.state == .busy }
                let action = retry ? L10n.format("ui.desktop_recovery_retry_count", selected.count)
                    : L10n.format("ui.desktop_recovery_confirm_count", selected.count)
                actionButton(action, identifier: "desktopRecovery.confirm") {
                    perform(.resuming) { await store.startSelectedDesktopTasks(batchID: recovery.id) }
                }
                .disabled(selected.isEmpty || recovery.submitting)
            } else if recovery.rows.isEmpty, let plan {
                actionButton(L10n.text("ui.desktop_recovery_check"), identifier: "desktopRecovery.check") {
                    perform(.checking) { try await store.checkDesktopInterruptions(plan, manual: true) }
                }
            }
            if recovery.rows.isEmpty && store.desktopQueues[lease]?.pendingID == nil &&
                store.selectedWriterConflictLease == lease {
                Button(L10n.text("ui.desktop_handoff_reconnect")) {
                    dismiss()
                    Task { await store.retrySelectedSessionWriterAccess() }
                }
            }
        } else if let plan {
            if plan.canQuit {
                actionButton(L10n.text("ui.desktop_handoff_quit"), identifier: "desktopHandoff.quit", destructive: true) {
                    perform(.quitting) {
                        let result = try await store.confirmDesktopQuit(plan)
                        self.plan = result
                        // Offer an older source alongside newly interrupted tasks.
                        // It stays unselected until the user explicitly chooses it.
                        if result.desktopClosed { try await reviewInterruptions(result, manual: true) }
                    }
                }
            } else if plan.canCheckInterruptions {
                actionButton(L10n.text("ui.desktop_handoff_manual"), identifier: "desktopHandoff.manual") {
                    perform(.checking) {
                        try await reviewInterruptions(plan, manual: true)
                    }
                }
                if !plan.desktopClosed {
                    Button(L10n.text("ui.desktop_handoff_recheck")) {
                        recheck(plan)
                    }
                }
            } else {
                actionButton(L10n.text("ui.desktop_handoff_recheck"), identifier: "desktopHandoff.recheck") {
                    recheck(plan)
                }
            }
        } else if problem != nil {
            Button(L10n.text("ui.retry")) { Task { await prepare() } }
        }
    }

    private func recheck(_ previous: DesktopHandoffPlan) {
        perform(.refreshing) {
            let result = try await store.refreshDesktopHandoff(previous)
            plan = result
            if result.desktopClosed { try await reviewInterruptions(result, manual: true) }
        }
    }

    private func reviewInterruptions(_ result: DesktopHandoffPlan, manual: Bool = false) async throws {
        activity = .checking
        try await store.checkDesktopInterruptions(result, manual: manual)
        reviewing = true
    }

    @ViewBuilder
    private func actionButton(
        _ title: String, identifier: String, destructive: Bool = false, action: @escaping () -> Void
    ) -> some View {
        let label = Text(title).font(.headline)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, minHeight: 28)
        if destructive {
            Button(role: .destructive, action: action) { label }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .buttonBorderShape(.roundedRectangle(radius: 17))
                .tint(.red)
                .accessibilityIdentifier(identifier)
        } else {
            Button(action: action) { label.foregroundStyle(tokens.primaryActionForeground) }
                .workbenchProminentActionStyle()
                .tint(tokens.primaryAction)
                .controlSize(.large)
                .buttonBorderShape(.roundedRectangle(radius: 17))
                .accessibilityIdentifier(identifier)
        }
    }

    private func prepare() async {
        guard !busy else { return }
        problem = nil
        plan = nil
        do { plan = try await store.prepareDesktopHandoff(for: lease) }
        catch let error as DesktopContinuationError { problem = error.localizedDescription }
        catch where !Task.isCancelled { problem = UserFacingError(error).message }
        catch {}
    }

    private func perform(_ operation: Activity, _ work: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        problem = nil
        activity = operation
        let task = Task { @MainActor in
            defer {
                activity = nil
                handoffTask = nil
            }
            do { try await work() }
            catch {
                guard !Task.isCancelled else { return }
                if let error = error as? DesktopContinuationError {
                    problem = error.localizedDescription
                    if !isFork, case .stale = error { plan = nil }
                    if case .uncertain = error { canRetryFork = false }
                    if case .noCompleteTurn = error {
                        noCompleteTurn = true
                        excerpt = store.desktopSideChatExcerpt(for: lease) ?? ""
                    }
                    if case .worktreeCreated = error { canRetryFork = false }
                } else {
                    problem = UserFacingError(error).message
                }
            }
        }
        if operation != .fork && operation != .resuming { handoffTask = task }
    }

    private func toggle(_ id: SessionID) {
        guard !busy, let row = recovery?.rows.firstIndex(where: { $0.id == id && $0.selectable }) else { return }
        store.desktopRecovery?.rows[row].selected.toggle()
    }

    private func changeAction(_ id: SessionID, _ action: DesktopResumeAction) {
        guard !busy, let row = recovery?.rows.firstIndex(where: {
            $0.id == id && $0.selectable && $0.candidate.snapshot.canStartFirstQueued
        }) else { return }
        store.desktopRecovery?.rows[row].action = action
    }
}

struct DesktopQuitContent: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    let plan: DesktopHandoffPlan
    private var title: String {
        switch plan.response.state {
        case "ready" where plan.canQuit: L10n.text("ui.desktop_handoff_question")
        case "exited", "not_running": L10n.text("ui.desktop_handoff_closed")
        case "waiting", "refused": L10n.text("ui.desktop_handoff_pending")
        case "disabled", "unavailable": L10n.text("ui.desktop_handoff_manual_quit")
        default: L10n.text("ui.desktop_handoff_verify")
        }
    }

    private var explanation: String {
        switch plan.response.state {
        case "ready": L10n.text("ui.desktop_handoff_warning")
        case "disabled": L10n.text("ui.desktop_handoff_disabled")
        case "not_running", "exited": L10n.text("ui.desktop_handoff_absent")
        case "waiting", "refused": L10n.text("ui.desktop_handoff_waiting")
        case "unknown": L10n.text("ui.desktop_handoff_unknown")
        case "expired", "changed": L10n.text("ui.desktop_handoff_expired")
        default: L10n.text("ui.desktop_handoff_unsupported")
        }
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        VStack(alignment: .leading, spacing: 16) {
            DesktopSheetHeading(title: title, detail: explanation, tokens: tokens)
            if plan.runningCount > 0 && !plan.desktopClosed {
                Text(L10n.format("ui.desktop_handoff_running_count", plan.runningCount))
                    .font(.subheadline.weight(.semibold))
                DesktopSheetGroup(tokens: tokens) {
                    ForEach(plan.candidates.filter { $0.snapshot.interruptedAt == nil }) { candidate in
                        if candidate.id != plan.candidates.first(where: { $0.snapshot.interruptedAt == nil })?.id {
                            Divider().padding(.leading, 44)
                        }
                        HStack(spacing: 10) {
                            Image(systemName: "bubble.left").foregroundStyle(tokens.desktopSecondary)
                                .accessibilityHidden(true)
                            Text(candidate.session.title).font(.subheadline.weight(.medium)).lineLimit(2)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 14)
                        .frame(minHeight: 46)
                    }
                }
            }
            Text(L10n.text(plan.partial ? "ui.desktop_handoff_partial" : "ui.desktop_handoff_limited"))
                .font(.footnote).foregroundStyle(tokens.desktopSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
