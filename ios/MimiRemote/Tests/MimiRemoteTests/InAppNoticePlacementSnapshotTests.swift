import SnapshotTesting
import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

/// #738：一次性提示避开系统导航栏和状态卡片，也要避开单独出现的会话悬浮顶栏。
///
/// 位置来自真实 UINavigationBar 的下沿和页面登记的常驻区域，所以必须放进窗口里渲染；
/// 离屏 SwiftUI 快照没有导航栏，也等不到几何回调。
@MainActor
final class InAppNoticePlacementSnapshotTests: SimplifiedChineseSnapshotTestCase {
    func testToastClearsNavigationBarAndStatusCardOnIPhoneDark() async throws {
        let image = try await renderToast(floatingHeader: false)
        assertSnapshot(of: image, as: .image(precision: 0.98))
    }

    func testToastClearsFloatingHeaderWithoutStatusCardOnIPhoneDark() async throws {
        let image = try await renderToast(floatingHeader: true)
        assertSnapshot(of: image, as: .image(precision: 0.98))
    }

    private func renderToast(floatingHeader: Bool) async throws -> UIImage {
        let size = CGSize(width: 390, height: 420)
        let snapshot = try await renderDarkFeedback(
            size: size,
            upperID: floatingHeader ? "sessionDetail.floatingCapsuleHeader" : "conversation.errorBanner",
            lowerID: "inAppToast"
        ) { theme in
            Group {
                if floatingHeader {
                    let store = SessionStore(
                        appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore()
                    )
                    // 由生产顶栏自己登记保护区域，不让错误卡或系统导航栏兜底。
                    self.conversationLikePage(showsStatusCard: false)
                        .snapshotConversationDetail(
                            size: size, store: store, theme: theme, keyboardVisible: false, scheme: .dark
                        )
                } else {
                    NavigationStack(path: .constant([1])) {
                        Color.clear.navigationDestination(for: Int.self) { _ in
                            self.conversationLikePage(showsStatusCard: true)
                                .navigationTitle(L10n.text("ui.session"))
                                .navigationBarTitleDisplayMode(.inline)
                                .toolbar {
                                    ToolbarItem(placement: .topBarTrailing) {
                                        Button {} label: { Image(systemName: "ellipsis") }
                                    }
                                }
                        }
                    }
                }
            }
            .inAppToast(
                InAppToast(feedback: OperationFeedback(kind: .info, message: L10n.text("ui.goal_updated"))) { _ in },
                onDismiss: { _ in }
            )
            .inAppNoticePlacementScope()
        }
        if floatingHeader {
            XCTAssertNil(snapshot.navigationBottom, "悬浮顶栏场景应隐藏系统导航栏")
        } else {
            let navigationBottom = try XCTUnwrap(snapshot.navigationBottom, "应显示贴顶的系统导航栏")
            XCTAssertLessThanOrEqual(navigationBottom, snapshot.upper.minY)
        }
        XCTAssertGreaterThanOrEqual(snapshot.lower.minY, snapshot.upper.maxY, "提示不能遮挡顶栏或状态卡片")
        return snapshot.image
    }

    private func conversationLikePage(showsStatusCard: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if showsStatusCard {
                ErrorPresentationBanner(
                    presentation: UserFacingError(rawMessage: L10n.text("ui.approval_failed_websocket_not_connected")),
                    isReconnecting: false,
                    onReconnect: {},
                    onDismiss: {}
                )
                .inAppNoticeProtectedRegion()
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 6)
            }
            ForEach(0..<6, id: \.self) { index in
                Text(L10n.format("ui.session_renamed_to_value", "\(index)"))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension SimplifiedChineseSnapshotTestCase {
    /// 同一个窗口测量上下两个控件并截图，不为几何断言重新挂载 SwiftUI。
    func renderDarkFeedback<Content: View>(
        size: CGSize,
        upperID: String,
        lowerID: String,
        @ViewBuilder content: (ThemeStore) -> Content
    ) async throws -> (image: UIImage, upper: CGRect, lower: CGRect, navigationBottom: CGFloat?) {
        let suiteName = "FeedbackSnapshotTests.Theme.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        let themeStore = ThemeStore(defaults: defaults)
        themeStore.mode = .dark
        let tokens = themeStore.tokens(for: .dark)

        let view = content(themeStore)
            .environmentObject(themeStore)
            .environment(\.colorScheme, .dark)
            .environment(\.horizontalSizeClass, .compact)
            .background(tokens.background)
        let snapshot = try await renderVisibleSnapshot(
            of: view, size: size, scheme: .dark, sizeClass: .compact, visible: [upperID, lowerID],
            ready: { _, frames in frames[0].maxY <= frames[1].minY }
        )
        return (snapshot.image, snapshot.frames[0], snapshot.frames[1], snapshot.navigationBottom)
    }
}
