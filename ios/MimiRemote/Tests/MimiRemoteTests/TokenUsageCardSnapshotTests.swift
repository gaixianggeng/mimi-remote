import SnapshotTesting
import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

/// Token 使用量卡片只展示多运行时配额环（或单窗口进度条）。
/// 卡片本体使用快照，分组标题按真实渲染后的文字、热区和辅助功能状态断言。
@MainActor
final class TokenUsageCardSnapshotTests: SimplifiedChineseSnapshotTestCase {
    /// iPhone 15/17 Pro 竖屏下卡片的实际可用宽度：屏宽 393 减去列表左右各 16。
    private let compactCardWidth: CGFloat = 361
    /// iPad detail 列下卡片的宽屏展示宽度。
    private let regularCardWidth: CGFloat = 700

    func testCompactQuotaFollowsDynamicTypeAndKeepsRefreshSeparate() async throws {
        for language in [AppLanguage.english, .simplifiedChinese] {
            let standard = try await renderCompactQuota(language, size: .large)
            let large = try await renderCompactQuota(language, size: .accessibility5)
            let busy = try await renderCompactQuota(language, size: .accessibility5, refreshing: true)
            XCTAssertGreaterThan(large.title.height, standard.title.height * 1.5, "额度标题要跟随辅助字号")
            XCTAssertGreaterThan(large.content.height, standard.content.height * 1.5, "单个窗口的比例和重置说明也应放大")
            XCTAssertEqual(large.refresh, busy.refresh)
            XCTAssertEqual(large.content, busy.content)
        }
    }

    func testCompactQuotaAdaptsMultipleWindowsAndEmptyState() async throws {
        let standard = try await renderCompactQuota(.english, size: .large, sources: .all)
        let large = try await renderCompactQuota(.english, size: .accessibility5, sources: .all)
        XCTAssertGreaterThan(large.content.height, standard.content.height * 3, "多来源卡片逐行排布且文字放大")
        let empty = try await renderCompactQuota(.simplifiedChinese, size: .large, sources: .empty)
        let emptyLarge = try await renderCompactQuota(.simplifiedChinese, size: .accessibility5, sources: .empty)
        XCTAssertGreaterThan(emptyLarge.content.height, empty.content.height * 1.5, "没有用量时的提示也应放大")
    }

    private enum QuotaSources: String {
        case single, all, empty
    }

    private func renderCompactQuota(
        _ language: AppLanguage, size: DynamicTypeSize, sources: QuotaSources = .single, refreshing: Bool = false
    ) async throws -> (title: CGRect, refresh: CGRect, content: CGRect) {
        AppLanguage.store(language)
        defer { AppLanguage.store(.simplifiedChinese) }
        let suite = "CompactQuota.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = ThemeStore(defaults: defaults)
        func usage(_ provider: String, used: Double, reset: String) -> CodexUsageWindowsDisplay {
            let window = Self.window(
                kind: .secondary, durationMinutes: 10_080, label: "7d", progress: used,
                providerName: provider, resetText: L10n.format("ui.value_reset", reset)
            )
            return CodexUsageWindowsDisplay(displayName: provider, creditText: "", windows: [window], hasLiveData: true)
        }
        let longDate = language == .english ? "December 30, 2026 at 06:00" : "2026 年 12 月 30 日 06:00"
        let primary = sources == .empty ? Self.emptyDisplay(name: "Codex") : usage("Codex", used: 0.27, reset: longDate)
        var refreshCount = 0
        let card = CompactMeHeroCard(
            isUnpaired: false, deviceName: "Demo Mac Studio",
            statusSummary: CompactMeHeroStatusSummary(text: L10n.text("ui.connected"), isWarning: false, isConnecting: false),
            statusTint: theme.tokens(for: .light).success, hostPlatform: .apple,
            codexDisplay: primary, claudeDisplay: usage("Claude", used: 0.01, reset: "12/31 08:30"),
            includesCodex: true, includesClaude: sources == .all,
            agyDisplay: usage("Gemini", used: 0.29, reset: "01/02 19:00"), includesAgy: sources == .all,
            isRefreshingQuota: refreshing, onOpenDevices: {}, onRefreshQuota: { refreshCount += 1 }
        )
        .environmentObject(theme)
        .dynamicTypeSize(size)
        // 实际卡片位于可滚动的表单中。按内容高度排版，避免固定视口压缩上方电脑名。
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxHeight: .infinity, alignment: .top)
        let ids = ["settings.tokenUsage.title", "settings.tokenUsage.refresh", "settings.tokenUsage.quota"]
        var activated = false
        let snapshot = try await renderVisibleSnapshot(
            of: card, size: CGSize(width: 320, height: sources == .all && size.isAccessibilitySize ? 1340 : 720), scheme: .light, sizeClass: .compact, visible: ids
        ) { root, _ in
            let elements = self.findAccessibilityElements(identifiers: Set(ids), in: root)
            guard let button = elements[ids[1]] else { return false }
            XCTAssertEqual(elements[ids[0]]?.accessibilityLabel, L10n.text("ui.remaining_quota"))
            XCTAssertEqual(button.accessibilityTraits.contains(.notEnabled), refreshing)
            let key = refreshing ? "ui.refreshing_value_usage" : "ui.refresh_value_usage"
            XCTAssertEqual(button.accessibilityLabel, L10n.format(key, "Token"))
            if !refreshing && !activated { activated = button.accessibilityActivate() }
            return true
        }
        let image = XCTAttachment(image: snapshot.image)
        image.name = "quota-compact-\(language.rawValue)-\(sources.rawValue)-\(size.isAccessibilitySize ? "AX5" : "default")-\(refreshing ? "busy" : "idle")"
        image.lifetime = .keepAlways
        add(image)
        XCTAssertEqual(refreshCount, refreshing ? 0 : 1)
        let (title, refresh, content) = (snapshot.frames[0], snapshot.frames[1], snapshot.frames[2])
        // 在系统半高浮层中观测到约 96% 的整体缩放，不能只按展开时的 44 pt 留位。
        XCTAssertGreaterThanOrEqual(refresh.width, 48)
        XCTAssertGreaterThanOrEqual(refresh.height, 48)
        XCTAssertGreaterThanOrEqual(refresh.minX - title.maxX, 7)
        XCTAssertLessThanOrEqual(title.maxY, content.minY)
        return (title, refresh, content)
    }

    func testQuotaHeaderKeepsSingleRowAndRefreshTargetAtDefaultSize() async throws {
        for language in [AppLanguage.english, .simplifiedChinese] {
            let frames = try await renderQuotaHeader(
                language: language, name: "Demo Mac Studio", width: regularCardWidth, size: .large
            )
            XCTAssertEqual(frames.title.midY, frames.name.midY, accuracy: 1)
            XCTAssertLessThan(frames.title.maxX, frames.name.minX)
            XCTAssertEqual(frames.name.midY, frames.refresh.midY, accuracy: 1)
        }
    }

    func testQuotaHeaderWrapsLongNamesAndKeepsRefreshTargetAtAX5() async throws {
        for (language, name) in [
            // 48 字符上限的连续英文名，验证没有空格可断行时也不会挤进按钮。
            (AppLanguage.english, "EngineeringResearchAndDevelopmentMainWorkstation"),
            (.simplifiedChinese, "演示工作站一号 · 设计组的 Mac Studio")
        ] {
            let idle = try await renderQuotaHeader(language: language, name: name, width: 288, size: .accessibility5)
            let busy = try await renderQuotaHeader(
                language: language, name: name, width: 288, size: .accessibility5, refreshing: true
            )
            XCTAssertLessThan(idle.title.maxY, idle.name.minY)
            XCTAssertGreaterThan(idle.name.height, 80, "长名称应完整换行，不能只显示带省略号的一行")
            XCTAssertEqual(idle.name, busy.name)
            XCTAssertEqual(idle.refresh, busy.refresh)
        }
    }

    private func renderQuotaHeader(
        language: AppLanguage, name: String, width: CGFloat, size: DynamicTypeSize, refreshing: Bool = false
    ) async throws -> (title: CGRect, name: CGRect, refresh: CGRect) {
        AppLanguage.store(language)
        defer { AppLanguage.store(.simplifiedChinese) }
        let suite = "QuotaHeader.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ids = ["settings.tokenUsage.title", "settings.tokenUsage.computerName", "settings.tokenUsage.refresh"]
        let title = L10n.text("ui.remaining_quota")
        var refreshCount = 0
        var didActivate = false
        let header = AccountUsageHeader(
            title: title, computerName: name, showsDivider: false,
            isRefreshing: refreshing, onRefresh: { refreshCount += 1 }
        )
        .environmentObject(ThemeStore(defaults: defaults))
        .dynamicTypeSize(size)
        .frame(maxHeight: .infinity, alignment: .top)
        let snapshot = try await renderVisibleSnapshot(
            of: header, size: CGSize(width: width, height: 720), scheme: .light,
            sizeClass: width < regularCardWidth ? .compact : .regular, visible: ids
        ) { root, _ in
            let elements = self.findAccessibilityElements(identifiers: Set(ids), in: root)
            guard let button = elements[ids[2]] else { return false }
            XCTAssertEqual(elements[ids[0]]?.accessibilityLabel, title)
            XCTAssertEqual(elements[ids[1]]?.accessibilityLabel, name)
            XCTAssertTrue(button.accessibilityTraits.contains(.button))
            XCTAssertEqual(button.accessibilityTraits.contains(.notEnabled), refreshing)
            let key = refreshing ? "ui.refreshing_value_usage" : "ui.refresh_value_usage"
            XCTAssertEqual(button.accessibilityLabel, L10n.format(key, "Token"))
            if !refreshing && !didActivate {
                didActivate = button.accessibilityActivate()
                XCTAssertTrue(didActivate)
            }
            return true
        }
        let attachment = XCTAttachment(image: snapshot.image)
        attachment.name = "quota-\(language.rawValue)-\(Int(width))-\(refreshing ? "busy" : "idle")"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertEqual(refreshCount, refreshing ? 0 : 1)
        let frames = snapshot.frames
        XCTAssertGreaterThanOrEqual(frames[2].width, 44)
        XCTAssertGreaterThanOrEqual(frames[2].height, 44)
        XCTAssertGreaterThanOrEqual(frames[2].minX - max(frames[0].maxX, frames[1].maxX), 7)
        return (frames[0], frames[1], frames[2])
    }

    func testMultiAgentRingsOnCompactWidth() {
        assertCard(
            named: "multi-agent-compact",
            includesCodex: true,
            includesClaude: true,
            includesAgy: true,
            width: compactCardWidth
        )
    }

    func testMultiAgentRingsOnRegularWidth() {
        assertCard(
            named: "multi-agent-regular",
            includesCodex: true,
            includesClaude: true,
            includesAgy: true,
            width: regularCardWidth
        )
    }

    func testCodexAndGeminiRingsOnCompactWidth() {
        assertCard(
            named: "codex-gemini-compact",
            includesCodex: true,
            includesClaude: false,
            includesAgy: true,
            width: compactCardWidth
        )
    }

    /// 仅启用 Gemini 时画两环，不留多余的空灰内轨。
    func testGeminiOnlyTwoRingsOnCompactWidth() {
        assertCard(
            named: "gemini-only-compact",
            includesCodex: false,
            includesClaude: false,
            includesAgy: true,
            width: compactCardWidth
        )
    }

    /// 只接入 Codex 单窗口时退化成一条占满宽度的进度条。
    func testSingleWindowUsesProgressBarOnCompactWidth() {
        assertCard(
            named: "single-window-compact",
            includesCodex: true,
            includesClaude: false,
            includesAgy: false,
            width: compactCardWidth
        )
    }

    func testSingleWindowUsesProgressBarOnRegularWidth() {
        assertCard(
            named: "single-window-regular",
            includesCodex: true,
            includesClaude: false,
            includesAgy: false,
            width: regularCardWidth
        )
    }

    func testEmptyQuotaShowsFallbackText() {
        assertCard(
            named: "empty-quota-compact",
            codexDisplay: Self.emptyDisplay(name: "Codex"),
            claudeDisplay: Self.emptyDisplay(name: "Claude"),
            agyDisplay: Self.emptyDisplay(name: "Gemini"),
            includesCodex: true,
            includesClaude: false,
            includesAgy: true,
            width: compactCardWidth
        )
    }

    func testNoSupportedUsageSourceShowsExplanation() {
        assertCard(
            named: "no-usage-source",
            includesCodex: false, includesClaude: false, includesAgy: false, width: 288
        )
    }

    func testDistinctWindowResetsAtAccessibilitySize() {
        let display = CodexUsageWindowsDisplay(
            displayName: "Gemini",
            creditText: "",
            windows: [
                Self.window(
                    kind: .primary, durationMinutes: 300, label: "5h", progress: 0.955,
                    providerName: "Gemini", resetText: "19:45 重置"
                ),
                Self.window(
                    kind: .secondary, durationMinutes: 10_080, label: "7d", progress: 0.29,
                    providerName: "Gemini", resetText: "8/16 09:30 重置"
                )
            ],
            hasLiveData: true
        )
        assertCard(
            named: "gemini-distinct-resets-accessibility",
            agyDisplay: display,
            includesCodex: false,
            includesClaude: false,
            includesAgy: true,
            width: compactCardWidth,
            dynamicTypeSize: .accessibility2
        )
        assertCard(
            named: "gemini-narrow-accessibility",
            agyDisplay: display,
            includesCodex: false, includesClaude: false, includesAgy: true,
            width: 288, dynamicTypeSize: .accessibility3
        )
    }

    func testMultiAgentRingsInDarkAppearance() {
        assertCard(
            named: "multi-agent-compact-dark",
            includesCodex: true,
            includesClaude: true,
            includesAgy: true,
            width: compactCardWidth,
            colorScheme: .dark
        )
    }

    private func assertCard(
        named name: String,
        codexDisplay: CodexUsageWindowsDisplay? = nil,
        claudeDisplay: CodexUsageWindowsDisplay? = nil,
        agyDisplay: CodexUsageWindowsDisplay? = nil,
        includesCodex: Bool = true,
        includesClaude: Bool = true,
        includesAgy: Bool = false,
        isRefreshing: Bool = false,
        width: CGFloat,
        colorScheme: ColorScheme = .light,
        dynamicTypeSize: DynamicTypeSize = .large,
        file: StaticString = #file,
        testName: String = #function,
        line: UInt = #line
    ) {
        let themeDefaultsSuite = "TokenUsageCardSnapshotTests.Theme.\(UUID().uuidString)"
        let themeDefaults = UserDefaults(suiteName: themeDefaultsSuite)!
        themeDefaults.removePersistentDomain(forName: themeDefaultsSuite)
        // 固定 frame 宽度不会改变 iPad 继承的 trait；快照必须显式模拟目标尺寸类别。
        let horizontalSizeClass: UserInterfaceSizeClass = width < regularCardWidth
            ? .compact
            : .regular

        let themeStore = ThemeStore(defaults: themeDefaults)
        let view = AccountTokenUsageCard(
            codexDisplay: codexDisplay ?? Self.codexDisplay,
            claudeDisplay: claudeDisplay ?? Self.claudeDisplay,
            includesCodex: includesCodex,
            includesClaude: includesClaude,
            agyDisplay: agyDisplay ?? Self.agyDisplay,
            includesAgy: includesAgy,
            isRefreshing: isRefreshing,
            onRefresh: {}
        )
        .environmentObject(themeStore)
        .environment(\.colorScheme, colorScheme)
        .environment(\.horizontalSizeClass, horizontalSizeClass)
        .environment(\.dynamicTypeSize, dynamicTypeSize)
        .frame(width: width)
        .fixedSize(horizontal: false, vertical: true)
        // 「我的」页里这张卡的底色由所在分组给出（#615），快照补上同一块卡片底色。
        .background(themeStore.tokens(for: colorScheme).settingsGroupBackground)

        if let failure = verifySnapshot(
            of: view,
            as: .wait(
                for: 0.5,
                on: .image(
                    drawHierarchyInKeyWindow: true,
                    precision: 0.98,
                    layout: .sizeThatFits
                )
            ),
            named: name,
            snapshotDirectory: Self.referenceSnapshotDirectory,
            file: file,
            testName: testName,
            line: line
        ) {
            XCTFail(failure, file: file, line: line)
        }
    }

    private static let codexDisplay = CodexUsageWindowsDisplay(
        displayName: "Codex",
        creditText: "",
        windows: [
            window(kind: .secondary, durationMinutes: 7 * 24 * 60, label: "7d", progress: 0.72, providerName: "Codex")
        ],
        hasLiveData: true
    )

    private static let claudeDisplay = CodexUsageWindowsDisplay(
        displayName: "Claude",
        creditText: "",
        windows: [
            window(kind: .primary, durationMinutes: 5 * 60, label: "5h", progress: 0.12, providerName: "Claude"),
            window(kind: .secondary, durationMinutes: 7 * 24 * 60, label: "7d", progress: 0.01, providerName: "Claude")
        ],
        hasLiveData: true
    )

    private static let agyDisplay = CodexUsageWindowsDisplay(
        displayName: "Gemini",
        creditText: "",
        windows: [
            window(kind: .primary, durationMinutes: 5 * 60, label: "5h", progress: 0.02, providerName: "Gemini"),
            window(kind: .secondary, durationMinutes: 7 * 24 * 60, label: "7d", progress: 0.29, providerName: "Gemini")
        ],
        hasLiveData: true
    )

    private static func emptyDisplay(name: String) -> CodexUsageWindowsDisplay {
        CodexUsageWindowsDisplay.make(rateLimit: nil, fallbackDisplayName: name)
    }

    private static func window(
        kind: CodexUsageWindowKind,
        durationMinutes: Int,
        label: String,
        progress: Double,
        providerName: String,
        resetText: String = "8/12 18:12 重置"
    ) -> CodexUsageWindowDisplay {
        CodexUsageWindowDisplay(
            kind: kind,
            durationMinutes: durationMinutes,
            label: label,
            title: label,
            usedPercentText: "\(Int((progress * 100).rounded()))%",
            progress: progress,
            resetDate: nil,
            resetText: resetText,
            isNearLimit: progress >= CodexUsageWindowDisplay.nearLimitThreshold,
            isExhausted: false,
            providerName: providerName
        )
    }

    private static var referenceSnapshotDirectory: String? {
        #if targetEnvironment(simulator)
        // 模拟器保留源码目录路径，方便本地重新录制基线。
        nil
        #else
        // 真机不能访问 Mac 源码目录；Xcode 会把基线平铺复制进测试 Bundle。
        Bundle(for: Self.self).bundlePath
        #endif
    }
}
