import Foundation

/// 每个等待者独立退出。直接 await task.value（包括在任务组里竞争超时）仍会等不响应取消的旧请求。
@MainActor
final class SessionLibrarySignal {
    private var listeners: [UUID: AsyncStream<Void>.Continuation] = [:]
    private(set) var fired = false

    func fire() {
        fired = true
        for listener in listeners.values { listener.finish() }
        listeners.removeAll()
    }

    func wait(until deadline: ContinuousClock.Instant? = nil) async {
        guard !fired, !Task.isCancelled else { return }
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        listeners[id] = continuation
        let timer = deadline.map { deadline in
            Task {
                try await Task.sleep(until: deadline, clock: .continuous)
                continuation.finish()
            }
        }
        defer {
            timer?.cancel()
            listeners[id] = nil
        }
        for await _ in stream {}
    }
}

struct SessionLibraryPull {
    let id = UUID()
    let hostScope: HostScope
    let generation: SessionListGeneration
    let workspaceID: String?
    let runtime: String?
    let deadline: ContinuousClock.Instant

    @MainActor
    func isCurrent(in store: SessionStore) -> Bool {
        store.appStore.activeHostScope == hostScope && store.sessionListGeneration == generation
            && !store.isNetworkUnavailable
    }
}

extension SessionStore {
    var isWaitingForLibraryPull: Bool {
        libraryPullWaiters.values.contains { $0.isCurrent(in: self) }
    }

    var currentLibraryPullTimeout: SessionLibraryPull? {
        guard let pull = timedOutLibraryPull, pull.isCurrent(in: self) else { return nil }
        return pull
    }

    /// 手动刷新直接把正在浏览的目录提到权威遍历首位，避免先排队等另一轮主渠道快刷。
    func refreshVisibleSessionLibrary(workspaceID: String?, runtime: String?) async {
        let pull = SessionLibraryPull(
            hostScope: appStore.activeHostScope, generation: sessionListGeneration,
            workspaceID: workspaceID, runtime: runtime,
            deadline: .now.advanced(by: libraryPullBudget)
        )
        let retry = currentLibraryPullTimeout != nil
        if timedOutLibraryPull != nil { timedOutLibraryPull = nil }
        libraryPullWaiters[pull.id] = pull
        defer { libraryPullWaiters[pull.id] = nil }

        // 超时前重复下拉仍共享遍历。明确重试时不能再等同一个卡住的首屏。
        if retry, let job = sessionLibraryIndexRefreshJob, job.pullTarget != nil, !job.firstPage.fired {
            retireStalledLibraryRefresh(id: job.id)
        }
        await refreshSessionLibraryIndex(authoritative: true, pull: pull)
    }

    private func waitForLibraryRefresh(_ job: SessionLibraryIndexRefreshJob, pull: SessionLibraryPull?) async {
        guard let pull else {
            await job.finished.wait()
            return
        }
        await job.firstPage.wait(until: pull.deadline)
        // 旧任务被取消也会唤醒等待者，只有当前遍历的前台预算耗尽才显示重试。
        guard !Task.isCancelled, pull.isCurrent(in: self), sessionLibraryIndexRefreshJob?.id == job.id,
              !job.firstPage.fired, .now >= pull.deadline else { return }
        timedOutLibraryPull = pull
    }

    func receivedLibraryFirstPage(_ signal: SessionLibrarySignal) {
        guard sessionLibraryIndexRefreshJob?.firstPage === signal else { return }
        if timedOutLibraryPull != nil { timedOutLibraryPull = nil }
        signal.fire()
    }

    func refreshSessionLibraryIndex(
        authoritative: Bool = false, onlyRuntime: String? = nil, pull: SessionLibraryPull? = nil
    ) async {
        let hostScope = appStore.activeHostScope
        let generation = sessionListGeneration
        while isCurrentSessionListRequest(generation), appStore.activeHostScope == hostScope, !isNetworkUnavailable {
            if let existing = sessionLibraryIndexRefreshJob {
                guard existing.hostScope == hostScope, existing.generation == generation else {
                    cancelSessionLibraryRefresh()
                    continue
                }
                if existing.onlyRuntime == onlyRuntime && (!authoritative || existing.authoritative) {
                    // 切换筛选后，原视图的首屏信号不能代表新视图已经刷新。
                    if let pull, existing.pullTarget?.workspaceID != pull.workspaceID
                        || existing.pullTarget?.runtime != pull.runtime {
                        cancelSessionLibraryRefresh()
                        continue
                    }
                    await waitForLibraryRefresh(existing, pull: pull)
                    return
                }
                // 给短暂的普通刷新一次收尾机会。超过预算只退役这一轮，不关闭共享的对话连接。
                if authoritative && !existing.authoritative {
                    let deadline = ContinuousClock.now.advanced(by: libraryUpgradeBudget)
                    await existing.finished.wait(until: min(pull?.deadline ?? deadline, deadline))
                    guard !Task.isCancelled else { return }
                    retireStalledLibraryRefresh(id: existing.id)
                } else {
                    await existing.finished.wait(until: pull?.deadline)
                    if let pull, .now >= pull.deadline { return }
                }
                continue
            }

            let id = UUID()
            let firstPage = SessionLibrarySignal()
            let finished = SessionLibrarySignal()
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.finishSessionLibraryRefresh(id: id) }
                guard self.isCurrentSessionListRequest(generation) else { return }
                await self.performSessionLibraryIndexRefresh(
                    jobID: id, onlyRuntime: onlyRuntime, authoritative: authoritative,
                    hostScope: hostScope, pull: pull, firstPage: firstPage
                )
            }
            let budget = libraryTraversalBudget
            let watchdog = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: budget) } catch { return }
                guard let self, self.sessionLibraryIndexRefreshJob?.id == id else { return }
                self.cancelSessionLibraryRefresh()
                self.retireStalledLibraryPages()
            }
            let job = SessionLibraryIndexRefreshJob(
                id: id, hostScope: hostScope, generation: generation, authoritative: authoritative,
                onlyRuntime: onlyRuntime, task: task, pullTarget: pull,
                pages: PendingSessionLibraryPages(), firstPage: firstPage, finished: finished, watchdog: watchdog
            )
            sessionLibraryIndexRefreshJob = job
            await waitForLibraryRefresh(job, pull: pull)
            return
        }
    }

    /// 目录连续超时并不能证明全局访问也失效。手动刷新时仅为待核实的预览保留一次全局首屏。
    func globalPreviewChecks(afterTimeouts runtimes: Set<String>) -> Set<String> {
        guard !runtimes.isEmpty else { return [] }
        return Set(cachedPreviewSessionIDs.compactMap { id in
            guard let row = sessionsByID[id] else { return nil }
            let runtime = Self.normalizedRuntimeProvider(row.runtimeProvider ?? row.source)
            return runtimes.contains(runtime) ? runtime : nil
        })
    }

    func settleLibraryRuntimes(_ runtimes: Set<String>) {
        guard !sessionLibraryPendingRuntimes.isDisjoint(with: runtimes) else { return }
        // 只有缓存条消费通道进度，常规轮询无需为每个响应发布整棵工作台。
        if !cachedPreviewSessionIDs.isEmpty { objectWillChange.send() }
        sessionLibraryPendingRuntimes.subtract(runtimes)
    }

    // 首屏请求独立于遍历任务。升级或重试时同步移除旧任务发起的请求，避免新遍历继续等它。
    private func retireStalledLibraryRefresh(id: UUID) {
        guard sessionLibraryIndexRefreshJob?.id == id else { return }
        cancelSessionLibraryRefresh()
        retireStalledLibraryPages(owner: id)
    }

    // watchdog 还需清理之前轮次遗留的索引请求。前台页面发起的共享请求不在清理范围。
    private func retireStalledLibraryPages(owner: UUID? = nil) {
        for (key, page) in sessionListFirstPageInFlightByKey {
            guard let libraryOwner = page.libraryOwner, owner == nil || libraryOwner == owner else { continue }
            page.task.cancel()
            retireSessionListFirstPageInFlight(key: key, id: page.id)
        }
    }

    func cancelSessionLibraryRefresh() {
        guard let job = sessionLibraryIndexRefreshJob else { return }
        job.task.cancel()
        finishSessionLibraryRefresh(id: job.id)
    }

    /// 正常轮询仍整批发布。退役时同步收下已返回的目录页，不等不响应取消的底层请求退出。
    private func finishSessionLibraryRefresh(id: UUID) {
        guard let job = sessionLibraryIndexRefreshJob, job.id == id else { return }
        defer { sessionLibraryIndexRefreshJob = nil }
        guard job.pages.hasDirectoryEntries, appStore.activeHostScope == job.hostScope,
              sessionListGeneration == job.generation, !appStore.requiresRePairing,
              !appStore.isCredentialMemorySuspended, connectionTermination == nil else { return }
        commitOrDeferSessionLibraryDirectoryBatch(
            job.pages.takeDirectory(), hostScope: job.hostScope, generation: job.generation.route,
            consistency: job.authoritative ? .authoritative : .fastIndexed,
            restartsFromFirst: job.authoritative, settlement: nil
        )
    }

    func invalidateSessionLibraryForNetworkChange() {
        sessionListForegroundGeneration &+= 1
        for page in sessionListFirstPageInFlightByKey.values { page.task.cancel() }
        cancelSessionLibraryRefresh()
        lastSessionLibraryIndexRefreshAt = nil
        sessionListRecovery?.task.cancel()
        sessionListRecovery = nil
        prepareSessionListForCurrentRoute()
    }
}

/// 同一目录或同一轮全局发现最多占用两个不同通道，同一通道的游标仍严格串行。
@MainActor
func visitLibraryRuntimes(
    _ runtimes: [String], concurrently: Bool,
    operation: @escaping @MainActor (String) async -> Void
) async {
    if !concurrently || runtimes.count < 2 {
        for runtime in runtimes {
            guard !Task.isCancelled else { break }
            await operation(runtime)
        }
        return
    }
    await withTaskGroup(of: Void.self) { group in
        for (index, runtime) in runtimes.enumerated() {
            if index >= 2 { await group.next() }
            guard !Task.isCancelled else { break }
            group.addTask { @MainActor in
                guard !Task.isCancelled else { return }
                await operation(runtime)
            }
        }
    }
}

/// 仅在本轮内累计超时。单个目录失效不能让整个通道消失，下一轮从头尝试。
struct SessionLibraryCoverage {
    private(set) var responded = Set<String>()
    private(set) var incomplete = Set<String>()
    private(set) var paused = Set<String>()
    private var timedOut = Set<String>()
    private(set) var directoryTimeouts = Set<String>()

    static func isIncomplete(_ page: SessionsPage) -> Bool {
        if case .samePageRetry = SessionListMeta.resolvedDisposition(from: page.listMeta, isControlledGlobal: false) {
            return true
        }
        return page.listMeta?.complete == false
    }

    mutating func recordPage(_ page: SessionsPage, runtime: String) {
        responded.insert(runtime)
        timedOut.remove(runtime)
        if Self.isIncomplete(page) {
            incomplete.insert(runtime)
        }
    }

    @MainActor mutating func recordFailure(_ error: Error, runtime: String, directory: Bool) {
        if SessionStore.isAgyListConnectionFailure(error) {
            paused.insert(runtime)
            incomplete.insert(runtime)
        } else if SessionStore.isRuntimeListTimeout(error) {
            if directory && !timedOut.insert(runtime).inserted { directoryTimeouts.insert(runtime) }
            incomplete.insert(runtime)
        } else {
            timedOut.remove(runtime)
            if directory { incomplete.insert(runtime) }
        }
    }
}

extension SessionStore {
    static func isRuntimeListTimeout(_ error: Error) -> Bool {
        if (error as? HarnessTransportError) == .timedOut { return true }
        switch error as? CodexAppServerConnectionError {
        case .timeout?:
            return true
        case .outcomeUnknown(let method, _, let cause)?:
            return method == "thread/list" && cause == L10n.text("ui.request_timed_out_after_sending")
        case .transport(let underlying)?:
            return (underlying as? URLError)?.code == .timedOut
        default:
            return (error as? URLError)?.code == .timedOut
        }
    }
}
