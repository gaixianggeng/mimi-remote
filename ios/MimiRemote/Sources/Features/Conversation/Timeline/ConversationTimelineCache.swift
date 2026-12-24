import Foundation

struct ConversationTimelineChangeReasons: OptionSet, Equatable {
    let rawValue: UInt8

    static let live = Self(rawValue: 1 << 0)
    static let historyPrepend = Self(rawValue: 1 << 1)
    static let historyEnrichment = Self(rawValue: 1 << 2)
    static let historyReplacement = Self(rawValue: 1 << 3)
    static let localSubmission = Self(rawValue: 1 << 4)
    static let presentation = Self(rawValue: 1 << 5)

    var containsHistoryChange: Bool {
        !intersection([.historyPrepend, .historyEnrichment, .historyReplacement]).isEmpty
    }
}

struct ConversationTimelineSourceVersions: Equatable {
    var lifetime: UInt64 = 0
    var revision: UInt64 = 0
    var live: UInt64 = 0
    var historyPrepend: UInt64 = 0
    var historyEnrichment: UInt64 = 0
    var historyReplacement: UInt64 = 0
    var localSubmission: UInt64 = 0
    // Scope-local predecessor for a store mutation that only extended the last streaming reply.
    var streamingTailBaseRevision: UInt64? = nil

    mutating func record(
        _ reasons: ConversationTimelineChangeReasons,
        revision: UInt64,
        extendsStreamingTail: Bool = false
    ) {
        streamingTailBaseRevision = extendsStreamingTail && reasons == .live ? self.revision : nil
        self.revision = revision
        if reasons.contains(.live) { live = revision }
        if reasons.contains(.historyPrepend) { historyPrepend = revision }
        if reasons.contains(.historyEnrichment) { historyEnrichment = revision }
        if reasons.contains(.historyReplacement) { historyReplacement = revision }
        if reasons.contains(.localSubmission) { localSubmission = revision }
    }

    func changes(since previous: Self) -> ConversationTimelineChangeReasons {
        var reasons: ConversationTimelineChangeReasons = []
        if live > previous.live { reasons.insert(.live) }
        if historyPrepend > previous.historyPrepend { reasons.insert(.historyPrepend) }
        if historyEnrichment > previous.historyEnrichment { reasons.insert(.historyEnrichment) }
        if historyReplacement > previous.historyReplacement { reasons.insert(.historyReplacement) }
        if localSubmission > previous.localSubmission { reasons.insert(.localSubmission) }
        return reasons
    }
}

struct ConversationTimelineSourceSnapshot {
    let scope: ScopedSessionID
    let messages: [ConversationMessage]
    let versions: ConversationTimelineSourceVersions

    var revision: UInt64 { versions.revision }
}

struct ConversationTimelineTailDescriptor: Equatable {
    let rowID: String?
    let messageID: UUID
    let clientMessageID: ClientMessageID?
    let renderFingerprint: ConversationMessageRenderFingerprint
    let role: ConversationMessage.Role
    let kind: MessageKind
    let sendStatus: MessageSendStatus

    init(
        rowID: String?, messageID: UUID, clientMessageID: ClientMessageID?,
        renderFingerprint: ConversationMessageRenderFingerprint, role: ConversationMessage.Role,
        kind: MessageKind, sendStatus: MessageSendStatus
    ) {
        self.rowID = rowID
        self.messageID = messageID
        self.clientMessageID = clientMessageID
        self.renderFingerprint = renderFingerprint
        self.role = role
        self.kind = kind
        self.sendStatus = sendStatus
    }

    init(message: ConversationMessage, rowID: String?) {
        self.init(
            rowID: rowID,
            messageID: message.id,
            clientMessageID: message.clientMessageID,
            renderFingerprint: message.renderFingerprint,
            role: message.role,
            kind: message.kind,
            sendStatus: message.sendStatus
        )
    }
}

enum ConversationTimelineProjectionMode: Equatable {
    case reused
    case tail
    case full
}

struct ConversationTimelineSnapshot {
    let scope: ScopedSessionID?
    let rows: [ConversationTimelineItem]
    let rowIDs: [String]
    let timestampSeparators: [String: String]
    let tail: ConversationTimelineTailDescriptor?
    let changes: ConversationTimelineChangeReasons
    let projectionMode: ConversationTimelineProjectionMode
    let projectedMessageCount: Int
    let revision: Int

    init(
        scope: ScopedSessionID?,
        rows: [ConversationTimelineItem],
        rowIDs: [String],
        timestampSeparators: [String: String] = [:],
        tail: ConversationTimelineTailDescriptor?,
        changes: ConversationTimelineChangeReasons,
        projectionMode: ConversationTimelineProjectionMode = .full,
        projectedMessageCount: Int = 0,
        revision: Int
    ) {
        self.scope = scope
        self.rows = rows
        self.rowIDs = rowIDs
        self.timestampSeparators = timestampSeparators
        self.tail = tail
        self.changes = changes
        self.projectionMode = projectionMode
        self.projectedMessageCount = projectedMessageCount
        self.revision = revision
    }

    /// 仅在历史补页的布局等待阶段计算。合并入口共享一个 cell，不能等待不存在的文件行。
    var renderedRowCount: Int {
        rows.indices.reduce(into: rows.count) { count, index in
            if case .fileChanges = rows[index],
               ConversationTimelineItem.pairedChanges(after: index - 1, in: rows) != nil {
                count -= 1
            }
        }
    }

    static let empty = ConversationTimelineSnapshot(
        scope: nil,
        rows: [],
        rowIDs: [],
        timestampSeparators: [:],
        tail: nil,
        changes: [],
        projectionMode: .reused,
        projectedMessageCount: 0,
        revision: 0
    )

}

private struct ConversationTimelineProjection {
    let rows: [ConversationTimelineItem]
    let mode: ConversationTimelineProjectionMode
    let projectedMessageCount: Int
}

final class ConversationTimelineItemCache {
    private var keys: [ConversationTimelineCacheKey] = []
    private var cachedSnapshot = ConversationTimelineSnapshot.empty
    private var cachedProvider: ConversationTimelineProvider?
    private var cachedShowsDetailedTranscript = false
    private var cachedExpandedProcessMessageIDs: Set<UUID> = []
    private var cachedCollapsedProcessMessageIDs: Set<UUID> = []
    private var cachedActiveTurn: ConversationTimelineActiveTurn?
    private var cachedTimestampContext: ConversationTimestampFormatContext?
    private var deliveredVersions = ConversationTimelineSourceVersions()
    private var presentationRevision = 0
    private var cachedProgress = TurnProgressLayout()

    func snapshot(
        from source: ConversationTimelineSourceSnapshot,
        progress: TurnProgressLayout = .init(),
        provider: ConversationTimelineProvider = .codex,
        showsDetailedTranscript: Bool = false,
        expandedProcessMessageIDs: Set<UUID> = [],
        collapsedProcessMessageIDs: Set<UUID> = [],
        activeTurn: ConversationTimelineActiveTurn? = nil,
        suspendingUpdates: Bool = false,
        now: Date = Date(),
        calendar: Calendar = .autoupdatingCurrent,
        locale: Locale = .autoupdatingCurrent
    ) -> ConversationTimelineSnapshot {
        let scopeChanged = cachedSnapshot.scope != source.scope
        // 滚动控制器在交互期间不捕获阅读锚点，所以这里必须冻结所有会改变行集或行高的投影。
        // 会话状态仍由 View 的 liveStatus 独立更新；交互结束后 isInteracting 变化会触发再次投影。
        // 在构造 key 之前返回，避免长会话即使冻结也扫描全部消息。
        if suspendingUpdates, !scopeChanged, !cachedSnapshot.rows.isEmpty {
            return cachedSnapshot
        }

        let progressChanged = cachedProgress != progress
        let activeTurnChanged = cachedActiveTurn != activeTurn
        let sourceChanged = source.versions != deliveredVersions
        let providerChanged = cachedProvider.map { $0 != provider } ?? false
        let detailModeChanged = cachedShowsDetailedTranscript != showsDetailedTranscript
        let expansionChanged = cachedExpandedProcessMessageIDs != expandedProcessMessageIDs
            || cachedCollapsedProcessMessageIDs != collapsedProcessMessageIDs
        let nextTimestampContext = ConversationTimestampFormatContext(
            now: now,
            calendar: calendar,
            locale: locale
        )
        let timestampContextChanged = cachedTimestampContext != nextTimestampContext
        if !progressChanged, !scopeChanged, !providerChanged, !detailModeChanged, !expansionChanged, !activeTurnChanged,
           !timestampContextChanged, let snapshot = snapshotForStreamingTail(from: source) {
            return snapshot
        }

        let nextKeys = source.messages.map { ConversationTimelineCacheKey(message: $0) }
        guard progressChanged || scopeChanged || sourceChanged || providerChanged || detailModeChanged || expansionChanged || activeTurnChanged || timestampContextChanged || nextKeys != keys else {
            return cachedSnapshot
        }

        let previousKeys = keys
        let rowsChanged = progressChanged || scopeChanged || providerChanged || detailModeChanged || expansionChanged || activeTurnChanged || nextKeys != previousKeys
        let reasons: ConversationTimelineChangeReasons
        if scopeChanged {
            reasons = source.versions.changes(since: .init())
        } else if deliveredVersions.lifetime != 0,
                  source.versions.lifetime != deliveredVersions.lifetime {
            // scope 清理后会开始新的生命周期。即使冻结期间已立即写入 live，
            // lifetime 仍能保留“旧列表已被替换”的事实，并与新原因叠加。
            reasons = source.versions.changes(since: deliveredVersions).union(.historyReplacement)
        } else {
            reasons = source.versions.changes(since: deliveredVersions)
        }
        // 常见流式更新只重投最后一个用户 turn。历史结构、展示模式和未知边界仍走完整
        // builder，保持分组、文件入口和锚点语义不变。
        let projection = rowsChanged
            ? projectedRows(
                messages: source.messages,
                nextKeys: nextKeys,
                previousKeys: previousKeys,
                reasons: reasons,
                provider: provider,
                showsDetailedTranscript: showsDetailedTranscript,
                expandedProcessMessageIDs: expandedProcessMessageIDs,
                collapsedProcessMessageIDs: collapsedProcessMessageIDs,
                activeTurn: activeTurn,
                scopeChanged: scopeChanged,
                providerChanged: providerChanged,
                detailModeChanged: detailModeChanged,
                expansionChanged: expansionChanged || progressChanged,
                activeTurnChanged: activeTurnChanged
            )
            : ConversationTimelineProjection(
                rows: cachedSnapshot.rows,
                mode: .reused,
                projectedMessageCount: 0
            )
        let nextRows = rowsChanged && !progress.turns.isEmpty
            ? progress.insertingRows(in: projection.rows, activeTurn: activeTurn?.id)
            : projection.rows
        let nextRowIDs = rowsChanged ? nextRows.map(\.id) : cachedSnapshot.rowIDs
        // 时间分隔文案随稳定快照预计算并缓存，避免 SwiftUI body 每次重算全量扫描时间线行。
        let nextTimestampSeparators = (rowsChanged || timestampContextChanged)
            ? ConversationTimestampSeparatorPolicy.separatorLabels(
                for: nextRows,
                now: now,
                calendar: calendar,
                locale: locale
            )
            : cachedSnapshot.timestampSeparators
        var presentationReasons = providerChanged ? reasons.union(.historyReplacement) : reasons
        if progressChanged { presentationReasons.formUnion([.live, .historyEnrichment]) }
        if detailModeChanged || expansionChanged {
            presentationReasons.formUnion([.historyReplacement, .presentation])
        }
        if activeTurnChanged { presentationReasons.insert(.live) }
        if rowsChanged, !scopeChanged {
            let collapsedGroupIDs = Set(nextRows.compactMap { row -> String? in
                guard case .processGroup(let group) = row, !group.isExpanded else { return nil }
                return group.id
            })
            if cachedSnapshot.rows.contains(where: { row in
                guard case .processGroup(let group) = row else { return false }
                return group.isExpanded && collapsedGroupIDs.contains(group.id)
            }) {
                // 自动收起会移除过程子行：读历史时映射到同消息的过程标题，贴底时继续跟随结果。
                presentationReasons.insert(.historyReplacement)
            }
        }
        let tail = source.messages.last.map { ConversationTimelineTailDescriptor(message: $0, rowID: nextRows.last?.id) }

        keys = nextKeys
        cachedProvider = provider
        cachedShowsDetailedTranscript = showsDetailedTranscript
        cachedExpandedProcessMessageIDs = expandedProcessMessageIDs
        cachedCollapsedProcessMessageIDs = collapsedProcessMessageIDs
        cachedActiveTurn = activeTurn
        cachedProgress = progress
        cachedTimestampContext = nextTimestampContext
        deliveredVersions = source.versions
        presentationRevision = scopeChanged ? 1 : presentationRevision + 1
        cachedSnapshot = ConversationTimelineSnapshot(
            scope: source.scope,
            rows: nextRows,
            rowIDs: nextRowIDs,
            timestampSeparators: nextTimestampSeparators,
            tail: tail,
            changes: presentationReasons.isEmpty && rowsChanged ? .live : presentationReasons,
            projectionMode: projection.mode,
            projectedMessageCount: projection.projectedMessageCount,
            revision: presentationRevision
        )
        return cachedSnapshot
    }

    private func snapshotForStreamingTail(from source: ConversationTimelineSourceSnapshot) -> ConversationTimelineSnapshot? {
        guard source.versions.lifetime == deliveredVersions.lifetime,
              source.versions.streamingTailBaseRevision == deliveredVersions.revision,
              source.messages.count == keys.count,
              let message = source.messages.last,
              case .message(let previous)? = cachedSnapshot.rows.last,
              previous.id == message.id else {
            return nil
        }

        // The store changed only content, activity time, and revision. These
        // fields do not affect grouping, row identity, or timestamp separators.
        var rows = cachedSnapshot.rows
        rows[rows.count - 1] = .message(message)
        keys[keys.count - 1] = ConversationTimelineCacheKey(message: message)
        deliveredVersions = source.versions
        presentationRevision += 1
        cachedSnapshot = ConversationTimelineSnapshot(
            scope: source.scope,
            rows: rows,
            rowIDs: cachedSnapshot.rowIDs,
            timestampSeparators: cachedSnapshot.timestampSeparators,
            tail: ConversationTimelineTailDescriptor(message: message, rowID: rows.last?.id),
            changes: .live,
            projectionMode: .tail,
            projectedMessageCount: 1,
            revision: presentationRevision
        )
        return cachedSnapshot
    }

    private func projectedRows(
        messages: [ConversationMessage],
        nextKeys: [ConversationTimelineCacheKey],
        previousKeys: [ConversationTimelineCacheKey],
        reasons: ConversationTimelineChangeReasons,
        provider: ConversationTimelineProvider,
        showsDetailedTranscript: Bool,
        expandedProcessMessageIDs: Set<UUID>,
        collapsedProcessMessageIDs: Set<UUID>,
        activeTurn: ConversationTimelineActiveTurn?,
        scopeChanged: Bool,
        providerChanged: Bool,
        detailModeChanged: Bool,
        expansionChanged: Bool,
        activeTurnChanged: Bool
    ) -> ConversationTimelineProjection {
        let requiresFullProjection = scopeChanged
            || providerChanged
            || detailModeChanged
            || expansionChanged
            || activeTurnChanged
            || reasons.containsHistoryChange
        if !requiresFullProjection,
           let projection = projectedTailRows(
               messages: messages,
               nextKeys: nextKeys,
               previousKeys: previousKeys,
               provider: provider,
               showsDetailedTranscript: showsDetailedTranscript,
               expandedProcessMessageIDs: expandedProcessMessageIDs,
               collapsedProcessMessageIDs: collapsedProcessMessageIDs,
               activeTurn: activeTurn
           ) {
            return projection
        }
        return ConversationTimelineProjection(
            rows: ConversationTimelineItemBuilder.items(
                from: messages,
                provider: provider,
                showsDetailedTranscript: showsDetailedTranscript,
                expandedProcessMessageIDs: expandedProcessMessageIDs,
                collapsedProcessMessageIDs: collapsedProcessMessageIDs,
                activeTurn: activeTurn
            ),
            mode: .full,
            projectedMessageCount: messages.count
        )
    }

    private func projectedTailRows(
        messages: [ConversationMessage],
        nextKeys: [ConversationTimelineCacheKey],
        previousKeys: [ConversationTimelineCacheKey],
        provider: ConversationTimelineProvider,
        showsDetailedTranscript: Bool,
        expandedProcessMessageIDs: Set<UUID>,
        collapsedProcessMessageIDs: Set<UUID>,
        activeTurn: ConversationTimelineActiveTurn?
    ) -> ConversationTimelineProjection? {
        guard !messages.isEmpty else { return nil }
        guard let firstChangedIndex = Self.firstChangedIndex(nextKeys, previousKeys) else { return nil }
        let upperBound = min(firstChangedIndex, messages.count - 1)
        guard let boundaryIndex = messages[...upperBound].lastIndex(where: { $0.role == .user }) else {
            return nil
        }
        let sharedPrefixCount = min(boundaryIndex, min(nextKeys.count, previousKeys.count))
        guard sharedPrefixCount == boundaryIndex,
              nextKeys[..<boundaryIndex].elementsEqual(previousKeys[..<boundaryIndex]) else {
            return nil
        }
        if activeTurn != nil, (previousKeys.lastIndex { $0.role == .user } ?? -1) < boundaryIndex {
            // A new user message can collapse a process group in the retained prefix.
            return nil
        }
        if boundaryIndex > 0 {
            // A turn's final state can affect groups on either side of a steer.
            let suffixTurns = Set(nextKeys[boundaryIndex...].compactMap(\.turnID))
                .union(previousKeys[boundaryIndex...].compactMap(\.turnID))
            if nextKeys[..<boundaryIndex].contains(where: { $0.turnID.map(suffixTurns.contains) ?? false }) {
                return nil
            }
        }

        let prefixRows: [ConversationTimelineItem]
        if boundaryIndex == previousKeys.count {
            // 新用户消息刚追加到尾部，旧投影全部是稳定前缀。
            guard firstChangedIndex == boundaryIndex else { return nil }
            prefixRows = cachedSnapshot.rows
        } else {
            let boundaryRowID = "message:\(messages[boundaryIndex].id.uuidString)"
            guard let boundaryRowIndex = cachedSnapshot.rows.firstIndex(where: { $0.id == boundaryRowID }) else {
                return nil
            }
            prefixRows = Array(cachedSnapshot.rows[..<boundaryRowIndex])
        }

        let tailMessages = Array(messages[boundaryIndex...])
        let tailRows = ConversationTimelineItemBuilder.items(
            from: tailMessages,
            provider: provider,
            showsDetailedTranscript: showsDetailedTranscript,
            expandedProcessMessageIDs: expandedProcessMessageIDs,
            collapsedProcessMessageIDs: collapsedProcessMessageIDs,
            activeTurn: activeTurn
        )
        return ConversationTimelineProjection(
            rows: prefixRows + tailRows,
            mode: boundaryIndex == 0 ? .full : .tail,
            projectedMessageCount: tailMessages.count
        )
    }

    private static func firstChangedIndex(
        _ next: [ConversationTimelineCacheKey],
        _ previous: [ConversationTimelineCacheKey]
    ) -> Int? {
        let sharedCount = min(next.count, previous.count)
        for index in 0..<sharedCount where next[index] != previous[index] {
            return index
        }
        return next.count == previous.count ? nil : sharedCount
    }

    /// 纯 builder/cache 测试入口。业务 UI 应使用带 Store 来源版本的重载。
    func snapshot(
        from messages: [ConversationMessage],
        provider: ConversationTimelineProvider = .codex,
        showsDetailedTranscript: Bool = false,
        expandedProcessMessageIDs: Set<UUID> = [],
        collapsedProcessMessageIDs: Set<UUID> = [],
        activeTurn: ConversationTimelineActiveTurn? = nil,
        suspendingUpdates: Bool = false,
        scope: ScopedSessionID? = nil,
        now: Date = Date(),
        calendar: Calendar = .autoupdatingCurrent,
        locale: Locale = .autoupdatingCurrent
    ) -> ConversationTimelineSnapshot {
        let resolvedScope = scope ?? ScopedSessionID(profileID: "", sessionID: "")
        return snapshot(
            from: ConversationTimelineSourceSnapshot(
                scope: resolvedScope,
                messages: messages,
                versions: .init()
            ),
            provider: provider,
            showsDetailedTranscript: showsDetailedTranscript,
            expandedProcessMessageIDs: expandedProcessMessageIDs,
            collapsedProcessMessageIDs: collapsedProcessMessageIDs,
            activeTurn: activeTurn,
            suspendingUpdates: suspendingUpdates,
            now: now,
            calendar: calendar,
            locale: locale
        )
    }
}

private struct ConversationTimelineCacheKey: Equatable {
    let id: UUID
    let stableID: MessageID?
    let clientMessageID: ClientMessageID?
    let turnID: TurnID?
    let itemID: AgentItemID?
    let role: ConversationMessage.Role
    let kind: MessageKind
    let createdAt: Date
    let updatedAt: Date?
    let sendStatus: MessageSendStatus
    let revision: ModelRevision?
    let renderFingerprint: ConversationMessageRenderFingerprint
    let turnPayload: CodexAppServerTurnPayload?
    let activityPayload: ConversationActivityPayload?
    let timelineOrdinal: Int64?
    let turnLifecycle: ConversationTurnLifecycle?
    let userDelivery: UserMessageDelivery?
    let isTimestampFallback: Bool

    init(message: ConversationMessage) {
        self.id = message.id
        self.stableID = message.stableID
        self.clientMessageID = message.clientMessageID
        self.turnID = message.turnID
        self.itemID = message.itemID
        self.role = message.role
        self.kind = message.kind
        self.createdAt = message.createdAt
        self.updatedAt = message.updatedAt
        self.sendStatus = message.sendStatus
        self.revision = message.revision
        self.renderFingerprint = message.renderFingerprint
        self.turnPayload = message.turnPayload
        self.activityPayload = message.activityPayload
        // lifecycle 会直接改变外层组的运行/终态和默认展开状态，必须使缓存失效。
        self.turnLifecycle = message.turnLifecycle
        self.userDelivery = message.userDelivery
        // Builder 信任 canonical timeline 的输入顺序；ordinal 本身不在这里排序，
        // 但 reducer 修正序位时它是消息投影的一部分，补齐可避免缓存保留过期快照。
        self.timelineOrdinal = message.timelineOrdinal
        self.isTimestampFallback = message.isTimestampFallback
    }
}

extension TurnProgressLayout {
    /// A tail rebuild can contain progress rows in its retained prefix.
    /// Reinsert by turn instead of duplicating cards on a steer or page load.
    func insertingRows(
        in rows: [ConversationTimelineItem], activeTurn: TurnID?
    ) -> [ConversationTimelineItem] {
        guard !turns.isEmpty else { return rows }
        var result: [ConversationTimelineItem] = []
        result.reserveCapacity(rows.count + turns.count)
        var inserted: Set<TurnID> = []
        for row in rows {
            if case .progress = row { continue }
            guard let turn = row.turnID, turns.contains(turn), inserted.insert(turn).inserted else {
                result.append(row)
                continue
            }
            if case .message(let message) = row, message.role == .user, message.kind == .message,
               message.userDelivery != .guided, message.userDelivery != .injected {
                result.append(row)
                result.append(.progress(turn))
            } else {
                result.append(.progress(turn))
                result.append(row)
            }
        }
        if let turn = activeTurn ?? latestLiveTurn,
           turns.contains(turn), !inserted.contains(turn) {
            result.append(.progress(turn))
        }
        return result
    }
}
