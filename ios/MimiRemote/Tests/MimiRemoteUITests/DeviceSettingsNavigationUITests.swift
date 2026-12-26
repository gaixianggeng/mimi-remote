import XCTest
import UIKit

/// 从真实 Tab 和设置入口操作，覆盖纯状态测试不能证明的呈现宿主与返回路径。
final class DeviceSettingsNavigationUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
        if name.contains("testQuotaHeader") {
            try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "展开和收起侧栏需要 iPad")
            return
        }
        if name.contains("FirstConnection") {
            app.launchArguments = ["-app.language", "zh-Hans"]
            app.launch()
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 25))
            XCTAssertTrue(element("settings.devices.page").waitForExistence(timeout: 15))
            return
        }
        if name.contains("testDiagnostics") {
            let offline = name.contains("Offline")
            app.launchArguments = [
                "--debug-skip-pairing", "--debug-seed-store-ui", "--debug-seed-ui", "--debug-open-me",
                "-agentd.developerMode", "NO", "-app.language", offline ? "en" : "zh-Hans",
                "-appearance.theme.mode", offline ? "dark" : "light"
            ]
            if offline {
                app.launchArguments += [
                    "--debug-doctor-unreachable",
                    "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"
                ]
            }
            app.launch()
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 25))
            scrollTo(element("settings.diagnostics"))
            element("settings.diagnostics").tap()
            XCTAssertTrue(element("settings.doctor").waitForExistence(timeout: 10))
            return
        }
        let opensMeSheet = name.contains("CompactMeSheet")
        app.launchArguments = [
            "--debug-skip-pairing", "--debug-seed-store-ui",
            opensMeSheet ? "--debug-open-compact-me-sheet" : "--debug-open-devices"
        ]
        if name.contains("LanguageSwitch") {
            // 不用启动参数覆盖语言偏好，否则无法验证真实切换和返回后保留的选择。
            app.launchArguments += [
                "-appearance.theme.mode", "dark",
                "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"
            ]
        } else {
            app.launchArguments += ["-app.language", "zh-Hans"]
        }
        if name.contains("CompactMeSheetDirectSwitch") {
            app.launchArguments.append("--debug-store-short-host-name")
        }
        if name.contains("CompactMeSheetLongName") {
            let size = name.contains("Accessibility") ? "UICTContentSizeCategoryAccessibilityL" : "UICTContentSizeCategoryL"
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", size]
        }
        if name.contains("RepairPairingBanner") {
            app.launchArguments.append("--debug-show-repair-banner")
        }
        if name.contains("TailcatRelay") {
            app.launchArguments.append("--debug-store-route-tailcat")
        }
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 25))
        let entry = opensMeSheet ? "settings.deviceCard" : "settings.profile.debug-store-primary"
        XCTAssertTrue(element(entry).waitForExistence(timeout: 10))
    }

    override func tearDownWithError() throws {
        if app.state == .runningForeground { capture("final") }
        XCUIDevice.shared.orientation = .portrait
        app.terminate()
    }

    func testQuotaHeaderAcrossSidebarWidthsAndTextSizes() {
        for language in ["en", "zh-Hans"] {
            for size in [UIContentSizeCategory.accessibilityExtraExtraExtraLarge, .large] {
                app.launchArguments = [
                    "--debug-skip-pairing", "--debug-seed-store-ui", "--debug-seed-ui", "--debug-open-me",
                    "-app.language", language, "-UIPreferredContentSizeCategoryName", size.rawValue
                ]
                app.launch()
                XCTAssertTrue(element("settings.tokenUsage.title").waitForExistence(timeout: 15))
                let show = element("sidebar.show")
                if show.exists { show.tap() }
                let collapse = app.buttons[language == "en" ? "Collapse conversation list" : "收起会话列表"]
                XCTAssertTrue(collapse.waitForExistence(timeout: 8))
                assertQuotaHeader(language: language, size: size, sidebar: "expanded")
                collapse.tap()
                XCTAssertTrue(show.waitForExistence(timeout: 8))
                assertQuotaHeader(language: language, size: size, sidebar: "collapsed")
                show.tap()
                XCTAssertTrue(collapse.waitForExistence(timeout: 8))
            }
        }
    }

    private func assertQuotaHeader(language: String, size: UIContentSizeCategory, sidebar: String) {
        let title = element("settings.tokenUsage.title")
        let computer = element("settings.tokenUsage.computerName")
        let refresh = app.buttons["settings.tokenUsage.refresh"]
        XCTAssertEqual(title.label, language == "en" ? "Remaining Quota" : "剩余额度")
        XCTAssertEqual(computer.label, "Demo Mac Studio")
        XCTAssertTrue(refresh.wait(for: \.isEnabled, toEqual: true, timeout: 12))
        // 样例切换侧栏时可能显示离线提示，等它消失后再检查整行和留图。
        XCTAssertTrue(element("inAppToast").waitForNonExistence(timeout: 10))
        XCTAssertTrue(refresh.isHittable)
        XCTAssertEqual(refresh.label, language == "en" ? "Refresh Token usage" : "刷新 Token 用量")
        XCTAssertGreaterThanOrEqual(refresh.frame.width, 44)
        XCTAssertGreaterThanOrEqual(refresh.frame.height, 44)
        XCTAssertGreaterThanOrEqual(refresh.frame.minX - max(title.frame.maxX, computer.frame.maxX), 7)
        XCTAssertFalse(title.frame.intersects(computer.frame))
        if size == .large {
            XCTAssertEqual(title.frame.midY, computer.frame.midY, accuracy: 1)
        } else {
            XCTAssertGreaterThan(title.frame.height, 32, "确认本轮确实以辅助字号启动")
        }
        capture("quota-\(language)-\(size.rawValue)-\(sidebar)")
    }

    func testCompactMeSheetClosesFromToolbar() {
        let card = element("settings.deviceCard")
        XCTAssertTrue(card.isHittable)
        XCTAssertTrue(element("settings.tokenUsage").waitForExistence(timeout: 8))
        XCTAssertTrue(element("settings.defaultSendMethod").waitForExistence(timeout: 8))
        capture("compact-me-sheet")
        closeSettingsSheet()
        XCTAssertTrue(card.waitForNonExistence(timeout: 8))
        let root = expectsCompactNavigation ? "compact.dock.me" : "sidebar.me"
        XCTAssertTrue(element(root).waitForExistence(timeout: 8))
    }

    func testCompactMeSheetDirectSwitchKeepsOriginalHostOnFailure() {
        let action = element("settings.deviceCard.switchDirect")
        XCTAssertTrue(action.waitForExistence(timeout: 8))
        XCTAssertTrue(action.label.contains("Mac Studio"))
        XCTAssertLessThanOrEqual(action.frame.width, 152)
        XCTAssertGreaterThanOrEqual(action.frame.height, 44)
        let details = element("settings.deviceCard")
        XCTAssertLessThanOrEqual(details.frame.maxX, action.frame.minX)
        capture("direct-switch")
        action.tap()
        let failure = app.alerts.firstMatch
        XCTAssertTrue(failure.waitForExistence(timeout: 15))
        XCTAssertTrue(failure.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Mac Studio")).firstMatch.exists)
        failure.buttons["知道了"].tap()
        XCTAssertTrue(details.label.contains("Demo Mac Studio"))
        XCTAssertTrue(action.isHittable)
        details.tap()
        XCTAssertTrue(element("settings.profile.debug-store-primary").waitForExistence(timeout: 8))
    }

    func testCompactMeSheetLongNameUsesSwitchMenu() {
        let menu = element("settings.deviceCard.switchMenu")
        XCTAssertTrue(menu.waitForExistence(timeout: 8))
        XCTAssertFalse(element("settings.deviceCard.switchDirect").exists)
        XCTAssertLessThanOrEqual(menu.frame.width, 152)
        menu.tap()
        let target = element("hostSwitcher.profile.debug-store-secondary")
        XCTAssertTrue(target.waitForExistence(timeout: 8))
        XCTAssertTrue(target.label.contains("Travel MacBook"))
        XCTAssertTrue(target.isEnabled)
        XCTAssertFalse(element("hostSwitcher.profile.debug-store-primary").isEnabled)
        let refresh = app.buttons["刷新状态"]
        let manage = app.buttons["管理连接"]
        XCTAssertTrue(refresh.isHittable)
        XCTAssertTrue(manage.isHittable)
        XCTAssertEqual(refresh.frame.midY, manage.frame.midY, accuracy: 1)
        XCTAssertLessThanOrEqual(refresh.frame.maxX, manage.frame.minX)
        capture("switch-menu")
        manage.tap()
        XCTAssertTrue(element("settings.profile.debug-store-primary").waitForExistence(timeout: 8))
    }

    func testCompactMeSheetLongNameKeepsActionsAtAccessibilitySize() {
        let menu = element("settings.deviceCard.switchMenu")
        XCTAssertTrue(menu.waitForExistence(timeout: 8))
        menu.tap()
        XCTAssertTrue(element("hostSwitcher.profile.debug-store-secondary").waitForExistence(timeout: 8))
        let check = app.buttons["检查主机状态"]
        let manage = app.buttons["管理连接"]
        XCTAssertTrue(check.waitForExistence(timeout: 5))
        XCTAssertTrue(manage.waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(check.frame.maxY, manage.frame.minY)
        capture("switch-menu-accessibility")
        manage.tap()
        XCTAssertTrue(element("settings.profile.debug-store-primary").waitForExistence(timeout: 8))
    }

    func testNavigationUsesAvailableWidthAcrossRotation() throws {
        assertDeviceNavigation()
        capture("devices-portrait")
        XCUIDevice.shared.orientation = .landscapeLeft
        let landscapeWindow = NSPredicate { _, _ in self.app.frame.width > self.app.frame.height }
        expectation(for: landscapeWindow, evaluatedWith: nil)
        waitForExpectations(timeout: 10)
        assertDeviceNavigation()
        capture("devices-landscape")
        openMe()
        XCTAssertTrue(element("settings.tokenUsage").waitForExistence(timeout: 10))
        XCTAssertFalse(element("settings.connectionManagement").exists)
        XCTAssertFalse(element("settings.managedSubscription").exists)
        openDevices()
        XCUIDevice.shared.orientation = .portrait
        Thread.sleep(forTimeInterval: 2)
        assertDeviceNavigation()
        openMe()
        capture("me-portrait")
        let appearance = element("settings.appearance")
        scrollTo(appearance)
        XCTAssertEqual(appearance.frame.height, 52, accuracy: 1)
        if expectsCompactNavigation {
            closeSettingsSheet()
            XCTAssertTrue(element("compact.dock.me").waitForExistence(timeout: 8))
        }
    }

    func testPreferenceDetailAndSelectionSurviveRotation() throws {
        openMe()
        let language = element("settings.language")
        scrollTo(language)
        language.tap()
        let voice = element("settings.language.detail.voiceInput")
        XCTAssertTrue(voice.waitForExistence(timeout: 10))
        capture("language-portrait")
        let languages = element("settings.language.detail.language").buttons
        XCTAssertEqual(languages.count, 3)
        XCTAssertTrue(languages["简体中文"].isSelected)
        XCTAssertTrue(languages["English"].exists)
        let options = voice.buttons
        for button in languages.allElementsBoundByIndex + options.allElementsBoundByIndex {
            XCTAssertGreaterThanOrEqual(button.frame.height, 44)
        }
        XCTAssertEqual(options["Codex"].value as? String, "录音结束后，电脑将音频发给 Codex 转写。")
        guard #available(iOS 26.0, *) else {
            XCTAssertEqual(options.count, 1)
            XCTAssertTrue(options["Codex"].isSelected)
            return
        }
        XCTAssertEqual(options.count, 2)
        XCTAssertEqual(options["设备端"].value as? String, "说话时在本机实时转写。")
        let buttons = options.allElementsBoundByIndex
        let originalLabel = try XCTUnwrap(buttons.first(where: { $0.isSelected })?.label)
        let alternative = try XCTUnwrap(buttons.first(where: { !$0.isSelected }))
        let alternativeLabel = alternative.label
        alternative.tap()
        defer {
            let original = options[originalLabel]
            if original.exists { original.tap() }
        }

        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(voice.waitForExistence(timeout: 12), "旋转不能退回我的首页")
        XCTAssertTrue(options[alternativeLabel].isSelected)
        XCTAssertFalse(options[originalLabel].isSelected)
        capture("language-landscape")
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(element("settings.language.detail.voiceInput").waitForExistence(timeout: 12))
        if expectsCompactNavigation {
            // 详情页按设计隐藏顶部 Tab 条，先回到「我的」再切 Tab；
            // 切回后重新进入语言详情，确认选择已保存而不是只留在页面状态里（#678）。
            app.navigationBars.buttons.firstMatch.tap()
            XCTAssertTrue(element("settings.language").waitForExistence(timeout: 8))
            openDevices()
            XCTAssertTrue(element("settings.profile.debug-store-primary").waitForExistence(timeout: 8))
            openMe()
            let languageAgain = element("settings.language")
            scrollTo(languageAgain)
            languageAgain.tap()
            XCTAssertTrue(element("settings.language.detail.voiceInput").waitForExistence(timeout: 8))
            XCTAssertTrue(options[alternativeLabel].isSelected)
        }
    }

    func testLanguageSwitchKeepsVoiceSelectionWithLargeText() throws {
        openMe()
        let entry = element("settings.language")
        scrollTo(entry)
        entry.tap()
        let language = element("settings.language.detail.language")
        XCTAssertTrue(language.waitForExistence(timeout: 10))
        let choices = language.buttons
        let original = try XCTUnwrap(choices.allElementsBoundByIndex.firstIndex(where: { $0.isSelected }))
        defer {
            let previous = choices.element(boundBy: original)
            if previous.exists, !previous.isSelected { previous.tap() }
        }

        let voice = element("settings.language.detail.voiceInput")
        let codex = voice.buttons["Codex"]
        let wasCodex = codex.isSelected
        choices["简体中文"].tap()
        XCTAssertTrue(choices["跟随系统"].waitForExistence(timeout: 6))
        XCTAssertTrue(choices["简体中文"].isSelected)
        choices["English"].tap()
        XCTAssertTrue(choices["System Default"].waitForExistence(timeout: 6))
        XCTAssertFalse(choices["简体中文"].isSelected)
        XCTAssertTrue(choices["English"].isSelected)
        XCTAssertGreaterThan(choices["English"].frame.height, 52, "辅助功能字号应允许选项行增高")
        XCTAssertEqual(codex.isSelected, wasCodex)
        XCTAssertEqual(codex.value as? String, "After recording, your computer sends the audio to Codex for transcription.")
        if #available(iOS 26.0, *) {
            let local = voice.buttons["On-device"]
            XCTAssertEqual(local.value as? String, "Transcribes on this device as you speak.")
            XCTAssertEqual(local.isSelected, !wasCodex)
            XCTAssertLessThanOrEqual(codex.frame.maxY, local.frame.minY)
        }
        capture("language-dark-english")
        app.navigationBars.buttons.firstMatch.tap()
        scrollTo(entry)
        entry.tap()
        XCTAssertTrue(language.waitForExistence(timeout: 8))
        XCTAssertTrue(choices["English"].isSelected)
        XCTAssertEqual(codex.isSelected, wasCodex)
    }

    func testLockScreenApprovalSettingsRemainReachableAcrossRotation() throws {
        // 消息通知位于设备页的「通知」分组。
        openDevices()
        let entry = element("settings.lockScreenApproval")
        scrollTo(entry)
        entry.tap()
        let detail = element("settings.lockScreenApproval.detail")
        XCTAssertTrue(detail.waitForExistence(timeout: 10))
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(detail.waitForExistence(timeout: 10))
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(detail.waitForExistence(timeout: 10))
        returnToDeviceHome()
        XCTAssertTrue(entry.waitForExistence(timeout: 8))
    }

    func testUnavailableDeviceKeepsCurrentDeviceAndDeviceTab() throws {
        // 演示电脑不连接真实服务；这里验证切换失败时的旧设备和全局页面保护。
        element("settings.profile.switch.debug-store-secondary").tap()
        XCTAssertTrue(element("settings.connection.error").waitForExistence(timeout: 15))
        if expectsCompactNavigation { XCTAssertTrue(element("settings.devices.page").exists) }
        XCTAssertTrue(element("settings.profile.switch.debug-store-secondary").exists)
        XCTAssertFalse(element("settings.profile.switch.debug-store-primary").exists)
        capture("unavailable-device")
    }

    func testSwitchFailureDoesNotReplaceAddComputerFeedback() throws {
        let previousClipboardItems = UIPasteboard.general.items
        defer { UIPasteboard.general.items = previousClipboardItems }
        UIPasteboard.general.items = []
        element("settings.profile.switch.debug-store-secondary").tap()
        openAddComputer()
        XCTAssertFalse(element("settings.connection.error").exists)

        let paste = element("settings.connection.pasteConnectionInfo")
        scrollTo(paste)
        paste.tap()
        let error = element("settings.connection.error")
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        XCTAssertTrue(error.label.contains("剪贴板"))

        // 演示档案的切换会失败；它返回后仍只能看见添加页自己的粘贴错误。
        Thread.sleep(forTimeInterval: 15)
        XCTAssertTrue(error.exists)
        XCTAssertTrue(error.label.contains("剪贴板"))
    }

    func testRepairPairingBannerPresentsScannerTwice() throws {
        // 紧凑单画布在关闭「设备」Sheet 后才露出工作台横幅，验证两次重新配对与返回。
        if expectsCompactNavigation {
            closeSettingsSheet()
        }
        let repair = element("connection.repairPairing")
        XCTAssertTrue(repair.waitForExistence(timeout: 10))

        for _ in 0..<2 {
            repair.tap()
            let permission = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
            if permission.waitForExistence(timeout: 3) {
                permission.buttons.allElementsBoundByIndex.last?.tap()
            }
            let closeScanner = element("qrScanner.close")
            XCTAssertTrue(closeScanner.waitForExistence(timeout: 15))
            closeScanner.tap()
            XCTAssertTrue(element("settings.devices.page").waitForExistence(timeout: 8))
            // 工作台背后也有一层导航栏；按画面中的 sheet 位置选返回键。
            let sheetBack = app.navigationBars.buttons.allElementsBoundByIndex.first {
                $0.frame.minY > app.frame.height * 0.2 && $0.frame.minX < app.frame.width * 0.4
            }
            XCTAssertNotNil(sheetBack)
            sheetBack?.tap()
            closeSettingsSheet()
            XCTAssertTrue(repair.waitForExistence(timeout: 8))
        }

        // 回到普通设置入口时，不应残留上一轮扫码 Cover。
        let me = element("compact.dock.me").exists ? element("compact.dock.me") : element("sidebar.me")
        me.tap()
        XCTAssertFalse(element("qrScanner.close").exists)
    }

    func testRenameDraftAndManualInputSurviveRotation() throws {
        let menu = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ OR label BEGINSWITH %@", "管理", "Management")).firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 8))
        menu.tap()
        let rename = element("settings.profile.rename.debug-store-primary")
        XCTAssertTrue(rename.waitForExistence(timeout: 8))
        // 真机多窗口菜单有 frame 但可能没有 AX activation point，按实际行中心点击。
        rename.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let name = element("settings.profile.rename.name")
        XCTAssertTrue(name.waitForExistence(timeout: 8))
        name.tap()
        name.typeText(" Draft")
        let draft = name.value as? String
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(name.waitForExistence(timeout: 10), "重命名宿主不能因旋转销毁")
        XCTAssertEqual(name.value as? String, draft)
        capture("rename-landscape")
        app.buttons["取消"].tap()
        assertDeviceNavigation()
        XCTAssertEqual(element("settings.profile.debug-store-primary").label.contains("Draft"), false)

        openAddComputer()
        let manual = element("settings.connection.manual")
        scrollTo(manual)
        manual.tap()
        let displayName = element("settings.profileDisplayName")
        scrollTo(displayName)
        displayName.tap()
        displayName.typeText("Rotation Draft")
        let manualDraft = displayName.value as? String
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(displayName.waitForExistence(timeout: 12))
        XCTAssertEqual(displayName.value as? String, manualDraft)
        capture("manual-draft-portrait")
    }

    func testDefaultModelsShowEffectiveNameAndHonestUnknownState() throws {
        // 助手与默认模型已迁至「我的 → 会话偏好」，设备页不再重复显示。
        openDevices()
        XCTAssertFalse(element("settings.defaultModels").exists)
        openMe()
        let row = element("settings.defaultModels")
        scrollTo(row)
        row.tap()
        let codex = element("settings.defaultModels.model.codex")
        let claude = element("settings.defaultModels.model.claude")
        XCTAssertTrue(codex.waitForExistence(timeout: 8))
        XCTAssertTrue(claude.waitForExistence(timeout: 8))
        XCTAssertFalse(
            element("settings.defaultModels.refresh").exists,
            "v4 改由下拉刷新与后台自动拉取，导航栏右上不再重复放置单独刷新按钮"
        )
        let codexValue = codex.value as? String ?? ""
        XCTAssertTrue(
            codexValue.contains("跟随默认") || codexValue.contains("正在加载模型…"),
            "离线 Codex 不得将内置型号标为已确认的默认项：actual=\(codexValue)"
        )
        let claudeValue = claude.value as? String ?? ""
        XCTAssertTrue(
            claudeValue.contains("跟随默认") || claudeValue.contains("正在加载模型…"),
            "未确认模型时应诚实展示单行「跟随默认」摘要：actual=\(claudeValue)"
        )
        capture("default-model-resolved-display")
        codex.tap()
        let follow = element("settings.defaultModels.option.codex.default")
        XCTAssertTrue(follow.waitForExistence(timeout: 8))
        XCTAssertTrue(follow.label.contains("跟随 Codex 默认"))
        XCTAssertFalse(follow.label.contains("GPT-6"))
        capture("codex-default-without-catalog")
    }

    func testAllSettingsDestinationsRemainReachable() throws {
        // 只检查本次样式覆盖的可达入口，不发起真实网络诊断或购买。
        openMe()
        for (entry, title) in [
            ("settings.appearance", "个性化"),
            ("settings.defaultPermissions", "默认权限"),
            ("settings.diagnostics", "诊断与支持"),
            ("settings.advancedDevelopment", "高级与开发"),
            ("settings.aboutLegal", "关于与法律")
        ] {
            let row = element(entry)
            scrollTo(row)
            row.tap()
            XCTAssertTrue(app.navigationBars.buttons.firstMatch.waitForExistence(timeout: 8), "详情应提供返回按钮")
            capture("detail-\(entry)")
            let back = app.navigationBars.buttons.firstMatch
            XCTAssertTrue(back.waitForExistence(timeout: 6), "\(title)应可返回")
            back.tap()
            XCTAssertTrue(element("settings.tokenUsage").waitForExistence(timeout: 8))
        }
    }

    func testDiagnosticsAndCapabilityDetails() {
        let doctor = element("settings.doctor")
        XCTAssertTrue(doctor.label.contains("电脑诊断"))
        XCTAssertTrue(element("settings.appDiagnostics").label.contains("应用诊断"))
        capture("diagnostics-menu")
        doctor.tap()
        XCTAssertTrue(element("settings.doctor.summary").waitForExistence(timeout: 8))
        let suggestion = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "安装并登录 Tailscale")).firstMatch
        XCTAssertTrue(suggestion.waitForExistence(timeout: 8))
        XCTAssertFalse(element("settings.doctor.history").exists)
        capture("doctor-report")
        suggestion.tap()
        XCTAssertTrue(app.staticTexts["Offline"].waitForExistence(timeout: 5))
        capture("doctor-expanded")
        suggestion.tap()
        XCTAssertTrue(app.staticTexts["Offline"].waitForNonExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()

        let logs = element("settings.appDiagnostics")
        XCTAssertTrue(logs.waitForExistence(timeout: 8))
        logs.tap()
        let clear = element("settings.appDiagnostics.clear")
        scrollTo(clear)
        XCTAssertTrue(element("settings.appDiagnostics.export").exists)
        XCTAssertTrue(element("settings.appDiagnostics.detailedLogging").exists)
        capture("app-logs")
        clear.tap()
        let confirmation = app.staticTexts["清除本机应用诊断日志？"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        if app.buttons["取消"].exists {
            app.buttons["取消"].tap()
        } else {
            // iPad 的 popover 没有取消按钮，点外部空白处关闭。
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1)).tap()
        }
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 5))
        XCTAssertTrue(clear.isHittable)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(doctor.waitForExistence(timeout: 8))
        app.navigationBars.buttons.firstMatch.tap()

        let advanced = element("settings.advancedDevelopment")
        scrollTo(advanced)
        advanced.tap()
        let capabilities = element("settings.capabilities")
        XCTAssertTrue(capabilities.waitForExistence(timeout: 8))
        capabilities.tap()
        let skill = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "SwiftUI Patterns")).firstMatch
        XCTAssertTrue(skill.waitForExistence(timeout: 8))
        let path = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "SKILL.md")).firstMatch
        XCTAssertFalse(path.exists)
        capture("capabilities")
        scrollTo(skill)
        skill.tap()
        XCTAssertTrue(path.waitForExistence(timeout: 5))
        skill.tap()
        XCTAssertTrue(path.waitForNonExistence(timeout: 5))
    }

    func testDiagnosticsOfflineWithLargeEnglishText() {
        let doctor = element("settings.doctor")
        XCTAssertTrue(doctor.label.contains("Computer Diagnostics"))
        capture("diagnostics-large")
        doctor.tap()
        let failure = element("settings.doctor.failure")
        XCTAssertTrue(failure.waitForExistence(timeout: 8))
        let retry = element("settings.doctor.recheck")
        scrollTo(retry)
        XCTAssertFalse(app.buttons["Try again"].exists)
        XCTAssertFalse(element("settings.doctor.summary").exists)
        capture("doctor-failure")
        retry.tap()
        XCTAssertTrue(failure.waitForExistence(timeout: 8))
        XCTAssertTrue(retry.isEnabled)
    }

    func testNestedSettingsAndDeviceToolsRemainReachable() throws {
        openMe()
        for (parent, children) in [
            ("settings.diagnostics", ["settings.doctor", "settings.support"]),
            ("settings.advancedDevelopment", ["settings.capabilities"]),
            ("settings.aboutLegal", ["settings.privacyPolicy", "settings.termsOfUse", "settings.openSourceLicense"])
        ] {
            scrollTo(element(parent))
            element(parent).tap()
            for child in children {
                scrollTo(element(child))
                element(child).tap()
                capture("nested-\(child)")
                app.navigationBars.buttons.firstMatch.tap()
                XCTAssertTrue(element(child).waitForExistence(timeout: 8))
            }
            app.navigationBars.buttons.firstMatch.tap()
        }
        openDevices()
        for entry in ["settings.connectionSpeedTest", "settings.connection.tailcat"] {
            scrollTo(element(entry))
            element(entry).tap()
            capture("device-tool-\(entry)")
            app.navigationBars.buttons.firstMatch.tap()
            XCTAssertTrue(element("settings.profile.debug-store-primary").waitForExistence(timeout: 8))
        }
    }

    func testScannerSurvivesRotationAndCanBeCancelled() throws {
        // 设备首页只留添加入口；扫码主按钮在添加电脑页。
        openAddComputer()
        let scan = element("settings.connection.scanQRCode")
        scrollTo(scan)
        scan.tap()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let permission = springboard.alerts.firstMatch
        if permission.waitForExistence(timeout: 3) { permission.buttons.allElementsBoundByIndex.last?.tap() }
        let close = element("qrScanner.close")
        XCTAssertTrue(close.waitForExistence(timeout: 15))
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        capture("scanner-landscape")
        close.tap()
        XCTAssertTrue(element("settings.addComputer.page").waitForExistence(timeout: 10))
        XCUIDevice.shared.orientation = .portrait
        returnToDeviceHome()
        assertDeviceNavigation()
    }

    /// 真机验收发现：从中转页进 Mimi 页后点「加入用户群」，新页面被插到 Mimi 页下面，要返回一次才看得到。
    func testTailcatRelayCommunityLinkOpensOnTopOfMimiPage() throws {
        // v4 已将「中转服务」合并进「连接方式」二级页，先点连接方式再进中转服务。
        let method = element("settings.connection.tailcat")
        scrollTo(method)
        method.tap()
        let relay = element("settings.connection.managedConnection")
        scrollTo(relay)
        relay.tap()
        XCTAssertTrue(element("settings.managedConnectionDevices.detail").waitForExistence(timeout: 12))
        let mimi = element("settings.relay.mimi")
        XCTAssertTrue(mimi.waitForExistence(timeout: 12))
        capture("relay-status")
        mimi.tap()
        let help = element("settings.managedSubscription.help")
        scrollTo(help)
        let restore = app.buttons.matching(identifier: "settings.managedSubscription.restore")
        XCTAssertTrue(restore.firstMatch.waitForExistence(timeout: 8))
        XCTAssertEqual(restore.count, 1, "当前订阅页面只应出现一个恢复购买入口")
        XCTAssertFalse(element("settings.managedSubscription.redemptionCode").exists)
        capture("mimi-page")
        let compare = element("settings.managedSubscription.compare")
        if compare.exists {
            let monthly = element("settings.managedSubscription.product.com.gaixianggeng.mimi.managed.monthly")
            if monthly.exists {
                monthly.tap()
                XCTAssertTrue(monthly.isSelected)
                XCTAssertTrue(element("settings.managedSubscription.buy").exists)
            }
            compare.tap()
            let example = element("settings.managedSubscription.networkExample")
            XCTAssertTrue(example.waitForExistence(timeout: 8))
            let backToPlans = element("settings.managedSubscription.backToPlans")
            let continueFree = element("settings.managedSubscription.continueFree")
            XCTAssertTrue(backToPlans.isHittable, "打开说明后无需滚动即可返回方案")
            XCTAssertTrue(continueFree.isHittable, "免费连接入口必须同时可见")
            capture("mimi-compare")
            example.buttons.firstMatch.tap()
            XCTAssertTrue(backToPlans.isHittable)
            XCTAssertTrue(continueFree.isHittable)
            backToPlans.tap()
            XCTAssertTrue(help.waitForExistence(timeout: 8))
            if monthly.exists { XCTAssertTrue(monthly.isSelected) }
        }
        help.tap()
        let contact = element("settings.managedSubscription.community")
        scrollTo(contact)
        contact.tap()
        let community = element("settings.community.qrCode")
        XCTAssertTrue(community.waitForExistence(timeout: 8), "用户群页面必须直接显示在最上层")
        XCTAssertTrue(community.isHittable, "用户群页面不能被 Mimi 页盖住")
        capture("community-on-top")
        // iPad 背后的导航栏也在可访问性树里，只操作当前弹层。
        app.navigationBars["加入用户群"].buttons.firstMatch.tap()
        let close = element("settings.managedSubscription.closeGuide")
        XCTAssertTrue(close.waitForExistence(timeout: 8))
        close.tap()
        XCTAssertTrue(help.waitForExistence(timeout: 8))
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(element("settings.managedConnectionDevices.detail").waitForExistence(timeout: 8))
    }

    func testInstallerAndManagedConnectionRemainReachable() throws {
        openAddComputer()
        let installer = element("settings.hostInstaller.disclosure")
        scrollTo(installer)
        installer.tap()
        let platform = element("settings.hostInstaller.platform")
        scrollTo(platform)
        platform.buttons["Windows"].tap()
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(platform.waitForExistence(timeout: 12))
        XCTAssertTrue(platform.buttons["Windows"].isSelected)
        capture("installer-windows-landscape")
        XCUIDevice.shared.orientation = .portrait
        returnToDeviceHome()
        let method = element("settings.connection.tailcat")
        scrollTo(method)
        method.tap()
        let managed = element("settings.connection.managedConnection")
        scrollTo(managed)
        managed.tap()
        // 已有的 Tailscale 连接只展示状态，不再让用户重复扫码或选择 Tailcat 中转。
        XCTAssertTrue(element("settings.managedConnectionDevices.detail").waitForExistence(timeout: 12))
        XCTAssertTrue(element("settings.relay.connectionMethod").exists)
        XCTAssertFalse(element("settings.relay.default").exists)
        XCTAssertFalse(element("settings.relay.custom").exists)
        XCTAssertFalse(element("settings.relay.mimi").exists)
        XCTAssertTrue(element("settings.relay.account").exists, "不改变原线路也应能管理或恢复订阅")
        XCTAssertFalse(element("settings.relay.scan").exists)
        capture("managed-connection-devices")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(element("settings.connection.managedConnection").waitForExistence(timeout: 8))
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(element("settings.profile.debug-store-primary").waitForExistence(timeout: 10))
    }

    /// 首次连接页局域网配对失败后，必须展示清晰的本地化失败提示，并提供回到工作台（唤起底部 Tab 栏）的出口。
    func testFirstConnectionConnectLaterReturnsToAddComputer() {
        element("settings.firstConnection.enterWorkbench").tap()
        // 工作台恢复上次选择的标签；两个内容页都应直接通往添加电脑流程。
        let connect = app.buttons.matching(NSPredicate(format: "identifier IN %@", [
            "unpairedHostEmptyState.sessions.connectComputer",
            "unpairedHostEmptyState.workspaces.connectComputer"
        ])).firstMatch
        XCTAssertTrue(connect.waitForExistence(timeout: 10))
        connect.tap()
        XCTAssertTrue(element("settings.connection.scanQRCode").waitForExistence(timeout: 10))
    }

    func testFirstConnectionLANFailureShowsWorkbenchExitAndRestoresTabBar() throws {
        let previousClipboardItems = UIPasteboard.general.items
        defer { UIPasteboard.general.items = previousClipboardItems }

        // UI-7 无主机空态落地后，全新首次启动顶部导航栏即提供「稍后连接」入口，但尚未展示失败横幅。
        XCTAssertTrue(element("settings.firstConnection.enterWorkbench").waitForExistence(timeout: 5))
        XCTAssertFalse(element("settings.firstConnection.errorBanner").exists)
        capture("r2-01-first-launch-clean")

        // 写入不可达局域网链接（RFC 1918 私网地址）并触发粘贴配对。
        UIPasteboard.general.string = "mimiremote://pair?endpoint=http%3A%2F%2F192.168.254.254%3A18787&token=test-token"
        let paste = element("settings.connection.pasteConnectionInfo")
        scrollTo(paste)
        paste.tap()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allowPaste = springboard.alerts.buttons.matching(
            NSPredicate(format: "label CONTAINS %@ OR label CONTAINS %@", "允许粘贴", "Allow Paste")
        ).firstMatch
        if allowPaste.waitForExistence(timeout: 3) {
            allowPaste.tap()
        }

        // 配对失败后，导航栏右上角与顶部错误横幅均提供「稍后连接」出口，并给出局域网失败指引。
        let topExit = element("settings.firstConnection.enterWorkbench")
        XCTAssertTrue(topExit.waitForExistence(timeout: 30), "局域网配对失败后导航栏应提供稍后连接出口")
        let list = app.collectionViews.firstMatch
        for _ in 0..<4 where !element("settings.firstConnection.errorBanner").isHittable {
            if list.exists { list.swipeDown() } else { app.swipeDown() }
        }
        let errorBanner = element("settings.firstConnection.errorBanner")
        XCTAssertTrue(errorBanner.waitForExistence(timeout: 50), "顶部应展示局域网配对失败提示卡片")
        let lanGuidance = errorBanner.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@ OR label CONTAINS %@", "局域网", "Wi-Fi")
        ).firstMatch
        XCTAssertTrue(lanGuidance.waitForExistence(timeout: 5), "失败提示应展示清晰的局域网连接指引，而不是剪贴板错误")
        XCTAssertTrue(element("settings.firstConnection.errorEnterWorkbench").waitForExistence(timeout: 5))
        capture("r2-02-lan-pairing-failed-with-exit")

        // 点击「稍后连接」进入工作台，紧凑单画布在未配对态仅左下保留「我的」入口，不再渲染底部 4 Tab 栏或旧顶栏。
        topExit.tap()
        if expectsCompactNavigation {
            XCTAssertTrue(element("compact.dock.me").waitForExistence(timeout: 10), "进入工作台后左下角应显示「我的」按钮")
            XCTAssertFalse(element("compact.dock.search").exists, "未配对态底栏应隐藏搜索胶囊")
            XCTAssertFalse(element("compact.dock.newSession").exists, "未配对态底栏应隐藏新建按钮")
            XCTAssertFalse(element("compact.topBar.me").exists, "方案 B 不再渲染旧顶栏")
            XCTAssertFalse(element("compact.topBar.devices").exists, "方案 B 不再渲染旧顶栏设备胶囊")
            for name in ["sessions", "workspaces", "devices", "me"] {
                XCTAssertFalse(element("compactTab.\(name)").exists, "紧凑单画布不再渲染底部 \(name) Tab")
            }
        }
        capture("r2-03-exited-to-workbench-single-canvas")

        // 打开「我的」Sheet（内含顶部未连接设备引导卡，未配对态不显示额度区）并关闭，验证单画布底栏入口可持续往返。
        if expectsCompactNavigation {
            element("compact.dock.me").tap()
            XCTAssertTrue(element("settings.deviceCard.unpaired").waitForExistence(timeout: 10))
            XCTAssertFalse(element("settings.tokenUsage").exists, "未配对态合体英雄卡不显示额度区")
            XCTAssertTrue(element("settings.close").waitForExistence(timeout: 5))
            capture("r2-04-me-sheet-from-dock")
            element("settings.close").tap()
            XCTAssertTrue(element("compact.dock.me").waitForExistence(timeout: 10))
        }
    }

    func testFirstConnectionScannerCanCancelWithoutReplacingHost() throws {
        let scan = element("settings.connection.scanQRCode")
        scrollTo(scan)
        scan.tap()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let permission = springboard.alerts.firstMatch
        if permission.waitForExistence(timeout: 3) {
            permission.buttons.allElementsBoundByIndex.last?.tap()
        }
        let close = element("qrScanner.close")
        XCTAssertTrue(close.waitForExistence(timeout: 15))
        capture("r2-05-initial-scanner-cover")
        close.tap()
        XCTAssertTrue(element("settings.devices.page").waitForExistence(timeout: 10))
    }

    private var expectsCompactNavigation: Bool {
        UIDevice.current.userInterfaceIdiom == .phone || app.frame.width < 860
    }

    private func assertDeviceNavigation() {
        XCTAssertTrue(element("settings.profile.debug-store-primary").waitForExistence(timeout: 12))
        if expectsCompactNavigation {
            XCTAssertTrue(element("settings.devices.page").waitForExistence(timeout: 8))
            XCTAssertTrue(element("settings.close").waitForExistence(timeout: 8))
            for name in ["sessions", "workspaces", "devices", "me"] {
                XCTAssertFalse(element("compactTab.\(name)").exists)
            }
            XCTAssertFalse(element("compactTabletTabBar").exists)
            XCTAssertFalse(element("settings.devices.backToMe").exists)
        } else {
            XCTAssertTrue(element("sidebar.me").waitForExistence(timeout: 8))
            XCTAssertTrue(element("sidebar.devices").waitForExistence(timeout: 8))
            XCTAssertFalse(element("compactTabletTabBar").exists)
            XCTAssertFalse(element("settings.devices.backToMe").exists)
        }
    }

    private func openMe() {
        let back = element("settings.devices.backToMe")
        if back.exists {
            back.tap()
        } else if element("sidebar.me").exists {
            element("sidebar.me").tap()
        } else {
            if element("settings.tokenUsage").exists && element("settings.close").exists {
                return
            }
            dismissCompactSheetIfPresented()
            let meButton = element("compact.dock.me")
            XCTAssertTrue(meButton.waitForExistence(timeout: 8))
            meButton.tap()
        }
    }

    /// 添加电脑是「其他电脑」组的末行；扫码、粘贴、安装说明和手动地址都在添加电脑页。
    private func openAddComputer() {
        let entry = element("settings.connection.otherAddMethods")
        scrollTo(entry)
        entry.tap()
        XCTAssertTrue(element("settings.addComputer.page").waitForExistence(timeout: 10))
    }

    private func returnToDeviceHome() {
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(element("settings.profile.debug-store-primary").waitForExistence(timeout: 10))
    }

    private func openDevices() {
        if expectsCompactNavigation {
            if element("settings.profile.debug-store-primary").exists
                && element("settings.devices.page").exists {
                return
            }
            if !element("settings.close").exists {
                dismissCompactSheetIfPresented()
                let meButton = element("compact.dock.me")
                XCTAssertTrue(meButton.waitForExistence(timeout: 8))
                meButton.tap()
                XCTAssertTrue(element("settings.close").waitForExistence(timeout: 8))
            }
            let targetCard = scrollUpToDeviceCard()
            targetCard.tap()
        } else {
            let devices = element("sidebar.devices")
            XCTAssertTrue(devices.waitForExistence(timeout: 8))
            devices.tap()
        }
        XCTAssertTrue(element("settings.profile.debug-store-primary").waitForExistence(timeout: 10))
    }

    private func scrollUpToDeviceCard() -> XCUIElement {
        let paired = element("settings.deviceCard")
        let unpaired = element("settings.deviceCard.unpaired")
        if paired.waitForExistence(timeout: 2), paired.isHittable { return paired }
        if unpaired.exists, unpaired.isHittable { return unpaired }
        let list = app.collectionViews.firstMatch
        for _ in 0..<6 {
            if paired.exists, paired.isHittable { return paired }
            if unpaired.exists, unpaired.isHittable { return unpaired }
            if list.exists { list.swipeDown() } else { app.swipeDown() }
        }
        if unpaired.exists && unpaired.isHittable { return unpaired }
        XCTAssertTrue(paired.exists && paired.isHittable, "应能向上滚动到 settings.deviceCard")
        return paired
    }

    private func closeSettingsSheet() {
        let close = element("settings.close")
        XCTAssertTrue(close.waitForExistence(timeout: 8))
        XCTAssertTrue(close.isHittable)
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 8))
    }

    private func dismissCompactSheetIfPresented() {
        for identifier in ["settings.connection.close", "settings.addComputer.close", "settings.close"] {
            let close = element(identifier)
            if close.exists && close.isHittable {
                close.tap()
                return
            }
        }
    }

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func scrollTo(_ item: XCUIElement) {
        if item.waitForExistence(timeout: 2), item.isHittable { return }
        let list = app.collectionViews.firstMatch
        for _ in 0..<10 {
            if item.exists, item.isHittable { return }
            if list.exists { list.swipeUp() } else { app.swipeUp() }
        }
        XCTAssertTrue(item.exists && item.isHittable, "应能滚动到 \(item.identifier)")
    }

    private func capture(_ name: String) {
        // 旋转后等待系统窗口动画落稳；App 截图会沿用过渡中的裁剪区域。
        if name.contains("landscape") { Thread.sleep(forTimeInterval: 1) }
        // 真机只采集本 App 窗口，避免把其他多任务窗口的私人内容写进附件。
        #if targetEnvironment(simulator)
        let screenshot = XCUIScreen.main.screenshot()
        #else
        let screenshot = app.screenshot()
        #endif
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = "gh400-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
