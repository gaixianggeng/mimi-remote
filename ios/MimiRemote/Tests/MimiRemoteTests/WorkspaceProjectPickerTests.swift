import XCTest
@testable import MimiRemote

final class WorkspaceProjectPickerTests: XCTestCase {
    func testMetadataAndOldAgentDecoding() throws {
        let legacy = try AgentAPIClient.decoder.decode(AgentProject.self, from: Data(
            #"{"id":"old","name":"Old","path":"/work/old","missing":true}"#.utf8
        ))
        XCTAssertNil(legacy.lastSessionAt)
        XCTAssertNil(legacy.isScanRoot)
        XCTAssertEqual(WorkspacePickerSections(projects: [legacy], query: "").others, [legacy])
        let project = try AgentAPIClient.decoder.decode(AgentProject.self, from: Data(
            #"{"id":"p","name":"Repo","path":"/work/p","is_git_repo":true,"last_session_at":"2026-01-01T00:00:00.2Z","session_sources":["claude"],"folded_worktree_count":3,"modified_at":"2026-01-01T00:00:00Z"}"#.utf8
        ))
        XCTAssertEqual(project.isGitRepo, true)
        XCTAssertNotNil(project.modifiedAt)
        XCTAssertNotNil(project.lastSessionAt)
        XCTAssertEqual(project.foldedWorktreeCount, 3)
        XCTAssertEqual(project.sessionSources, ["claude"])
        let old = try AgentAPIClient.decoder.decode(DirectoryListResponse.self, from: Data(
            #"{"path":"/work","parent_path":null,"entries":[]}"#.utf8
        ))
        XCTAssertNil(old.roots)
        let new = try AgentAPIClient.decoder.decode(DirectoryListResponse.self, from: Data(
            #"{"path":"/work","entries":[],"roots":[{"name":"Work","path":"/work"},{"name":"Notes","path":"/notes"}]}"#.utf8
        ))
        XCTAssertEqual(new.roots?.map(\.path), ["/work", "/notes"])
    }

    func testSignalsFilterAndStableOrdering() {
        let root = AgentProject(id: "r", name: "Code", path: "/Code", isScanRoot: true)
        let projects = [
            root,
            AgentProject(id: "linked", name: "Linked", path: "/Code/tree", worktreeOfProjectID: "p"),
            AgentProject(id: "p", name: "Project", path: "/Code/p", lastSessionAt: .now, sessionSources: ["claude"]),
            AgentProject(id: "n", name: "Newer", path: "/Code/new", lastSessionAt: .distantFuture),
            AgentProject(id: "folder", name: "Folder", path: "/Code/plain", modifiedAt: .distantFuture),
            AgentProject(id: "g", name: "Git", path: "/Code/g", isGitRepo: true, modifiedAt: .now),
            AgentProject(id: "a", name: "Alpha", path: "/Code/a", isGitRepo: true),
            AgentProject(id: "b", name: "Beta", path: "/Code/b", isGitRepo: true)
        ]
        let all = WorkspacePickerSections(projects: projects.reversed(), query: "")
        XCTAssertEqual(all.recent.map(\.id), ["n", "p"])
        XCTAssertEqual(all.others.map(\.id), ["g", "a", "b", "folder"])
        XCTAssertEqual(WorkspacePickerSections(projects: projects, query: " CLAUDE ").recent.map(\.id), ["p"])
        XCTAssertEqual(WorkspacePickerSections(projects: projects, query: "/code/plain").others.map(\.id), ["folder"])
        XCTAssertEqual(WorkspacePickerSections(projects: projects, query: "Alpha").others.map(\.id), ["a"])
        XCTAssertEqual(WorkspacePickerSections(projects: [root], query: "").others, [root])
        XCTAssertTrue(WorkspacePickerSections(projects: projects, query: "Linked").others.isEmpty)

        // 配置为 Git 仓库自身的扫描根目录（如单仓库/monorepo）不能因为存在子目录而被隐藏。
        let gitRoot = AgentProject(id: "mono", name: "Monorepo", path: "/Monorepo", isScanRoot: true, isGitRepo: true)
        let srcDir = AgentProject(id: "src", name: "src", path: "/Monorepo/src")
        let monoSections = WorkspacePickerSections(projects: [gitRoot, srcDir], query: "")
        XCTAssertEqual(monoSections.others.map(\.id), ["mono", "src"])
        XCTAssertEqual(WorkspacePickerSections(projects: [gitRoot, srcDir], query: "Monorepo").others.map(\.id), ["mono"])
    }

    func testCanonicalWorkspaceAndDriveBoundaries() {
        let open = AgentProject(id: "workspace", name: "Name", path: #"D:\Work\Repo"#)
        let alias = AgentProject(id: "repo", name: "Repo", path: #"C:\alias"#, canonicalPath: "d:/work/repo/")
        XCTAssertEqual(WorkspacePickerSections.opened(alias, in: [open]), open)
        XCTAssertFalse(PickerPath.contains(#"D:\Work"#, #"D:\Worker\repo"#))
        XCTAssertFalse(PickerPath.contains(#"D:\Work"#, #"C:\Work\repo"#))
        XCTAssertFalse(PickerPath.contains("/code/a", "/code/A"))
        XCTAssertEqual(PickerPath.key("/tmp/a/../b/"), PickerPath.key("/private/tmp/b"))
        XCTAssertEqual(PickerPath.crumbs(#"D:\Work\Repo\src"#).map(\.path),
                       [#"D:\"#, #"D:\Work"#, #"D:\Work\Repo"#, #"D:\Work\Repo\src"#])
        let roots = [DirectoryRoot(name: "Drive", path: #"D:\"#), DirectoryRoot(name: "Work", path: #"D:\Work"#)]
        XCTAssertEqual(PickerPath.root(for: "d:/work/repo", in: roots), roots[1].path)
        XCTAssertEqual(PickerPath.root(for: "d:/notes", in: roots), roots[0].path)
    }
}
