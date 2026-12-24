import Combine
import Foundation
import SwiftUI

/// 单张 A2UI 对话卡片的展示状态机（折叠、加载、就绪、校验降级或受限读取错误）。
enum A2UICardPresentationState: Equatable {
    case collapsed
    case loading
    case ready
    case validationFailed(A2UIValidationFailure)
    case fetchFailed(A2UIArtifactFetchFailure)
}

/// 挂在 `ConversationView` 层级的单所有者 A2UI 协调器。
///
/// 职责边界：
/// - 统一持有 `A2UIFormSessionStore`（官方 `A2UICore` 隔离运行时），单行不私持网络任务或未校验载荷；
/// - 维护有界 LRU 卡片缓存（上限 8 张），驱逐时立即取消在途请求并递增 `stateVersion` 使旧预览表失效；
/// - 作用域切换、回合吊销或内存告警时立即取消全部在途请求并丢弃迟到响应。
@MainActor
final class A2UIConversationController: ObservableObject {
    static let maxCachedCards = 8
    // 同一网关连接绑定只允许一次读取。两张卡可同时展开，读取按队列依次执行。
    static let maxConcurrentFetches = 1
    static let maxAutoExpandedPerMessage = 2

    let formStore = A2UIFormSessionStore()

    @Published private(set) var statesByScope: [A2UICardScope: A2UICardPresentationState] = [:]
    @Published private(set) var refreshingScopes: Set<A2UICardScope> = []
    @Published private(set) var refreshErrorByScope: [A2UICardScope: A2UIArtifactFetchFailure] = [:]

    private(set) var currentScope: A2UIConversationScope?
    private var lruOrder: [A2UICardScope] = []
    private var manuallyCollapsedScopes: Set<A2UICardScope> = []
    private var autoOpenedScopesByMessageID: [String: Set<A2UICardScope>] = [:]
    private var lastAutoRecoveredGrantVersionByScope: [A2UICardScope: UInt64] = [:]
    private var descriptorsByScope: [A2UICardScope: A2UIArtifactDescriptor] = [:]
    private var inFlightTasks: [A2UICardScope: (token: UUID, task: Task<Void, Never>)] = [:]
    private var pendingFetches: [QueuedFetch] = []
    private var formStoreSubscription: AnyCancellable?

    private struct QueuedFetch {
        let descriptor: A2UIArtifactDescriptor
        let cardScope: A2UICardScope
        let conversationScope: A2UIConversationScope
        let sessionStore: SessionStore
        let knownContentVersion: String?
        let allowHistoryRefresh: Bool
    }

    init() {
        formStoreSubscription = formStore.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    func cardScope(
        for descriptor: A2UIArtifactDescriptor,
        messageID: String,
        in conversationScope: A2UIConversationScope
    ) -> A2UICardScope {
        A2UICardScope(
            hostScope: conversationScope.selection.hostScope,
            sessionID: descriptor.sessionID,
            messageID: messageID,
            blockOrdinal: descriptor.anchor
        )
    }

    func state(for cardScope: A2UICardScope, in conversationScope: A2UIConversationScope) -> A2UICardPresentationState {
        guard currentScope == conversationScope else { return .collapsed }
        return statesByScope[cardScope] ?? .collapsed
    }

    func isRefreshing(_ cardScope: A2UICardScope) -> Bool {
        refreshingScopes.contains(cardScope)
    }

    func refreshError(for cardScope: A2UICardScope) -> A2UIArtifactFetchFailure? {
        refreshErrorByScope[cardScope]
    }

    /// 仅允许在当前连接授权、未在刷新且处于可重做校验失败态的可写会话中发起离线网页重做。
    func redoDestination(
        for cardScope: A2UICardScope,
        in conversationScope: A2UIConversationScope,
        sessionStore: SessionStore
    ) -> ConversationQuoteDestination? {
        guard currentScope == conversationScope,
              let descriptor = descriptorsByScope[cardScope],
              !isRefreshing(cardScope),
              case .validationFailed(let failure) = statesByScope[cardScope],
              failure.canRedoAsHTML,
              sessionStore.canDisplayA2UI(scope: conversationScope, sessionID: descriptor.sessionID),
              sessionStore.isA2UIDescriptorAuthorized(descriptor),
              conversationScope.selection.hostScope == cardScope.hostScope,
              conversationScope.selection.sessionID == cardScope.sessionID else {
            return nil
        }
        return sessionStore.quoteDestination(for: conversationScope.selection)
    }

    var cachedCardCount: Int { lruOrder.count }
    var inFlightCount: Int { inFlightTasks.count }
    var queuedFetchCount: Int { pendingFetches.count }

    /// 展开单张服务端授权卡片。
    /// - 自动展开受最新正常完成回复、用户手动折叠记录和单消息最多 2 张预算约束，且不主动触发历史重放；
    /// - 手动展开允许使用缓存，若尚未加载则允许至多一次同连接 `thread/items/list` 刷新。
    func open(
        _ descriptor: A2UIArtifactDescriptor,
        messageID: String,
        in conversationScope: A2UIConversationScope,
        sessionStore: SessionStore,
        automatic: Bool
    ) {
        guard conversationScope.isEligible,
              sessionStore.canDisplayA2UI(scope: conversationScope, sessionID: descriptor.sessionID),
              sessionStore.isA2UIDescriptorAuthorized(descriptor) else {
            return
        }
        if currentScope != conversationScope {
            reset(for: conversationScope)
        }
        let scope = cardScope(for: descriptor, messageID: messageID, in: conversationScope)
        descriptorsByScope[scope] = descriptor

        if automatic {
            guard !manuallyCollapsedScopes.contains(scope) else { return }
            let existingState = statesByScope[scope] ?? .collapsed
            guard existingState == .collapsed else { return }
            let openedForMessage = autoOpenedScopesByMessageID[messageID] ?? []
            guard !openedForMessage.contains(scope),
                  openedForMessage.count < Self.maxAutoExpandedPerMessage else {
                return
            }
            autoOpenedScopesByMessageID[messageID, default: []].insert(scope)
        } else {
            manuallyCollapsedScopes.remove(scope)
            if formStore.runtime(for: scope) != nil {
                touchLRU(scope)
                refreshErrorByScope.removeValue(forKey: scope)
                statesByScope[scope] = .ready
                return
            }
        }

        enqueueFetch(
            descriptor: descriptor,
            cardScope: scope,
            conversationScope: conversationScope,
            sessionStore: sessionStore,
            knownContentVersion: nil,
            // 允许在 15m 授权过期/404 grantNotFound 时在当前连接做至多一次受控 `thread/items/list` 刷新；
            // 401/403/413/429/file_not_found 仍严格 0 次历史重放。
            allowHistoryRefresh: true
        )
    }

    /// 当 `thread/turns/list` 等通道在卡片进入 `.fetchFailed(.unauthorized)` 后送达新授权时，
    /// 即使 `A2UIArtifactDescriptor` 元数据未变，也自动触发一次受控恢复（每代授权至多一次，绝不循环）。
    func recoverUnauthorizedCards(
        from refresh: A2UIGrantRefreshEvent,
        in conversationScope: A2UIConversationScope,
        sessionStore: SessionStore
    ) {
        guard currentScope == conversationScope,
              conversationScope.isEligible else {
            return
        }
        for (cardScope, state) in statesByScope {
            guard state == .fetchFailed(.unauthorized),
                  !manuallyCollapsedScopes.contains(cardScope),
                  inFlightTasks[cardScope] == nil,
                  !pendingFetches.contains(where: { $0.cardScope == cardScope }),
                  lastAutoRecoveredGrantVersionByScope[cardScope] != refresh.version,
                  let descriptor = descriptorsByScope[cardScope],
                  let refreshedBlocks = refresh.blockIDsByItemKey[descriptor.itemKey],
                  refreshedBlocks.contains(descriptor.blockID),
                  sessionStore.canDisplayA2UI(scope: conversationScope, sessionID: descriptor.sessionID),
                  sessionStore.isA2UIDescriptorAuthorized(descriptor) else {
                continue
            }
            lastAutoRecoveredGrantVersionByScope[cardScope] = refresh.version
            enqueueFetch(
                descriptor: descriptor,
                cardScope: cardScope,
                conversationScope: conversationScope,
                sessionStore: sessionStore,
                knownContentVersion: nil,
                // 新授权刚由本连接送达，直接复用新 artifactId 读取，不再触发额外 history RPC 以彻底杜绝循环。
                allowHistoryRefresh: false
            )
        }
    }

    /// 手动刷新单张卡片：携带当前 `knownContentVersion` 支持服务端 `204 No Content` 零开销保留本地编辑，
    /// 并允许在授权过期时尝试至多一次同连接 `thread/items/list` 刷新。
    func refresh(
        _ descriptor: A2UIArtifactDescriptor,
        messageID: String,
        in conversationScope: A2UIConversationScope,
        sessionStore: SessionStore
    ) {
        guard conversationScope.isEligible,
              sessionStore.canDisplayA2UI(scope: conversationScope, sessionID: descriptor.sessionID),
              sessionStore.isA2UIDescriptorAuthorized(descriptor) else {
            return
        }
        if currentScope != conversationScope {
            reset(for: conversationScope)
        }
        let scope = cardScope(for: descriptor, messageID: messageID, in: conversationScope)
        descriptorsByScope[scope] = descriptor
        manuallyCollapsedScopes.remove(scope)
        refreshErrorByScope.removeValue(forKey: scope)

        let knownVersion = formStore.runtime(for: scope)?.contentVersion
        enqueueFetch(
            descriptor: descriptor,
            cardScope: scope,
            conversationScope: conversationScope,
            sessionStore: sessionStore,
            knownContentVersion: knownVersion,
            allowHistoryRefresh: true
        )
    }

    func collapse(_ scope: A2UICardScope) {
        cancelFetch(for: scope)
        manuallyCollapsedScopes.insert(scope)
        refreshErrorByScope.removeValue(forKey: scope)
        lastAutoRecoveredGrantVersionByScope.removeValue(forKey: scope)
        statesByScope[scope] = .collapsed
        drainFetchQueue()
    }

    /// 网关吊销失败/中断回合的 A2UI 授权时，立即取消该回合在途读取并驱逐已加载运行时（使旧预览表失效）。
    func revokeTurn(sessionID: SessionID, turnID: TurnID) {
        let affectedScopes = descriptorsByScope.compactMap { scope, descriptor in
            (descriptor.sessionID == sessionID && descriptor.item.turnID == turnID) ? scope : nil
        }
        for scope in affectedScopes {
            revokeCardScope(scope)
        }
        drainFetchQueue()
    }

    /// 按 `SessionStore` 当前授权表全量裁剪：覆盖连接断开（`.cleared`）及同一轮事件循环内合并的多次 `.revokedTurn`。
    func pruneUnauthorized(using sessionStore: SessionStore) {
        let trackedScopes = Set(descriptorsByScope.keys)
            .union(statesByScope.keys)
            .union(inFlightTasks.keys)
            .union(formStore.statesByScope.keys)
            .union(pendingFetches.map(\.cardScope))

        for scope in trackedScopes {
            guard let descriptor = descriptorsByScope[scope],
                  sessionStore.isA2UIDescriptorAuthorized(descriptor) else {
                revokeCardScope(scope)
                continue
            }
        }
        drainFetchQueue()
    }

    private func revokeCardScope(_ scope: A2UICardScope) {
        cancelFetch(for: scope)
        formStore.evict(scope: scope)
        lruOrder.removeAll { $0 == scope }
        statesByScope.removeValue(forKey: scope)
        refreshErrorByScope.removeValue(forKey: scope)
        descriptorsByScope.removeValue(forKey: scope)
        manuallyCollapsedScopes.remove(scope)
        lastAutoRecoveredGrantVersionByScope.removeValue(forKey: scope)
        if var opened = autoOpenedScopesByMessageID[scope.messageID] {
            opened.remove(scope)
            if opened.isEmpty {
                autoOpenedScopesByMessageID.removeValue(forKey: scope.messageID)
            } else {
                autoOpenedScopesByMessageID[scope.messageID] = opened
            }
        }
    }

    /// 会话、主机、连接或凭据代次变化时全量重置，取消所有在途读取并失效所有已打开预览快照。
    func reset(for nextScope: A2UIConversationScope?) {
        for entry in inFlightTasks.values {
            entry.task.cancel()
        }
        inFlightTasks.removeAll()
        pendingFetches.removeAll()
        refreshingScopes.removeAll()
        refreshErrorByScope.removeAll()
        for scope in Array(formStore.statesByScope.keys) {
            formStore.evict(scope: scope)
        }
        lruOrder.removeAll()
        statesByScope.removeAll()
        manuallyCollapsedScopes.removeAll()
        autoOpenedScopesByMessageID.removeAll()
        lastAutoRecoveredGrantVersionByScope.removeAll()
        descriptorsByScope.removeAll()
        currentScope = nextScope
    }

    /// 内存告警时优先释放已折叠卡片；若缓存仍偏大则收缩到最近使用的 2 张以内。
    func releaseMemory() {
        let collapsedScopes = lruOrder.filter { statesByScope[$0] == .collapsed }
        for scope in collapsedScopes {
            evictCard(scope)
        }
        while lruOrder.count > 2 {
            evictCard(lruOrder[0])
        }
    }

    private func enqueueFetch(
        descriptor: A2UIArtifactDescriptor,
        cardScope: A2UICardScope,
        conversationScope: A2UIConversationScope,
        sessionStore: SessionStore,
        knownContentVersion: String?,
        allowHistoryRefresh: Bool
    ) {
        cancelFetch(for: cardScope)
        if statesByScope[cardScope] == .ready, formStore.runtime(for: cardScope) != nil {
            refreshingScopes.insert(cardScope)
        } else {
            statesByScope[cardScope] = .loading
        }

        let item = QueuedFetch(
            descriptor: descriptor,
            cardScope: cardScope,
            conversationScope: conversationScope,
            sessionStore: sessionStore,
            knownContentVersion: knownContentVersion,
            allowHistoryRefresh: allowHistoryRefresh
        )
        if inFlightTasks.count < Self.maxConcurrentFetches {
            startFetch(item)
        } else {
            pendingFetches.append(item)
        }
    }

    private func startFetch(_ item: QueuedFetch) {
        let token = UUID()
        let scope = item.cardScope
        let expectedScope = item.conversationScope
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.inFlightTasks[scope]?.token == token {
                    self.inFlightTasks.removeValue(forKey: scope)
                    self.refreshingScopes.remove(scope)
                }
                self.drainFetchQueue()
            }

            do {
                let result = try await item.sessionStore.readA2UIArtifact(
                    item.descriptor,
                    scope: expectedScope,
                    knownContentVersion: item.knownContentVersion,
                    allowHistoryRefresh: item.allowHistoryRefresh
                )
                guard !Task.isCancelled,
                      self.inFlightTasks[scope]?.token == token,
                      self.currentScope == expectedScope,
                      item.sessionStore.canDisplayA2UI(scope: expectedScope, sessionID: item.descriptor.sessionID),
                      item.sessionStore.isA2UIDescriptorAuthorized(item.descriptor) else {
                    return
                }
                self.handleFetchSuccess(result, for: scope)
            } catch is CancellationError {
                return
            } catch let failure as A2UIArtifactFetchFailure {
                guard !Task.isCancelled,
                      self.inFlightTasks[scope]?.token == token,
                      self.currentScope == expectedScope else {
                    return
                }
                self.handleFetchFailure(failure, for: scope)
            } catch {
                guard !Task.isCancelled,
                      self.inFlightTasks[scope]?.token == token,
                      self.currentScope == expectedScope else {
                    return
                }
                self.handleFetchFailure(.unavailable, for: scope)
            }
        }
        inFlightTasks[scope] = (token, task)
    }

    private func handleFetchSuccess(_ result: A2UIArtifactFetchResult, for scope: A2UICardScope) {
        refreshErrorByScope.removeValue(forKey: scope)
        switch result {
        case .unchanged:
            // `204 No Content`：文件内容未变，保持现有官方运行时与用户未提交编辑原封不动。
            if formStore.runtime(for: scope) != nil {
                touchLRU(scope)
                statesByScope[scope] = .ready
            } else {
                statesByScope[scope] = .fetchFailed(.unavailable)
            }

        case .loaded(let data, _):
            let loadState = formStore.load(data: data, for: scope)
            touchLRU(scope)
            switch loadState {
            case .ready:
                statesByScope[scope] = .ready
            case .failed(let validationFailure):
                statesByScope[scope] = .validationFailed(validationFailure)
            }
        }
    }

    private func handleFetchFailure(_ failure: A2UIArtifactFetchFailure, for scope: A2UICardScope) {
        // 已就绪卡片在刷新遇到 429 限流时保留用户当前编辑，仅提示稍后手动重试；
        // 其余失败（未授权、文件缺失、超大、损坏等）或首次加载失败进入对应的独立错误态。
        if case .busy = failure, formStore.runtime(for: scope) != nil, statesByScope[scope] == .ready {
            refreshErrorByScope[scope] = failure
            return
        }
        if failure == .unauthorized || failure == .fileNotFound || failure == .tooLarge || failure == .corrupted {
            formStore.evict(scope: scope)
            lruOrder.removeAll { $0 == scope }
        }
        refreshErrorByScope.removeValue(forKey: scope)
        statesByScope[scope] = .fetchFailed(failure)
    }

    private func cancelFetch(for scope: A2UICardScope) {
        if let active = inFlightTasks.removeValue(forKey: scope) {
            active.task.cancel()
        }
        pendingFetches.removeAll { $0.cardScope == scope }
        refreshingScopes.remove(scope)
    }

    private func drainFetchQueue() {
        while inFlightTasks.count < Self.maxConcurrentFetches, !pendingFetches.isEmpty {
            let next = pendingFetches.removeFirst()
            guard currentScope == next.conversationScope,
                  next.sessionStore.canDisplayA2UI(scope: next.conversationScope, sessionID: next.descriptor.sessionID),
                  next.sessionStore.isA2UIDescriptorAuthorized(next.descriptor) else {
                if statesByScope[next.cardScope] == .loading {
                    statesByScope[next.cardScope] = .collapsed
                }
                refreshingScopes.remove(next.cardScope)
                continue
            }
            startFetch(next)
        }
    }

    private func touchLRU(_ scope: A2UICardScope) {
        lruOrder.removeAll { $0 == scope }
        lruOrder.append(scope)
        while lruOrder.count > Self.maxCachedCards {
            let oldest = lruOrder[0]
            evictCard(oldest)
        }
    }

    private func evictCard(_ scope: A2UICardScope) {
        cancelFetch(for: scope)
        lruOrder.removeAll { $0 == scope }
        formStore.evict(scope: scope)
        refreshErrorByScope.removeValue(forKey: scope)
        lastAutoRecoveredGrantVersionByScope.removeValue(forKey: scope)
        statesByScope[scope] = .collapsed
    }
}

struct ConversationA2UIContext {
    let scope: A2UIConversationScope
    let descriptorsByItem: [A2UIArtifactItemKey: [A2UIArtifactDescriptor]]
    let controller: A2UIConversationController

    func descriptors(for sessionID: SessionID?, turnID: TurnID?, itemID: String?) -> [A2UIArtifactDescriptor] {
        guard scope.isEligible,
              let sessionID, !sessionID.isEmpty,
              let turnID, !turnID.isEmpty,
              let itemID, !itemID.isEmpty else {
            return []
        }
        return descriptorsByItem[A2UIArtifactItemKey(sessionID: sessionID, turnID: turnID, itemID: itemID)] ?? []
    }
}

extension EnvironmentValues {
    @Entry var conversationA2UIContext: ConversationA2UIContext? = nil
}
