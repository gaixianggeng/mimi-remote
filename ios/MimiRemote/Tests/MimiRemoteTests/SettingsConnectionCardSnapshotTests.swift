import SnapshotTesting
import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

/// 连接卡片是「我的」页首屏唯一的状态模块，正常与异常必须一眼可分。
@MainActor
final class SettingsConnectionCardSnapshotTests: SimplifiedChineseSnapshotTestCase {
    private let cardWidth: CGFloat = 361

    func testConnectedStateStaysQuiet() {
        assertConnectionCard(named: "connected-compact")
    }

    /// 断线提示过去挂在「更多」分组的 footer，显示在「关于与法律」下面。
    /// 现在必须和它描述的设备出现在同一张卡片里。
    func testDisconnectedStateCarriesWarningInsideCard() {
        assertConnectionCard(networkUnavailable: true, named: "disconnected-compact")
    }

    func testConnectedStateInDarkAppearance() {
        assertConnectionCard(colorScheme: .dark, named: "connected-dark")
    }

    private func assertConnectionCard(
        colorScheme: ColorScheme = .light,
        networkUnavailable: Bool = false,
        named name: String,
        file: StaticString = #file,
        testName: String = #function,
        line: UInt = #line
    ) {
        let suite = "SettingsConnectionCardSnapshotTests.Theme.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let themeStore = ThemeStore(defaults: defaults)
        let tokens = themeStore.tokens(for: colorScheme)

        // SettingsView 的这一行使用零 listRowInsets；分组只给底色，内边距由卡片自己提供。
        let view = Button(action: {}) {
            SettingsConnectionCard(
                deviceName: "landy 的 MacBook Pro",
                status: L10n.text(networkUnavailable ? "ui.network_is_unavailable" : "ui.connected"),
                savedDeviceCount: 3,
                statusTint: networkUnavailable ? tokens.warning : tokens.success,
                warningText: networkUnavailable
                    ? L10n.text("ui.the_network_is_unavailable_and_synchronization_has_been")
                    : nil,
                hostPlatform: .apple
            )
        }
        .buttonStyle(.plain)
        .background(tokens.settingsGroupBackground)
        .environmentObject(themeStore)
        .environment(\.colorScheme, colorScheme)
        .environment(\.dynamicTypeSize, .large)
        .frame(width: cardWidth)
        .fixedSize(horizontal: false, vertical: true)

        if let failure = verifySnapshot(
            of: view,
            as: .image(drawHierarchyInKeyWindow: true, precision: 0.98, layout: .sizeThatFits),
            named: name,
            snapshotDirectory: referenceSnapshotDirectory,
            file: file,
            testName: testName,
            line: line
        ) {
            XCTFail(failure, file: file, line: line)
        }
    }

    private var referenceSnapshotDirectory: String? {
        #if targetEnvironment(simulator)
        // 模拟器保留源码目录路径，方便本地重新录制基线。
        nil
        #else
        // 真机不能访问 Mac 源码目录；Xcode 会把基线平铺复制进测试 Bundle。
        Bundle(for: Self.self).bundlePath
        #endif
    }
}
