#if DEBUG
import SwiftUI

/// 用真实会话页检查电脑执行输入区。所有网络操作都在本地失败，便于验证退回草稿和重试。
struct DebugDesktopQueueFixture: View {
    @StateObject private var store: SessionStore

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
        _store = StateObject(wrappedValue: store)
    }

    var body: some View {
        ConversationView()
            .environmentObject(store)
            .environmentObject(store.conversationStore)
    }
}
#endif
