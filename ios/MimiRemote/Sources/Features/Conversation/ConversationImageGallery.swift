import Foundation
import SwiftUI

extension ConversationImageSource {
    var supportsFullScreenPreview: Bool {
        switch self {
        case .dataURL, .remoteURL, .localPath, .historyMedia:
            return true
        case .unsupported:
            return false
        }
    }
}

struct ConversationImageGalleryItem: Identifiable, Hashable {
    let id: String
    let source: ConversationImageSource
    let title: String?

    /// 过滤掉原始内部 URI，只展示有意义的标题/替代文本，避免底部出现 `data:image/...` 或长路径噪音。
    var displayCaption: String? {
        guard let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return nil
        }
        if trimmed.range(of: "data:image/", options: [.anchored, .caseInsensitive]) != nil {
            return nil
        }
        if trimmed.hasPrefix("agentd-history-media://") {
            return nil
        }
        if case .localPath(let path) = source, trimmed == path {
            return URL(fileURLWithPath: path).lastPathComponent
        }
        if case .remoteURL(let url) = source, trimmed == url.absoluteString {
            return nil
        }
        return trimmed
    }
}

struct ConversationImageGalleryPresentation: Identifiable, Hashable {
    let id: UUID
    let items: [ConversationImageGalleryItem]
    let initialIndex: Int

    init?(id: UUID = UUID(), items: [ConversationImageGalleryItem], initialIndex: Int) {
        guard !items.isEmpty else {
            return nil
        }
        self.id = id
        self.items = items
        self.initialIndex = min(max(0, initialIndex), items.count - 1)
    }
}

struct ConversationImageGalleryContext: Equatable {
    let items: [ConversationImageGalleryItem]
    let indexByPath: [[Int]: Int]

    func presentation(
        forBlockPath path: [Int],
        fallbackSource: ConversationImageSource,
        fallbackTitle: String?
    ) -> ConversationImageGalleryPresentation? {
        if let index = indexByPath[path], !items.isEmpty {
            return ConversationImageGalleryPresentation(items: items, initialIndex: index)
        }
        return ConversationImageGalleryCollector.singlePresentation(
            source: fallbackSource,
            title: fallbackTitle
        )
    }
}

enum ConversationImageGalleryCollector {
    static func context(from blocks: [MarkdownBlock]) -> ConversationImageGalleryContext {
        var items: [ConversationImageGalleryItem] = []
        var indexByPath: [[Int]: Int] = [:]

        func collect(_ list: [MarkdownBlock], prefix: [Int]) {
            for (index, block) in list.enumerated() {
                let path = prefix + [index]
                switch block.kind {
                case .image(let reference):
                    let source = ConversationImageSource.markdown(reference.source)
                    guard source.supportsFullScreenPreview else {
                        continue
                    }
                    let galleryIndex = items.count
                    let pathKey = path.map(String.init).joined(separator: ".")
                    items.append(ConversationImageGalleryItem(
                        id: "\(pathKey):\(source.id)",
                        source: source,
                        title: reference.displayText
                    ))
                    indexByPath[path] = galleryIndex
                case .blockquote(let children), .proposedPlan(let children, _):
                    collect(children, prefix: path)
                case .bulletList(let listItems, _), .orderedList(_, let listItems, _):
                    for (itemIndex, item) in listItems.enumerated() {
                        collect(item.blocks, prefix: path + [itemIndex])
                    }
                case .taskList(let taskItems):
                    for (itemIndex, item) in taskItems.enumerated() {
                        collect(item.blocks, prefix: path + [itemIndex])
                    }
                case .paragraph, .heading, .codeBlock, .table, .thematicBreak:
                    break
                }
            }
        }

        collect(blocks, prefix: [])
        return ConversationImageGalleryContext(items: items, indexByPath: indexByPath)
    }

    static func presentation(
        from sources: [ConversationImageSource],
        selectingRawIndex rawIndex: Int
    ) -> ConversationImageGalleryPresentation? {
        var items: [ConversationImageGalleryItem] = []
        var selectedIndex = 0
        var matchedSelection = false

        for (index, source) in sources.enumerated() {
            guard source.supportsFullScreenPreview else {
                continue
            }
            if index == rawIndex {
                selectedIndex = items.count
                matchedSelection = true
            }
            items.append(ConversationImageGalleryItem(
                id: "\(index):\(source.id)",
                source: source,
                title: nil
            ))
        }

        guard !items.isEmpty else {
            return nil
        }
        return ConversationImageGalleryPresentation(
            items: items,
            initialIndex: matchedSelection ? selectedIndex : 0
        )
    }

    static func presentation(
        from references: [ConversationFileReference],
        selectingPath path: String
    ) -> ConversationImageGalleryPresentation? {
        let items = references.enumerated().map { index, reference in
            ConversationImageGalleryItem(
                id: "ref-\(index):\(reference.path)",
                source: .localPath(reference.path),
                title: reference.name
            )
        }
        guard !items.isEmpty else {
            return nil
        }
        let selectedIndex = references.firstIndex { $0.path == path } ?? 0
        return ConversationImageGalleryPresentation(items: items, initialIndex: selectedIndex)
    }

    static func singlePresentation(
        source: ConversationImageSource,
        title: String?
    ) -> ConversationImageGalleryPresentation? {
        guard source.supportsFullScreenPreview else {
            return nil
        }
        return ConversationImageGalleryPresentation(
            items: [ConversationImageGalleryItem(id: "0:\(source.id)", source: source, title: title)],
            initialIndex: 0
        )
    }
}

/// 统一管理下拉返回详情页的手势判定与视觉衰减，确保缩放状态和水平切图不误触退出。
enum ConversationImageGalleryDismissMetrics {
    static let dismissDistanceThreshold: CGFloat = 110
    static let dismissFlickDistanceThreshold: CGFloat = 40
    static let dismissFlickVelocityThreshold: CGFloat = 550
    static let verticalDirectionDominanceRatio: CGFloat = 1.15

    static func shouldBeginVerticalDismiss(velocity: CGPoint, zoomScale: CGFloat) -> Bool {
        guard zoomScale <= 1.01, velocity.y > 0 else {
            return false
        }
        return abs(velocity.y) > abs(velocity.x) * verticalDirectionDominanceRatio
    }

    static func effectiveVerticalOffset(forTranslationY translationY: CGFloat) -> CGFloat {
        translationY >= 0 ? translationY : translationY * 0.25
    }

    static func progress(forTranslationY translationY: CGFloat, containerHeight: CGFloat) -> CGFloat {
        let clampedY = max(0, translationY)
        let referenceDistance = max(240, containerHeight * 0.42)
        return min(1, clampedY / referenceDistance)
    }

    static func backdropOpacity(forProgress progress: CGFloat) -> CGFloat {
        max(0, 1 - min(1, max(0, progress)) * 1.15)
    }

    static func imageScale(forProgress progress: CGFloat) -> CGFloat {
        max(0.58, 1 - min(1, max(0, progress)) * 0.36)
    }

    static func chromeOpacity(forProgress progress: CGFloat) -> CGFloat {
        max(0, 1 - min(1, max(0, progress)) * 4.5)
    }

    static func shouldDismiss(translationY: CGFloat, velocityY: CGFloat) -> Bool {
        translationY >= dismissDistanceThreshold
            || (translationY >= dismissFlickDistanceThreshold && velocityY >= dismissFlickVelocityThreshold)
    }
}

/// 复用会话时间线里已经授权拉取并落盘的预览临时文件 URL，避免点开大图或左右滑动时重复请求 agentd。
@MainActor
enum ConversationPreviewFileCache {
    private static var urlsByIdentity: [MediaRequestIdentity: URL] = [:]
    private static var insertionOrder: [MediaRequestIdentity] = []
    private static let maxEntries = 64

    static func cachedURL(for identity: MediaRequestIdentity) -> URL? {
        guard let url = urlsByIdentity[identity] else {
            return nil
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            urlsByIdentity.removeValue(forKey: identity)
            insertionOrder.removeAll { $0 == identity }
            return nil
        }
        return url
    }

    static func store(_ url: URL, for identity: MediaRequestIdentity) {
        if urlsByIdentity[identity] == nil {
            insertionOrder.append(identity)
        }
        urlsByIdentity[identity] = url
        while insertionOrder.count > maxEntries {
            let evicted = insertionOrder.removeFirst()
            urlsByIdentity.removeValue(forKey: evicted)
        }
    }

    static func remove(for identity: MediaRequestIdentity) {
        urlsByIdentity.removeValue(forKey: identity)
        insertionOrder.removeAll { $0 == identity }
    }

    static func removeAll() {
        urlsByIdentity.removeAll()
        insertionOrder.removeAll()
    }
}

private struct PresentConversationImageGalleryKey: EnvironmentKey {
    static let defaultValue: ((ConversationImageGalleryPresentation) -> Void)? = nil
}

private struct ConversationImageGalleryContextKey: EnvironmentKey {
    static let defaultValue: ConversationImageGalleryContext? = nil
}

extension EnvironmentValues {
    var presentConversationImageGallery: ((ConversationImageGalleryPresentation) -> Void)? {
        get { self[PresentConversationImageGalleryKey.self] }
        set { self[PresentConversationImageGalleryKey.self] = newValue }
    }

    var conversationImageGalleryContext: ConversationImageGalleryContext? {
        get { self[ConversationImageGalleryContextKey.self] }
        set { self[ConversationImageGalleryContextKey.self] = newValue }
    }
}
