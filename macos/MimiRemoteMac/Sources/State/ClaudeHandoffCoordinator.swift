import AppKit

/// 终端和桌面共用一条受控的交接路径。所有确认只对这次读取的会话和回合有效。
@MainActor
struct ClaudeHandoffCoordinator {
    var connect = ClaudeHandoffGateway.connect
    var availability = { ClaudeDesktopLink.availability() }
    var terminalInstalled: (TerminalApp) -> Bool = {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0.bundleID) != nil
    }
    var login = { (session: DesktopSession) in ClaudeHandoffConfirmation.loginChoice(for: session) }
    var fallback = { (reason: String) in ClaudeHandoffConfirmation.confirmTerminalFallback(reason: reason) }
    var confirm = { (session: DesktopSession, target: SessionOpenTarget) in
        ClaudeHandoffConfirmation.confirmInterrupt(for: session, target: target)
    }
    var checkLogin = { try await ClaudeDesktopLink.openForLogin() }
    var desktop = { (id: String) in try await ClaudeDesktopLink.open(threadID: id) }
    var terminal = { (command: TerminalHandoffCommand, app: TerminalApp, title: String) in
        try await TerminalLauncher.launch(command, in: app, title: title)
    }
    var observationTimeout: Duration = .seconds(8)
    var pollingInterval: Duration = .milliseconds(500)

    private func validate(_ state: ClaudeHandoffSnapshot, original: DesktopSession) throws {
        let session = state.session
        guard session.id == original.id, session.cwd == original.cwd else { throw ClaudeHandoffFailure.changed }
        if let reason = ClaudeHandoffEligibility.unavailableReason(for: session, target: .terminal(.terminal)) {
            throw ClaudeHandoffFailure(reason)
        }
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: session.cwd, isDirectory: &directory), directory.boolValue else {
            throw ClaudeHandoffFailure("原工作目录不存在，请恢复目录后再试。")
        }
        if state.pendingInput { throw ClaudeHandoffFailure.queued }
        if state.writesLost { throw ClaudeHandoffFailure("原会话记录可能未写入完整，已取消交接。") }
        guard session.isActiveTurn == (state.turnID != nil), state.turnID?.isEmpty != true else {
            throw ClaudeHandoffFailure("无法核实当前回合由 Mimi 托管且可以中断，请稍后刷新重试。")
        }
    }

    private func desktopReason(_ state: ClaudeHandoffSnapshot) -> String? {
        if let reason = ClaudeHandoffEligibility.unavailableReason(
            for: state.session, target: .claudeDesktop, desktop: availability()
        ) { return reason }
        return state.sharedHistory ? nil : "桌面版无法共享这条会话的历史目录，请在终端继续。"
    }

    private func choose(_ target: SessionOpenTarget, state: ClaudeHandoffSnapshot) async throws -> SessionOpenTarget? {
        if case .terminal = target { return target }
        guard target == .claudeDesktop else { throw ClaudeHandoffFailure.changed }
        if let reason = desktopReason(state) { return fallback(reason) ? .terminal(.terminal) : nil }
        switch login(state.session) {
        case .cancel: return nil
        case .terminal: return .terminal(.terminal)
        case .attemptImport: return target
        case .checkLogin:
            do { try await checkLogin() }
            catch { throw ClaudeHandoffFailure("没能打开 Claude 桌面版，请手动检查登录。") }
            return nil
        }
    }

    func open(
        _ original: DesktopSession, target requested: SessionOpenTarget, port: Int,
        command: @Sendable (SessionRuntime, String, String) async throws -> TerminalHandoffCommand,
        isCurrent: () -> Bool, update: (DesktopSession) -> Void, status: (String?) -> Void
    ) async throws -> SessionOpenTarget? {
        if let reason = ClaudeHandoffEligibility.unavailableReason(for: original, target: .terminal(.terminal)) {
            throw ClaudeHandoffFailure(reason)
        }
        let channel = try await connect(original, port)
        defer { channel.close() }
        let id = original.threadID
        let state = try await channel.read(id)
        guard isCurrent() else { return nil }
        update(state.session)
        try validate(state, original: original)
        guard !state.reserved else { throw ClaudeHandoffFailure("这条会话正在交接，请稍后重试。") }
        guard let target = try await choose(requested, state: state), isCurrent() else { return nil }
        let handoff: TerminalHandoffCommand?
        if case .terminal(let app) = target {
            guard terminalInstalled(app) else { throw TerminalLaunchError.appNotInstalled(app.title) }
            // 在中断前先确认 CLI 和启动命令可用。不能把失败的命令交给终端或误开其他会话。
            let value: TerminalHandoffCommand
            do { value = try await command(.claude, id, original.cwd) }
            catch { throw ClaudeHandoffFailure("无法生成原会话的终端命令，请检查 Claude Code 安装和本机服务。") }
            guard value.cwd == original.cwd, value.argv.count == 3, value.argv[0].hasPrefix("/"),
                  value.argv[1] == "--resume", value.argv[2] == id else { throw TerminalLaunchError.invalidCommand }
            handoff = value
        } else {
            handoff = nil
        }
        guard isCurrent(), state.turnID == nil || confirm(state.session, target), isCurrent() else { return nil }
        if target == .claudeDesktop, let reason = desktopReason(state) { throw ClaudeHandoffFailure(reason) }
        status("正在等待当前回合、后台任务和会话写入结束…")
        let lease = try await channel.prepare(state, desktop: target == .claudeDesktop)
        let opened: SessionOpenTarget?
        do {
            guard isCurrent() else { throw CancellationError() }
            let ready = try await channel.read(id)
            guard isCurrent() else { throw CancellationError() }
            update(ready.session)
            try validate(ready, original: original)
            guard ready.reserved, ready.revision == state.revision, ready.turnID == nil, ready.queryClosed,
                  ready.backgroundCount == 0, !ready.continuing, ContinuousClock.now < lease.deadline else {
                throw ClaudeHandoffFailure.changed
            }
            if case .terminal(let app) = target, let handoff {
                try await terminal(handoff, app, ready.session.title)
            } else {
                guard target == .claudeDesktop else { throw ClaudeHandoffFailure.changed }
                if let reason = desktopReason(ready) { throw ClaudeHandoffFailure(reason) }
                do { try await desktop(id) }
                catch { throw ClaudeHandoffFailure("没能发送桌面打开请求，请检查 Claude 桌面版或在终端继续。") }
            }
            opened = await observe(channel, id: id, target: target, lease: lease,
                                   isCurrent: isCurrent, update: update, status: status)
        } catch {
            try? await channel.finish(id, lease: lease)
            throw error
        }
        do { try await channel.finish(id, lease: lease) }
        catch {
            if isCurrent(), opened != nil {
                status("已观察到\(target.title)接手。Mimi 的短时保留将自动解除。")
            }
        }
        return isCurrent() ? opened : nil
    }

    private func observe(
        _ channel: ClaudeHandoffGateway, id: String, target: SessionOpenTarget, lease: ClaudeHandoffLease,
        isCurrent: () -> Bool, update: (DesktopSession) -> Void, status: (String?) -> Void
    ) async -> SessionOpenTarget? {
        let expected: DesktopSession.Holder = target == .claudeDesktop ? .claudeDesktop : .claudeTerminal
        let deadline = min(ContinuousClock.now.advanced(by: observationTimeout), lease.deadline)
        guard isCurrent() else { return nil }
        status("已发送打开请求，等待\(target.title)接手…")
        // 不能让一次挂起的读取无限延长观察窗口。连接失效时保留由服务端自动释放。
        let timeout = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            channel.close()
        }
        defer { timeout.cancel() }
        while ContinuousClock.now < deadline && isCurrent() {
            do {
                let observed = try await channel.read(id)
                guard isCurrent(), ContinuousClock.now < deadline else { break }
                update(observed.session)
                if observed.session.holder == expected {
                    status("已观察到\(target.title)接手这条会话。")
                    return target
                }
                if observed.session.holder != nil {
                    status("其他 Claude 进程已占用这条会话，未确认\(target.title)接手。请检查原窗口。")
                    return nil
                }
                if !observed.reserved || observed.session.isActiveTurn { break }
                try await Task.sleep(for: pollingInterval)
            } catch { break }
        }
        if isCurrent() {
            let hint = target == .claudeDesktop ? "请检查桌面版登录、Code 权限或报错。" : "请检查终端中的 Claude 提示。"
            let prefix = ContinuousClock.now >= deadline ? "等待超时" : "无法继续核验"
            status("\(prefix)，未确认\(target.title)接手。\(hint)")
        }
        return nil
    }
}
