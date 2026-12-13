import { expect, spyOn, test } from "bun:test";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import type { Turn } from "@mimi/appserver-kit/protocol/codex/v2/Turn.ts";
import { AgyCatalog, AgyHistoryStore, type AgySessionBackend } from "../src/agy/catalog.ts";
import { GitRepoIndex } from "../src/agy/git.ts";
import { AgyOverlay } from "../src/agy/overlay.ts";
import { readTranscriptTurns } from "../src/agy/transcript.ts";
import type { AgySwarmMember } from "../src/agy/swarm.ts";

function worker(turns: Turn[]) {
  const item = turns.at(-1)?.items.find((item) => item.id.endsWith(":swarm-roster"));
  if (item?.type !== "collabAgentToolCall") throw new Error("missing roster");
  return item.agentsStates.worker;
}

test("a roster-only transition refreshes cached history without an ACP reload or stale terminal reversal", async () => {
  const row: AgySwarmMember = { conversationId: "worker", name: "review", memberStatus: "running" };
  let replayCount = 0;
  let readable = true;
  const backend: AgySessionBackend = {
    listSummaries: async () => ({
      summaries: [{ sessionId: "root", cwd: "", title: "Example" }],
      listMeta: { schemaVersion: 1, complete: true, sources: ["cli"] },
    }),
    resolveSessionOrigin: async () => "cli",
    diskRevision: async () => ({ signature: "same", mtimeMs: 1 }),
    conversationFilePath: () => null,
    swarmRoster: async () => readable
      ? { availability: "available", members: [row] }
      : { availability: "unreadable", members: [] },
    loadReplay: async () => {
      replayCount++;
      return [
        { sessionUpdate: "user_message_chunk", content: { type: "text", text: "/swarm" } },
        { sessionUpdate: "tool_call", toolCallId: "worker:test", kind: "execute", title: "Run tests", status: "completed" },
      ];
    },
  };
  const overlay = new AgyOverlay("fixture");
  spyOn(overlay, "load").mockResolvedValue(undefined);
  const catalog = new AgyCatalog({ backend, overlay, git: new GitRepoIndex() });
  const history = new AgyHistoryStore(catalog, backend);
  const before = await history.turns("root");
  expect(worker(before)).toMatchObject({ memberStatus: "running", activity: "Run tests" });
  expect(await history.turns("root")).toBe(before);
  readable = false;
  const stale = await history.turns("root");
  expect(worker(stale)).toMatchObject({ memberStatus: "unknown", statusSource: "rosterUnavailable" });
  expect(stale[0]!.items.some((item) => item.type === "commandExecution")).toBe(false);
  readable = true;
  row.memberStatus = "completed";
  row.result = "Verified";
  const after = await history.turns("root");
  expect(worker(after)).toMatchObject({ memberStatus: "completed", result: "Verified", activity: "Run tests" });
  expect(worker(before)).toMatchObject({ memberStatus: "running" });
  row.memberStatus = "running";
  expect(worker(await history.turns("root"))).toMatchObject({ memberStatus: "completed" });
  expect(replayCount).toBe(1);
});

test("native transcript filters verified child tools while preserving the adjacent parent command and result", async () => {
  const dir = await mkdtemp(path.join(os.tmpdir(), "swarm-transcript-"));
  const file = path.join(dir, "example.jsonl");
  try {
    const steps = [
      { type: "USER_INPUT", content: "start" },
      { type: "PLANNER_RESPONSE", tool_calls: [{ name: "swarm", id: "add", args: { action: "add", name: "review" } }] },
      { type: "GENERIC", content: JSON.stringify({ conversation_id: "worker" }) },
      { type: "PLANNER_RESPONSE", tool_calls: [
        { name: "run_command", id: "worker:check", args: { CommandLine: "child", toolSummary: "Verify docs" } },
        { name: "run_command", id: "other:check", args: { CommandLine: "parent" } },
      ] },
      { type: "GENERIC", content: "child output" },
      { type: "GENERIC", content: "parent output" },
    ];
    await writeFile(file, steps.map((step, i) => JSON.stringify({ step_index: i, status: "DONE", ...step })).join("\n"));
    const cold = await readTranscriptTurns("root", dir, file);
    const commands = cold[0]!.items.filter((item) => item.type === "commandExecution");
    expect(commands).toHaveLength(1);
    expect(commands[0]).toMatchObject({ command: "parent", aggregatedOutput: "parent output" });
    expect(worker(cold)).toMatchObject({ memberStatus: "unknown", activity: "Verify docs" });
    expect(JSON.stringify(cold)).not.toContain("child output");
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});
