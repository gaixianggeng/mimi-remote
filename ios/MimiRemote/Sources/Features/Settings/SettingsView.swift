import SwiftUI

/// 设置首页只使用这一套尺寸基线，避免 NavigationLink、Picker、Toggle 和自定义摘要
/// 各自决定行高与图标尺寸，导致真机滚动时出现不一致的视觉节奏。
enum SettingsLayoutMetrics {
    static let standardRowHeight: CGFloat = 52
    /// 设备 Tab 的电脑行（当前与其他电脑同一档）：名称 17pt 中粗 + 状态副标题，比普通行高一档。
    static let deviceRowHeight: CGFloat = 64
    static let accessibilityRowHeight: CGFloat = 76
    static let rowHorizontalInset: CGFloat = 16
    /// 图标槽与会话行的前导槽同宽（24）。24 而不是 20：18pt 的键盘、听诊器这类宽符号本身就接近 24pt 宽。
    static let iconSlot: CGFloat = 24
    /// 图标到文字的间距。设置行装进卡片后比会话行的 8pt 多留 4pt，图标列不再贴着文字（#615）；
    /// 卡片和平铺列表本来就是两种表面，切 Tab 时这 4pt 不会读成正文跳动。
    static let iconSpacing: CGFloat = 12
    static let symbolPointSize: CGFloat = 18
    static let sectionSpacing: CGFloat = 24
    /// 两张卡片之间没有标题时的距离。
    static let groupCardSpacing: CGFloat = 24
    /// 带标题的分组与上一张卡片之间的留白（上一张卡的底边到标题）。
    static let groupTitleSeparation: CGFloat = 26
    /// 标题到本组卡片的距离：比上方留白小得多，标题读作这张卡的名字。
    static let groupTitleBottomSpacing: CGFloat = 8
    /// 标题与右端附加内容（累计值、刷新）之间的最小距离。
    static let groupTitleAccessorySpacing: CGFloat = 8
    /// 页面第一组的标题离内容顶端的距离。
    static let groupTitleTopInset: CGFloat = 6
    /// 分组脚注离卡片底边的距离；脚注下方不再留白，由下一组标题上方的留白接上。
    static let groupFooterTopSpacing: CGFloat = 6
    /// 行尾标记（刷新、展开箭头）按系统导航箭头取：宽度、字号、到值文字的间距。
    static let trailingAccessoryWidth: CGFloat = 16
    static let trailingAccessoryPointSize: CGFloat = 14
    static let trailingAccessorySpacing: CGFloat = 8
}

enum TokenCountFormatter {
    static func string(_ value: Int64?, language: AppLanguage = .stored()) -> String {
        guard let value else { return "—" }
        let isChinese = language == .simplifiedChinese
            || (language == .system && Locale.preferredLanguages.first?.hasPrefix("zh") == true)
        if isChinese {
            if value >= 100_000_000 {
                return compact(Double(value) / 100_000_000)
                    + L10n.text(
                        "ui.compact_number_hundred_million_suffix",
                        language: .simplifiedChinese
                    )
            }
            if value >= 10_000 {
                return compact(Double(value) / 10_000)
                    + L10n.text(
                        "ui.compact_number_ten_thousand_suffix",
                        language: .simplifiedChinese
                    )
            }
            return decimal(value, locale: Locale(identifier: "zh-Hans"))
        }
        if value >= 1_000_000_000 {
            return compact(Double(value) / 1_000_000_000) + "B"
        }
        if value >= 1_000_000 {
            return compact(Double(value) / 1_000_000) + "M"
        }
        if value >= 1_000 {
            return compact(Double(value) / 1_000) + "K"
        }
        return decimal(value, locale: Locale(identifier: "en"))
    }

    private static func compact(_ value: Double) -> String {
        let rounded = (value * 10).rounded() / 10
        return rounded.rounded() == rounded
            ? String(Int(rounded))
            : String(format: "%.1f", rounded)
    }

    private static func decimal(_ value: Int64, locale: Locale) -> String {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 0
        return formatter.string(from: NSNumber(value: value)) ?? String(value)
    }
}

extension View {
    func settingsStandardListRow() -> some View {
        listRowInsets(
            EdgeInsets(
                top: 0,
                leading: SettingsLayoutMetrics.rowHorizontalInset,
                bottom: 0,
                trailing: SettingsLayoutMetrics.rowHorizontalInset
            )
        )
    }

}

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.themeSystemColorScheme) private var themeSystemColorScheme
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.workbenchBottomChromeClearance) private var bottomChromeClearance
    @Environment(\.workbenchHasCompactTabBar) private var hasCompactTabBar
    @Environment(\.workbenchHasBottomTabBar) private var hasBottomTabBar
    @EnvironmentObject private var appStore: AppStore
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore
    /// 只在托管入口可见时读取；测试与快照不注入它，入口也不会显示。
    @EnvironmentObject private var managedConnectionEntitlementStore: ManagedConnectionEntitlementStore

    let isInitialSetup: Bool
    var showsDoneButton = true
    var embedsNavigationStack = true
    var showsDeviceEntry = true
    var usesTranslucentSheetPresentation = false
    var onOpenDevices: (() -> Void)?

    @AppStorage("agentd.developerMode") private var developerModeEnabled = false
    @AppStorage(AppLanguage.preferenceKey) private var appLanguageRawValue = AppLanguage.system.rawValue
    @AppStorage(VoiceInputProvider.storageKey) private var voiceInputProviderRawValue = VoiceInputProvider.resolved(rawValue: nil).rawValue
    @AppStorage(WorkspaceSessionRuntimeChoice.preferenceKey) private var preferredRuntimeRawValue = WorkspaceSessionRuntimeChoice.codex.rawValue
    @AppStorage(WorkspaceSessionRuntimeChoice.enabledRuntimesPreferenceKey) private var enabledRuntimesRawValue = WorkspaceSessionRuntimeChoice.defaultEnabledRuntimesRawValue
    @AppStorage(ComposerPermissionMode.defaultStorageKey) private var defaultPermissionModeID = ComposerPermissionMode.defaultMode.rawValue
    @AppStorage(RunningTurnDelivery.defaultStorageKey) private var defaultRunningTurnDeliveryID = RunningTurnDelivery.fallbackDefault.rawValue
    @StateObject private var qrScannerPresentation: ConnectionQRCodeScannerPresentation
    @StateObject private var navigation: SettingsNavigationState
    @State private var didApplyDebugLaunchRoute = false

    init(
        isInitialSetup: Bool,
        showsDoneButton: Bool = true,
        embedsNavigationStack: Bool = true,
        showsDeviceEntry: Bool = true,
        usesTranslucentSheetPresentation: Bool = false,
        onOpenDevices: (() -> Void)? = nil,
        navigation: SettingsNavigationState? = nil,
        qrScannerPresentation: ConnectionQRCodeScannerPresentation? = nil,
        opensConnectionForRepair: Bool = false
    ) {
        self.isInitialSetup = isInitialSetup
        self.showsDoneButton = showsDoneButton
        self.embedsNavigationStack = embedsNavigationStack
        self.showsDeviceEntry = showsDeviceEntry
        self.usesTranslucentSheetPresentation = usesTranslucentSheetPresentation
        self.onOpenDevices = onOpenDevices
        let resolvedNavigation = navigation ?? SettingsNavigationState()
        if opensConnectionForRepair {
            // 工作台横幅的「重新配对」：直接落到设备页，并把一次性的扫码请求交给它消费。
            // 页面仍然由这一层自己的 presentation 呈现扫码 Cover，不跨层共享状态。
            resolvedNavigation.mePath = [.connection]
            resolvedNavigation.connectionDraft.pendingRepairRequest = true
        }
        _navigation = StateObject(wrappedValue: resolvedNavigation)
        _qrScannerPresentation = StateObject(wrappedValue: qrScannerPresentation ?? ConnectionQRCodeScannerPresentation())
    }


    var body: some View {
        let systemColorScheme = themeSystemColorScheme ?? colorScheme
        let resolvedColorScheme = themeStore.resolvedColorScheme(for: systemColorScheme)
        let tokens = themeStore.tokens(for: systemColorScheme)

        Group {
            if embedsNavigationStack {
                NavigationStack(path: $navigation.mePath) {
                    settingsContent(tokens: tokens, resolvedColorScheme: resolvedColorScheme)
                }
            } else {
                settingsContent(tokens: tokens, resolvedColorScheme: resolvedColorScheme)
            }
        }
        .environment(\.settingsUsesWorkbenchCanvas, !showsDoneButton)
        .environment(\.settingsSheetDismiss, (!isInitialSetup && showsDoneButton) ? { dismiss() } : nil)
        .onAppear(perform: applyDebugLaunchRouteIfNeeded)
    }

    private var hidesTopTabBar: Bool {
        !showsDoneButton && hasCompactTabBar && !hasBottomTabBar
    }

    @ViewBuilder
    private func settingsContent(tokens: ThemeTokens, resolvedColorScheme: ColorScheme) -> some View {
        // 顶层“我的”与会话、工作区共用画布；独立设置 sheet 继续保留主题背景。
        let canvasBackground = showsDoneButton ? tokens.background : tokens.workbenchCanvasBackground

        Group {
            if isInitialSetup {
                ConnectionSettingsView(qrScannerPresentation: qrScannerPresentation, navigation: navigation)
            } else if usesTranslucentSheetPresentation {
                translucentSettingsRoot(tokens: tokens)
                    .frame(maxWidth: 920)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .containerBackground(.clear, for: .navigation)
                    .navigationTitle(L10n.text("ui.me"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar(.hidden, for: .navigationBar)
            } else {
                settingsForm(tokens: tokens, canvasBackground: canvasBackground)
                    .frame(maxWidth: 920)
                    .frame(maxWidth: .infinity)
                    .background(canvasBackground.ignoresSafeArea())
                    // 与「设备」页同一种居中小标题：Tab 标签虽已写着「我的」，页面顶部空着时
                    // 两个相邻 Tab 一个有标题一个没有，读起来不是一套写法（#575）。
                    // 独立设置 sheet 带「完成」按钮，标题写「设置」。
                    .navigationTitle(L10n.text(showsDoneButton ? "ui.settings" : "ui.me"))
                    .navigationBarTitleDisplayMode(.inline)
            }
        }
        .toolbar(hidesTopTabBar ? .hidden : .automatic, for: .tabBar)
        .environmentObject(qrScannerPresentation)
        .navigationDestination(for: SettingsDestination.self) { destination in
            SettingsDestinationView(navigation: navigation, qrScannerPresentation: qrScannerPresentation, destination: destination)
                .toolbar(usesTranslucentSheetPresentation ? .visible : .automatic, for: .navigationBar)
        }
        .toolbar {
            if !isInitialSetup && showsDoneButton && !usesTranslucentSheetPresentation {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.text("ui.complete")) {
                        dismiss()
                    }
                    .accessibilityLabel(L10n.text("ui.close_settings"))
                    .accessibilityIdentifier("settings.close")
                }
            }
        }
        .tint(tokens.accent)
        // 设置页既可作为 sheet 自持 NavigationStack，也可嵌入紧凑 Tab 的 NavigationStack。
        .preferredColorScheme(resolvedColorScheme)
        .environment(\.colorScheme, resolvedColorScheme)
    }

    private func applyDebugLaunchRouteIfNeeded() {
#if DEBUG
        guard !didApplyDebugLaunchRoute else { return }
        didApplyDebugLaunchRoute = true

        // App Store 截图需要直接到达 Mac 连接页，避免依赖屏幕尺寸与滚动位置做自动点击。
        // 仅 Debug 构建读取该参数，Release 与普通设置导航保持不变。
        if ProcessInfo.processInfo.arguments.contains("--debug-open-mac-connection") {
            openDevices()
        } else if ProcessInfo.processInfo.arguments.contains("--debug-open-community"),
                  CommunityContact.bundled != nil {
            navigation.mePath.append(.community)
        }
#endif
    }

    private func settingsForm(tokens: ThemeTokens, canvasBackground: Color) -> some View {
        let codexUsage = sessionStore.accountCodexUsageWindowsDisplay
        let claudeUsage = sessionStore.accountClaudeUsageWindowsDisplay
        let agyUsage = sessionStore.accountAgyUsageWindowsDisplay
        let includesCodex = sessionStore.hasCodexUsageChannel
        let isRefreshingQuota = (
                includesCodex && sessionStore.isRefreshingUsage(runtimeProvider: "codex")
            )
            || (
                sessionStore.hasClaudeRuntimeChannel
                    && sessionStore.isRefreshingUsage(runtimeProvider: "claude")
            )
            || (
                sessionStore.hasAgyRuntimeChannel
                    && sessionStore.isRefreshingUsage(runtimeProvider: "agy")
            )

        let hasCommunityContact = CommunityContact.bundled != nil

        return Form {
            if showsDeviceEntry {
                Section {
                    if appStore.hasNoConfiguredHost {
                        NavigationLink(value: SettingsDestination.connection) {
                            SettingsValueLabel(
                                title: L10n.text("ui.connect_computer"),
                                value: L10n.text("ui.not_connected"),
                                systemImage: "desktopcomputer",
                                iconTint: tokens.warning
                            )
                        }
                        .settingsStandardListRow()
                        .accessibilityIdentifier("settings.deviceCard.unpaired")
                    } else {
                        Button {
                            openDevices()
                        } label: {
                            SettingsConnectionCard(
                                deviceName: settingsDeviceCardName,
                                status: compactConnectionStatusText,
                                savedDeviceCount: max(appStore.connectionProfiles.count, 1),
                                statusTint: connectionStatusTone(tokens: tokens),
                                warningText: connectionWarningText,
                                hostPlatform: HostSwitcherMenu.iconKind(for: appStore.activeConnectionProfile)
                            )
                        }
                        .buttonStyle(.plain)
                        .listRowInsets(EdgeInsets())
                        .accessibilityIdentifier("settings.deviceCard")
                    }
                } header: {
                    SettingsGroupHeader(title: L10n.text("ui.devices"), showsDivider: false)
                }
                .settingsGroupRowStyle()
            }

            ForEach(SettingsMeSection.orderedSections, id: \.self) { section in
                switch section {
                case .remainingQuota:
                    Section {
                        AccountTokenUsageCard(
                            codexDisplay: codexUsage,
                            claudeDisplay: claudeUsage,
                            includesCodex: includesCodex,
                            includesClaude: sessionStore.hasClaudeRuntimeChannel,
                            agyDisplay: agyUsage,
                            includesAgy: sessionStore.hasAgyRuntimeChannel,
                            isRefreshing: isRefreshingQuota,
                            onRefresh: refreshAccountUsage
                        )
                        // 卡片底由分组给出（settingsGroupRowStyle），与其它设置卡同一底色和圆角。
                        .listRowInsets(EdgeInsets())
                        .accessibilityIdentifier("settings.tokenUsage")
                    } header: {
                        SettingsGroupHeader(title: L10n.text(section.titleKey), showsDivider: showsDeviceEntry) {
                            HStack(alignment: .center, spacing: SettingsLayoutMetrics.groupTitleAccessorySpacing) {
                                if let computerName = quotaComputerDisplayName {
                                    Text(computerName)
                                        .settingsCaptionStyle()
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                        .accessibilityIdentifier("settings.tokenUsage.computerName")
                                }
                                AccountUsageRefreshButton(
                                    isRefreshing: isRefreshingQuota,
                                    onRefresh: refreshAccountUsage
                                )
                                .layoutPriority(1)
                            }
                        }
                    }
                    .settingsGroupRowStyle()

                case .sessionPreferences:
                    Section {
                        ForEach(SettingsMeSection.items(in: section, hasCommunityContact: hasCommunityContact), id: \.self) { item in
                            meItemRow(item)
                        }
                    } header: {
                        SettingsGroupHeader(title: L10n.text(section.titleKey))
                    } footer: {
                        Text(L10n.text("ui.session_preferences_footer"))
                            .settingsSectionFooterStyle()
                            .accessibilityIdentifier("settings.sessionPreferences.footer")
                    }
                    .settingsGroupRowStyle()

                case .appPreferences, .more:
                    Section {
                        ForEach(SettingsMeSection.items(in: section, hasCommunityContact: hasCommunityContact), id: \.self) { item in
                            meItemRow(item)
                        }
                    } header: {
                        SettingsGroupHeader(title: L10n.text(section.titleKey))
                    }
                    .settingsGroupRowStyle()
                }
            }
        }
        // 与 themedSettingsForm 同一套：画布自绘、标题不转大写；每个分组接
        // settingsGroupRowStyle()，和「设备」及各设置详情页一样每组一张卡片。
        // 行样式只能挂在 Section 上：listRowBackground 放到 Form 外层不会下发到行。
        .dividedSettingsList()
        .textCase(nil)
        .scrollContentBackground(.hidden)
        .background(canvasBackground.ignoresSafeArea())
        // 紧凑 Tab 下允许内容经过玻璃栏，但最后一组必须能完整滚到栏上方。
        .contentMargins(
            .bottom,
            hasCompactTabBar ? bottomChromeClearance : WorkbenchPageLayout.regularPadding,
            for: .scrollContent
        )
        .task(id: settingsRefreshTaskID) {
            await refreshSettingsOnAppear()
        }
    }

    private var settingsRefreshTaskID: String {
        "\(appStore.activeHostScope.profileID)|\(appStore.activeHostScope.generation)|\(appStore.hasNoConfiguredHost)"
    }

    private func refreshSettingsOnAppear() async {
        // 设置页也作为失败后的自然重试入口；成功态会直接复用，不产生重复请求。
        guard !appStore.requiresRePairing, !appStore.hasNoConfiguredHost else {
            return
        }
        let preflightSucceeded = await appStore.preflightConnection()
        let hasConnectedStatus: Bool
        if case .connected = appStore.connectionStatus {
            hasConnectedStatus = true
        } else {
            hasConnectedStatus = false
        }
        guard (preflightSucceeded || hasConnectedStatus), appStore.isConfigured else {
            return
        }
        // 完整连接测速可能持续数秒。账号概览与它并行刷新，Token 活动才能及时命中
        // agentd 的最近快照，不再长时间停留在“刷新后显示”的 idle 状态。
        async let connectionTest: Bool = appStore.testConnectionOnFirstSettingsAppearanceIfNeeded()
        async let accountOverview: Void = sessionStore.refreshSettingsAccountOverview()
        _ = await (connectionTest, accountOverview)
        let hasNotLoadedInitialData = sessionStore.projects.isEmpty
            && sessionStore.statusMessage == nil
        guard sessionStore.errorMessage != nil || hasNotLoadedInitialData else {
            return
        }
        // 45 秒首配超时后凭据已经安全落盘；用户打开设置即用健康连接做一次短恢复，
        // 不要求重新扫码，也不在已有首屏数据的正常连接上额外刷新。
        _ = await sessionStore.refreshAfterConnectionCommit(maxWait: 10)
    }

    private func translucentSettingsRoot(tokens: ThemeTokens) -> some View {
        let codexUsage = sessionStore.accountCodexUsageWindowsDisplay
        let claudeUsage = sessionStore.accountClaudeUsageWindowsDisplay
        let agyUsage = sessionStore.accountAgyUsageWindowsDisplay
        let includesCodex = sessionStore.hasCodexUsageChannel
        let isRefreshingQuota = (
                includesCodex && sessionStore.isRefreshingUsage(runtimeProvider: "codex")
            )
            || (
                sessionStore.hasClaudeRuntimeChannel
                    && sessionStore.isRefreshingUsage(runtimeProvider: "claude")
            )
            || (
                sessionStore.hasAgyRuntimeChannel
                    && sessionStore.isRefreshingUsage(runtimeProvider: "agy")
            )
        let hasCommunityContact = CommunityContact.bundled != nil
        let badge = CompactMeHeroBadgeState.resolve(
            connectionStatus: appStore.connectionStatus,
            isEstablishingConnection: sessionStore.isEstablishingConnection,
            isNetworkUnavailable: sessionStore.isNetworkUnavailable,
            terminationTitle: (appStore.connectionTermination ?? sessionStore.connectionTermination)?.title,
            requiresRePairing: appStore.requiresRePairing,
            routeTitle: appStore.activeConnectionProfile?.connectionRoute.title
        )
        let sections = SettingsMeSection.orderedSections.filter { $0 != .remainingQuota }

        return VStack(spacing: 0) {
            CompactMeSheetHeaderBar(onClose: { dismiss() })

            ScrollView {
                VStack(alignment: .leading, spacing: CompactMeSheetSurfaceStyle.sectionSpacing) {
                    CompactMeHeroCard(
                        isUnpaired: appStore.hasNoConfiguredHost,
                        deviceName: settingsDeviceCardName,
                        statusText: compactConnectionStatusText,
                        savedDeviceCount: max(appStore.connectionProfiles.count, 1),
                        statusTint: connectionStatusTone(tokens: tokens),
                        badge: badge,
                        warningText: connectionWarningText,
                        hostPlatform: HostSwitcherMenu.iconKind(for: appStore.activeConnectionProfile),
                        codexDisplay: codexUsage,
                        claudeDisplay: claudeUsage,
                        includesCodex: includesCodex,
                        includesClaude: sessionStore.hasClaudeRuntimeChannel,
                        agyDisplay: agyUsage,
                        includesAgy: sessionStore.hasAgyRuntimeChannel,
                        isRefreshingQuota: isRefreshingQuota,
                        onOpenDevices: openDevices,
                        onRefreshQuota: refreshAccountUsage
                    )

                    ForEach(sections, id: \.self) { section in
                        translucentMeSection(
                            section,
                            hasCommunityContact: hasCommunityContact,
                            tokens: tokens
                        )
                    }
                }
                .padding(.horizontal, CompactMeSheetSurfaceStyle.horizontalInset)
                .padding(.top, 2)
                .padding(.bottom, 28)
            }
            .scrollIndicators(.hidden)
        }
        .task(id: settingsRefreshTaskID) {
            await refreshSettingsOnAppear()
        }
    }

    private func translucentMeSection(
        _ section: SettingsMeSection,
        hasCommunityContact: Bool,
        tokens: ThemeTokens
    ) -> some View {
        let items = SettingsMeSection.items(in: section, hasCommunityContact: hasCommunityContact)

        return VStack(alignment: .leading, spacing: CompactMeSheetSurfaceStyle.groupTitleBottomSpacing) {
            Text(L10n.text(section.titleKey))
                .font(themeStore.uiFont(size: 12, weight: .semibold))
                .foregroundStyle(tokens.secondaryText)
                .padding(.leading, 6)

            VStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element) { index, item in
                    if index > 0 {
                        Rectangle()
                            .fill(CompactMeSheetSurfaceStyle.dividerColor(colorScheme: colorScheme))
                            .frame(height: pixelLength)
                            .padding(
                                .leading,
                                SettingsLayoutMetrics.rowHorizontalInset
                                    + SettingsLayoutMetrics.iconSlot
                                    + SettingsLayoutMetrics.iconSpacing
                            )
                    }
                    translucentMeItemRow(item, tokens: tokens)
                }
            }
            .compactMeGlassCard(cornerRadius: CompactMeSheetSurfaceStyle.groupCornerRadius)

            if section == .sessionPreferences {
                Text(L10n.text("ui.session_preferences_footer"))
                    .font(themeStore.uiFont(.footnote))
                    .foregroundStyle(tokens.tertiaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 6)
                    .padding(.top, 2)
                    .accessibilityIdentifier("settings.sessionPreferences.footer")
            }
        }
    }

    @ViewBuilder
    private func translucentMeItemRow(_ item: SettingsMeItem, tokens: ThemeTokens) -> some View {
        switch item {
        case .quota:
            EmptyView()
        case .defaultModels:
            translucentNavigationRow(
                destination: .defaultModels,
                title: L10n.text("ui.assistants_and_default_models"),
                value: preferredRuntimeSummary,
                systemImage: "cpu",
                tokens: tokens,
                identifier: "settings.defaultModels"
            )
        case .defaultPermissions:
            translucentNavigationRow(
                destination: .defaultPermissions,
                title: L10n.text("ui.default_permissions"),
                value: ComposerPermissionMode.stored(defaultPermissionModeID).title,
                systemImage: "lock.shield",
                tokens: tokens,
                identifier: "settings.defaultPermissions"
            )
        case .defaultSendMethod:
            SettingsChoiceRow(
                title: L10n.text("ui.send_while_running"),
                systemImage: "paperplane",
                options: RunningTurnDelivery.allCases,
                selection: Binding(
                    get: { RunningTurnDelivery.stored(defaultRunningTurnDeliveryID) },
                    set: { defaultRunningTurnDeliveryID = $0.rawValue }
                )
            )
            .padding(.horizontal, SettingsLayoutMetrics.rowHorizontalInset)
            .accessibilityHint(RunningTurnDelivery.stored(defaultRunningTurnDeliveryID).detail)
            .accessibilityIdentifier("settings.defaultSendMethod")
        case .appearance:
            translucentNavigationRow(
                destination: .appearance,
                title: L10n.text("ui.personalization"),
                value: themeStore.mode.title,
                systemImage: "circle.lefthalf.filled",
                symbolPointSize: 16,
                tokens: tokens,
                identifier: "settings.appearance"
            )
        case .language:
            translucentNavigationRow(
                destination: .language,
                title: L10n.text("ui.language_and_voice"),
                value: languageSettingsSummary,
                systemImage: "globe",
                tokens: tokens,
                identifier: "settings.language"
            )
        case .diagnostics:
            translucentNavigationRow(
                destination: .diagnostics,
                title: L10n.text("ui.diagnosis_and_support"),
                systemImage: "stethoscope",
                tokens: tokens,
                identifier: "settings.diagnostics"
            )
        case .advanced:
            translucentNavigationRow(
                destination: .advanced,
                title: L10n.text("ui.advanced_and_development"),
                systemImage: "hammer",
                tokens: tokens,
                identifier: "settings.advancedDevelopment"
            )
        case .about:
            translucentNavigationRow(
                destination: .about,
                title: L10n.text("ui.about_and_legal"),
                systemImage: "info.circle",
                tokens: tokens,
                identifier: "settings.aboutLegal"
            )
        case .community:
            translucentNavigationRow(
                destination: .community,
                title: L10n.text("ui.join_user_group"),
                systemImage: "person.2",
                tokens: tokens,
                identifier: "settings.community"
            )
        }
    }

    private func translucentNavigationRow(
        destination: SettingsDestination,
        title: String,
        value: String? = nil,
        systemImage: String,
        symbolPointSize: CGFloat = SettingsLayoutMetrics.symbolPointSize,
        tokens: ThemeTokens,
        identifier: String
    ) -> some View {
        NavigationLink(value: destination) {
            HStack(spacing: 8) {
                SettingsValueLabel(
                    title: title,
                    value: value,
                    systemImage: systemImage,
                    symbolPointSize: symbolPointSize
                )

                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(tokens.tertiaryText)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, SettingsLayoutMetrics.rowHorizontalInset)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }

    @ViewBuilder
    private func meItemRow(_ item: SettingsMeItem) -> some View {
        switch item {
        case .quota:
            EmptyView()
        case .defaultModels:
            NavigationLink(value: SettingsDestination.defaultModels) {
                SettingsValueLabel(
                    title: L10n.text("ui.assistants_and_default_models"),
                    value: preferredRuntimeSummary,
                    systemImage: "cpu"
                )
            }
            .settingsStandardListRow()
            .accessibilityIdentifier("settings.defaultModels")
        case .defaultPermissions:
            // 四个模式各自有 detail，而且是安全相关的选择：值得整页逐条读完再选。
            NavigationLink(value: SettingsDestination.defaultPermissions) {
                SettingsValueLabel(
                    title: L10n.text("ui.default_permissions"),
                    value: ComposerPermissionMode.stored(defaultPermissionModeID).title,
                    systemImage: "lock.shield"
                )
            }
            .settingsStandardListRow()
            .accessibilityIdentifier("settings.defaultPermissions")
        case .defaultSendMethod:
            // 只有排队和引导两个选项，而且是运行中每天都会碰的行为：
            // 就地切换比推一整页合适；含义解释统一放到分组 footer，行内保持单行轻胶囊（#538）。
            SettingsChoiceRow(
                title: L10n.text("ui.send_while_running"),
                systemImage: "paperplane",
                options: RunningTurnDelivery.allCases,
                selection: Binding(
                    get: { RunningTurnDelivery.stored(defaultRunningTurnDeliveryID) },
                    set: { defaultRunningTurnDeliveryID = $0.rawValue }
                )
            )
            .settingsRow()
            .accessibilityHint(RunningTurnDelivery.stored(defaultRunningTurnDeliveryID).detail)
            .accessibilityIdentifier("settings.defaultSendMethod")
        case .appearance:
            NavigationLink(value: SettingsDestination.appearance) {
                SettingsValueLabel(
                    title: L10n.text("ui.personalization"),
                    value: themeStore.mode.title,
                    systemImage: "circle.lefthalf.filled",
                    symbolPointSize: 16
                )
            }
            .settingsStandardListRow()
            .accessibilityIdentifier("settings.appearance")
        case .language:
            NavigationLink(value: SettingsDestination.language) {
                SettingsValueLabel(
                    title: L10n.text("ui.language_and_voice"),
                    value: languageSettingsSummary,
                    systemImage: "globe"
                )
            }
            .settingsStandardListRow()
            .accessibilityIdentifier("settings.language")
        case .diagnostics:
            NavigationLink(value: SettingsDestination.diagnostics) {
                SettingsValueLabel(
                    title: L10n.text("ui.diagnosis_and_support"),
                    systemImage: "stethoscope"
                )
            }
            .settingsStandardListRow()
            .accessibilityIdentifier("settings.diagnostics")
        case .advanced:
            NavigationLink(value: SettingsDestination.advanced) {
                SettingsValueLabel(
                    title: L10n.text("ui.advanced_and_development"),
                    systemImage: "hammer"
                )
            }
            .settingsStandardListRow()
            .accessibilityIdentifier("settings.advancedDevelopment")
        case .about:
            NavigationLink(value: SettingsDestination.about) {
                SettingsValueLabel(
                    title: L10n.text("ui.about_and_legal"),
                    systemImage: "info.circle"
                )
            }
            .settingsStandardListRow()
            .accessibilityIdentifier("settings.aboutLegal")
        case .community:
            NavigationLink(value: SettingsDestination.community) {
                SettingsValueLabel(
                    title: L10n.text("ui.join_user_group"),
                    systemImage: "person.2"
                )
            }
            .settingsStandardListRow()
            .accessibilityIdentifier("settings.community")
        }
    }

    private func refreshAccountUsage() async {
        async let codexQuota: Void = sessionStore.isCodexRuntimeChannelAvailable
            ? sessionStore.refreshCodexUsage()
            : ()
        async let claudeQuota: Void = sessionStore.hasClaudeRuntimeChannel
            ? sessionStore.refreshClaudeUsage()
            : ()
        async let agyQuota: Void = sessionStore.hasAgyRuntimeChannel
            ? sessionStore.refreshAgyUsage()
            : ()
        _ = await (codexQuota, claudeQuota, agyQuota)
    }

    private var settingsDeviceCardName: String {
        let trimmed = appStore.activeConnectionProfile?.displayName.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? L10n.text("ui.current_mac") : trimmed
    }

    private var compactConnectionStatusText: String {
        if let termination = appStore.connectionTermination ?? sessionStore.connectionTermination {
            return termination.title
        }
        if sessionStore.isNetworkUnavailable {
            return L10n.text("ui.network_is_unavailable")
        }
        if sessionStore.isEstablishingConnection {
            return L10n.text("ui.connecting")
        }
        switch appStore.connectionStatus {
        case .connected:
            return L10n.text("ui.connected")
        case .failed:
            return L10n.text("ui.connection_interrupted")
        case .testing:
            return L10n.text("ui.connecting")
        case .idle:
            return appStore.connectionStatus.title
        }
    }

    private var connectionWarningText: String? {
        if let termination = appStore.connectionTermination ?? sessionStore.connectionTermination {
            return termination.message
        }
        if sessionStore.isNetworkUnavailable {
            return L10n.text("ui.the_network_is_unavailable_and_synchronization_has_been")
        }
        if !sessionStore.isEstablishingConnection,
           case .failed(let message) = appStore.connectionStatus {
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? L10n.text("ui.connection_failed") : trimmed
        }
        return nil
    }

    private func connectionStatusTone(tokens: ThemeTokens) -> Color {
        if appStore.connectionTermination != nil
            || sessionStore.connectionTermination != nil
            || sessionStore.isNetworkUnavailable {
            return tokens.warning
        }
        if sessionStore.isEstablishingConnection {
            return tokens.warning
        }
        switch appStore.connectionStatus {
        case .connected:
            return tokens.success
        case .testing:
            return tokens.accent
        case .failed:
            return tokens.warning
        case .idle:
            return tokens.secondaryText
        }
    }

    /// 「剩余额度」分组标题右侧仅在已配置且有当前电脑名时外显电脑名称，避免未配置时出现占位词。
    static func quotaHeaderComputerName(
        isConfigured: Bool,
        currentProfileDisplayName: String?
    ) -> String? {
        guard isConfigured else { return nil }
        let trimmed = currentProfileDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private var quotaComputerDisplayName: String? {
        Self.quotaHeaderComputerName(
            isConfigured: appStore.isConfigured,
            currentProfileDisplayName: appStore.connectionProfileSettingsModel.current?.profile.displayName
        )
    }

    private var preferredRuntimeSummary: String {
        WorkspaceSessionRuntimeChoice.resolvedPreferred(
            preferredRawValue: preferredRuntimeRawValue,
            enabledRawValue: enabledRuntimesRawValue
        ).choiceTitle
    }

    private var appLanguageSelection: Binding<AppLanguage> {
        Binding(
            get: { AppLanguage(rawValue: appLanguageRawValue) ?? .system },
            set: { appLanguageRawValue = $0.rawValue }
        )
    }

    private var voiceInputProviderSelection: Binding<VoiceInputProvider> {
        Binding(
            get: {
                VoiceInputProvider.resolved(rawValue: voiceInputProviderRawValue)
            },
            set: { voiceInputProviderRawValue = $0.rawValue }
        )
    }

    private var languageSettingsSummary: String {
        L10n.format(
            "ui.language_settings_summary",
            appLanguageSelection.wrappedValue.displayName,
            voiceInputProviderSelection.wrappedValue.title
        )
    }

    private func openDevices() {
        if let onOpenDevices {
            onOpenDevices()
        } else {
            navigation.push(.connection, usesDevicePath: false)
        }
    }

}

/// 「我的」页分组与条目归属单一事实源：视图渲染与单元测试共用，避免信息架构重构后发生漂移。
enum SettingsMeItem: Hashable {
    case quota
    case defaultModels
    case defaultPermissions
    case defaultSendMethod
    case appearance
    case language
    case diagnostics
    case advanced
    case about
    case community
}

enum SettingsMeSection: Hashable {
    case remainingQuota
    case sessionPreferences
    case appPreferences
    case more

    static let orderedSections: [Self] = [
        .remainingQuota,
        .sessionPreferences,
        .appPreferences,
        .more,
    ]

    var titleKey: String {
        switch self {
        case .remainingQuota:
            return "ui.remaining_quota"
        case .sessionPreferences:
            return "ui.session_preferences"
        case .appPreferences:
            return "ui.app_preferences"
        case .more:
            return "ui.more"
        }
    }

    static func items(in section: Self, hasCommunityContact: Bool) -> [SettingsMeItem] {
        switch section {
        case .remainingQuota:
            return [.quota]
        case .sessionPreferences:
            return [.defaultModels, .defaultPermissions, .defaultSendMethod]
        case .appPreferences:
            return [.appearance, .language]
        case .more:
            var result: [SettingsMeItem] = [.diagnostics, .advanced, .about]
            if hasCommunityContact {
                result.append(.community)
            }
            return result
        }
    }
}

/// 设置行：图标、标题，行尾可带一个值。
///
/// 值是普通次级文字（#615）。#575 在平铺页面上把值装进灰底胶囊，用小块点出「当前是什么」；
/// 分组装进卡片以后，卡片里再套灰胶囊就成了盒中盒，值退回与系统设置一致的灰字。
struct SettingsValueLabel: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @EnvironmentObject private var themeStore: ThemeStore

    let title: String
    var value: String? = nil
    let systemImage: String
    var valueTint: Color? = nil
    /// 动作行（点了就执行，不导航）用强调色标题区分于导航行，与列表里的按钮惯例一致。
    var titleTint: Color? = nil
    /// 单选的当前项把图标换成对勾并用强调色，其余行保持统一的图标色。
    var iconTint: Color? = nil
    var symbolPointSize: CGFloat = SettingsLayoutMetrics.symbolPointSize

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)

        HStack(
            alignment: dynamicTypeSize.isAccessibilitySize ? .firstTextBaseline : .center,
            spacing: SettingsLayoutMetrics.iconSpacing
        ) {
            Image(systemName: systemImage)
                .font(.system(size: symbolPointSize, weight: .regular))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(iconTint ?? tokens.settingsIconTint)
                .frame(
                    width: SettingsLayoutMetrics.iconSlot,
                    height: SettingsLayoutMetrics.iconSlot
                )
                .accessibilityHidden(true)

            if let value {
                let stacked = VStack(alignment: .leading, spacing: 4) {
                    titleText(tokens: tokens)
                    valueText(value, tokens: tokens)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if dynamicTypeSize.isAccessibilitySize {
                    stacked
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) {
                            titleText(tokens: tokens).fixedSize()
                            Spacer(minLength: 12)
                            valueText(value, tokens: tokens).fixedSize()
                        }
                        stacked
                    }
                }
            } else {
                titleText(tokens: tokens)
            }
        }
        // 单行仍由最小行高控制，多行标题和副标题都与分隔线保持间距。
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
        .contentShape(Rectangle())
        // 卡片内的分隔线从标题文字起画，图标列不被线切开。
        .alignmentGuide(.listRowSeparatorLeading) { _ in
            SettingsLayoutMetrics.iconSlot + SettingsLayoutMetrics.iconSpacing
        }
        .accessibilityElement(children: .combine)
    }

    private func titleText(tokens: ThemeTokens) -> some View {
        Text(title)
            .settingsTitleFont()
            .foregroundStyle(titleTint ?? tokens.primaryText)
            .fixedSize(horizontal: false, vertical: true)
            .layoutPriority(1)
    }

    private func valueText(_ value: String, tokens: ThemeTokens) -> some View {
        Text(value)
            .settingsDetailFont()
            .monospacedDigit()
            .foregroundStyle(valueTint ?? tokens.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var rowHeight: CGFloat {
        dynamicTypeSize.isAccessibilitySize
            ? SettingsLayoutMetrics.accessibilityRowHeight
            : SettingsLayoutMetrics.standardRowHeight
    }
}

struct AccountTokenUsageCard: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @EnvironmentObject private var themeStore: ThemeStore

    let codexDisplay: CodexUsageWindowsDisplay
    let claudeDisplay: CodexUsageWindowsDisplay
    var includesCodex: Bool = true
    let includesClaude: Bool
    var agyDisplay: CodexUsageWindowsDisplay = CodexUsageWindowsDisplay.make(
        rateLimit: nil,
        fallbackDisplayName: "Gemini"
    )
    var includesAgy: Bool = false
    let isRefreshing: Bool
    let onRefresh: () async -> Void

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let ringDiameter: CGFloat = horizontalSizeClass == .compact ? 84 : 96

        quotaPanel(tokens: tokens, ringDiameter: ringDiameter)
            // 卡片底由所在分组给出（#615）。左右与设置行同一条 16pt 边线；上下留同样的 16pt。
            .padding(.horizontal, SettingsLayoutMetrics.rowHorizontalInset)
            .padding(.vertical, SettingsLayoutMetrics.rowHorizontalInset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
    }

    private func quotaPanel(tokens: ThemeTokens, ringDiameter: CGFloat) -> some View {
        let items = usageItems
        return VStack(alignment: .leading) {
            if items.count == 1, let item = items.first {
                singleWindowBar(item: item, tokens: tokens)
            } else {
                let layout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
                    : AnyLayout(HStackLayout(alignment: .center, spacing: 20))
                layout {
                    // 各环对应独立额度。环心留空，百分比与各自的窗口一起显示和朗读。
                    CombinedUsageRingsGraphic(
                        items: items,
                        expectedRingCount: Self.ringCount(forItemCount: items.count),
                        diameter: dynamicTypeSize.isAccessibilitySize ? 92 : ringDiameter,
                        lineWidth: 6,
                        ringSpacing: 6
                    )
                    usageLegend(items: items, tokens: tokens)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.tokenUsage.quota")
    }

    static func ringCount(forItemCount itemCount: Int) -> Int {
        itemCount == 2 ? 2 : 3
    }

    /// 即使本地化时间恰巧显示为同一分钟，也不能把不同时刻的重置合并。
    private func sharedResetText(for items: [CombinedUsageItem]) -> String? {
        guard let first = items.first?.window, !first.resetText.isEmpty,
              items.dropFirst().allSatisfy({
                  $0.window.resetDate == first.resetDate && $0.window.resetText == first.resetText
              }) else { return nil }
        return first.resetText
    }

    @ViewBuilder
    private func usageLegend(items: [CombinedUsageItem], tokens: ThemeTokens) -> some View {
        if items.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                if includesCodex { Text(codexDisplay.creditText) }
                if includesClaude { Text(claudeDisplay.creditText) }
                if includesAgy { Text(agyDisplay.creditText) }
                if !includesCodex && !includesClaude && !includesAgy {
                    Text(L10n.text("ui.account_usage_has_not_been_obtained_yet"))
                }
            }
            .settingsCaptionStyle()
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            let sharedReset = sharedResetText(for: items)
            VStack(alignment: .leading, spacing: 10) {
                legendHeader(reset: sharedReset)
                ViewThatFits(in: .horizontal) {
                    if horizontalSizeClass == .regular && !dynamicTypeSize.isAccessibilitySize {
                        // 宽屏把窗口和值放在同一列，避免跨过整个详情栏找对应数字。
                        HStack(alignment: .top, spacing: 18) {
                            ForEach(items) { item in
                                legendItem(item, tokens: tokens, column: true, showsReset: sharedReset == nil)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: sharedReset == nil ? 10 : 7) {
                        ForEach(items) { item in
                            ViewThatFits(in: .horizontal) {
                                legendItem(item, tokens: tokens, column: false, showsReset: sharedReset == nil)
                                legendItem(item, tokens: tokens, column: true, showsReset: sharedReset == nil)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func legendHeader(reset: String?) -> some View {
        let heading = Text(L10n.text("ui.current_remaining"))
            .settingsSectionHeaderStyle()
        return ViewThatFits(in: .horizontal) {
            if let reset {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    heading
                    Spacer(minLength: 0)
                    resetLabel(reset)
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                heading
                if let reset { resetLabel(reset) }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func legendItem(
        _ item: CombinedUsageItem,
        tokens: ThemeTokens,
        column: Bool,
        showsReset: Bool
    ) -> some View {
        let layout = column
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 6))
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle()
                .fill(item.tint)
                .frame(width: 7, height: 7)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 2 }
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                layout {
                    windowName(item, tokens: tokens)
                    if !column { Spacer(minLength: 0) }
                    Text(item.window.remainingPercentText ?? "—")
                        .settingsTitleFont(weight: .semibold)
                        .monospacedDigit()
                        .foregroundStyle(item.window.remainingProgress == nil ? tokens.secondaryText : tokens.primaryText)
                        .fixedSize(horizontal: true, vertical: false)
                }
                if showsReset { resetLabel(item.window.resetText) }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.window.accessibilityName)
        .accessibilityValue(usageDescription(item))
    }

    private func windowName(_ item: CombinedUsageItem, tokens: ThemeTokens) -> some View {
        Text("\(item.providerName) · \(item.window.label)")
            .settingsDetailFont(weight: .medium)
            .foregroundStyle(tokens.primaryText)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func resetLabel(_ text: String) -> some View {
        Text(text)
            .settingsCaptionStyle()
            .monospacedDigit()
            .fixedSize(horizontal: false, vertical: true)
    }

    private func usageDescription(_ item: CombinedUsageItem) -> String {
        L10n.format("ui.usage_window_accessibility_value", item.window.remainingText, item.window.resetText)
    }

    private func singleWindowBar(item: CombinedUsageItem, tokens: ThemeTokens) -> some View {
        let name = windowName(item, tokens: tokens)
        let reset = resetLabel(item.window.resetText)
        let remaining = Text(item.window.remainingText)
            .settingsTitleFont(weight: .semibold)
            .monospacedDigit()
            .foregroundStyle(tokens.primaryText)
            .fixedSize(horizontal: false, vertical: true)

        return VStack(alignment: .leading, spacing: 9) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    name
                    reset
                    Spacer(minLength: 0)
                    remaining
                }

                VStack(alignment: .leading, spacing: 4) {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            name
                            Spacer(minLength: 0)
                            remaining
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            name
                            remaining
                        }
                    }
                    reset
                }
            }

            GeometryReader { proxy in
                let progress = item.window.remainingProgress ?? 0
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(tokens.tertiaryText.opacity(0.18))

                    Capsule()
                        .fill(item.tint)
                        .frame(width: max(proxy.size.width * progress, progress > 0 ? 6 : 0))
                        .animation(
                            reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 1),
                            value: progress
                        )
                }
            }
            .frame(height: 6)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.window.accessibilityName)
        .accessibilityValue(usageDescription(item))
    }

    /// 服务端的 primary/secondary 槽位并不稳定，因此按真实时长选择而不是写死槽位。
    private var usageItems: [CombinedUsageItem] {
        CombinedUsageItem.make(
            codexDisplay: codexDisplay,
            claudeDisplay: claudeDisplay,
            includesCodex: includesCodex,
            includesClaude: includesClaude,
            agyDisplay: agyDisplay,
            includesAgy: includesAgy,
            colorScheme: colorScheme
        )
    }
}

private struct AccountUsageRefreshButton: View {
    let isRefreshing: Bool
    let onRefresh: () async -> Void

    var body: some View {
        Button {
            Task { await onRefresh() }
        } label: {
            // 与设备页线路行的刷新标记同一个样子：不单独画一枚带底色和描边的圆钮。
            // 标记贴右，与下方各行的箭头落在同一列；44pt 命中区向左延伸（#563）。
            SettingsTrailingAccessory(
                systemImage: "arrow.clockwise",
                isBusy: isRefreshing,
                isDecorative: false
            )
            .frame(width: 44, height: 44, alignment: .trailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // 布局只占标记本身的宽度，多出的命中区向左压在标题行的空白上。
        // 高度同理不撑高标题行，「Token 使用量」才与设备页「当前电脑」落在同一高度，
        // 切 Tab 时第一组标题不上下跳。
        .padding(.leading, SettingsLayoutMetrics.trailingAccessoryWidth - 44)
        .padding(.vertical, -14)
        .disabled(isRefreshing)
        .accessibilityLabel(
            isRefreshing
                ? L10n.format("ui.refreshing_value_usage", "Token")
                : L10n.format("ui.refresh_value_usage", "Token")
        )
        .accessibilityIdentifier("settings.tokenUsage.refresh")
    }
}

/// Mac 连接是全局、持续、且会失败的状态，过去却被当成普通设置项埋在
/// 「更多」组里，断线提示还挂在整组的 footer——显示在「关于与法律」下面，
/// 离设备行隔了三行，等于用户最需要看到它的时候最看不到。
/// 这里把它提到首屏与 Token 卡片同级：正常时安静，异常时卡片自己变警示态。
struct SettingsConnectionCard: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @EnvironmentObject private var themeStore: ThemeStore

    let deviceName: String
    let status: String
    let savedDeviceCount: Int
    let statusTint: Color
    let warningText: String?
    var hostPlatform: HostPlatformIconKind? = nil

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let hasWarning = warningText != nil

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: SettingsLayoutMetrics.iconSpacing) {
                if let hostPlatform {
                    HostPlatformGlyph(kind: hostPlatform, size: 22)
                        .frame(
                            width: SettingsLayoutMetrics.iconSlot,
                            height: SettingsLayoutMetrics.iconSlot
                        )
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 20, weight: .regular))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(hasWarning ? tokens.warning : tokens.settingsIconTint)
                        .frame(width: SettingsLayoutMetrics.iconSlot)
                        .accessibilityHidden(true)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(deviceName)
                        .font(themeStore.uiFont(.body))
                        .foregroundStyle(tokens.primaryText)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)

                    HStack(spacing: 5) {
                        Circle()
                            .fill(statusTint)
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)

                        Text(detailText)
                            .font(themeStore.uiFont(.footnote))
                            .foregroundStyle(tokens.secondaryText)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                            .minimumScaleFactor(0.82)
                    }
                }

                Spacer(minLength: 8)

                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(tokens.tertiaryText)
                    .accessibilityHidden(true)
            }

            // 断线提示回到它描述的那张卡片里，不再是三行之外的分组 footer。
            if let warningText {
                Text(warningText)
                    .font(themeStore.uiFont(.footnote))
                    .foregroundStyle(tokens.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.connection.warning")
            }
        }
        // 卡片底由所在分组给出（#615）；断线时由卡内的警告文字说明，不再靠橙色描边。
        .padding(.horizontal, SettingsLayoutMetrics.rowHorizontalInset)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var detailText: String {
        let saved = L10n.plural("ui.saved_macs_count", count: savedDeviceCount)
        return "\(status) · \(saved)"
    }
}

struct DiagnosticsAndSupportSettingsView: View {
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var themeStore: ThemeStore

    let showsHistoryDiagnostics: Bool

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)

        Form {
            Section {
                NavigationLink(value: SettingsDestination.appDiagnostics) {
                    SettingsValueLabel(
                        title: L10n.text("ui.app_diagnostics"),
                        systemImage: "waveform.badge.magnifyingglass"
                    )
                }
                .settingsStandardListRow()
                .accessibilityIdentifier("settings.appDiagnostics")

                NavigationLink(value: SettingsDestination.doctor) {
                    SettingsValueLabel(
                        title: L10n.text("ui.diagnosis_and_support"),
                        systemImage: "stethoscope"
                    )
                }
                .settingsStandardListRow()
                .accessibilityIdentifier("settings.doctor")

                NavigationLink(value: SettingsDestination.support) {
                    SettingsValueLabel(
                        title: L10n.text("ui.support_and_contact"),
                        systemImage: "questionmark.circle"
                    )
                }
                .settingsStandardListRow()
                .accessibilityIdentifier("settings.support")
            } header: {
                SettingsGroupHeader(showsDivider: false)
            }
            .settingsGroupRowStyle()
        }
        .themedSettingsForm(tokens: tokens)
        .settingsDetailPage(tokens: tokens)
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle(L10n.text("ui.diagnosis_and_support"))
    }
}

struct AdvancedDevelopmentSettingsView: View {
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var themeStore: ThemeStore
    @Binding var developerModeEnabled: Bool

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)

        Form {
            Section {
                NavigationLink(value: SettingsDestination.capabilities) {
                    SettingsValueLabel(
                        title: L10n.text("ui.competency_checklist"),
                        systemImage: "wand.and.stars"
                    )
                }
                .settingsStandardListRow()
                .accessibilityIdentifier("settings.capabilities")

                Toggle(isOn: $developerModeEnabled) {
                    SettingsValueLabel(
                        title: L10n.text("ui.developer_mode"),
                        systemImage: "hammer"
                    )
                }
                .settingsStandardListRow()
                .accessibilityIdentifier("settings.developerMode")
            } header: {
                SettingsGroupHeader(showsDivider: false)
            } footer: {
                Text(
                    developerModeEnabled
                        ? L10n.text("ui.historical_diagnostics_may_display_the_local_machine_path")
                        : L10n.text("ui.turn_on_to_use_advanced_operating_options_and")
                )
                .settingsSectionFooterStyle()
            }
            .settingsGroupRowStyle()
            if developerModeEnabled {
                ConversationScrollDiagnosticsSection()
            }
        }
        .onChange(of: developerModeEnabled) { _, enabled in
            if !enabled { ConversationScrollDiagnostics.shared.stop() }
        }
        .themedSettingsForm(tokens: tokens)
        .settingsDetailPage(tokens: tokens)
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle(L10n.text("ui.advanced_and_development"))
    }
}

struct AboutAndLegalSettingsView: View {
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var themeStore: ThemeStore

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)

        Form {
            Section {
                // APP 备案号区别于官网备案号，保留完整后缀并链接官方查询入口。
                Link(destination: URL(string: "https://beian.miit.gov.cn/")!) {
                    SettingsValueLabel(
                        title: L10n.text("ui.app_filing_number"),
                        value: L10n.text("ui.app_filing_number_value"),
                        systemImage: "checkmark.shield"
                    )
                }
                .settingsStandardListRow()
                .accessibilityIdentifier("settings.appFiling")

                NavigationLink(value: SettingsDestination.privacyPolicy) {
                    SettingsValueLabel(
                        title: L10n.text("ui.privacy_policy"),
                        systemImage: "hand.raised"
                    )
                }
                .settingsStandardListRow()
                .accessibilityIdentifier("settings.privacyPolicy")

                NavigationLink(value: SettingsDestination.termsOfUse) {
                    SettingsValueLabel(
                        title: L10n.text("ui.terms_of_use"),
                        systemImage: "doc.text"
                    )
                }
                .settingsStandardListRow()
                .accessibilityIdentifier("settings.termsOfUse")

                NavigationLink(value: SettingsDestination.thirdPartyNotices) {
                    SettingsValueLabel(
                        title: L10n.text("ui.open_source_license"),
                        systemImage: "chevron.left.forwardslash.chevron.right"
                    )
                }
                .settingsStandardListRow()
                .accessibilityIdentifier("settings.openSourceLicense")
            } header: {
                SettingsGroupHeader(showsDivider: false)
            } footer: {
                Text(L10n.text("ui.legal_documents_are_included_in_the_app"))
                    .settingsSectionFooterStyle()
            }
            .settingsGroupRowStyle()
        }
        .themedSettingsForm(tokens: tokens)
        .settingsDetailPage(tokens: tokens)
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle(L10n.text("ui.about_and_legal"))
    }
}
