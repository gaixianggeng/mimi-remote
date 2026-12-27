import SwiftUI
import UIKit

struct ConversationImageGalleryViewer: View {
    @ObservedObject private var appStore: AppStore
    private let sessionStore: SessionStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss

    let presentation: ConversationImageGalleryPresentation
    let hostScope: HostScope
    let onDismiss: () -> Void

    @State private var currentIndex: Int
    @State private var chromeVisible = true
    @State private var dismissProgress: CGFloat = 0
    @State private var shareItem: GalleryShareItem?
    @State private var currentSharePayload: GallerySharePayload?
    @State private var pendingShareIndex: Int?
    @State private var imageError: String?
    @State private var dismissTrigger = 0
    @State private var didFinishDismiss = false

    init(
        presentation: ScopedImageGalleryPresentation,
        sessionStore: SessionStore,
        onDismiss: @escaping () -> Void
    ) {
        self.presentation = presentation.selection
        self.hostScope = presentation.hostScope
        self.sessionStore = sessionStore
        self.appStore = sessionStore.appStore
        self.onDismiss = onDismiss
        _currentIndex = State(initialValue: presentation.selection.initialIndex)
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

            if appStore.activeHostScope == hostScope {
                ConversationImageGalleryPager(
                    items: presentation.items,
                    hostScope: hostScope,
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
                        if progress > 0 { pendingShareIndex = nil }
                    },
                    pendingShareIndex: pendingShareIndex,
                    onCurrentSharePayloadChanged: { index, payload in
                        currentSharePayload = payload
                        if pendingShareIndex != index { pendingShareIndex = nil }
                    },
                    onPreparedShare: { index, url in
                        guard pendingShareIndex == index, currentIndex == index,
                              appStore.activeHostScope == hostScope, !didFinishDismiss else { return }
                        pendingShareIndex = nil
                        if let url { shareItem = GalleryShareItem(activityItem: url) }
                    },
                    onImageError: { imageError = $0 },
                    onRequestDismiss: {
                        finishDismiss()
                    }
                )
                .ignoresSafeArea()
            }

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
        .onChange(of: appStore.activeHostScope, initial: true) { _, scope in
            if scope != hostScope {
                // 移出分页器会取消所有加载，同时撤回正在展示或准备展示的分享内容。
                shareItem = nil
                currentSharePayload = nil
                finishDismiss()
            }
        }
        .alert(L10n.text("ui.image_loading_failed"), isPresented: Binding(
            get: { imageError != nil },
            set: { if !$0 { imageError = nil } }
        )) {
            Button(L10n.text("ui.close"), role: .cancel) {}
        } message: {
            Text(imageError ?? "")
        }
        .sheet(item: $shareItem) { item in
            ConversationImageGalleryShareSheet(activityItem: item.activityItem)
        }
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
                guard appStore.activeHostScope == hostScope, let payload = currentSharePayload else { return }
                switch payload {
                case .localFile:
                    pendingShareIndex = currentIndex
                case .fileURL(let url):
                    shareItem = GalleryShareItem(activityItem: url)
                case .image(let image):
                    shareItem = GalleryShareItem(activityItem: image)
                }
            } label: {
                Group {
                    if pendingShareIndex == currentIndex {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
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
            .disabled(currentSharePayload == nil || pendingShareIndex != nil)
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
        pendingShareIndex = nil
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

enum GallerySharePayload {
    case localFile
    case fileURL(URL)
    case image(UIImage)
}

private struct GalleryShareItem: Identifiable {
    let id = UUID()
    let activityItem: Any
}

private struct ConversationImageGalleryShareSheet: UIViewControllerRepresentable {
    let activityItem: Any

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [activityItem], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

struct ConversationImageGalleryPager: UIViewControllerRepresentable {
    let items: [ConversationImageGalleryItem]
    let hostScope: HostScope
    let sessionStore: SessionStore
    @Binding var currentIndex: Int
    let reduceMotion: Bool
    let dismissTrigger: Int
    let onToggleChrome: () -> Void
    let onDismissProgressChanged: (CGFloat) -> Void
    var pendingShareIndex: Int? = nil
    let onCurrentSharePayloadChanged: (Int, GallerySharePayload?) -> Void
    var onPreparedShare: (Int, URL?) -> Void = { _, _ in }
    var onImageError: (String) -> Void = { _ in }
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
        context.coordinator.updateShareRequest(index: pendingShareIndex == currentIndex ? pendingShareIndex : nil)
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

        struct PageState {
            var image: UIImage?
            var fileURL: URL?
            var isLoading: Bool
            var errorMessage: String?
            var finishedInitialLoad: Bool
            var canLoadOriginal = false
        }

        private(set) var states: [Int: PageState] = [:]
        private(set) var tasks: [Int: (id: UUID, task: Task<Void, Never>)] = [:]

        private var shareIndex: Int?
        private var shareTask: Task<Void, Never>?

        private var isHostCurrent: Bool {
            parent.sessionStore.appStore.activeHostScope == parent.hostScope
        }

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
            guard isHostCurrent, parent.items.indices.contains(index) else { return }
            if forceRetry {
                tasks.removeValue(forKey: index)?.task.cancel()
                states[index] = PageState(
                    image: nil,
                    fileURL: nil,
                    isLoading: true,
                    errorMessage: nil,
                    finishedInitialLoad: false
                )
                notifyPage(index)
            } else {
                let current = ensureInitialState(for: index)
                if current.finishedInitialLoad {
                    return
                }
                if tasks[index] != nil {
                    return
                }
            }

            startLoad(index: index, original: false)
        }

        func loadOriginalIfNeeded(index: Int) {
            guard isHostCurrent, states[index]?.canLoadOriginal == true, tasks[index] == nil else { return }
            startLoad(index: index, original: true)
        }

        private func startLoad(index: Int, original: Bool) {
            let item = parent.items[index]
            let id = UUID()
            let task = Task { [weak self] in
                guard let self else { return }
                let state = await performLoad(index: index, item: item, id: id, original: original)
                // 在同一次主线程执行中检查归属并发布，旧任务不能清理或覆盖回滑后的新任务。
                guard tasks[index]?.id == id else { return }
                tasks[index] = nil
                guard !Task.isCancelled, isHostCurrent, let state else { return }
                states[index] = state
                notifyPage(index)
            }
            tasks[index] = (id, task)
        }

        private func isCurrentLoad(index: Int, id: UUID) -> Bool {
            !Task.isCancelled && tasks[index]?.id == id && isHostCurrent
        }

        func retainPages(in window: ClosedRange<Int>) {
            for index in states.keys where !window.contains(index) {
                tasks.removeValue(forKey: index)?.task.cancel()
                states.removeValue(forKey: index)
            }
        }

        func cancelAll() {
            updateShareRequest(index: nil)
            for entry in tasks.values {
                entry.task.cancel()
            }
            tasks.removeAll()
            states.removeAll()
        }

        func publishSharePayload(for index: Int) {
            guard isHostCurrent else {
                parent.onCurrentSharePayloadChanged(index, nil)
                return
            }
            let state = ensureInitialState(for: index)
            if parent.items.indices.contains(index), case .localPath = parent.items[index].source, state.image != nil {
                parent.onCurrentSharePayloadChanged(index, .localFile)
            } else if let fileURL = state.fileURL {
                parent.onCurrentSharePayloadChanged(index, .fileURL(fileURL))
            } else if let image = state.image {
                parent.onCurrentSharePayloadChanged(index, .image(image))
            } else {
                parent.onCurrentSharePayloadChanged(index, nil)
            }
        }

        func originalForSharing(at index: Int) async throws -> URL {
            guard isHostCurrent, parent.items.indices.contains(index), states[index]?.image != nil,
                  case .localPath(let path) = parent.items[index].source else { throw CancellationError() }
            // 每次显式分享均让当前主机确认权限和版本，即使画廊已为缩放读取过原件。
            let copy = try await parent.sessionStore.previewImageFile(path: path, variant: .original)
            try Task.checkCancellation()
            guard isHostCurrent else { throw CancellationError() }
            let image = await DataURLImageDecoder.image(
                fromFileURL: copy.url, cacheKey: copy.url.absoluteString,
                profileID: parent.sessionStore.mediaProfileScope, maxPixelSize: 4_096
            )
            guard !Task.isCancelled, isHostCurrent, states[index]?.image != nil else { throw CancellationError() }
            guard let image, FileManager.default.isReadableFile(atPath: copy.url.path) else {
                throw FilePreviewStoreError.invalidPayload
            }
            // 分享文件可能刚在原路径被替换；展示与本次交给系统的内容保持一致。
            tasks.removeValue(forKey: index)?.task.cancel()
            states[index] = PageState(image: image, fileURL: copy.url, isLoading: false,
                                      errorMessage: nil, finishedInitialLoad: true)
            notifyPage(index)
            return copy.url
        }

        func updateShareRequest(index: Int?) {
            guard index != shareIndex else { return }
            shareTask?.cancel()
            shareTask = nil
            shareIndex = index
            guard let index else { return }
            shareTask = Task { [weak self] in
                guard let self else { return }
                do {
                    let url = try await originalForSharing(at: index)
                    guard !Task.isCancelled, isHostCurrent, container?.currentIndex == index else { return }
                    parent.onPreparedShare(index, url)
                } catch {
                    guard !Task.isCancelled, isHostCurrent, container?.currentIndex == index else { return }
                    let message = FilePreviewErrorPresentation.message(for: error)
                    if error is URLError {
                        parent.onImageError(message)
                    } else {
                        tasks.removeValue(forKey: index)?.task.cancel()
                        states[index] = PageState(image: nil, fileURL: nil, isLoading: false,
                                                  errorMessage: message, finishedInitialLoad: true)
                        notifyPage(index)
                    }
                    parent.onPreparedShare(index, nil)
                }
            }
        }

        private func ensureInitialState(for index: Int) -> PageState {
            if let existing = states[index] {
                return existing
            }
            guard parent.items.indices.contains(index) else {
                return PageState(image: nil, fileURL: nil, isLoading: false, errorMessage: nil, finishedInitialLoad: true)
            }
            let item = parent.items[index]
            let profileID = parent.sessionStore.mediaProfileScope

            let cachedImage: UIImage?
            switch item.source {
            case .dataURL:
                cachedImage = DataURLImageDecoder.cachedImage(
                    cacheKey: item.source.id,
                    profileID: profileID,
                    maxPixelSize: 4_096
                ) ?? DataURLImageDecoder.cachedImage(
                    cacheKey: item.source.id,
                    profileID: profileID,
                    maxPixelSize: ConversationImagePreview.thumbnailPixels
                )
            case .remoteURL:
                cachedImage = RemoteURLImageLoader.cachedImage(
                    cacheKey: item.source.id,
                    profileID: profileID,
                    maxPixelSize: 4_096
                ) ?? RemoteURLImageLoader.cachedImage(
                    cacheKey: item.source.id,
                    profileID: profileID,
                    maxPixelSize: ConversationImagePreview.thumbnailPixels
                )
            case .localPath, .historyMedia, .unsupported:
                // 文件必须先获得本次授权，缩略图和旧副本都不能作为首帧或分享内容。
                cachedImage = nil
            }

            let state = PageState(
                image: cachedImage,
                fileURL: nil,
                isLoading: cachedImage == nil,
                errorMessage: nil,
                finishedInitialLoad: false
            )
            states[index] = state
            return state
        }

        private func performLoad(
            index: Int,
            item: ConversationImageGalleryItem,
            id: UUID,
            original: Bool
        ) async -> PageState? {
            guard isCurrentLoad(index: index, id: id) else { return nil }
            let profileID = parent.sessionStore.mediaProfileScope
            switch item.source {
            case .dataURL(let value, _):
                let image = await DataURLImageDecoder.image(
                    from: value,
                    cacheKey: item.source.id,
                    profileID: profileID,
                    maxPixelSize: 4_096
                )
                let existing = states[index]?.image
                let finalImage = image ?? existing
                return PageState(
                    image: finalImage,
                    fileURL: nil,
                    isLoading: false,
                    errorMessage: finalImage == nil ? L10n.text("ui.image_data_cannot_be_decoded") : nil,
                    finishedInitialLoad: true
                )

            case .remoteURL(let url):
                let image = await RemoteURLImageLoader.image(
                    from: url,
                    cacheKey: item.source.id,
                    profileID: profileID,
                    maxPixelSize: 4_096
                )
                let existing = states[index]?.image
                let finalImage = image ?? existing
                return PageState(
                    image: finalImage,
                    fileURL: nil,
                    isLoading: false,
                    errorMessage: finalImage == nil ? L10n.text("ui.image_loading_failed") : nil,
                    finishedInitialLoad: true
                )

            case .localPath(let path):
                return await loadFileBacked(
                    index: index,
                    id: id,
                    target: path.trimmingCharacters(in: .whitespacesAndNewlines),
                    isHistory: false,
                    original: original,
                    profileID: profileID
                )

            case .historyMedia(let mediaID, let fallbackPath):
                return await loadFileBacked(
                    index: index,
                    id: id,
                    target: mediaID.trimmingCharacters(in: .whitespacesAndNewlines),
                    isHistory: true,
                    fallbackPath: fallbackPath,
                    profileID: profileID
                )

            case .unsupported:
                return PageState(
                    image: nil,
                    fileURL: nil,
                    isLoading: false,
                    errorMessage: L10n.text("ui.this_image_address_is_not_supported_yet"),
                    finishedInitialLoad: true
                )
            }
        }

        private func loadFileBacked(
            index: Int,
            id: UUID,
            target: String,
            isHistory: Bool,
            fallbackPath: String? = nil,
            original: Bool = false,
            profileID: String
        ) async -> PageState? {
            guard isCurrentLoad(index: index, id: id) else { return nil }
            guard !target.isEmpty else {
                return PageState(
                    image: nil,
                    fileURL: nil,
                    isLoading: false,
                    errorMessage: L10n.text(isHistory
                        ? "ui.the_historical_image_id_is_empty_and_cannot"
                        : "ui.the_local_path_is_empty_and_the_image"),
                    finishedInitialLoad: true
                )
            }

            do {
                let url: URL
                let retainsFile: Bool
                if isHistory {
                    url = try await parent.sessionStore.previewHistoryMedia(id: target, fallbackPath: fallbackPath)
                    retainsFile = true
                } else if original, let localOriginal = states[index]?.fileURL,
                          FileManager.default.isReadableFile(atPath: localOriginal.path) {
                    // 旧主机或无法缩小的图片已在本次画廊授权中传过原件，放大只需本地下采样。
                    url = localOriginal
                    retainsFile = true
                } else {
                    let copy = try await parent.sessionStore.previewImageFile(path: target, variant: original ? .original : .preview)
                    url = copy.url
                    retainsFile = copy.isOriginal
                }
                guard isCurrentLoad(index: index, id: id) else { return nil }

                let decoded = await DataURLImageDecoder.image(
                    fromFileURL: url,
                    cacheKey: url.absoluteString,
                    profileID: profileID,
                    maxPixelSize: isHistory || original ? 4_096 : 1_600
                )
                // 即使解码缓存命中，分享也需要本次响应的副本仍可读取。
                let image = FileManager.default.isReadableFile(atPath: url.path) ? decoded : nil
                return PageState(
                    image: image,
                    fileURL: image != nil && retainsFile ? url : nil,
                    isLoading: false,
                    errorMessage: image == nil ? L10n.text(isHistory
                        ? "ui.historical_pictures_were_read_but_could_not_be"
                        : "ui.the_file_was_read_but_could_not_be") : nil,
                    finishedInitialLoad: true,
                    canLoadOriginal: image != nil && !isHistory && !original
                )
            } catch is CancellationError {
                return nil
            } catch {
                let message = isHistory ? userFacingHistoryMediaError(error) : FilePreviewErrorPresentation.message(for: error)
                if original, error is URLError, let preview = states[index], preview.image != nil {
                    if isCurrentLoad(index: index, id: id), container?.currentIndex == index {
                        parent.onImageError(message)
                    }
                    return preview
                }
                return PageState(
                    image: nil,
                    fileURL: nil,
                    isLoading: false,
                    errorMessage: message,
                    finishedInitialLoad: true
                )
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

struct ImageGalleryPageRenderState {
    let image: UIImage?
    let isLoading: Bool
    let errorMessage: String?
}

@MainActor
protocol ImageGalleryPageLoading: AnyObject {
    func cachedState(for index: Int) -> ImageGalleryPageRenderState
    func loadIfNeeded(index: Int, forceRetry: Bool)
    func retainPages(in window: ClosedRange<Int>)
    func loadOriginalIfNeeded(index: Int)
}

final class ImageGalleryContainerViewController: UIViewController,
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
        if index == currentIndex, !renderState.isLoading {
            preloadNeighbors(of: index)
        }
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
        if reduceMotion {
            pageViewController.setViewControllers([targetPage], direction: direction, animated: false)
            evictDistantPages(around: index)
        } else {
            pageViewController.setViewControllers([targetPage], direction: direction, animated: true) { [weak self] _ in
                guard let self, currentIndex == index else { return }
                evictDistantPages(around: index)
            }
        }
        preloadAround(index)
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
        page.onZoom = { [weak self] in
            guard let self, currentIndex == index else { return }
            loader?.loadOriginalIfNeeded(index: index)
        }
        page.onRetry = { [weak self] in
            self?.loader?.loadIfNeeded(index: index, forceRetry: true)
        }
        if let state = loader?.cachedState(for: index) {
            page.apply(renderState: state)
        }
        pages[index] = page
        return page
    }

    private func preloadAround(_ index: Int) {
        loader?.loadIfNeeded(index: index, forceRetry: false)
        if loader?.cachedState(for: index).isLoading == false {
            preloadNeighbors(of: index)
        }
    }

    private func preloadNeighbors(of index: Int) {
        for candidate in [index - 1, index + 1] where items.indices.contains(candidate) {
            loader?.loadIfNeeded(index: candidate, forceRetry: false)
        }
    }

    private func evictDistantPages(around index: Int) {
        let window = (index - 1)...(index + 1)
        loader?.retainPages(in: window)
        for key in pages.keys where !window.contains(key) {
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
            evictDistantPages(around: currentIndex)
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

        func publishProgress(_ progress: CGFloat) {
            #if DEBUG
            currentPage?.recordFixtureDismissProgress(progress, phase: recognizer.state)
            #endif
            onDismissProgressChanged?(progress)
        }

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
            publishProgress(progress)

        case .ended, .cancelled, .failed:
            pagerScrollView?.isScrollEnabled = true
            let shouldDismiss = recognizer.state == .ended
                && ConversationImageGalleryDismissMetrics.shouldDismiss(
                    translationY: translation.y,
                    velocityY: velocity.y
                )
            if shouldDismiss {
                isDismissing = true
                publishProgress(1)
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
                publishProgress(0)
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

    #if DEBUG
    private static let reportsFixtureGestures: Bool = {
        let arguments = ProcessInfo.processInfo.arguments
        return arguments.contains("--debug-image-recovery-fixture") && arguments.contains("--debug-image-gallery-multi")
    }()
    private var maxDismissProgress: CGFloat = 0
    private var endDismissProgress: CGFloat?

    func recordFixtureDismissProgress(_ progress: CGFloat, phase: UIGestureRecognizer.State) {
        guard Self.reportsFixtureGestures else { return }
        // 拖动结束后测试才能读取快照，保留本次峰值，只在正常松手时记录结束进度。
        switch phase {
        case .began:
            maxDismissProgress = progress
            endDismissProgress = nil
        case .changed:
            maxDismissProgress = max(maxDismissProgress, progress)
        case .ended:
            endDismissProgress = progress
        default:
            return
        }
        publishFixtureGestureState()
    }

    private func publishFixtureGestureState() {
        guard Self.reportsFixtureGestures else { return }
        var values = [
            "zoomScale": scrollView.zoomScale,
            "offsetX": scrollView.contentOffset.x,
            "offsetY": scrollView.contentOffset.y,
            "maxDismissProgress": maxDismissProgress
        ]
        values["endDismissProgress"] = endDismissProgress
        if let size = imageView.image?.size, size.height > 0 {
            values["imageAspectRatio"] = size.width / size.height
        }
        if let data = try? JSONEncoder().encode(values) {
            imageView.accessibilityValue = String(decoding: data, as: UTF8.self)
        }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        publishFixtureGestureState()
    }
    #endif

    var onToggleChrome: (() -> Void)?
    var onRetry: (() -> Void)?
    var onZoom: (() -> Void)?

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
            if !hadImage || imageView.frame.isEmpty || aspectRatioChanged {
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

    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        onZoom?()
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
        #if DEBUG
        // 初次适配和每次缩放都会在此完成居中，此时可读取实际比例与偏移。
        publishFixtureGestureState()
        #endif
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
        onZoom?()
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
