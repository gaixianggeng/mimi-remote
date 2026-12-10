import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

@MainActor
final class ConversationImageGalleryTests: XCTestCase {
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

    func testImageAfterFoldableDiffOpensItsGalleryPageAndCopiesFullDiff() throws {
        let patch = foldableGalleryDiff
        let markdown = """
        ![A](https://example.test/a.png)

        ```diff
        \(patch)
        ```

        ![B](https://example.test/b.png)
        """
        let blocks = MarkdownParser.shared.parse(markdown).blocks
        let context = ConversationImageGalleryCollector.context(from: blocks)
        let chunks = ConversationMessageContent.markdownContentChunks(for: blocks)
        guard chunks.count == 3,
              case .codeBlock(_, let originalCode) = blocks.dropFirst().first?.kind,
              case .foldableDiff(let diff) = chunks[1],
              case .standard(let startIndex, let postDiffBlocks) = chunks[2] else {
            return XCTFail("应保留差异前后的两个独立 Markdown 段")
        }

        let body = MessageMarkdownBody(blocks: postDiffBlocks, style: galleryMarkdownStyle, blockIndexOffset: startIndex)
        for isExpanded in [false, true] {
            let code = diff.textContent(isExpanded: isExpanded).document(
                style: MessageTextStyle(markdown: galleryMarkdownStyle)
            )
            XCTAssertEqual(code.text.string.contains("+new-4"), isExpanded)
            XCTAssertEqual(try XCTUnwrap(code.codeBlocks.first).text, originalCode)

            let path = body.blockPath(at: 0)
            XCTAssertEqual(path, [2])
            let presentation = try XCTUnwrap(context.presentation(
                forBlockPath: path,
                fallbackSource: .markdown("https://example.test/b.png"),
                fallbackTitle: "B"
            ))
            XCTAssertEqual(presentation.items.map(\.title), ["A", "B"])
            XCTAssertEqual(presentation.initialIndex, 1)
        }
    }

    func testEveryStandardRunKeepsItsOffsetForNestedAndTopLevelImages() throws {
        let patch = foldableGalleryDiff
        let blocks = MarkdownParser.shared.parse("""
        ![A](https://example.test/a.png)

        ```diff
        \(patch)
        ```

        第一段

        第二段

        ![B](https://example.test/b.png)

        ```diff
        \(patch)
        ```

        > 引用说明
        >
        > ![C](https://example.test/c.png)
        """).blocks
        let chunks = ConversationMessageContent.markdownContentChunks(for: blocks)
        guard chunks.count == 5,
              case .standard(let middleStart, let middleBlocks) = chunks[2],
              case .standard(let finalStart, let finalBlocks) = chunks[4],
              case .blockquote(let quotedBlocks) = finalBlocks.first?.kind else {
            return XCTFail("应按两个可折叠差异保留三个独立 Markdown 段")
        }

        XCTAssertEqual(middleBlocks.count, 3)
        let middleBody = MessageMarkdownBody(blocks: middleBlocks, style: galleryMarkdownStyle, blockIndexOffset: middleStart)
        let finalBody = MessageMarkdownBody(blocks: finalBlocks, style: galleryMarkdownStyle, blockIndexOffset: finalStart)
        let quote = MessageMarkdownBody(blocks: quotedBlocks, style: galleryMarkdownStyle, blockPathPrefix: finalBody.blockPath(at: 0))
        let middleImagePath = middleBody.blockPath(at: 2)
        let quotedImagePath = quote.blockPath(at: 1)
        XCTAssertEqual(middleImagePath, [4])
        XCTAssertEqual(quotedImagePath, [6, 1])

        let context = ConversationImageGalleryCollector.context(from: blocks)
        XCTAssertEqual(context.items.map(\.title), ["A", "B", "C"])
        XCTAssertEqual(context.presentation(
            forBlockPath: middleImagePath, fallbackSource: .markdown("https://example.test/b.png"), fallbackTitle: "B"
        )?.initialIndex, 1)
        XCTAssertEqual(context.presentation(
            forBlockPath: quotedImagePath, fallbackSource: .markdown("https://example.test/c.png"), fallbackTitle: "C"
        )?.initialIndex, 2)
    }

    private var foldableGalleryDiff: String {
        (1...4).map { line in
            "@@ -\(line),2 +\(line),2 @@\n-old-\(line)\n+new-\(line)"
        }.joined(separator: "\n")
    }

    private var galleryMarkdownStyle: MarkdownStyle {
        MarkdownStyle.make(
            role: .assistant, colorScheme: .light, fontScale: 1, tokens: ThemeStore().tokens(for: .light)
        )
    }

    func testUserMarkdownAndStructuredImagesOpenAtTheirIndicesInOneGallery() throws {
        let blocks = MarkdownParser.shared.parse("![正文](file:///tmp/a.png)").blocks
        let inputs: [CodexAppServerUserInput] = [
            .image(url: "unsupported://bad"),
            .localImage(path: "/tmp/a.png"),
            .localImage(path: "/tmp/b.png")
        ]
        let sources = inputs.compactMap(ConversationImageSource.input)
        let context = ConversationImageGalleryCollector.context(from: blocks, userImages: sources)
        let body = try XCTUnwrap(context.presentation(forBlockPath: [0], fallbackSource: .localPath("/tmp/a.png"), fallbackTitle: nil))
        let attachment = try XCTUnwrap(context.presentation(forRawIndex: 2))

        XCTAssertEqual(body.items.map(\.source), [.localPath("/tmp/a.png"), .localPath("/tmp/a.png"), .localPath("/tmp/b.png")])
        XCTAssertEqual(body.items, attachment.items)
        XCTAssertEqual(Set(body.items.map(\.id)).count, 3)
        XCTAssertEqual(body.initialIndex, 0)
        XCTAssertNil(context.presentation(forRawIndex: 0))
        XCTAssertEqual(context.presentation(forRawIndex: 1)?.initialIndex, 1)
        XCTAssertEqual(attachment.initialIndex, 2)
    }

    func testAssistantMarkdownAndImageFileStripOpenAtTheirIndicesInOneGallery() throws {
        XCTAssertTrue(ConversationFileReferenceDetector.isImagePath("/tmp/shot.PNG"))
        XCTAssertTrue(ConversationFileReferenceDetector.isImagePath("/tmp/photo.heic"))
        XCTAssertFalse(ConversationFileReferenceDetector.isImagePath("/tmp/report.pdf"))
        XCTAssertFalse(ConversationFileReferenceDetector.isImagePath("/tmp/data.csv"))

        let markdown = "![正文](file:///tmp/one.png)\n\n/tmp/report.pdf\n\n/tmp/two.jpg"
        let blocks = MarkdownParser.shared.parse(markdown).blocks
        let references = ConversationFileReferencePresentation.references(in: markdown, renderedBlocks: blocks)
        let context = ConversationImageGalleryCollector.context(from: blocks, fileReferences: references)
        let body = try XCTUnwrap(context.presentation(forBlockPath: [0], fallbackSource: .localPath("/tmp/one.png"), fallbackTitle: nil))
        let strip = try XCTUnwrap(context.presentation(forFilePath: "/tmp/two.jpg"))

        XCTAssertEqual(body.items.map(\.source), [.localPath("/tmp/one.png"), .localPath("/tmp/two.jpg")])
        XCTAssertEqual(body.items, strip.items)
        XCTAssertEqual(body.initialIndex, 0)
        XCTAssertEqual(strip.initialIndex, 1)
        XCTAssertEqual(strip.items[1].displayCaption, "two.jpg")
        XCTAssertNil(context.presentation(forFilePath: "/tmp/report.pdf"))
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

    func testNewGalleryReadsChangedContentsAtSamePathBeforeDisplayingAndSharing() async throws {
        let path = "/tmp/gallery-replaced.png"
        let appStore = makeIsolatedAppStore()
        let item = ConversationImageGalleryItem(id: "0", source: .localPath(path), title: nil)
        var previousURL: URL?
        // 使用相同主机、路径和文件名，只改变授权响应中的图片内容。
        for width in [12, 24] {
            let data = try png(width: width)
            let response = FileReadResponse(path: path, name: "gallery-replaced.png", contentType: "image/png",
                                            size: Int64(data.count), contentBase64: data.base64EncodedString())
            let client = MockSessionStoreClient(projects: [], sessions: [], fileReadResults: [path: .success(response)])
            let denied = MockSessionStoreClient(projects: [], sessions: [], fileReadResults: [
                path: .failure(AgentAPIError.server(status: 403, message: "Access denied"))
            ])
            var currentClient = client
            let store = SessionStore(appStore: appStore, conversationStore: ConversationStore(),
                                     logStore: LogStore(), clientFactory: { currentClient })
            var shared: GallerySharePayload?
            let coordinator = makeCoordinator(items: [item], store: store) { shared = $0 }
            XCTAssertNil(coordinator.cachedState(for: 0).image)
            coordinator.publishSharePayload(for: 0)
            XCTAssertNil(shared)

            coordinator.loadIfNeeded(index: 0, forceRetry: false)
            await coordinator.tasks[0]?.task.value
            let image = try XCTUnwrap(coordinator.cachedState(for: 0).image)
            XCTAssertEqual(image.size.width / image.size.height, CGFloat(width) / 12, accuracy: 0.01)
            coordinator.publishSharePayload(for: 0)
            guard case .localFile = shared else { return XCTFail("预览就绪后可按需取原文件") }
            coordinator.loadOriginalIfNeeded(index: 0)
            await coordinator.tasks[0]?.task.value
            coordinator.publishSharePayload(for: 0)
            guard case .localFile = shared else { return XCTFail("已放大后分享仍需重验权限") }
            let url = try await coordinator.originalForSharing(at: 0)
            XCTAssertNotEqual(previousURL, url)
            XCTAssertEqual(try Data(contentsOf: url), data)
            XCTAssertEqual(client.requestedFileReadPaths, [path, path])
            previousURL = url

            currentClient = denied
            do {
                _ = try await coordinator.originalForSharing(at: 0)
                XCTFail("已打开的原件在权限撤回后不能分享")
            } catch AgentAPIError.server(let status, _) {
                XCTAssertEqual(status, 403)
            }
        }
    }

    func testPagingEvictsDistantLoadsAndReloadsCurrentShareOnReturn() async throws {
        let store = SessionStore(appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore())
        let items = try (0..<8).map { index in
            let data = try png(width: 12 + index)
            return ConversationImageGalleryItem(
                id: String(index), source: .markdown("data:image/png;base64,\(data.base64EncodedString())"), title: nil
            )
        }
        var shared: GallerySharePayload?
        let coordinator = makeCoordinator(items: items, store: store) { shared = $0 }
        let container = ImageGalleryContainerViewController(items: items, initialIndex: 0, reduceMotion: true, loader: coordinator)
        coordinator.container = container
        container.onPageChanged = { coordinator.publishSharePayload(for: $0) }
        container.loadViewIfNeeded()
        let firstLoad = try XCTUnwrap(coordinator.tasks[0])
        XCTAssertNil(coordinator.tasks[1], "当前图出现之前，邻图不争抢下载")

        // 同一轮主线程内快速前翻再回滑，使首轮被取消的任务和重载任务同时待完成。
        for index in Array(1..<items.count) + Array((0..<(items.count - 1)).reversed()) {
            container.scrollToPage(index: index)
            let window = Set([index - 1, index, index + 1].filter(items.indices.contains))
            XCTAssertNotNil(coordinator.states[index])
            XCTAssertTrue(Set(coordinator.states.keys).isSubset(of: window))
            XCTAssertTrue(Set(coordinator.tasks.keys).isSubset(of: window))
        }
        let reloaded = try XCTUnwrap(coordinator.tasks[0])
        XCTAssertTrue(firstLoad.task.isCancelled)
        XCTAssertNotEqual(firstLoad.id, reloaded.id)
        await firstLoad.task.value
        await reloaded.task.value
        guard case .image(let image) = shared else { return XCTFail("回滑后应恢复当前页的分享") }
        XCTAssertTrue(image === coordinator.states[0]?.image)
        XCTAssertEqual(image.size.width / image.size.height, 1, accuracy: 0.01)
        XCTAssertEqual(Set(coordinator.states.keys), [0, 1])
        coordinator.cancelAll()
    }

    private func png(width: Int) throws -> Data {
        let size = CGSize(width: CGFloat(width), height: 12)
        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        return try XCTUnwrap(image.pngData())
    }

    private func makeCoordinator(
        items: [ConversationImageGalleryItem], store: SessionStore, onShare: @escaping (GallerySharePayload?) -> Void
    ) -> ConversationImageGalleryPager.Coordinator {
        ConversationImageGalleryPager(
            items: items, hostScope: store.appStore.activeHostScope, sessionStore: store,
            currentIndex: .constant(0), reduceMotion: true, dismissTrigger: 0,
            onToggleChrome: {}, onDismissProgressChanged: { _ in },
            onCurrentSharePayloadChanged: { _, payload in onShare(payload) }, onRequestDismiss: {}
        ).makeCoordinator()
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

        let scoped = ScopedImageGalleryPresentation(selection: presentation, hostScope: store.appStore.activeHostScope)
        let view = ConversationImageGalleryViewer(presentation: scoped, sessionStore: store, onDismiss: {})
        let host = UIHostingController(rootView: view)
        host.loadViewIfNeeded()
        host.view.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
        host.view.layoutIfNeeded()

        XCTAssertEqual(host.view.bounds.size, CGSize(width: 400, height: 800))
    }
}
