import AVFoundation
import Combine
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

extension ComposerView {
    @MainActor
    func consumePendingAddContentAction() {
        guard let action = pendingAddContentAction,
              photoLibraryPickerRequest == nil,
              cameraAttachmentPickerRequest == nil,
              cameraAttachmentAccessIssue == nil,
              !fileImporterPresentation.isPresented,
              !isRequestingCameraAuthorization
        else {
            return
        }
        pendingAddContentAction = nil
        switch action {
        case .camera(let targetScope, let host):
            guard host == sessionStore.appStore.activeHostScope else { return }
            beginCameraAttachmentCapture(for: targetScope)
        case .photos(let targetScope, let selectionLimit, let host):
            guard host == sessionStore.appStore.activeHostScope else { return }
            photoLibraryPickerRequest = PhotoLibraryPickerRequest(
                host: host,
                selectionLimit: selectionLimit,
                targetScope: targetScope
            )
        case .files(let targetScope):
            Task {
                let decision = await sessionStore.appStore.refreshCapabilityNegotiationForCurrentHost(
                    capability: "file_upload_v1"
                )
                guard !Task.isCancelled else {
                    return
                }
                guard let capabilityLease = sessionStore.appStore.capabilityLease(
                    for: "file_upload_v1"
                ) else {
                    attachmentErrorMessage = MobileFileUploadError(decision: decision).localizedDescription
                    return
                }
                fileImporterPresentation.present(
                    FileImporterRequest(
                        targetScope: targetScope,
                        capabilityLease: capabilityLease
                    )
                )
            }
        }
    }

    @MainActor
    func beginCameraAttachmentCapture(for targetScope: ComposerDraftScopeKey) {
        guard targetScope != .none,
              remainingImageAttachmentCapacity(for: targetScope) > 0
        else {
            attachmentErrorMessage = targetScope == .none
                ? L10n.text("ui.select_a_workspace_before_adding_files")
                : L10n.format("ui.at_most_images_can_be_added_to_each", Self.maximumImageAttachmentCount)
            return
        }

        switch CameraAttachmentAccess.currentAvailability {
        case .ready:
            cameraAttachmentPickerRequest = CameraAttachmentPickerRequest(host: sessionStore.appStore.activeHostScope, targetScope: targetScope)
        case .needsAuthorization:
            requestCameraAttachmentAuthorization(for: targetScope)
        case .denied:
            cameraAttachmentAccessIssue = CameraAttachmentAccessIssue(
                kind: .denied,
                targetScope: targetScope
            )
        case .restricted:
            cameraAttachmentAccessIssue = CameraAttachmentAccessIssue(
                kind: .restricted,
                targetScope: targetScope
            )
        case .unavailable:
            cameraAttachmentAccessIssue = CameraAttachmentAccessIssue(
                kind: .unavailable,
                targetScope: targetScope
            )
        }
    }

    @MainActor
    func requestCameraAttachmentAuthorization(for targetScope: ComposerDraftScopeKey) {
        guard !isRequestingCameraAuthorization else {
            return
        }
        let host = sessionStore.appStore.activeHostScope
        isRequestingCameraAuthorization = true

        Task { @MainActor in
            _ = await CameraAttachmentAccess.requestAccess()
            // TCC 的回调会早于权限弹窗完全退场；等待系统过渡结束后再呈现全屏相机。
            try? await Task.sleep(for: .milliseconds(550))
            isRequestingCameraAuthorization = false
            guard host == sessionStore.appStore.activeHostScope else { return }

            guard photoLibraryPickerRequest == nil,
                  cameraAttachmentPickerRequest == nil,
                  cameraAttachmentAccessIssue == nil,
                  !fileImporterPresentation.isPresented
            else {
                return
            }

            switch CameraAttachmentAccess.currentAvailability {
            case .ready:
                cameraAttachmentPickerRequest = CameraAttachmentPickerRequest(host: sessionStore.appStore.activeHostScope, targetScope: targetScope)
            case .denied, .needsAuthorization:
                cameraAttachmentAccessIssue = CameraAttachmentAccessIssue(
                    kind: .denied,
                    targetScope: targetScope
                )
            case .restricted:
                cameraAttachmentAccessIssue = CameraAttachmentAccessIssue(
                    kind: .restricted,
                    targetScope: targetScope
                )
            case .unavailable:
                cameraAttachmentAccessIssue = CameraAttachmentAccessIssue(
                    kind: .unavailable,
                    targetScope: targetScope
                )
            }
        }
    }

    @MainActor
    func handleCameraAttachmentCapture(
        _ result: Result<Data?, Error>,
        targetScope: ComposerDraftScopeKey
    ) {
        cameraAttachmentPickerRequest = nil

        switch result {
        case .success(nil):
            return
        case .failure(let error):
            attachmentErrorMessage = userFacingAttachmentError(error)
        case .success(.some(let data)):
            attachmentErrorMessage = nil
            sessionStore.preparePickerImages(for: targetScope, count: 1) { _ in data }
        }
    }

    @MainActor
    func choosePhotosAfterCameraIssue(_ issue: CameraAttachmentAccessIssue) {
        let host = sessionStore.appStore.activeHostScope
        cameraAttachmentAccessIssue = nil

        Task { @MainActor in
            // confirmationDialog 仍在执行关闭动画；稍后再交给 PHPicker，避免 presenter 冲突。
            try? await Task.sleep(for: .milliseconds(350))
            guard host == sessionStore.appStore.activeHostScope else { return }
            guard photoLibraryPickerRequest == nil,
                  cameraAttachmentPickerRequest == nil,
                  !fileImporterPresentation.isPresented
            else {
                return
            }

            let availableCount = remainingImageAttachmentCapacity(for: issue.targetScope)
            guard issue.targetScope != .none, availableCount > 0 else {
                attachmentErrorMessage = issue.targetScope == .none
                    ? L10n.text("ui.select_a_workspace_before_adding_files")
                    : L10n.format("ui.at_most_images_can_be_added_to_each", Self.maximumImageAttachmentCount)
                return
            }
            photoLibraryPickerRequest = PhotoLibraryPickerRequest(
                host: host,
                selectionLimit: availableCount,
                targetScope: issue.targetScope
            )
        }
    }

    @MainActor
    func openCameraPrivacySettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else {
            return
        }
        UIApplication.shared.open(url)
    }

    func handleSelectedFile(
        _ result: Result<[URL], Error>,
        request: FileImporterRequest
    ) {
        switch result {
        case .failure(let error):
            if let message = Self.filePickerFailureMessage(error) {
                attachmentErrorMessage = message
            }
        case .success(let urls):
            guard sessionStore.appStore.isCurrentCapabilityLease(request.capabilityLease) else {
                attachmentErrorMessage = MobileFileUploadError.hostChanged.localizedDescription
                return
            }
            guard let url = urls.first else {
                return
            }
            guard FileAttachmentPreparer.isSupportedFilename(url.lastPathComponent) else {
                attachmentErrorMessage = L10n.text("ui.file_attachment_unsupported")
                return
            }
            attachmentErrorMessage = nil
            sessionStore.fileUploadStore.start(
                selectedURL: url,
                targetScope: request.targetScope,
                endpoint: sessionStore.appStore.connectionEndpoint,
                token: sessionStore.appStore.token
            ) { [weak sessionStore] attachment, scope in
                sessionStore?.storeCompletedFileUpload(attachment, for: scope)
            }
        }
    }

    static func filePickerFailureMessage(_ error: Error) -> String? {
        guard (error as NSError).code != NSUserCancelledError else {
            return nil
        }
        // 文件提供程序可能返回内部路径或技术细节；这里只给用户可执行的恢复建议。
        return L10n.text("ui.file_picker_failed_select_again_or_check_access")
    }

    func hasFileAttachment(for scope: ComposerDraftScopeKey) -> Bool {
        func containsFile(_ attachments: [CodexAppServerUserInput]) -> Bool {
            attachments.contains { input in
                if case .uploadedFile = input {
                    return true
                }
                return false
            }
        }
        // 上传完成时 SessionStore 会先写稳定草稿，再发布 completion 给当前 View。
        // 同时检查两处可关闭这一个发布帧内再次选择第二个文件的竞态。
        if scope == activeComposerDraftScope, containsFile(composerState.attachments) {
            return true
        }
        return containsFile(sessionStore.composerDraft(for: scope).attachments)
    }

    func loadPhotoAttachments(
        _ results: [PHPickerResult],
        targetScope: ComposerDraftScopeKey
    ) {
        let availableCount = remainingImageAttachmentCapacity(for: targetScope)
        let selectedResults = Array(results.prefix(availableCount))
        let skippedCount = max(0, results.count - selectedResults.count)
        guard !selectedResults.isEmpty else {
            attachmentErrorMessage = L10n.format("ui.at_most_images_can_be_added_to_each", Self.maximumImageAttachmentCount)
            return
        }

        attachmentErrorMessage = nil
        sessionStore.preparePickerImages(for: targetScope, count: selectedResults.count, skipped: skippedCount) { index in
            try await Self.loadImageData(from: selectedResults[index].itemProvider)
        }
    }

    static func loadImageData(from provider: NSItemProvider) async throws -> Data {
        guard provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) else {
            throw PhotoLibraryPickerError.unsupportedImage
        }

        return try await withCheckedThrowingContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                if let data {
                    continuation.resume(returning: data)
                } else {
                    // 整批读取失败时，输入框会直接显示首个错误，不能透出提供程序的内部描述。
                    continuation.resume(throwing: PhotoLibraryPickerError.unreadableImage)
                }
            }
        }
    }

    @MainActor
    func addPreparedImageAttachments(
        _ inputs: [CodexAppServerUserInput],
        to targetScope: ComposerDraftScopeKey
    ) -> Int {
        guard targetScope != .none, !inputs.isEmpty else {
            return 0
        }

        if targetScope == activeComposerDraftScope {
            let allowed = Array(inputs.prefix(remainingImageAttachmentCapacity(in: composerState.attachments)))
            composerState.attachments.append(contentsOf: allowed)
            // 异步图片任务可能在旧 ComposerView 已消失后才完成，必须直接写稳定仓，不能只依赖 onChange。
            sessionStore.saveComposerDraft(composerState.draftSnapshot(), for: targetScope)
            return allowed.count
        }

        // 图片处理期间如果用户切了会话，结果仍写回发起选择时的草稿，不能串到当前会话。
        var snapshot = sessionStore.composerDraft(for: targetScope)
        let allowed = Array(inputs.prefix(remainingImageAttachmentCapacity(in: snapshot.attachments)))
        snapshot.attachments.append(contentsOf: allowed)
        sessionStore.saveComposerDraft(snapshot, for: targetScope)
        return allowed.count
    }

    func remainingImageAttachmentCapacity(for scope: ComposerDraftScopeKey) -> Int {
        if scope == activeComposerDraftScope {
            return remainingImageAttachmentCapacity(in: composerState.attachments)
        }
        return remainingImageAttachmentCapacity(in: sessionStore.composerDraft(for: scope).attachments)
    }

    func remainingImageAttachmentCapacity(in attachments: [CodexAppServerUserInput]) -> Int {
        Self.availableImageSlots(in: attachments)
    }

    static func availableImageSlots(in attachments: [CodexAppServerUserInput]) -> Int {
        let imageCount = attachments.reduce(into: 0) { count, input in
            switch input {
            case .image, .localImage:
                count += 1
            case .text, .uploadedFile, .skill, .mention:
                break
            }
        }
        return max(0, Self.maximumImageAttachmentCount - imageCount)
    }

    @MainActor
    func updateBatchAttachmentNotice(
        addedCount: Int,
        failedCount: Int,
        skippedCount: Int,
        firstError: Error?
    ) {
        if failedCount == 0, skippedCount == 0 {
            attachmentErrorMessage = nil
        } else if addedCount > 0 {
            let omitted = failedCount + skippedCount
            attachmentErrorMessage = L10n.format("ui.pictures_have_been_added_and_have_not_been", addedCount, omitted)
        } else if skippedCount > 0, failedCount == 0 {
            attachmentErrorMessage = L10n.format("ui.at_most_images_can_be_added_to_each", Self.maximumImageAttachmentCount)
        } else if let firstError {
            attachmentErrorMessage = userFacingAttachmentError(firstError)
        } else {
            attachmentErrorMessage = L10n.text("ui.image_reading_failed")
        }
    }

    func canPreviewAttachment(_ item: CodexAppServerUserInput) -> Bool {
        switch item {
        case .image, .localImage, .uploadedFile:
            return true
        case .text, .skill, .mention:
            return false
        }
    }

    func userFacingAttachmentError(_ error: Error) -> String {
        let message = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        return message.isEmpty ? L10n.text("ui.image_reading_failed") : L10n.format("ui.image_reading_failed_20ce920a", message)
    }

    func attachmentSymbol(for item: CodexAppServerUserInput) -> String {
        switch item {
        case .image, .localImage:
            return "photo"
        case .uploadedFile:
            return "doc"
        case .skill:
            return "wand.and.stars"
        case .mention:
            return "at"
        case .text:
            return "text.alignleft"
        }
    }
}

enum VoiceInputToggleAction: Equatable {
    case start
    case end
    case ignore

    static func resolve(
        isPressActive: Bool,
        isPreparing: Bool,
        isRecording: Bool,
        isTranscribing: Bool
    ) -> Self {
        if isTranscribing {
            return .ignore
        }
        if isPressActive || isPreparing || isRecording {
            return .end
        }
        return .start
    }
}

extension ComposerView {
    var isPreparingComposerImages: Bool {
        clipboardImageState.isPreparing(activeComposerDraftScope)
            || sessionStore.photoPreparations.isPreparing(activeComposerDraftScope)
    }
}

/// 相机和相册共用同一批次。挂在 SessionStore 上，旋转、切会话或输入框重建都不会解除发送保护。
@MainActor
@Observable
final class ComposerPhotoPreparations {
    struct Status {
        let id = UUID()
        let count: Int
        var processed = 0
        var showWaitHint = false
        var error: String?
    }

    struct Completion {
        let scope: ComposerDraftScopeKey
        let inputs: [CodexAppServerUserInput]
    }

    let completed = PassthroughSubject<Completion, Never>()
    fileprivate var statuses: [ComposerDraftScopeKey: Status] = [:]
    @ObservationIgnored fileprivate var tasks: [ComposerDraftScopeKey: Task<Void, Never>] = [:]

    func status(for scope: ComposerDraftScopeKey) -> Status? { statuses[scope] }

    func isPreparing(_ scope: ComposerDraftScopeKey) -> Bool {
        guard let status = statuses[scope] else { return false }
        return status.error == nil
    }

    func showWaitHint(for scope: ComposerDraftScopeKey) {
        statuses[scope]?.showWaitHint = true
    }

    func cancel(_ scope: ComposerDraftScopeKey) {
        tasks.removeValue(forKey: scope)?.cancel()
        statuses.removeValue(forKey: scope)
    }

    func cancelAll() {
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        statuses.removeAll()
    }
}

extension SessionStore {
    /// 先同步占住草稿，再串行读取和下采样。只在整批完成后追加，取消不会留下半批图片。
    @discardableResult
    func preparePickerImages(
        for scope: ComposerDraftScopeKey, count: Int, skipped: Int = 0,
        load: @escaping @MainActor (Int) async throws -> Data
    ) -> Task<Void, Never>? {
        let jobs = photoPreparations
        guard scope != .none, count > 0, !jobs.isPreparing(scope) else { return nil }
        let status = ComposerPhotoPreparations.Status(count: count)
        let host = appStore.activeHostScope
        jobs.statuses[scope] = status
        let task = Task { @MainActor [weak self, weak jobs] in
            var prepared: [CodexAppServerUserInput] = []
            var firstFailure: String?
            for index in 0..<count {
                do {
                    try Task.checkCancellation()
                    let data = try await load(index)
                    try Task.checkCancellation()
                    let image = try await Task.detached(priority: .userInitiated) {
                        try ImageAttachmentEncoder.prepare(data)
                    }.value
                    prepared.append(.image(url: image.dataURL, detail: .auto))
                } catch {
                    // 只透出应用自有的错误，图片提供方可能携带路径或云端标识。
                    if firstFailure == nil {
                        firstFailure = (error as? PhotoLibraryPickerError)?.errorDescription
                            ?? (error as? ImageAttachmentEncodingError)?.errorDescription
                            ?? L10n.text("ui.image_reading_failed")
                    }
                }
                guard let jobs, jobs.statuses[scope]?.id == status.id else { return }
                guard !Task.isCancelled, self?.appStore.activeHostScope == host else {
                    jobs.cancel(scope)
                    return
                }
                jobs.statuses[scope]?.processed = index + 1
            }
            guard let self, let jobs, jobs.statuses[scope]?.id == status.id else { return }
            var draft = self.composerDraft(for: scope)
            let accepted = Array(prepared.prefix(ComposerView.availableImageSlots(in: draft.attachments)))
            if !accepted.isEmpty {
                // 重读当前草稿，保留编解码期间用户追加的文字。同步通知仍挂载的编辑器，再解除保护。
                draft.attachments.append(contentsOf: accepted)
                self.saveComposerDraft(draft, for: scope)
                jobs.completed.send(.init(scope: scope, inputs: accepted))
            }
            guard jobs.statuses[scope]?.id == status.id else { return }
            jobs.tasks.removeValue(forKey: scope)
            let omitted = skipped + count - accepted.count
            if omitted == 0 {
                jobs.statuses.removeValue(forKey: scope)
            } else if !accepted.isEmpty {
                jobs.statuses[scope]?.error = L10n.format(
                    "ui.pictures_have_been_added_and_have_not_been", accepted.count, omitted
                )
            } else {
                jobs.statuses[scope]?.error = firstFailure
                    ?? L10n.format("ui.at_most_images_can_be_added_to_each", ComposerView.maximumImageAttachmentCount)
            }
        }
        jobs.tasks[scope] = task
        return task
    }
}
