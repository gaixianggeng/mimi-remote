import XCTest

@MainActor
final class MimiRemotePhysicalSmokeUITests: XCTestCase {
    private var app: XCUIApplication!
    private let selectedValues = ["Selected", "已选择"]
    private let h12Endpoint = "http://127.0.0.1:28787"
    private let h12Token = "h12-local-fixture-token-not-secret"

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        if name.contains("testDeepSeekBlockedSendShowsPermissionGuidanceWithoutClearingDraft") {
            app.launchArguments += [
                "--debug-seed-perf-workspace-ui",
                "--debug-seed-store-ui",
                "--debug-open-workspaces",
                "--debug-perf-page-state=warm",
                "--debug-perf-harness",
                "-workspace.defaultShowAllRuntimes", "1",
                "-workspace.enabledRuntimes", "codex,claude,deepseek",
                "-app.language", "zh-Hans"
            ]
        } else if name.contains("testLiveH12FormalHarnessPathWithoutNativeFlag") {
            // 这里故意不传 --test-native-harness。正式接入必须只靠宿主返回的
            // channel 能力和用户已经启用的 Harness 模块进入原生客户端。
            app.launchArguments += [
                "--debug-skip-pairing",
                "--debug-endpoint", h12Endpoint,
                "--debug-token", h12Token
            ]
            XCTAssertFalse(app.launchArguments.contains("--test-native-harness"))
        } else {
            // 使用只存在于 Debug 构建的内存样例，保证新安装、无真实历史数据的设备也能
            // 完整覆盖 Composer；不会写入或替换用户保存的连接和会话。
            app.launchArguments += [
                "--debug-skip-pairing",
                "--debug-seed-ui"
            ]
        }
        if name.contains("testModelGridKeepsDragDestination")
            || name.contains("testComposerVisibleWhenInspectorAttachesDuringEditing") {
            app.launchArguments += ["--debug-open-conversation", "--debug-seed-store-ui"]
        }
        if name.contains("testRunningMembersCollapseAndExpand") {
            app.launchArguments += [
                "--debug-open-conversation", "--debug-seed-store-ui", "--debug-seed-member-progress",
                "-app.language", "zh-Hans"
            ]
        }
        if name.contains("testMCPToolApprovalShowsScopedTrustActions") {
            app.launchArguments += ["--debug-seed-mcp-approval-ui", "-app.language", "zh-Hans"]
        }
        if name.contains("InPortrait") {
            // 用户报告的场景是已经保存过电脑之后再操作；空档案页的入口层级不同。
            app.launchArguments.append("--debug-seed-store-ui")
        }
        if name.contains("testWideIPadFloatingSidebarDragDoesNotStealSessionRowGestures") {
            // 13-inch iPad 竖屏仍是 regular width，同时避开横屏自由窗口对屏幕左缘拖动的系统仲裁。
            XCUIDevice.shared.orientation = .portrait
        }
        app.launch()
        XCTAssertTrue(
            app.wait(for: .runningForeground, timeout: 25),
            "MimiRemote 未能在真机前台启动"
        )
    }

    override func tearDownWithError() throws {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "\(name)-final"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        // 设备方向属于跨测试共享状态。每个用例结束时恢复竖屏，避免一个旋转用例
        // 改变下一个用例的导航层级和可点击区域。
        XCUIDevice.shared.orientation = .portrait
        app = nil
    }

    func testDeepSeekBlockedSendShowsPermissionGuidanceWithoutClearingDraft() throws {
        let row = app.descendant(identifier: "workspace.session.perf-ws-00-deepseek-root-00")
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.tap()

        let input = app.descendant(identifier: "composer.textInput")
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        input.tap()
        let draft = "Check the session permissions."
        input.typeText(draft)
        let send = app.descendant(identifier: "composer.send")
        XCTAssertTrue(send.waitForExistence(timeout: 5) && send.isEnabled)
        send.tap()

        let alert = app.alerts["发送失败"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5), "被拦截的发送应立即显示权限指引")
        XCTAssertTrue(alert.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "权限菜单")).firstMatch.exists)
        alert.buttons["知道了"].tap()
        XCTAssertEqual(input.value as? String, draft)
    }

    func testLaunchAndQRScannerCanBePresentedRepeatedly() throws {
        XCTAssertGreaterThan(app.windows.count, 0, "启动后应存在可交互窗口")

        try openHostInstaller()
        assertHostInstallerSupportsMacAndWindows()

        try presentQRScanner()
        assertScannerRemainsPresented()
        app.descendant(identifier: "qrScanner.close").tap()
        XCTAssertTrue(
            app.descendant(identifier: "qrScanner.close").waitForNonExistence(timeout: 8),
            "关闭扫码页后应回到连接设置"
        )

        try presentQRScanner()
        assertScannerRemainsPresented()
        app.descendant(identifier: "qrScanner.close").tap()
    }

    /// 真实 Store/UI 验收：App 启动后由另一个客户端创建 Harness 会话，列表必须自行刷新；
    /// 随后从 Composer 经过正式原生路由提交，并显示真实 Harness 的 durable 结果。
    func testLiveH12FormalHarnessPathWithoutNativeFlag() async throws {
        guard await isolatedH12AgentdIsRunning() else {
            throw XCTSkip("隔离 H12 agentd 未运行")
        }
        let endpoint = h12Endpoint
        let token = h12Token
        let workspace = repositoryRootFromSourcePath()
        let sessionID = "h12-ui-\(UUID().uuidString.lowercased())"

        try enterWorkbenchIfNeeded()
        try openH12WorkspaceIfNeeded()
        _ = try await h12RPC(
            endpoint: endpoint,
            token: token,
            method: "session/create",
            args: [
                "request": ["cwd": workspace, "sessionId": sessionID]
            ],
            cwd: workspace
        )
        _ = try await h12RPC(
            endpoint: endpoint,
            token: token,
            method: "session/selectModel",
            args: [
                "request": [
                    "sessionId": sessionID,
                    "provider": "research-mock",
                    "model": "fixture-model"
                ]
            ]
        )
        _ = try await h12RPC(
            endpoint: endpoint,
            token: token,
            method: "session/prompt",
            args: [
                "request": [
                    "requestId": "h12-ui-seed-\(UUID().uuidString.lowercased())",
                    "sessionId": sessionID,
                    "mode": "queue",
                    "content": [[
                        "type": "text",
                        "text": "Create a visible external Harness session."
                    ]]
                ]
            ]
        )

        let row = app.descendant(identifier: "sessions.row.\(sessionID)")
        XCTAssertTrue(
            row.waitForExistence(timeout: 30),
            "另一端新建 Harness 会话后，列表应在不重启 App 的情况下出现"
        )
        row.tap()

        let input = app.descendant(identifier: "composer.textInput")
        XCTAssertTrue(input.waitForExistence(timeout: 20), "原生 Harness 会话应复用现有 Composer")
        input.tap()
        input.typeText("Continue through the formal Harness UI path.")
        let send = app.descendant(identifier: "composer.send")
        XCTAssertTrue(send.waitForExistence(timeout: 5) && send.isEnabled)
        send.tap()

        let completedAssistant = app.descendants(matching: .any).matching(
            NSPredicate(
                format: "identifier == %@ AND label CONTAINS %@",
                "conversation.message.assistant",
                "fixture complete"
            )
        ).firstMatch
        XCTAssertTrue(
            completedAssistant.waitForExistence(timeout: 30),
            "Composer 提交应通过真实 agentd/Harness transport 显示确定性模型结果"
        )
    }

    /// H12 的会话页遵守正式产品边界：用户先明确打开工作区，目录才会展示该路径的会话。
    /// 默认浏览根就是隔离 agentd 的 scan root，因此不使用额外测试开关或内存种子。
    private func openH12WorkspaceIfNeeded() throws {
        let needsWorkspace = app.descendant(identifier: "sessions.empty.needsWorkspace")
        // scan root 下有子目录时，会话页空态直接列出候选项目（#554），「打开其他文件夹…」
        // 在会话页就地弹出目录浏览；没有候选项目时仍是「前往工作区 → 打开文件夹」。
        let suggestionsBrowse = app.descendant(identifier: "workspace.suggestions.browse")
        if suggestionsBrowse.waitForExistence(timeout: 10) || needsWorkspace.exists {
            if suggestionsBrowse.exists {
                suggestionsBrowse.tap()
            } else {
                let openWorkspaces = app.descendant(identifier: "sessions.empty.openWorkspaces")
                XCTAssertTrue(openWorkspaces.waitForExistence(timeout: 5))
                openWorkspaces.tap()

                let emptyAction = app.descendant(identifier: "workspace.emptyAction")
                XCTAssertTrue(emptyAction.waitForExistence(timeout: 10), "工作区页应提供打开文件夹入口")
                emptyAction.tap()
            }

            let openCurrent = app.descendant(identifier: "workspace.open.current")
            XCTAssertTrue(openCurrent.waitForExistence(timeout: 10), "目录浏览器应加载隔离 scan root")
            for _ in 0..<50 where !openCurrent.isEnabled {
                Thread.sleep(forTimeInterval: 0.1)
            }
            XCTAssertTrue(openCurrent.isEnabled, "隔离 scan root 应可直接打开")
            openCurrent.tap()
            XCTAssertTrue(
                openCurrent.waitForNonExistence(timeout: 20),
                "打开工作区完成后目录 Sheet 应关闭"
            )
        }

        let sessionsNavigation = app.descendant(identifier: "sidebar.sessions")
        XCTAssertTrue(sessionsNavigation.waitForExistence(timeout: 10), "工作区打开后应能返回会话页")
        sessionsNavigation.tap()
        let existingRows = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "sessions.row."))
        XCTAssertTrue(
            existingRows.firstMatch.waitForExistence(timeout: 20),
            "正式工作区目录应先显示隔离 Harness 已有会话"
        )
    }

    private func isolatedH12AgentdIsRunning() async -> Bool {
        guard let url = URL(string: "\(h12Endpoint)/api/app-server/config") else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = 2
        request.setValue("Bearer \(h12Token)", forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let channels = body["channels"] as? [[String: Any]] else { return false }
            return channels.contains { $0["protocol"] as? String == "harness_native_v1" }
        } catch {
            return false
        }
    }

    private func repositoryRootFromSourcePath() -> String {
        var source = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 {
            source.deleteLastPathComponent()
        }
        return source.path
    }

    private func h12RPC(
        endpoint: String,
        token: String,
        method: String,
        args: [String: Any],
        cwd: String? = nil
    ) async throws -> Any {
        let url = try XCTUnwrap(URL(string: "\(endpoint)/api/harness/rpc"))
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var requestBody: [String: Any] = [
            "rpcId": "h12-ui-rpc-\(UUID().uuidString.lowercased())",
            "method": method,
            "args": args
        ]
        if let cwd {
            requestBody["cwd"] = cwd
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200, "\(method) 应通过原生中继")
        let body = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        let result = try XCTUnwrap(body["result"] as? [String: Any])
        XCTAssertEqual(result["ok"] as? Bool, true, "\(method) 返回失败：\(body)")
        return result["value"] ?? NSNull()
    }

    /// 竖屏紧凑布局把连接页放进 Tab 导航栈；这里用真实点按守住扫码主操作，
    /// 视觉快照只能证明按钮画在哪里，不能证明它还能拉起扫码页（MIM-105）。
    func testConnectionScanButtonPresentsScannerInPortrait() throws {
        XCUIDevice.shared.orientation = .portrait

        try openConnectionSettings()
        openAddComputerIfNeeded()

        let scan = app.descendant(identifier: "settings.connection.scanQRCode")
        XCTAssertTrue(scrollUntilHittable(scan, maximumSwipes: 4), "添加电脑页应提供二维码扫码入口")
        XCTAssertTrue(scan.isHittable, "竖屏下扫码按钮必须留在可命中的区域内")

        installCameraPermissionMonitor()
        XCTAssertTrue(scan.isEnabled, "扫码按钮不能停留在禁用态")
        scan.tap()
        handleCameraPermissionIfPresented()

        XCTAssertTrue(
            app.descendant(identifier: "qrScanner.close").waitForExistence(timeout: 15),
            "竖屏点击扫码后必须展示扫码页"
        )
    }

    /// 重命名 sheet 和扫码 Cover 是同一类宿主问题：竖屏把连接页 push 进导航栈后，
    /// 挂在设置根层的 presenter 不在被呈现的层级里（MIM-105 / MIM-63）。
    func testSavedComputerRenameSheetPresentsInPortrait() throws {
        XCUIDevice.shared.orientation = .portrait

        try openConnectionSettings()

        let manageMenu = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH %@ OR label BEGINSWITH %@", "管理", "Management")
        ).firstMatch
        XCTAssertTrue(manageMenu.waitForExistence(timeout: 8), "已保存的电脑应提供更多操作菜单")
        manageMenu.tap()

        let rename = app.descendant(identifier: "settings.profile.rename.debug-store-primary")
        XCTAssertTrue(rename.waitForExistence(timeout: 8), "更多操作菜单应提供重命名")
        rename.tap()

        XCTAssertTrue(
            app.descendant(identifier: "settings.profile.rename.name").waitForExistence(timeout: 10),
            "竖屏点击重命名后必须展示重命名弹窗"
        )
    }

    private func openConnectionSettings() throws {
        try enterWorkbenchIfNeeded()
        let devices = app.descendant(identifier: "compactTab.devices")
        if devices.exists {
            devices.tap()
            // 已有电脑时首页只有添加入口；一台都没有时首页就是添加流程，直接有扫码按钮。
            let entry = app.descendant(identifier: "settings.connection.otherAddMethods")
            let scan = app.descendant(identifier: "settings.connection.scanQRCode")
            XCTAssertTrue(entry.waitForExistence(timeout: 10) || scan.exists)
            return
        }
        let devicesSidebar = app.descendant(identifier: "sidebar.devices")
        XCTAssertTrue(devicesSidebar.waitForExistence(timeout: 8), "侧栏应提供独立设备入口")
        devicesSidebar.tap()
    }

    /// 设备首页已有电脑时，扫码和安装说明都在添加电脑页；首页就是添加流程时什么都不用做。
    private func openAddComputerIfNeeded() {
        let scan = app.descendant(identifier: "settings.connection.scanQRCode")
        if scan.exists { return }
        let entry = app.descendant(identifier: "settings.connection.otherAddMethods")
        guard scrollUntilHittable(entry, maximumSwipes: 4) else { return }
        entry.tap()
        XCTAssertTrue(
            app.descendant(identifier: "settings.addComputer.page").waitForExistence(timeout: 10),
            "点击添加电脑后应进入添加电脑页"
        )
    }

    private func openHostInstaller() throws {
        try openConnectionSettings()
        openAddComputerIfNeeded()

        let installerDisclosure = app.descendant(identifier: "settings.hostInstaller.disclosure")
        XCTAssertTrue(
            scrollUntilHittable(installerDisclosure),
            "连接设置页应提供折叠的电脑安装说明"
        )
        installerDisclosure.tap()
        XCTAssertTrue(
            app.descendant(identifier: "settings.hostInstaller.platform").waitForExistence(timeout: 8),
            "展开安装说明后应展示电脑平台选择器"
        )
    }

    private func assertHostInstallerSupportsMacAndWindows() {
        let platformPicker = app.descendant(identifier: "settings.hostInstaller.platform")
        let mac = platformPicker.buttons["Mac"]
        let windows = platformPicker.buttons["Windows"]

        XCTAssertTrue(mac.waitForExistence(timeout: 4), "安装入口应提供 Mac 选项")
        XCTAssertTrue(windows.waitForExistence(timeout: 4), "安装入口应提供 Windows 选项")

        windows.tap()
        XCTAssertTrue(
            waitUntilLabelContains(
                app.descendant(identifier: "settings.hostInstaller.installationDetail"),
                text: "Windows"
            ),
            "切换后应展示 Windows 安装说明"
        )
        XCTAssertTrue(
            app.descendant(identifier: "settings.hostInstaller.githubRelease").exists,
            "Windows 安装入口应继续提供 GitHub Releases"
        )
        XCTAssertTrue(
            app.descendant(identifier: "settings.hostInstaller.share").exists,
            "Windows 安装入口应支持分享下载链接"
        )

        mac.tap()
        XCTAssertTrue(
            waitUntilLabelContains(
                app.descendant(identifier: "settings.hostInstaller.installationDetail"),
                text: "Mac"
            ),
            "切回后应展示 Mac 安装说明"
        )
    }

    func testWideIPadFloatingSidebarSurfaceKeepsNavigationUsable() throws {
        try rotate(to: .landscapeLeft)
        try skipUnlessRegularWorkbenchWidth("浮动侧栏")

        if firstExistingButton(
            labels: ["收起会话列表", "Collapse conversation list"],
            timeout: 3
        ) == nil,
           let showSidebar = firstExistingButton(
               labels: ["显示边栏", "Show Sidebar"],
               timeout: 5
           ) {
            showSidebar.tap()
        }

        guard let collapseSidebar = firstExistingButton(
            labels: ["收起会话列表", "Collapse conversation list"],
            timeout: 8
        ) else {
            XCTFail("iPad 浮动侧栏应提供可访问的收起按钮")
            return
        }
        XCTAssertTrue(
            app.descendant(identifier: "hostSwitcher.sidebar.menu").waitForExistence(timeout: 8),
            "浮动侧栏应保留电脑切换入口"
        )
        assertMinimumTouchTarget(collapseSidebar, named: "浮动侧栏收起按钮")

        let sessionFilter = app.descendant(identifier: "sessions.filter")
        if sessionFilter.waitForExistence(timeout: 5) {
            XCTAssertGreaterThanOrEqual(
                sessionFilter.frame.minX,
                collapseSidebar.frame.maxX,
                "详情页 leading 工具栏不能被浮动侧栏覆盖"
            )
        }

        guard let workspaces = firstExistingButton(
            labels: ["工作区", "Workspace"],
            timeout: 5
        ) else {
            XCTFail("浮动侧栏应保留工作区入口")
            return
        }
        workspaces.tap()
        let workspaceBrowser = app.descendant(identifier: "workspace.browser")
        XCTAssertTrue(
            workspaceBrowser.waitForExistence(timeout: 8),
            "工作区主内容应保持可访问"
        )
        XCTAssertGreaterThanOrEqual(
            workspaceBrowser.frame.minX,
            collapseSidebar.frame.maxX,
            "展开侧栏后工作区必须获得真实的右侧布局区域，不能只裁切原始整屏内容"
        )

        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "MIM-41-iPad-floating-sidebar-landscape"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        collapseSidebar.tap()
        guard let showSidebar = firstExistingButton(
            labels: ["显示边栏", "Show Sidebar"],
            timeout: 8
        ) else {
            XCTFail("收起浮动侧栏后应保留原生显示边栏入口")
            return
        }
        assertMinimumTouchTarget(showSidebar, named: "浮动侧栏显示按钮")
        showSidebar.tap()
        guard firstExistingButton(
            labels: ["收起会话列表", "Collapse conversation list"],
            timeout: 8
        ) != nil else {
            XCTFail("重新展开侧栏后导航与选择状态应保持可用")
            return
        }
    }

    func testIPadHostSwitcherFollowsRotationWithoutLeavingWorkspace() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "仅 iPad 有横屏侧栏")
        try rotate(to: .landscapeLeft)
        try skipUnlessRegularWorkbenchWidth("设备快捷切换")
        try relaunchDirectlyIntoWorkspaces()
        try enterWorkbenchIfNeeded()
        let menu = app.descendant(identifier: "hostSwitcher.sidebar.menu")
        let workspace = app.descendant(identifier: "workspace.card.debug-sample-app")
        XCTAssertTrue(menu.waitForExistence(timeout: 8))
        XCTAssertTrue(workspace.waitForExistence(timeout: 8))

        try rotate(to: .portrait)
        XCTAssertTrue(menu.waitForNonExistence(timeout: 8))
        XCTAssertFalse(app.descendant(identifier: "hostSwitcher.toolbar.menu").exists)
        XCTAssertTrue(workspace.waitForExistence(timeout: 8))
        let devices = app.descendant(identifier: app.frame.width >= 860 ? "sidebar.devices" : "compactTab.devices")
        XCTAssertTrue(devices.waitForExistence(timeout: 8), "隐藏快捷入口时必须保留设备页")

        try rotate(to: .landscapeRight)
        XCTAssertTrue(menu.waitForExistence(timeout: 8))
        XCTAssertTrue(workspace.waitForExistence(timeout: 8))
        menu.tap()
        let manage = firstExistingButton(labels: ["管理连接", "Manage Connections"], timeout: 6)
        XCTAssertNotNil(manage)
        manage?.tap()
        XCTAssertTrue(app.descendant(identifier: "settings.devices.page").waitForExistence(timeout: 8))
    }

    func testInspectorPresentationSurvivesIPadRotation() throws {
        try XCTSkipUnless(
            UIDevice.current.userInterfaceIdiom == .pad,
            "Inspector 的 sheet / attached 切换只在 iPad 验收。"
        )
        try rotate(to: .portrait)
        try skipUnlessRegularWorkbenchWidth("独立 Inspector 入口")
        try openComposerIfNeeded()

        let inspectorButton = app.descendant(identifier: "sessionDetail.inspector")
        XCTAssertTrue(inspectorButton.waitForExistence(timeout: 10), "中等宽度应展示独立 Inspector 入口")
        inspectorButton.tap()

        let inspectorContent = app.descendant(identifier: "sessionInspector.content")
        XCTAssertTrue(inspectorContent.waitForExistence(timeout: 10), "竖屏中等宽度应打开 Inspector Sheet")

        try rotate(to: .landscapeLeft)
        XCTAssertTrue(inspectorContent.waitForExistence(timeout: 10), "旋转后 Inspector 内容不应丢失")

        try rotate(to: .portrait)
        XCTAssertTrue(inspectorContent.waitForExistence(timeout: 10), "返回中等宽度后 Inspector 应保持展示")

        let closeButton = app.descendant(identifier: "sessionDetail.inspector")
        XCTAssertTrue(closeButton.waitForExistence(timeout: 5), "Inspector 展示期间应保留同一工具栏入口")
        closeButton.tap()
        XCTAssertTrue(inspectorContent.waitForNonExistence(timeout: 10), "关闭后不应残留 Sheet 或 attached Inspector")
    }

    func testInspectorSectionFollowsIPadRotationUntilDismissed() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "仅覆盖 iPad 的检视器切换")
        try rotate(to: .portrait)
        try skipUnlessRegularWorkbenchWidth("独立 Inspector 入口")
        try XCTSkipUnless(app.frame.width < 1180 && app.frame.height >= 1180, "窗口旋转需跨过检视器分栏阈值")
        try openComposerIfNeeded()

        let inspector = app.descendant(identifier: "sessionDetail.inspector")
        let overview = app.descendant(identifier: "sessionInspector.content")
        func section(_ labels: [String]) -> XCUIElement {
            app.segmentedControls.buttons.matching(NSPredicate(format: "label IN %@", labels)).firstMatch
        }
        XCTAssertTrue(inspector.waitForExistence(timeout: 8))
        inspector.tap()
        XCTAssertTrue(overview.waitForExistence(timeout: 8))
        let activity = section(["活动", "Activities"])
        XCTAssertTrue(activity.waitForExistence(timeout: 5))
        activity.tap()
        XCTAssertTrue(activity.wait(for: \.isSelected, toEqual: true, timeout: 5))
        try rotate(to: .landscapeLeft)
        XCTAssertTrue(activity.wait(for: \.isSelected, toEqual: true, timeout: 5), "浮层转右栏时应保留活动页")

        let changes = section(["变更", "Change"])
        changes.tap()
        XCTAssertTrue(changes.wait(for: \.isSelected, toEqual: true, timeout: 5))
        try rotate(to: .portrait)
        XCTAssertTrue(changes.wait(for: \.isSelected, toEqual: true, timeout: 5), "右栏转浮层时应保留变更页")

        // 中等宽度的系统浮层通过工具栏入口所在的浮层外区域关闭。
        XCTAssertTrue(inspector.waitForExistence(timeout: 5))
        inspector.tap()
        XCTAssertTrue(changes.waitForNonExistence(timeout: 5))
        XCTAssertTrue(inspector.wait(for: \.isHittable, toEqual: true, timeout: 5))
        inspector.tap()
        XCTAssertTrue(overview.waitForExistence(timeout: 8), "关闭后重新打开仍从概览开始")
    }

    func testComposerVisibleWhenInspectorAttachesDuringEditing() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "仅覆盖 iPad 的检视器切换")
        try rotate(to: .portrait)
        try skipUnlessRegularWorkbenchWidth("独立 Inspector 入口")
        try XCTSkipUnless(app.frame.width < 1180 && app.frame.height >= 1180, "窗口旋转需跨过检视器分栏阈值")

        let input = app.descendant(identifier: "composer.textInput")
        let keyboard = app.keyboards.firstMatch
        let inspector = app.descendant(identifier: "sessionDetail.inspector")
        let panel = app.descendant(identifier: "sessionInspector.content")
        XCTAssertTrue(input.waitForExistence(timeout: 15))
        input.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(input.frame.maxY, keyboard.frame.minY + 1)

        inspector.tap()
        XCTAssertTrue(panel.waitForExistence(timeout: 8))
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5), "详情浮层暂时收起键盘")
        try rotate(to: .landscapeLeft)
        XCTAssertTrue(panel.waitForExistence(timeout: 8))
        XCTAssertTrue(inspector.wait(for: \.isHittable, toEqual: true, timeout: 5))
        if keyboard.exists {
            XCTAssertLessThanOrEqual(input.frame.maxY, keyboard.frame.minY + 1, "检视器分栏期间也不能挡住输入框")
        }
        inspector.tap()
        XCTAssertTrue(panel.waitForNonExistence(timeout: 8))

        // 系统可能在浮层切换到右栏时自动恢复键盘。已出现时不能盖住输入框，
        // 未出现时应能直接点按重新编辑，无需先转回竖屏。
        if !keyboard.exists {
            XCTAssertTrue(input.isHittable)
            input.tap()
        }
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(input.frame.maxY, keyboard.frame.minY + 1)
        XCTAssertTrue(input.isHittable)
        let options = app.descendant(identifier: "composer.options")
        XCTAssertTrue(options.isHittable)
        XCTAssertLessThanOrEqual(options.frame.maxY, keyboard.frame.minY + 1)
    }

    func testWideIPadFloatingSidebarDragDoesNotStealSessionRowGestures() throws {
        try XCTSkipUnless(
            UIDevice.current.userInterfaceIdiom == .pad,
            "浮动侧栏拖动只在 iPad regular width 下验收。"
        )
        try skipUnlessRegularWorkbenchWidth("浮动侧栏拖动")
        try enterWorkbenchIfNeeded()

        if firstExistingButton(
            labels: ["收起会话列表", "Collapse conversation list"],
            timeout: 3
        ) == nil,
           let showSidebar = firstExistingButton(
               labels: ["显示边栏", "Show Sidebar"],
               timeout: 5
           ) {
            showSidebar.tap()
        }

        guard let collapseSidebar = firstExistingButton(
            labels: ["收起会话列表", "Collapse conversation list"],
            timeout: 8
        ) else {
            return XCTFail("iPad 浮动侧栏应先处于展开态")
        }
        let identifiedSessionRows = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "sessions.row."))
        let seededSessionRows = app.buttons.matching(
            NSPredicate(
                format: "label CONTAINS %@ OR label CONTAINS %@",
                "mimi-remote",
                "sample-app"
            )
        )
        // SwiftUI 在部分系统版本会把 row 合并为整行 Button，而不透传子视图 identifier。
        // 优先使用稳定 identifier；Debug 样例下回退到已知工作区标签，避免把定位器缺失误报成功能失败。
        let sessionRow = identifiedSessionRows.firstMatch.exists
            ? identifiedSessionRows.firstMatch
            : seededSessionRows.firstMatch
        guard sessionRow.waitForExistence(timeout: 12) else {
            return XCTFail("Debug 样例应提供可交互的会话 row")
        }

        let sidebarTrailingX = collapseSidebar.frame.maxX
        sessionRow.swipeUp()
        XCTAssertEqual(
            collapseSidebar.frame.maxX,
            sidebarTrailingX,
            accuracy: 2,
            "纵向列表手势不得改变侧栏 progress"
        )
        sessionRow.swipeLeft()
        XCTAssertEqual(
            collapseSidebar.frame.maxX,
            sidebarTrailingX,
            accuracy: 2,
            "row 横向 swipe 不得被侧栏拖动 recognizer 接管"
        )

        let window = app.windows.firstMatch
        let width = max(window.frame.width, 1)
        let closeStart = window.coordinate(
            // 300pt 列内扣除 12pt surface outer inset 后，22pt 拖动带中心是 x=277。
            withNormalizedOffset: CGVector(dx: 277 / width, dy: 0.5)
        )
        let closeEnd = window.coordinate(
            withNormalizedOffset: CGVector(dx: 12 / width, dy: 0.5)
        )
        closeStart.press(forDuration: 0.1, thenDragTo: closeEnd)
        guard firstExistingButton(
            labels: ["显示边栏", "Show Sidebar"],
            timeout: 8
        ) != nil else {
            return XCTFail("trailing 22pt 拖动带关闭后应显示等价的展开按钮")
        }

        let height = max(window.frame.height, 1)
        let protectedZoneOpenEndX = 310 / width
        let protectedY = CGFloat(65)
        let protectedStart = window.coordinate(
            // 65pt 仍严格位于顶部 72pt 保护区内，同时避开 reveal 按钮和系统极端顶缘。
            withNormalizedOffset: CGVector(dx: 1 / width, dy: protectedY / height)
        )
        let protectedEnd = window.coordinate(
            withNormalizedOffset: CGVector(dx: protectedZoneOpenEndX, dy: protectedY / height)
        )
        protectedStart.press(forDuration: 0.1, thenDragTo: protectedEnd)
        guard firstExistingButton(
            labels: ["显示边栏", "Show Sidebar"],
            timeout: 2
        ) != nil else {
            return XCTFail("leading edge 顶部 72pt 保护区不得触发侧栏重开")
        }
        // 底部 72pt 会被 iPadOS 窗口管理器优先接管并改变窗口几何；对应拒绝边界由纯布局测试覆盖。

        let openStart = window.coordinate(
            // 20pt 仍位于应用的 leading 22pt 命中带内，同时避开 iPadOS 绝对屏幕边缘仲裁。
            withNormalizedOffset: CGVector(dx: 20 / width, dy: 0.5)
        )
        let openEnd = window.coordinate(
            withNormalizedOffset: CGVector(dx: 310 / width, dy: 0.5)
        )
        openStart.press(forDuration: 0.1, thenDragTo: openEnd)

        let collapseSidebarLabels = ["收起会话列表", "Collapse conversation list"]
        guard firstExistingButton(
            labels: collapseSidebarLabels,
            timeout: 8
        ) != nil else {
            return XCTFail("leading 22pt edge 应能直接重新展开侧栏")
        }
        XCTAssertTrue(
            waitForFreshButtonHorizontalPosition(
                labels: collapseSidebarLabels,
                maxX: sidebarTrailingX,
                accuracy: 2
            ),
            "重新展开后侧栏应回到原始展开位置"
        )

        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "MIM-72-iPad-sidebar-drag-row-competition"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testLanguageSettingsCombinesVoiceProviderAndSurvivesRotation() throws {
        try enterWorkbenchIfNeeded()
        try openSettings()

        let language = app.descendant(identifier: "settings.language")
        XCTAssertTrue(scrollUntilHittable(language), "设置页应提供语言统一入口")
        let originalValue = "\(language.value ?? "")"
        let originalProviderWasOnDevice =
            originalValue.contains("On-device") || originalValue.contains("设备端")

        language.tap()

        let detailVoiceInput = app.descendant(identifier: "settings.language.detail.voiceInput")
        XCTAssertTrue(
            detailVoiceInput.waitForExistence(timeout: 5),
            "语言详情页应同时展示语音输入选择"
        )

        guard let codex = firstExistingButton(labels: ["Codex"], timeout: 5) else {
            XCTFail("语言详情页应提供 Codex 语音输入选项")
            return
        }
        codex.tap()
        XCTAssertTrue(
            waitForSelectedOption(in: detailVoiceInput, labeled: ["Codex"]),
            "在语言详情页选择 Codex 后应立即保存设备级偏好"
        )

        try rotate(to: .landscapeLeft)
        let landscapeVoiceInput = app.descendant(identifier: "settings.language.detail.voiceInput")
        XCTAssertTrue(
            scrollUntilHittable(landscapeVoiceInput),
            "横屏后语言详情页应仍能找到语音输入选择组件"
        )
        XCTAssertTrue(
            waitForSelectedOption(in: landscapeVoiceInput, labeled: ["Codex"]),
            "横屏后语音输入选择不应丢失"
        )

        try rotate(to: .portrait)
        let portraitVoiceInput = app.descendant(identifier: "settings.language.detail.voiceInput")
        XCTAssertTrue(
            scrollUntilHittable(portraitVoiceInput),
            "竖屏后语言详情页应仍能找到语音输入选择组件"
        )
        XCTAssertTrue(
            waitForSelectedOption(in: portraitVoiceInput, labeled: ["Codex"]),
            "竖屏后语音输入选择不应丢失"
        )

        if originalProviderWasOnDevice {
            guard let onDevice = firstExistingButton(
                labels: ["On-device", "设备端"],
                timeout: 5
            ) else {
                XCTFail("测试结束时应能从语言详情页恢复设备端语音")
                return
            }
            onDevice.tap()
            XCTAssertTrue(
                waitForSelectedOption(
                    in: portraitVoiceInput,
                    labeled: ["On-device", "设备端"]
                ),
                "测试结束时应恢复原语音提供方"
            )
        }

        let back = app.navigationBars.buttons.firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5), "语言详情页应提供返回路径")
        back.tap()
        XCTAssertTrue(
            waitForControlValue(
                language,
                containing: originalProviderWasOnDevice ? ["On-device", "设备端"] : ["Codex"]
            ),
            "返回设置首页后应保留合并入口及最新选择摘要"
        )
    }

    func testMePageCombinesQuotaActivityPreferencesAndMore() throws {
        try enterWorkbenchIfNeeded()
        try openSettings()

        let tokenUsage = app.descendant(identifier: "settings.tokenUsage")
        let tokenQuota = app.descendant(identifier: "settings.tokenUsage.quota")
        let macDevices = app.descendant(identifier: "settings.connectionManagement")
        let appearance = app.descendant(identifier: "settings.appearance")
        let language = app.descendant(identifier: "settings.language")
        let defaultPermissions = app.descendant(identifier: "settings.defaultPermissions")
        let diagnostics = app.descendant(identifier: "settings.diagnostics")
        let advanced = app.descendant(identifier: "settings.advancedDevelopment")
        let aboutLegal = app.descendant(identifier: "settings.aboutLegal")

        XCTAssertTrue(tokenUsage.waitForExistence(timeout: 8), "我的页面应展示统一 Token 模块")
        XCTAssertTrue(tokenQuota.waitForExistence(timeout: 4), "Token 模块应展示当前剩余配额")
        XCTAssertFalse(macDevices.exists, "设备管理只保留在设备页")
        XCTAssertTrue(appearance.waitForExistence(timeout: 4), "设置页应展示偏好设置")

        XCTAssertGreaterThanOrEqual(tokenUsage.frame.height, 60, "Token 模块应完整容纳配额环或单窗口进度条")
        XCTAssertGreaterThan(tokenUsage.frame.width, 250, "Token 模块应使用完整分组宽度")
        if macDevices.exists {
            XCTAssertGreaterThanOrEqual(macDevices.frame.height, 52, "设备摘要按内容自然增高")
        }
        XCTAssertEqual(appearance.frame.height, 52, accuracy: 1, "偏好项应保持标准行高")

        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "me-token-usage-overview"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        XCTAssertTrue(
            scrollUntilHittable(language, maximumSwipes: 4),
            "我的页面应能滚动到语言入口"
        )
        XCTAssertEqual(language.frame.height, 52, accuracy: 1, "语言行应保持标准行高")

        XCTAssertTrue(
            scrollUntilHittable(defaultPermissions, maximumSwipes: 6),
            "设置页应能滚动到默认权限行内选择器"
        )
        XCTAssertTrue(language.exists, "设置页应展示合并后的语言入口")
        XCTAssertEqual(language.frame.height, 52, accuracy: 1, "语言入口应保持标准行高")
        XCTAssertEqual(defaultPermissions.frame.height, 52, accuracy: 1, "默认权限行应保持标准行高")

        XCTAssertTrue(scrollUntilHittable(aboutLegal), "我的页面应能滚动到“更多”分区")
        // “Mac 与设备”已在页面顶部验证；滚到底部后它可能被 List 懒加载卸载，
        // 这里只检查当前可见的“更多”入口，避免把视口状态误判为功能缺失。
        let bottomRows = [diagnostics, advanced, aboutLegal]
        for row in bottomRows {
            XCTAssertTrue(row.waitForExistence(timeout: 4), "“更多”分区入口应存在")
            XCTAssertEqual(
                row.frame.height,
                52,
                accuracy: 1,
                "“更多”分区应统一使用标准行高"
            )
        }

        let bottomScreenshot = XCTAttachment(screenshot: app.screenshot())
        bottomScreenshot.name = "me-preferences-and-more"
        bottomScreenshot.lifetime = .keepAlways
        add(bottomScreenshot)
    }

    func testMacConnectionExposesTailcatModeToggle() throws {
        try openMacConnection()

        let experimentalFeatures = app.descendant(identifier: "settings.connection.tailcat")
        XCTAssertTrue(
            scrollUntilHittable(experimentalFeatures, maximumSwipes: 8),
            "Mac 连接页应能滚动到 Tailcat 入口"
        )
        XCTAssertEqual(
            experimentalFeatures.frame.height,
            52,
            accuracy: 1,
            "Tailcat 入口应保持设置页标准行高"
        )
        experimentalFeatures.tap()
        XCTAssertTrue(
            app.descendant(identifier: "settings.experimentalFeatures.detail")
                .waitForExistence(timeout: 5),
            "Mac 连接页的 Tailcat 入口应进入实验设置"
        )
        let modeToggle = app.descendant(identifier: "settings.experimentalFeatures.tailcatToggle")
        XCTAssertTrue(
            scrollUntilHittable(modeToggle, maximumSwipes: 4),
            "实验功能页应提供明确的 Tailcat 模式开关"
        )
    }

    func testMacConnectionOffersTailscaleAndTailcatSpeedRoutes() throws {
        try openMacConnection()

        let speedTest = app.descendant(identifier: "settings.connectionSpeedTest")
        XCTAssertTrue(scrollUntilHittable(speedTest, maximumSwipes: 8), "Mac 连接页应提供统一测速入口")
        speedTest.tap()

        XCTAssertTrue(
            app.descendant(identifier: "settings.connectionSpeedTest.route")
                .waitForExistence(timeout: 5),
            "连接测速应提供连接方式选择"
        )
        XCTAssertTrue(app.buttons["Tailscale"].exists, "连接测速应支持 Tailscale")
        XCTAssertTrue(app.buttons["Tailcat"].exists, "连接测速应支持 Tailcat")
    }

    private func tapComposerModel() throws {
        let model = app.descendant(identifier: "composer.model")
        if !model.waitForExistence(timeout: 2) {
            try openComposerIfNeeded()
            app.descendant(identifier: "composer.options").tap()
        }
        XCTAssertTrue(model.waitForExistence(timeout: 5))
        model.tap()
    }

    func testModelGridKeepsDragDestination() throws {
        try tapComposerModel()

        func cells(_ effort: String) -> XCUIElementQuery {
            app.buttons.matching(NSPredicate(format: "label ENDSWITH %@", ", " + effort))
        }
        let first = cells("Medium").firstMatch
        let neighbor = cells("High").firstMatch
        let diagonal = cells("Extra High").element(boundBy: 1)
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        first.tap()
        XCTAssertTrue(first.isSelected)

        func drag(_ from: XCUIElement, to target: XCUIElement, startX: CGFloat = 0.5, endX: CGFloat = 0.5) {
            from.coordinate(withNormalizedOffset: CGVector(dx: startX, dy: 0.5)).press(
                forDuration: 0.1,
                thenDragTo: target.coordinate(withNormalizedOffset: CGVector(dx: endX, dy: 0.5)),
                withVelocity: .fast, thenHoldForDuration: 0
            )
            XCTAssertTrue(target.isSelected, "拖选松手后应保留落点：\(target.label)")
        }
        // 刚越过分界线就松手，仍在起点按钮的触摸容错范围内。
        drag(first, to: neighbor, startX: 0.75, endX: 0.15)
        drag(neighbor, to: first)
        drag(first, to: diagonal)
        first.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(
            forDuration: 0.1,
            thenDragTo: first.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: -0.6))
        )
        XCTAssertTrue(diagonal.isSelected, "拖出宫格取消时应保留上一次选择")
        dismissPresentedMenuOrPopover()
        try tapComposerModel()
        XCTAssertTrue(diagonal.waitForExistence(timeout: 5))
        XCTAssertTrue(diagonal.isSelected, "重开后仍应显示实际提交的模型与强度")
    }

    func testComposerPlanGoalAndModelMenusSurviveRotationWithoutCrash() throws {
        try openComposerIfNeeded()

        try selectMode(identifier: "composer.mode.plan")
        try rotate(to: .landscapeLeft)
        assertModeSelected(expectedValues: ["Planning mode", "计划模式"])
        try selectMode(identifier: "composer.mode.plan")

        try selectMode(identifier: "composer.mode.goal")
        try rotate(to: .portrait)
        assertModeSelected(expectedValues: ["Goal mode", "目标模式"])

        try tapComposerModel()
        let modelPicker = app.descendant(identifier: "composer.modelPicker")
        XCTAssertTrue(
            modelPicker.waitForExistence(timeout: 8),
            "模型选择浮层应能正常构建，不能触发 compact toolbar 栈溢出"
        )
        assertCompactModelPickerFitsWindow(modelPicker)
        dismissPresentedMenuOrPopover()

        try rotate(to: .landscapeLeft)
        try tapComposerModel()
        let landscapePicker = app.descendant(identifier: "composer.modelPicker")
        XCTAssertTrue(landscapePicker.waitForExistence(timeout: 8), "横屏模型选择浮层应能正常构建")
        assertCompactModelPickerFitsWindow(landscapePicker)
        dismissPresentedMenuOrPopover()
        XCTAssertEqual(app.state, .runningForeground, "完成紧凑工具栏操作后 App 应保持前台运行")
    }

    func testRunningMembersCollapseAndExpand() {
        let header = app.buttons["conversation.progress.toggle"].firstMatch
        XCTAssertTrue(header.waitForExistence(timeout: 12))
        XCTAssertTrue(header.label.contains("协作成员"))
        XCTAssertTrue(header.label.contains("2 人运行中"))
        let members = app.buttons.matching(identifier: "conversation.progress.member")
        func checkExpanded() {
            for name in ["Conversation", "Delivery"] {
                let row = members.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
                XCTAssertTrue(row.waitForExistence(timeout: 5))
                XCTAssertTrue(row.label.contains("运行中"))
                XCTAssertGreaterThanOrEqual(row.frame.height, 44)
            }
            XCTAssertEqual(members.count, 2)
        }
        checkExpanded()
        header.tap()
        XCTAssertTrue(members.firstMatch.waitForNonExistence(timeout: 5))
        header.tap()
        checkExpanded()
    }

    func testMCPToolApprovalShowsScopedTrustActions() throws {
        try openComposerIfNeeded()

        let approveOnce = app.descendant(identifier: "approval.approveOnce")
        let reject = app.descendant(identifier: "approval.reject")
        let options = app.descendant(identifier: "approval.mcpOptions")
        let collapse = app.descendant(identifier: "approval.collapseCard")
        let expand = app.descendant(identifier: "approval.expandCard")
        if collapse.waitForExistence(timeout: 2) {
            collapse.tap()
            XCTAssertTrue(expand.waitForExistence(timeout: 3))
        }
        if expand.exists {
            XCTAssertTrue(expand.label.contains("linear · save_issue"))
            XCTAssertTrue(expand.label.contains("仅允许一次"))
            XCTAssertFalse(expand.label.contains("fixture-arguments"))
            expand.tap()
        }
        XCTAssertTrue(approveOnce.waitForExistence(timeout: 12))
        XCTAssertTrue(app.staticTexts["linear · save_issue"].waitForExistence(timeout: 5))
        let scopes = app.descendant(identifier: "approval.mcpScopes")
        XCTAssertTrue(scopes.label.contains("本会话允许"))
        XCTAssertTrue(scopes.label.contains("始终允许此工具"))
        let arguments = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'fixture-arguments'"))
        XCTAssertFalse(arguments.firstMatch.exists)
        XCTAssertTrue(approveOnce.isHittable && reject.isHittable && options.isHittable)
        assertMinimumTouchTarget(approveOnce, named: "单次允许")
        assertMinimumTouchTarget(reject, named: "拒绝")
        assertMinimumTouchTarget(options, named: "更多授权选项")

        let confirm = app.descendant(identifier: "approval.confirmMCPTrust")
        for (identifier, scope) in [("approval.allowMCPForSession", "本会话允许"),
                                    ("approval.alwaysAllowMCPTool", "始终允许此工具")] {
            let action = app.descendant(identifier: identifier)
            XCTAssertFalse(action.exists)
            options.tap()
            XCTAssertTrue(action.waitForExistence(timeout: 5))
            assertMinimumTouchTarget(action, named: scope)
            XCTAssertFalse(confirm.exists)
            let selectionFrame = action.frame
            action.doubleTap()
            XCTAssertTrue(confirm.waitForExistence(timeout: 5), "连点授权范围不能提交决定")
            XCTAssertTrue(confirm.wait(for: \.isEnabled, toEqual: true, timeout: 5))
            XCTAssertTrue(confirm.isHittable)
            XCTAssertFalse(selectionFrame.intersects(confirm.frame), "确认键应避开上一页的授权范围")
            XCTAssertEqual(confirm.label, scope)
            let evidence = XCTAttachment(screenshot: app.screenshot())
            evidence.name = identifier + "-confirmation"
            evidence.lifetime = .keepAlways
            add(evidence)
            XCTAssertTrue(app.descendant(identifier: "approval.mcpScopeNotice").exists)
            app.descendant(identifier: "approval.cancelMCPTrust").tap()
            XCTAssertTrue(confirm.waitForNonExistence(timeout: 5))
            XCTAssertTrue(options.waitForExistence(timeout: 5))
            XCTAssertTrue(approveOnce.isEnabled && reject.isEnabled, "取消授权后保留本次审批")
        }
        XCTAssertEqual(app.state, .runningForeground, "展示完整 MCP 信任选项后 App 应保持前台运行")
    }

    func testComposerCameraAttachmentCanPresentAndCancel() throws {
        try openComposerIfNeeded()

        let addContent = app.descendant(identifier: "composer.addContent")
        XCTAssertTrue(addContent.waitForExistence(timeout: 10), "Composer 应保留原位置的加号入口")
        assertMinimumTouchTarget(addContent, named: "加号")
        addContent.tap()

        let file = app.descendant(identifier: "composer.addContent.file")
        let camera = app.descendant(identifier: "composer.addContent.camera")
        let photos = app.descendant(identifier: "composer.addContent.photos")
        XCTAssertTrue(file.waitForExistence(timeout: 8), "添加内容面板应展示文件入口")
        XCTAssertTrue(camera.waitForExistence(timeout: 8), "添加内容面板应展示适合触控的相机入口")
        XCTAssertTrue(photos.waitForExistence(timeout: 8), "添加内容面板应展示照片入口")
        assertMinimumTouchTarget(file, named: "文件入口")
        assertMinimumTouchTarget(camera, named: "相机入口")
        assertMinimumTouchTarget(photos, named: "照片入口")

        installCameraPermissionMonitor()
        camera.tap()
        handleCameraPermissionIfPresented()

        let choosePhotos = firstExistingButton(labels: ["Choose Photos", "选择照片"], timeout: 2)
        if choosePhotos != nil {
            throw XCTSkip("当前设备已拒绝或限制相机权限；已验证降级提示，跳过系统相机取消操作")
        }

        let picker = app.descendant(identifier: "composer.cameraAttachmentPicker")
        // iPadOS 27 起系统相机的关闭按钮是「关闭」（标识 DismissButton），旧系统是「取消」（#678）。
        let cancel = firstExistingButton(labels: ["DismissButton", "Cancel", "取消"], timeout: 15)
        let pickerIsPresented = picker.exists || cancel != nil

        XCTAssertTrue(pickerIsPresented, "点击相机后应稳定展示系统相机界面")
        guard let cancel else {
            XCTFail("系统相机界面应提供取消按钮")
            return
        }
        cancel.tap()

        XCTAssertTrue(
            addContent.waitForExistence(timeout: 12),
            "取消拍摄后应回到 Composer，且加号位置保持不变"
        )
        XCTAssertEqual(app.state, .runningForeground, "取消拍摄后 App 应保持前台运行")
    }

    func testComposerFileImporterCanPresentAndCancel() throws {
        try openComposerIfNeeded()

        let addContent = app.descendant(identifier: "composer.addContent")
        XCTAssertTrue(addContent.waitForExistence(timeout: 10), "Composer 应保留原位置的加号入口")
        addContent.tap()

        let file = app.descendant(identifier: "composer.addContent.file")
        XCTAssertTrue(file.waitForExistence(timeout: 8), "添加内容面板应展示文件入口")
        assertMinimumTouchTarget(file, named: "文件入口")
        file.tap()

        guard let cancel = firstExistingButton(labels: ["Cancel", "取消"], timeout: 15) else {
            XCTFail("系统文件选择器应提供取消按钮")
            return
        }
        cancel.tap()

        XCTAssertTrue(
            addContent.waitForExistence(timeout: 12),
            "取消文件选择后应回到 Composer，且加号位置保持不变"
        )
        XCTAssertEqual(app.state, .runningForeground, "取消文件选择后 App 应保持前台运行")
    }

    func testComposerSkillPickerSupportsImmediateMultiSelectFromBothEntrances() throws {
        try openComposerIfNeeded()

        let addContent = app.descendant(identifier: "composer.addContent")
        XCTAssertTrue(addContent.waitForExistence(timeout: 10), "Composer 应展示加号入口")
        addContent.tap()

        let addContentSkill = app.descendant(identifier: "composer.addContent.skills")
        XCTAssertTrue(addContentSkill.waitForExistence(timeout: 8), "添加内容面板应展示 Skill 入口")
        addContentSkill.tap()

        let imagegen = app.descendant(identifier: "composer.skillPicker.row.imagegen")
        let swiftUI = app.descendant(identifier: "composer.skillPicker.row.swiftui-ui-patterns")
        let done = app.descendant(identifier: "composer.skillPicker.done")
        XCTAssertTrue(imagegen.waitForExistence(timeout: 8), "统一 Skill 面板应展示固定调试数据")
        XCTAssertTrue(swiftUI.waitForExistence(timeout: 4))
        XCTAssertTrue(done.waitForExistence(timeout: 4))
        assertMinimumTouchTarget(imagegen, named: "Skill 行")
        assertMinimumTouchTarget(done, named: "完成按钮")

        imagegen.tap()
        XCTAssertTrue(waitUntilSelected(imagegen), "勾选 Skill 后应立即生效")
        swiftUI.tap()
        XCTAssertTrue(waitUntilSelected(swiftUI), "同一面板应支持连续多选")
        imagegen.tap()
        XCTAssertTrue(waitUntilNotSelected(imagegen), "再次点击已选 Skill 应立即取消")
        done.tap()

        XCTAssertTrue(
            app.descendant(identifier: "composer.skillAttachment.swiftui-ui-patterns")
                .waitForExistence(timeout: 8),
            "完成关闭面板后，当前勾选应保留到附件条"
        )
        XCTAssertFalse(
            app.descendant(identifier: "composer.skillAttachment.imagegen").exists,
            "已经取消的 Skill 不应留在附件条"
        )

        // iPad 保留输入框上方的快捷入口；iPhone 设计上只通过加号进入。
        // 若当前布局有快捷入口，复用同一组行和即时多选语义再验证一次。
        let directSkill = app.descendant(identifier: "composer.skill")
        if directSkill.waitForExistence(timeout: 2), directSkill.isHittable {
            directSkill.tap()
            let directImagegen = app.descendant(identifier: "composer.skillPicker.row.imagegen")
            let directSwiftUI = app.descendant(identifier: "composer.skillPicker.row.swiftui-ui-patterns")
            XCTAssertTrue(directImagegen.waitForExistence(timeout: 8))
            XCTAssertTrue(waitUntilSelected(directSwiftUI), "两个入口必须读取同一组选中状态")
            directImagegen.tap()
            XCTAssertTrue(waitUntilSelected(directImagegen))
            app.descendant(identifier: "composer.skillPicker.done").tap()
            XCTAssertTrue(
                app.descendant(identifier: "composer.skillAttachment.imagegen")
                    .waitForExistence(timeout: 8),
                "快捷入口的选择也应写入同一附件条"
            )
        }

        XCTAssertEqual(app.state, .runningForeground, "连续选择和取消 Skill 后 App 应保持前台运行")
    }

    func testWorkspaceCharacterIconsRenderAndPickerCanOpen() throws {
        // 角色数随风格不同：《西游记》20 个，名画、三国等 10 个；默认风格在 #459 改成了名画。
        // 先切到《西游记》再验收，结束时恢复原风格，不永久改变设备上的偏好（#678）。
        let originalStyleID = try selectWorkspaceIconStyle("journey")
        defer {
            if let originalStyleID, originalStyleID != "journey" {
                dismissPresentedMenuOrPopover()
                _ = try? selectWorkspaceIconStyle(originalStyleID)
            }
        }
        // 角色图测试直接进入目标页，避免真机上恢复路由与底部栏布局差异造成误报。
        app.terminate()
        app.launchArguments.append("--debug-open-workspaces")
        app.launch()
        XCTAssertTrue(
            app.wait(for: .runningForeground, timeout: 25),
            "MimiRemote 应能直接进入工作区"
        )

        // 44pt 胶囊放不下卡片时代的三个可见操作；头像不再是独立按钮，
        // 换图标与 Git、移除目录一起降级到胶囊的长按菜单。
        let chips = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "workspace.card."))
        XCTAssertTrue(
            chips.firstMatch.waitForExistence(timeout: 15),
            "工作区应展示可切换的《西游记》角色胶囊"
        )
        assertMinimumTouchTarget(chips.firstMatch, named: "工作区项目胶囊")

        let workspaceScreenshot = XCTAttachment(screenshot: app.screenshot())
        workspaceScreenshot.name = "workspace-character-chips"
        workspaceScreenshot.lifetime = .keepAlways
        add(workspaceScreenshot)

        chips.firstMatch.press(forDuration: 1.0)
        let iconEntry = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "workspace.card.icon."))
            .firstMatch
        XCTAssertTrue(
            iconEntry.waitForExistence(timeout: 8),
            "长按胶囊应提供更换角色入口"
        )
        iconEntry.tap()

        let picker = app.descendant(identifier: "workspace.characterPicker")
        XCTAssertTrue(
            picker.waitForExistence(timeout: 10),
            "选择更换角色后应打开角色选择器"
        )

        let characterButtons = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "workspace.character."))
        XCTAssertEqual(characterButtons.count, 20, "角色选择器应完整展示 20 个角色")
        assertMinimumTouchTarget(characterButtons.firstMatch, named: "角色选择按钮")

        let pickerScreenshot = XCTAttachment(screenshot: app.screenshot())
        pickerScreenshot.name = "workspace-character-picker"
        pickerScreenshot.lifetime = .keepAlways
        add(pickerScreenshot)
    }

    func testWorkspaceKeepsGitInCardMenuOnlyAndHostSwitcherUsable() throws {
        try relaunchDirectlyIntoWorkspaces()

        XCTAssertFalse(app.descendant(identifier: "hostSwitcher.toolbar.menu").exists)
        let hostSwitcher = app.descendant(identifier: "hostSwitcher.sidebar.menu")
        let hasSidebar = UIDevice.current.userInterfaceIdiom == .pad && app.frame.width >= 860
        if hasSidebar && app.frame.width > app.frame.height {
            try enterWorkbenchIfNeeded()
            XCTAssertTrue(hostSwitcher.waitForExistence(timeout: 10), "横屏侧栏应保留主机切换入口")
            assertMinimumTouchTarget(hostSwitcher, named: "工作区主机切换入口")
            hostSwitcher.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1)).tap()
            let checkHostStatus = firstExistingButton(labels: ["检查主机状态", "Check Host Status"], timeout: 6)
            XCTAssertNotNil(checkHostStatus, "主机入口改色后仍应打开原有连接菜单")
            // 主机菜单从左上角的入口原位展开，会同时盖住入口本身和通用关闭位置（窗口 4%/8%），
            // 点在那里只会点中菜单标题行，后面的长按就落到菜单项上。改为点菜单外右侧中部的空白（#678）。
            app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.6)).tap()
            if let checkHostStatus {
                XCTAssertTrue(checkHostStatus.waitForNonExistence(timeout: 5), "主机菜单应能关闭")
            }
        } else {
            try openMacConnection()
            XCTAssertFalse(hostSwitcher.exists)
            let workspaces = app.descendant(identifier: hasSidebar ? "sidebar.workspaces" : "compactTab.workspaces")
            XCTAssertTrue(workspaces.waitForExistence(timeout: 8))
            workspaces.tap()
        }

        let openDirectory = app.descendant(identifier: "workspace.toolbar.openDirectory")
        XCTAssertTrue(openDirectory.waitForExistence(timeout: 8), "工作区顶栏应保留打开目录入口")
        assertMinimumTouchTarget(openDirectory, named: "打开目录入口")
        XCTAssertNil(
            firstExistingButton(labels: ["Git 变更", "Git changes"], timeout: 1),
            "工作区顶栏不应继续展示低频 Git 入口"
        )

        let projectID = "debug-sample-app"
        let chip = app.descendant(identifier: "workspace.card.\(projectID)")
        XCTAssertTrue(chip.waitForExistence(timeout: 10), "工作区应保留项目胶囊")
        assertMinimumTouchTarget(chip, named: "工作区项目胶囊")
        chip.press(forDuration: 1.0)

        let cardGit = firstExistingButton(labels: ["Git 变更", "Git changes"], timeout: 6)
        XCTAssertNotNil(cardGit, "低频 Git 能力应降级到项目胶囊的长按菜单，而不是被删除")
        cardGit?.tap()

        let gitPanel = app.navigationBars["sample-app"]
        XCTAssertTrue(gitPanel.waitForExistence(timeout: 8), "长按菜单应打开对应工作区的 Git 面板")
        gitPanel.buttons.firstMatch.tap()
    }

    func testWideIPadWorkspaceSessionDetailShowsWorkspaceBackButton() throws {
        try XCTSkipUnless(
            UIDevice.current.userInterfaceIdiom == .pad,
            "工作区宽屏返回按钮只在 iPad regular width 下验收。"
        )
        try relaunchDirectlyIntoWorkspaces()
        try rotate(to: .landscapeLeft)
        try skipUnlessRegularWorkbenchWidth("工作区宽屏返回按钮")

        let workspaceBrowser = app.descendant(identifier: "workspace.browser")
        XCTAssertTrue(workspaceBrowser.waitForExistence(timeout: 10), "工作区内容应保持可访问")

        let claudeRuntime = app.descendant(identifier: "workspace.sessions.runtime.claude")
        XCTAssertTrue(claudeRuntime.waitForExistence(timeout: 8), "工作区应提供 Claude Runtime 标签")
        claudeRuntime.tap()
        XCTAssertTrue(claudeRuntime.isSelected, "Claude Runtime 标签应进入选中态")

        let session = app.descendant(identifier: "workspace.session.debug-session-claude")
        XCTAssertTrue(scrollUntilHittable(session), "工作区应提供可点击的 Claude Debug 会话入口")
        session.tap()

        let workspaceBack = app.descendant(identifier: "sessionDetail.workspaceBack")
        XCTAssertTrue(
            workspaceBack.waitForExistence(timeout: 12),
            "宽屏从工作区进入会话详情后应展示显式返回按钮"
        )
        XCTAssertTrue(workspaceBack.isHittable, "工作区返回按钮应可直接点击")
        // 系统 toolbar 对 XCUI 暴露的是控件可见区域，不包含 SwiftUI 扩展后的 interaction shape；
        // 这里用真实点击与返回结果验证命中行为，避免把 36pt 的可见 frame 误判为点击热区。

        let showSidebar = app.descendant(identifier: "sidebar.show")
        if !showSidebar.waitForExistence(timeout: 2) {
            guard let collapseSidebar = firstExistingButton(
                labels: ["收起会话列表", "Collapse conversation list"],
                timeout: 5
            ) else {
                XCTFail("会话详情应能收起浮动侧栏以验证两个 leading 控件")
                return
            }
            collapseSidebar.tap()
            XCTAssertTrue(showSidebar.waitForExistence(timeout: 8), "收起侧栏后应展示恢复入口")
        }
        assertMinimumTouchTarget(showSidebar, named: "侧栏恢复入口")
        XCTAssertGreaterThanOrEqual(
            showSidebar.frame.minY,
            workspaceBack.frame.maxY + 8,
            "侧栏恢复入口不能覆盖工作区返回按钮"
        )

        workspaceBack.tap()
        XCTAssertTrue(
            workspaceBrowser.waitForExistence(timeout: 12),
            "点击返回后应回到工作区浏览器"
        )
        XCTAssertTrue(
            workspaceBack.waitForNonExistence(timeout: 8),
            "回到工作区后不应残留会话详情返回按钮"
        )
        XCTAssertTrue(claudeRuntime.isSelected, "返回工作区后应保留进入详情前的 Claude Runtime 标签")
        if showSidebar.exists {
            // 恢复共享的 SceneStorage 状态，避免影响后续 UI 用例。
            showSidebar.tap()
        }
    }

    /// #501：宽屏会话详情会替换工作区根视图，返回时必须回到进入前浏览的工作区，
    /// 不能落回列表第一项；横竖屏和侧栏收起展开也不能丢掉这份浏览选择。
    func testWideIPadWorkspaceSessionReturnRestoresSourceWorkspace() throws {
        try XCTSkipUnless(
            UIDevice.current.userInterfaceIdiom == .pad,
            "工作区宽屏详情返回只在 iPad regular width 下验收。"
        )
        try relaunchDirectlyIntoWorkspaces()

        let first = (workspaceID: "debug-mimi-demo", sessionID: "debug-session-layout")
        let second = (workspaceID: "debug-sample-app", sessionID: "debug-session-workspace")
        for (orientation, name) in [
            (UIDeviceOrientation.landscapeLeft, "landscape"),
            (.portrait, "portrait")
        ] {
            try rotate(to: orientation)
            try skipUnlessRegularWorkbenchWidth("宽屏工作区详情返回")
            // 非首个工作区进入详情再返回；随后换到首个工作区，确认每次恢复的都是对应来源。
            openWorkspaceSessionAndReturn(source: second, other: first, context: "\(name)-second")
            openWorkspaceSessionAndReturn(source: first, other: second, context: "\(name)-first")
            openWorkspaceSessionAndReturn(source: second, other: first, context: "\(name)-second-again")
        }

        // 浏览选择不跟随横竖屏切换或侧栏收起展开重置。
        try rotate(to: .landscapeLeft)
        assertWorkspaceBrowsing(second, other: first, context: "rotate-landscape")
        guard let collapseSidebar = firstExistingButton(
            labels: ["收起会话列表", "Collapse conversation list"],
            timeout: 5
        ) else {
            XCTFail("宽屏工作区应能收起浮动侧栏")
            return
        }
        collapseSidebar.tap()
        let showSidebar = app.descendant(identifier: "sidebar.show")
        XCTAssertTrue(showSidebar.waitForExistence(timeout: 8), "收起侧栏后应展示恢复入口")
        assertWorkspaceBrowsing(second, other: first, context: "sidebar-collapsed")
        showSidebar.tap()
        XCTAssertTrue(showSidebar.waitForNonExistence(timeout: 8), "展开侧栏后恢复入口应消失")
        assertWorkspaceBrowsing(second, other: first, context: "sidebar-expanded")
        try rotate(to: .portrait)
        assertWorkspaceBrowsing(second, other: first, context: "rotate-portrait")
    }

    private func openWorkspaceSessionAndReturn(
        source: (workspaceID: String, sessionID: String),
        other: (workspaceID: String, sessionID: String),
        context: String
    ) {
        let chip = app.descendant(identifier: "workspace.card.\(source.workspaceID)")
        XCTAssertTrue(chip.waitForExistence(timeout: 10), "\(context)：应展示来源工作区胶囊")
        chip.tap()
        assertWorkspaceBrowsing(source, other: other, context: "\(context)-before")

        app.descendant(identifier: "workspace.session.\(source.sessionID)").tap()
        let workspaceBack = app.descendant(identifier: "sessionDetail.workspaceBack")
        XCTAssertTrue(workspaceBack.waitForExistence(timeout: 12), "\(context)：应进入会话详情")
        workspaceBack.tap()
        XCTAssertTrue(workspaceBack.waitForNonExistence(timeout: 8), "\(context)：应回到工作区")
        assertWorkspaceBrowsing(source, other: other, context: "\(context)-after")
    }

    /// 胶囊选中态和分页正文必须同时停在来源工作区：只看胶囊无法发现正文仍停在第一页。
    private func assertWorkspaceBrowsing(
        _ source: (workspaceID: String, sessionID: String),
        other: (workspaceID: String, sessionID: String),
        context: String
    ) {
        let chip = app.descendant(identifier: "workspace.card.\(source.workspaceID)")
        let otherChip = app.descendant(identifier: "workspace.card.\(other.workspaceID)")
        let session = app.descendant(identifier: "workspace.session.\(source.sessionID)")
        let otherSession = app.descendant(identifier: "workspace.session.\(other.sessionID)")
        XCTAssertTrue(waitFor(chip, "exists == true AND selected == true"), "\(context)：来源工作区应保持选中")
        XCTAssertTrue(waitFor(session, "hittable == true"), "\(context)：正文应显示来源工作区的会话")
        // 回退发生在返回后的下一轮布局；稍等后再确认没有被重置到另一项。
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        XCTAssertTrue(chip.isSelected, "\(context)：来源工作区选择不应被重置")
        XCTAssertFalse(otherChip.isSelected, "\(context)：另一工作区不应被选中")
        XCTAssertTrue(session.isHittable, "\(context)：分页不应跳回其他工作区")
        XCTAssertFalse(otherSession.exists && otherSession.isHittable, "\(context)：不应显示其他工作区的会话")
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "workspace-return-\(context)"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    private func waitFor(_ element: XCUIElement, _ format: String, timeout: TimeInterval = 8) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: format), object: element)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    func testSelectedWorkspaceRemoveDirectoryConfirmationAnchorsToCardAcrossIPadLayouts() throws {
        try XCTSkipUnless(
            UIDevice.current.userInterfaceIdiom == .pad,
            "目录移除确认的 popover 锚点只在 iPad regular width 下验收。"
        )
        try relaunchDirectlyIntoWorkspaces()

        let projectID = "debug-mimi-demo"
        for (orientation, attachmentName) in [
            (UIDeviceOrientation.landscapeLeft, "landscape-sidebar"),
            (.portrait, "portrait")
        ] {
            try rotate(to: orientation)

            let source = app.descendant(identifier: "workspace.card.\(projectID)")
            XCTAssertTrue(source.waitForExistence(timeout: 10), "旋转后工作区项目胶囊应保持可见")
            XCTAssertTrue(source.isSelected, "当前选中的工作区应保持选中状态")
            assertMinimumTouchTarget(source, named: "工作区项目胶囊")
            source.press(forDuration: 1.0)

            let request = app.descendant(identifier: "workspace.remove.request.\(projectID)")
            XCTAssertTrue(request.waitForExistence(timeout: 6), "当前选中工作区的长按菜单应提供移除目录入口")
            request.tap()

            let confirmation = app.descendant(identifier: "workspace.remove.confirm.\(projectID)")
            XCTAssertTrue(confirmation.waitForExistence(timeout: 8), "移除目录后应展示系统确认弹窗")
            assertPopover(confirmation, isAnchoredNear: source)

            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.name = "workspace-remove-confirmation-\(attachmentName)"
            screenshot.lifetime = .keepAlways
            add(screenshot)

            dismissPresentedMenuOrPopover()
            XCTAssertTrue(
                confirmation.waitForNonExistence(timeout: 6),
                "点击弹窗外部应取消移除并关闭确认弹窗"
            )
            XCTAssertTrue(source.exists, "取消后工作区仍应保留在列表中")
        }

        let source = app.descendant(identifier: "workspace.card.\(projectID)")
        source.press(forDuration: 1.0)
        let request = app.descendant(identifier: "workspace.remove.request.\(projectID)")
        XCTAssertTrue(request.waitForExistence(timeout: 6))
        request.tap()
        let confirmation = app.descendant(identifier: "workspace.remove.confirm.\(projectID)")
        XCTAssertTrue(confirmation.waitForExistence(timeout: 8))
        confirmation.tap()

        XCTAssertTrue(
            source.waitForNonExistence(timeout: 8),
            "确认后应从当前工作区列表移除选中的 Debug 样例目录"
        )
    }

    func testWorkspaceIconStyleSwitchesAcrossWorldArtEmojiAndJourney() throws {
        // 直接进入工作区，避免恢复到会话详情时底部设置入口不在可访问性树中。
        app.terminate()
        app.launchArguments.append("--debug-open-workspaces")
        app.launch()
        XCTAssertTrue(
            app.wait(for: .runningForeground, timeout: 25),
            "MimiRemote 应能直接进入工作区"
        )

        try enterWorkbenchIfNeeded()
        try openWorkspaceAppearanceSettings()

        let picker = app.descendant(identifier: "settings.workspaceIconStyle")
        XCTAssertTrue(picker.waitForExistence(timeout: 8), "外观设置应展示工作区图标风格")
        assertMinimumTouchTarget(picker, named: "工作区图标风格")

        let expectedStyleIdentifiers = Self.workspaceStyleIdentifiers
        var optionFrames: [CGRect] = []
        var originalStyleID: String?
        for styleID in expectedStyleIdentifiers {
            guard let option = scrollToWorkspaceStyleOption(styleID, in: picker) else {
                XCTFail("工作区图标风格应能横向滑动到 \(styleID)")
                return
            }
            assertMinimumTouchTarget(option, named: "\(styleID) 风格选项")
            optionFrames.append(option.frame)
            if isSelected(option) {
                originalStyleID = styleID
            }
        }
        assertWorkspaceStylePickerUsesAdaptiveRows(optionFrames)

        guard let originalStyleID else {
            XCTFail("工作区图标风格应有且只有一个当前选项")
            return
        }

        guard let worldArt = scrollToWorkspaceStyleOption("worldArt", in: picker) else {
            XCTFail("工作区图标风格应提供画作")
            return
        }
        worldArt.tap()
        XCTAssertTrue(waitUntilSelected(worldArt), "选择画作后应立即保存")
        try relaunchDirectlyIntoWorkspaces()

        let artChips = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "workspace.card."))
        XCTAssertTrue(artChips.firstMatch.waitForExistence(timeout: 15), "工作区应展示名画图标胶囊")
        artChips.firstMatch.press(forDuration: 1.0)
        let artIconEntry = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "workspace.card.icon."))
            .firstMatch
        XCTAssertTrue(artIconEntry.waitForExistence(timeout: 8), "画作主题仍应提供更换作品入口")
        artIconEntry.tap()

        let artPicker = app.descendant(identifier: "workspace.characterPicker")
        XCTAssertTrue(artPicker.waitForExistence(timeout: 10), "画作主题应打开作品选择器")
        let expectedArtworkIDs = [
            "art-van-gogh-self-portrait",
            "art-great-wave",
            "art-manet-boating",
            "art-degas-dancing-class",
            "art-view-of-toledo",
            "art-death-of-socrates",
            "art-vermeer-water-pitcher",
            "art-madame-x",
            "art-washington-crossing-delaware",
            "art-springtime"
        ]
        for artworkID in expectedArtworkIDs {
            XCTAssertTrue(
                app.descendant(identifier: "workspace.character.\(artworkID)")
                    .waitForExistence(timeout: 5),
                "画作选择器应展示 \(artworkID)"
            )
        }
        let artworkButtons = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "workspace.character.art-"))
        XCTAssertEqual(artworkButtons.count, 10, "画作选择器应完整展示 10 幅作品")

        let artPickerScreenshot = XCTAttachment(screenshot: app.screenshot())
        artPickerScreenshot.name = "workspace-world-art-picker"
        artPickerScreenshot.lifetime = .keepAlways
        add(artPickerScreenshot)

        try relaunchDirectlyIntoWorkspaces()
        try openWorkspaceAppearanceSettings()
        let emojiPicker = app.descendant(identifier: "settings.workspaceIconStyle")
        guard let emoji = scrollToWorkspaceStyleOption("emoji", in: emojiPicker) else {
            XCTFail("工作区图标风格应提供 Emoji")
            return
        }
        emoji.tap()
        XCTAssertTrue(waitUntilSelected(emoji), "选择 Emoji 后应立即保存")
        try relaunchDirectlyIntoWorkspaces()
        try openWorkspaceAppearanceSettings()
        let persistedEmojiPicker = app.descendant(identifier: "settings.workspaceIconStyle")
        guard let persistedEmoji = scrollToWorkspaceStyleOption("emoji", in: persistedEmojiPicker) else {
            XCTFail("重新进入设置后应仍能找到 Emoji 选项")
            return
        }
        XCTAssertTrue(isSelected(persistedEmoji), "重启后应保留 Emoji 风格")
        guard let currentJourney = scrollToWorkspaceStyleOption("journey", in: persistedEmojiPicker) else {
            XCTFail("重新进入设置后应仍能找到《西游记》选项")
            return
        }
        currentJourney.tap()
        XCTAssertTrue(waitUntilSelected(currentJourney), "选择《西游记》后应立即保存")
        try relaunchDirectlyIntoWorkspaces()
        try openWorkspaceAppearanceSettings()
        let persistedJourneyPicker = app.descendant(identifier: "settings.workspaceIconStyle")
        guard let persistedJourney = scrollToWorkspaceStyleOption(
            "journey",
            in: persistedJourneyPicker
        ) else {
            XCTFail("重新进入设置后应仍能找到《西游记》选项")
            return
        }
        XCTAssertTrue(isSelected(persistedJourney), "重启后应保留《西游记》风格")

        // 真机测试不应永久改变用户原来的视觉偏好；不只恢复 Emoji，也覆盖其他主题。
        guard let originalStyle = scrollToWorkspaceStyleOption(
            originalStyleID,
            in: persistedJourneyPicker
        ) else {
            XCTFail("测试结束时应找到原图标风格")
            return
        }
        originalStyle.tap()
        XCTAssertTrue(waitUntilSelected(originalStyle), "测试结束时应恢复原图标风格")
    }

    private func assertWorkspaceStylePickerUsesAdaptiveRows(_ frames: [CGRect]) {
        XCTAssertEqual(frames.count, 8)
        guard frames.count == 8 else { return }

        var rowCenters: [CGFloat] = []
        for frame in frames where !rowCenters.contains(where: { abs($0 - frame.midY) <= 2 }) {
            rowCenters.append(frame.midY)
        }
        rowCenters.sort()
        XCTAssertTrue((1...2).contains(rowCenters.count), "图标风格应按可用宽度排列为一行或两行")
        if rowCenters.count == 2 {
            XCTAssertGreaterThan(rowCenters[1] - rowCenters[0], 44, "两行风格不应重叠")
        }
    }

    private static let workspaceStyleIdentifiers = [
        "journey",
        "threeKingdoms",
        "classicCharacters",
        "redChamber",
        "onePiece",
        "naruto",
        "worldArt",
        "emoji"
    ]

    /// 在外观设置里选中指定的工作区图标风格，返回原先选中的风格，供收尾恢复。
    private func selectWorkspaceIconStyle(_ styleID: String) throws -> String? {
        try enterWorkbenchIfNeeded()
        try openWorkspaceAppearanceSettings()
        let picker = app.descendant(identifier: "settings.workspaceIconStyle")
        XCTAssertTrue(picker.waitForExistence(timeout: 8), "外观设置应展示工作区图标风格")
        let original = Self.workspaceStyleIdentifiers.first { id in
            scrollToWorkspaceStyleOption(id, in: picker).map(isSelected) ?? false
        }
        guard let target = scrollToWorkspaceStyleOption(styleID, in: picker) else {
            XCTFail("工作区图标风格应提供 \(styleID)")
            return original
        }
        if !isSelected(target) {
            target.tap()
            XCTAssertTrue(waitUntilSelected(target), "选择 \(styleID) 后应立即保存")
        }
        return original
    }

    private func scrollToWorkspaceStyleOption(
        _ styleID: String,
        in picker: XCUIElement
    ) -> XCUIElement? {
        let option = app.descendant(
            identifier: "settings.workspaceIconStyle.option.\(styleID)"
        )
        if option.waitForExistence(timeout: 0.5), option.isHittable {
            return option
        }
        for _ in 0..<6 {
            picker.swipeLeft()
            if option.waitForExistence(timeout: 0.5), option.isHittable {
                return option
            }
        }
        for _ in 0..<6 {
            picker.swipeRight()
            if option.waitForExistence(timeout: 0.5), option.isHittable {
                return option
            }
        }
        return nil
    }

    private func presentQRScanner() throws {
        installCameraPermissionMonitor()

        // 扫码页关闭后会回到连接管理页。优先复用当前页面的入口，避免为了第二次
        // 拉起扫码器又退回工作台并重新进入设置，降低实体机导航差异带来的误报。
        let currentConnectionScan = app.descendant(identifier: "settings.connection.scanQRCode")
        if currentConnectionScan.exists, currentConnectionScan.isHittable {
            currentConnectionScan.tap()
        } else {
            try enterWorkbenchIfNeeded()
            try openConnectionSettings()
            openAddComputerIfNeeded()
            let scan = app.descendant(identifier: "settings.connection.scanQRCode")
            XCTAssertTrue(scrollUntilHittable(scan, maximumSwipes: 4), "添加电脑页应提供二维码扫码入口")
            scan.tap()
        }

        handleCameraPermissionIfPresented()
        XCTAssertTrue(
            app.descendant(identifier: "qrScanner.close").waitForExistence(timeout: 15),
            "首次点击扫码后扫码页应保持展示，不能拉起相机后立刻收回"
        )
    }

    private func assertScannerRemainsPresented() {
        let close = app.descendant(identifier: "qrScanner.close")
        let disappearance = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: close
        )
        let result = XCTWaiter.wait(
            for: [disappearance],
            timeout: 2.5
        )
        XCTAssertEqual(result, .timedOut, "扫码页至少应稳定展示 2.5 秒")
        XCTAssertTrue(close.exists, "相机初始化后扫码页不应自动消失")
        XCTAssertEqual(app.state, .runningForeground)
    }

    private func installCameraPermissionMonitor() {
        addUIInterruptionMonitor(withDescription: "Camera permission") { alert in
            let allowButtons = ["Allow", "允许", "Allow While Using App", "使用 App 时允许"]
                .map { alert.buttons[$0] }
            if let button = allowButtons.first(where: \.exists) {
                button.tap()
                return true
            }
            return false
        }
    }

    private func handleCameraPermissionIfPresented() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let alert = springboard.alerts.firstMatch
        guard alert.waitForExistence(timeout: 6) else {
            return
        }
        let allowButtons = ["Allow", "允许", "Allow While Using App", "使用 App 时允许"]
            .map { alert.buttons[$0] }
        guard let button = allowButtons.first(where: \.exists) else {
            XCTFail("相机权限弹窗出现后应提供允许按钮")
            return
        }
        button.tap()
    }

    private func assertMinimumTouchTarget(
        _ element: XCUIElement,
        named name: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        // 真机读取的是系统最终命中矩形，可同时覆盖 SwiftUI 内容形状和平台适配结果。
        XCTAssertGreaterThanOrEqual(element.frame.width, 44, "\(name)宽度应至少为 44pt", file: file, line: line)
        XCTAssertGreaterThanOrEqual(element.frame.height, 44, "\(name)高度应至少为 44pt", file: file, line: line)
    }

    private func assertCompactModelPickerFitsWindow(
        _ modelPicker: XCUIElement,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let windowFrame = app.windows.firstMatch.frame
        guard min(windowFrame.width, windowFrame.height) < 600 else {
            return
        }
        // 标准字号的 Picker 为 132/184/236pt；辅助功能字号会随 large detent
        // 增长并在内部滚动。系统没有把 adapted sheet 暴露为 XCUIElement，
        // 因此用 Picker 到窗口底部的剩余区域守住“不超过一行空白”的用户结果。
        let maximumUnusedHeight: CGFloat = 52
        XCTAssertLessThanOrEqual(
            windowFrame.maxY - modelPicker.frame.maxY,
            maximumUnusedHeight,
            "模型 Sheet 应贴合内容，不能在网格上下保留大面积空白",
            file: file,
            line: line
        )
    }

    private func assertPopover(
        _ confirmation: XCUIElement,
        isAnchoredNear source: XCUIElement,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let windowFrame = app.windows.firstMatch.frame
        let confirmationFrame = confirmation.frame
        let sourceFrame = source.frame

        XCTAssertGreaterThanOrEqual(confirmationFrame.minX, windowFrame.minX, file: file, line: line)
        XCTAssertLessThanOrEqual(confirmationFrame.maxX, windowFrame.maxX, file: file, line: line)
        XCTAssertGreaterThanOrEqual(confirmationFrame.minY, windowFrame.minY, file: file, line: line)
        XCTAssertLessThanOrEqual(confirmationFrame.maxY, windowFrame.maxY, file: file, line: line)
        // 系统确认按钮与 source rect 的中心应保持在一个 popover 宽度内；
        // 旧实现挂在整页根视图时，两者会横跨主内容与左侧会话栏。
        XCTAssertLessThanOrEqual(
            abs(confirmationFrame.midX - sourceFrame.midX),
            max(confirmationFrame.width, 360),
            "确认弹窗必须锚定在对应卡片操作入口附近",
            file: file,
            line: line
        )
    }

    private func openComposerIfNeeded() throws {
        let options = app.descendant(identifier: "composer.options")
        if options.waitForExistence(timeout: 4) { return }
        let editor = app.descendant(identifier: "composer.textInput")
        if editor.exists && editor.isHittable {
            editor.tap()
            XCTAssertTrue(options.waitForExistence(timeout: 5))
            return
        }

        try enterWorkbenchIfNeeded()
        let sessionRows = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "sessions.row."))
        guard sessionRows.firstMatch.waitForExistence(timeout: 25) else {
            throw XCTSkip("当前设备没有可打开的样例会话，跳过 Composer 真机状态回归")
        }
        sessionRows.firstMatch.tap()
        if !options.waitForExistence(timeout: 2), editor.waitForExistence(timeout: 5) {
            editor.tap()
        }
        XCTAssertTrue(
            options.waitForExistence(timeout: 25),
            "打开样例会话后应进入 Composer"
        )
    }

    private func enterWorkbenchIfNeeded() throws {
        if workbenchSettingsEntry.waitForExistence(timeout: 3) {
            return
        }
        // iPad 的 NavigationSplitView 可能在启动后默认收起侧栏；先展开侧栏，
        // 才能访问侧栏底部的设置入口，避免把正常工作台误判为不可测试。
        if let showSidebar = firstExistingButton(
            labels: ["显示边栏", "Show Sidebar"],
            timeout: 2
        ), showSidebar.isHittable {
            showSidebar.tap()
            if workbenchSettingsEntry.waitForExistence(timeout: 8) {
                return
            }
        }
        if app.descendant(identifier: "composer.options").exists {
            let back = app.navigationBars.buttons.firstMatch
            if back.waitForExistence(timeout: 3), back.isHittable {
                back.tap()
                if workbenchSettingsEntry.waitForExistence(timeout: 8) {
                    return
                }
            }
        }
        let debugEntry = app.descendant(identifier: "settings.debugEnterWorkbench")
        guard scrollUntilHittable(debugEntry, maximumSwipes: 10) else {
            throw XCTSkip("当前页面既不是工作台，也没有 Debug 进入工作台入口")
        }
        debugEntry.tap()
        XCTAssertTrue(
            workbenchSettingsEntry.waitForExistence(timeout: 15),
            "Debug 入口应进入工作台"
        )
    }

    private func openSettings() throws {
        if app.descendant(identifier: "settings.tokenUsage").exists {
            return
        }
        if !workbenchSettingsEntry.exists,
           let showSidebar = firstExistingButton(
               labels: ["显示边栏", "Show Sidebar"],
               timeout: 2
           ),
           showSidebar.isHittable {
            showSidebar.tap()
            _ = workbenchSettingsEntry.waitForExistence(timeout: 8)
        }
        let settings = workbenchSettingsEntry
        guard settings.waitForExistence(timeout: 8) else {
            throw XCTSkip("工作台未展示设置入口")
        }
        settings.tap()
        XCTAssertTrue(
            app.descendant(identifier: "settings.tokenUsage").waitForExistence(timeout: 12),
            "设置页应正常打开"
        )
    }

    private func openWorkspaceAppearanceSettings() throws {
        try openSettings()
        let appearance = app.descendant(identifier: "settings.appearance")
        XCTAssertTrue(scrollUntilHittable(appearance), "设置页应提供外观入口")
        appearance.tap()
        XCTAssertTrue(
            app.descendant(identifier: "settings.workspaceIconStyle").waitForExistence(timeout: 8),
            "外观页应展示工作区图标风格选择器"
        )
    }

    private func relaunchDirectlyIntoWorkspaces() throws {
        app.terminate()
        if !app.launchArguments.contains("--debug-open-workspaces") {
            app.launchArguments.append("--debug-open-workspaces")
        }
        app.launch()
        XCTAssertTrue(
            app.wait(for: .runningForeground, timeout: 25),
            "MimiRemote 应能重新进入工作区"
        )
        let workspaceCards = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "workspace.card."))
        XCTAssertTrue(
            workspaceCards.firstMatch.waitForExistence(timeout: 15),
            "重新进入工作区后应展示工作区胶囊"
        )
    }

    private func selectMode(identifier: String) throws {
        let options = app.descendant(identifier: "composer.options")
        XCTAssertTrue(options.waitForExistence(timeout: 8))
        options.tap()
        let mode = app.descendant(identifier: identifier)
        guard mode.waitForExistence(timeout: 5) else {
            throw XCTSkip("当前系统未向 UI Automation 暴露发送模式菜单项")
        }
        mode.tap()
        XCTAssertEqual(app.state, .runningForeground)
    }

    private func assertModeSelected(expectedValues: Set<String>) {
        let options = app.descendant(identifier: "composer.options")
        XCTAssertTrue(options.waitForExistence(timeout: 10), "旋转后 Composer 工具栏不应消失")
        guard let value = options.value as? String else {
            XCTFail("旋转后发送模式入口应暴露当前模式")
            return
        }
        XCTAssertTrue(
            !expectedValues.isDisjoint(with: value.components(separatedBy: " · ")),
            "旋转后发送模式选择应保留，实际值：\(value)"
        )
    }

    /// 系统模拟旋转在部分 iPadOS 27 beta 真机上不可靠：屏幕不转，App 被缩进一个小窗口
    ///（#678 在 iPad mini 上实测 585×744）。此时后续的坐标与布局断言都没有意义，
    /// 直接跳过并写明实测窗口，而不是报成产品失败。
    private func rotate(to orientation: UIDeviceOrientation) throws {
        XCUIDevice.shared.orientation = orientation
        XCTAssertTrue(
            app.windows.firstMatch.waitForExistence(timeout: 8),
            "旋转后主窗口应继续存在"
        )
        guard orientation.isLandscape || orientation.isPortrait else { return }
        let deadline = Date().addingTimeInterval(4)
        var frame = app.frame
        repeat {
            frame = app.frame
            if (frame.width > frame.height) == orientation.isLandscape { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline
        throw XCTSkip(
            "系统模拟旋转未生效：请求\(orientation.isLandscape ? "横屏" : "竖屏")，"
                + "App 窗口 \(Int(frame.width))×\(Int(frame.height))pt"
        )
    }

    private func scrollUntilHittable(
        _ element: XCUIElement,
        maximumSwipes: Int = 8
    ) -> Bool {
        if element.waitForExistence(timeout: 3), element.isHittable {
            return true
        }
        // 设置页使用 Form。手势只交给当前列表，避免在 iPad Sheet 边缘对整个
        // Application 滑动时被系统解释为模态交互手势。
        let settingsList = app.collectionViews.firstMatch
        for _ in 0..<maximumSwipes {
            if settingsList.exists {
                let start = settingsList.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.5, dy: 0.74)
                )
                let end = settingsList.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.5, dy: 0.48)
                )
                start.press(forDuration: 0.05, thenDragTo: end)
            } else {
                app.swipeUp()
            }
            if element.exists, element.isHittable {
                return true
            }
        }
        return element.exists && element.isHittable
    }

    private func isSelected(_ element: XCUIElement) -> Bool {
        guard let value = element.value as? String else {
            return false
        }
        return selectedValues.contains(value)
    }

    private func waitUntilSelected(_ element: XCUIElement) -> Bool {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(
                block: { object, _ in
                    guard let candidate = object as? XCUIElement else { return false }
                    return self.isSelected(candidate)
                }
            ),
            object: element
        )
        return XCTWaiter.wait(for: [expectation], timeout: 6) == .completed
    }

    private func waitUntilNotSelected(_ element: XCUIElement) -> Bool {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(
                block: { object, _ in
                    guard let candidate = object as? XCUIElement else { return false }
                    return candidate.exists && !self.isSelected(candidate)
                }
            ),
            object: element
        )
        return XCTWaiter.wait(for: [expectation], timeout: 6) == .completed
    }

    private func waitUntilLabelContains(_ element: XCUIElement, text: String) -> Bool {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND label CONTAINS[c] %@", text),
            object: element
        )
        return XCTWaiter.wait(for: [expectation], timeout: 6) == .completed
    }

    private func waitForFreshButtonHorizontalPosition(
        labels: [String],
        maxX expectedMaxX: CGFloat,
        accuracy: CGFloat,
        timeout: TimeInterval = 6
    ) -> Bool {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(
                block: { _, _ in
                    // 每轮重新构造查询，避免 XCUIElement 句柄缓存动画前的 frame。
                    for label in labels {
                        let candidate = self.app.buttons[label]
                        if candidate.exists,
                           abs(candidate.frame.maxX - expectedMaxX) <= accuracy {
                            return true
                        }
                    }
                    return false
                }
            ),
            object: app
        )
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    /// 容器窄于 860pt（`WorkbenchSidebarSurfaceMetrics.minimumContainerWidth`）时 App 走紧凑四 Tab，
    /// 没有浮动侧栏和独立 Inspector 入口；iPad mini 竖屏 744pt 就在这一档（#678）。
    /// 跳过原因带上实测宽度：系统模拟旋转异常时窗口会缩成一小块，也能一眼看出来。
    private func skipUnlessRegularWorkbenchWidth(_ feature: String) throws {
        let width = app.frame.width
        try XCTSkipUnless(
            width >= 860,
            "\(feature)需要 ≥860pt 的非紧凑布局，当前窗口宽 \(Int(width))pt"
        )
    }

    /// 紧凑布局用设备 Tab，宽屏用侧栏设备入口。
    private func openMacConnection() throws {
        try enterWorkbenchIfNeeded()
        let devicesTab = app.descendant(identifier: "compactTab.devices")
        if devicesTab.waitForExistence(timeout: 3) {
            devicesTab.tap()
        } else {
            let devicesSidebar = app.descendant(identifier: "sidebar.devices")
            XCTAssertTrue(devicesSidebar.waitForExistence(timeout: 5), "侧栏应提供独立设备入口")
            devicesSidebar.tap()
        }
        XCTAssertTrue(
            app.descendant(identifier: "settings.devices.page").waitForExistence(timeout: 8),
            "应进入 Mac 连接页"
        )
    }

    /// 选项行是「容器 + 胶囊」（#402），容器本身不带 value；选中项看胶囊按钮的 isSelected（#678）。
    private func waitForSelectedOption(
        in row: XCUIElement,
        labeled labels: [String],
        timeout: TimeInterval = 6
    ) -> Bool {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(
                block: { object, _ in
                    guard let candidate = object as? XCUIElement, candidate.exists else {
                        return false
                    }
                    return labels.contains { label in
                        let option = candidate.buttons[label]
                        return option.exists && option.isSelected
                    }
                }
            ),
            object: row
        )
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    private func waitForControlValue(
        _ element: XCUIElement,
        containing expectedValues: [String],
        timeout: TimeInterval = 6
    ) -> Bool {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(
                block: { object, _ in
                    guard let candidate = object as? XCUIElement, candidate.exists else {
                        return false
                    }
                    let visibleValue = "\(candidate.value ?? "") \(candidate.label)"
                    return expectedValues.contains { visibleValue.contains($0) }
                }
            ),
            object: element
        )
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    private func dismissPresentedMenuOrPopover() {
        app.windows.firstMatch
            .coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: 0.08))
            .tap()
    }

    private func firstExistingButton(
        labels: [String],
        timeout: TimeInterval
    ) -> XCUIElement? {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if let button = labels
                .map({ app.buttons[$0] })
                .first(where: \.exists) {
                return button
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline
        return nil
    }

    private var workbenchSettingsEntry: XCUIElement {
        let compact = app.descendant(identifier: "compactTab.me")
        if compact.exists {
            return compact
        }
        // 紧凑底栏首次恢复路由时，系统偶尔先发布 label、下一帧才发布 identifier。
        // 使用同一系统 Tab 的双语 label 兜底，避免把可见“我的”入口误判为缺失。
        let compactByLabel = app.tabBars.buttons.matching(
            NSPredicate(format: "label IN %@", ["我的", "Me"])
        ).firstMatch
        if compactByLabel.exists {
            return compactByLabel
        }
        return app.descendant(identifier: "sidebar.me")
    }
}

private extension XCUIApplication {
    func descendant(identifier: String) -> XCUIElement {
        descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@", identifier))
            .firstMatch
    }
}
