import SwiftUI
import UIKit

struct ConversationImageGalleryViewer: View {
    @EnvironmentObject private var sessionStore: SessionStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss

    let presentation: ConversationImageGalleryPresentation
    let onDismiss: () -> Void

    @State private var profileID: String = ""
    @State private var currentIndex: Int
    @State private var chromeVisible = true
    @State private var dismissProgress: CGFloat = 0
    @State private var shareItem: GalleryShareItem?
    @State private var currentSharePayload: GallerySharePayload?
    @State private var dismissTrigger = 0
    @State private var didFinishDismiss = false

    init(
        presentation: ConversationImageGalleryPresentation,
        onDismiss: @escaping () -> Void
    ) {
        self.presentation = presentation
        self.onDismiss = onDismiss
        _currentIndex = State(initialValue: presentation.initialIndex)
    }

    var body: some View {
        let backdropOpacity = ConversationImageGalleryDismissMetrics.backdropOpacity(forProgress: dismissProgress)
        let overlayChromeOpacity = chromeVisible
            ? ConversationImageGalleryDismissMetrics.chromeOpacity(forProgress: dismissProgress)
            : 0

        ZStack {
            Color.black
                .opacity(backdropOpacity)
                .ignoresSafeArea()

            ConversationImageGalleryPager(
                items: presentation.items,
                profileID: resolvedProfileID,
                sessionStore: sessionStore,
                currentIndex: $currentIndex,
                reduceMotion: reduceMotion,
                dismissTrigger: dismissTrigger,
                onToggleChrome: {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                        chromeVisible.toggle()
                    }
                },
                onDismissProgressChanged: { progress in
                    dismissProgress = progress
                },
                onCurrentSharePayloadChanged: { payload in
                    currentSharePayload = payload
                },
                onRequestDismiss: {
                    finishDismiss()
                }
            )
            .ignoresSafeArea()

            chromeOverlay
                .opacity(overlayChromeOpacity)
                .allowsHitTesting(chromeVisible && dismissProgress < 0.02)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("conversation.imageGallery.viewer")
        .accessibilityAction(.escape) {
            requestAnimatedClose()
        }
        .statusBarHidden(!chromeVisible)
        .preferredColorScheme(.dark)
        .focusable()
        .onKeyPress(.escape) {
            requestAnimatedClose()
            return .handled
        }
        .onKeyPress(.leftArrow) {
            stepPage(by: -1)
        }
        .onKeyPress(.rightArrow) {
            stepPage(by: 1)
        }
        .onAppear {
            if profileID.isEmpty {
                profileID = sessionStore.mediaProfileScope
            }
        }
        .onChange(of: sessionStore.mediaProfileScope) { _, newProfileID in
            if !profileID.isEmpty, newProfileID != profileID {
                finishDismiss()
            }
        }
        .sheet(item: $shareItem) { item in
            ConversationImageGalleryShareSheet(activityItem: item.activityItem)
        }
    }

    private var resolvedProfileID: String {
        profileID.isEmpty ? sessionStore.mediaProfileScope : profileID
    }

    private var currentItem: ConversationImageGalleryItem? {
        guard presentation.items.indices.contains(currentIndex) else {
            return nil
        }
        return presentation.items[currentIndex]
    }

    private var chromeOverlay: some View {
        VStack(spacing: 0) {
            topBar
            Spacer(minLength: 0)
            bottomBar
        }
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            Button {
                requestAnimatedClose()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(.black.opacity(0.45), in: Circle())
                    .overlay {
                        Circle()
                            .strokeBorder(.white.opacity(0.16), lineWidth: 1)
                    }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.text("ui.close"))
            .accessibilityIdentifier("conversation.imageGallery.close")

            Spacer(minLength: 8)

            if presentation.items.count > 1 {
                Text("\(currentIndex + 1) / \(presentation.items.count)")
                    .font(.footnote.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.45), in: Capsule(style: .continuous))
                    .overlay {
                        Capsule(style: .continuous)
                            .strokeBorder(.white.opacity(0.16), lineWidth: 1)
                    }
                    .accessibilityIdentifier("conversation.imageGallery.counter")
            }

            Spacer(minLength: 8)

            Button {
                if let payload = currentSharePayload {
                    shareItem = GalleryShareItem(payload: payload)
                }
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white.opacity(currentSharePayload == nil ? 0.35 : 1))
                    .frame(width: 44, height: 44)
                    .background(.black.opacity(0.45), in: Circle())
                    .overlay {
                        Circle()
                            .strokeBorder(.white.opacity(0.16), lineWidth: 1)
                    }
            }
            .buttonStyle(.plain)
            .disabled(currentSharePayload == nil)
            .accessibilityLabel(L10n.text("ui.share"))
            .accessibilityIdentifier("conversation.imageGallery.share")
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 18)
        .background(
            LinearGradient(
                colors: [.black.opacity(0.55), .black.opacity(0.0)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .top)
            .allowsHitTesting(false)
        )
    }

    @ViewBuilder
    private var bottomBar: some View {
        let caption = currentItem?.displayCaption
        let showsDots = presentation.items.count > 1 && presentation.items.count <= 12
        if caption != nil || showsDots {
            VStack(spacing: 10) {
                if let caption {
                    Text(caption)
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.9))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .padding(.horizontal, 20)
                }
                if showsDots {
                    HStack(spacing: 6) {
                        ForEach(0..<presentation.items.count, id: \.self) { index in
                            Circle()
                                .fill(index == currentIndex ? Color.white : Color.white.opacity(0.35))
                                .frame(width: index == currentIndex ? 7 : 6, height: index == currentIndex ? 7 : 6)
                        }
                    }
                    .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 20)
            .padding(.bottom, 16)
            .background(
                LinearGradient(
                    colors: [.black.opacity(0.0), .black.opacity(0.55)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea(edges: .bottom)
                .allowsHitTesting(false)
            )
        }
    }

    private func stepPage(by delta: Int) -> KeyPress.Result {
        let next = currentIndex + delta
        guard presentation.items.indices.contains(next) else {
            return .ignored
        }
        currentIndex = next
        return .handled
    }

    private func requestAnimatedClose() {
        guard !didFinishDismiss else { return }
        dismissTrigger += 1
    }

    private func finishDismiss() {
        guard !didFinishDismiss else { return }
        didFinishDismiss = true
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            onDismiss()
            dismiss()
        }
    }
}

private enum GallerySharePayload {
    case fileURL(URL)
    case image(UIImage)
}

private struct GalleryShareItem: Identifiable {
    let id = UUID()
    let payload: GallerySharePayload

    var activityItem: Any {
        switch payload {
        case .fileURL(let url):
            return url
        case .image(let image):
            return image
        }
    }
}

private struct ConversationImageGalleryShareSheet: UIViewControllerRepresentable {
    let activityItem: Any

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [activityItem], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

private struct ConversationImageGalleryPager: UIViewControllerRepresentable {
    let items: [ConversationImageGalleryItem]
    let profileID: String
    let sessionStore: SessionStore
    @Binding var currentIndex: Int
    let reduceMotion: Bool
    let dismissTrigger: Int
    let onToggleChrome: () -> Void
    let onDismissProgressChanged: (CGFloat) -> Void
    let onCurrentSharePayloadChanged: (GallerySharePayload?) -> Void
    let onRequestDismiss: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIViewController(context: Context) -> ImageGalleryContainerViewController {
        let controller = ImageGalleryContainerViewController(
            items: items,
            initialIndex: currentIndex,
            reduceMotion: reduceMotion,
            loader: context.coordinator
        )
        controller.onPageChanged = { newIndex in
            if currentIndex != newIndex {
                currentIndex = newIndex
            }
            context.coordinator.publishSharePayload(for: newIndex)
        }
        controller.onToggleChrome = onToggleChrome
        controller.onDismissProgressChanged = onDismissProgressChanged
        controller.onRequestDismiss = onRequestDismiss
        context.coordinator.container = controller
        context.coordinator.publishSharePayload(for: currentIndex)
        return controller
    }

    func updateUIViewController(_ uiViewController: ImageGalleryContainerViewController, context: Context) {
        context.coordinator.parent = self
        uiViewController.reduceMotion = reduceMotion
        uiViewController.onToggleChrome = onToggleChrome
        uiViewController.onDismissProgressChanged = onDismissProgressChanged
        uiViewController.onRequestDismiss = onRequestDismiss

        if uiViewController.currentIndex != currentIndex {
            uiViewController.scrollToPage(index: currentIndex)
        }
        if context.coordinator.lastDismissTrigger != dismissTrigger {
            context.coordinator.lastDismissTrigger = dismissTrigger
            uiViewController.animateCloseAndDismiss()
        }
    }

    static func dismantleUIViewController(_ uiViewController: ImageGalleryContainerViewController, coordinator: Coordinator) {
        coordinator.cancelAll()
    }

    @MainActor
    final class Coordinator: ImageGalleryPageLoading {
        var parent: ConversationImageGalleryPager
        weak var container: ImageGalleryContainerViewController?
        var lastDismissTrigger: Int

        private struct PageState {
            var image: UIImage?
            var fileURL: URL?
            var isLoading: Bool
            var errorMessage: String?
            var loadedFullResolution: Bool
        }

        private var states: [Int: PageState] = [:]
        private var tasks: [Int: Task<Void, Never>] = [:]

        init(parent: ConversationImageGalleryPager) {
            self.parent = parent
            self.lastDismissTrigger = parent.dismissTrigger
        }

        func cachedState(for index: Int) -> ImageGalleryPageRenderState {
            let state = ensureInitialState(for: index)
            return ImageGalleryPageRenderState(
                image: state.image,
                isLoading: state.isLoading,
                errorMessage: state.errorMessage
            )
        }

        func loadIfNeeded(index: Int, forceRetry: Bool) {
            guard parent.items.indices.contains(index) else { return }
            if forceRetry {
                tasks[index]?.cancel()
                tasks[index] = nil
                let item = parent.items[index]
                let identity = MediaRequestIdentity(profileID: parent.profileID, resourceID: item.source.id)
                ConversationPreviewFileCache.remove(for: identity)
                states[index] = PageState(
                    image: nil,
                    fileURL: nil,
                    isLoading: true,
                    errorMessage: nil,
                    loadedFullResolution: false
                )
                notifyPage(index)
            } else {
                let current = ensureInitialState(for: index)
                if current.loadedFullResolution {
                    return
                }
                if tasks[index] != nil {
                    return
                }
            }

            let item = parent.items[index]
            let profileID = parent.profileID
            let sessionStore = parent.sessionStore

            tasks[index] = Task { [weak self] in
                guard let self else { return }
                await self.performLoad(index: index, item: item, profileID: profileID, sessionStore: sessionStore)
            }
        }

        func cancelAll() {
            for task in tasks.values {
                task.cancel()
            }
            tasks.removeAll()
        }

        func publishSharePayload(for index: Int) {
            let state = ensureInitialState(for: index)
            if let fileURL = state.fileURL {
                parent.onCurrentSharePayloadChanged(.fileURL(fileURL))
            } else if let image = state.image {
                parent.onCurrentSharePayloadChanged(.image(image))
            } else {
                parent.onCurrentSharePayloadChanged(nil)
            }
        }

        private func ensureInitialState(for index: Int) -> PageState {
            if let existing = states[index] {
                return existing
            }
            guard parent.items.indices.contains(index) else {
                return PageState(image: nil, fileURL: nil, isLoading: false, errorMessage: nil, loadedFullResolution: true)
            }
            let item = parent.items[index]
            let profileID = parent.profileID
            let identity = MediaRequestIdentity(profileID: profileID, resourceID: item.source.id)

            let cachedImage: UIImage?
            let cachedURL: URL?
            switch item.source {
            case .dataURL:
                cachedImage = DataURLImageDecoder.cachedImage(
                    cacheKey: item.source.id,
                    profileID: profileID,
                    maxPixelSize: 4_096
                ) ?? DataURLImageDecoder.cachedImage(
                    cacheKey: item.source.id,
                    profileID: profileID,
                    maxPixelSize: 1_600
                )
                cachedURL = nil
            case .remoteURL:
                cachedImage = RemoteURLImageLoader.cachedImage(
                    cacheKey: item.source.id,
                    profileID: profileID,
                    maxPixelSize: 4_096
                ) ?? RemoteURLImageLoader.cachedImage(
                    cacheKey: item.source.id,
                    profileID: profileID,
                    maxPixelSize: 1_600
                )
                cachedURL = nil
            case .localPath, .historyMedia:
                cachedImage = DataURLImageDecoder.cachedImage(
                    cacheKey: item.source.id,
                    profileID: profileID,
                    maxPixelSize: 4_096,
                    fromFile: true
                ) ?? DataURLImageDecoder.cachedImage(
                    cacheKey: item.source.id,
                    profileID: profileID,
                    maxPixelSize: 1_600,
                    fromFile: true
                )
                cachedURL = ConversationPreviewFileCache.cachedURL(for: identity)
            case .unsupported:
                cachedImage = nil
                cachedURL = nil
            }

            let state = PageState(
                image: cachedImage,
                fileURL: cachedURL,
                isLoading: cachedImage == nil,
                errorMessage: nil,
                loadedFullResolution: false
            )
            states[index] = state
            return state
        }

        private func performLoad(
            index: Int,
            item: ConversationImageGalleryItem,
            profileID: String,
            sessionStore: SessionStore
        ) async {
            defer { tasks[index] = nil }
            let identity = MediaRequestIdentity(profileID: profileID, resourceID: item.source.id)

            switch item.source {
            case .dataURL(let value, _):
                let image = await DataURLImageDecoder.image(
                    from: value,
                    cacheKey: item.source.id,
                    profileID: profileID,
                    maxPixelSize: 4_096
                )
                guard !Task.isCancelled, sessionStore.mediaProfileScope == profileID else { return }
                let existing = states[index]?.image
                let finalImage = image ?? existing
                states[index] = PageState(
                    image: finalImage,
                    fileURL: nil,
                    isLoading: false,
                    errorMessage: finalImage == nil ? L10n.text("ui.image_data_cannot_be_decoded") : nil,
                    loadedFullResolution: true
                )
                notifyPage(index)

            case .remoteURL(let url):
                let image = await RemoteURLImageLoader.image(
                    from: url,
                    cacheKey: item.source.id,
                    profileID: profileID,
                    maxPixelSize: 4_096
                )
                guard !Task.isCancelled, sessionStore.mediaProfileScope == profileID else { return }
                let existing = states[index]?.image
                let finalImage = image ?? existing
                states[index] = PageState(
                    image: finalImage,
                    fileURL: nil,
                    isLoading: false,
                    errorMessage: finalImage == nil ? L10n.text("ui.image_loading_failed") : nil,
                    loadedFullResolution: true
                )
                notifyPage(index)

            case .localPath(let path):
                await loadFileBacked(
                    index: index,
                    sourceID: item.source.id,
                    identity: identity,
                    target: path.trimmingCharacters(in: .whitespacesAndNewlines),
                    isHistory: false,
                    profileID: profileID,
                    sessionStore: sessionStore
                )

            case .historyMedia(let id):
                await loadFileBacked(
                    index: index,
                    sourceID: item.source.id,
                    identity: identity,
                    target: id.trimmingCharacters(in: .whitespacesAndNewlines),
                    isHistory: true,
                    profileID: profileID,
                    sessionStore: sessionStore
                )

            case .unsupported:
                states[index] = PageState(
                    image: nil,
                    fileURL: nil,
                    isLoading: false,
                    errorMessage: L10n.text("ui.this_image_address_is_not_supported_yet"),
                    loadedFullResolution: true
                )
                notifyPage(index)
            }
        }

        private func loadFileBacked(
            index: Int,
            sourceID: String,
            identity: MediaRequestIdentity,
            target: String,
            isHistory: Bool,
            profileID: String,
            sessionStore: SessionStore
        ) async {
            guard !target.isEmpty else {
                states[index] = PageState(
                    image: nil,
                    fileURL: nil,
                    isLoading: false,
                    errorMessage: L10n.text(isHistory
                        ? "ui.the_historical_image_id_is_empty_and_cannot"
                        : "ui.the_local_path_is_empty_and_the_image"),
                    loadedFullResolution: true
                )
                notifyPage(index)
                return
            }

            do {
                let url: URL
                if let cachedURL = ConversationPreviewFileCache.cachedURL(for: identity) {
                    url = cachedURL
                } else {
                    if isHistory {
                        url = try await sessionStore.previewHistoryMedia(id: target)
                    } else {
                        url = try await sessionStore.previewFile(path: target)
                    }
                    guard !Task.isCancelled, sessionStore.mediaProfileScope == profileID else { return }
                    ConversationPreviewFileCache.store(url, for: identity)
                }

                let image = await DataURLImageDecoder.image(
                    fromFileURL: url,
                    cacheKey: sourceID,
                    profileID: profileID,
                    maxPixelSize: 4_096
                )
                guard !Task.isCancelled, sessionStore.mediaProfileScope == profileID else { return }
                let existing = states[index]?.image
                let finalImage = image ?? existing
                states[index] = PageState(
                    image: finalImage,
                    fileURL: finalImage == nil ? nil : url,
                    isLoading: false,
                    errorMessage: finalImage == nil ? L10n.text(isHistory
                        ? "ui.historical_pictures_were_read_but_could_not_be"
                        : "ui.the_file_was_read_but_could_not_be") : nil,
                    loadedFullResolution: true
                )
                notifyPage(index)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, sessionStore.mediaProfileScope == profileID else { return }
                let existing = states[index]
                let message = isHistory ? userFacingHistoryMediaError(error) : FilePreviewErrorPresentation.message(for: error)
                states[index] = PageState(
                    image: existing?.image,
                    fileURL: existing?.fileURL,
                    isLoading: false,
                    errorMessage: existing?.image == nil ? message : nil,
                    loadedFullResolution: true
                )
                notifyPage(index)
            }
        }

        private func notifyPage(_ index: Int) {
            guard let state = states[index] else { return }
            container?.updatePage(
                at: index,
                renderState: ImageGalleryPageRenderState(
                    image: state.image,
                    isLoading: state.isLoading,
                    errorMessage: state.errorMessage
                )
            )
            if container?.currentIndex == index {
                publishSharePayload(for: index)
            }
        }

        private func userFacingHistoryMediaError(_ error: Error) -> String {
            if case AgentAPIError.server(let status, _) = error, status == 404 {
                return L10n.text("ui.the_historical_image_cache_has_expired_please_refresh")
            }
            if case AgentAPIError.server(let status, _) = error, status == 405 {
                return L10n.text("ui.the_current_agentd_version_does_not_support_on")
            }
            return FilePreviewErrorPresentation.message(for: error)
        }
    }
}

private struct ImageGalleryPageRenderState {
    let image: UIImage?
    let isLoading: Bool
    let errorMessage: String?
}

@MainActor
private protocol ImageGalleryPageLoading: AnyObject {
    func cachedState(for index: Int) -> ImageGalleryPageRenderState
    func loadIfNeeded(index: Int, forceRetry: Bool)
    func cancelAll()
}

private final class ImageGalleryContainerViewController: UIViewController,
    UIPageViewControllerDataSource,
    UIPageViewControllerDelegate,
    UIGestureRecognizerDelegate
{
    private let items: [ConversationImageGalleryItem]
    private weak var loader: (any ImageGalleryPageLoading)?
    private let pageViewController: UIPageViewController
    private weak var pagerScrollView: UIScrollView?
    private var pages: [Int: ImageGalleryPageViewController] = [:]
    private lazy var dismissPanRecognizer = UIPanGestureRecognizer(target: self, action: #selector(handleDismissPan(_:)))
    private var isDismissing = false

    private(set) var currentIndex: Int
    var reduceMotion: Bool
    var onPageChanged: ((Int) -> Void)?
    var onToggleChrome: (() -> Void)?
    var onDismissProgressChanged: ((CGFloat) -> Void)?
    var onRequestDismiss: (() -> Void)?

    init(
        items: [ConversationImageGalleryItem],
        initialIndex: Int,
        reduceMotion: Bool,
        loader: any ImageGalleryPageLoading
    ) {
        self.items = items
        self.currentIndex = min(max(0, initialIndex), max(0, items.count - 1))
        self.reduceMotion = reduceMotion
        self.loader = loader
        self.pageViewController = UIPageViewController(
            transitionStyle: .scroll,
            navigationOrientation: .horizontal,
            options: [.interPageSpacing: 20]
        )
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        addChild(pageViewController)
        pageViewController.view.translatesAutoresizingMaskIntoConstraints = false
        pageViewController.view.backgroundColor = .clear
        view.addSubview(pageViewController.view)
        NSLayoutConstraint.activate([
            pageViewController.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            pageViewController.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            pageViewController.view.topAnchor.constraint(equalTo: view.topAnchor),
            pageViewController.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        pageViewController.didMove(toParent: self)

        pageViewController.dataSource = self
        pageViewController.delegate = self
        pagerScrollView = pageViewController.view.subviews.compactMap { $0 as? UIScrollView }.first

        dismissPanRecognizer.delegate = self
        dismissPanRecognizer.maximumNumberOfTouches = 1
        view.addGestureRecognizer(dismissPanRecognizer)

        if let initialPage = pageController(for: currentIndex) {
            pageViewController.setViewControllers([initialPage], direction: .forward, animated: false)
            preloadAround(currentIndex)
        }
    }

    func updatePage(at index: Int, renderState: ImageGalleryPageRenderState) {
        pages[index]?.apply(renderState: renderState)
    }

    func scrollToPage(index: Int) {
        guard items.indices.contains(index), index != currentIndex, !isDismissing else {
            return
        }
        guard let targetPage = pageController(for: index) else {
            return
        }
        let direction: UIPageViewController.NavigationDirection = index > currentIndex ? .forward : .reverse
        pages[currentIndex]?.resetZoom(animated: false)
        currentIndex = index
        pageViewController.setViewControllers([targetPage], direction: direction, animated: !reduceMotion)
        preloadAround(index)
        evictDistantPages(around: index)
        onPageChanged?(index)
    }

    func animateCloseAndDismiss() {
        guard !isDismissing else { return }
        isDismissing = true
        pagerScrollView?.isScrollEnabled = false
        onDismissProgressChanged?(1)
        let duration = reduceMotion ? 0.01 : 0.18
        UIView.animate(withDuration: duration, delay: 0, options: [.curveEaseOut]) {
            self.pageViewController.view.alpha = 0
            self.pageViewController.view.transform = CGAffineTransform(scaleX: 0.94, y: 0.94)
        } completion: { _ in
            self.onRequestDismiss?()
        }
    }

    private func pageController(for index: Int) -> ImageGalleryPageViewController? {
        guard items.indices.contains(index) else {
            return nil
        }
        if let cached = pages[index] {
            return cached
        }
        let item = items[index]
        let page = ImageGalleryPageViewController(
            index: index,
            accessibilityLabel: item.displayCaption ?? L10n.text("ui.preview_picture"),
            reduceMotion: reduceMotion
        )
        page.onToggleChrome = { [weak self] in
            self?.onToggleChrome?()
        }
        page.onRetry = { [weak self] in
            self?.loader?.loadIfNeeded(index: index, forceRetry: true)
        }
        if let state = loader?.cachedState(for: index) {
            page.apply(renderState: state)
        }
        pages[index] = page
        loader?.loadIfNeeded(index: index, forceRetry: false)
        return page
    }

    private func preloadAround(_ index: Int) {
        for candidate in [index, index - 1, index + 1] where items.indices.contains(candidate) {
            loader?.loadIfNeeded(index: candidate, forceRetry: false)
        }
    }

    private func evictDistantPages(around index: Int) {
        for key in Array(pages.keys) where abs(key - index) > 2 {
            pages.removeValue(forKey: key)
        }
    }

    private var currentPage: ImageGalleryPageViewController? {
        pageViewController.viewControllers?.first as? ImageGalleryPageViewController
    }

    // MARK: - UIPageViewControllerDataSource & Delegate

    func pageViewController(
        _ pageViewController: UIPageViewController,
        viewControllerBefore viewController: UIViewController
    ) -> UIViewController? {
        guard let page = viewController as? ImageGalleryPageViewController else { return nil }
        return pageController(for: page.index - 1)
    }

    func pageViewController(
        _ pageViewController: UIPageViewController,
        viewControllerAfter viewController: UIViewController
    ) -> UIViewController? {
        guard let page = viewController as? ImageGalleryPageViewController else { return nil }
        return pageController(for: page.index + 1)
    }

    func pageViewController(
        _ pageViewController: UIPageViewController,
        didFinishAnimating finished: Bool,
        previousViewControllers: [UIViewController],
        transitionCompleted completed: Bool
    ) {
        guard completed, let activePage = pageViewController.viewControllers?.first as? ImageGalleryPageViewController else {
            return
        }
        for previous in previousViewControllers {
            if let oldPage = previous as? ImageGalleryPageViewController, oldPage.index != activePage.index {
                oldPage.resetZoom(animated: false)
            }
        }
        currentIndex = activePage.index
        preloadAround(activePage.index)
        evictDistantPages(around: activePage.index)
        onPageChanged?(activePage.index)
    }

    // MARK: - Pull-Down-to-Dismiss

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if touch.view is UIControl {
            return false
        }
        return true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === dismissPanRecognizer else {
            return true
        }
        guard !isDismissing else {
            return false
        }
        let velocity = dismissPanRecognizer.velocity(in: view)
        let zoomScale = currentPage?.currentZoomScale ?? 1.0
        return ConversationImageGalleryDismissMetrics.shouldBeginVerticalDismiss(
            velocity: velocity,
            zoomScale: zoomScale
        )
    }

    @objc private func handleDismissPan(_ recognizer: UIPanGestureRecognizer) {
        guard !isDismissing else { return }
        let translation = recognizer.translation(in: view)
        let velocity = recognizer.velocity(in: view)
        let containerHeight = max(1, view.bounds.height)

        switch recognizer.state {
        case .began:
            pagerScrollView?.isScrollEnabled = false
            fallthrough
        case .changed:
            let effectiveY = ConversationImageGalleryDismissMetrics.effectiveVerticalOffset(forTranslationY: translation.y)
            let progress = ConversationImageGalleryDismissMetrics.progress(
                forTranslationY: max(0, translation.y),
                containerHeight: containerHeight
            )
            let scale = ConversationImageGalleryDismissMetrics.imageScale(forProgress: progress)
            pageViewController.view.transform = CGAffineTransform(translationX: translation.x, y: effectiveY)
                .scaledBy(x: scale, y: scale)
            onDismissProgressChanged?(progress)

        case .ended, .cancelled, .failed:
            pagerScrollView?.isScrollEnabled = true
            let shouldDismiss = recognizer.state == .ended
                && ConversationImageGalleryDismissMetrics.shouldDismiss(
                    translationY: translation.y,
                    velocityY: velocity.y
                )
            if shouldDismiss {
                isDismissing = true
                onDismissProgressChanged?(1)
                let finalY = max(translation.y, 0) + 220
                let currentScale = ConversationImageGalleryDismissMetrics.imageScale(
                    forProgress: ConversationImageGalleryDismissMetrics.progress(
                        forTranslationY: max(0, translation.y),
                        containerHeight: containerHeight
                    )
                )
                let finalScale = max(0.48, currentScale * 0.88)
                let duration = reduceMotion ? 0.01 : 0.18
                UIView.animate(withDuration: duration, delay: 0, options: [.curveEaseOut]) {
                    self.pageViewController.view.transform = CGAffineTransform(
                        translationX: translation.x,
                        y: finalY
                    ).scaledBy(x: finalScale, y: finalScale)
                    self.pageViewController.view.alpha = 0
                } completion: { _ in
                    self.onRequestDismiss?()
                }
            } else {
                let duration = reduceMotion ? 0.0 : 0.28
                UIView.animate(
                    withDuration: duration,
                    delay: 0,
                    usingSpringWithDamping: 0.86,
                    initialSpringVelocity: 0.4,
                    options: [.beginFromCurrentState, .allowUserInteraction]
                ) {
                    self.pageViewController.view.transform = .identity
                }
                onDismissProgressChanged?(0)
            }

        default:
            break
        }
    }
}

private final class ImageGalleryPageViewController: UIViewController, UIScrollViewDelegate {
    let index: Int
    private let accessibilityDescription: String
    private let reduceMotion: Bool

    private let scrollView = UIScrollView()
    private let imageView = UIImageView()
    private let loadingIndicator = UIActivityIndicatorView(style: .large)
    private let errorContainer = UIStackView()
    private let errorLabel = UILabel()
    private let retryButton = UIButton(type: .system)

    private var lastLayoutSize: CGSize = .zero
    private var pendingRenderState: ImageGalleryPageRenderState?

    var onToggleChrome: (() -> Void)?
    var onRetry: (() -> Void)?

    var currentZoomScale: CGFloat {
        scrollView.zoomScale
    }

    init(index: Int, accessibilityLabel: String, reduceMotion: Bool) {
        self.index = index
        self.accessibilityDescription = accessibilityLabel
        self.reduceMotion = reduceMotion
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.backgroundColor = .clear
        scrollView.delegate = self
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 4.0
        scrollView.bouncesZoom = true
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        view.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        imageView.contentMode = .scaleAspectFit
        imageView.backgroundColor = .clear
        imageView.isAccessibilityElement = true
        imageView.accessibilityTraits = .image
        imageView.accessibilityLabel = accessibilityDescription
        scrollView.addSubview(imageView)

        loadingIndicator.translatesAutoresizingMaskIntoConstraints = false
        loadingIndicator.color = .white
        loadingIndicator.hidesWhenStopped = true
        view.addSubview(loadingIndicator)
        NSLayoutConstraint.activate([
            loadingIndicator.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            loadingIndicator.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])

        configureErrorView()

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        scrollView.addGestureRecognizer(singleTap)

        if let pendingRenderState {
            apply(renderState: pendingRenderState)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let currentSize = scrollView.bounds.size
        guard currentSize.width > 0, currentSize.height > 0 else { return }
        if currentSize != lastLayoutSize {
            lastLayoutSize = currentSize
            layoutImageAtRest()
        } else {
            centerImageView()
        }
    }

    func apply(renderState: ImageGalleryPageRenderState) {
        pendingRenderState = renderState
        guard isViewLoaded else { return }

        if let image = renderState.image {
            let hadImage = imageView.image != nil
            let aspectRatioChanged: Bool = {
                guard let oldSize = imageView.image?.size,
                      oldSize.width > 0, oldSize.height > 0,
                      image.size.width > 0, image.size.height > 0
                else {
                    return true
                }
                let oldRatio = oldSize.width / oldSize.height
                let newRatio = image.size.width / image.size.height
                return abs(oldRatio - newRatio) > 0.02
            }()
            imageView.image = image
            imageView.isHidden = false
            loadingIndicator.stopAnimating()
            errorContainer.isHidden = true
            if !hadImage || imageView.frame.isEmpty || (scrollView.zoomScale <= 1.01 && aspectRatioChanged) {
                layoutImageAtRest()
            }
        } else if renderState.isLoading {
            imageView.image = nil
            imageView.isHidden = true
            errorContainer.isHidden = true
            loadingIndicator.startAnimating()
        } else {
            imageView.image = nil
            imageView.isHidden = true
            loadingIndicator.stopAnimating()
            errorLabel.text = renderState.errorMessage ?? L10n.text("ui.image_loading_failed")
            errorContainer.isHidden = false
        }
    }

    func resetZoom(animated: Bool) {
        guard isViewLoaded, scrollView.zoomScale > 1.001 else { return }
        scrollView.setZoomScale(1.0, animated: animated && !reduceMotion)
        centerImageView()
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        imageView.isHidden ? nil : imageView
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerImageView()
    }

    private func layoutImageAtRest() {
        guard let image = imageView.image,
              image.size.width > 0,
              image.size.height > 0,
              scrollView.bounds.width > 0,
              scrollView.bounds.height > 0
        else {
            return
        }
        scrollView.zoomScale = 1.0
        let containerSize = scrollView.bounds.size
        let widthRatio = containerSize.width / image.size.width
        let heightRatio = containerSize.height / image.size.height
        let fitScale = min(widthRatio, heightRatio)
        let fittedSize = CGSize(
            width: max(1, image.size.width * fitScale),
            height: max(1, image.size.height * fitScale)
        )
        imageView.frame = CGRect(origin: .zero, size: fittedSize)
        scrollView.contentSize = fittedSize
        centerImageView()
    }

    private func centerImageView() {
        let boundsSize = scrollView.bounds.size
        let contentSize = scrollView.contentSize
        let verticalInset = max(0, (boundsSize.height - contentSize.height) * 0.5)
        let horizontalInset = max(0, (boundsSize.width - contentSize.width) * 0.5)
        scrollView.contentInset = UIEdgeInsets(
            top: verticalInset,
            left: horizontalInset,
            bottom: verticalInset,
            right: horizontalInset
        )
    }

    private func configureErrorView() {
        errorContainer.translatesAutoresizingMaskIntoConstraints = false
        errorContainer.axis = .vertical
        errorContainer.alignment = .center
        errorContainer.spacing = 12
        errorContainer.isHidden = true

        let icon = UIImageView(image: UIImage(systemName: "photo"))
        icon.tintColor = UIColor.white.withAlphaComponent(0.7)
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 32, weight: .regular)

        errorLabel.font = UIFont.preferredFont(forTextStyle: .footnote)
        errorLabel.textColor = UIColor.white.withAlphaComponent(0.85)
        errorLabel.textAlignment = .center
        errorLabel.numberOfLines = 3

        var config = UIButton.Configuration.filled()
        config.title = L10n.text("ui.retry")
        config.baseBackgroundColor = UIColor.white.withAlphaComponent(0.18)
        config.baseForegroundColor = .white
        config.cornerStyle = .capsule
        config.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 18, bottom: 8, trailing: 18)
        retryButton.configuration = config
        retryButton.addTarget(self, action: #selector(handleRetryTapped), for: .touchUpInside)

        errorContainer.addArrangedSubview(icon)
        errorContainer.addArrangedSubview(errorLabel)
        errorContainer.addArrangedSubview(retryButton)

        view.addSubview(errorContainer)
        NSLayoutConstraint.activate([
            errorContainer.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            errorContainer.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            errorContainer.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.78)
        ])
    }

    @objc private func handleSingleTap(_ recognizer: UITapGestureRecognizer) {
        onToggleChrome?()
    }

    @objc private func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
        guard !imageView.isHidden else { return }
        if scrollView.zoomScale > 1.01 {
            scrollView.setZoomScale(1.0, animated: !reduceMotion)
            return
        }
        let targetScale = min(2.5, scrollView.maximumZoomScale)
        let tapPoint = recognizer.location(in: imageView)
        let width = scrollView.bounds.width / targetScale
        let height = scrollView.bounds.height / targetScale
        let zoomRect = CGRect(
            x: tapPoint.x - width * 0.5,
            y: tapPoint.y - height * 0.5,
            width: width,
            height: height
        )
        scrollView.zoom(to: zoomRect, animated: !reduceMotion)
    }

    @objc private func handleRetryTapped() {
        onRetry?()
    }
}
