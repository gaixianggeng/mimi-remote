import SwiftUI
import WebKit

struct AgyHTMLPreview: Identifiable {
    let name: String
    let fileURL: URL

    var id: URL { fileURL }
}

struct AgyHTMLPreviewView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var themeStore: ThemeStore
    @State private var page: AgyHTMLPreviewPage?
    @State private var failed = false
    let preview: AgyHTMLPreview

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            previewContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
        }
        .task { await preparePage() }
    }

    // Keep dismissal in the sheet layout, outside WebKit's zoomable viewport.
    private var header: some View {
        HStack(spacing: 12) {
            Button {
                dismiss()
            } label: {
                Text(L10n.text("ui.close"))
                    .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("conversation.agyHTML.close")

            Text(verbatim: preview.name)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
                .accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(themeStore.tokens(for: colorScheme).surface)
    }

    @ViewBuilder
    private var previewContent: some View {
        if failed {
            ContentUnavailableView(
                L10n.text("ui.file_preview_file_read_failed"), systemImage: "doc.badge.exclamationmark"
            )
        } else if let page {
            VStack(spacing: 0) {
                if page.missingTailwind {
                    Text(L10n.text("ui.file_preview_agy_styles_unavailable"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(10)
                }
                AgyHTMLWebView(page: page) {
                    failed = true
                }
            }
        } else {
            ProgressView()
        }
    }

    private func preparePage() async {
        do {
            let url = preview.fileURL
            let data = try await Task.detached(priority: .userInitiated) {
                try Data(contentsOf: url)
            }.value
            let source = try AgyHTMLPreviewSource(data: data)
            let tailwind = source.usesTailwind ? try? await AgyTailwindDownload.fetch() : nil
            try Task.checkCancellation()
            guard let ruleList = try await WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "MimiAgyHTMLPreview",
                encodedContentRuleList: """
                [
                  {"trigger":{"url-filter":"^https?:"},"action":{"type":"block"}},
                  {"trigger":{"url-filter":"^wss?:"},"action":{"type":"block"}},
                  {"trigger":{"url-filter":"^ftp:"},"action":{"type":"block"}},
                  {"trigger":{"url-filter":"^file:"},"action":{"type":"block"}}
                ]
                """
            ) else {
                throw URLError(.cannotLoadFromNetwork)
            }
            try Task.checkCancellation()
            page = AgyHTMLPreviewPage(
                html: source.document(themeCSS: themeCSS),
                tailwind: tailwind,
                missingTailwind: source.usesTailwind && tailwind == nil,
                ruleList: ruleList
            )
        } catch {
            if !Task.isCancelled {
                failed = true
            }
        }
    }

    private var themeCSS: String {
        let tokens = themeStore.tokens(for: colorScheme)
        let isDark = tokens.resolvedScheme == .dark
        let traits = UITraitCollection(userInterfaceStyle: isDark ? .dark : .light)
        func cssColor(_ color: Color) -> String {
            let uiColor = UIColor(color).resolvedColor(with: traits)
            var red: CGFloat = 0
            var green: CGFloat = 0
            var blue: CGFloat = 0
            var alpha: CGFloat = 0
            uiColor.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
            func channel(_ component: CGFloat) -> Int {
                Int((min(max(component, 0), 1) * 255).rounded())
            }
            return "rgb(\(channel(red)) \(channel(green)) \(channel(blue)) / \(Int((alpha * 100).rounded()))%)"
        }

        return """
        :root {
            color-scheme: \(isDark ? "dark" : "light");
            --background: \(cssColor(tokens.conversationCanvasBackground));
            --foreground: \(cssColor(tokens.conversationPrimaryText));
            --card: \(cssColor(tokens.elevatedSurface));
            --card-background: var(--card);
            --card-foreground: var(--foreground);
            --primary: \(cssColor(tokens.primaryAction));
            --primary-foreground: \(cssColor(tokens.primaryActionForeground));
            --muted: \(cssColor(tokens.surface));
            --muted-foreground: \(cssColor(tokens.conversationSecondaryText));
            --border: \(cssColor(tokens.border));
            --card-border: var(--border);
        }
        html { background-color: var(--background); color: var(--foreground); }
        """
    }
}

struct AgyHTMLPreviewSource {
    static let scriptURL = URL(string: "https://www.gstatic.com/antigravity/web/dev/tailwindcss.min.js")!
    fileprivate static let localScheme = "mimi-agy-preview"
    fileprivate static let documentURL = URL(string: "\(localScheme)://artifact/preview.html")!
    fileprivate static let localScriptURL = URL(string: "\(localScheme)://artifact/tailwind.js")!
    private static let tailwindReference = try! NSRegularExpression(
        pattern: #"(<script\b(?:"[^"]*"|'[^']*'|[^"'<>])*?\ssrc\s*=\s*)(["'])\#(NSRegularExpression.escapedPattern(for: scriptURL.absoluteString))\2"#,
        options: .caseInsensitive
    )
    // The first tokens in the document set policy before any artifact content is parsed.
    // The content rule list also blocks network loads independently of these directives.
    private static let policy = [
        "default-src 'none'",
        "script-src 'unsafe-inline' \(localScheme):",
        "style-src 'unsafe-inline'",
        "img-src data:",
        "base-uri 'none'",
        "form-action 'none'"
    ].joined(separator: "; ")

    let usesTailwind: Bool
    private let html: String

    init(data: Data) throws {
        guard let source = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        let range = NSRange(source.startIndex..., in: source)
        usesTailwind = Self.tailwindReference.firstMatch(in: source, range: range) != nil
        html = Self.tailwindReference.stringByReplacingMatches(
            in: source, range: range, withTemplate: "$1$2\(Self.localScriptURL.absoluteString)$2"
        )
    }

    func document(themeCSS: String) -> Data {
        Data("""
        <!doctype html>
        <meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="\(Self.policy)">
        <style>\(themeCSS)</style>
        \(html)
        """.utf8)
    }
}

private final class AgyTailwindDownload: NSObject, URLSessionTaskDelegate {
    static func fetch() async throws -> Data {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 6
        let session = URLSession(configuration: configuration, delegate: AgyTailwindDownload(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let maxSize = 1_048_576
        let (bytes, response) = try await session.bytes(from: AgyHTMLPreviewSource.scriptURL)
        guard let response = response as? HTTPURLResponse, response.statusCode == 200,
              response.mimeType == "text/javascript" || response.mimeType == "application/javascript",
              response.expectedContentLength <= maxSize else {
            throw URLError(.badServerResponse)
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maxSize else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        guard !data.isEmpty else { throw URLError(.zeroByteResource) }
        return data
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

private final class AgyHTMLPreviewPage: NSObject, WKURLSchemeHandler {
    let html: Data
    let tailwind: Data?
    let missingTailwind: Bool
    let ruleList: WKContentRuleList

    init(html: Data, tailwind: Data?, missingTailwind: Bool, ruleList: WKContentRuleList) {
        self.html = html
        self.tailwind = tailwind
        self.missingTailwind = missingTailwind
        self.ruleList = ruleList
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        let url = task.request.url
        let resource: (data: Data, mimeType: String)
        switch url {
        case AgyHTMLPreviewSource.documentURL:
            resource = (html, "text/html")
        case AgyHTMLPreviewSource.localScriptURL:
            guard let tailwind else {
                task.didFailWithError(URLError(.resourceUnavailable))
                return
            }
            resource = (tailwind, "text/javascript")
        default:
            task.didFailWithError(URLError(.resourceUnavailable))
            return
        }
        guard let url, task.request.httpMethod == "GET" else {
            task.didFailWithError(URLError(.unsupportedURL))
            return
        }
        task.didReceive(URLResponse(url: url, mimeType: resource.mimeType, expectedContentLength: resource.data.count,
                                    textEncodingName: "utf-8"))
        task.didReceive(resource.data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}

private struct AgyHTMLWebView: UIViewRepresentable {
    let page: AgyHTMLPreviewPage
    let onFailure: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onFailure: onFailure)
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.userContentController.add(page.ruleList)
        configuration.setURLSchemeHandler(page, forURLScheme: AgyHTMLPreviewSource.localScheme)
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.accessibilityIdentifier = "conversation.agyHTML.web"
        view.uiDelegate = context.coordinator
        view.navigationDelegate = context.coordinator
        view.load(URLRequest(url: AgyHTMLPreviewSource.documentURL))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        view.uiDelegate = nil
        view.navigationDelegate = nil
        view.stopLoading()
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        private let onFailure: () -> Void
        private var hasStarted = false

        init(onFailure: @escaping () -> Void) {
            self.onFailure = onFailure
        }

        func webView(
            _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            guard action.targetFrame?.isMainFrame == true, let url = action.request.url else {
                decisionHandler(.cancel)
                return
            }
            if !hasStarted, url == AgyHTMLPreviewSource.documentURL {
                hasStarted = true
                decisionHandler(.allow)
                return
            }
            var location = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let hasFragment = location?.fragment != nil
            location?.fragment = nil
            let samePageLink = action.navigationType == .linkActivated && hasFragment
                && location?.url == AgyHTMLPreviewSource.documentURL
            decisionHandler(samePageLink ? .allow : .cancel)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if (error as? URLError)?.code != .cancelled {
                onFailure()
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            if (error as? URLError)?.code != .cancelled {
                onFailure()
            }
        }

        func webView(
            _ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
            initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
            decisionHandler: @escaping (WKPermissionDecision) -> Void
        ) {
            decisionHandler(.deny)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            onFailure()
        }
    }
}
