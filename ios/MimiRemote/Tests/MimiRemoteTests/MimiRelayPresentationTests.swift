import StoreKit
import SwiftUI
import XCTest
@testable import MimiRemote

@MainActor
final class MimiRelayPresentationTests: XCTestCase {
    private func product(
        annual: Bool, trial: Bool, period: String? = "7 天", english: Bool = false
    ) -> ManagedConnectionProduct {
        let unit = english ? (annual ? "year" : "month") : (annual ? "年" : "月")
        return ManagedConnectionProduct(
            id: annual ? ManagedConnectionProductID.annual : ManagedConnectionProductID.monthly,
            displayName: annual ? "年付" : "月付",
            displayPrice: annual ? "¥128" : "¥18",
            displayPeriod: unit,
            isEligibleForTrial: trial, displayTrialPeriod: period,
            billing: .init(
                price: annual ? 128 : 18,
                priceFormatStyle: .init(code: "CNY", locale: Locale(identifier: "zh_CN")),
                unit: annual ? .year : .month, value: 1
            )
        )
    }

    func testToolbarRestoreIsOnlyForAnOffer() {
        typealias Page = ManagedConnectionSubscriptionView
        XCTAssertTrue(Page.showsOffer(.available, wantsOffer: false))
        for status in [ManagedConnectionEntitlementStore.Status.expired, .revoked] {
            XCTAssertFalse(Page.showsOffer(status, wantsOffer: false))
            XCTAssertTrue(Page.showsOffer(status, wantsOffer: true))
        }
        for status in [ManagedConnectionEntitlementStore.Status.loading, .resolving, .pending, .failed("offline")] {
            XCTAssertFalse(Page.showsOffer(status, wantsOffer: true))
        }
    }

    func testRelayDetailsFollowDeviceNavigationAndRejectStaleClosures() {
        let navigation = SettingsNavigationState(isWorkbench: true)
        let target = HostScope(profileID: "desk", installationID: "first", generation: 1)
        let next = HostScope(profileID: "desk", installationID: "second", generation: 2)
        let check = MimiRelayDetail.connectionCheck(entitlementID: "paid", host: target)
        let devices = MimiRelayDetail.devices(entitlementID: "paid")
        XCTAssertTrue(check.matches(entitlementID: "paid", host: target))
        XCTAssertTrue(check.matches(
            entitlementID: "paid", host: HostScope(profileID: "desk", installationID: "first", generation: 2)
        ))
        XCTAssertFalse(check.matches(entitlementID: "paid", host: next))
        XCTAssertTrue(devices.matches(entitlementID: "paid", host: next))
        for detail in [check, devices] {
            XCTAssertFalse(detail.matches(entitlementID: nil, host: target))
            XCTAssertFalse(detail.matches(entitlementID: "other", host: target))
            navigation.mePath = [.connection, .managedConnection]
            navigation.push(.relayDetail(detail), usesDevicePath: false)
            navigation.migrateDevicesToWide()
            XCTAssertEqual(navigation.devicePath, [.managedConnection, .relayDetail(detail)])
            navigation.closeRelayDetail(detail, usesDevicePath: true)
            XCTAssertEqual(navigation.devicePath, [.managedConnection])
            navigation.migrateDevicesToCompact()
            navigation.mePath = [.connection, .addComputer]
            navigation.closeRelayDetail(detail, usesDevicePath: false)
            XCTAssertEqual(navigation.mePath, [.connection, .addComputer])
        }
    }

    func testSelectionTracksStorefrontProductsAndCurrentEligibility() {
        let annual = product(annual: true, trial: true)
        let monthly = product(annual: false, trial: false)
        XCTAssertEqual(MimiRelayOfferView.selected(nil, in: [monthly, annual]), annual)
        XCTAssertEqual(MimiRelayOfferView.selected(monthly.id, in: [monthly, annual]), monthly)
        XCTAssertEqual(MimiRelayOfferView.selected(annual.id, in: [monthly]), monthly)
        XCTAssertNil(MimiRelayOfferView.selected(annual.id, in: []))
        let updated = product(annual: true, trial: false)
        XCTAssertNil(MimiRelayOfferView.selected(annual.id, in: [updated])?.relayTrial)
        XCTAssertTrue(updated.relayPurchaseTitle.contains(updated.relayPrice))
        XCTAssertTrue(updated.relayRenewal.contains(updated.displayPrice))
        XCTAssertTrue(annual.relayPurchaseTitle.contains("7 天"))
        XCTAssertTrue(annual.relayRenewal.contains(annual.relayPrice))
        XCTAssertNil(product(annual: true, trial: true, period: "").relayTrial)
        XCTAssertNil(product(annual: false, trial: true, period: nil).relayTrial)
    }

    func testSetupOnlyOffersCellularTestForCurrentConnectedManagedRoute() {
        func setup(_ profile: ConnectionProfileRoute?, current: ConnectionProfileRoute? = nil,
                   repair: Bool = false, connected: Bool = true, activating: Bool = false,
                   notice: Bool = false) -> MimiRelaySetup {
            .state(profileRoute: profile, currentRoute: current ?? profile, requiresPairing: repair,
                   connected: connected, activating: activating, hasNotice: notice)
        }
        XCTAssertEqual(setup(nil), .pair)
        XCTAssertEqual(setup(.managedTailcat, repair: true), .pair)
        for route in [ConnectionProfileRoute.lan, .tailscale, .https] {
            XCTAssertEqual(setup(route), .preserve)
        }
        XCTAssertEqual(setup(.customTailcat, connected: false), .offline)
        XCTAssertEqual(setup(.customTailcat), .enable)
        XCTAssertEqual(setup(.customTailcat, activating: true), .activating)
        XCTAssertEqual(setup(.customTailcat, notice: true), .retry)
        XCTAssertEqual(setup(.managedTailcat, current: .customTailcat), .fallback)
        XCTAssertEqual(setup(.managedTailcat, connected: false), .offline)
        XCTAssertEqual(setup(.managedTailcat), .ready)
    }

    func testSavedRouteAloneCannotClaimRelayIsEnabled() {
        for (connected, entitled) in [(false, true), (true, false)] {
            XCTAssertNotEqual(ManagedConnectionDevicesView.mimiRowState(
                profileRoute: .managedTailcat, currentRoute: .managedTailcat,
                connected: connected, entitled: entitled, activating: false
            ), .enabled)
        }
    }

    func testMembershipTicketFitsLongPlanAndAccessibilityText() throws {
        let previous = AppLanguage.stored()
        defer { AppLanguage.store(previous) }
        AppLanguage.store(.english)
        let suite = "RelayTicket.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = ThemeStore(defaults: defaults)
        let plan = ManagedConnectionEntitlement(
            id: "preview", productID: ManagedConnectionProductID.monthly,
            status: .trial, expiresAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        XCTAssertNotNil(UIImage(named: "MimiRelayTicketArtwork"))
        func render(_ name: String, width: CGFloat, size: DynamicTypeSize) throws -> CGFloat {
            let ticket = MimiRelayTicket(entitlement: plan)
                .frame(width: width)
                .environment(\.locale, AppLanguage.english.locale)
                .environment(\.colorScheme, .dark)
                .environment(\.dynamicTypeSize, size)
                .environmentObject(theme)
            let renderer = ImageRenderer(content: ticket)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.uiImage)
            XCTAssertEqual(image.size.width, width, accuracy: 1)
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
            return image.size.height
        }
        let regular = try render("RelayTicket", width: 353, size: .large)
        let large = try render("RelayTicketAccessibility", width: 280, size: .accessibility1)
        XCTAssertGreaterThan(large, regular)
    }

    func testNativeOfferAdaptsToCompactWidthAndAccessibilitySize() throws {
        let previous = AppLanguage.stored()
        defer { AppLanguage.store(previous) }
        let suite = "RelayOffer.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = ThemeStore(defaults: defaults)
        func render(
            _ name: String, language: AppLanguage, width: CGFloat, size: DynamicTypeSize,
            appearance: ColorScheme, annual: Bool
        ) throws -> CGFloat {
            AppLanguage.store(language)
            let plans = [
                product(annual: true, trial: true, period: language == .english ? "7 days" : "7 天", english: language == .english),
                product(annual: false, trial: false, english: language == .english)
            ]
            let tokens = theme.tokens(for: appearance)
            let view = MimiRelayOfferView(
                products: plans, busy: false, compare: {}, buy: { _ in XCTFail("Browsing cannot purchase") },
                selection: .constant(annual ? plans[0].id : plans[1].id)
            )
            .padding(.bottom, 16)
            .frame(width: width)
            .foregroundStyle(tokens.primaryText)
            .tint(tokens.accent)
            .background(tokens.background)
            .environment(\.colorScheme, appearance)
            .environment(\.dynamicTypeSize, size)
            .environmentObject(theme)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.uiImage)
            XCTAssertEqual(image.size.width, width, accuracy: 1)
            XCTAssertGreaterThan(image.size.height, 420)
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
            return image.size.height
        }
        let standard = try render("RelayOffer", language: .simplifiedChinese, width: 393,
                                  size: .large, appearance: .light, annual: true)
        _ = try render("RelayMonthly", language: .simplifiedChinese, width: 375,
                       size: .large, appearance: .dark, annual: false)
        let large = try render("RelayAccessibility", language: .english, width: 320,
                               size: .accessibility1, appearance: .light, annual: true)
        XCTAssertGreaterThan(large, standard)
    }
}
