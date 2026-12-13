import { expect, test } from "bun:test";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { AgyHistoryStore, type AgyCatalog, type AgySessionBackend } from "../src/agy/catalog.ts";
import { AgyOverlay } from "../src/agy/overlay.ts";
import { readTranscriptTurns } from "../src/agy/transcript.ts";
import { hashNormalizedPrompt } from "../src/runtime/userInput.ts";
import type { AcpSessionUpdate } from "../src/acp/types.ts";
import { summarizeTurn, updatesToTurns } from "../src/agy/history.ts";
import { LiveTurn } from "../src/runtime/liveTurn.ts";

// Synthetic ACP plan snapshots. No task identifiers or assignees are implied by array position.
const plan = (n: number): AcpSessionUpdate => ({
  sessionUpdate: "plan",
  entries: Array.from({ length: n }, (_, index) => ({
    content: " Step " + index + " ",
    status: ["completed", "in_progress", "pending", "deferred"][index % 4],
    priority: ["low", "high", "medium"][index % 3],
  })),
});

test("one plan item per turn across live, summary and history, including explicit clear", () => {
  for (const length of [0, 9, 100]) {
    const events: string[] = [];
    const history: AcpSessionUpdate[] = [plan(1), plan(length), plan(length)];
    const [cold] = updatesToTurns("root", "/workspace", history);
    const live = new LiveTurn(cold!.id, "root", "/workspace", method => events.push(method));
    for (const update of history) live.onUpdate(update);
    expect(events).toEqual(["item/started", "item/completed", "item/completed"]);
    const items = live.snapshot(true).items;
    expect(items).toHaveLength(1);
    expect(cold!.items).toEqual(items);
    expect(summarizeTurn(cold!).items).toEqual(items);
    expect(items[0]).toMatchObject({ type: "plan", id: cold!.id + ":plan", agyPlan: planRows(length) });
    if (length) expect(items[0]).toMatchObject({ text: expect.stringContaining("- [-] Step 1") });
  }
});

function planRows(n: number) {
  return Array.from({ length: n }, (_, i) => ({
    step: "Step " + i, status: ["completed", "inProgress", "pending", "unknown"][i % 4],
    priority: ["low", "high", "medium"][i % 3],
    ...(i % 4 === 3 ? { rawStatus: "deferred" } : {}),
  }));
}

test("invalid snapshots preserve trusted steps, reorder replaces all and prose never becomes a plan", () => {
  const updates: AcpSessionUpdate[] = [
    plan(2), { sessionUpdate: "plan", entries: [{ content: "B" }, { content: "A", status: "completed" }] },
    ...[undefined, [null], [{ content: 5 }], [{ content: " " }], [{ content: "A", status: 0 }]]
      .map(entries => ({ sessionUpdate: "plan", entries } as AcpSessionUpdate)),
  ];
  const live = new LiveTurn("turn", "root", "/workspace", () => {});
  for (const update of updates) live.onUpdate(update);
  const turns = updatesToTurns("root", "/workspace", [
    ...updates, { sessionUpdate: "user_message_chunk", content: { type: "text", text: "next" } },
    { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "- [x] prose" } },
  ]);
  for (const turn of [turns[0]!, live.finish({ stopReason: "end_turn" }).turn]) {
    expect(turn.items).toMatchObject([{ type: "plan", agyPlan: [{ step: "B", status: "unknown" }, { step: "A", status: "completed" }] }]);
  }
  expect(turns[1]!.items.map(item => item.type)).toEqual(["userMessage", "agentMessage"]);
});

test("duplicate plan does not split adjacent text chunks during replay", () => {
  const chunk = { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "a" } } as const;
  const updates = [plan(1), chunk, plan(1), chunk];
  const live = new LiveTurn("root:turn:1", "root", "/workspace", () => {});
  for (const update of updates) live.onUpdate(update);
  const [cold] = updatesToTurns("root", "/workspace", updates);
  expect(cold!.items).toEqual(live.snapshot(true).items);
  expect(cold!.items.at(-1)).toMatchObject({ type: "agentMessage", text: "aa" });
});

test("cold native transcript restores the final ACP checklist only for the original step and prompt", async () => {
  const dir = await mkdtemp(path.join(os.tmpdir(), "acp-plan-"));
  const file = path.join(dir, "example.jsonl");
  try {
    const overlayPath = path.join(dir, "overlay.json");
    const live = new LiveTurn("root:turn:1", "root", "/workspace", () => {});
    live.onUpdate(plan(100));
    live.onUpdate(plan(9));
    await new AgyOverlay(overlayPath).recordSession("root", { turnAttemptUpdate: {
      attemptId: "a", turnId: live.id, status: "completed", persisted: true, nativeUserStepIndex: 3,
      promptText: "check", promptHash: hashNormalizedPrompt("check"), planEntries: live.planEntries(),
    } });
    for (const [index, prompt] of [[3, "check"], [4, "check"], [3, "retry"]] as const) {
      const overlay = new AgyOverlay(overlayPath);
      await overlay.load();
      const steps = [
        { type: "USER_INPUT", step_index: index, content: prompt },
        { type: "PLANNER_RESPONSE", step_index: index + 1, content: "finished" },
      ];
      await writeFile(file, steps.map(step => JSON.stringify({ ...step, status: "DONE" })).join("\n"));
      const native = await readTranscriptTurns("root", dir, file);
      const history = new AgyHistoryStore(
        { get: async () => ({ cwd: dir, origin: "cli" }) } as unknown as AgyCatalog,
        { diskRevision: async () => ({ signature: "fixture", transcriptPath: file, mtimeMs: 1 }),
          loadTranscriptTurns: async () => native } as unknown as AgySessionBackend,
        undefined, undefined, undefined, () => overlay.getTurnAttempts("root")
      );
      const [cold] = await history.turns("root");
      const plans = cold!.items.filter(item => item.type === "plan");
      if (index === 3 && prompt === "check") expect(plans).toEqual(live.snapshot(true).items.filter(item => item.type === "plan"));
      else expect(plans).toHaveLength(0);
      expect(native[0]!.items).toHaveLength(2);
    }
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});
