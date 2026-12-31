#if DEBUG
import SwiftUI

/// 离线 UI 回归：真实图片视图和 SessionStore，只替换 HTTP 传输，不读主机文件。
struct DebugImageRecoveryFixture: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @StateObject private var store: SessionStore
    @StateObject private var themeStore = ThemeStore()
    @State private var reads = 0
    @State private var galleryPresentation: ScopedImageGalleryPresentation?
    private let isMultiImageGalleryMode: Bool
    private let isMixedFilesMode: Bool

    init(appStore: AppStore) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ImageRecoveryFixtureProtocol.self]
        let client = AgentAPIClient(endpoint: "https://image-recovery.invalid", token: "fixture",
                                    session: URLSession(configuration: configuration))
        _store = StateObject(wrappedValue: SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
            workspaceHostClientFactory: { client }
        ))
        self.isMixedFilesMode = ProcessInfo.processInfo.arguments.contains("--debug-mixed-file-references")
        self.isMultiImageGalleryMode = ProcessInfo.processInfo.arguments.contains("--debug-image-gallery-multi")
    }

    var body: some View {
        Group {
            if isMixedFilesMode || isMultiImageGalleryMode {
                galleryFixture
            } else {
                VStack(spacing: 20) {
                    ConversationImagePreview(source: .localPath(ImageRecoveryFixtureProtocol.path), title: nil,
                                             style: .make(role: .assistant, colorScheme: .light), showsCaption: false)
                        .environmentObject(store)
                    Text(reads, format: .number.grouping(.never))
                        .accessibilityIdentifier("image.fixture.reads")
                }
                .padding()
                .task {
                    while !Task.isCancelled {
                        reads = ImageRecoveryFixtureProtocol.readCount
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                }
            }
        }
        .environmentObject(themeStore)
        .environmentObject(store)
    }

    private var galleryFixture: some View {
        Group {
            if isMixedFilesMode {
                mixedFilesFixture
            } else {
                multiImageGalleryFixture
            }
        }
        .environment(\.presentConversationImageGallery) { presentation in
            galleryPresentation = ScopedImageGalleryPresentation(selection: presentation, hostScope: store.appStore.activeHostScope)
        }
        .fullScreenCover(item: $galleryPresentation) { presentation in
            ConversationImageGalleryViewer(presentation: presentation, sessionStore: store) {
                galleryPresentation = nil
            }
            .presentationBackground(.clear)
        }
    }

    private var mixedFilesFixture: some View {
        GeometryReader { geometry in
            let layout = ConversationLayout(containerWidth: geometry.size.width, horizontalSizeClass: horizontalSizeClass)
            ScrollView {
                ConversationMessageContent(
                    message: MixedFileFixture.message, layout: layout, skills: [],
                    retry: { _ in }, stop: {}, previewFile: { try await store.previewFile(path: $0) }
                )
                .padding(.horizontal, layout.horizontalInset)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityIdentifier("image.fixture.mixedFiles")
            .accessibilityValue(Text(verbatim: String(reads)))
        }
        .task {
            while !Task.isCancelled {
                reads = ImageRecoveryFixtureProtocol.documentReadCount
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    private var multiImageGalleryFixture: some View {
        // 合成 PNG 依次为 40×20、20×20、20×40，保留中间的方图用于双轴平移。
        let landscape = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAACgAAAAUCAIAAABwJOjsAAAAJElEQVR4nGM4EmQ8IIhh1OJRi0ctHrV41OJRi0ctHrV45FgMAGq2BF3NOAz1AAAAAElFTkSuQmCC"
        let square = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAABQAAAAUCAYAAACNiR0NAAAAHklEQVR4nGNQKLjzn5qYYdTAUQNHDRw1cNTAkWogAJhax16XIFzAAAAAAElFTkSuQmCC"
        let portrait = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAABQAAAAoCAIAAABxU02MAAAAJElEQVR4nGMwmhhNNmIY1TyqeVTzqOZRzaOaRzWPah7VTC4CAMn1fe5jtnuCAAAAAElFTkSuQmCC"
        let markdown = """
        返回三张示例图片：

        ![第一张](\(landscape))

        ![第二张](\(square))

        ![第三张](\(portrait))
        """
        let blocks = MarkdownParser.shared.parse(markdown).blocks
        return ScrollView {
            MessageMarkdownBody(
                blocks: blocks,
                style: .make(role: .assistant, colorScheme: .light),
                fillsWidth: true
            )
            .padding(20)
        }
        .accessibilityIdentifier("image.fixture.multiContainer")
    }
}

private enum MixedFileFixture {
    static let notes = "/tmp/file-preview-fixture/reading-notes.md"
    static let chart = "/tmp/file-preview-fixture/trend.png"
    static let layout = "/tmp/file-preview-fixture/layout.png"
    static let message = ConversationMessage(
        stableID: "mixed-file-references-fixture", role: .assistant,
        content: """
        导出的文件

        [阅读说明](file://\(notes)) · [趋势图](file://\(chart)) · [布局图](file://\(layout))
        """
    )

    static func payload(for path: String) -> FileReadResponse? {
        let base64: String
        let contentType: String
        switch path {
        case notes:
            base64 = Data("# Export reading notes\n\nThe two images show a trend and a layout.".utf8).base64EncodedString()
            contentType = "text/markdown"
        case chart:
            // 合成的 192×96 柱状图。
            base64 = "iVBORw0KGgoAAAANSUhEUgAAAMAAAABgCAMAAAB8Ho3bAAAAFVBMVEXx9fobLkQccH08oKH+/v3P3OP7uHxkvbsEAAAArklEQVR42u3aSQqAMBAAwbj9/8seDShBcVxGq885TGncwNIlrwAAAAAAhADGZgAALmKAqwHDKgBbCAAA4A8ASVJIY7IAAADeD6g+bwEAAHYDpjuqRjuy6j1noHlsM2yhjdH6JQAAAIAHbpAAACdHAwAACALEv+lXo51cZQvlBlz8iAIAyAiIHA0AAACg7v7RAD4DiH6Hf+h7wBYCAAAAAAAAyP6zRzMAAABJkkqZAXitpR5zXjdKAAAAAElFTkSuQmCC"
            contentType = "image/png"
        case layout:
            // 合成的 96×192 卡片布局图，宽高比和像素均与第一张不同。
            base64 = "iVBORw0KGgoAAAANSUhEUgAAAGAAAADACAMAAADMWpbkAAAAFVBMVEXx9fobLkQccH08oKH+/v3P3OP7uHxkvbsEAAAAtElEQVR42u3ZMQ6DMBAEQJKY/P/JVKEwEkqss/GR2Q9MsXBIy/LonAUASASU0wA8Rd8Ar0OyAUoGtAMisqeEBwDoAzzrjAF++Lr8K5C/ZADAuQ4F1ubMAii5SwdzAUoO7mBGQMkAAOBiQMQoCACEAYe/jWOAwEntrkD+kgEA59ooqGSjoJKNggAAAGAUFKOgNxkwKfCuMwYInNTuCuQvGQBwro2CSjYKKtkoCAAAAEZBEflkAwKduLrXHUlQAAAAAElFTkSuQmCC"
            contentType = "image/png"
        default:
            return nil
        }
        let size = Data(base64Encoded: base64)!.count
        return FileReadResponse(path: path, name: URL(fileURLWithPath: path).lastPathComponent,
                                contentType: contentType, size: Int64(size), contentBase64: base64)
    }
}

private final class ImageRecoveryFixtureProtocol: URLProtocol {
    static let path = "/tmp/mimi-image-recovery-fixture.png"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var reads = 0
    nonisolated(unsafe) private static var documentReads = 0
    static var documentReadCount: Int { lock.withLock { documentReads } }
    static var readCount: Int { lock.withLock { reads } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    // URLSession 可能将原始 JSON 请求体转换为流；两次读取都必须请求同一条授权路径。
    private static func requestedPath(in request: URLRequest) -> String? {
        guard let stream = request.httpBody.map({ InputStream(data: $0) }) ?? request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        let payload = try? JSONSerialization.jsonObject(with: stream) as? [String: String]
        return payload?["path"]
    }

    override func startLoading() {
        guard let url = request.url, url.host == "image-recovery.invalid",
              url.path == "/api/files/read", request.httpMethod == "POST",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture",
              let path = Self.requestedPath(in: request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--debug-mixed-file-references"), let payload = MixedFileFixture.payload(for: path) {
            if path == MixedFileFixture.notes {
                Self.lock.withLock { Self.documentReads += 1 }
            }
            finish(url: url, status: 200, body: try! JSONEncoder().encode(payload))
            return
        }
        guard path == Self.path else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let count = Self.lock.withLock { Self.reads += 1; return Self.reads }
        let revokeAfterThumbnail = arguments.contains("--debug-image-recovery-revoke-after-thumbnail")
        if count == 1 && !revokeAfterThumbnail {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        let denied = arguments.contains("--debug-image-recovery-denied") || (revokeAfterThumbnail && count > 1)
        let body: Data
        if denied {
            body = Data(#"{"error":"file is outside authorization scope"}"#.utf8)
        } else {
            // 合成的 20×20 PNG；不是用户图片或从本机路径读取的内容。
            let png = "iVBORw0KGgoAAAANSUhEUgAAABQAAAAUCAYAAACNiR0NAAAAHklEQVR4nGNQKLjzn5qYYdTAUQNHDRw1cNTAkWogAJhax16XIFzAAAAAAElFTkSuQmCC"
            body = try! JSONEncoder().encode(FileReadResponse(
                path: Self.path, name: "retry-fixture.png", contentType: "image/png",
                size: Int64(Data(base64Encoded: png)!.count), contentBase64: png
            ))
        }
        finish(url: url, status: denied ? 403 : 200, body: body)
    }

    private func finish(url: URL, status: Int, body: Data) {
        let response = HTTPURLResponse(url: url, statusCode: status,
                                       httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
#endif
