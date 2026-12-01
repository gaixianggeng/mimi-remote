import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

@MainActor
final class ConversationImageGalleryTests: XCTestCase {
    override func tearDown() {
        ConversationPreviewFileCache.removeAll()
        super.tearDown()
    }

    func testCollectorTraversesNestedMarkdownImagesInDocumentOrderAndPreservesDuplicates() {
        let markdown = """
        ![首图](file:///tmp/first.png)

        > ![引用图](https://example.com/quote.png)

        - ![列表图](agentd-history-media://media-42)

        - [x] ![任务图](data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==)

        ![重复首图](file:///tmp/first.png)

        ![无效地址](unsupported://broken)
        """

        let blocks = MarkdownParser.shared.parse(markdown).blocks
        let context = ConversationImageGalleryCollector.context(from: blocks)

        XCTAssertEqual(context.items.count, 5, "应收集全部 5 张可预览图片并忽略不支持的地址")
        XCTAssertEqual(context.items.map(\.title), ["首图", "引用图", "列表图", "任务图", "重复首图"])
        XCTAssertEqual(Set(context.items.map(\.id)).count, 5, "同源重复图片也必须有独立 ID")

        let sortedPaths = context.indexByPath.sorted { $0.value < $1.value }.map(\.key)
        XCTAssertEqual(sortedPaths.count, 5)

        let firstPresentation = context.presentation(
            forBlockPath: sortedPaths[0],
            fallbackSource: .localPath("/tmp/first.png"),
            fallbackTitle: "首图"
        )
        XCTAssertEqual(firstPresentation?.initialIndex, 0)
        XCTAssertEqual(firstPresentation?.items.count, 5)

        let duplicatePresentation = context.presentation(
            forBlockPath: sortedPaths[4],
            fallbackSource: .localPath("/tmp/first.png"),
            fallbackTitle: "重复首图"
        )
        XCTAssertEqual(duplicatePresentation?.initialIndex, 4, "点击重复的第二张图应定位到自身索引")
    }

    func testUserImagePresentationMapsSelectionAcrossFilteredUnsupportedSources() {
        let sources: [ConversationImageSource] = [
            .unsupported("bad"),
            .localPath("/tmp/a.png"),
            .localPath("/tmp/b.png"),
            .historyMedia(id: "hist-3")
        ]

        let presentation = ConversationImageGalleryCollector.presentation(
            from: sources,
            selectingRawIndex: 2
        )

        XCTAssertEqual(presentation?.items.count, 3)
        XCTAssertEqual(presentation?.initialIndex, 1)
        XCTAssertEqual(presentation?.items[1].source, .localPath("/tmp/b.png"))
    }

    func testFileReferenceImageDetectionAndGallerySelection() {
        XCTAssertTrue(ConversationFileReferenceDetector.isImagePath("/tmp/shot.PNG"))
        XCTAssertTrue(ConversationFileReferenceDetector.isImagePath("/tmp/photo.heic"))
        XCTAssertFalse(ConversationFileReferenceDetector.isImagePath("/tmp/report.pdf"))
        XCTAssertFalse(ConversationFileReferenceDetector.isImagePath("/tmp/data.csv"))

        let refs = [
            ConversationFileReference(path: "/tmp/one.png", name: "one.png"),
            ConversationFileReference(path: "/tmp/two.jpg", name: "two.jpg"),
            ConversationFileReference(path: "/tmp/three.webp", name: "three.webp")
        ]
        let presentation = ConversationImageGalleryCollector.presentation(
            from: refs,
            selectingPath: "/tmp/two.jpg"
        )
        XCTAssertEqual(presentation?.items.count, 3)
        XCTAssertEqual(presentation?.initialIndex, 1)
        XCTAssertEqual(presentation?.items[1].displayCaption, "two.jpg")
    }

    func testDisplayCaptionHidesInternalURIsAndShortensRawLocalPath() {
        let dataItem = ConversationImageGalleryItem(
            id: "1",
            source: .dataURL(value: "data:image/png;base64,AA==", digest: "d1"),
            title: "data:image/png;base64,AA=="
        )
        XCTAssertNil(dataItem.displayCaption)

        let historyItem = ConversationImageGalleryItem(
            id: "2",
            source: .historyMedia(id: "abc"),
            title: "agentd-history-media://abc"
        )
        XCTAssertNil(historyItem.displayCaption)

        let rawLocalPathItem = ConversationImageGalleryItem(
            id: "3",
            source: .localPath("/tmp/screenshots/result.png"),
            title: "/tmp/screenshots/result.png"
        )
        XCTAssertEqual(rawLocalPathItem.displayCaption, "result.png")

        let titledItem = ConversationImageGalleryItem(
            id: "4",
            source: .localPath("/tmp/screenshots/result.png"),
            title: "渲染对比图"
        )
        XCTAssertEqual(titledItem.displayCaption, "渲染对比图")
    }

    func testDismissGestureMetricsRespectZoomAndDirection() {
        XCTAssertTrue(
            ConversationImageGalleryDismissMetrics.shouldBeginVerticalDismiss(
                velocity: CGPoint(x: 20, y: 300),
                zoomScale: 1.0
            ),
            "未放大且向下垂直拖拽应触发下拉返回"
        )
        XCTAssertFalse(
            ConversationImageGalleryDismissMetrics.shouldBeginVerticalDismiss(
                velocity: CGPoint(x: 20, y: 300),
                zoomScale: 1.5
            ),
            "放大状态下拖拽用于平移图片，不应触发下拉退出"
        )
        XCTAssertFalse(
            ConversationImageGalleryDismissMetrics.shouldBeginVerticalDismiss(
                velocity: CGPoint(x: -420, y: 80),
                zoomScale: 1.0
            ),
            "水平左右滑动用于切换图片，不应触发下拉退出"
        )
        XCTAssertFalse(
            ConversationImageGalleryDismissMetrics.shouldBeginVerticalDismiss(
                velocity: CGPoint(x: 0, y: -260),
                zoomScale: 1.0
            ),
            "向上滑动不应触发下拉退出"
        )

        XCTAssertTrue(ConversationImageGalleryDismissMetrics.shouldDismiss(translationY: 120, velocityY: 50))
        XCTAssertTrue(ConversationImageGalleryDismissMetrics.shouldDismiss(translationY: 50, velocityY: 600))
        XCTAssertFalse(ConversationImageGalleryDismissMetrics.shouldDismiss(translationY: 50, velocityY: 200))

        let midProgress = ConversationImageGalleryDismissMetrics.progress(forTranslationY: 160, containerHeight: 800)
        XCTAssertGreaterThan(midProgress, 0)
        XCTAssertLessThan(midProgress, 1)
        XCTAssertLessThan(ConversationImageGalleryDismissMetrics.backdropOpacity(forProgress: midProgress), 1)
        XCTAssertLessThan(ConversationImageGalleryDismissMetrics.imageScale(forProgress: midProgress), 1)
        XCTAssertGreaterThanOrEqual(ConversationImageGalleryDismissMetrics.imageScale(forProgress: 1), 0.58)
        XCTAssertEqual(ConversationImageGalleryDismissMetrics.chromeOpacity(forProgress: 0), 1)
        XCTAssertEqual(ConversationImageGalleryDismissMetrics.chromeOpacity(forProgress: 1), 0)
    }

    func testPreviewFileCacheIsolatesProfilesAndEvictsDeletedFiles() throws {
        let tempDir = FileManager.default.temporaryDirectory
        let fileA = tempDir.appendingPathComponent("gallery-cache-test-\(UUID().uuidString)-a.png")
        let fileB = tempDir.appendingPathComponent("gallery-cache-test-\(UUID().uuidString)-b.png")
        try Data([0x89, 0x50]).write(to: fileA)
        try Data([0x89, 0x50]).write(to: fileB)
        defer {
            try? FileManager.default.removeItem(at: fileA)
            try? FileManager.default.removeItem(at: fileB)
        }

        let idA = MediaRequestIdentity(profileID: "host-a", resourceID: "local:/tmp/shared.png")
        let idB = MediaRequestIdentity(profileID: "host-b", resourceID: "local:/tmp/shared.png")
        ConversationPreviewFileCache.store(fileA, for: idA)
        ConversationPreviewFileCache.store(fileB, for: idB)

        XCTAssertEqual(ConversationPreviewFileCache.cachedURL(for: idA), fileA)
        XCTAssertEqual(ConversationPreviewFileCache.cachedURL(for: idB), fileB)

        try FileManager.default.removeItem(at: fileA)
        XCTAssertNil(ConversationPreviewFileCache.cachedURL(for: idA), "临时文件被清理后应自动判定为未命中")
        XCTAssertEqual(ConversationPreviewFileCache.cachedURL(for: idB), fileB)
    }

    func testGalleryViewerHostsMultipleImagesWithoutCrash() {
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) }
        )
        let png = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
        let presentation = ConversationImageGalleryPresentation(
            items: [
                ConversationImageGalleryItem(id: "0", source: .markdown(png), title: "第一张"),
                ConversationImageGalleryItem(id: "1", source: .markdown(png), title: "第二张")
            ],
            initialIndex: 1
        )!

        let view = ConversationImageGalleryViewer(presentation: presentation, onDismiss: {})
            .environmentObject(store)
        let host = UIHostingController(rootView: view)
        host.loadViewIfNeeded()
        host.view.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
        host.view.layoutIfNeeded()

        XCTAssertEqual(host.view.bounds.size, CGSize(width: 400, height: 800))
    }
}
