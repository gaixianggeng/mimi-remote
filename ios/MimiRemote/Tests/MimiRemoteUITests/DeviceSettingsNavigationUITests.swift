import XCTest
import UIKit

/// 从真实 Tab 和设置入口操作，覆盖纯状态测试不能证明的呈现宿主与返回路径。
final class DeviceSettingsNavigationUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
        if name.contains("FirstConnection") {
            app.launchArguments = ["-app.language", "zh-Hans"]
            app.launch()
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 25))
            XCTAssertTrue(element("settings.devices.page").waitForExistence(timeout: 15))
            return
        }
        app.launchArguments = [
            "--debug-skip-pairing", "--debug-seed-store-ui",
            "--debug-open-devices", "-app.language", "zh-Hans"
        ]
        if name.contains("RepairPairingBanner") {
            app.launchArguments.append("--debug-show-repair-banner")
        }
        if name.contains("TailcatRelay") {
            app.launchArguments.append("--debug-store-route-tailcat")
        }
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 25))
        XCTAssertTrue(element("settings.profile.debug-store-primary").waitForExistence(timeout: 10))
    }

    override func tearDownWithError() throws {
        capture("final")
        XCUIDevice.shared.orientation = .portrait
        app.terminate()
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
    }

    func testPreferenceDetailAndSelectionSurviveRotation() throws {
        openMe()
        let language = element("settings.language")
        scrollTo(language)
        language.tap()
        let voice = element("settings.language.detail.voiceInput")
        XCTAssertTrue(voice.waitForExistence(timeout: 10))
        capture("language-portrait")
        let options = voice.buttons
        let original = options.allElementsBoundByIndex.first(where: { $0.isSelected })
        let originalLabel = original?.label
        let alternative = options.allElementsBoundByIndex.first(where: { !$0.isSelected })
        XCTAssertNotNil(originalLabel, "选项应公开选中状态")
        XCTAssertNotNil(alternative, "语音设置应提供可切换项")
        alternative?.tap()
        let alternativeLabel = alternative?.label

        defer {
            if let originalLabel {
                let originalOption = element("settings.language.detail.voiceInput").buttons[originalLabel]
                if originalOption.exists { originalOption.tap() }
            }
        }
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(element("settings.language.detail.voiceInput").waitForExistence(timeout: 12), "旋转不能退回我的首页")
        if let alternativeLabel {
            XCTAssertTrue(element("settings.language.detail.voiceInput").buttons[alternativeLabel].isSelected)
        }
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
            if let alternativeLabel {
                XCTAssertTrue(element("settings.language.detail.voiceInput").buttons[alternativeLabel].isSelected)
            }
        }
    }

    func testLockScreenApprovalSettingsRemainReachableAcrossRotation() throws {
        // 消息提醒与运行时选择同在设备页的「偏好设置」组。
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
        if expectsCompactNavigation { XCTAssertTrue(tab("devices").isSelected) }
        XCTAssertTrue(element("settings.profile.switch.debug-store-secondary").exists)
        XCTAssertFalse(element("settings.profile.switch.debug-store-primary").exists)
        capture("unavailable-device")
    }

    func testExternalPairingFailureUsesInlineSwitchFeedbackAndKeepsCurrentComputer() throws {
        app.open(try expiredPairingLink())
        let row = element("settings.connection.error")
        scrollTo(row)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(row.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Demo Mac Studio")).firstMatch.exists)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        XCTAssertTrue(element("settings.profile.switch.debug-store-secondary").exists)
        XCTAssertFalse(element("settings.profile.switch.debug-store-primary").exists)
        capture("external-pairing-switch-failure")
    }

    func testExternalPairingFailureUsesMenuAlertOutsideDevices() throws {
        openMe()
        app.open(try expiredPairingLink())
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 10))
        XCTAssertTrue(alert.buttons["重试"].exists)
        alert.buttons["管理连接"].tap()
        let row = element("settings.connection.error")
        scrollTo(row)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(element("settings.profile.debug-store-primary").exists)
    }

    private func expiredPairingLink() throws -> URL {
        try XCTUnwrap(URL(string: "mimiremote://pair?endpoint=http%3A%2F%2F100.64.0.10%3A8787&issued_at=2020-01-01T00%3A00%3A00Z&expires_at=2020-01-01T00%3A10%3A00Z&pair_sig=fixture"))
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
            // 工作台背后也有一层「Mac 连接」导航栏；按画面中的 sheet 位置选返回键。
            let sheetBack = app.navigationBars.buttons.allElementsBoundByIndex.first {
                $0.frame.minY > app.frame.height * 0.2 && $0.frame.minX < app.frame.width * 0.4
            }
            XCTAssertNotNil(sheetBack)
            sheetBack?.tap()
            XCTAssertTrue(element("settings.close").waitForExistence(timeout: 8))
            element("settings.close").tap()
            XCTAssertTrue(repair.waitForExistence(timeout: 8))
        }

        // 回到普通设置入口时，不应残留上一轮扫码 Cover。
        let me = element("compactTab.me").exists ? element("compactTab.me") : element("sidebar.me")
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
        // 模型目录来自当前连接的电脑，入口在设备页的「设备偏好」里，「我的」页不再重复（#871）。
        openMe()
        XCTAssertFalse(element("settings.defaultModels").exists)
        openDevices()
        let row = element("settings.defaultModels")
        scrollTo(row)
        row.tap()
        let codex = element("settings.defaultModels.model.codex")
        let claude = element("settings.defaultModels.model.claude")
        XCTAssertTrue(codex.waitForExistence(timeout: 8))
        XCTAssertTrue(claude.waitForExistence(timeout: 8))
        XCTAssertTrue(
            element("settings.defaultModels.refresh").waitForExistence(timeout: 30),
            "页内应有刷新入口（加载中显示转圈，结束后出现按钮）"
        )
        XCTAssertEqual(codex.value as? String, "GPT-6 Astra（跟随默认）")
        let claudeValue = claude.value as? String ?? ""
        XCTAssertTrue(claudeValue.contains("型号未确认") || claudeValue.contains("正在加载模型…"))
        XCTAssertTrue(claudeValue.contains("跟随默认"))
        capture("default-model-resolved-display")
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
        let relay = element("settings.connection.managedConnection")
        scrollTo(relay)
        relay.tap()
        XCTAssertTrue(element("settings.managedConnectionDevices.detail").waitForExistence(timeout: 12))
        let mimi = element("settings.relay.mimi")
        XCTAssertTrue(mimi.waitForExistence(timeout: 12))
        capture("relay-status")
        mimi.tap()
        let getCode = element("settings.managedSubscription.getCode")
        XCTAssertTrue(getCode.waitForExistence(timeout: 12))
        capture("mimi-page")
        getCode.tap()
        let community = element("settings.community.qrCode")
        XCTAssertTrue(community.waitForExistence(timeout: 8), "用户群页面必须直接显示在最上层")
        XCTAssertTrue(community.isHittable, "用户群页面不能被 Mimi 页盖住")
        capture("community-on-top")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(element("settings.managedSubscription.redemptionCode").waitForExistence(timeout: 8))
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
        let managed = element("settings.connection.managedConnection")
        scrollTo(managed)
        managed.tap()
        // 已有的 Tailscale 连接只展示状态，不再让用户重复扫码或选择 Tailcat 中转。
        XCTAssertTrue(element("settings.managedConnectionDevices.detail").waitForExistence(timeout: 12))
        XCTAssertTrue(element("settings.relay.connectionMethod").exists)
        XCTAssertFalse(element("settings.relay.default").exists)
        XCTAssertFalse(element("settings.relay.custom").exists)
        XCTAssertFalse(element("settings.relay.mimi").exists)
        XCTAssertFalse(element("settings.relay.scan").exists)
        capture("managed-connection-devices")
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

        // 点击「稍后连接」进入工作台，底部 4 个 Tab 栏完整呈现。
        topExit.tap()
        if expectsCompactNavigation {
            for name in ["sessions", "workspaces", "devices", "me"] {
                XCTAssertTrue(tab(name).waitForExistence(timeout: 10), "进入工作台后应显示底部 \(name) Tab")
            }
        }
        capture("r2-03-exited-to-workbench-tabbar")

        // 切到「我的」Tab，验证进入工作台后可自由切换所有 Tab 且底部栏持续保留。
        if expectsCompactNavigation {
            tab("me").tap()
            XCTAssertTrue(element("settings.tokenUsage").waitForExistence(timeout: 10))
            for name in ["sessions", "workspaces", "devices", "me"] {
                XCTAssertTrue(tab(name).waitForExistence(timeout: 5))
            }
            capture("r2-04-me-tab-keeps-tabbar")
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
            for name in ["sessions", "workspaces", "devices", "me"] {
                XCTAssertTrue(tab(name).waitForExistence(timeout: 8))
            }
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
        if back.exists { back.tap() }
        else if element("sidebar.me").exists { element("sidebar.me").tap() }
        else { tab("me").tap() }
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
        if expectsCompactNavigation { tab("devices").tap() }
        else {
            let devices = element("sidebar.devices")
            XCTAssertTrue(devices.waitForExistence(timeout: 8))
            devices.tap()
        }
        XCTAssertTrue(element("settings.profile.debug-store-primary").waitForExistence(timeout: 10))
    }

    private func tab(_ name: String) -> XCUIElement {
        let byID = element("compactTab.\(name)")
        if byID.exists { return byID }
        let labels = ["sessions": "会话", "workspaces": "工作区", "devices": "设备", "me": "我的"]
        return app.buttons[labels[name]!].firstMatch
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

/// 两套隔离的 agentd 使用同一设备名，各自提供一个不同的工作区。测试运行器传入可重复使用的测试链接。
@MainActor
final class ExternalPairingWorkspaceUITests: XCTestCase {
    func testSystemLinksSwitchSameNameComputersAndRestoreTheirWorkspaces() throws {
        let fixture = ProcessInfo.processInfo.environment
        guard let a = fixture["MIMI_TEST_PAIRING_URL_A"].flatMap(URL.init(string:)),
              let b = fixture["MIMI_TEST_PAIRING_URL_B"].flatMap(URL.init(string:)),
              let workspaceA = fixture["MIMI_TEST_WORKSPACE_ID_A"],
              let workspaceB = fixture["MIMI_TEST_WORKSPACE_ID_B"] else {
            throw XCTSkip("需要两台同名测试电脑的配对链接和工作区 ID")
        }
        XCTAssertNotEqual(workspaceA, workspaceB)
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--debug-open-devices", "-app.language", "zh-Hans"]
        app.launch()
        defer { app.terminate() }

        func element(_ identifier: String) -> XCUIElement {
            app.descendants(matching: .any).matching(identifier: identifier).firstMatch
        }
        func selectTab(_ id: String, label: String) {
            let sidebar = element("sidebar.\(id)")
            let compact = element("compactTab.\(id)")
            let buttons = [sidebar, compact, app.buttons[label].firstMatch]
            let available = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                buttons.contains { $0.exists && $0.isHittable }
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [available], timeout: 20), .completed)
            buttons.first { $0.exists && $0.isHittable }?.tap()
        }
        let profileRows = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier MATCHES %@", "settings[.]profile[.][A-Fa-f0-9-]{36}")
        )
        func currentProfile() throws -> XCUIElement {
            try XCTUnwrap(profileRows.allElementsBoundByIndex.first {
                let switchID = $0.identifier.replacingOccurrences(of: "settings.profile.", with: "settings.profile.switch.")
                return !element(switchID).exists
            })
        }
        func verifyWorkspace(_ id: String, other: String, firstVisit: Bool) {
            selectTab("workspaces", label: "工作区")
            if firstVisit {
                let suggestion = element("workspace.suggestion.\(id)")
                XCTAssertTrue(suggestion.waitForExistence(timeout: 20))
                suggestion.tap()
            }
            let card = element("workspace.card.\(id)")
            XCTAssertTrue(card.waitForExistence(timeout: 20))
            XCTAssertFalse(element("workspace.card.\(other)").exists)
            selectTab("devices", label: "设备")
        }

        app.open(a)
        selectTab("devices", label: "设备")
        XCTAssertTrue(profileRows.firstMatch.waitForExistence(timeout: 20))
        verifyWorkspace(workspaceA, other: workspaceB, firstVisit: true)
        let rowA = try currentProfile()
        let idA = rowA.identifier
        let name = rowA.staticTexts.firstMatch.label
        let switchA = element(idA.replacingOccurrences(of: "settings.profile.", with: "settings.profile.switch."))
        app.open(b)
        XCTAssertTrue(switchA.waitForExistence(timeout: 20))
        XCTAssertEqual(profileRows.count, 2)
        let rowB = try currentProfile()
        let idB = rowB.identifier
        XCTAssertNotEqual(idA, idB)
        // 同名行的副标题在状态前显示连接方式；两台测试机也可以经不同方式配对。
        func connectionMethod(in row: XCUIElement) throws -> String {
            let subtitle = row.staticTexts.element(boundBy: 1).label
            return try XCTUnwrap(subtitle.components(separatedBy: " · ").dropLast().last)
        }
        let methodA = try connectionMethod(in: element(idA))
        let methodB = try connectionMethod(in: rowB)
        XCTAssertEqual(rowB.staticTexts.firstMatch.label, methodA == methodB ? "\(name) (2)" : name)
        XCTAssertFalse(element("settings.connection.error").exists)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        verifyWorkspace(workspaceB, other: workspaceA, firstVisit: true)
        switchA.tap()
        XCTAssertTrue(switchA.waitForNonExistence(timeout: 20))
        verifyWorkspace(workspaceA, other: workspaceB, firstVisit: false)
        app.open(b)
        XCTAssertTrue(switchA.waitForExistence(timeout: 20))
        XCTAssertEqual(try currentProfile().identifier, idB)
        XCTAssertEqual(profileRows.count, 2)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "same-name-computers-after-reopening"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
}
