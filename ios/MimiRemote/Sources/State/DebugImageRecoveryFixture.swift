#if DEBUG
import SwiftUI

/// 离线 UI 回归：真实图片视图和 SessionStore，只替换 HTTP 传输，不读主机文件。
struct DebugImageRecoveryFixture: View {
    @StateObject private var store: SessionStore
    @StateObject private var themeStore = ThemeStore()
    @State private var reads = 0
    @State private var galleryPresentation: ScopedImageGalleryPresentation?
    private let isMultiImageGalleryMode: Bool

    init(appStore: AppStore) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ImageRecoveryFixtureProtocol.self]
        let client = AgentAPIClient(endpoint: "https://image-recovery.invalid", token: "fixture",
                                    session: URLSession(configuration: configuration))
        _store = StateObject(wrappedValue: SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
            workspaceHostClientFactory: { client }
        ))
        self.isMultiImageGalleryMode = ProcessInfo.processInfo.arguments.contains("--debug-image-gallery-multi")
    }

    var body: some View {
        Group {
            if isMultiImageGalleryMode {
                multiImageGalleryFixture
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
}

private final class ImageRecoveryFixtureProtocol: URLProtocol {
    static let path = "/tmp/mimi-image-recovery-fixture.png"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var reads = 0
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
              Self.requestedPath(in: request) == Self.path else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let count = Self.lock.withLock { Self.reads += 1; return Self.reads }
        let arguments = ProcessInfo.processInfo.arguments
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
        let response = HTTPURLResponse(url: url, statusCode: denied ? 403 : 200,
                                       httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
#endif
