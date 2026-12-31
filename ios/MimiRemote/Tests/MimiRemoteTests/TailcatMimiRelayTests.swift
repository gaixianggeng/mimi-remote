import XCTest
@testable import MimiRemote

@MainActor
extension TailcatExperimentRoutingTests {
    func testRelayStatusUsesActualRouteDuringTemporaryFallback() {
        for route in [ConnectionProfileRoute.lan, .tailscale, .https, .customTailcat] {
            XCTAssertEqual(ManagedConnectionDevicesView.currentRoute(
                profileRoute: .managedTailcat, tailcatEnabled: route.usesTailcat,
                tailcatState: .usingTemporaryRoute(route), fallbackRoute: .lan
            ), route)
        }
        XCTAssertEqual(ManagedConnectionDevicesView.currentRoute(
            profileRoute: .managedTailcat, tailcatEnabled: false,
            tailcatState: .disabled, fallbackRoute: .tailscale
        ), .tailscale)
        XCTAssertEqual(ManagedConnectionDevicesView.currentRoute(
            profileRoute: .managedTailcat, tailcatEnabled: true,
            tailcatState: .connected(endpoint: "http://127.0.0.1:49152"), fallbackRoute: .lan
        ), .managedTailcat)
        XCTAssertNil(ManagedConnectionDevicesView.currentRoute(
            profileRoute: nil, tailcatEnabled: false, tailcatState: .disabled, fallbackRoute: nil
        ))
    }

    func testRelayStatusDoesNotClaimPendingOrUnknownServiceIsActive() {
        for route in [ConnectionProfileRoute.lan, .tailscale, .https] {
            XCTAssertNil(ManagedConnectionDevicesView.currentChoice(route: route, savedChoice: .mimi))
        }
        XCTAssertEqual(ManagedConnectionDevicesView.currentChoice(route: .managedTailcat, savedChoice: .custom), .mimi)
        XCTAssertEqual(ManagedConnectionDevicesView.currentChoice(route: .customTailcat, savedChoice: .tailcatDefault), .tailcatDefault)
        XCTAssertEqual(ManagedConnectionDevicesView.currentChoice(route: .customTailcat, savedChoice: .custom), .custom)
        XCTAssertNil(ManagedConnectionDevicesView.currentChoice(route: .customTailcat, savedChoice: .mimi))
        XCTAssertNil(ManagedConnectionDevicesView.currentChoice(route: .customTailcat, savedChoice: nil))
    }

    /// 启用完成前实际还在走免费线路：页面要显示那一项，不能因为选了 Mimi 就变成「由电脑配置」。
    func testRelayStatusShowsFreeRouteUntilMimiIsActuallyEnabled() {
        XCTAssertEqual(
            ManagedConnectionDevicesView.currentChoice(route: .customTailcat, savedChoice: .mimi, freeChoice: .tailcatDefault),
            .tailcatDefault
        )
        XCTAssertEqual(
            ManagedConnectionDevicesView.currentChoice(route: .customTailcat, savedChoice: .mimi, freeChoice: .custom),
            .custom
        )
        XCTAssertEqual(
            ManagedConnectionDevicesView.currentChoice(route: .managedTailcat, savedChoice: .mimi, freeChoice: .tailcatDefault),
            .mimi
        )
    }

    func testMimiRowSeparatesEntitlementFromThisComputer() {
        func state(
            profile: ConnectionProfileRoute? = .customTailcat, current: ConnectionProfileRoute? = .customTailcat,
            connected: Bool = true, entitled: Bool = true, activating: Bool = false
        ) -> ManagedConnectionDevicesView.MimiRowState {
            ManagedConnectionDevicesView.mimiRowState(
                profileRoute: profile, currentRoute: current,
                connected: connected, entitled: entitled, activating: activating
            )
        }
        XCTAssertEqual(state(), .readyToEnable)
        XCTAssertEqual(state(entitled: false), .notActivated)
        XCTAssertEqual(state(activating: true), .activating)
        XCTAssertEqual(state(connected: false), .entitledWaitingForConnection)
        XCTAssertEqual(state(profile: nil, current: nil), .entitledWaitingForConnection)
        XCTAssertEqual(state(profile: .tailscale, current: .tailscale), .entitledWaitingForConnection, "Tailscale 不提供一键启用")
        XCTAssertEqual(state(profile: .managedTailcat, current: .managedTailcat), .enabled)
        XCTAssertEqual(state(profile: .managedTailcat, current: .customTailcat), .temporarilyFree, "临时回退不能显示已启用")
    }

    /// 「当前中转」只说这台手机实际走的线路，不把电脑上的选择或开通资格当成已经用上。
    func testCurrentRelayTitleReportsActualRoute() {
        func title(_ route: ConnectionProfileRoute?, _ saved: RelayServiceChoice?, _ free: RelayServiceChoice? = nil) -> String {
            ManagedConnectionDevicesView.currentRelayTitle(route: route, savedChoice: saved, freeChoice: free)
        }
        XCTAssertEqual(title(.tailscale, .mimi), L10n.text("ui.relay_not_needed"))
        XCTAssertEqual(title(.lan, nil), L10n.text("ui.relay_not_needed"))
        XCTAssertEqual(title(nil, nil), L10n.text("ui.not_connected"))
        XCTAssertEqual(title(.customTailcat, .tailcatDefault), RelayServiceChoice.tailcatDefault.title)
        XCTAssertEqual(title(.customTailcat, .mimi, .custom), RelayServiceChoice.custom.title, "选了 Mimi 但还没用上")
        XCTAssertEqual(title(.customTailcat, nil, .tailcatDefault), RelayServiceChoice.tailcatDefault.title, "旧二维码由电脑告知")
        XCTAssertEqual(title(.customTailcat, .mimi), L10n.text("ui.relay_free_status"), "没有信息时不猜默认还是自建")
        XCTAssertEqual(title(.customTailcat, nil), L10n.text("ui.relay_free_status"))
        XCTAssertEqual(title(.managedTailcat, .mimi, .tailcatDefault), RelayServiceChoice.mimi.title)
    }

    func testComputerSelectedMimiNoteOnlyAppliesToUnactivatedFreeRoute() {
        func shows(_ computer: RelayServiceChoice?, _ route: ConnectionProfileRoute?, entitled: Bool = false) -> Bool {
            ManagedConnectionDevicesView.computerSelectedMimiButNotActivated(
                computerChoice: computer, route: route, entitled: entitled
            )
        }
        XCTAssertTrue(shows(.mimi, .customTailcat))
        XCTAssertFalse(shows(.mimi, .customTailcat, entitled: true), "已开通会自动切换")
        XCTAssertFalse(shows(.mimi, .managedTailcat), "已经在用 Mimi")
        XCTAssertFalse(shows(.tailcatDefault, .customTailcat))
        XCTAssertFalse(shows(nil, .customTailcat))
        XCTAssertFalse(shows(.mimi, .tailscale))
    }

    /// 电脑改选 Mimi 时手机跟随一次；手机改回免费后，电脑没有新动作就不能把它切回去。
    func testPhoneFollowsComputerOnlyWhenSelectionBecomesMimi() throws {
        let fixture = try makeControllerFixture(startResults: [], managedProfile: true)
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let controller = fixture.controller
        func note(_ relay: RelayServiceChoice, free: RelayServiceChoice? = .tailcatDefault, id: String = "first") -> Bool {
            controller.noteComputerRelayChoice(ComputerRelayChoice(relay: relay, free: free), profileID: id)
        }
        XCTAssertFalse(note(.tailcatDefault), "默认不跟随")
        XCTAssertEqual(controller.lastFreeRelayChoice(profileID: "first"), .tailcatDefault)
        XCTAssertTrue(note(.mimi), "电脑改选 Mimi")
        XCTAssertFalse(note(.mimi), "同一次选择只跟随一次，手机改回免费后不会被切回去")
        XCTAssertFalse(note(.tailcatDefault))
        XCTAssertTrue(note(.mimi), "电脑重新选一次才算新的选择")
        XCTAssertTrue(note(.mimi, id: "second"), "第一次看到电脑已选 Mimi 也要跟随")
        XCTAssertFalse(note(.custom, free: .custom))
        XCTAssertEqual(controller.lastFreeRelayChoice(profileID: "first"), .custom)
        XCTAssertEqual(controller.computerRelayChoice(profileID: "first"), .custom)
        XCTAssertEqual(controller.computerRelayChoice(profileID: "second"), .mimi, "按电脑隔离")
        try controller.deleteProfileRoute(profileID: "first")
        XCTAssertNil(controller.computerRelayChoice(profileID: "first"))
    }

    func testRelayNoticeOnlyKeepsWhatTheRowCannotSay() {
        let visible = ManagedConnectionDevicesView.visibleRelayNotice
        XCTAssertNil(visible(nil, false))
        XCTAssertNil(visible(L10n.text("ui.relay_enabled"), false), "已启用由行本身表达")
        XCTAssertNil(visible(L10n.text("ui.relay_activating"), false))
        XCTAssertNil(visible("启用失败", true), "启用中不显示上一次的失败")
        XCTAssertEqual(visible("启用失败", false), "启用失败")
    }

    /// 刷新时 Store 会短暂回到检查中，已有权益的人不能每次进页都看到邀请码输入框闪一下。
    func testRefreshingKeepsShowingValidEntitlement() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func grant(expiresIn seconds: TimeInterval) -> ManagedConnectionEntitlementGrant {
            ManagedConnectionEntitlementGrant(
                entitlement: ManagedConnectionEntitlement(
                    id: "e", productID: ManagedConnectionProductID.betaRedemption, status: .active,
                    expiresAt: now.addingTimeInterval(seconds)
                ),
                token: "t", tokenExpiresAt: now.addingTimeInterval(60)
            )
        }
        let valid = grant(expiresIn: 3_600)
        for status in [ManagedConnectionEntitlementStore.Status.loading, .resolving] {
            XCTAssertEqual(
                ManagedConnectionSubscriptionView.displayStatus(status, grant: valid, now: now),
                .entitled(valid.entitlement)
            )
            XCTAssertEqual(ManagedConnectionSubscriptionView.displayStatus(status, grant: nil, now: now), status)
            XCTAssertEqual(
                ManagedConnectionSubscriptionView.displayStatus(status, grant: grant(expiresIn: -1), now: now), status
            )
        }
        XCTAssertEqual(ManagedConnectionSubscriptionView.displayStatus(.expired, grant: valid, now: now), .expired)
        XCTAssertEqual(ManagedConnectionSubscriptionView.displayStatus(.available, grant: nil, now: now), .available)
    }

    func testRelayActivationRequiresExplicitSelectionAndPreservesFreeChoice() {
        for route in [ConnectionProfileRoute.lan, .tailscale, .https, .customTailcat] {
            XCTAssertFalse(SessionStore.shouldAutomaticallyActivateRelay(route: route, connected: true, entitled: true))
            XCTAssertTrue(SessionStore.shouldAutomaticallyActivateRelay(route: route, connected: true, entitled: true, selectedMimi: true))
            XCTAssertFalse(SessionStore.shouldAutomaticallyActivateRelay(route: route, connected: false, entitled: true, selectedMimi: true))
            XCTAssertFalse(SessionStore.shouldAutomaticallyActivateRelay(route: route, connected: true, entitled: false, selectedMimi: true))
        }
        XCTAssertFalse(SessionStore.shouldAutomaticallyActivateRelay(route: nil, connected: true, entitled: true, selectedMimi: true))
        XCTAssertFalse(SessionStore.shouldAutomaticallyActivateRelay(route: .managedTailcat, connected: true, entitled: true, selectedMimi: true))
    }

    /// 选 Mimi 不能抹掉原来的免费线路，否则启用失败后页面说不清实际在用哪一项。
    func testChoosingMimiRemembersFreeChoiceUntilRouteIsRemoved() throws {
        let fixture = try makeControllerFixture(startResults: [], managedProfile: true)
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        fixture.controller.selectRelayService(.custom, profileID: "first")
        fixture.controller.selectRelayService(.mimi, profileID: "first")
        XCTAssertEqual(fixture.controller.relayServiceChoice(profileID: "first"), .mimi)
        XCTAssertEqual(fixture.controller.lastFreeRelayChoice(profileID: "first"), .custom)
        XCTAssertNil(fixture.controller.lastFreeRelayChoice(profileID: "second"), "按电脑隔离")
        fixture.controller.selectRelayService(nil, profileID: "first")
        XCTAssertNil(fixture.controller.lastFreeRelayChoice(profileID: "first"), "旧二维码清掉后不再猜测")
        fixture.controller.selectRelayService(.tailcatDefault, profileID: "first")
        try fixture.controller.deleteProfileRoute(profileID: "first")
        XCTAssertNil(fixture.controller.lastFreeRelayChoice(profileID: "first"))
    }

    /// 同一次运行里电脑切走再切回：上一次启用的去重不能挡住新的选择；手机改回免费后，电脑没动就不跟随。
    func testFollowingComputerClearsPreviousActivationAttempt() throws {
        let fixture = try makeControllerFixture(startResults: [], managedProfile: true)
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let controller = fixture.controller
        let sessions = SessionStore(
            appStore: fixture.store, conversationStore: ConversationStore(), logStore: LogStore(),
            tailcatExperimentController: controller,
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) }
        )
        func follow(_ relay: RelayServiceChoice) {
            sessions.followComputerRelayChoice(
                ComputerRelayChoice(relay: relay, free: .tailcatDefault), profileID: "managed-mac",
                route: .customTailcat, controller: controller
            )
        }
        follow(.tailcatDefault)
        sessions.mimiRelay.attemptKey = "managed-mac:entitlement"
        controller.selectRelayService(.tailcatDefault, profileID: "managed-mac")

        follow(.mimi)
        XCTAssertNil(sessions.mimiRelay.attemptKey, "电脑的新选择要能重新启用")
        XCTAssertEqual(controller.relayServiceChoice(profileID: "managed-mac"), .mimi)

        sessions.mimiRelay.attemptKey = "managed-mac:entitlement"
        controller.selectRelayService(.tailcatDefault, profileID: "managed-mac")
        follow(.mimi)
        XCTAssertEqual(sessions.mimiRelay.attemptKey, "managed-mac:entitlement", "定期查询到同一次选择不算新选择")
        XCTAssertEqual(controller.relayServiceChoice(profileID: "managed-mac"), .tailcatDefault, "手机改回免费后不能被查询切回 Mimi")
    }

    /// 手机发起的启用会把电脑切到 Mimi。电脑已离开 Mimi 时，还没成功的选择必须撤销，重试才不会把电脑切回去。
    func testComputerLeavingMimiWithdrawsPendingActivation() throws {
        let fixture = try makeControllerFixture(startResults: [], managedProfile: true)
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let controller = fixture.controller
        let sessions = SessionStore(
            appStore: fixture.store, conversationStore: ConversationStore(), logStore: LogStore(),
            tailcatExperimentController: controller,
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) }
        )
        func follow(_ relay: RelayServiceChoice, route: ConnectionProfileRoute = .customTailcat) {
            sessions.followComputerRelayChoice(
                ComputerRelayChoice(relay: relay, free: .tailcatDefault), profileID: "managed-mac",
                route: route, controller: controller
            )
        }
        follow(.tailcatDefault)
        follow(.mimi)
        XCTAssertEqual(controller.relayServiceChoice(profileID: "managed-mac"), .mimi)

        sessions.mimiRelay.task = Task {}
        follow(.tailcatDefault)
        XCTAssertEqual(controller.relayServiceChoice(profileID: "managed-mac"), .mimi, "启用进行中不打断")
        sessions.mimiRelay.task = nil

        follow(.mimi)
        follow(.tailcatDefault, route: .managedTailcat)
        XCTAssertEqual(controller.relayServiceChoice(profileID: "managed-mac"), .mimi, "已经在 Mimi 上不算待启用")

        follow(.mimi)
        sessions.mimiRelayNotice = "上一次启用失败"
        follow(.tailcatDefault)
        XCTAssertEqual(controller.relayServiceChoice(profileID: "managed-mac"), .tailcatDefault)
        XCTAssertNil(sessions.mimiRelayNotice, "撤销后不再留着上一次的报错")

        controller.selectRelayService(.mimi, profileID: "managed-mac")
        follow(.tailcatDefault)
        XCTAssertEqual(controller.relayServiceChoice(profileID: "managed-mac"), .mimi, "电脑没有离开 Mimi，这是用户在手机上点的启用")
    }

    /// 手机发起的启用会把电脑切到 Mimi。被明确拒绝后放弃这次选择，否则每次回前台都会再失败并再切一次（#984）。
    func testRejectedActivationAbandonsMimiSelection() async throws {
        URLProtocol.registerClass(ManagedUpgradeURLProtocol.self)
        defer { URLProtocol.unregisterClass(ManagedUpgradeURLProtocol.self) }
        ManagedUpgradeURLProtocol.configure { request in
            request.respond(status: 409, body: #"{"code":"tailcat_agents_disabled","error":"全部助手已关闭"}"#)
        }
        let fixture = try makeControllerFixture(startResults: [])
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        try await seedUpgradeProfile(fixture.store, endpoint: "http://127.0.0.1:9", dnsName: nil)
        let profileID = try XCTUnwrap(fixture.store.activeConnectionProfileID)
        fixture.controller.selectRelayService(.tailcatDefault, profileID: profileID)
        fixture.controller.selectRelayService(.mimi, profileID: profileID)
        let sessions = SessionStore(
            appStore: fixture.store, conversationStore: ConversationStore(), logStore: LogStore(),
            tailcatExperimentController: fixture.controller
        )

        sessions.activateMimiRelay()
        await sessions.mimiRelay.task?.value

        XCTAssertEqual(fixture.controller.relayServiceChoice(profileID: profileID), .tailcatDefault)
        XCTAssertEqual(
            sessions.mimiRelayNotice,
            L10n.format("ui.relay_activation_failed", L10n.text("ui.pairing_onboarding_no_enabled_assistant"))
        )
    }

    func testInvalidRelayActivationReceiptUsesRecoveryMessage() async throws {
        URLProtocol.registerClass(ManagedUpgradeURLProtocol.self)
        defer { URLProtocol.unregisterClass(ManagedUpgradeURLProtocol.self) }
        // 依次模拟缺少必需字段和回执不属于本次启用。两者都不能把内部错误拼进提示。
        for receipt in [#"{"state":"completed"}"#, #"{"id":"other","state":"pending"}"#] {
            ManagedUpgradeURLProtocol.configure { request in
                if request.request.url?.lastPathComponent == "rollback" {
                    request.respond(body: #"{"state":"rolled_back"}"#)
                } else {
                    request.respond(body: receipt)
                }
            }
            let fixture = try makeControllerFixture(startResults: [])
            defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
            try await seedUpgradeProfile(fixture.store, endpoint: "http://localhost:9")
            let sessions = SessionStore(
                appStore: fixture.store, conversationStore: ConversationStore(), logStore: LogStore(),
                tailcatExperimentController: fixture.controller
            )

            sessions.activateMimiRelay()
            await sessions.mimiRelay.task?.value

            XCTAssertEqual(
                sessions.mimiRelayNotice,
                L10n.format("ui.relay_activation_failed", L10n.text("ui.error_invalid_response"))
            )
            XCTAssertEqual(ManagedUpgradeURLProtocol.requests.last?.url?.lastPathComponent, "rollback")
        }
    }

    func testTransportFailureRollbackUsesNewRequestForRetry() async throws {
        URLProtocol.registerClass(ManagedUpgradeURLProtocol.self)
        defer { URLProtocol.unregisterClass(ManagedUpgradeURLProtocol.self) }
        ManagedUpgradeURLProtocol.configure { request in
            if request.request.url?.lastPathComponent == "rollback" {
                request.respond(body: #"{"state":"rolled_back"}"#)
            } else {
                // 系统取消传输会直接走 URLError 失败分支，不等待接口的 90 秒断网重试窗口。
                request.client?.urlProtocol(request, didFailWithError: URLError(.cancelled))
            }
        }
        let fixture = try makeControllerFixture(startResults: [])
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        try await seedUpgradeProfile(fixture.store, endpoint: "http://127.0.0.1:9", dnsName: nil)
        let sessions = SessionStore(
            appStore: fixture.store, conversationStore: ConversationStore(), logStore: LogStore(),
            tailcatExperimentController: fixture.controller
        )
        sessions.activateMimiRelay()
        await sessions.mimiRelay.task?.value
        XCTAssertEqual(
            sessions.mimiRelayNotice,
            L10n.format(
                "ui.relay_activation_failed",
                L10n.text("ui.managed_devices_pairing_network_error")
            )
        )
        sessions.activateMimiRelay()
        await sessions.mimiRelay.task?.value

        let requests = ManagedUpgradeURLProtocol.requests
        let activations = requests.filter { $0.url?.lastPathComponent == "managed-pairing-operations" }
        let ids = try activations.map { request -> String in
            let body = try XCTUnwrap(request.httpBody)
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: String])
            return try XCTUnwrap(payload["request_id"])
        }
        XCTAssertEqual(ids.count, 2)
        XCTAssertEqual(Set(ids).count, 2, "传输失败后已回滚的请求不能再次用于启用")
        XCTAssertEqual(requests.filter { $0.url?.lastPathComponent == "rollback" }.count, 2)
    }

    func testRelayActivationTimeoutUsesTimedOutRecoveryMessage() {
        XCTAssertEqual(
            SessionStore.mimiRelayActivationFailureReason(URLError(.timedOut)),
            L10n.text("ui.error_timed_out")
        )
    }

    func testCancelledActivationClearsRequestWithoutDeletingNextAttempt() async throws {
        URLProtocol.registerClass(ManagedUpgradeURLProtocol.self)
        defer { URLProtocol.unregisterClass(ManagedUpgradeURLProtocol.self) }
        let started = expectation(description: "activation accepted")
        ManagedUpgradeURLProtocol.configure { request in
            if request.request.url?.lastPathComponent == "rollback" {
                request.respond(body: #"{"state":"rolled_back"}"#)
            } else {
                started.fulfill()
            }
        }
        let fixture = try makeControllerFixture(startResults: [])
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        try await seedUpgradeProfile(fixture.store, endpoint: "http://127.0.0.1:9", dnsName: nil)
        let profileID = try XCTUnwrap(fixture.store.activeConnectionProfileID)
        let oldID = fixture.controller.relayActivationRequestID(profileID: profileID)
        let sessions = SessionStore(
            appStore: fixture.store, conversationStore: ConversationStore(), logStore: LogStore(),
            tailcatExperimentController: fixture.controller
        )
        sessions.activateMimiRelay()
        let task = try XCTUnwrap(sessions.mimiRelay.task)
        await fulfillment(of: [started], timeout: 3)
        sessions.cancelMimiRelay()
        let nextID = fixture.controller.relayActivationRequestID(profileID: profileID)
        XCTAssertNotEqual(nextID, oldID, "取消后可以立刻启动新操作")
        await task.value

        XCTAssertEqual(fixture.controller.relayActivationRequestID(profileID: profileID), nextID,
                       "旧回滚完成后不能清掉新操作")
        XCTAssertTrue(ManagedUpgradeURLProtocol.requests.contains { $0.url?.path.contains(oldID.uuidString) == true })
    }

    /// 重试会立刻发起启用，必须等电脑的选择查回来，否则电脑刚离开 Mimi 时会被切回去。
    func testPullToRefreshWaitsForComputerChoiceBeforeRetrying() async throws {
        let fixture = try makeControllerFixture(startResults: [], managedProfile: true)
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let sessions = SessionStore(
            appStore: fixture.store, conversationStore: ConversationStore(), logStore: LogStore(),
            tailcatExperimentController: fixture.controller,
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) }
        )
        let (gate, release) = AsyncStream<Void>.makeStream()
        sessions.mimiRelay.computerChoiceTask = Task { for await _ in gate {} }
        var retried = false
        let refresh = Task { @MainActor in
            await sessions.afterComputerRelayChoiceCheck { retried = true }
        }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(retried, "查询还没回来，不能重试")

        release.finish()
        await refresh.value
        XCTAssertTrue(retried)
    }

    func testRepeatUntilCancelledChecksAfterEachIntervalAndStopsWhenSleepIsCancelled() async {
        var sleeps: [Duration] = []
        var checks = 0
        await SessionStore.repeatUntilCancelled(every: .seconds(3), sleep: { interval in
            sleeps.append(interval)
            if sleeps.count == 3 { throw CancellationError() }
        }, action: { checks += 1 })
        XCTAssertEqual(sleeps, [.seconds(3), .seconds(3), .seconds(3)])
        XCTAssertEqual(checks, 2, "进入页面时已查询过一次，这里先等待；取消后不再查询")
    }

    func testRepeatUntilCancelledDoesNotCheckAfterPageLeaves() async {
        var checks = 0
        let task = Task { @MainActor in
            await SessionStore.repeatUntilCancelled(every: .seconds(3), sleep: { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }, action: { checks += 1 })
        }
        await task.value
        XCTAssertEqual(checks, 0, "等待结束时页面已离开，不能再发查询")
    }

    /// 改回免费是长期选择：下次启动也不回到 Mimi；免费地址保留，之后还能一键启用。
    func testSwitchToFreeRelayCommitsFreeRouteAndKeepsWayBack() async throws {
        let fixture = try makeControllerFixture(
            startResults: [.success("http://127.0.0.1:49152")], managedProfile: true
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        try fixture.tokenStore.saveFreeTailcatAddress("tailcat:free-backup", profileID: "managed-mac")
        fixture.controller.selectRelayService(.tailcatDefault, profileID: "managed-mac")
        fixture.controller.selectRelayService(.mimi, profileID: "managed-mac")
        let client = MockSessionStoreClient(projects: [makeProject(id: "proj_1")], sessions: [])
        let sessions = SessionStore(
            appStore: fixture.store, conversationStore: ConversationStore(), logStore: LogStore(),
            tailcatExperimentController: fixture.controller, clientFactory: { client }
        )

        let switched = await sessions.switchToFreeRelay()

        XCTAssertTrue(switched)
        XCTAssertEqual(fixture.store.activeConnectionProfile?.connectionRoute, .customTailcat, "必须写入档案，不是临时线路")
        XCTAssertEqual(sessions.projects.map(\.id), ["proj_1"], "提交会断开旧连接，切换后必须刷新")
        XCTAssertEqual(try fixture.tokenStore.loadTailcatAddress(profileID: "managed-mac"), "tailcat:free-backup")
        XCTAssertEqual(try fixture.tokenStore.loadFreeTailcatAddress(profileID: "managed-mac"), "tailcat:free-backup")
        XCTAssertEqual(fixture.controller.relayServiceChoice(profileID: "managed-mac"), .tailcatDefault)
        XCTAssertEqual(fixture.controller.state, .connected(endpoint: "http://127.0.0.1:49152"))
        // 电脑还选着 Mimi 时，下一次检查不能把这次改回当成新选择。
        XCTAssertFalse(fixture.controller.noteComputerRelayChoice(
            ComputerRelayChoice(relay: .mimi, free: .tailcatDefault), profileID: "managed-mac"
        ))
        XCTAssertNil(sessions.inFlightConnectionChangeGeneration)
        XCTAssertFalse(sessions.isSwitchingToFreeRelay)
        // 选择已不是 Mimi，提交后的连接变化不能把线路自动启用回去。
        XCTAssertFalse(SessionStore.shouldAutomaticallyActivateRelay(
            route: .customTailcat, connected: true, entitled: true,
            selectedMimi: fixture.controller.relayServiceChoice(profileID: "managed-mac") == .mimi
        ))
    }

    /// 切换失败要留在原线路：档案、地址和选择都不变，否则下一次对账会走错方向。
    func testSwitchToFreeRelayFailureLeavesMimiUntouched() async throws {
        let fixture = try makeControllerFixture(startResults: [.failure(.startFailed)], managedProfile: true)
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        try fixture.tokenStore.saveFreeTailcatAddress("tailcat:free-backup", profileID: "managed-mac")
        fixture.controller.selectRelayService(.tailcatDefault, profileID: "managed-mac")
        fixture.controller.selectRelayService(.mimi, profileID: "managed-mac")
        let sessions = SessionStore(
            appStore: fixture.store, conversationStore: ConversationStore(), logStore: LogStore(),
            tailcatExperimentController: fixture.controller
        )

        let switched = await sessions.switchToFreeRelay()

        XCTAssertFalse(switched)
        XCTAssertEqual(fixture.store.activeConnectionProfile?.connectionRoute, .managedTailcat)
        XCTAssertEqual(try fixture.tokenStore.loadTailcatAddress(profileID: "managed-mac"), "tailcat:managed-mac")
        XCTAssertEqual(try fixture.tokenStore.loadFreeTailcatAddress(profileID: "managed-mac"), "tailcat:free-backup")
        XCTAssertEqual(fixture.controller.relayServiceChoice(profileID: "managed-mac"), .mimi)
        XCTAssertEqual(fixture.controller.lastFreeRelayChoice(profileID: "managed-mac"), .tailcatDefault)
        XCTAssertNotNil(sessions.mimiRelayNotice)
        XCTAssertFalse(sessions.isSwitchingToFreeRelay)
    }

    func testSwitchToFreeRelayRequiresManagedRouteAndAuthorizedFreeAddress() async throws {
        let noBackup = try makeControllerFixture(startResults: [], managedProfile: true)
        defer { noBackup.defaults.removePersistentDomain(forName: noBackup.suiteName) }
        let sessions = SessionStore(
            appStore: noBackup.store, conversationStore: ConversationStore(), logStore: LogStore(),
            tailcatExperimentController: noBackup.controller
        )
        let switched = await sessions.switchToFreeRelay()
        XCTAssertFalse(switched, "没有已授权的免费地址时不能猜测")
        let starts = await noBackup.runtime.startCallCount()
        XCTAssertEqual(starts, 0)
        XCTAssertEqual(noBackup.store.activeConnectionProfile?.connectionRoute, .managedTailcat)
    }

    #if DEBUG
    func testIdentityResetOnlyRunsWithExplicitArgument() throws {
        let tokenStore = TokenStore(keychain: TestKeychainOperations())
        try tokenStore.saveTailcatExperimentPrivateKey("private-key")
        XCTAssertFalse(TailcatExperimentController.resetIdentityIfRequested(arguments: ["app"], tokenStore: tokenStore))
        XCTAssertEqual(try tokenStore.loadTailcatExperimentPrivateKey(), "private-key")
        XCTAssertTrue(TailcatExperimentController.resetIdentityIfRequested(
            arguments: ["app", "--debug-reset-tailcat-identity"], tokenStore: tokenStore
        ))
        XCTAssertEqual(try tokenStore.loadTailcatExperimentPrivateKey(), "")
    }
    #endif

    func testSwitchToFreeOnlyOfferedWhenThisPhoneHasFreeRoute() {
        func can(_ route: ConnectionProfileRoute?, hasFree: Bool = true) -> Bool {
            ManagedConnectionDevicesView.canSwitchToFree(profileRoute: route, hasFreeRoute: hasFree)
        }
        XCTAssertTrue(can(.managedTailcat))
        XCTAssertFalse(can(.managedTailcat, hasFree: false))
        XCTAssertFalse(can(.customTailcat), "已经在免费线路上")
        XCTAssertFalse(can(.tailscale))
        XCTAssertFalse(can(nil))
    }

    func testRelayChoiceIsScopedToComputerAndRemovedWithItsRoute() throws {
        let fixture = try makeControllerFixture(startResults: [], managedProfile: true)
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        fixture.controller.selectRelayService(.mimi, profileID: "first")
        fixture.controller.selectRelayService(.custom, profileID: "second")
        XCTAssertEqual(fixture.controller.relayServiceChoice(profileID: "first"), .mimi)
        XCTAssertEqual(fixture.controller.relayServiceChoice(profileID: "second"), .custom)
        XCTAssertNil(fixture.controller.relayServiceChoice(profileID: "third"))
        fixture.controller.selectRelayService(.tailcatDefault, profileID: "first")
        XCTAssertEqual(fixture.defaults.string(forKey: "mimi.relayChoice.first"), "default")
        try fixture.controller.deleteProfileRoute(profileID: "first")
        XCTAssertNil(fixture.controller.relayServiceChoice(profileID: "first"))
        XCTAssertEqual(fixture.controller.relayServiceChoice(profileID: "second"), .custom)
    }

    func testPairingRelayChoiceDoesNotTreatOtherTransportsAsMimi() throws {
        for choice in RelayServiceChoice.allCases {
            let url = try XCTUnwrap(URL(string: "mimiremote://pair?transport=tailcat&relay_service=" + choice.rawValue))
            XCTAssertEqual(RelayServiceChoice.fromPairingURL(url), choice)
        }
        for suffix in ["transport=lan&relay_service=mimi", "transport=tailcat", "transport=tailcat&relay_service=unknown"] {
            XCTAssertNil(RelayServiceChoice.fromPairingURL(try XCTUnwrap(URL(string: "mimiremote://pair?" + suffix))))
        }
    }

    func testRelayOperationPollsAcceptedRequestWithoutStartingAnother() async throws {
        let id = UUID()
        ManagedUpgradeURLProtocol.configure { request in
            let state = request.request.httpMethod == "POST" ? "pending" : "completed"
            request.respond(status: 200, body: """
            {"id":"\(id.uuidString)","state":"\(state)","result":{"pair_url":"mimiremote://pair","pair_expires_at":"2100-01-01T00:00:00Z","mode":"managed"}}
            """)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ManagedUpgradeURLProtocol.self]
        let client = AgentAPIClient(endpoint: "http://100.64.0.10:8787", token: "test-token", session: URLSession(configuration: configuration))
        let result = try await client.activateManagedRelay(requestID: id)
        XCTAssertEqual(result.mode, "managed")
        XCTAssertEqual(ManagedUpgradeURLProtocol.requests.map(\.httpMethod), ["POST", "GET"])
        XCTAssertEqual(ManagedUpgradeURLProtocol.requests.last?.url?.lastPathComponent, id.uuidString)
        let body = try XCTUnwrap(ManagedUpgradeURLProtocol.requests.first?.httpBody)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: String])
        XCTAssertEqual(payload["request_id"], id.uuidString)
    }

    func testRelayOperationRejectsWrongOperationAndExpiredResult() async throws {
        ManagedUpgradeURLProtocol.configure { request in
            request.respond(body: """
            {"id":"\(UUID().uuidString)","state":"pending"}
            """)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ManagedUpgradeURLProtocol.self]
        let client = AgentAPIClient(endpoint: "http://100.64.0.10:8787", token: "test-token", session: URLSession(configuration: configuration))
        await XCTAssertThrowsErrorAsync(try await client.activateManagedRelay(requestID: UUID())) { error in
            guard case AgentAPIError.invalidResponse = error else { return XCTFail("Unexpected error: \(error)") }
        }
        let expired = ManagedPairingLinkAPIError.decode(status: 404, data: Data(#"{"code":"tailcat_operation_expired","error":"Expired"}"#.utf8))
        XCTAssertEqual(expired, .failed(code: "tailcat_operation_expired", message: "Expired"))
    }

    func testRelayRequestSurvivesRestartAndIsScopedToComputer() throws {
        let fixture = try makeControllerFixture(startResults: [], managedProfile: true)
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let first = fixture.controller.relayActivationRequestID(profileID: "managed-mac")
        let restored = TailcatExperimentController(appStore: fixture.store, defaults: fixture.defaults, tokenStore: fixture.tokenStore)
        XCTAssertEqual(restored.relayActivationRequestID(profileID: "managed-mac"), first)
        XCTAssertNotEqual(restored.relayActivationRequestID(profileID: "another-mac"), first)
        restored.clearRelayActivationRequest(profileID: "managed-mac")
        XCTAssertNotEqual(restored.relayActivationRequestID(profileID: "managed-mac"), first)
    }

    func testFreeFallbackValidatesComputerAndPreservesManagedPreference() async throws {
        let recorder = TailcatRouteRecorder()
        let fixture = try makeControllerFixture(
            startResults: [.success("http://127.0.0.1:49152")], managedProfile: true,
            routeProbe: { endpoint, _, _ in await recorder.record(endpoint) }
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        try fixture.tokenStore.saveFreeTailcatAddress("tailcat:free-backup", profileID: "managed-mac")
        let recovered = await fixture.controller.useFreeRouteOnce(appStore: fixture.store)
        XCTAssertTrue(recovered)
        XCTAssertEqual(fixture.store.activeConnectionProfile?.connectionRoute, .managedTailcat)
        XCTAssertEqual(fixture.controller.state, .usingTemporaryRoute(.customTailcat))
        XCTAssertEqual(try fixture.tokenStore.loadTailcatAddress(profileID: "managed-mac"), "tailcat:managed-mac")
        XCTAssertEqual(fixture.store.connectionEndpoint, "http://127.0.0.1:49152")
        let probes = await recorder.endpoints
        XCTAssertEqual(probes, ["http://127.0.0.1:49152"])
    }

    func testNotificationUsesFirstPageAfterAutomaticRelayFallback() async throws {
        let fixture = try makeControllerFixture(
            startResults: [.success("http://127.0.0.1:49152")], blockedStartCall: 1, managedProfile: true
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        try fixture.tokenStore.saveFreeTailcatAddress("tailcat:free-backup", profileID: "managed-mac")
        let project = makeProject(id: "relay-notice")
        let target = makeSession(id: "notice", projectID: project.id, title: "通知会话", status: "history", source: "codex")
        let firstRead = expectation(description: "旧线路拒绝会话读取")
        let old = MockSessionStoreClient(
            projects: [project], sessions: [], sessionHandler: { _, _ in
                firstRead.fulfill()
                throw URLError(.cannotConnectToHost)
            }, workspaceSessionsError: [project.id: URLError(.cannotConnectToHost)]
        )
        let recovered = MockSessionStoreClient(projects: [project], sessions: [target])
        let store = SessionStore(
            appStore: fixture.store, conversationStore: ConversationStore(), logStore: LogStore(),
            tailcatExperimentController: fixture.controller,
            clientFactory: { fixture.controller.state == .usingTemporaryRoute(.customTailcat) ? recovered : old },
            webSocketFactory: { MockWebSocketClient() }
        )
        store.projects = [project]
        store.selectedProjectID = project.id
        fixture.store.connectionStatus = .failed("timeout")
        store.reconcileMimiRelay(ManagedConnectionEntitlementStore(
            storeKit: StoreKitFake(), entitlementAPI: EntitlementAPIFake(result: .failure(MockError.unimplemented))
        ))
        let recovery = try XCTUnwrap(store.mimiRelay.task)
        await fixture.runtime.waitForBlockedStart()
        XCTAssertTrue(store.isEstablishingConnection)
        let route = SessionNotificationRoute.current(
            profileID: fixture.store.notificationRoutingProfileID, projectID: project.id,
            sessionID: target.id, runtimeProvider: "codex"
        )
        let open = Task { await store.openSessionFromNotification(route) }
        await fulfillment(of: [firstRead], timeout: 2)
        await fixture.runtime.releaseBlockedStart()
        await recovery.value
        let outcome = await open.value

        XCTAssertEqual(outcome, .opened)
        XCTAssertEqual(store.selectedSessionID, target.id)
        XCTAssertEqual(store.conversationStore.messages(for: target.id).last?.content, "历史回答")
        XCTAssertTrue(old.requestedWorkspaceIDs.isEmpty, "旧线路已断开，不再用它补查列表")
        XCTAssertTrue(recovered.requestedSessionIDs.isEmpty, "首屏命中后不再直读")
        XCTAssertFalse(store.isConnectionWarmUpActive)
    }

    /// 系统可能在后台杀掉本地隧道：回前台要重建同一条免费线路，不能继续用失效的端口。
    func testForegroundRebuildsDeadTunnelForTemporaryFreeRoute() async throws {
        let fixture = try makeControllerFixture(
            startResults: [.success("http://127.0.0.1:49152"), .success("http://127.0.0.1:49153")],
            localEndpointProbe: { _ in false }, managedProfile: true
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        try fixture.tokenStore.saveFreeTailcatAddress("tailcat:free-backup", profileID: "managed-mac")
        let started = await fixture.controller.useFreeRouteOnce(appStore: fixture.store)
        XCTAssertTrue(started)

        let recovered = await fixture.controller.recoverRouteFromForeground(appStore: fixture.store)

        XCTAssertTrue(recovered)
        let starts = await fixture.runtime.startCallCount()
        XCTAssertEqual(starts, 2)
        XCTAssertEqual(fixture.store.connectionEndpoint, "http://127.0.0.1:49153")
        XCTAssertEqual(fixture.controller.state, .usingTemporaryRoute(.customTailcat), "仍是临时线路")
        XCTAssertEqual(fixture.store.activeConnectionProfile?.connectionRoute, .managedTailcat, "默认线路不变")
    }

    func testForegroundKeepsHealthyTunnelForTemporaryFreeRoute() async throws {
        let fixture = try makeControllerFixture(
            startResults: [.success("http://127.0.0.1:49152")], localEndpointProbe: { _ in true }, managedProfile: true
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        try fixture.tokenStore.saveFreeTailcatAddress("tailcat:free-backup", profileID: "managed-mac")
        let started = await fixture.controller.useFreeRouteOnce(appStore: fixture.store)
        XCTAssertTrue(started)

        let recovered = await fixture.controller.recoverRouteFromForeground(appStore: fixture.store)

        XCTAssertTrue(recovered)
        let starts = await fixture.runtime.startCallCount()
        XCTAssertEqual(starts, 1, "隧道健康时不打断连接")
        let timeouts = await fixture.runtime.recordedDiscoPingTimeouts()
        XCTAssertEqual(timeouts.last, 3, "临时线路回前台也只等一轮探测")
        XCTAssertEqual(fixture.store.connectionEndpoint, "http://127.0.0.1:49152")
    }

    func testForegroundReportsFailureWhenFreeTunnelCannotRebuild() async throws {
        let fixture = try makeControllerFixture(
            startResults: [.success("http://127.0.0.1:49152"), .failure(.startFailed)],
            localEndpointProbe: { _ in false }, managedProfile: true
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        try fixture.tokenStore.saveFreeTailcatAddress("tailcat:free-backup", profileID: "managed-mac")
        let started = await fixture.controller.useFreeRouteOnce(appStore: fixture.store)
        XCTAssertTrue(started)

        let recovered = await fixture.controller.recoverRouteFromForeground(appStore: fixture.store)

        XCTAssertFalse(recovered, "不能把失效的隧道报告成恢复成功")
        XCTAssertEqual(fixture.store.activeConnectionProfile?.connectionRoute, .managedTailcat)
    }

    func testFreeFallbackRejectsRevokedCredentialsAndStopsFurtherAttempts() async throws {
        let fixture = try makeControllerFixture(
            startResults: [.success("http://127.0.0.1:49152")], managedProfile: true,
            routeProbe: { _, _, _ in throw AgentAPIError.credentialsInvalid(status: 401) }
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        try fixture.tokenStore.saveFreeTailcatAddress("tailcat:free-backup", profileID: "managed-mac")
        let recovered = await fixture.controller.useFreeRouteOnce(appStore: fixture.store)
        XCTAssertFalse(recovered)
        XCTAssertTrue(fixture.store.requiresRePairing)
        let retried = await fixture.controller.useFreeRouteOnce(appStore: fixture.store)
        XCTAssertFalse(retried)
        let starts = await fixture.runtime.startCallCount()
        XCTAssertEqual(starts, 1)
    }

    func testFreeFallbackWithoutSavedAuthorizationNeverInventsAddress() async throws {
        let fixture = try makeControllerFixture(startResults: [], managedProfile: true)
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let recovered = await fixture.controller.useFreeRouteOnce(appStore: fixture.store)
        XCTAssertFalse(recovered)
        let starts = await fixture.runtime.startCallCount()
        XCTAssertEqual(starts, 0)
    }

    func testFreeFallbackCannotCommitAfterChangingComputer() async throws {
        let fixture = try makeControllerFixture(
            startResults: [.success("http://127.0.0.1:49152")], blockedStartCall: 1, managedProfile: true
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        try fixture.tokenStore.saveFreeTailcatAddress("tailcat:free-backup", profileID: "managed-mac")
        let task = Task { await fixture.controller.useFreeRouteOnce(appStore: fixture.store) }
        await fixture.runtime.waitForBlockedStart()
        let other = try await fixture.store.prepareNewConnectionProfile(endpoint: "http://100.64.0.20:8787", token: "other-token", displayName: "Other")
        _ = try await fixture.store.commitConnectionSettings(other)
        let profileID = fixture.store.activeConnectionProfileID
        await fixture.runtime.releaseBlockedStart()
        let recovered = await task.value
        XCTAssertFalse(recovered)
        XCTAssertEqual(fixture.store.activeConnectionProfileID, profileID)
        XCTAssertNotEqual(fixture.store.connectionEndpoint, "http://127.0.0.1:49152")
    }

    func testManualRouteChangesWaitForAutomaticRelayOperation() async throws {
        let fixture = try makeControllerFixture(startResults: [], managedProfile: true)
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let sessions = SessionStore(
            appStore: fixture.store, conversationStore: ConversationStore(), logStore: LogStore(),
            tailcatExperimentController: fixture.controller
        )
        sessions.mimiRelay.task = Task { }
        let retried = await sessions.retryManagedConnection()
        let switched = await sessions.useSavedConnectionRouteOnce(.customTailcat)
        XCTAssertFalse(retried)
        XCTAssertFalse(switched)
        let starts = await fixture.runtime.startCallCount()
        XCTAssertEqual(starts, 0)
        sessions.cancelMimiRelay()
    }

    func testManualRouteChangesShareConnectionTransaction() async throws {
        let fixture = try makeControllerFixture(
            startResults: [.success("http://127.0.0.1:49152")], blockedStartCall: 1, managedProfile: true
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        try fixture.tokenStore.saveFreeTailcatAddress("tailcat:free-backup", profileID: "managed-mac")
        let sessions = SessionStore(
            appStore: fixture.store, conversationStore: ConversationStore(), logStore: LogStore(),
            tailcatExperimentController: fixture.controller
        )
        let first = Task { await sessions.useSavedConnectionRouteOnce(.customTailcat) }
        await fixture.runtime.waitForBlockedStart()
        XCTAssertNotNil(sessions.inFlightConnectionChangeGeneration)
        let competing = await sessions.retryManagedConnection()
        XCTAssertFalse(competing)
        first.cancel()
        await fixture.runtime.releaseBlockedStart()
        _ = await first.value
        XCTAssertNil(sessions.inFlightConnectionChangeGeneration)
        let starts = await fixture.runtime.startCallCount()
        XCTAssertEqual(starts, 1)
    }

    /// 启用任务刚创建尚未调度就被取消时，旧任务不能延迟写入 requestID 或误回滚随后启动的新任务（#1200）。
    func testImmediateCancelBeforeTaskStartsDoesNotReuseRequestIDOrRollbackNextActivation() async throws {
        URLProtocol.registerClass(ManagedUpgradeURLProtocol.self)
        defer { URLProtocol.unregisterClass(ManagedUpgradeURLProtocol.self) }
        let secondStarted = expectation(description: "second activation reached server")
        ManagedUpgradeURLProtocol.configure { request in
            if request.request.url?.lastPathComponent == "rollback" {
                request.respond(body: #"{"state":"rolled_back"}"#)
            } else {
                secondStarted.fulfill()
                // 用确定拒绝快速结束第二次任务，避免轮询等待 90 秒。
                request.respond(status: 409, body: #"{"code":"tailcat_agents_disabled","error":"全部助手已关闭"}"#)
            }
        }
        let fixture = try makeControllerFixture(startResults: [])
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        try await seedUpgradeProfile(fixture.store, endpoint: "http://127.0.0.1:9", dnsName: nil)
        let profileID = try XCTUnwrap(fixture.store.activeConnectionProfileID)
        let sessions = SessionStore(
            appStore: fixture.store, conversationStore: ConversationStore(), logStore: LogStore(),
            tailcatExperimentController: fixture.controller
        )

        sessions.activateMimiRelay()
        let firstTask = try XCTUnwrap(sessions.mimiRelay.task)
        let firstID = fixture.controller.relayActivationRequestID(profileID: profileID)
        sessions.cancelMimiRelay()
        sessions.activateMimiRelay()
        let secondTask = try XCTUnwrap(sessions.mimiRelay.task)
        let secondID = fixture.controller.relayActivationRequestID(profileID: profileID)

        XCTAssertNotEqual(secondID, firstID, "同帧取消后重建启用必须分配新 requestID")
        await fulfillment(of: [secondStarted], timeout: 3)
        await firstTask.value
        await secondTask.value

        let requests = ManagedUpgradeURLProtocol.requests
        let activations = requests.filter { $0.url?.lastPathComponent == "managed-pairing-operations" }
        XCTAssertEqual(activations.count, 1, "未调度即取消的旧任务不得向服务端发起启用")
        let body = try XCTUnwrap(activations.first?.httpBody)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: String])
        XCTAssertEqual(payload["request_id"], secondID.uuidString)
        XCTAssertFalse(
            requests.contains { $0.url?.path.contains(firstID.uuidString) == true },
            "未发出启用请求的旧任务不得对服务端发送回滚"
        )
    }

    func testProfileEditedBeforeActivationStartsSendsNeitherRequestNorRollback() async throws {
        URLProtocol.registerClass(ManagedUpgradeURLProtocol.self)
        defer { URLProtocol.unregisterClass(ManagedUpgradeURLProtocol.self) }
        ManagedUpgradeURLProtocol.configure { request in
            request.respond(status: 409, body: #"{"code":"unexpected_request"}"#)
        }
        let fixture = try makeControllerFixture(startResults: [])
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        try await seedUpgradeProfile(fixture.store, endpoint: "http://127.0.0.1:9")
        let profileID = try XCTUnwrap(fixture.store.activeConnectionProfileID)
        let sessions = SessionStore(
            appStore: fixture.store, conversationStore: ConversationStore(), logStore: LogStore(),
            tailcatExperimentController: fixture.controller
        )

        sessions.activateMimiRelay()
        let task = try XCTUnwrap(sessions.mimiRelay.task)
        // 同一个 MainActor 回合里编辑档案，任务开始时已捕获的 revision 过期。
        XCTAssertTrue(try fixture.store.renameConnectionProfile(id: profileID, displayName: "Renamed Mac"))
        await task.value

        XCTAssertTrue(ManagedUpgradeURLProtocol.requests.isEmpty, "过期档案不能向原电脑发送启用或回滚")
    }

    /// 新增电脑切到新档案后，同一帧连续触发多次 reconcileMimiRelay 不得打断刚为新档案启动的启用（#1200）。
    func testRepeatedReconcileAfterProfileSwitchKeepsNewActivationAlive() async throws {
        URLProtocol.registerClass(ManagedUpgradeURLProtocol.self)
        defer { URLProtocol.unregisterClass(ManagedUpgradeURLProtocol.self) }
        let activated = expectation(description: "single activation request")
        ManagedUpgradeURLProtocol.configure { request in
            if request.request.url?.lastPathComponent == "rollback" {
                request.respond(body: #"{"state":"rolled_back"}"#)
            } else {
                activated.fulfill()
                request.respond(status: 409, body: #"{"code":"tailcat_agents_disabled","error":"全部助手已关闭"}"#)
            }
        }
        let fixture = try makeControllerFixture(startResults: [])
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        try await seedUpgradeProfile(fixture.store, endpoint: "http://127.0.0.1:9", dnsName: nil)
        let profileID = try XCTUnwrap(fixture.store.activeConnectionProfileID)
        fixture.controller.selectRelayService(.mimi, profileID: profileID)

        let grant = ManagedConnectionEntitlementGrant(
            entitlement: ManagedConnectionEntitlement(
                id: "ent-1", productID: ManagedConnectionProductID.monthly, status: .active,
                expiresAt: Date().addingTimeInterval(3600)
            ),
            token: "tok", tokenExpiresAt: Date().addingTimeInterval(900)
        )
        let kit = StoreKitFake()
        await kit.setCurrent(.verified(.init(
            transactionID: 42, productID: grant.entitlement.productID, signedTransaction: "fixture"
        )), productID: grant.entitlement.productID)
        let entitlements = ManagedConnectionEntitlementStore(
            storeKit: kit, entitlementAPI: EntitlementAPIFake(result: .success(grant))
        )
        await entitlements.refreshEntitlement()

        let sessions = SessionStore(
            appStore: fixture.store, conversationStore: ConversationStore(), logStore: LogStore(),
            tailcatExperimentController: fixture.controller
        )
        // 模拟此前正在跟踪旧电脑档案，随后新增并切换到当前档案。
        sessions.mimiRelay.profileID = "previous-mac"

        sessions.reconcileMimiRelay(entitlements)
        let firstOperationID = try XCTUnwrap(sessions.mimiRelay.operationID)
        let firstTask = try XCTUnwrap(sessions.mimiRelay.task)

        // 模拟同帧后续 .onChange(of: activeConnectionProfileID) 再次触发对账。
        sessions.reconcileMimiRelay(entitlements)
        XCTAssertEqual(sessions.mimiRelay.operationID, firstOperationID, "同一新档案的后续对账不能取消刚启动的启用")
        XCTAssertFalse(firstTask.isCancelled)

        await fulfillment(of: [activated], timeout: 3)
        await firstTask.value
    }

    func testDelayedDisableDoesNotClearNewerEnabledRoute() async throws {
        let fixture = try makeControllerFixture(
            startResults: [
                .success("http://127.0.0.1:49152"),
                .success("http://127.0.0.1:49153"),
            ],
            managedProfile: true
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }

        let initialReady = await fixture.controller.prepareRoute(appStore: fixture.store)
        XCTAssertTrue(initialReady)
        XCTAssertEqual(fixture.controller.state, .connected(endpoint: "http://127.0.0.1:49152"))

        await fixture.runtime.blockNextStop()
        let disableTask = Task {
            await fixture.controller.setEnabled(false, appStore: fixture.store)
        }
        await fixture.runtime.waitForBlockedStop()

        // While the earlier disable awaits runtime.stop(), a newer enable completes.
        let reEnabled = await fixture.controller.setEnabled(true, appStore: fixture.store)
        XCTAssertTrue(reEnabled)
        XCTAssertEqual(fixture.controller.state, .connected(endpoint: "http://127.0.0.1:49153"))
        XCTAssertEqual(fixture.store.tailcatExperimentEndpoint, "http://127.0.0.1:49153")
        XCTAssertTrue(fixture.store.isTailcatExperimentModeEnabled)

        await fixture.runtime.releaseBlockedStop()
        let disableSettled = await disableTask.value
        XCTAssertFalse(disableSettled)
        XCTAssertEqual(fixture.controller.state, .connected(endpoint: "http://127.0.0.1:49153"))
        XCTAssertEqual(fixture.store.tailcatExperimentEndpoint, "http://127.0.0.1:49153")
        XCTAssertTrue(fixture.store.isTailcatExperimentModeEnabled)
    }

    func testDelayedSavedRouteFallbackStopDoesNotClearNewerEnabledRoute() async throws {
        let probedEndpoints = TailcatRouteRecorder()
        let fixture = try makeControllerFixture(
            startResults: [
                .success("http://127.0.0.1:49152"),
                .success("http://127.0.0.1:49153"),
            ],
            managedProfile: true,
            routeProbe: { endpoint, _, _ in
                await probedEndpoints.record(endpoint)
            }
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }

        let initialReady = await fixture.controller.prepareRoute(appStore: fixture.store)
        XCTAssertTrue(initialReady)
        XCTAssertTrue(fixture.store.canUseSavedFallback(.tailscale))

        await fixture.runtime.blockNextStop()
        let fallbackTask = Task {
            await fixture.controller.useSavedRouteOnce(.tailscale, appStore: fixture.store)
        }
        await fixture.runtime.waitForBlockedStop()

        let reEnabled = await fixture.controller.setEnabled(true, appStore: fixture.store)
        XCTAssertTrue(reEnabled)
        XCTAssertEqual(fixture.controller.state, .connected(endpoint: "http://127.0.0.1:49153"))

        await fixture.runtime.releaseBlockedStop()
        let fallbackConnected = await fallbackTask.value
        XCTAssertFalse(fallbackConnected)
        XCTAssertEqual(fixture.controller.state, .connected(endpoint: "http://127.0.0.1:49153"))
        XCTAssertEqual(fixture.store.tailcatExperimentEndpoint, "http://127.0.0.1:49153")
        XCTAssertTrue(fixture.store.isTailcatExperimentModeEnabled)
        let recorded = await probedEndpoints.endpoints
        XCTAssertTrue(recorded.isEmpty, "retired fallback stop must not start preflight")
    }

    func testDelayedSavedRoutePreflightDoesNotOverwriteReplacementProfileState() async throws {
        let suiteName = "TailcatExperimentRoutingTests.FallbackSwitch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let profiles = [
            ConnectionProfile(
                id: "mac-a",
                displayName: "Mac A",
                endpoint: "http://100.64.0.10:8787",
                lastSuccessfulAt: nil,
                connectionRoute: .managedTailcat
            ),
            ConnectionProfile(
                id: "mac-b",
                displayName: "Mac B",
                endpoint: "http://100.64.0.20:8787",
                lastSuccessfulAt: nil,
                connectionRoute: .managedTailcat
            ),
        ]
        defaults.set(try JSONEncoder().encode(profiles), forKey: "agentd.connectionProfiles.v2")
        defaults.set("mac-a", forKey: "agentd.activeConnectionProfileID.v1")
        let tokenStore = TokenStore(keychain: TestKeychainOperations())
        for profile in profiles {
            try tokenStore.save("token-\(profile.id)", profileID: profile.id)
            try tokenStore.saveTailcatAddress("tailcat:\(profile.id)", profileID: profile.id)
        }

        let probeGate = TailcatLocalProbeGate()
        let store = AppStore(
            defaults: defaults,
            tokenStore: tokenStore,
            prefersLocalConnection: false,
            routeProbe: { endpoint, _, _ in
                if endpoint == "http://100.64.0.10:8787" {
                    let allowed = await probeGate.probe()
                    if !allowed {
                        throw URLError(.cannotConnectToHost)
                    }
                }
            }
        )
        let runtime = TailcatExperimentRuntimeStub(startResults: [
            .success("http://127.0.0.1:49152"),
            .success("http://127.0.0.1:49153"),
        ])
        let controller = TailcatExperimentController(
            appStore: store,
            defaults: defaults,
            tokenStore: tokenStore,
            runtime: runtime,
            bridge: .init(
                isAvailable: true,
                generatePrivateKey: { "private-key" },
                publicKey: { _ in "nodekey:public-key" }
            )
        )

        let macAReady = await controller.prepareRoute(appStore: store)
        XCTAssertTrue(macAReady)
        XCTAssertTrue(store.canUseSavedFallback(.tailscale))

        let fallbackTask = Task {
            await controller.useSavedRouteOnce(.tailscale, appStore: store)
        }
        await probeGate.waitForProbe()

        // Switch active profile to Mac B while Mac A's saved-route preflight is still suspended.
        let preparedB = try await controller.prepareConnectionProfileSwitch(id: "mac-b", appStore: store)
        try await controller.stagePreparedRouteIfNeeded(preparedB, appStore: store)
        _ = try await store.commitConnectionSettings(preparedB)
        await controller.commitPreparedRouteIfNeeded(preparedB, appStore: store)
        XCTAssertEqual(store.activeConnectionProfileID, "mac-b")
        XCTAssertEqual(controller.state, .connected(endpoint: "http://127.0.0.1:49153"))

        await probeGate.finish(false)
        let fallbackConnected = await fallbackTask.value
        XCTAssertFalse(fallbackConnected)
        XCTAssertEqual(store.activeConnectionProfileID, "mac-b")
        XCTAssertEqual(controller.state, .connected(endpoint: "http://127.0.0.1:49153"))
        XCTAssertEqual(store.tailcatExperimentEndpoint, "http://127.0.0.1:49153")
        XCTAssertTrue(store.isTailcatExperimentModeEnabled)
    }

}
