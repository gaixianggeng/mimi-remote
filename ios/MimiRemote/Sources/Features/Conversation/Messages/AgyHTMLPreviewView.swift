import CryptoKit
import SwiftUI
import WebKit

struct HTMLPreviewView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSize
    @Environment(\.verticalSizeClass) private var verticalSize
    @EnvironmentObject private var themeStore: ThemeStore
    @EnvironmentObject private var store: SessionStore
    @State private var page: AgyHTMLPreviewPage?
    @State private var session = HTMLWebSession()
    @State private var version = ""
    @State private var notice: String?
    @State private var retry = 0
    @State private var isClosing = false
    @State private var capturing = false
    @State private var showsSliders = false
    @State private var feedback: HTMLFeedback?
    let request: HTMLPreviewRequest
    let previews: ConversationHTMLPreviews

    private var isCurrent: Bool {
        previews.presented?.id == request.id && store.canDisplayHTML(request)
    }

    private var inlineSliders: Bool { horizontalSize == .compact || verticalSize == .compact }

    private var title: String {
        let label = HTMLArtifact.cleanLabel(session.metadata?.title ?? "")
        return label.isEmpty ? request.artifact.name : label
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        ZStack {
            VStack(spacing: 0) {
                header
                Divider()
                if let notice {
                    Text(verbatim: notice)
                        .font(.footnote).foregroundStyle(.secondary)
                        .padding(.horizontal).padding(.vertical, 6)
                        .fixedSize(horizontal: false, vertical: true)
                }
                previewContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                    .allowsHitTesting(!capturing && !isClosing)
                if session.ready {
                    Divider()
                    if inlineSliders, showsSliders, session.metadata?.controls.isEmpty == false {
                        HTMLSliderPanel(session: session, compact: true)
                    } else {
                        footer
                    }
                }
            }
            .accessibilityHidden(feedback != nil)
            .allowsHitTesting(feedback == nil)
            .disabled(feedback != nil)
            if let feedback {
                HTMLFeedbackView(
                    feedback: feedback,
                    canCommit: { isCurrent && self.feedback?.id == feedback.id && session.ready && !isClosing },
                    onCancel: { self.feedback = nil }, onCommit: close
                )
                    .id(feedback.id)
                    .background(tokens.surface.ignoresSafeArea())
            }
        }
        .background(tokens.surface.ignoresSafeArea())
        .preferredColorScheme(themeStore.preferredColorScheme)
        .tint(tokens.accent)
        .onChange(of: session.metadata?.controls.isEmpty) { _, empty in
            if empty != false { showsSliders = false }
        }
        .onChange(of: store.canDisplayHTML(request), initial: true) { _, authorized in
            if !authorized, previews.presented?.id == request.id {
                previews.reset()
                dismiss()
            }
        }
        .task(id: retry) { await preparePage() }
        .task(id: page != nil) {
            guard page != nil else { return }
            do { try await Task.sleep(for: .seconds(12)) } catch { return }
            if !session.ready { session.failure = .rendering }
        }
    }

    // Keep navigation and capture outside WebKit's zoomable viewport.
    private var header: some View {
        HStack(spacing: 12) {
            Button(action: close) {
                Text(L10n.text("ui.close")).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(themeStore.tokens(for: colorScheme).accent)
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("conversation.agyHTML.close")
            Text(verbatim: title)
                .font(themeStore.uiFont(.headline)).lineLimit(1).truncationMode(.middle)
                .foregroundStyle(themeStore.tokens(for: colorScheme).primaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
            if let metadata = session.metadata, session.ready, !metadata.controls.isEmpty {
                Button { showsSliders.toggle() } label: {
                    if inlineSliders && showsSliders {
                        Text(L10n.text("ui.done")).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    } else {
                        Image(systemName: "slider.horizontal.3").frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                }
                .accessibilityLabel(L10n.text(inlineSliders && showsSliders ? "ui.done" : "ui.html_adjust"))
                .accessibilityIdentifier("conversation.html.adjust")
                .disabled(capturing || isClosing)
                .popover(isPresented: Binding(
                    get: { !inlineSliders && showsSliders },
                    set: { if !inlineSliders { showsSliders = $0 } }
                )) {
                    HTMLSliderPanel(session: session, compact: false)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    @ViewBuilder private var previewContent: some View {
        if let error = session.failure {
            ContentUnavailableView {
                Label(L10n.text("ui.html_unavailable"), systemImage: "doc.badge.exclamationmark")
            } description: {
                if error != .unavailable { Text(error.localizedDescription) }
            } actions: {
                Button(L10n.text("ui.retry")) {
                    page = nil
                    session = HTMLWebSession()
                    notice = nil
                    retry += 1
                }.buttonStyle(.bordered)
            }
        } else if let page {
            AgyHTMLWebView(page: page, session: session)
                .overlay { if !session.ready { ProgressView() } }
        } else {
            ProgressView()
        }
    }

    private var footer: some View {
        VStack(spacing: 6) {
            if let metadata = session.metadata, metadata.variants.count > 1 {
                HStack(spacing: 12) {
                    sceneButton(metadata, direction: -1)
                    Text(verbatim: "\(metadata.scene + 1) / \(metadata.variants.count)  \(metadata.sceneLabel ?? "")")
                        .font(themeStore.uiFont(.subheadline)).lineLimit(1)
                        .foregroundStyle(themeStore.tokens(for: colorScheme).primaryText)
                    sceneButton(metadata, direction: 1)
                }
            }
            if let destination = store.quoteDestination(for: request.selection) {
                if !destination.acceptsImage {
                    Text(L10n.text("ui.html_text_only_hint")).font(.footnote).foregroundStyle(.secondary)
                }
                HStack(spacing: 14) {
                    if destination.acceptsImage {
                        Button { capture(for: destination, annotate: true) } label: {
                            Label(L10n.text("ui.html_mark"), systemImage: "pencil.tip.crop.circle")
                                .frame(minHeight: 32)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("conversation.html.annotate")
                    }
                    Button { capture(for: destination, annotate: false) } label: {
                        Label(L10n.text(destination.acceptsImage ? "ui.html_quote_frame" : "ui.html_quote_text"),
                              systemImage: "quote.opening")
                            .frame(minHeight: 32)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(themeStore.tokens(for: colorScheme).primaryAction)
                    .foregroundStyle(themeStore.tokens(for: colorScheme).primaryActionForeground)
                    .accessibilityIdentifier("conversation.html.quote")
                }
                .disabled(capturing || isClosing)
            } else {
                Text(L10n.text("ui.html_quote_unavailable")).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func sceneButton(_ metadata: HTMLPreviewMetadata, direction: Int) -> some View {
        let next = metadata.scene + direction
        return Button {
            Task { await session.update("scene", index: next) }
        } label: {
            Image(systemName: direction > 0 ? "chevron.right" : "chevron.left")
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .disabled(!metadata.variants.indices.contains(next) || capturing || isClosing)
        .accessibilityLabel(L10n.text(direction > 0 ? "ui.html_next" : "ui.html_previous"))
        .accessibilityIdentifier(direction > 0 ? "conversation.html.next" : "conversation.html.previous")
    }

    private func capture(for destination: ConversationQuoteDestination, annotate: Bool) {
        guard isCurrent, !capturing, !isClosing else { return }
        capturing = true
        Task { @MainActor in
            defer { capturing = false }
            do {
                await session.update("capture")
                guard isCurrent, !isClosing, session.ready else { return }
                let image = destination.acceptsImage ? try await session.snapshot() : nil
                guard isCurrent, !isClosing, store.quoteDestination(for: request.selection) == destination else { return }
                feedback = HTMLFeedback(selection: request.selection, destination: destination,
                                        name: request.artifact.isVisualization ? title : request.artifact.name, metadata: session.metadata,
                                        image: image, annotate: annotate)
            } catch {
                notice = L10n.text("ui.image_annotation_failed")
            }
        }
    }

    private func close() {
        guard !isClosing, isCurrent, session.ready else { dismiss(); return }
        isClosing = true
        // A slow or unresponsive page must not trap the user while making a thumbnail.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(450))
            if isCurrent, isClosing {
                isClosing = false
                dismiss()
            }
        }
        Task { @MainActor in
            let thumbnail = try? await session.snapshot(thumbnail: true)
            await session.update("save")
            guard isCurrent, isClosing else { return }
            if let metadata = session.metadata {
                previews.save(HTMLLastView(version: version, title: title, thumbnail: thumbnail,
                                           widgetState: metadata.state, scene: metadata.scene), for: request)
            }
            isClosing = false
            dismiss()
        }
    }

    private func preparePage() async {
        do {
            let document = try await store.readHTML(request)
            let previous = previews.lastView(request.key, in: request.scope)
            let restore = previous?.version == document.version ? previous : nil
            let artifact = request.artifact
            let source = try await Task.detached(priority: .userInitiated) {
                let source = try AgyHTMLPreviewSource(data: document.bytes)
                try source.requireSupportedDependencies(artifact: artifact)
                return source
            }.value
            let tailwind = source.usesTailwind && artifact.allowsAgyStyles ? AgyTailwindRuntime.script : nil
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
            guard isCurrent, !Task.isCancelled else { return }
            version = document.version
            if source.usesTailwind && tailwind == nil {
                notice = L10n.text("ui.file_preview_agy_styles_unavailable")
            } else if previous != nil, restore == nil {
                notice = L10n.text("ui.html_version_changed")
            } else if let restore, restore.widgetState == nil {
                notice = L10n.text("ui.html_reloaded")
            }
            page = AgyHTMLPreviewPage(
                html: source.document(
                    themeCSS: source.isFullPage && !artifact.allowsAgyStyles ? "" : themeCSS,
                    includeTailwind: tailwind != nil
                ), tailwind: tailwind,
                bridge: HTMLPreviewBridge.script(restoring: restore, visualization: artifact.isVisualization),
                ruleList: ruleList
            )
        } catch {
            guard isCurrent, !Task.isCancelled else { return }
            previews.save(nil, for: request)
            session.failure = error as? HTMLPreviewFailure ?? .unavailable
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
        [data-variant][hidden] { display: none !important; }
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
        "font-src data:",
        "media-src data:",
        "base-uri 'none'",
        "form-action 'none'"
    ].joined(separator: "; ")

    let usesTailwind: Bool
    private let html: String

    var isFullPage: Bool {
        html.range(of: #"<(?:!doctype\s+html|html)\b"#, options: [.caseInsensitive, .regularExpression]) != nil
    }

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

    // Give a useful error for common missing dependencies. CSP and the content rules remain in force
    // even when a dependency is constructed dynamically and cannot be detected here.
    func requireSupportedDependencies(artifact: HTMLArtifact) throws {
        if usesTailwind && !artifact.allowsAgyStyles { throw HTMLPreviewFailure.dependency }
        let patterns = [
            #"<script\b[^>]*\ssrc\s*=\s*["']?(?!mimi-agy-preview://artifact/tailwind\.js["'])[^"'\s>]+"#,
            #"<(?:img|audio|video|source)\b[^>]*\ssrc\s*=\s*["']?(?!data:)[^"'\s>]+"#,
            #"<iframe\b"#,
            #"<link\b[^>]*\srel\s*=\s*["']?stylesheet\b"#,
            #"\b(?:import\s*(?:\(\s*)?|(?:import|export)\s+[^;'"]{1,256}\s+from\s*)["'][^"']+"#,
            #"<(?:dash-[\w-]+|viz-calendar)\b"#,
            #"\.add(?:ColorPicker|Toggle|Select)\s*\("#,
            #"@import\s+(?:url\(|['"])"#,
            #"\burl\(\s*["']?(?!data:|#)[^"'\s)]+"#
        ]
        if patterns.contains(where: { html.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }) {
            throw HTMLPreviewFailure.dependency
        }
    }

    func document(themeCSS: String, includeTailwind: Bool = true) -> Data {
        // Offline agy pages keep their inline markup and the native missing-styles notice.
        // Do not issue a script request that is already known to fail.
        let content = usesTailwind && !includeTailwind ? html.replacingOccurrences(
            of: #"<script\b[^>]*\ssrc\s*=\s*["']mimi-agy-preview://artifact/tailwind\.js["'][^>]*>[\s\S]*?</script\s*>"#,
            with: "", options: [.regularExpression, .caseInsensitive]
        ) : html
        return Data("""
        <!doctype html>
        <meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="\(Self.policy)">
        \(html.range(of: #"<meta\s+[^>]*name=["']?viewport"#, options: [.caseInsensitive, .regularExpression]) == nil
           ? #"<meta name="viewport" content="width=device-width, initial-scale=1">"# : "")
        <style>\(themeCSS)</style>
        \(content)
        """.utf8)
    }
}

// Only the recognized agy script URL maps to this pinned, packaged runtime. No download,
// redirects, cache warming or loading content from the workspace as a shared dependency.
enum AgyTailwindRuntime {
    static let script: Data? = {
        guard let url = Bundle.main.url(forResource: "tailwind-3.4.17.min", withExtension: "js"),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count == 407_279 else { return nil }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == "176e894661aa9cdc9a5cba6c720044cbbf7b8bd80d1c9a142a7c24b1b6c50d15" else { return nil }
        return data
    }()
}

private final class AgyHTMLPreviewPage: NSObject, WKURLSchemeHandler {
    let html: Data
    let tailwind: Data?
    let bridge: WKUserScript
    let ruleList: WKContentRuleList

    init(html: Data, tailwind: Data?, bridge: WKUserScript, ruleList: WKContentRuleList) {
        self.html = html
        self.tailwind = tailwind
        self.bridge = bridge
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
    let session: HTMLWebSession

    func makeCoordinator() -> Coordinator {
        Coordinator(session: session)
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.userContentController.add(page.ruleList)
        configuration.userContentController.addUserScript(page.bridge)
        configuration.setURLSchemeHandler(page, forURLScheme: AgyHTMLPreviewSource.localScheme)
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.accessibilityIdentifier = "conversation.agyHTML.web"
        view.allowsLinkPreview = false
        session.webView = view
        view.uiDelegate = context.coordinator
        view.navigationDelegate = context.coordinator
        view.load(URLRequest(url: AgyHTMLPreviewSource.documentURL))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.detach(view)
        view.uiDelegate = nil
        view.navigationDelegate = nil
        view.stopLoading()
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        private let session: HTMLWebSession
        private var hasStarted = false

        init(session: HTMLWebSession) {
            self.session = session
        }

        func detach(_ webView: WKWebView) {
            if session.webView === webView { session.webView = nil }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Task { await session.update() }
        }

        @available(iOS 18.4, macCatalyst 18.4, *)
        func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
            completionHandler(nil)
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
                session.failure = .rendering
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            if (error as? URLError)?.code != .cancelled {
                session.failure = .rendering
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
            session.failure = .rendering
        }
    }
}
