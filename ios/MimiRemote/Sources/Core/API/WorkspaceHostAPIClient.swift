import Foundation

enum FileImageVariant: String {
    case preview
    case original
}

enum FileImageReadResponse: Decodable {
    case content(FileReadResponse, version: String?)
    case unchanged(version: String)

    private enum CodingKeys: String, CodingKey { case contentVersion, unchanged }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let version = try fields.decodeIfPresent(String.self, forKey: .contentVersion)
        if try fields.decodeIfPresent(Bool.self, forKey: .unchanged) == true {
            guard let version, !version.isEmpty else {
                throw DecodingError.dataCorruptedError(
                    forKey: .contentVersion, in: fields, debugDescription: "Missing version for unchanged image"
                )
            }
            self = .unchanged(version: version)
        } else {
            self = .content(try FileReadResponse(from: decoder), version: version)
        }
    }
}

protocol FileImageReading {
    func readFile(path: String) async throws -> FileReadResponse
    func readFile(path: String, maxBytes: Int?) async throws -> FileReadResponse
    func readImageFile(path: String, variant: FileImageVariant, ifVersion: String?) async throws -> FileImageReadResponse
}

extension FileImageReading {
    func readFile(path: String, maxBytes: Int?) async throws -> FileReadResponse {
        try await readFile(path: path)
    }

    func readImageFile(path: String, variant: FileImageVariant, ifVersion: String?) async throws -> FileImageReadResponse {
        .content(try await readFile(path: path), version: nil)
    }
}

/// 主机资源由 agentd REST 提供；工作区浏览不应创建任一 Agent 会话 Runtime。
protocol WorkspaceHostAPIClient: FileImageReading {
    func projects() async throws -> [AgentProject]
    func resolveWorkspace(path: String) async throws -> AgentWorkspace
    func createWorktree(path: String, name: String?, base: String?, branch: String?) async throws -> WorktreeCreateResponse
    func worktreeBranches(path: String) async throws -> WorktreeBranchListResponse
    func listWorktrees() async throws -> [WorktreeListItem]
    func deleteWorktree(path: String, force: Bool) async throws -> WorktreeDeleteResponse
    func pruneMissingWorktrees() async throws -> WorktreePruneResponse
    func previewWorktreeCleanup() async throws -> WorktreeCleanupResponse
    func executeWorktreeCleanup(paths: [String], planID: String) async throws -> WorktreeCleanupResponse
    func listDirectories(path: String) async throws -> DirectoryListResponse
    func readHistoryMedia(id: String) async throws -> FileReadResponse
    func readHistoryOutput(id: String) async throws -> FileReadResponse
    func commandActions(path: String) async throws -> [AgentCommandAction]
    func runCommandAction(path: String, id: String, confirmed: Bool) async throws -> CommandActionRunResponse
}

extension AgentAPIClient: WorkspaceHostAPIClient {}

/// 仅兼容显式注入的旧测试客户端；生产入口直接使用 AgentAPIClient。
struct SessionClientWorkspaceHostAdapter: WorkspaceHostAPIClient {
    let client: any SessionStoreAPIClient

    func projects() async throws -> [AgentProject] { try await client.projects() }
    func resolveWorkspace(path: String) async throws -> AgentWorkspace {
        try await client.resolveWorkspace(path: path)
    }
    func createWorktree(path: String, name: String?, base: String?, branch: String?) async throws -> WorktreeCreateResponse {
        try await client.createWorktree(path: path, name: name, base: base, branch: branch)
    }
    func worktreeBranches(path: String) async throws -> WorktreeBranchListResponse {
        try await client.worktreeBranches(path: path)
    }
    func listWorktrees() async throws -> [WorktreeListItem] { try await client.listWorktrees() }
    func deleteWorktree(path: String, force: Bool) async throws -> WorktreeDeleteResponse {
        try await client.deleteWorktree(path: path, force: force)
    }
    func pruneMissingWorktrees() async throws -> WorktreePruneResponse { try await client.pruneMissingWorktrees() }
    func previewWorktreeCleanup() async throws -> WorktreeCleanupResponse { try await client.previewWorktreeCleanup() }
    func executeWorktreeCleanup(paths: [String], planID: String) async throws -> WorktreeCleanupResponse {
        try await client.executeWorktreeCleanup(paths: paths, planID: planID)
    }
    func listDirectories(path: String) async throws -> DirectoryListResponse {
        try await client.listDirectories(path: path)
    }
    func readFile(path: String) async throws -> FileReadResponse { try await client.readFile(path: path) }
    func readFile(path: String, maxBytes: Int?) async throws -> FileReadResponse {
        try await client.readFile(path: path, maxBytes: maxBytes)
    }
    func readImageFile(path: String, variant: FileImageVariant, ifVersion: String?) async throws -> FileImageReadResponse {
        try await client.readImageFile(path: path, variant: variant, ifVersion: ifVersion)
    }
    func readHistoryMedia(id: String) async throws -> FileReadResponse { try await client.readHistoryMedia(id: id) }
    func readHistoryOutput(id: String) async throws -> FileReadResponse { try await client.readHistoryOutput(id: id) }
    func commandActions(path: String) async throws -> [AgentCommandAction] {
        try await client.commandActions(path: path)
    }
    func runCommandAction(path: String, id: String, confirmed: Bool) async throws -> CommandActionRunResponse {
        try await client.runCommandAction(path: path, id: id, confirmed: confirmed)
    }
}
