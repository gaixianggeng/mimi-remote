import SwiftUI
import UIKit

struct ComposerClipboardImageState: Equatable {
    /// 粘贴图片编码、标注替换还没写回草稿时按草稿计数；不为零就禁止发送，
    /// 避免先发出不带图（或带原图）的消息，再把结果串到下一条（#845 评审）。
    var preparingCountByScope: [ComposerDraftScopeKey: Int] = [:]
    /// 打开预览时附件在附件条里的位置；同一张图加了两次时 id 相同，只能靠位置区分。
    var previewingAttachmentIndex: Int?

    func isPreparing(_ scope: ComposerDraftScopeKey) -> Bool {
        (preparingCountByScope[scope] ?? 0) > 0
    }

    mutating func beginPreparing(_ scope: ComposerDraftScopeKey) {
        preparingCountByScope[scope, default: 0] += 1
    }

    mutating func endPreparing(_ scope: ComposerDraftScopeKey) {
        let next = (preparingCountByScope[scope] ?? 0) - 1
        preparingCountByScope[scope] = next > 0 ? next : nil
    }
}

extension ComposerView {
    /// 仅在当前草稿支持附件时接管输入框的图片粘贴。
    var composerPasteImagesHandler: (([Data]) -> Void)? {
        guard activeComposerDraftScope != .none,
              RuntimeFeatureSupport.supportsAttachments(for: composerRuntimeProvider) else {
            return nil
        }
        return addPastedImageData
    }

    func addPastedImageData(_ images: [Data]) {
        let targetScope = activeComposerDraftScope
        let available = remainingImageAttachmentCapacity(for: targetScope)
        guard targetScope != .none, available > 0 else {
            attachmentErrorMessage = targetScope == .none
                ? L10n.text("ui.select_a_workspace_before_adding_files")
                : L10n.format("ui.at_most_images_can_be_added_to_each", Self.maximumImageAttachmentCount)
            return
        }
        let selected = Array(images.prefix(available))
        let skipped = images.count - selected.count
        clipboardImageState.beginPreparing(targetScope)
        Task {
            defer { clipboardImageState.endPreparing(targetScope) }
            var prepared: [CodexAppServerUserInput] = []
            var failedCount = 0
            var firstError: Error?
            for data in selected {
                do {
                    let result = try await Task.detached(priority: .userInitiated) {
                        try ImageAttachmentEncoder.prepare(data)
                    }.value
                    prepared.append(.image(url: result.dataURL, detail: .auto))
                } catch {
                    failedCount += 1
                    firstError = firstError ?? error
                }
            }
            let added = addPreparedImageAttachments(prepared, to: targetScope)
            updateBatchAttachmentNotice(
                addedCount: added,
                failedCount: failedCount,
                skippedCount: skipped + max(0, prepared.count - added),
                firstError: firstError
            )
        }
    }

    /// 只给当前草稿里的图片附件开放标注。
    func annotationHandler(for item: CodexAppServerUserInput) -> ((UIImage) -> Void)? {
        guard case .image = item,
              composerState.attachments.contains(where: { $0.id == item.id }) else {
            return nil
        }
        let index = clipboardImageState.previewingAttachmentIndex
        return { annotated in
            replaceAnnotatedAttachment(item, at: index, with: annotated)
        }
    }

    /// 从附件条打开预览：记住位置，标注完成后替换的是点开的那一份。
    func previewAttachment(_ item: CodexAppServerUserInput, at index: Int) {
        clipboardImageState.previewingAttachmentIndex = index
        previewingAttachment = item
    }

    /// 优先用打开预览时的位置；位置已失效（附件被删或重排）时退回第一份同内容附件。
    static func annotationReplacementIndex(
        in attachments: [CodexAppServerUserInput],
        original: CodexAppServerUserInput,
        preferredIndex: Int?
    ) -> Int? {
        if let preferredIndex,
           attachments.indices.contains(preferredIndex),
           attachments[preferredIndex].id == original.id {
            return preferredIndex
        }
        return attachments.firstIndex { $0.id == original.id }
    }

    /// 标注完成后用新图替换原附件，位置不变；原附件已被移除时不再追加，避免标注结果串到别的草稿。
    func replaceAnnotatedAttachment(_ original: CodexAppServerUserInput, at preferredIndex: Int?, with annotated: UIImage) {
        let targetScope = activeComposerDraftScope
        guard let data = annotated.pngData() else {
            attachmentErrorMessage = L10n.text("ui.image_annotation_failed")
            return
        }
        clipboardImageState.beginPreparing(targetScope)
        Task {
            defer { clipboardImageState.endPreparing(targetScope) }
            do {
                let prepared = try await Task.detached(priority: .userInitiated) {
                    try ImageAttachmentEncoder.prepare(data)
                }.value
                let replacement = CodexAppServerUserInput.image(url: prepared.dataURL, detail: .auto)
                guard targetScope == activeComposerDraftScope,
                      let index = Self.annotationReplacementIndex(
                        in: composerState.attachments,
                        original: original,
                        preferredIndex: preferredIndex
                      ) else {
                    return
                }
                composerState.attachments[index] = replacement
                sessionStore.saveComposerDraft(composerState.draftSnapshot(), for: targetScope)
            } catch {
                attachmentErrorMessage = userFacingAttachmentError(error)
            }
        }
    }
}
