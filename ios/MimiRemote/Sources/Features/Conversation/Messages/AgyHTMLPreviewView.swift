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
    let player: HTMLPreviewPlayer
    private var session: HTMLWebSession { player.session }
    private var version: String { player.version }
    private var title: String { player.title }
    @State private var isClosing = false
    @State private var capturing = false
    @State private var showsSliders = false
    @State private var feedback: HTMLFeedback?
    @State private var comparison: HTMLVersionComparison?
    let request: HTMLPreviewRequest
    let previews: ConversationHTMLPreviews

    private var isCurrent: Bool {
        previews.presented?.id == request.id && store.canDisplayHTML(request)
    }

    private var inlineSliders: Bool { horizontalSize == .compact || verticalSize == .compact }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        ZStack {
            VStack(spacing: 0) {
                header
                Divider()
                if let notice = player.notice {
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
                        HTMLAdjustmentPanel(session: session, compact: true)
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
        .sheet(item: $comparison) { pair in
            ConversationVersionComparison(pair: pair)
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
            if session.ready, let before = previews.previousImage(for: request, excluding: version) {
                Button { compare(with: before) } label: {
                    Image(systemName: "rectangle.split.2x1").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel(L10n.text("ui.html_comparison"))
                .accessibilityIdentifier("conversation.html.compare")
                .disabled(capturing || isClosing)
            }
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
                    HTMLAdjustmentPanel(session: session, compact: false)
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
                if error.allowsRetry {
                    Button(L10n.text("ui.retry")) {
                        player.retry(in: store, previous: previews.lastView(request.key, in: request.scope),
                                     tokens: themeStore.tokens(for: colorScheme))
                    }.buttonStyle(.bordered)
                }
            }
        } else if let surface = player.surface {
            AgyHTMLWebView(surface: surface, inline: false)
                .id(ObjectIdentifier(surface))
                .overlay { if !session.ready { ProgressView() } }
                .onChange(of: session.retriedStartup, initial: true) { _, _ in player.retryStartup() }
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

    private func compare(with before: UIImage) {
        guard isCurrent, !capturing, !isClosing else { return }
        capturing = true
        Task { @MainActor in
            defer { capturing = false }
            do {
                let current = try await session.snapshot(thumbnail: true)
                guard isCurrent, !isClosing, previews.previousImage(for: request, excluding: version) === before else { return }
                comparison = HTMLVersionComparison(before: before, current: current)
            } catch {
                player.notice = L10n.text("ui.image_annotation_failed")
            }
        }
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
                player.notice = L10n.text("ui.image_annotation_failed")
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
            let view = await player.lastView()
            guard isCurrent, isClosing else { return }
            if let view { previews.save(view, for: request) }
            isClosing = false
            dismiss()
        }
    }
}

struct AgyHTMLPreviewSource {
    static let scriptURL = URL(string: "https://www.gstatic.com/antigravity/web/dev/tailwindcss.min.js")!
    fileprivate static let localScheme = "mimi-agy-preview"
    fileprivate static let documentURL = URL(string: "\(localScheme)://artifact/preview.html")!
    fileprivate static let localScriptURL = URL(string: "\(localScheme)://artifact/tailwind.js")!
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

    private let markup: HTMLPreviewMarkup
    var usesTailwind: Bool { markup.usesTailwind }
    var isFullPage: Bool { markup.isFullPage }

    init(data: Data) throws {
        guard let source = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        markup = HTMLPreviewMarkup(source)
    }

    func requireSupportedDependencies(artifact: HTMLArtifact) throws {
        if markup.unsupported || (usesTailwind && !artifact.allowsAgyStyles) {
            throw HTMLPreviewFailure.dependency
        }
    }

    func document(themeCSS: String, includeTailwind: Bool = true) -> Data {
        let content = markup.content(tailwindURL: includeTailwind ? Self.localScriptURL : nil)
        return Data("""
        <!doctype html>
        <meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="\(Self.policy)">
        \(!markup.hasViewport
           ? #"<meta name="viewport" content="width=device-width, initial-scale=1">"# : "")
        <style>\(themeCSS)
        [data-variant][hidden] { display: none !important; }</style>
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

final class AgyHTMLPreviewPage: NSObject, WKURLSchemeHandler {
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

@MainActor
final class HTMLWebSurface {
    let page: AgyHTMLPreviewPage
    let view: WKWebView
    private let coordinator: Coordinator
    private var sizeObservation: NSKeyValueObservation?
    private var refit: Task<Void, Never>?
    private var inline = false
    static let maximumHeight: CGFloat = 516

    init(page: AgyHTMLPreviewPage, session: HTMLWebSession) {
        self.page = page
        coordinator = Coordinator(session: session)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.userContentController.add(page.ruleList)
        configuration.userContentController.addUserScript(page.bridge)
        configuration.setURLSchemeHandler(page, forURLScheme: AgyHTMLPreviewSource.localScheme)
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        view = WKWebView(frame: .zero, configuration: configuration)
        view.allowsLinkPreview = false
        view.scrollView.contentInsetAdjustmentBehavior = .never
        session.webView = view
        view.uiDelegate = coordinator
        view.navigationDelegate = coordinator
        sizeObservation = view.scrollView.observe(\.contentSize, options: [.new]) { [weak self, weak session] _, _ in
            Task { @MainActor in
                guard let self, let session, session.webView === self.view else { return }
                self.requestRefit()
                guard self.inline else { return }
                let scroll = self.view.scrollView
                scroll.pinchGestureRecognizer?.isEnabled = false
                // Do not size the row using the magnified fullscreen document.
                guard !self.coordinator.canResetScale || scroll.zoomScale <= 1.01 else { return }
                let height = scroll.contentSize.height
                guard height.isFinite, height > 0 else { return }
                // Provide the initial fit and a fallback for documents without
                // a measurable body. The isolated reader can also shrink a row.
                if !session.ready {
                    let measured = min(Self.maximumHeight, max(64, ceil(height)))
                    if abs(measured - session.inlineHeight) >= 1 { session.inlineHeight = measured }
                }
                self.updateScrollMode()
            }
        }
        view.load(URLRequest(url: AgyHTMLPreviewSource.documentURL))
    }

    func mount(in container: UIView, inline: Bool) {
        guard view.superview !== container else { return }
        self.inline = inline
        coordinator.canResetScale = coordinator.wasZoomed
        refit?.cancel()
        view.removeFromSuperview()
        view.accessibilityIdentifier = inline ? "conversation.html.inline.web" : "conversation.agyHTML.web"
        let scroll = view.scrollView
        scroll.bounces = !inline
        view.frame = container.bounds
        container.addSubview(view)
        updateScrollMode()
        if let pinch = scroll.pinchGestureRecognizer {
            pinch.isEnabled = !inline
            pinch.removeTarget(coordinator, action: #selector(Coordinator.beganZoom(_:)))
            if !inline { pinch.addTarget(coordinator, action: #selector(Coordinator.beganZoom(_:))) }
        }
        requestRefit()
    }

    // Only a document taller than its row should consume vertical swipes.
    func updateScrollMode() {
        let scroll = view.scrollView
        scroll.isScrollEnabled = !inline || scroll.contentSize.height > view.bounds.height + 1
    }

    // After the first pinch WebKit can preserve the visible CSS width when
    // reparented, magnifying the page on return to a larger viewport. Refit
    // after layout, but never undo a pinch in the current presentation.
    private func requestRefit() {
        let scroll = view.scrollView
        guard coordinator.canResetScale, !view.bounds.isEmpty, scroll.zoomScale > 1.01 else { return }
        refit?.cancel()
        refit = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            guard let self, coordinator.canResetScale, view.window != nil,
                  !scroll.isZooming, !scroll.isZoomBouncing, !scroll.isZoomAnimating else { return }
            let scale = min(scroll.maximumZoomScale, max(1, scroll.minimumZoomScale))
            guard abs(scroll.zoomScale - scale) > 0.01 else { return }
            coordinator.canResetScale = false
            scroll.setZoomScale(scale, animated: false)
        }
    }

    func stop() {
        refit?.cancel()
        sizeObservation?.invalidate()
        coordinator.detach(view)
        view.uiDelegate = nil
        view.navigationDelegate = nil
        view.stopLoading()
        view.removeFromSuperview()
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        private let session: HTMLWebSession
        private var hasStarted = false
        var canResetScale = false
        var wasZoomed = false

        @objc func beganZoom(_ gesture: UIPinchGestureRecognizer) {
            if gesture.state == .began {
                wasZoomed = true
                canResetScale = false
            }
        }

        init(session: HTMLWebSession) {
            self.session = session
        }

        func detach(_ webView: WKWebView) {
            if session.webView === webView { session.webView = nil }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Task {
                guard session.webView === webView, session.failure == nil else { return }
                await session.update()
            }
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
            session.navigationFailed(in: webView, error: error)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            session.navigationFailed(in: webView, error: error)
        }

        func webView(
            _ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
            initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
            decisionHandler: @escaping (WKPermissionDecision) -> Void
        ) {
            decisionHandler(.deny)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            session.contentProcessTerminated(in: webView)
        }
    }
}

/// SwiftUI first proposes zero or transitional sizes. Passing those through to
/// WebKit after a pinch can multiply its page scale when reparenting the view.
/// An outgoing holder must also never reclaim the page from its new owner.
final class HTMLWebHolder: UIView {
    var surface: HTMLWebSurface?
    var inline = false
    private var mounted = false

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let surface, bounds.width > 1, bounds.height > 1 else { return }
        if !mounted {
            mounted = true
            surface.mount(in: self, inline: inline)
        } else if surface.view.superview === self, surface.view.frame != bounds {
            surface.view.frame = bounds
            surface.updateScrollMode()
        }
    }
}

struct AgyHTMLWebView: UIViewRepresentable {
    let surface: HTMLWebSurface
    let inline: Bool

    func makeUIView(context: Context) -> HTMLWebHolder {
        let holder = HTMLWebHolder()
        holder.clipsToBounds = true
        holder.surface = surface
        holder.inline = inline
        return holder
    }

    func updateUIView(_ holder: HTMLWebHolder, context: Context) {}
}
