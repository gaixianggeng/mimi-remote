import UIKit
import XCTest
@testable import MimiRemote

/// Captures one representative poll per outcome without collecting UI text or identifiers.
@MainActor
struct WorkspaceBottomGapDiagnostics {
    enum Stage: String {
        case noTabBar
        case noVerticalScroll
        case scrollNotAtBottom
        case noLastElement
        case zeroLastElementHeight
        case tabBarOutsideExpectedScreenArea
        case measured
    }

    private struct ScrollGeometry: Encodable {
        let windowFrame: CGRect
        let viewport: CGSize
        let contentSize: CGSize
        let contentOffset: CGPoint
        let topInset: CGFloat
        let bottomInset: CGFloat

        @MainActor
        init(_ scroll: UIScrollView, in window: UIWindow) {
            windowFrame = scroll.convert(scroll.bounds, to: window)
            viewport = scroll.bounds.size
            contentSize = scroll.contentSize
            contentOffset = scroll.contentOffset
            topInset = scroll.adjustedContentInset.top
            bottomInset = scroll.adjustedContentInset.bottom
        }
    }

    private struct Poll: Encodable {
        var windowFrame = CGRect.zero
        var hostBounds = CGRect.zero
        var windowIsKey = false
        var tabFrameInWindow: CGRect?
        var tabFrameOnScreen: CGRect?
        var scrollCandidateCount = 0
        var scrollCandidates: [ScrollGeometry] = []
        var selectedScroll: ScrollGeometry?
        var targetScrollBottom: CGFloat?
        var lastElementPresent: Bool?
        var lastElementFrameOnScreen: CGRect?
        var workspaceCount = 0
        var sessionCount = 0
        var expectedFixtureSessionInStore: Bool?
        var codexAvailable = false
        var codexConfirmed = false
        var measuredGap: CGFloat?
    }

    private struct Report: Encodable {
        let page: String
        let stageCounts: [String: Int]
        let latestPollByStage: [String: Poll]
    }

    let isSessionPage: Bool
    private var current = Poll()
    private var stageCounts: [String: Int] = [:]
    private var latestPollByStage: [String: Poll] = [:]

    init(isSessionPage: Bool) {
        self.isSessionPage = isSessionPage
    }

    mutating func recordLayout(
        window: UIWindow,
        host: UIViewController,
        tabBar: UITabBar?,
        scrolls: [UIScrollView],
        store: SessionStore
    ) {
        current = Poll()
        current.windowFrame = window.frame
        current.hostBounds = host.view.bounds
        current.windowIsKey = window.isKeyWindow
        if let tabBar {
            current.tabFrameInWindow = tabBar.convert(tabBar.bounds, to: window)
            current.tabFrameOnScreen = UIAccessibility.convertToScreenCoordinates(tabBar.bounds, in: tabBar)
        }
        current.scrollCandidateCount = scrolls.count
        current.scrollCandidates = scrolls.prefix(8).map { ScrollGeometry($0, in: window) }
        current.workspaceCount = store.sidebarProjects.count
        current.sessionCount = store.sessions.count
        if isSessionPage {
            current.expectedFixtureSessionInStore = store.sessions.contains { $0.id == "sess-18" }
        }
        current.codexAvailable = store.availableRuntimeProviders.contains("codex")
        current.codexConfirmed = store.confirmedRuntimeProviders.contains("codex")
    }

    mutating func recordSelectedScroll(_ scroll: UIScrollView, targetBottom: CGFloat) {
        if let window = scroll.window {
            current.selectedScroll = ScrollGeometry(scroll, in: window)
        }
        current.targetScrollBottom = targetBottom
    }

    mutating func recordLastElement(_ element: NSObject?) {
        current.lastElementPresent = element != nil
        current.lastElementFrameOnScreen = element?.accessibilityFrame
    }

    mutating func blocked(_ stage: Stage) -> Bool {
        record(stage)
        return false
    }

    mutating func measured(_ gap: CGFloat?) -> Bool {
        current.measuredGap = gap
        record(.measured)
        return true
    }

    func attachment() -> XCTAttachment {
        let page = isSessionPage ? "sessions" : "suggestions"
        let report = Report(page: page, stageCounts: stageCounts, latestPollByStage: latestPollByStage)
        let data = (try? JSONEncoder().encode(report)) ?? Data()
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "workspace-bottom-gap-\(page)"
        attachment.lifetime = .keepAlways
        return attachment
    }

    private mutating func record(_ stage: Stage) {
        stageCounts[stage.rawValue, default: 0] += 1
        latestPollByStage[stage.rawValue] = current
    }
}
