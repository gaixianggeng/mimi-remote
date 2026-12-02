#if DEBUG
import SwiftUI

@MainActor
struct DebugAgyHTMLPreviewFixture: View {
    @StateObject private var store: SessionStore

    init(appStore: AppStore) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AgyHTMLFixtureProtocol.self]
        let client = AgentAPIClient(endpoint: "https://agy-preview.invalid", token: "fixture",
                                    session: URLSession(configuration: configuration))
        let conversation = ConversationStore()
        let store = SessionStore(appStore: appStore, conversationStore: conversation, logStore: LogStore(),
                                 clientFactory: { throw URLError(.notConnectedToInternet) },
                                 workspaceHostClientFactory: { client })
        let project = AgentProject(id: "demo", name: "Synthetic workspace", path: "/tmp/agy-preview-fixture")
        let date = Date(timeIntervalSince1970: 1_785_005_400)
        let session = AgentSession(id: "agy-preview", projectID: project.id, project: project.name, dir: project.path,
                                   title: "Synthetic agy preview", status: "history", source: "agy", runtimeProvider: "agy",
                                   resumeID: "agy-preview", createdAt: date, updatedAt: date)
        store.projects = [project]
        store.sidebarProjects = [project]
        store.sessions = [session]
        store.selectedProjectID = project.id
        store.selectedSessionID = session.id
        let text = """
        下面可以直接切换方案对比。

        <agent-embed src="file://\(AgyHTMLFixtureProtocol.path)"></agent-embed>

        ### 方案对比

        普通 HTML 文件：\(AgyHTMLFixtureProtocol.ordinaryPath)
        """
        let notification = CodexAppServerNotification(method: "item/completed", params: .object([
            "threadId": .string(session.id),
            "turnId": .string("turn"),
            "item": .object([
                "type": .string("agentMessage"),
                "id": .string("fixture-answer"),
                "text": .string(text),
                "phase": .string("final_answer")
            ])
        ]))
        var projector = CodexAppServerEventProjector()
        if case let .messageCompleted(message, metadata) = projector.project(notification) {
            conversation.completeMessage(message, metadata: metadata, fallbackSessionID: session.id)
        }
        _store = StateObject(wrappedValue: store)
    }

    var body: some View {
        ConversationView()
            .environmentObject(store)
            .environmentObject(store.conversationStore)
    }
}

private final class AgyHTMLFixtureProtocol: URLProtocol {
    static let path = "/tmp/agy-preview-fixture/preview.html"
    static let ordinaryPath = "/tmp/agy-preview-fixture/ordinary.html"
    private static var html: String {
        let script = ProcessInfo.processInfo.arguments.contains("--debug-agy-html-inline-only") ? "" : """
        <script src="\(AgyHTMLPreviewSource.scriptURL.absoluteString)"></script>
        """
        let zoomProbe = ProcessInfo.processInfo.arguments.contains("--debug-agy-html-zoom-probe") ? """
        <input id="zoom-probe" aria-label="Preview zoom" type="text" value="waiting" readonly tabindex="-1"
          style="position:absolute;z-index:1;pointer-events:none;transform-origin:top left;width:76px;font:14px system-ui">
        <script>
        const viewport = window.visualViewport;
        const zoomProbe = document.getElementById('zoom-probe');
        function reportZoom() {
          const scale = viewport.scale;
          zoomProbe.style.left = (viewport.pageLeft + 12 / scale) + 'px';
          zoomProbe.style.top = (viewport.pageTop + 12 / scale) + 'px';
          zoomProbe.style.transform = 'scale(' + (1 / scale) + ')';
          zoomProbe.value = scale.toFixed(3);
        }
        viewport.addEventListener('resize', reportZoom);
        viewport.addEventListener('scroll', reportZoom);
        reportZoom();
        </script>
        """ : ""
        return """
        <!doctype html>
        <html lang="en">
        <head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
        \(script)
        <style>
        body { font: 17px system-ui; padding: 24px; }
        h1 { font-size: 24px; font-weight: bold; }
        #static { background: #124191; color: white; padding: 12px; border-radius: 9px; margin: 12px 0; }
        #theme { background: var(--primary, #eeeeee); color: var(--primary-foreground, var(--foreground)); padding: 12px; }
        #toggle { margin: 12px 0; padding: 8px 12px; border: 1px solid currentColor; border-radius: 8px; }
        </style>
        </head>
        <body>
        <h1>Synthetic agy preview</h1>
        <div id="static">Static CSS control</div>
        <div id="grid" class="grid grid-cols-2 gap-4">
          <div id="tailwind-cell" class="rounded-lg bg-fuchsia-600 p-3 text-white">Tailwind A</div>
          <div class="rounded-lg bg-fuchsia-600 p-3 text-white">Tailwind B</div>
        </div>
        <p id="theme">Theme: missing</p>
        <p id="tailwind">Tailwind: pending</p>
        <button id="toggle" type="button">Switch to B</button>
        <p id="plan">Plan A visible</p>
        <a href="https://navigation-probe.invalid/exit">Leave preview</a>
        <script>
        const theme = document.getElementById('theme');
        const rootStyle = getComputedStyle(document.documentElement);
        if (rootStyle.getPropertyValue('--foreground').trim() &&
            getComputedStyle(theme).backgroundColor !== 'rgb(238, 238, 238)' &&
            rootStyle.getPropertyValue('--card-border').trim() &&
            rootStyle.getPropertyValue('--primary-foreground').trim()) {
          theme.textContent = 'Theme: ' + rootStyle.colorScheme;
        }
        const grid = document.getElementById('grid');
        const cell = document.getElementById('tailwind-cell');
        const styleProbe = setInterval(() => {
          if (getComputedStyle(grid).display === 'grid' && getComputedStyle(cell).backgroundColor !== 'rgba(0, 0, 0, 0)') {
            document.getElementById('tailwind').textContent = 'Tailwind: applied';
            clearInterval(styleProbe);
          }
        }, 100);
        setTimeout(() => {
          clearInterval(styleProbe);
          if (document.getElementById('tailwind').textContent === 'Tailwind: pending') {
            const runtime = window.tailwind ? 'loaded' : 'missing';
            document.getElementById('tailwind').textContent = 'Tailwind: ' + runtime;
          }
        }, 5000);
        document.getElementById('toggle').addEventListener('click', () => {
          document.getElementById('plan').textContent = 'Plan B visible';
        });
        </script>
        \(zoomProbe)
        </body>
        </html>
        """
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "agy-preview.invalid",
              url.path == "/api/files/read", request.httpMethod == "POST",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture",
              let stream = request.httpBody.map({ InputStream(data: $0) }) ?? request.httpBodyStream else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }

        stream.open()
        defer { stream.close() }
        guard let input = try? JSONSerialization.jsonObject(with: stream) as? [String: String],
              let path = input["path"], [Self.path, Self.ordinaryPath].contains(path) else {
            client?.urlProtocol(self, didFailWithError: URLError(.noPermissionsToReadFile))
            return
        }
        let content = Data((path == Self.path ? Self.html : "<h1>Ordinary file preview</h1>").utf8)
        let data = try! JSONEncoder().encode(FileReadResponse(
            path: path, name: URL(fileURLWithPath: path).lastPathComponent, contentType: "text/html",
            size: Int64(content.count), contentBase64: content.base64EncodedString()
        ))
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
#endif
