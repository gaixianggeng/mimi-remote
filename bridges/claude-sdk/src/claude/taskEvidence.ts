import type { SessionStore } from "@anthropic-ai/claude-agent-sdk";
import { checklistNames, identifier, object } from "./checklist.ts";
import { agentTools } from "./taskProgress.ts";
import type { HistoryMessage } from "./history.ts";

type Read = (id: string, store: SessionStore, options: { includeSubagents: false; batchSize: number }) => Promise<void>;

function blocks(message: unknown) {
  const content = object(message)?.content;
  return Array.isArray(content) ? content.map(object) : [];
}

function resultID(message: unknown) {
  const matches = blocks(message).filter(block => block?.type === "tool_result");
  if (matches.length !== 1 || matches[0]?.is_error) return;
  return identifier(matches[0]?.tool_use_id);
}

// The SDK selects the branch and compaction boundary. Its SessionMessage
// lacks the outer toolUseResult. Join only the result rows already visible
// in that selection, never a sidechain, an arbitrary sibling or a tool name.
export async function withTaskEvidence(session: string, messages: HistoryMessage[], read: Read): Promise<HistoryMessage[]> {
  const calls = new Set<string>();
  const targets = new Map<string, string>();
  const ambiguous = new Set<string>();
  const resultIds = new Set<string>();
  const seen = new Set<string>();
  const duplicates = new Set<string>();
  for (const entry of messages) {
    if (entry.session_id && entry.session_id !== session) continue;
    if (seen.has(entry.uuid)) duplicates.add(entry.uuid);
    seen.add(entry.uuid);
    if (entry.type === "assistant") {
      for (const block of blocks(entry.message)) {
        const name = identifier(block?.name);
        const id = identifier(block?.id);
        if (block?.type !== "tool_use" || !id || !name) continue;
        if (calls.has(id)) ambiguous.add(id);
        if (agentTools.has(name) || checklistNames.has(name)) calls.add(id);
      }
    } else if (entry.type === "user" && calls.size && !entry.tool_use_result) {
      const id = resultID(entry.message);
      if (id && calls.has(id) && entry.uuid) {
        if (resultIds.has(id)) ambiguous.add(id);
        resultIds.add(id);
        targets.set(entry.uuid, id);
      }
    }
  }
  for (const [uuid, id] of targets) if (duplicates.has(uuid) || ambiguous.has(id)) targets.delete(uuid);
  if (!targets.size) return messages;
  const results = new Map<string, unknown>();
  try {
    await read(session, {
      load: async () => null,
      append: async (key, entries) => {
        if (key.sessionId !== session || key.subpath !== undefined) return;
        for (const row of entries) {
          if (row.type !== "user" || !row.uuid || !targets.has(row.uuid) || row.sessionId !== session
            || row.isSidechain || row.isMeta || row.teamName || row.isVisibleInTranscriptOnly
            || row.parentToolUseId || row.parentToolUseID || row.parent_tool_use_id) continue;
          if (resultID(row.message) !== targets.get(row.uuid)) continue;
          // Ambiguous copies cannot be used as fresh evidence.
          results.set(row.uuid, results.has(row.uuid) ? undefined : object(row.toolUseResult));
        }
      },
    }, { includeSubagents: false, batchSize: 32 });
  } catch {
    return messages;
  }
  return messages.map(entry => {
    const data = results.get(entry.uuid);
    return data && entry.type === "user" && (!entry.session_id || entry.session_id === session) ? { ...entry, tool_use_result: data } : entry;
  });
}
