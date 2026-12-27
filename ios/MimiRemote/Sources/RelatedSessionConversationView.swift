import SwiftUI

/// 子 Agent 始终保留父会话为主选择，并使用独立订阅读取真实 Thread。
/// iPad 将它放入附着检查器列；iPhone 由外层 NavigationStack 原生 push。
struct RelatedSessionConversationView: View {
    @EnvironmentObject private var sessionStore: SessionStore
    let relation: SessionContextSubagent
    let parentSessionID: SessionID
    let showsCloseButton: Bool
    var shouldHideTabBar = false
    let onClose: () -> Void

    var body: some View {
        RelatedMemberTrail(root: parentSessionID, first: relation, showsCloseButton: showsCloseButton,
                           shouldHideTabBar: shouldHideTabBar, onClose: onClose)
            .id([parentSessionID, relation.id, relation.displayedTurn ?? ""])
    }
}

private struct RelatedMemberTrail: View {
    @EnvironmentObject private var sessionStore: SessionStore
    @State private var trail: [SessionContextSubagent] = []
    let root: SessionID
    let first: SessionContextSubagent
    let showsCloseButton: Bool
    let shouldHideTabBar: Bool
    let onClose: () -> Void

    var body: some View {
        let path = [first] + trail
        let parents = [root] + path.dropLast().map(\.id)
        let leaf = trail.last ?? first
        RelatedSessionContent(
            contextStore: sessionStore.contextStore, initial: leaf, parentSessionID: parents.last ?? root,
            ancestors: Array(parents.dropLast()),
            goBack: { if !trail.isEmpty { trail.removeLast() } },
            showsCloseButton: showsCloseButton, shouldHideTabBar: shouldHideTabBar, onClose: onClose
        )
        .id(leaf.id)
        .environment(\.openSubagentSession, OpenSubagentSessionAction { child in
            guard sessionStore.relatedSessionSocketID == leaf.id, sessionStore.relatedSessionSocket != nil,
                  sessionStore.relatedParent(child, parent: leaf.id, ancestors: parents) != nil else { return }
            trail.append(child)
        })
    }
}

private struct RelatedSessionContent: View {
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @ObservedObject var contextStore: SessionContextStore
    let initial: SessionContextSubagent
    let parentSessionID: SessionID
    let ancestors: [SessionID]
    let goBack: () -> Void
    let showsCloseButton: Bool
    let shouldHideTabBar: Bool
    let onClose: () -> Void

    private var current: SessionContextSubagent? {
        contextStore.context(for: parentSessionID)?.subagents.first(where: { $0.id == initial.id })
    }

    private var priorRun: Bool {
        if initial.harnessMember { return false }
        if contextStore.isDisplayedTurnSuperseded(initial, parent: parentSessionID) { return true }
        guard let before = initial.executionID, let now = current?.executionID else { return false }
        return before != now
    }

    private var relation: SessionContextSubagent {
        if priorRun {
            var snapshot = initial
            snapshot.liveApprovals = []
            snapshot.pendingApproval = nil
            snapshot.liveInputCount = 0
            snapshot.canAcceptDirectInput = false
            return snapshot
        }
        if let current, !initial.harnessMember || (current.harnessMember && current.harnessAddress == initial.harnessAddress) {
            return current
        }
        guard initial.harnessMember else { return initial }
        return SessionContextSubagent(id: "", status: "unavailable", canAcceptDirectInput: false)
    }

    @State private var attempt = 0
    @State private var isLoading = true
    @State private var didFailToLoad = false
    @State private var measuredContentWidth: CGFloat?

    private var showsMemberDetails: Bool {
        initial.harnessMember || priorRun || sessionStore.usesLocalMemberDetails(relation, parent: parentSessionID, ancestors: ancestors)
    }

    private var childSession: AgentSession? {
        guard !showsMemberDetails, !isLoading, !didFailToLoad else { return nil }
        return sessionStore.sessionsByID[relation.id]
    }

    private var title: String {
        if !priorRun, let label = contextStore.memberNames(parent: parentSessionID)[relation.id],
           label != relation.displayName { return label }
        let nickname = relation.nickname?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let nickname, !nickname.isEmpty {
            return nickname
        }
        let childTitle = childSession?.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if let childTitle, !childTitle.isEmpty {
            return childTitle
        }
        return relation.displayName
    }

    private var isReadOnly: Bool {
        !ancestors.isEmpty || childSession?.allowsDirectInput != true || relation.canAcceptDirectInput != true
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)

        GeometryReader { proxy in
            let width = measuredContentWidth ?? proxy.size.width
            let layout = ConversationLayout(
                containerWidth: width,
                horizontalSizeClass: horizontalSizeClass,
                safeAreaInsets: proxy.safeAreaInsets
            )

            VStack(spacing: 0) {
                relatedHeader(tokens: tokens)
                Divider()
                    .overlay(tokens.border.opacity(0.72))

                ZStack {
                    if isLoading {
                        LoadingStateView(message: L10n.text("ui.loading"))
                    } else if didFailToLoad || relation.id.isEmpty
                                || sessionStore.selectedSessionID != (ancestors.first ?? parentSessionID)
                                || sessionStore.relatedParent(relation, parent: parentSessionID, ancestors: ancestors) == nil {
                        ContentUnavailableView {
                            Label(L10n.text("ui.sub_agent"), systemImage: "exclamationmark.triangle")
                        } description: {
                            Text(L10n.text("ui.sub_agent_unavailable"))
                        } actions: {
                            Button(L10n.text("ui.retry")) { attempt += 1 }
                        }
                    } else if relation.harnessMember && ancestors.isEmpty {
                        HarnessMemberDetails(
                            member: relation, parent: parentSessionID,
                            context: contextStore, app: sessionStore.appStore
                        )
                    } else if showsMemberDetails {
                        SwarmMemberDetails(member: relation)
                    } else {
                        ConversationTimelineView(layout: layout, sessionID: relation.id)
                    }
                }
            }
            .onGeometryChange(for: CGFloat.self) { geometry in
                geometry.size.width
            } action: { newWidth in
                guard newWidth > 0, measuredContentWidth != newWidth else { return }
                measuredContentWidth = newWidth
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                relatedFooter(tokens: tokens)
            }
            .background(tokens.background.ignoresSafeArea())
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(shouldHideTabBar ? .hidden : .automatic, for: .tabBar)
        .accessibilityIdentifier("subagent.conversation.\(relation.id)")
        .task(id: "\(attempt)-\(showsMemberDetails)") {
            isLoading = true
            didFailToLoad = false
            if showsMemberDetails {
                sessionStore.stopRelatedSessionObservation(sessionID: initial.id)
                isLoading = false
                return
            }
            let loaded = await sessionStore.prepareRelatedSession(
                initial,
                parentSessionID: parentSessionID,
                ancestors: ancestors
            )
            guard !Task.isCancelled else { return }
            didFailToLoad = loaded == nil
            isLoading = false
        }
        .onDisappear {
            sessionStore.stopRelatedSessionObservation(sessionID: initial.id)
        }
    }

    private func relatedHeader(tokens: ThemeTokens) -> some View {
        HStack(alignment: .top, spacing: 10) {
            if !ancestors.isEmpty {
                Button(action: goBack) {
                    Image(systemName: "chevron.backward")
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(L10n.text("ui.turn_progress_parent_member"))
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Image(systemName: statusSymbolName)
                        .foregroundStyle(statusColor(tokens: tokens))
                    Text(title)
                        .font(themeStore.uiFont(.subheadline, weight: .semibold))
                        .foregroundStyle(tokens.primaryText)
                        .lineLimit(2)
                }

                HStack(spacing: 6) {
                    if let role = relation.role, !role.isEmpty {
                        Text(role)
                    }
                    Text(statusText)
                    if isReadOnly {
                        Label(L10n.text("ui.read_only"), systemImage: "lock.fill")
                    }
                }
                .font(themeStore.uiFont(.caption))
                .foregroundStyle(tokens.secondaryText)
                .lineLimit(2)

                Text(L10n.text(priorRun ? "ui.turn_progress_previous_member" : "ui.sub_agent_managed_by_parent"))
                    .font(themeStore.uiFont(.caption2))
                    .foregroundStyle(tokens.tertiaryText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if showsCloseButton {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        // .frame 只排布局，命中区仍取自 label 真正绘制的字形；
                        // 这里没有任何按钮样式画背景，只能显式声明交互形状。
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(L10n.text("ui.close"))
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, showsCloseButton ? 4 : 14)
        .padding(.vertical, 10)
    }

    private func relatedFooter(tokens: ThemeTokens) -> some View {
        VStack(spacing: 0) {
            if !isLoading && !didFailToLoad && !priorRun && !relation.harnessMember && ancestors.isEmpty && !relation.id.isEmpty {
                SubagentApprovalCards(parent: parentSessionID, child: relation.id, contextStore: contextStore)
                    .padding(.horizontal, 12)
                if (relation.liveInputCount ?? 0) > 0 && sessionStore.selectedSession?.pendingUserInput == nil {
                    Text(L10n.text("ui.turn_progress_question_desktop"))
                        .font(.caption)
                        .foregroundStyle(tokens.secondaryText)
                        .padding(.horizontal, 12)
                }
            }

            Label(
                isReadOnly
                    ? L10n.text("ui.sub_agent_managed_read_only")
                    : L10n.text("ui.sub_agent_managed_by_parent"),
                systemImage: isReadOnly ? "lock.fill" : "person.2.fill"
            )
            .font(themeStore.uiFont(.caption, weight: .medium))
            .foregroundStyle(tokens.secondaryText)
            .frame(maxWidth: .infinity, minHeight: 44)
            .padding(.horizontal, 12)
        }
        .background(WorkbenchMaterial.surface)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(tokens.border.opacity(0.72))
                .frame(height: 0.5)
        }
        .accessibilityElement(children: .contain)
    }

    private var productStatus: SubagentProductStatus {
        SubagentStatusPresentation.displayStatus(for: relation, session: childSession)
    }

    private var statusText: String {
        productStatus.localizedText
    }

    private var statusSymbolName: String {
        productStatus.symbolName
    }

    private func statusColor(tokens: ThemeTokens) -> Color {
        productStatus.color(tokens: tokens)
    }
}
