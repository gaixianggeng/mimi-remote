import XCTest
@testable import MimiRemote

final class TurnFileChangesSummaryTests: XCTestCase {
    func testOnlyCollapsedAdjacentChangesShareACellAndHistoryAnchor() {
        let edit = ConversationMessage(turnID: "one", role: .system, kind: .fileChangeSummary, content: "Edit A")
        let other = ConversationMessage(turnID: "one", role: .system, kind: .fileChangeSummary, content: "Edit B")
        let group = ConversationProcessGroup(messages: [edit], lifecycle: .interrupted, isExpanded: false)
        let expanded = ConversationProcessGroup(messages: [edit], lifecycle: .interrupted, isExpanded: true)
        let changes = ConversationFileChanges(messageIDs: [edit.id])
        let paired: [ConversationTimelineItem] = [.processGroup(group), .fileChanges(changes)]
        func snapshot(_ rows: [ConversationTimelineItem]) -> ConversationTimelineSnapshot {
            ConversationTimelineSnapshot(
                scope: nil, rows: rows, rowIDs: rows.map(\.id), tail: nil, changes: [], revision: 1
            )
        }
        XCTAssertEqual(ConversationTimelineItem.pairedChanges(after: 0, in: paired), changes)
        XCTAssertEqual(snapshot(paired).renderedRowCount, 1)
        XCTAssertEqual(paired[0].anchorMessageIDs, [edit.id])
        XCTAssertEqual(snapshot([.processGroup(expanded), .activity(edit), .fileChanges(changes)]).renderedRowCount, 3)
        XCTAssertEqual(snapshot([.processGroup(group), .message(other), .fileChanges(changes)]).renderedRowCount, 3)
        let combined = ConversationFileChanges(messageIDs: [other.id, edit.id])
        XCTAssertEqual(snapshot([.processGroup(group), .fileChanges(combined)]).renderedRowCount, 2)
        XCTAssertEqual(snapshot([.fileChanges(changes)]).renderedRowCount, 1)
    }

    func testFileChangePayloadExtractsKindLineCountsAndDiff() throws {
        let item: [String: CodexAppServerJSONValue] = [
            "type": .string("fileChange"),
            "status": .string("completed"),
            "changes": .array([
                .object([
                    "path": .string("/repo/scripts/version(s).ts"),
                    "kind": .object(["type": .string("update"), "move_path": .null]),
                    "diff": .string("--- a/scripts/version(s).ts\n+++ b/scripts/version(s).ts\n@@ -1,3 +1,4 @@\n const a = 1\n-const b = 2\n+const b = 3\n+const c = 4\n")
                ]),
                .object([
                    "path": .string("/repo/NEW_FILE.md"),
                    "kind": .object(["type": .string("add")]),
                    "diff": .string("@@ -0,0 +1,2 @@\n+# Hello\n+World\n")
                ]),
                .object([
                    "path": .string("/repo/old.swift"),
                    "kind": .object(["type": .string("update"), "move_path": .string("/repo/new.swift")]),
                    "diff": .string("")
                ])
            ])
        ]

        let payload = try XCTUnwrap(ConversationActivityPayload(item: item))
        XCTAssertEqual(payload.fileChanges.count, 3)

        XCTAssertEqual(payload.fileChanges[0].path, "/repo/scripts/version(s).ts")
        XCTAssertEqual(payload.fileChanges[0].kind, .update)
        XCTAssertEqual(payload.fileChanges[0].addedLines, 2)
        XCTAssertEqual(payload.fileChanges[0].removedLines, 1)

        XCTAssertEqual(payload.fileChanges[1].kind, .add)
        XCTAssertEqual(payload.fileChanges[1].addedLines, 2)
        XCTAssertEqual(payload.fileChanges[1].removedLines, 0)

        XCTAssertEqual(payload.fileChanges[2].kind, .move)
        XCTAssertEqual(payload.fileChanges[2].movePath, "/repo/new.swift")
    }

    func testSummaryDeduplicatesRepeatedEditsAndExcludesModifiedFilesFromReferences() {
        let edit1 = ConversationMessage(
            turnID: "turn-1",
            role: .system,
            kind: .fileChangeSummary,
            content: "修改 package.json",
            activityPayload: ConversationActivityPayload(
                category: .editFile,
                displayTitle: "修改 package.json",
                filePaths: ["/Users/demo/repo/bridges/claude-sdk/package.json"],
                fileChanges: [
                    ConversationFileChangeEntry(
                        path: "/Users/demo/repo/bridges/claude-sdk/package.json",
                        kind: .update,
                        addedLines: 1,
                        removedLines: 1,
                        diff: "@@ -3,1 +3,1 @@\n-  \"version\": \"0.14.2\"\n+  \"version\": \"0.14.3\""
                    )
                ]
            )
        )
        let edit2 = ConversationMessage(
            turnID: "turn-1",
            role: .system,
            kind: .fileChangeSummary,
            content: "修改 3 个文件",
            activityPayload: ConversationActivityPayload(
                category: .editFile,
                displayTitle: "修改 3 个文件",
                filePaths: [
                    "bridges/claude-sdk/package.json",
                    "/Users/demo/repo/scripts/version(s).ts",
                    "THIRD_PARTY_NOTICES.md"
                ],
                fileChanges: [
                    ConversationFileChangeEntry(
                        path: "bridges/claude-sdk/package.json",
                        kind: .update,
                        addedLines: 1,
                        removedLines: 0,
                        diff: "@@ -4,0 +4,1 @@\n+  \"license\": \"Apache-2.0\""
                    ),
                    ConversationFileChangeEntry(
                        path: "/Users/demo/repo/scripts/version(s).ts",
                        kind: .update,
                        addedLines: 14,
                        removedLines: 4,
                        diff: "@@ -18,2 +18,4 @@\n-old\n+new"
                    ),
                    ConversationFileChangeEntry(
                        path: "THIRD_PARTY_NOTICES.md",
                        kind: .update,
                        addedLines: 11,
                        removedLines: 2,
                        diff: "@@ -42,1 +42,2 @@\n+zod"
                    )
                ]
            )
        )

        let references = [
            ConversationFileReference(path: "/Users/demo/repo/THIRD_PARTY_NOTICES.md", name: "THIRD_PARTY_NOTICES.md"),
            ConversationFileReference(path: "/tmp/release-check/summary.txt", name: "summary.txt")
        ]

        let summary = TurnFileChangesSummary.build(
            for: ConversationFileChanges(messageIDs: [edit1.id, edit2.id]),
            messagesByID: [edit1.id: edit1, edit2.id: edit2],
            references: references,
            workspacePath: "/Users/demo/repo"
        )

        XCTAssertEqual(summary.modifiedFiles.map(\.path), [
            "bridges/claude-sdk/package.json",
            "scripts/version(s).ts",
            "THIRD_PARTY_NOTICES.md"
        ])
        XCTAssertEqual(summary.modifiedFiles[0].addedLines, 2)
        XCTAssertEqual(summary.modifiedFiles[0].removedLines, 1)
        XCTAssertEqual(summary.modifiedFiles[1].displayName, "version(s).ts")
        XCTAssertEqual(summary.modifiedFiles[1].displayDirectory, "scripts/")
        XCTAssertFalse(summary.modifiedFiles[1].isPreviewable)
        XCTAssertEqual(summary.modifiedFiles[2].previewPath, "/Users/demo/repo/THIRD_PARTY_NOTICES.md")
        XCTAssertTrue(summary.modifiedFiles[2].isPreviewable)
        XCTAssertEqual(summary.totalAddedLines, 27)
        XCTAssertEqual(summary.totalRemovedLines, 7)

        XCTAssertEqual(summary.referencedFiles, [
            ConversationFileReference(path: "/tmp/release-check/summary.txt", name: "summary.txt")
        ])
    }

    func testLegacyPayloadWithoutFileChangesDecodesAndBuildsSummary() throws {
        let json = """
        {
          "category": "edit_file",
          "display_title": "修改 README.md",
          "file_paths": ["/repo/README.md"],
          "output_preview": "@@ -1,1 +1,2 @@\\n-old\\n+new\\n+more"
        }
        """
        let payload = try JSONDecoder().decode(ConversationActivityPayload.self, from: Data(json.utf8))
        XCTAssertTrue(payload.fileChanges.isEmpty)
        XCTAssertEqual(payload.filePaths, ["/repo/README.md"])

        let msg = ConversationMessage(
            turnID: "t1",
            role: .system,
            kind: .fileChangeSummary,
            content: payload.summaryText,
            activityPayload: payload
        )
        let summary = TurnFileChangesSummary.build(
            for: ConversationFileChanges(messageIDs: [msg.id]),
            messagesByID: [msg.id: msg],
            workspacePath: "/repo"
        )
        XCTAssertEqual(summary.modifiedFiles.count, 1)
        XCTAssertEqual(summary.modifiedFiles[0].displayName, "README.md")
        XCTAssertNil(summary.modifiedFiles[0].displayDirectory)
        XCTAssertEqual(summary.modifiedFiles[0].addedLines, 2)
        XCTAssertEqual(summary.modifiedFiles[0].removedLines, 1)
    }

    func testUnifiedDiffParserComputesLineNumbersAcrossHunks() {
        let raw = """
        diff --git a/a.ts b/a.ts
        --- a/a.ts
        +++ b/a.ts
        @@ -10,3 +10,4 @@
         keep
        -removed
        +added1
        +added2
        """
        let hunks = ParsedUnifiedDiffHunk.parse(raw)
        XCTAssertEqual(hunks.count, 1)
        XCTAssertEqual(hunks[0].header, "@@ -10,3 +10,4 @@")
        XCTAssertEqual(hunks[0].lines.map(\.kind), [.context, .deletion, .addition, .addition])
        XCTAssertEqual(hunks[0].lines.map(\.lineNumber), [10, 11, 11, 12])
        XCTAssertEqual(hunks[0].lines.map(\.text), ["keep", "removed", "added1", "added2"])
    }

    func testUnifiedDiffParserAndCounterKeepTripleDashAndPlusLinesInsideHunks() {
        let raw = """
        diff --git a/doc.md b/doc.md
        --- a/doc.md
        +++ b/doc.md
        @@ -1,2 +1,2 @@
        --- old
        +++ new
         keep
        """
        let counts = ConversationFileChangeEntry.countDiffLines(in: raw)
        XCTAssertEqual(counts.added, 1)
        XCTAssertEqual(counts.removed, 1)

        let hunks = ParsedUnifiedDiffHunk.parse(raw)
        XCTAssertEqual(hunks.count, 1)
        XCTAssertEqual(hunks[0].lines.map(\.kind), [.deletion, .addition, .context])
        XCTAssertEqual(hunks[0].lines.map(\.lineNumber), [1, 1, 2])
        XCTAssertEqual(hunks[0].lines.map(\.text), ["-- old", "++ new", "keep"])
    }

    func testDehydratedHistoryPreviewIsNotTreatedAsInlineDiff() {
        let payload = ConversationActivityPayload(
            category: .editFile,
            displayTitle: "File change",
            filePaths: ["ios/App.swift"],
            fileChanges: [
                ConversationFileChangeEntry(path: "ios/App.swift", kind: .update, addedLines: 0, removedLines: 0, diff: nil)
            ],
            outputPreview: #"[{"path":"ios/App.swift","kind":"update"}]"#,
            historyOutputID: "hist-out-1"
        )
        let msg = ConversationMessage(
            turnID: "turn-1",
            role: .system,
            kind: .fileChangeSummary,
            content: payload.summaryText,
            activityPayload: payload
        )
        let summary = TurnFileChangesSummary.build(
            for: ConversationFileChanges(messageIDs: [msg.id]),
            messagesByID: [msg.id: msg],
            workspacePath: "/repo"
        )
        XCTAssertEqual(summary.modifiedFiles.count, 1)
        XCTAssertNil(summary.modifiedFiles[0].diff)
        XCTAssertEqual(summary.modifiedFiles[0].historyOutputID, "hist-out-1")
    }
}
