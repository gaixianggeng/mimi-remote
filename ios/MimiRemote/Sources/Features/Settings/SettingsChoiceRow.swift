import SwiftUI

/// 「我的」页里可选项设置的统一表达。
///
/// 过去语言、语音输入、默认权限三行都是系统 `Picker(.menu)`：改一个二选一要经过
/// 点开、看、点选项、关闭四步，而且每项只渲染 `Text(title)`，
/// `VoiceInputProvider.subtitle` 和 `ComposerPermissionMode.detail` 这些
/// app 里已经写好的说明在菜单里完全用不上——用户选「完全文件访问」时看不到它意味着什么。
protocol SettingsChoiceOption: Identifiable, Hashable {
    var choiceTitle: String { get }
    var choiceSubtitle: String? { get }
    var choiceSystemImage: String? { get }
}

extension SettingsChoiceOption {
    var choiceSubtitle: String? { nil }
    var choiceSystemImage: String? { nil }
}

extension AppLanguage: SettingsChoiceOption {
    var choiceTitle: String { displayName }
}

extension VoiceInputProvider: SettingsChoiceOption {
    var choiceTitle: String { title }
    var choiceSubtitle: String? { subtitle }
    var choiceSystemImage: String? {
        guard case .system(let name) = icon else { return nil }
        return name
    }
}

extension ComposerPermissionMode: SettingsChoiceOption {
    var choiceTitle: String { title }
    var choiceSubtitle: String? { detail }
    var choiceSystemImage: String? { systemImage }
}

/// 不提供 choiceSubtitle：「默认发送方式」那一行要和胶囊排在同一行，说明改由旁白读（#538）。
extension RunningTurnDelivery: SettingsChoiceOption {
    var choiceTitle: String { title }
    var choiceSystemImage: String? { systemImage }
}

extension ThemeMode: SettingsChoiceOption {
    var choiceTitle: String { title }
    /// 三种外观各自说明自己是什么；选中哪一个，行里就读得到它的含义。
    var choiceSubtitle: String? { subtitle }
}

extension ThemeUIFontPreset: SettingsChoiceOption {
    var choiceTitle: String { title }
}

extension ThemeCodeFontPreset: SettingsChoiceOption {
    var choiceTitle: String { title }
}

extension HostInstallationPlatform: SettingsChoiceOption {
    var choiceTitle: String { title }
}

extension WorkspaceSessionRuntimeChoice: SettingsChoiceOption {
    /// 设置页保留完整的 Claude Code 名称，三个选项逐一映射，避免 DeepSeek 退回 Codex。
    var choiceTitle: String {
        switch self {
        case .codex: L10n.text("ui.runtime_default")
        case .claude: L10n.text("ui.runtime_optional")
        case .agy: "Antigravity"
        case .deepseek: "DeepSeek"
        case .pi: "Pi"
        }
    }
}

extension CodexAppServerReasoningEffort: SettingsChoiceOption {
    /// 档位名称与输入框里的模型档位网格保持同一套写法，不在设置页另起一份翻译。
    var choiceTitle: String { ModelReasoningGridCatalog.effortTitle(self) }
}

enum SettingsChoiceMetrics {
    /// 胶囊的内边距。选项行要按它回退缩进，才能让选项文字和标题、说明左对齐。
    static let capsuleHorizontalPadding: CGFloat = 12
    /// 四个以上选项时收紧一档。密度只看选项个数，不看这一行碰巧有多长：
    /// 「推理强度」的 Codex 行最后一档是 Ultra、Claude 行是 Max，按实际宽度决定
    /// 会让同一页上两行一个横排一个竖排，读起来像两种控件。
    static let compactCapsuleHorizontalPadding: CGFloat = 8
    static let capsuleSpacing: CGFloat = 6
    static let compactCapsuleSpacing: CGFloat = 4
    static let compactThreshold = 4
}

/// 呈现方式按内容形态选，而不是按平台写死尺寸。
enum SettingsChoicePresentation {
    /// 选项少且短，不需要逐条对照说明：胶囊就地切换，零弹层。
    case inline
    /// 选项多，或每项都要读完说明才能选：推一整页，天然适配 Dynamic Type 与 iPad。
    case page
}

struct SettingsChoiceRow<Option: SettingsChoiceOption>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @EnvironmentObject private var themeStore: ThemeStore

    let title: String
    let systemImage: String
    let options: [Option]
    @Binding var selection: Option
    var presentation: SettingsChoicePresentation = .inline
    var optionTitle: (Option) -> String = { $0.choiceTitle }

    var body: some View {
        switch presentation {
        case .inline:
            inlineRow(tokens: themeStore.tokens(for: colorScheme))
        case .page:
            NavigationLink {
                SettingsOptionListView(
                    title: title,
                    options: options,
                    selection: $selection,
                    optionTitle: optionTitle
                )
            } label: {
                SettingsValueLabel(
                    title: title,
                    value: optionTitle(selection),
                    systemImage: systemImage
                )
            }
        }
    }

    private func inlineRow(tokens: ThemeTokens) -> some View {
        // 行数由可用宽度决定，不写死。语言这种短选项在多数宽度下一行就放得下；
        // 语音输入带说明，通常需要第二行给胶囊；「Medium/High/Extra High/Ultra」这种
        // 四个长选项在窄屏两行也摆不开，最后一档竖排，宁可高一点也不压扁文字。
        ViewThatFits(in: .horizontal) {
            if !dynamicTypeSize.isAccessibilitySize {
                HStack(alignment: .center, spacing: 12) {
                    titleCluster(tokens: tokens)
                    Spacer(minLength: 12)
                    optionCapsules(tokens: tokens, isStacked: false)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }

            stackedRow(tokens: tokens)
        }
        .padding(.vertical, 10)
        .frame(
            minHeight: dynamicTypeSize.isAccessibilitySize
                ? SettingsLayoutMetrics.accessibilityRowHeight
                : SettingsLayoutMetrics.standardRowHeight
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }

    /// 说明紧贴标题下方。长翻译和大字号沿同一文字起点换行。
    private func titleCluster(tokens: ThemeTokens) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: SettingsLayoutMetrics.iconSpacing) {
            Image(systemName: systemImage)
                .font(.system(size: SettingsLayoutMetrics.symbolPointSize, weight: .regular))
                .symbolRenderingMode(.hierarchical)
                // 图标统一用设置行的图标色，颜色只留给状态。四个偏好图标全用强调色时，
                // 颜色没有承载任何信息，只是噪音。
                .foregroundStyle(tokens.settingsIconTint)
                .frame(width: SettingsLayoutMetrics.iconSlot, alignment: .leading)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 4 }
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .settingsTitleFont()
                    .foregroundStyle(tokens.primaryText)
                if let subtitle = selection.choiceSubtitle {
                    Text(subtitle)
                        .settingsDetailFont()
                        .foregroundStyle(tokens.secondaryText)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// 标题一行、胶囊一行。
    private func stackedRow(tokens: ThemeTokens) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                titleCluster(tokens: tokens)
                Spacer(minLength: 8)
            }

            // 胶囊自带内边距，直接按 optionInset 缩进会让选项文字比标题右移同样的量。
            // 这里回退相同距离，让「文字对文字」对齐。
            capsuleStrip(tokens: tokens)
                .padding(.leading, optionInset - capsuleHorizontalPadding)
        }
    }

    /// 横排还是竖排只由胶囊自己的宽度决定。放在外层和标题一起量的话，
    /// 长一点的说明文字会把胶囊也一并挤成竖排——说明本来就该换行，不该改控件形态。
    @ViewBuilder
    private func capsuleStrip(tokens: ThemeTokens) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            optionCapsules(tokens: tokens, isStacked: true)
        } else {
            ViewThatFits(in: .horizontal) {
                optionCapsules(tokens: tokens, isStacked: false)
                optionCapsules(tokens: tokens, isStacked: true)
            }
        }
    }

    private var optionInset: CGFloat {
        SettingsLayoutMetrics.iconSlot + SettingsLayoutMetrics.iconSpacing
    }

    private var isCompactDensity: Bool {
        options.count >= SettingsChoiceMetrics.compactThreshold
    }

    private var capsuleHorizontalPadding: CGFloat {
        isCompactDensity
            ? SettingsChoiceMetrics.compactCapsuleHorizontalPadding
            : SettingsChoiceMetrics.capsuleHorizontalPadding
    }

    private var capsuleSpacing: CGFloat {
        isCompactDensity
            ? SettingsChoiceMetrics.compactCapsuleSpacing
            : SettingsChoiceMetrics.capsuleSpacing
    }

    @ViewBuilder
    private func optionCapsules(tokens: ThemeTokens, isStacked: Bool) -> some View {
        // 摆不开就竖排，胶囊各自占满宽度；不横向滚动、不裁切。
        if isStacked || dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: capsuleSpacing) {
                ForEach(options) { option in
                    capsule(for: option, tokens: tokens, fillsWidth: true)
                }
            }
        } else {
            HStack(spacing: capsuleSpacing) {
                ForEach(options) { option in
                    capsule(for: option, tokens: tokens, fillsWidth: false)
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func capsule(
        for option: Option,
        tokens: ThemeTokens,
        fillsWidth: Bool
    ) -> some View {
        let isSelected = option == selection

        return Button {
            guard !isSelected else { return }
            selection = option
        } label: {
            Text(optionTitle(option))
                .settingsDetailFont(weight: isSelected ? .semibold : .regular)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(isSelected ? tokens.accent : tokens.secondaryText)
                .padding(.horizontal, capsuleHorizontalPadding)
                .frame(maxWidth: fillsWidth ? .infinity : nil, alignment: .leading)
                .padding(.vertical, 6)
                .frame(minHeight: 32)
                // 未选中不画容器，和工作区页的筛选器保持同一套写法。
                .background(isSelected ? tokens.selectionFill : Color.clear, in: Capsule())
                // 视觉高度 32，触达高度补到 44。
                .frame(minHeight: 44)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(optionTitle(option))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}

/// 选项需要逐条说明时的整页选择器。push 在 iPhone 与 iPad 上表现一致，
/// 不必为 detent 高度、popover 箭头和窗口尺寸各写一套。
struct SettingsOptionListView<Option: SettingsChoiceOption>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @EnvironmentObject private var themeStore: ThemeStore

    let title: String
    let options: [Option]
    @Binding var selection: Option
    var optionTitle: (Option) -> String = { $0.choiceTitle }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)

        Form {
            Section {
                ForEach(options) { option in
                    Button {
                        selection = option
                    } label: {
                        optionRow(option, tokens: tokens)
                    }
                    .buttonStyle(.plain)
                    .settingsRow(option.choiceSubtitle == nil ? .standard : .descriptive)
                }
            } header: {
                SettingsGroupHeader(showsDivider: false)
            }
            .settingsGroupRowStyle()
        }
        .themedSettingsForm(tokens: tokens)
        .settingsDetailPage(tokens: tokens)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func optionRow(_ option: Option, tokens: ThemeTokens) -> some View {
        let isSelected = option == selection

        return HStack(alignment: .top, spacing: SettingsLayoutMetrics.iconSpacing) {
            if let systemImage = option.choiceSystemImage {
                Image(systemName: systemImage)
                    .font(.system(size: SettingsLayoutMetrics.symbolPointSize, weight: .regular))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(tokens.settingsIconTint)
                    .frame(
                        width: SettingsLayoutMetrics.iconSlot,
                        height: SettingsLayoutMetrics.iconSlot
                    )
                    .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(optionTitle(option))
                    .settingsTitleFont()
                    .foregroundStyle(tokens.primaryText)
                    .fixedSize(horizontal: false, vertical: true)

                if let subtitle = option.choiceSubtitle {
                    Text(subtitle)
                        .settingsDetailFont()
                        .foregroundStyle(tokens.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 8)

            Image(systemName: "checkmark")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tokens.accent)
                .opacity(isSelected ? 1 : 0)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}

/// 语言入口的详情页把应用语言和语音提供方放在同一层，首页只负责展示当前摘要。
/// 两个选择器仍然绑定到设置页持有的 AppStorage，因此返回首页或重启 App 后不会出现第二份状态。
struct LanguageSettingsView: View {
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var themeStore: ThemeStore

    @Binding var appLanguageRawValue: String
    @Binding var voiceInputProviderRawValue: String

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)

        Form {
            Section {
                LanguagePreferenceOptions(
                    options: AppLanguage.allCases,
                    selection: appLanguageSelection,
                    title: languageName
                )
                .accessibilityIdentifier("settings.language.detail.language")
            } header: {
                SettingsGroupHeader(title: L10n.text("ui.app_language"), showsDivider: false)
            }
            .settingsGroupRowStyle()

            Section {
                LanguagePreferenceOptions(
                    options: VoiceInputProvider.availableProviders(),
                    selection: voiceInputProviderSelection,
                    title: { $0.title },
                    detail: voiceDescription
                )
                .accessibilityIdentifier("settings.language.detail.voiceInput")
            } header: {
                SettingsGroupHeader(title: L10n.text("ui.voice_input"))
            }
            .settingsGroupRowStyle()
        }
        .themedSettingsForm(tokens: tokens)
        .settingsDetailPage(tokens: tokens)
        .navigationTitle(L10n.text("ui.language_and_voice"))
        .navigationBarTitleDisplayMode(.inline)
    }

    // 选错语言后，仍能用熟悉的文字找到自己的语言。
    private func languageName(_ language: AppLanguage) -> String {
        switch language {
        case .system: language.displayName
        case .simplifiedChinese: L10n.text("ui.simplified_chinese", language: .simplifiedChinese)
        case .english: L10n.text("ui.english", language: .english)
        }
    }

    private func voiceDescription(_ provider: VoiceInputProvider) -> String? {
        switch provider {
        case .codex: L10n.text("ui.voice_input_codex_detail")
        case .apple: L10n.text("ui.voice_input_on_device_detail")
        }
    }

    private var appLanguageSelection: Binding<AppLanguage> {
        Binding(
            get: { AppLanguage(rawValue: appLanguageRawValue) ?? .system },
            set: { appLanguageRawValue = $0.rawValue }
        )
    }

    private var voiceInputProviderSelection: Binding<VoiceInputProvider> {
        Binding(
            get: { VoiceInputProvider.resolved(rawValue: voiceInputProviderRawValue) },
            set: { voiceInputProviderRawValue = $0.rawValue }
        )
    }
}

/// 同一组内的每个选项都是独立的整行按钮。旁白分别读取名称、说明和选中状态。
private struct LanguagePreferenceOptions<Option: SettingsChoiceOption>: View {
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var themeStore: ThemeStore

    let options: [Option]
    @Binding var selection: Option
    let title: (Option) -> String
    var detail: (Option) -> String? = { _ in nil }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)

        VStack(spacing: 0) {
            ForEach(options) { option in
                if option != options.first {
                    Divider().overlay(tokens.settingsRowSeparator)
                }
                let isSelected = selection == option
                let name = title(option)
                let description = detail(option)

                Button {
                    // 旧系统可能只是临时回退到 Codex，不覆盖已保存的设备端偏好。
                    guard !isSelected else { return }
                    selection = option
                } label: {
                    HStack(spacing: SettingsLayoutMetrics.iconSpacing) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(name)
                                .settingsTitleFont()
                                .foregroundStyle(tokens.primaryText)
                            if let description {
                                Text(description)
                                    .settingsDetailFont()
                                    .foregroundStyle(tokens.resolvedScheme == .light ? tokens.settingsIconTint : tokens.secondaryText)
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)

                        Image(systemName: "checkmark")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(tokens.accent)
                            .opacity(isSelected ? 1 : 0)
                            .accessibilityHidden(true)
                    }
                    .padding(.vertical, 10)
                    .settingsRow(description == nil ? .standard : .descriptive)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(name)
                .accessibilityValue(description ?? "")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .settingsStandardListRow()
        .accessibilityElement(children: .contain)
    }
}
