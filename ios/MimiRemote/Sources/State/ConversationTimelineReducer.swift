import Foundation

/// 将 app-server 的权威快照与已经展示的实时 Item 合并成一条稳定时间线。
///
/// 核心约束是“首次出现决定槽位，后续事件原位更新”。时间只在两个完全没有顺序关系的
/// 独立片段之间充当插入提示，绝不能重新排列已经建立的 Turn/Item 顺序。
struct ConversationTimelineReducer {
    private let normalizeSemanticText: (String) -> String

    init(normalizeSemanticText: @escaping (String) -> String = AssistantTextNormalizer.normalizedAssistantTextForDedup) {
        self.normalizeSemanticText = normalizeSemanticText
    }

    enum SnapshotOrdering {
        case authoritative
        case incrementalFragments
    }

    /// 游标明确给出了整页的相邻窗口。相同或估算的时间戳不能替代这个顺序。
    struct PageAnchors {
        let olderTurns: Set<TurnID>
        let newerTurns: Set<TurnID>
    }

    struct RebaseResult {
        let messages: [ConversationMessage]
        let stableIDAliases: [MessageID: UUID]
        let ambiguousAliasCount: Int
        let hadOrderingCycle: Bool
    }

    private struct Node {
        var message: ConversationMessage
        let currentIndex: Int?
        let snapshotIndex: Int?
    }

    func rebase(
        snapshot rawSnapshot: [ConversationMessage],
        current rawCurrent: [ConversationMessage],
        authoritativeCompletedTurnItems: [TurnID: Set<AgentItemID>] = [:],
        snapshotOrdering: SnapshotOrdering = .authoritative,
        resumesStreamingItems: Bool = false,
        pageAnchors: PageAnchors? = nil
    ) -> RebaseResult {
        let snapshot = deduplicatedSnapshot(rawSnapshot)
        let current = reconcilingLocalUserEchoes(rawCurrent, with: snapshot)
        if current.isEmpty, snapshotOrdering == .authoritative {
            var aliases: [MessageID: UUID] = [:]
            for message in snapshot {
                if let stableID = message.stableID {
                    aliases[stableID] = message.id
                }
            }
            return RebaseResult(messages: snapshot, stableIDAliases: aliases, ambiguousAliasCount: 0, hadOrderingCycle: false)
        }
        var matchedCurrentBySnapshotIndex: [Int: Int] = [:]
        var consumedCurrentIndices = Set<Int>()
        var ambiguousAliasCount = 0

        var currentIndicesByUUID: [UUID: Int] = [:]
        var currentIndicesByPrimaryKey: [String: [Int]] = [:]
        for index in current.indices {
            // 极端情况下旧缓存可能已有重复 UUID；保留首次出现槽位，不能在重建时间线时崩溃。
            currentIndicesByUUID[current[index].id] = currentIndicesByUUID[current[index].id] ?? index
            if let key = primaryKey(for: current[index]) {
                currentIndicesByPrimaryKey[key, default: []].append(index)
            }
        }

        // 先使用 UUID/协议稳定键匹配；legacy thread/read 的 item-N 最后再走受限语义别名。
        for snapshotIndex in snapshot.indices {
            let item = snapshot[snapshotIndex]
            let candidates: [Int]
            if let currentIndex = currentIndicesByUUID[item.id] {
                candidates = [currentIndex]
            } else if let key = primaryKey(for: item) {
                candidates = currentIndicesByPrimaryKey[key] ?? []
            } else {
                candidates = []
            }
            if let match = candidates.first(where: { index in
                let local = current[index]
                return !consumedCurrentIndices.contains(index)
                    && (local.userDelivery != .desktopQueued || (item.role == .user && item.clientMessageID == local.clientMessageID))
            }) {
                matchedCurrentBySnapshotIndex[snapshotIndex] = match
                consumedCurrentIndices.insert(match)
            }
        }

        // 语义别名只是稳定 ID 未命中后的兼容退路。先按 Turn/类型筛选双方
        // 未匹配项，不能在每页补齐时清洗整段历史里无关的巨型工具输出。
        var unmatchedSnapshotIndicesByScope: [String: [Int]] = [:]
        var scopesWithLegacySnapshotItems = Set<String>()
        for snapshotIndex in snapshot.indices where matchedCurrentBySnapshotIndex[snapshotIndex] == nil {
            if let scope = semanticAliasScope(for: snapshot[snapshotIndex]) {
                unmatchedSnapshotIndicesByScope[scope, default: []].append(snapshotIndex)
                if !hasCanonicalHistoryIdentity(snapshot[snapshotIndex]) {
                    scopesWithLegacySnapshotItems.insert(scope)
                }
            }
        }
        var currentIndicesByScope: [String: [Int]] = [:]
        for currentIndex in current.indices where !consumedCurrentIndices.contains(currentIndex) {
            if let scope = semanticAliasScope(for: current[currentIndex]),
               unmatchedSnapshotIndicesByScope[scope] != nil {
                // thread/items/list 已校验非空 Item ID，且完整分页有规范序号。
                // 两条规范历史的不同 ID 代表不同 Item，不能仅因工具输出相同而合并。
                // 仅保留 live/summary（无规范序号）及 legacy item-N 的文本兼容退路。
                if snapshotOrdering == .incrementalFragments,
                   hasCanonicalHistoryIdentity(current[currentIndex]),
                   !scopesWithLegacySnapshotItems.contains(scope) { continue }
                currentIndicesByScope[scope, default: []].append(currentIndex)
            }
        }
        var currentIndicesBySemanticKey: [String: [Int]] = [:]
        for indices in currentIndicesByScope.values {
            for currentIndex in indices {
                if let key = semanticAliasKey(for: current[currentIndex]) {
                    currentIndicesBySemanticKey[key, default: []].append(currentIndex)
                }
            }
        }
        var unmatchedSnapshotIndicesBySemanticKey: [String: [Int]] = [:]
        for snapshotIndex in snapshot.indices where matchedCurrentBySnapshotIndex[snapshotIndex] == nil {
            guard let scope = semanticAliasScope(for: snapshot[snapshotIndex]),
                  currentIndicesByScope[scope] != nil else { continue }
            if let key = semanticAliasKey(for: snapshot[snapshotIndex]) {
                unmatchedSnapshotIndicesBySemanticKey[key, default: []].append(snapshotIndex)
            }
        }
        for (key, snapshotIndices) in unmatchedSnapshotIndicesBySemanticKey {
            let currentCandidates = (currentIndicesBySemanticKey[key] ?? []).filter { currentIndex in
                guard !consumedCurrentIndices.contains(currentIndex) else { return false }
                // 混合新旧格式的分页仍不能把两个不同的规范 Item 按相同正文合并。
                return snapshotOrdering != .incrementalFragments
                    || !hasCanonicalHistoryIdentity(current[currentIndex])
                    || snapshotIndices.contains { !hasCanonicalHistoryIdentity(snapshot[$0]) }
            }
            guard snapshotIndices.count == 1, currentCandidates.count == 1,
                  let snapshotIndex = snapshotIndices.first,
                  let currentIndex = currentCandidates.first else {
                if !snapshotIndices.isEmpty, !currentCandidates.isEmpty {
                    ambiguousAliasCount += 1
                }
                continue
            }
            matchedCurrentBySnapshotIndex[snapshotIndex] = currentIndex
            consumedCurrentIndices.insert(currentIndex)
        }

        // 老 Claude bridge 或 bridge 重启后的 JSONL 历史可能不给 client_message_id。
        // 未确认回显沿用旧兼容逻辑；已确认消息只允许带本地 client ID 的 user 气泡
        // 与唯一、近时间、且缺 client ID 的历史合并，避免误吞用户刻意发送的重复内容。
        var echoIndices: [ConversationMessage.Role: [Int]] = [:]
        if matchedCurrentBySnapshotIndex.count < snapshot.count {
            for index in current.indices where !consumedCurrentIndices.contains(index) {
                let local = current[index]
                guard local.userDelivery != .desktopQueued else { continue }
                if local.sendStatus != .confirmed || (local.role == .user && local.clientMessageID != nil) {
                    echoIndices[local.role, default: []].append(index)
                }
            }
        }
        for snapshotIndex in snapshot.indices where matchedCurrentBySnapshotIndex[snapshotIndex] == nil {
            let history = snapshot[snapshotIndex]
            guard let echoes = echoIndices[history.role] else { continue }
            let candidates = echoes.filter { index in
                guard !consumedCurrentIndices.contains(index) else { return false }
                let local = current[index]
                // 双方均有发送标识时，仅允许协议身份匹配。正文不能代替不同的
                // client ID，也不能裁决一个 client ID 在多个回合中的归属。
                if local.clientMessageID != nil,
                   history.clientMessageID != nil || local.turnID?.isEmpty == false {
                    return false
                }
                let isUnconfirmedLocalEcho = local.sendStatus != .confirmed
                let isConfirmedLegacyClaudeEcho = local.sendStatus == .confirmed
                    && local.role == .user
                    && local.clientMessageID != nil
                    && history.clientMessageID == nil
                return (isUnconfirmedLocalEcho || isConfirmedLegacyClaudeEcho)
                    && abs(local.createdAt.timeIntervalSince(history.createdAt)) <= 10 * 60
                    && local.content == history.content
            }
            guard candidates.count == 1, let currentIndex = candidates.first else {
                continue
            }
            matchedCurrentBySnapshotIndex[snapshotIndex] = currentIndex
            consumedCurrentIndices.insert(currentIndex)
        }

        let snapshotIndexByCurrentIndex = Dictionary(uniqueKeysWithValues: matchedCurrentBySnapshotIndex.map { ($0.value, $0.key) })
        var nodes: [Node] = []
        var nodeIndexByCurrentIndex: [Int: Int] = [:]
        var nodeIndexBySnapshotIndex: [Int: Int] = [:]
        var stableIDAliases: [MessageID: UUID] = [:]

        for currentIndex in current.indices {
            let existing = current[currentIndex]
            if let snapshotIndex = snapshotIndexByCurrentIndex[currentIndex] {
                let authoritative = mergedMessage(
                    snapshot: snapshot[snapshotIndex], existing: existing, resumesStreamingItems: resumesStreamingItems
                )
                let nodeIndex = nodes.count
                nodes.append(Node(message: authoritative, currentIndex: currentIndex, snapshotIndex: snapshotIndex))
                nodeIndexByCurrentIndex[currentIndex] = nodeIndex
                nodeIndexBySnapshotIndex[snapshotIndex] = nodeIndex
                if let stableID = existing.stableID {
                    stableIDAliases[stableID] = authoritative.id
                }
                if let stableID = authoritative.stableID {
                    stableIDAliases[stableID] = authoritative.id
                }
                continue
            }
            if shouldPruneProjectedProcess(existing, authoritativeCompletedTurnItems: authoritativeCompletedTurnItems) {
                continue
            }
            let nodeIndex = nodes.count
            nodes.append(Node(message: existing, currentIndex: currentIndex, snapshotIndex: nil))
            nodeIndexByCurrentIndex[currentIndex] = nodeIndex
        }

        for snapshotIndex in snapshot.indices where nodeIndexBySnapshotIndex[snapshotIndex] == nil {
            let nodeIndex = nodes.count
            let message = snapshot[snapshotIndex]
            nodes.append(Node(message: message, currentIndex: nil, snapshotIndex: snapshotIndex))
            nodeIndexBySnapshotIndex[snapshotIndex] = nodeIndex
            if let stableID = message.stableID {
                stableIDAliases[stableID] = message.id
            }
        }
        guard nodes.count > 1 else {
            return RebaseResult(
                messages: nodes.map(\.message),
                stableIDAliases: stableIDAliases,
                ambiguousAliasCount: ambiguousAliasCount,
                hadOrderingCycle: false
            )
        }

        // Item 补齐只细化已有 Turn。沿用首屏已经建立的 Turn 顺序，不能让旧 Turn
        // 的估算时间或晚到页面把新消息挤到中间。虚拟边界以线性数量的边约束整组 Item。
        var knownTurnOrder: [TurnID] = []
        var knownTurns = Set<TurnID>()
        if snapshotOrdering == .incrementalFragments {
            for index in current.indices {
                guard let nodeIndex = nodeIndexByCurrentIndex[index] else { continue }
                if let turnID = nodes[nodeIndex].message.turnID, !turnID.isEmpty, knownTurns.insert(turnID).inserted {
                    knownTurnOrder.append(turnID)
                }
            }
        }
        let boundaryCount = max(0, knownTurnOrder.count - 1)
        var outgoing = Array(repeating: Set<Int>(), count: nodes.count + boundaryCount)
        var indegree = Array(repeating: 0, count: outgoing.count)
        func addEdge(_ from: Int, _ to: Int) {
            guard from != to, outgoing[from].insert(to).inserted else { return }
            indegree[to] += 1
        }

        let keptCurrentNodeIndices = current.indices.compactMap { nodeIndexByCurrentIndex[$0] }
        for pair in zip(keptCurrentNodeIndices, keptCurrentNodeIndices.dropFirst()) {
            let left = nodes[pair.0]
            let right = nodes[pair.1]
            // 两端都来自 snapshot 时由服务端顺序裁决；只保留含本地专属 Item 的首次出现约束。
            if (left.snapshotIndex == nil || right.snapshotIndex == nil),
               !currentAdjacencyHasCanonicalReplacement(left: left, right: right, ordering: snapshotOrdering),
               !currentAdjacencyConflictsWithInjectedUser(left: left, right: right) {
                addEdge(pair.0, pair.1)
            }
        }
        let snapshotNodeIndices = snapshot.indices.compactMap { nodeIndexBySnapshotIndex[$0] }
        for pair in zip(snapshotNodeIndices, snapshotNodeIndices.dropFirst()) {
            if snapshotOrdering == .authoritative
                || nodes[pair.0].message.turnID == nodes[pair.1].message.turnID {
                addEdge(pair.0, pair.1)
            }
        }

        if let pageAnchors, let first = snapshotNodeIndices.first, let last = snapshotNodeIndices.last {
            // 重叠页已有共享节点。排他游标返回的独立页则接到旧窗口末尾和新窗口开头。
            let turns = Set(snapshot.compactMap(\.turnID))
            if turns.isDisjoint(with: pageAnchors.olderTurns),
               let left = keptCurrentNodeIndices.last(where: { index in
                   nodes[index].message.turnID.map(pageAnchors.olderTurns.contains) == true
               }) {
                addEdge(left, first)
            }
            if turns.isDisjoint(with: pageAnchors.newerTurns),
               let right = keptCurrentNodeIndices.first(where: { index in
                   nodes[index].message.turnID.map(pageAnchors.newerTurns.contains) == true
               }) {
                addEdge(last, right)
            }
        }

        if snapshotOrdering == .incrementalFragments {
            let nodeIndicesByTurn = Dictionary(grouping: nodes.indices) { nodes[$0].message.turnID }
            for (index, pair) in zip(knownTurnOrder, knownTurnOrder.dropFirst()).enumerated() {
                let boundary = nodes.count + index
                for nodeIndex in nodeIndicesByTurn[pair.0] ?? [] { addEdge(nodeIndex, boundary) }
                for nodeIndex in nodeIndicesByTurn[pair.1] ?? [] { addEdge(boundary, nodeIndex) }
            }
            var canonicalNodeIndicesByTurn: [TurnID: [Int]] = [:]
            for nodeIndex in nodes.indices {
                guard let turnID = nodes[nodeIndex].message.turnID,
                      nodes[nodeIndex].message.timelineOrdinal != nil else {
                    continue
                }
                canonicalNodeIndicesByTurn[turnID, default: []].append(nodeIndex)
            }
            for nodeIndices in canonicalNodeIndicesByTurn.values {
                let ordered = nodeIndices.sorted { leftIndex, rightIndex in
                    let leftOrdinal = nodes[leftIndex].message.timelineOrdinal ?? .max
                    let rightOrdinal = nodes[rightIndex].message.timelineOrdinal ?? .max
                    return leftOrdinal == rightOrdinal
                        ? leftIndex < rightIndex
                        : leftOrdinal < rightOrdinal
                }
                for pair in zip(ordered, ordered.dropFirst()) {
                    // 同一 Turn 的完整 Item 序号是权威顺序。用图约束表达，避免把同 Turn
                    // 序号与跨 Turn 时间混进一个非传递的 sort 比较器。
                    addEdge(pair.0, pair.1)
                }
            }
        }

        var ready = indegree.indices.filter { indegree[$0] == 0 }
        var orderedNodeIndices: [Int] = []
        orderedNodeIndices.reserveCapacity(nodes.count)
        while !ready.isEmpty {
            ready.sort {
                // 虚拟边界没有展示内容，就绪后立即释放下一组 Turn。
                if $0 >= nodes.count || $1 >= nodes.count {
                    return $0 >= nodes.count && $1 < nodes.count
                }
                return isNode(
                    nodes[$0],
                    orderedBefore: nodes[$1],
                    snapshotOrdering: snapshotOrdering
                )
            }
            let nodeIndex = ready.removeFirst()
            if nodeIndex < nodes.count { orderedNodeIndices.append(nodeIndex) }
            for next in outgoing[nodeIndex] {
                indegree[next] -= 1
                if indegree[next] == 0 {
                    ready.append(next)
                }
            }
        }

        let hadOrderingCycle = orderedNodeIndices.count != nodes.count
        if hadOrderingCycle {
            // 快照顺序与本地首次槽位发生冲突时，时间排序无法解决语义矛盾，反而会再次制造跳动。
            // 明确保留全部已展示 Item 的相对顺序，只把快照新增 Item 锚到相邻服务端 Item 附近。
            orderedNodeIndices = currentFirstFallbackOrder(
                nodes: nodes,
                currentNodeIndices: keptCurrentNodeIndices,
                snapshotNodeIndices: snapshotNodeIndices
            )
        }

        return RebaseResult(
            messages: orderedNodeIndices.map { nodes[$0].message },
            stableIDAliases: stableIDAliases,
            ambiguousAliasCount: ambiguousAliasCount,
            hadOrderingCycle: hadOrderingCycle
        )
    }

    private func currentAdjacencyHasCanonicalReplacement(left: Node, right: Node, ordering: SnapshotOrdering) -> Bool {
        guard ordering == .incrementalFragments,
              let leftTurn = left.message.turnID, !leftTurn.isEmpty,
              let rightTurn = right.message.turnID, !rightTurn.isEmpty else { return false }
        // 跨 Turn 由整组边界约束；同 Turn 的两个规范 Item 由 ordinal 链约束。
        // summary 占位合并获得 ordinal 后，旧槽位边必须让位，否则会与协议顺序成环。
        return leftTurn != rightTurn
            || (left.message.timelineOrdinal != nil && right.message.timelineOrdinal != nil)
    }

    private func currentAdjacencyConflictsWithInjectedUser(left: Node, right: Node) -> Bool {
        guard left.snapshotIndex == nil,
              right.snapshotIndex != nil,
              right.message.role == .user,
              right.message.userDelivery == .injected,
              !left.message.isTimestampFallback,
              !right.message.isTimestampFallback else {
            return false
        }
        // 省流/部分历史可能已经确认中途 steer 用户消息，却暂时缺少其后的实时回复。
        // 如果旧列表把这些回复留在用户消息前面，继续保留首次槽位会形成
        // “Agent 先回答、用户后提问”。只在双方时间都可靠时放弃这条旧相邻约束，
        // 随后的拓扑排序即可按真实发送时间把用户消息插回正确位置。
        return right.message.createdAt < left.message.createdAt
    }

    /// 首发图文的本地预览含图片占位符，历史正文与图片分开存储。
    /// 从同一发送的权威记录补齐回合后，首屏和分页都能沿用同一个协议键。
    private func reconcilingLocalUserEchoes(
        _ current: [ConversationMessage], with snapshot: [ConversationMessage]
    ) -> [ConversationMessage] {
        var localIndices: [ClientMessageID: [Int]] = [:]
        for (index, message) in current.enumerated() {
            guard message.role == .user, message.itemID == nil,
                  let clientID = message.clientMessageID, !clientID.isEmpty,
                  message.stableID == clientID else { continue }
            localIndices[clientID, default: []].append(index)
        }
        guard !localIndices.isEmpty else { return current }

        var turns: [ClientMessageID: Set<TurnID>] = [:]
        for message in snapshot where message.role == .user {
            guard let clientID = message.clientMessageID, localIndices[clientID] != nil,
                  let turnID = message.turnID, !turnID.isEmpty else { continue }
            turns[clientID, default: []].insert(turnID)
        }
        guard !turns.isEmpty else { return current }

        var existingItems: [ClientMessageID: [Int]] = [:]
        for (index, message) in current.enumerated() {
            guard message.role == .user, let clientID = message.clientMessageID,
                  turns[clientID] != nil, let turnID = message.turnID, !turnID.isEmpty else { continue }
            turns[clientID, default: []].insert(turnID)
            if message.itemID != nil {
                existingItems[clientID, default: []].append(index)
            }
        }

        var reconciled = current
        var removed = Set<Int>()
        for (clientID, indices) in localIndices {
            guard indices.count == 1, let local = indices.first,
                  let candidates = turns[clientID] else { continue }
            let turnID: TurnID
            if let bound = current[local].turnID, !bound.isEmpty {
                turnID = bound
            } else if candidates.count == 1, let uniqueTurn = candidates.first {
                turnID = uniqueTurn
            } else {
                continue
            }
            let items = (existingItems[clientID] ?? []).filter { current[$0].turnID == turnID }
            if items.isEmpty {
                if reconciled[local].turnID != turnID { reconciled[local].turnID = turnID }
            } else if items.count == 1, let item = items.first {
                // 旧时间线可能同时保存了本地与已确认的副本，保留原气泡和附件。
                reconciled[local] = mergedMessage(snapshot: current[item], existing: current[local])
                removed.insert(item)
            }
        }
        guard !removed.isEmpty else { return reconciled }
        return reconciled.indices.compactMap { removed.contains($0) ? nil : reconciled[$0] }
    }

    private func deduplicatedSnapshot(_ snapshot: [ConversationMessage]) -> [ConversationMessage] {
        var keptIndices: [Int] = []
        keptIndices.reserveCapacity(snapshot.count)
        var removed = Set<Int>()
        var keptIndexByUUID: [UUID: Int] = [:]
        var keptIndexByPrimaryKey: [String: Int] = [:]

        for index in snapshot.indices {
            let message = snapshot[index]
            let key = primaryKey(for: message)
            var duplicateIndices: [Int] = []
            if let uuidIndex = keptIndexByUUID[message.id] {
                duplicateIndices.append(uuidIndex)
            }
            if let key, let keyIndex = keptIndexByPrimaryKey[key], !duplicateIndices.contains(keyIndex) {
                duplicateIndices.append(keyIndex)
            }
            if !duplicateIndices.isEmpty {
                // 同一快照里同时出现无序号 summary 占位与带规范 timelineOrdinal 的分页项时，
                // 必须保留规范项及其所在位置，不能把 summary 锁在过程项之前并丢掉规范序号。
                guard message.timelineOrdinal != nil,
                      duplicateIndices.allSatisfy({ snapshot[$0].timelineOrdinal == nil }) else {
                    continue
                }
                for duplicateIndex in duplicateIndices {
                    let previous = snapshot[duplicateIndex]
                    removed.insert(duplicateIndex)
                    if keptIndexByUUID[previous.id] == duplicateIndex {
                        keptIndexByUUID.removeValue(forKey: previous.id)
                    }
                    if let previousKey = primaryKey(for: previous),
                       keptIndexByPrimaryKey[previousKey] == duplicateIndex {
                        keptIndexByPrimaryKey.removeValue(forKey: previousKey)
                    }
                }
            }
            keptIndices.append(index)
            keptIndexByUUID[message.id] = index
            if let key {
                keptIndexByPrimaryKey[key] = index
            }
        }
        return keptIndices.compactMap { removed.contains($0) ? nil : snapshot[$0] }
    }

    private func mergedMessage(
        snapshot: ConversationMessage, existing: ConversationMessage, resumesStreamingItems: Bool = false
    ) -> ConversationMessage {
        let shouldUseExistingTime = snapshot.isTimestampFallback && !existing.isTimestampFallback
        let snapshotIsOlder = isSnapshotOlder(snapshot, than: existing, resumesStreamingItems: resumesStreamingItems)
        return ConversationMessage(
            id: existing.id,
            stableID: snapshot.stableID ?? existing.stableID,
            clientMessageID: snapshot.clientMessageID ?? existing.clientMessageID,
            turnID: snapshot.turnID ?? existing.turnID,
            itemID: snapshot.itemID ?? existing.itemID,
            role: snapshotIsOlder ? existing.role : snapshot.role,
            kind: snapshotIsOlder ? existing.kind : snapshot.kind,
            content: snapshotIsOlder ? existing.content : snapshot.content,
            createdAt: (snapshotIsOlder || shouldUseExistingTime) ? existing.createdAt : snapshot.createdAt,
            updatedAt: latest(snapshot.updatedAt, existing.updatedAt),
            sendStatus: snapshotIsOlder
                ? existing.sendStatus
                : mostAdvancedSendStatus(snapshot.sendStatus, existing.sendStatus),
            revision: latestRevision(snapshot.revision, existing.revision),
            turnPayload: snapshotIsOlder ? (existing.turnPayload ?? snapshot.turnPayload) : (snapshot.turnPayload ?? existing.turnPayload),
            activityPayload: snapshotIsOlder ? (existing.activityPayload ?? snapshot.activityPayload) : (snapshot.activityPayload ?? existing.activityPayload),
            timelineOrdinal: snapshotIsOlder ? (existing.timelineOrdinal ?? snapshot.timelineOrdinal) : (snapshot.timelineOrdinal ?? existing.timelineOrdinal),
            turnLifecycle: mostAdvancedLifecycle(snapshot.turnLifecycle, existing.turnLifecycle),
            userDelivery: snapshotIsOlder ? (existing.userDelivery ?? snapshot.userDelivery) : (snapshot.userDelivery ?? existing.userDelivery),
            isTimestampFallback: shouldUseExistingTime ? false : snapshot.isTimestampFallback
        )
    }

    private func isSnapshotOlder(
        _ snapshot: ConversationMessage, than existing: ConversationMessage, resumesStreamingItems: Bool
    ) -> Bool {
        // 手机的「已送达」时间可能晚于服务器记录时间。已经匹配的本地占位
        // 以首次权威 user item 为准，才能取得确认状态和回合身份。
        if snapshot.role == .user, snapshot.sendStatus == .confirmed, snapshot.itemID != nil,
           existing.role == .user, existing.itemID == nil, existing.sendStatus == .sent,
           let clientID = existing.clientMessageID, existing.stableID == clientID, snapshot.clientMessageID == clientID {
            return false
        }
        // 同一个 Item 一旦由实时事件进入终态，历史读取不能用较晚的 snapshotReadAt
        // 把它重新写回 running。部分 activity 没有 turnLifecycle，因此同时检查 payload 状态。
        let existingIsTerminal = existing.turnLifecycle?.isTerminal == true
            || isTerminalActivity(existing.activityPayload)
        let snapshotIsTerminal = snapshot.turnLifecycle?.isTerminal == true
            || isTerminalActivity(snapshot.activityPayload)
        if existingIsTerminal, !snapshotIsTerminal {
            return true
        }
        // 离开页面时只收到 item/started，重开后的历史可能是唯一带回完成结果的来源。
        // 本地事件序号不能挡住同一过程项的终态，其他快照仍按版本和时间比较。
        if !existingIsTerminal, snapshot.revision == nil,
           let turnID = existing.turnID, !turnID.isEmpty, turnID == snapshot.turnID,
           let itemID = existing.itemID, !itemID.isEmpty, itemID == snapshot.itemID {
            if existing.activityPayload?.isInProgress == true, isTerminalActivity(snapshot.activityPayload) {
                return false
            }
            // 只有恢复首屏有明确的后续回放边界。在线刷新、分页和无边界快照不能
            // 按正文相似性吞掉或重复计算仍在路上的增量。
            if resumesStreamingItems, existing.role == .assistant, snapshot.role == .assistant,
               existing.kind == snapshot.kind, existing.kind == .message || existing.kind == .commentary,
               existing.sendStatus == .sending, snapshot.sendStatus == .sending,
               snapshot.contentByteCount > existing.contentByteCount, snapshot.content.hasPrefix(existing.content) {
                return false
            }
        }
        // 历史没有本地事件 revision。已经结束的正文仍能收敛尚在 streaming 的气泡，
        // 但不能覆盖已由实时终态确认的内容与失败/取消状态。
        if !existingIsTerminal, existing.role == .assistant, snapshot.role == .assistant,
           existing.sendStatus == .sending, snapshot.sendStatus == .confirmed {
            return false
        }
        if existing.revision != nil, snapshot.revision == nil {
            return true
        }
        if let snapshotRevision = snapshot.revision, let existingRevision = existing.revision {
            return snapshotRevision < existingRevision
        }
        if existing.sendStatus == .confirmed, snapshot.sendStatus != .confirmed {
            return true
        }
        if let snapshotUpdatedAt = snapshot.updatedAt, let existingUpdatedAt = existing.updatedAt {
            return snapshotUpdatedAt < existingUpdatedAt
        }
        return false
    }

    private func isTerminalActivity(_ payload: ConversationActivityPayload?) -> Bool {
        guard let payload else { return false }
        if payload.isFailure || payload.isInterrupted {
            return true
        }
        switch payload.status?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "completed", "complete", "succeeded", "success":
            return true
        default:
            return false
        }
    }

    private func mostAdvancedSendStatus(
        _ snapshot: MessageSendStatus,
        _ existing: MessageSendStatus
    ) -> MessageSendStatus {
        func rank(_ status: MessageSendStatus) -> Int {
            switch status {
            case .local: return 0
            case .sending: return 1
            // uncertain 比 sending 多知道"可能已写出"，但仍弱于任何已经定案的结果：
            // 对账一旦得出 failed/sent/confirmed，就应该覆盖掉待确认态。
            case .uncertain: return 2
            case .failed: return 3
            case .sent: return 4
            case .confirmed: return 5
            }
        }
        return rank(snapshot) >= rank(existing) ? snapshot : existing
    }

    private func mostAdvancedLifecycle(
        _ snapshot: ConversationTurnLifecycle?,
        _ existing: ConversationTurnLifecycle?
    ) -> ConversationTurnLifecycle? {
        // 终态的具体原因属于实时事件事实。历史 enrichment 的冻结 Turn shell
        // 不能把 failed/interrupted 改写成 completed，也不能重新打开 Turn。
        if existing?.isTerminal == true { return existing }
        if snapshot?.isTerminal == true { return snapshot }
        return snapshot ?? existing
    }

    private func latest(_ lhs: Date?, _ rhs: Date?) -> Date? {
        switch (lhs, rhs) {
        case (.some(let left), .some(let right)):
            return max(left, right)
        case (.some(let value), .none), (.none, .some(let value)):
            return value
        case (.none, .none):
            return nil
        }
    }

    private func latestRevision(_ lhs: ModelRevision?, _ rhs: ModelRevision?) -> ModelRevision? {
        switch (lhs, rhs) {
        case (.some(let left), .some(let right)):
            return max(left, right)
        case (.some(let value), .none), (.none, .some(let value)):
            return value
        case (.none, .none):
            return nil
        }
    }

    private func primaryKey(for message: ConversationMessage) -> String? {
        if let clientMessageID = message.clientMessageID {
            if let turnID = message.turnID, !turnID.isEmpty {
                return "client:\(clientMessageID):turn:\(turnID)"
            }
            return "client:\(clientMessageID)"
        }
        if let itemID = message.itemID, !itemID.isEmpty {
            return "item:\(message.turnID ?? ""):\(itemID)"
        }
        if let stableID = message.stableID {
            return "stable:\(stableID)"
        }
        return nil
    }

    private func semanticAliasScope(for message: ConversationMessage) -> String? {
        guard let turnID = message.turnID, !turnID.isEmpty else { return nil }
        let semanticKind: String
        if message.role == .assistant {
            semanticKind = "assistant:\(message.kind.rawValue)"
        } else if message.role == .system {
            switch message.kind {
            case .reasoningSummary, .plan, .commandSummary, .fileChangeSummary, .context:
                semanticKind = "system:\(message.kind.rawValue)"
            case .message, .commentary, .approval, .userInput, .questionReply, .warning, .error:
                return nil
            }
        } else {
            return nil
        }
        return "\(turnID):\(semanticKind)"
    }

    private func hasCanonicalHistoryIdentity(_ message: ConversationMessage) -> Bool {
        guard message.timelineOrdinal != nil, let itemID = message.itemID, !itemID.isEmpty else { return false }
        // 旧 thread/read 可能把真实 Item ID 重编号为 item-N；即使带序号也不能视为稳定身份。
        return !itemID.hasPrefix("item-") || Int(itemID.dropFirst(5)) == nil
    }

    private func semanticAliasKey(for message: ConversationMessage) -> String? {
        guard let scope = semanticAliasScope(for: message) else { return nil }
        let normalized = normalizeSemanticText(message.content)
        guard !normalized.isEmpty else { return nil }
        return "\(scope):\(normalized)"
    }

    private func shouldPruneProjectedProcess(
        _ message: ConversationMessage,
        authoritativeCompletedTurnItems: [TurnID: Set<AgentItemID>]
    ) -> Bool {
        guard message.timelineOrdinal != nil,
              let turnID = message.turnID,
              let itemID = message.itemID,
              let authoritativeItemIDs = authoritativeCompletedTurnItems[turnID],
              !authoritativeItemIDs.contains(itemID) else {
            return false
        }
        return message.kind == .commandSummary || message.kind == .fileChangeSummary
    }

    private func isNode(
        _ lhs: Node,
        orderedBefore rhs: Node,
        snapshotOrdering: SnapshotOrdering
    ) -> Bool {
        if lhs.message.createdAt != rhs.message.createdAt {
            return lhs.message.createdAt < rhs.message.createdAt
        }
        if let leftOrdinal = lhs.message.timelineOrdinal,
           let rightOrdinal = rhs.message.timelineOrdinal,
           leftOrdinal != rightOrdinal,
           snapshotOrdering == .incrementalFragments
            || lhs.message.turnID == rhs.message.turnID {
            // enrichment 的不同批次可能共用 Turn 时间；协议序号可在不建立
            // 跨 Turn snapshot adjacency 的前提下提供稳定插入位置。
            return leftOrdinal < rightOrdinal
        }
        switch (lhs.snapshotIndex, rhs.snapshotIndex) {
        case (.some(let left), .some(let right)) where left != right:
            return left < right
        case (.some, .none):
            return true
        case (.none, .some):
            return false
        default:
            return (lhs.currentIndex ?? .max) < (rhs.currentIndex ?? .max)
        }
    }

    private func currentFirstFallbackOrder(
        nodes: [Node],
        currentNodeIndices: [Int],
        snapshotNodeIndices: [Int]
    ) -> [Int] {
        var result = currentNodeIndices
        var emitted = Set(currentNodeIndices)
        for (offset, nodeIndex) in snapshotNodeIndices.enumerated() where !emitted.contains(nodeIndex) {
            let previousSnapshotNode = snapshotNodeIndices[..<offset].last(where: emitted.contains)
            let nextSnapshotNode = snapshotNodeIndices[(offset + 1)...].first(where: emitted.contains)
            if let previousSnapshotNode,
               let anchor = result.firstIndex(of: previousSnapshotNode) {
                result.insert(nodeIndex, at: result.index(after: anchor))
            } else if let nextSnapshotNode,
                      let anchor = result.firstIndex(of: nextSnapshotNode) {
                result.insert(nodeIndex, at: anchor)
            } else {
                result.append(nodeIndex)
            }
            emitted.insert(nodeIndex)
        }
        return result
    }
}
