#if DEBUG
import Foundation

extension SessionStore {
    /// 复用离线工作台和实际事件投影，不创建网络连接或上游会话。
    func seedDebugAgyCLI(_ session: inout AgentSession) {
        let arguments = ProcessInfo.processInfo.arguments
        availableRuntimeProviders.insert("agy")
        agyDuplicateAvailable = !arguments.contains("--debug-agy-legacy")
        let levels = ["none", "low", "medium", "high", "xhigh", "max"]
        appServerModelOptions = [
            CodexAppServerModelOption(
                id: "carbon", title: "Gemini Carbon", runtimeProvider: "agy", isDefault: true,
                supportedReasoningEfforts: levels, defaultReasoningEffort: "max"
            ),
            CodexAppServerModelOption(
                id: "hydrogen", title: "Gemini Hydrogen", runtimeProvider: "agy",
                supportedReasoningEfforts: ["low", "high"], defaultReasoningEffort: "low"
            )
        ]
        appServerModelOptionsLastRefresh = Date()
        session.sessionOrigin = "cli"
        session.canAcceptDirectInput = true
        session.agyModel = AgySessionModel(.object([
            "model": .string("carbon"), "reasoningEffort": .string("max"),
            "supportedReasoningEfforts": .array(levels.map { .string($0) })
        ]))
        guard arguments.contains("--debug-agy-question") else { return }
        let params: CodexAppServerJSONValue = .object([
            "threadId": .string(session.id), "turnId": .string("demo-turn"), "mode": .string("form"),
            "serverName": .string("Antigravity"), "mimiAgyForm": .bool(true),
            "requestedSchema": .object([
                "type": .string("object"), "required": .array([.string("sections")]),
                "properties": .object([
                    "sections": .object([
                        "type": .string("array"), "title": .string("Release notes"),
                        "description": .string("Antigravity\nWhich sections should the release notes include?"),
                        "minItems": .int(arguments.contains("--debug-agy-allow-empty-selection") ? 0 : 1),
                        "maxItems": .int(2),
                        "items": .object(["type": .string("string"), "enum": .array([
                            .string("Installation"), .string("Privacy"), .string("Examples")
                        ])])
                    ])
                ])
            ])
        ])
        var projector = CodexAppServerEventProjector()
        let request = CodexAppServerServerRequest(id: .string("demo-form"), method: "mcpServer/elicitation/request", params: params)
        guard case .userInputRequest(let input, _) = projector.project(request) else { return }
        session.status = "waiting_for_input"
        session.activeTurnID = input.turnID
        session.pendingUserInput = input
    }
}
#endif
