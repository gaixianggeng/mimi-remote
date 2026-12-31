import SwiftUI

/// iPad 宽屏侧栏（v4）纯策略：负责工作区实时态势点、主/次焦点分层与「待处理·运行中 / 最近」分桶。
enum WideSidebarPolicy {
    enum WorkspaceSignal: Equatable, Sendable {
        case needsAttention
        case running
        case none
    }

    enum WorkspaceRowFocusStyle: Equatable, Sendable {
        /// 普通未选中态
        case inactive
        /// 当前右侧正在浏览该工作区（或「全部」）的会话列表
        case selected
        /// 当前右侧已打开具体对话；工作区退为低对比轮廓态，避免与下方打开的会话行争夺视觉焦点
        case context
    }

    struct SessionRowItem: Identifiable, Equatable {
        struct PresentationID: Hashable {
            let kind: SessionSidebarSectionKind
            let sessionID: SessionID
        }

        let session: AgentSession
        let kind: SessionSidebarSectionKind
        var id: SessionID { session.id }

        // 两个 ForEach 共用 LazyVStack。跨组时重建行，避免保留上一组的角标、焦点和按钮动作。
        // 导航、去重和键盘快捷键仍使用会话本身的 ID。
        var presentationID: PresentationID { .init(kind: kind, sessionID: id) }
    }

    struct SessionBuckets: Equatable {
        let dutyRows: [SessionRowItem]
        let dutyOverflowCount: Int
        let recentRows: [SessionRowItem]

        var hasAnyAttention: Bool {
            dutyRows.contains { $0.kind == .needYou }
        }
    }

    static func workspaceSignal(
        for projectID: String,
        sections: [SessionSidebarSection]
    ) -> WorkspaceSignal {
        var sawRunning = false
        for section in sections {
            switch section.kind {
            case .needYou:
                if section.sessions.contains(where: { $0.projectID == projectID }) {
                    return .needsAttention
                }
            case .running:
                if section.sessions.contains(where: { $0.projectID == projectID }) {
                    sawRunning = true
                }
            case .justCompleted, .pinned, .recent:
                break
            }
        }
        return sawRunning ? .running : .none
    }

    static func hasCrossProjectAttention(
        sections: [SessionSidebarSection],
        excludingWorkspaceID: String? = nil
    ) -> Bool {
        for section in sections where section.kind == .needYou {
            for session in section.sessions {
                if let excludingWorkspaceID, excludingWorkspaceID != "all", session.projectID == excludingWorkspaceID {
                    continue
                }
                return true
            }
        }
        return false
    }

    static func workspaceFocusStyle(
        workspaceID: String,
        selectedWorkspaceID: String,
        openSessionProjectID: String?,
        isViewingSession: Bool
    ) -> WorkspaceRowFocusStyle {
        if isViewingSession {
            let contextWorkspaceID = openSessionProjectID ?? selectedWorkspaceID
            return workspaceID == contextWorkspaceID ? .context : .inactive
        }
        return workspaceID == selectedWorkspaceID ? .selected : .inactive
    }

    /// 将现有侧栏监控分区整理为 v4 的两段：
    /// 1. `待处理 · 运行中`（按需浮现，全空时零占位；超过 `maxDutyRows` 折叠溢出数以保护「最近」可见）
    /// 2. `最近`（跨项目跳转器，去重后按最新活动排布）
    static func splitDutyAndRecent(
        sections: [SessionSidebarSection],
        maxDutyRows: Int = 5,
        maxRecentRows: Int = 8
    ) -> SessionBuckets {
        var seenIDs = Set<SessionID>()
        var allDuty: [SessionRowItem] = []

        for targetKind in [SessionSidebarSectionKind.needYou, .running] {
            guard let section = sections.first(where: { $0.kind == targetKind }) else { continue }
            for session in section.sessions where seenIDs.insert(session.id).inserted {
                allDuty.append(SessionRowItem(session: session, kind: targetKind))
            }
        }

        let visibleDuty = Array(allDuty.prefix(max(0, maxDutyRows)))
        let dutyOverflow = max(0, allDuty.count - visibleDuty.count)

        var recent: [SessionRowItem] = []
        for targetKind in [SessionSidebarSectionKind.pinned, .justCompleted, .recent] {
            guard let section = sections.first(where: { $0.kind == targetKind }) else { continue }
            for session in section.sessions where seenIDs.insert(session.id).inserted {
                recent.append(SessionRowItem(session: session, kind: targetKind))
                if recent.count >= maxRecentRows {
                    break
                }
            }
            if recent.count >= maxRecentRows {
                break
            }
        }

        return SessionBuckets(
            dutyRows: visibleDuty,
            dutyOverflowCount: dutyOverflow,
            recentRows: recent
        )
    }
}

extension UnifiedWorkbenchShell {
    /// 宽屏 iPad 侧栏是否有任意待处理会话，用于收起侧栏后左上还原按钮的红点提醒。
    var hasWideSidebarAttention: Bool {
        guard !appStore.hasNoConfiguredHost else { return false }
        let sections = sidebarMonitorSections(now: Date())
        return WideSidebarPolicy.hasCrossProjectAttention(sections: sections)
    }

    /// 当前宽屏选中的工作区实体（选「全部」或目录不存在时为 nil）。
    var activeWideSelectedProject: AgentProject? {
        guard wideSelectedWorkspaceID != "all" else { return nil }
        return sessionStore.sidebarProjects.first { $0.id == wideSelectedWorkspaceID }
    }

    /// 供 `SessionListView` 使用的宽屏上下文配置。
    func wideSessionListContext(layout: WorkbenchLayout) -> WideSessionListContext? {
        guard !layout.usesCompactNavigation else { return nil }
        let project = activeWideSelectedProject
        let icon: WorkspaceProjectIconContent?
        if let project {
            let icons = workspaceAppearanceStore.projectIconContents(
                profileID: appStore.activeHostScope.profileID,
                projectIDs: sessionStore.sidebarProjects.map(\.id)
            )
            icon = icons[project.id]
        } else {
            icon = nil
        }
        return WideSessionListContext(
            selectedWorkspaceID: project?.id ?? "all",
            selectedProject: project,
            projectIcon: icon,
            browseScope: project == nil ? $wideRuntimeFilter : workspaceBrowseScopeBinding,
            enabledRuntimes: WorkspaceSessionRuntimeChoice.enabledRuntimes(from: enabledWorkspaceRuntimesRawValue),
            onOpenGitChanges: { targetProject in
                wideGitInspectionTarget = WorkspaceGitInspectionTarget(project: targetProject)
            },
            onCustomizeWorkspaceIcon: { targetProject in
                wideIconPickerTarget = targetProject
            },
            onRemoveWorkspace: { targetProject in
                wideRemoveWorkspaceTarget = targetProject
            },
            onSelectWorkspace: { id in selectWideWorkspace(id: id, layout: layout) }
        )
    }

    func selectWideWorkspace(id: String, layout: WorkbenchLayout) {
        wideSelectedWorkspaceID = id
        if id != "all" {
            workspaceBrowseSelection.record(id)
        }
        let destination: AppDestination = id == "all" ? .sessions : .workspaces
        if navigationState.selection != destination {
            open(destination, layout: layout)
        }
    }

    func startNewSessionInWideScope(source: NewSessionPresentationSource?, in target: AgentProject? = nil) {
        let project = target ?? activeWideSelectedProject
        let hostScope = appStore.activeHostScope
        if let project {
            let choice = resolvedWorkspaceScope.singleRuntimeChoice ?? preferredWorkspaceRuntime
            if sessionStore.confirmedRuntimeProviders.contains(choice.runtimeProvider) {
                Task {
                    guard appStore.activeHostScope == hostScope else { return }
                    await sessionStore.startNewSession(
                        in: project,
                        runtimeProvider: choice.runtimeProvider
                    )
                }
                return
            }
        }
        presentSheet(
            .newSession,
            source: source,
            workspace: project.map { NewSessionWorkspaceTarget(host: hostScope, projectID: $0.id) }
        )
    }

    /// v4 宽屏侧栏主体：左上工作区 + 左下待处理·运行中 + 最近会话（单一顺滑滚动，底部柔和渐隐进悬浮 Dock）。
    func wideSidebarBody(tokens: ThemeTokens, layout: WorkbenchLayout) -> some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            wideSidebarScrollContent(tokens: tokens, layout: layout, now: context.date)
        }
        .sheet(item: $wideOpenWorkspacePresenter.presentation) { presentation in
            OpenWorkspaceSheet(model: presentation.model) { workspaceID in
                selectWideWorkspace(id: workspaceID, layout: layout)
            }
        }
        .sheet(item: $wideGitInspectionTarget) { target in
            WorkspaceGitInspectionSheet(target: target) {
                wideGitInspectionTarget = nil
            }
        }
        .sheet(item: $wideIconPickerTarget) { project in
            wideWorkspaceIconPickerSheet(for: project, tokens: tokens)
        }
        .confirmationDialog(
            L10n.text("ui.remove_directory"),
            isPresented: Binding(
                get: { wideRemoveWorkspaceTarget != nil },
                set: { if !$0 { wideRemoveWorkspaceTarget = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let project = wideRemoveWorkspaceTarget {
                Button(L10n.format("ui.remove_directory_value", project.name), role: .destructive) {
                    if wideSelectedWorkspaceID == project.id {
                        selectWideWorkspace(id: "all", layout: layout)
                    }
                    sessionStore.forgetWorkspace(project)
                    wideRemoveWorkspaceTarget = nil
                }
                Button(L10n.text("ui.cancel"), role: .cancel) {
                    wideRemoveWorkspaceTarget = nil
                }
            }
        } message: {
            Text(L10n.text("ui.removing_a_directory_only_removes_it_from_the_workspace"))
        }
    }

    @ViewBuilder
    private func wideWorkspaceIconPickerSheet(for project: AgentProject, tokens: ThemeTokens) -> some View {
        let projectIDs = sessionStore.sidebarProjects.map(\.id)
        let profileID = appStore.activeHostScope.profileID
        let iconStyle = workspaceAppearanceStore.style(profileID: profileID)
        let icons = workspaceAppearanceStore.projectIconContents(profileID: profileID, projectIDs: projectIDs)
        let displayedIcon = icons[project.id] ?? .emoji("📁")
        NavigationStack {
            Group {
                switch displayedIcon {
                case let .character(displayedCharacter):
                    let unavailableIDs = WorkspaceProjectChipIconExclusions.unavailableCharacterIDs(
                        for: project.id,
                        allProjectIDs: projectIDs,
                        style: iconStyle,
                        profileID: profileID,
                        appearanceStore: workspaceAppearanceStore
                    )
                    WorkspaceCharacterPicker(
                        project: project,
                        profileID: profileID,
                        appearanceStore: workspaceAppearanceStore,
                        style: iconStyle,
                        currentCharacterID: displayedCharacter.id,
                        unavailableCharacterIDs: unavailableIDs,
                        tokens: tokens
                    )
                case let .emoji(displayedEmoji):
                    let unavailableEmoji = WorkspaceProjectChipIconExclusions.unavailableEmoji(
                        for: project.id,
                        allProjectIDs: projectIDs,
                        profileID: profileID,
                        appearanceStore: workspaceAppearanceStore
                    )
                    WorkspaceEmojiPicker(
                        project: project,
                        profileID: profileID,
                        appearanceStore: workspaceAppearanceStore,
                        currentEmoji: displayedEmoji,
                        unavailableEmoji: unavailableEmoji,
                        tokens: tokens
                    )
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("ui.done")) {
                        wideIconPickerTarget = nil
                    }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func wideSidebarScrollContent(
        tokens: ThemeTokens,
        layout: WorkbenchLayout,
        now: Date
    ) -> some View {
        let snapshot = sidebarSnapshot(now: now)
        let sections = snapshot.sections
        let buckets = WideSidebarPolicy.splitDutyAndRecent(sections: sections)
        let projects = sessionStore.sidebarProjects
        let projectIcons = workspaceAppearanceStore.projectIconContents(
            profileID: appStore.activeHostScope.profileID,
            projectIDs: projects.map(\.id)
        )
        let openSessionID = navigationState.route.detailSessionID
        let openSession = openSessionID.flatMap { sessionStore.sessionsByID[$0] }
        let isViewingSession: Bool = {
            switch navigationState.selection {
            case .session, .subagent:
                return true
            default:
                return false
            }
        }()
        let isViewingNonSessionList = navigationState.selection == .devices || navigationState.selection == .me
        let effectiveSelectedWorkspaceID = activeWideSelectedProject?.id ?? "all"
        let totalSessionCount = sessionStore.sessionLibrarySessions(workspaceID: "all").count

        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                if appStore.hasNoConfiguredHost {
                    UnpairedHostEmptyStateView(
                        context: .sidebar,
                        onConnectComputer: { openConnectionSettings(layout: layout) }
                    )
                    .padding(.horizontal, 6)
                    .padding(.top, 8)
                } else {
                    // 1. 工作区分组
                    HStack(spacing: 6) {
                        Text(L10n.text("ui.workspace"))
                            .font(themeStore.uiFont(size: 12, weight: .semibold))
                            .foregroundStyle(tokens.tertiaryText)
                        Spacer(minLength: 4)
                        Button {
                            wideOpenWorkspacePresenter.present()
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(tokens.secondaryText)
                                .frame(width: 24, height: 24)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(tokens.elevatedSurface.opacity(0.75))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .stroke(tokens.border.opacity(0.85), lineWidth: 1)
                                )
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L10n.text("ui.open_directory"))
                        .accessibilityIdentifier("sidebar.openWorkspace")
                    }
                    .padding(.horizontal, 8)
                    .padding(.top, 4)
                    .padding(.bottom, 4)

                    // 全部工作区入口
                    let allFocusStyle: WideSidebarPolicy.WorkspaceRowFocusStyle = isViewingNonSessionList
                        ? .inactive
                        : WideSidebarPolicy.workspaceFocusStyle(
                            workspaceID: "all",
                            selectedWorkspaceID: effectiveSelectedWorkspaceID,
                            openSessionProjectID: openSession?.projectID,
                            isViewingSession: isViewingSession
                        )
                    let showsAllAttentionDot = allFocusStyle != .selected
                        && WideSidebarPolicy.hasCrossProjectAttention(sections: sections)
                    wideWorkspaceAllRow(
                        focusStyle: allFocusStyle,
                        totalCount: totalSessionCount,
                        showsAttentionDot: showsAllAttentionDot,
                        tokens: tokens
                    ) {
                        selectWideWorkspace(id: "all", layout: layout)
                    }

                    // 各打开的工作区
                    ForEach(projects) { project in
                        let focusStyle: WideSidebarPolicy.WorkspaceRowFocusStyle = isViewingNonSessionList
                            ? .inactive
                            : WideSidebarPolicy.workspaceFocusStyle(
                                workspaceID: project.id,
                                selectedWorkspaceID: effectiveSelectedWorkspaceID,
                                openSessionProjectID: openSession?.projectID,
                                isViewingSession: isViewingSession
                            )
                        let signal = WideSidebarPolicy.workspaceSignal(for: project.id, sections: sections)
                        let count = project.id == "all" ? totalSessionCount : snapshot.workspaceCounts[project.id, default: 0]
                        wideWorkspaceProjectRow(
                            project: project,
                            icon: projectIcons[project.id] ?? .emoji("📁"),
                            focusStyle: focusStyle,
                            signal: signal,
                            sessionCount: count,
                            tokens: tokens,
                            layout: layout
                        )
                    }

                    // 2. 按需浮现「待处理 · 运行中」
                    if !buckets.dutyRows.isEmpty {
                        wideSidebarHairline(tokens: tokens)

                        HStack(spacing: 6) {
                            Text("\(L10n.text("ui.needs_you")) · \(L10n.text("ui.in_progress"))")
                                .font(themeStore.uiFont(size: 12, weight: .semibold))
                                .foregroundStyle(tokens.primaryText.opacity(0.86))
                            Text("\(buckets.dutyRows.count + buckets.dutyOverflowCount)")
                                .font(themeStore.uiFont(size: 11, weight: .semibold))
                                .foregroundStyle(tokens.secondaryText)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(tokens.elevatedSurface))
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 8)
                        .padding(.bottom, 4)

                        ForEach(buckets.dutyRows, id: \.presentationID) { item in
                            wideSidebarSessionRow(
                                item: item,
                                isFocused: openSessionID == item.session.id && isViewingSession,
                                now: now,
                                tokens: tokens,
                                layout: layout
                            )
                        }

                        if buckets.dutyOverflowCount > 0 {
                            Button {
                                selectWideWorkspace(id: "all", layout: layout)
                            } label: {
                                Text(L10n.format("ui.more_sessions_count", buckets.dutyOverflowCount))
                                    .font(themeStore.uiFont(size: 12, weight: .medium))
                                    .foregroundStyle(tokens.tertiaryText)
                                    .padding(.horizontal, 36)
                                    .padding(.vertical, 4)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    // 3. 跨项目「最近会话」快捷列表
                    if !buckets.recentRows.isEmpty {
                        wideSidebarHairline(tokens: tokens)

                        Text(L10n.text("ui.recent_conversations"))
                            .font(themeStore.uiFont(size: 12, weight: .semibold))
                            .foregroundStyle(tokens.tertiaryText)
                            .padding(.horizontal, 8)
                            .padding(.bottom, 4)

                        ForEach(buckets.recentRows, id: \.presentationID) { item in
                            wideSidebarSessionRow(
                                item: item,
                                isFocused: openSessionID == item.session.id && isViewingSession,
                                now: now,
                                tokens: tokens,
                                layout: layout
                            )
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 4)
            .padding(.bottom, 16)
        }
        .scrollIndicators(.hidden)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func wideSidebarHairline(tokens: ThemeTokens) -> some View {
        Rectangle()
            .fill(tokens.border.opacity(0.7))
            .frame(height: 1)
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
            .accessibilityHidden(true)
    }

    private func wideWorkspaceAllRow(
        focusStyle: WideSidebarPolicy.WorkspaceRowFocusStyle,
        totalCount: Int,
        showsAttentionDot: Bool,
        tokens: ThemeTokens,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: "square.grid.2x2.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(focusStyle == .selected ? tokens.primaryText : tokens.secondaryText)
                    .frame(width: 24, height: 24)
                    .background(
                        tokens.elevatedSurface,
                        in: WorkspaceIconMeeGoShape()
                    )
                    .overlay(
                        WorkspaceIconMeeGoShape()
                            .stroke(tokens.border.opacity(0.9), lineWidth: 1)
                    )

                Text(L10n.text("ui.workspace_runtime_all"))
                    .font(themeStore.uiFont(size: 14.5, weight: focusStyle == .selected ? .semibold : .regular))
                    .foregroundStyle(workspaceRowTitleColor(focusStyle: focusStyle, tokens: tokens))
                    .lineLimit(1)

                Spacer(minLength: 6)

                if showsAttentionDot {
                    wideSignalDot(color: Color(red: 1.0, green: 0.42, blue: 0.42))
                } else if totalCount > 0 {
                    Text("\(totalCount)")
                        .font(themeStore.uiFont(size: 12, weight: .medium))
                        .foregroundStyle(tokens.tertiaryText)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 38)
            .background(workspaceRowBackground(focusStyle: focusStyle, tokens: tokens))
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(focusStyle == .selected ? .isSelected : [])
        .accessibilityIdentifier("sidebar.sessions")
    }

    private func wideWorkspaceProjectRow(
        project: AgentProject,
        icon: WorkspaceProjectIconContent,
        focusStyle: WideSidebarPolicy.WorkspaceRowFocusStyle,
        signal: WideSidebarPolicy.WorkspaceSignal,
        sessionCount: Int,
        tokens: ThemeTokens,
        layout: WorkbenchLayout
    ) -> some View {
        Button {
            selectWideWorkspace(id: project.id, layout: layout)
        } label: {
            HStack(spacing: 10) {
                WorkspaceProjectIconTile(content: icon, size: 24, tokens: tokens)
                    .opacity(sessionStore.isWorkspaceUnavailable(project.id) ? 0.55 : 1)

                Text(project.name)
                    .font(themeStore.uiFont(size: 14.5, weight: focusStyle == .selected ? .semibold : .regular))
                    .foregroundStyle(workspaceRowTitleColor(focusStyle: focusStyle, tokens: tokens))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 6)

                switch signal {
                case .needsAttention:
                    wideSignalDot(color: Color(red: 1.0, green: 0.42, blue: 0.42))
                case .running:
                    wideSignalDot(color: Color(red: 0.37, green: 0.64, blue: 1.0))
                case .none:
                    if sessionCount > 0 {
                        Text("\(sessionCount)")
                            .font(themeStore.uiFont(size: 12, weight: .medium))
                            .foregroundStyle(tokens.tertiaryText)
                    }
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 38)
            .background(workspaceRowBackground(focusStyle: focusStyle, tokens: tokens))
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                startNewSessionInWideScope(source: nil, in: project)
            } label: {
                Label(L10n.text("ui.new_session_3da224c4"), systemImage: "plus.circle")
            }

            Button {
                wideGitInspectionTarget = WorkspaceGitInspectionTarget(project: project)
            } label: {
                Label(L10n.text("ui.git_changes"), systemImage: "doc.text.magnifyingglass")
            }

            Button {
                wideIconPickerTarget = project
            } label: {
                Label(L10n.text("ui.workspace_icon"), systemImage: "person.crop.square")
            }

            Divider()

            Button(role: .destructive) {
                wideRemoveWorkspaceTarget = project
            } label: {
                Label(L10n.text("ui.remove_directory"), systemImage: "xmark.circle")
            }
        }
        .accessibilityAddTraits(focusStyle == .selected ? .isSelected : [])
        .accessibilityIdentifier("sidebar.workspace.\(project.id)")
    }

    func openWideSidebarSession(_ id: SessionID, layout: WorkbenchLayout) {
        guard let session = sessionStore.openedWorkspaceSessionLibrarySessions.first(where: { $0.id == id }) else {
            return
        }
        let projectID = session.projectID
        if sessionStore.sidebarProjects.contains(where: { $0.id == projectID }) {
            wideSelectedWorkspaceID = projectID
            workspaceBrowseSelection.record(projectID)
        }
        let source: WorkbenchRootPage = activeWideSelectedProject == nil ? .sessions : .workspaces
        open(.session(id), source: source, layout: layout)
    }

    private func wideSidebarSessionRow(
        item: WideSidebarPolicy.SessionRowItem,
        isFocused: Bool,
        now: Date,
        tokens: ThemeTokens,
        layout: WorkbenchLayout
    ) -> some View {
        let session = item.session
        let isDuty = item.kind == .needYou || item.kind == .running
        let foregroundActivity = sessionStore.foregroundActivity(for: session.id)
        let displayStatus = session.displayStatus(foregroundActivity: foregroundActivity)
        let glyphState = SessionGeometricGlyphResolver.visualState(
            for: session,
            foregroundActivity: foregroundActivity,
            kind: item.kind
        )

        return Button {
            openWideSidebarSession(session.id, layout: layout)
        } label: {
            HStack(spacing: 9) {
                SessionGeometricGlyph(
                    sessionID: session.id,
                    state: glyphState,
                    size: 20,
                    showsStatusPip: item.kind == .needYou && SessionIndexRow.showsGeometricStatusPip(for: displayStatus),
                    pipCutoutColor: tokens.sidebarBackground
                )

                Text(SessionListPresentation.titleDisplayText(for: session))
                    .font(themeStore.uiFont(size: 13.5, weight: isFocused ? .semibold : (isDuty ? .medium : .regular)))
                    .foregroundStyle(isFocused ? tokens.primaryText : (isDuty ? tokens.primaryText.opacity(0.92) : tokens.secondaryText))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 6)

                wideSidebarSessionTrailing(item: item, now: now, tokens: tokens)
            }
            .padding(.leading, 11)
            .padding(.trailing, 9)
            .frame(height: 36)
            .background {
                if isFocused {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(tokens.selectionFill)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(tokens.primaryText.opacity(0.12), lineWidth: 1)
                        )
                        .overlay(alignment: .leading) {
                            Capsule()
                                .fill(tokens.primaryText)
                                .frame(width: 2.5)
                                .padding(.vertical, 8)
                                .padding(.leading, 3)
                        }
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .contextMenu {
            SessionActionMenuContent(
                session: session,
                hostScope: appStore.activeHostScope,
                presentation: $sessionActionPresentation
            )
        }
        .observeDesktopStatus(session.id)
        .accessibilityAddTraits(isFocused ? .isSelected : [])
        .accessibilityIdentifier("sidebar.session.\(session.id)")
    }

    @ViewBuilder
    private func wideSidebarSessionTrailing(
        item: WideSidebarPolicy.SessionRowItem,
        now: Date,
        tokens: ThemeTokens
    ) -> some View {
        switch item.kind {
        case .needYou:
            let status = item.session.displayStatus(
                foregroundActivity: sessionStore.foregroundActivity(for: item.session.id)
            )
            let pillSpec = SessionIndexRow.compactStatusPillSpec(for: item.session, status: status)
            if pillSpec.tone == .awaitingReplyIcon {
                SessionAwaitingReplyIcon(
                    size: 17,
                    strokeColor: tokens.secondaryText,
                    dotColor: tokens.warning
                )
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(pillSpec.accessibilityLabel)
            } else {
                let color = SessionGeometricGlyphResolver.strokeColor(
                    paletteIndex: 0,
                    state: .needsAttention,
                    colorScheme: colorScheme
                )
                Text(pillSpec.title)
                    .font(themeStore.uiFont(size: 10.5, weight: .semibold))
                    .foregroundStyle(color)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(color.opacity(0.15), in: Capsule())
                    .fixedSize()
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(pillSpec.accessibilityLabel)
            }
        case .running:
            let color = SessionGeometricGlyphResolver.strokeColor(
                paletteIndex: 0,
                state: .running,
                colorScheme: colorScheme
            )
            let status = item.session.displayStatus(
                foregroundActivity: sessionStore.foregroundActivity(for: item.session.id)
            )
            if status.systemImage == "desktopcomputer" {
                Image(systemName: "desktopcomputer")
                    .font(themeStore.uiFont(size: 12, weight: .medium))
                    .foregroundStyle(color)
                    .fixedSize()
                    .accessibilityLabel(status.title)
            } else {
                Text(L10n.text("ui.in_progress"))
                    .font(themeStore.uiFont(size: 10.5, weight: .semibold))
                    .foregroundStyle(color)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(color.opacity(0.15), in: Capsule())
                    .fixedSize()
                    .accessibilityLabel(L10n.text("ui.in_progress"))
            }
        case .justCompleted, .pinned, .recent:
            if let date = item.session.recencyAt ?? item.session.updatedAt ?? item.session.createdAt {
                Text(SessionListPresentation.timestampText(for: date, now: now))
                    .font(themeStore.uiFont(size: 11.5))
                    .foregroundStyle(tokens.tertiaryText)
                    .fixedSize()
            }
        }
    }

    private func workspaceRowTitleColor(
        focusStyle: WideSidebarPolicy.WorkspaceRowFocusStyle,
        tokens: ThemeTokens
    ) -> Color {
        switch focusStyle {
        case .selected: tokens.primaryText
        case .context: tokens.primaryText.opacity(0.84)
        case .inactive: tokens.secondaryText
        }
    }

    @ViewBuilder
    private func workspaceRowBackground(
        focusStyle: WideSidebarPolicy.WorkspaceRowFocusStyle,
        tokens: ThemeTokens
    ) -> some View {
        switch focusStyle {
        case .selected:
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(tokens.selectionFill)
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .stroke(tokens.primaryText.opacity(0.10), lineWidth: 1)
                )
        case .context:
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(tokens.primaryText.opacity(colorScheme == .dark ? 0.035 : 0.04))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .stroke(tokens.border.opacity(0.95), lineWidth: 1)
                )
        case .inactive:
            Color.clear
        }
    }

    private func wideSignalDot(color: Color) -> some View {
        Circle()
            .fill(color)
            .frame(width: 7, height: 7)
            .shadow(color: color.opacity(0.35), radius: 2.5)
            .accessibilityHidden(true)
    }

    /// 宽屏对话详情页顶栏返回面包屑（`‹` + `[项目图标] 项目名`），点击直回对应工作区列表。
    @ViewBuilder
    func wideSessionDetailBackBreadcrumb(
        session: AgentSession?,
        tokens: ThemeTokens,
        layout: WorkbenchLayout,
        onBack: (() -> Void)? = nil
    ) -> some View {
        let project = session.flatMap { current in
            sessionStore.sidebarProjects.first { $0.id == current.projectID }
        }
        let icon: WorkspaceProjectIconContent? = project.flatMap { proj in
            workspaceAppearanceStore.projectIconContents(
                profileID: appStore.activeHostScope.profileID,
                projectIDs: sessionStore.sidebarProjects.map(\.id)
            )[proj.id]
        }

        Button {
            if let onBack {
                onBack()
            } else if let project {
                selectWideWorkspace(id: project.id, layout: layout)
            } else {
                selectWideWorkspace(id: "all", layout: layout)
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.backward")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(tokens.secondaryText)
                if let project {
                    if let icon {
                        WorkspaceProjectIconTile(content: icon, size: 18, tokens: tokens)
                    }
                    Text(project.name)
                        .font(themeStore.uiFont(size: 13, weight: .medium))
                        .foregroundStyle(tokens.primaryText.opacity(0.88))
                        .lineLimit(1)
                } else {
                    Text(L10n.text("ui.workspace_runtime_all"))
                        .font(themeStore.uiFont(size: 13, weight: .medium))
                        .foregroundStyle(tokens.primaryText.opacity(0.88))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 11)
            .frame(height: 34)
            .fixedSize(horizontal: true, vertical: false)
            .background(
                Capsule(style: .continuous)
                    .fill(tokens.elevatedSurface.opacity(0.82))
            )
            .overlay(
                Capsule(style: .continuous)
                    .stroke(tokens.border.opacity(0.85), lineWidth: 1)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(project?.name ?? L10n.text("ui.workspace_runtime_all"))
        .accessibilityHint(L10n.text("ui.return_to_previous_level"))
        .accessibilityIdentifier("sessionDetail.workspaceBack")
    }
}
