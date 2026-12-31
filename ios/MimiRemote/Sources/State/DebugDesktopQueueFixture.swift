#if DEBUG
import SwiftUI

/// 用真实会话页检查电脑执行输入区。所有网络操作都在本地失败，便于验证退回草稿和重试。
struct DebugDesktopQueueFixture: View {
    @StateObject private var store: SessionStore
    @State private var preview: DesktopConversationSheet?

    init(appStore: AppStore) {
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { throw URLError(.notConnectedToInternet) }
        )
        let project = AgentProject(id: "queue-ui", name: "Fixture Workspace", path: "/tmp/queue-ui")
        let json = """
        {
          "id": "desktop-session", "project_id": "queue-ui", "project": "Fixture Workspace",
          "dir": "/tmp/queue-ui", "title": "Desktop Queue", "status": "running",
          "source": "codex", "resume_id": "desktop-session", "can_accept_direct_input": true
        }
        """
        let session = try! JSONDecoder().decode(AgentSession.self, from: Data(json.utf8))
        store.projects = [project]
        store.sidebarProjects = [project]
        store.sessions = [session]
        store.selectedProjectID = project.id
        store.selectedSessionID = session.id
        store.setActiveWriterConflict(true, sessionID: session.id)
        store.setErrorMessage(L10n.text("ui.codex_active_writer_conflict"), origin: .writerConflict)
        if !ProcessInfo.processInfo.arguments.contains("--debug-desktop-queue-probe-failure") {
            let lease = HostSessionLease(hostScope: appStore.activeHostScope, sessionID: session.id)
            store.desktopQueues[lease] = DesktopQueueState(
                available: true, text: "Review the changes",
                settings: DesktopQueueSettings(model: "GPT-6", access: .fullAccess, reasoningEffort: .medium)
            )
        }
        let progressQuestion = L10n.text("ui.desktop_example_progress")
        if ProcessInfo.processInfo.arguments.contains("--debug-desktop-pending") {
            let lease = HostSessionLease(hostScope: appStore.activeHostScope, sessionID: session.id)
            store.desktopQueues[lease] = DesktopQueueState(
                available: true, pendingText: progressQuestion, pendingID: "fixture", delivery: .queued
            )
        }
        let arguments = ProcessInfo.processInfo.arguments
        let showResult = arguments.contains("--debug-desktop-recovery-result")
        let single = arguments.contains("--debug-desktop-recovery-single")
        let showSelection = single || arguments.contains("--debug-desktop-recovery-selection")
        if showResult || showSelection || arguments.contains("--debug-desktop-recovery") {
            let lease = HostSessionLease(hostScope: appStore.activeHostScope, sessionID: session.id)
            let titles = [
                L10n.text("ui.desktop_example_release"), L10n.text("ui.desktop_example_changes"),
                L10n.text("ui.desktop_example_messages")
            ]
            let rows = titles.prefix(single ? 1 : titles.count).enumerated().map { index, title in
                let id = index == 0 ? session.id : "fixture-\(index)"
                let data = json.replacingOccurrences(of: session.id, with: id)
                    .replacingOccurrences(of: "Desktop Queue", with: title)
                let current = try! JSONDecoder().decode(AgentSession.self, from: Data(data.utf8))
                let snapshot = DesktopTurnSnapshot(
                    sessionID: id, cwd: current.dir, turnID: "previous", interruptedAt: Date(timeIntervalSince1970: 2),
                    goal: index == 1 ? .active : nil,
                    firstQueued: !single && index == 0 ? .init(id: "first", clientID: "fixture", preview: progressQuestion) : nil,
                    supportsQueueStart: true
                )
                return DesktopRecoveryBatch.Row(
                    candidate: .init(session: current, snapshot: snapshot), newlyInterrupted: true, selected: true,
                    state: showResult ? .started : .ready
                )
            }
            store.desktopRecovery = DesktopRecoveryBatch(source: lease, rows: rows, partial: false)
            // Render the actual sheet without attempting a desktop quit or a live resume.
            if showResult || showSelection {
                _preview = State(initialValue: DesktopConversationSheet(action: .recovery, lease: lease))
            }
        }
        _store = StateObject(wrappedValue: store)
    }

    var body: some View {
        let phone = ProcessInfo.processInfo.arguments.contains("--debug-desktop-phone")
        ConversationView()
            .frame(width: phone ? 402 : nil)
            .environment(\.phoneConversationKeyboardVisible, phone ? false : nil)
            .sheet(item: $preview) { DesktopContinuationSheet(presentation: $0) }
            .environmentObject(store)
            .environmentObject(store.conversationStore)
    }
}
#endif
