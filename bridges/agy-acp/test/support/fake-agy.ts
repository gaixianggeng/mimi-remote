import { PassThrough } from "node:stream";
import type { AcpTransport } from "../../src/acp/client.ts";
import type {
  AcpAvailableCommand,
  AcpConfigOption,
  AcpContentBlock,
  AcpPermissionOption,
  AcpPromptResult,
  AcpSessionSummary,
  AcpSessionUpdate,
} from "../../src/acp/types.ts";
import type { SpawnAgyAcpOptions } from "../../src/agy/binary.ts";

export interface FakeStoredSession {
  sessionId: string;
  cwd: string;
  title: string | null;
  updatedAt: string;
  modeId: string;
  model: string;
  thoughtLevel: string;
  replayUpdates: AcpSessionUpdate[];
  /** 模拟真实 `agy acp` 在 `session/load` 响应返回后由后台 goroutine 异步冲出的尾部历史回放帧。 */
  postLoadReplayUpdates?: Array<{ delayMs: number; update: AcpSessionUpdate }>;
  /** 若设置，则仅在对应 `appDataDirName` 的 ACP 实例上通过 `session/list` 暴露该会话（用于 C10 测试）。 */
  appDataDirName?: string;
}

export interface FakeAgyBehavior {
  sessions?: FakeStoredSession[];
  sessionCapabilities?: (appDataDirName: string) => Record<string, unknown> | undefined;
  onFork?: (session: FakeStoredSession) => "disconnect" | "unsupported" | undefined;
  onResume?: (session: FakeStoredSession) =>
    | { result: object }
    | { error: { code: number; message: string } }
    | "disconnect"
    | "disconnectAfterReply";
  commands?: AcpAvailableCommand[];
  beforeListReply?: (appDataDirName: string) => Promise<void>;
  listPage?: (cursor: unknown) => { sessions: AcpSessionSummary[]; nextCursor?: string };
  onConfigSet?: (session: FakeStoredSession, configId: string, value: string) => void;
  configOptions?: (session: FakeStoredSession) => AcpConfigOption[];
  sessionNewMeta?: () => Promise<Record<string, unknown>>;
  sessionNewError?: { code: number; message: string; data?: unknown };
  onPrompt?: (ctx: {
    session: FakeStoredSession;
    prompt: AcpContentBlock[];
    emitUpdate: (update: AcpSessionUpdate) => void;
    elicit: (params: Record<string, unknown>) => Promise<unknown>;
    requestPermission: (
      toolCall: { toolCallId: string; title?: string; kind?: string; rawInput?: Record<string, unknown> },
      options: AcpPermissionOption[],
    ) => Promise<unknown>;
    signal: AbortSignal;
  }) => Promise<AcpPromptResult>;
}

const DEFAULT_CONFIG_OPTIONS: AcpConfigOption[] = [
  {
    id: "model",
    name: "Model",
    category: "model",
    type: "select",
    currentValue: "gemini-4-carbon",
    options: [
      { value: "gemini-4-carbon", name: "Gemini 4 Carbon" },
      { value: "gemini-4-hydrogen", name: "Gemini 4 Hydrogen" },
      { value: "gemini-pro-orchestrator", name: "Orchestrator (Carbon)" },
      { value: "claude-sonnet-5-5", name: "Claude Sonnet 5.5" },
    ],
  },
  {
    id: "thought_level",
    name: "Thinking Level",
    category: "thought_level",
    type: "select",
    currentValue: "medium",
    options: [
      { value: "low", name: "Low" },
      { value: "medium", name: "Medium" },
      { value: "high", name: "High" },
    ],
  },
  {
    id: "mode",
    name: "Mode",
    category: "mode",
    type: "select",
    currentValue: "default",
    options: [
      { value: "default", name: "Default" },
      { value: "accept-edits", name: "Accept edits" },
      { value: "auto", name: "Auto" },
      { value: "plan", name: "Plan" },
    ],
  },
];

function currentOptions(session: FakeStoredSession): AcpConfigOption[] {
  const options = structuredClone(DEFAULT_CONFIG_OPTIONS);
  for (const option of options) {
    if (option.id === "model") option.currentValue = session.model;
    if (option.id === "mode") option.currentValue = session.modeId;
    if (option.id === "thought_level") {
      option.currentValue = session.thoughtLevel;
      if (session.model === "gemini-4-hydrogen") option.options?.push({ value: "xhigh", name: "Extra" });
    }
  }
  return session.model === "gemini-pro-orchestrator" ? options.filter((o) => o.id !== "thought_level") : options;
}

const DEFAULT_AVAILABLE_MODELS = [
  { modelId: "gemini-4-carbon-low", name: "Gemini 4 Carbon (Low)" },
  { modelId: "gemini-4-carbon-medium", name: "Gemini 4 Carbon (Medium)" },
  { modelId: "gemini-4-carbon-high", name: "Gemini 4 Carbon (High)" },
  { modelId: "gemini-4-hydrogen-low", name: "Gemini 4 Hydrogen (Low)" },
  { modelId: "gemini-4-hydrogen-medium", name: "Gemini 4 Hydrogen (Medium)" },
  { modelId: "gemini-4-hydrogen-high", name: "Gemini 4 Hydrogen (High)" },
  { modelId: "gemini-4-hydrogen-xhigh", name: "Gemini 4 Hydrogen (XHigh)" },
  { modelId: "gemini-pro-orchestrator", name: "Orchestrator (Carbon)" },
  { modelId: "claude-sonnet-5-5-low", name: "Claude Sonnet 5.5 (Low)" },
  { modelId: "claude-sonnet-5-5-medium", name: "Claude Sonnet 5.5 (Medium)" },
  { modelId: "claude-sonnet-5-5-high", name: "Claude Sonnet 5.5 (High)" },
];

const DEFAULT_COMMANDS: AcpAvailableCommand[] = [
  { name: "goal", description: "Run until the specified goal is completely finished." },
  { name: "compact", description: "Compact the conversation now." },
  { name: "plan", description: "Plan carefully before executing a task." },
  { name: "grill-me", description: "Interview me to align on a plan." },
  { name: "clear", description: "Clear TUI session" },
  { name: "exit", description: "Exit TUI" },
];

export class FakeAgyWorld {
  readonly sessions = new Map<string, FakeStoredSession>();
  // 合成会话只应看到本场景的持有者。真实主机的进程数量和并行构建不能影响回合时序。
  readonly holders = new Map<string, number>();
  readonly holderChecks: Array<{ sessionId: string; fresh: boolean }> = [];
  readonly findExternalHolderPid = async (sessionId: string, own: ReadonlySet<number>, opts?: { bypassCache?: boolean }) => {
    this.holderChecks.push({ sessionId, fresh: opts?.bypassCache === true });
    const pid = this.holders.get(sessionId);
    return pid && !own.has(pid) ? pid : null;
  };
  readonly calls: Array<{ appDataDirName: string; method: string; params: Record<string, unknown> }> = [];
  readonly spawns: SpawnAgyAcpOptions[] = [];
  readonly initializePayloads: Array<Record<string, unknown>> = [];
  private nextSessionNum = 1;
  private nextPid = 40_000;
  private nextServerReqId = 500;

  constructor(private readonly behavior: FakeAgyBehavior = {}) {
    for (const initial of behavior.sessions ?? []) {
      this.sessions.set(initial.sessionId, { ...initial, replayUpdates: [...initial.replayUpdates] });
    }
  }

  readonly spawnTransport = (options: SpawnAgyAcpOptions): AcpTransport => {
    this.spawns.push(options);
    const appDataDirName = options.appDataDirName ?? "antigravity-cli";
    const stdin = new PassThrough();
    const stdout = new PassThrough();
    const pid = ++this.nextPid;
    const pendingServerReqs = new Map<string | number, (value: unknown) => void>();
    const activePromptAborts = new Map<string, AbortController>();

    const sendFrame = (frame: Record<string, unknown>) => {
      stdout.write(`${JSON.stringify(frame)}\n`);
    };

    const emitUpdate = (sessionId: string, update: AcpSessionUpdate) => {
      sendFrame({ jsonrpc: "2.0", method: "session/update", params: { sessionId, update } });
    };

    let buffer = "";
    stdin.on("data", (chunk: Buffer | string) => {
      buffer += typeof chunk === "string" ? chunk : chunk.toString("utf8");
      let idx = buffer.indexOf("\n");
      while (idx >= 0) {
        const line = buffer.slice(0, idx).trim();
        buffer = buffer.slice(idx + 1);
        idx = buffer.indexOf("\n");
        if (!line) continue;
        const msg = JSON.parse(line) as Record<string, unknown>;
        if (typeof msg.method !== "string" && "id" in msg) {
          const resolver = pendingServerReqs.get(msg.id as string | number);
          if (resolver) {
            pendingServerReqs.delete(msg.id as string | number);
            resolver(msg.result);
          }
          continue;
        }
        void handleClientFrame(msg);
      }
    });

    const handleClientFrame = async (msg: Record<string, unknown>) => {
      const id = msg.id as string | number | undefined;
      const method = String(msg.method ?? "");
      const params = (msg.params ?? {}) as Record<string, unknown>;
      this.calls.push({ appDataDirName, method, params });

      if (method === "session/cancel") {
        const sid = String(params.sessionId ?? "");
        activePromptAborts.get(sid)?.abort();
        return;
      }

      if (id === undefined) return;

      switch (method) {
        case "initialize": {
          this.initializePayloads.push(params);
          sendFrame({
            jsonrpc: "2.0",
            id,
            result: {
              protocolVersion: 1,
              agentInfo: { name: "agy", version: "1.5.10" },
              agentCapabilities: {
                loadSession: true,
                promptCapabilities: { image: true, embeddedContext: true },
                sessionCapabilities: this.behavior.sessionCapabilities?.(appDataDirName),
              },
            },
          });
          return;
        }

        case "session/list": {
          const currentAppDataDir = options.appDataDirName ?? "antigravity-cli";
          const summaries: AcpSessionSummary[] = [...this.sessions.values()]
            .filter((s) => !s.appDataDirName || s.appDataDirName === currentAppDataDir)
            .map((s) => ({
              sessionId: s.sessionId,
              cwd: s.cwd,
              title: s.title,
              updatedAt: s.updatedAt,
            }));
          await this.behavior.beforeListReply?.(currentAppDataDir);
          sendFrame({ jsonrpc: "2.0", id, result: this.behavior.listPage?.(params.cursor) ?? { sessions: summaries } });
          return;
        }

        case "session/new": {
          if (this.behavior.sessionNewError) {
            sendFrame({ jsonrpc: "2.0", id, error: this.behavior.sessionNewError });
            return;
          }
          const sessionId = `fake-agy-session-${this.nextSessionNum++}`;
          const cwd = String(params.cwd ?? "");
          const stored: FakeStoredSession = {
            sessionId,
            cwd,
            title: null,
            updatedAt: new Date().toISOString(),
            modeId: "default",
            model: "gemini-4-carbon",
            thoughtLevel: "medium",
            replayUpdates: [],
          };
          this.sessions.set(sessionId, stored);
          const meta = this.behavior.sessionNewMeta && await this.behavior.sessionNewMeta();
          sendFrame({
            jsonrpc: "2.0",
            id,
            result: {
              sessionId,
              models: { availableModels: DEFAULT_AVAILABLE_MODELS, currentModelId: "gemini-4-carbon-medium" },
              modes: {
                currentModeId: "default",
                availableModes: [
                  { id: "default", name: "Default" },
                  { id: "accept-edits", name: "Accept edits" },
                  { id: "auto", name: "Auto" },
                  { id: "plan", name: "Plan" },
                ],
              },
              configOptions: (this.behavior.configOptions ?? currentOptions)(stored),
              ...(meta ? { _meta: meta } : {}),
            },
          });
          queueMicrotask(() => {
            emitUpdate(sessionId, {
              sessionUpdate: "available_commands_update",
              availableCommands: this.behavior.commands ?? DEFAULT_COMMANDS,
            });
            emitUpdate(sessionId, {
              sessionUpdate: "usage_update",
              used: 0,
              size: 1_048_576,
            });
          });
          return;
        }

        case "session/fork": {
          const source = this.sessions.get(String(params.sessionId));
          if (!source) {
            sendFrame({ jsonrpc: "2.0", id, error: { code: -32002, message: "Session not found" } });
            return;
          }
          const failure = this.behavior.onFork?.(source);
          if (failure === "unsupported") {
            sendFrame({ jsonrpc: "2.0", id, error: { code: -32601, message: "Unknown method" } });
            return;
          }
          const sessionId = `fake-agy-session-${this.nextSessionNum++}`;
          const stored = { ...structuredClone(source), sessionId, cwd: String(params.cwd) };
          this.sessions.set(sessionId, stored);
          if (failure === "disconnect") stdout.end();
          else sendFrame({ jsonrpc: "2.0", id, result: { sessionId, configOptions: currentOptions(stored) } });
          return;
        }

        case "session/resume":
        case "session/load": {
          const sessionId = String(params.sessionId ?? "");
          const stored = this.sessions.get(sessionId);
          if (!stored) {
            sendFrame({ jsonrpc: "2.0", id, error: { code: -32602, message: `Session not found: ${sessionId}` } });
            return;
          }
          if (method === "session/resume") {
            const response = this.behavior.onResume?.(stored) ?? { result: { modes: { currentModeId: stored.modeId } } };
            if (response === "disconnect") stdout.end();
            else if (response === "disconnectAfterReply") stdout.end(`${JSON.stringify({ jsonrpc: "2.0", id, result: {} })}\n`);
            else sendFrame({ jsonrpc: "2.0", id, ...response });
            return;
          }
          for (const replay of stored.replayUpdates) {
            emitUpdate(sessionId, replay);
          }
          sendFrame({
            jsonrpc: "2.0",
            id,
            result: {
              sessionId,
              models: { availableModels: DEFAULT_AVAILABLE_MODELS, currentModelId: `${stored.model}-${stored.thoughtLevel}` },
              modes: { currentModeId: stored.modeId, availableModes: [] },
              configOptions: (this.behavior.configOptions ?? currentOptions)(stored),
            },
          });
          for (const trailing of stored.postLoadReplayUpdates ?? []) {
            setTimeout(() => {
              if (!stdout.destroyed) emitUpdate(sessionId, trailing.update);
            }, trailing.delayMs);
          }
          return;
        }

        case "session/set_mode": {
          const sessionId = String(params.sessionId ?? "");
          const modeId = String(params.modeId ?? "default");
          const stored = this.sessions.get(sessionId);
          if (stored) stored.modeId = modeId;
          emitUpdate(sessionId, { sessionUpdate: "current_mode_update", currentModeId: modeId });
          sendFrame({ jsonrpc: "2.0", id, result: {} });
          return;
        }

        case "session/set_config_option": {
          const sessionId = String(params.sessionId ?? "");
          const configId = String(params.configId ?? "");
          const value = String(params.value ?? "");
          const stored = this.sessions.get(sessionId);
          if (stored) {
            if (configId === "model") stored.model = value;
            if (configId === "thought_level") stored.thoughtLevel = value;
            this.behavior.onConfigSet?.(stored, configId, value);
          }
          const configOptions = stored ? (this.behavior.configOptions ?? currentOptions)(stored) : [];
          sendFrame({ jsonrpc: "2.0", id, result: { configOptions } });
          return;
        }

        case "session/close": {
          sendFrame({ jsonrpc: "2.0", id, result: {} });
          return;
        }

        case "session/prompt": {
          const sessionId = String(params.sessionId ?? "");
          const prompt = (params.prompt ?? []) as AcpContentBlock[];
          const stored = this.sessions.get(sessionId);
          if (!stored) {
            sendFrame({ jsonrpc: "2.0", id, error: { code: -32602, message: `Unknown session ${sessionId}` } });
            return;
          }
          const abort = new AbortController();
          activePromptAborts.set(sessionId, abort);

          const firstText = prompt.find((b): b is { type: "text"; text: string } => b.type === "text")?.text ?? "";
          if (firstText) {
            stored.replayUpdates.push({
              sessionUpdate: "user_message_chunk",
              content: { type: "text", text: firstText },
            });
          }

          const recordAndEmit = (update: AcpSessionUpdate) => {
            if (
              update.sessionUpdate === "agent_thought_chunk"
              || update.sessionUpdate === "agent_message_chunk"
              || update.sessionUpdate === "tool_call"
              || update.sessionUpdate === "tool_call_update"
              || update.sessionUpdate === "plan"
            ) {
              stored.replayUpdates.push(update);
            }
            if (update.sessionUpdate === "session_info_update" && typeof update.title === "string") {
              stored.title = update.title;
            }
            emitUpdate(sessionId, update);
          };

          const elicit = (params: Record<string, unknown>) => {
            const reqId = `acp-form-${++this.nextServerReqId}`;
            return new Promise<unknown>((resolve) => {
              pendingServerReqs.set(reqId, resolve);
              sendFrame({ jsonrpc: "2.0", id: reqId, method: "elicitation/create", params: { sessionId, ...params } });
            });
          };
          const requestPermission = (
            toolCall: { toolCallId: string; title?: string; kind?: string; rawInput?: Record<string, unknown> },
            permOptions: AcpPermissionOption[],
          ) => {
            const reqId = `acp-perm-${++this.nextServerReqId}`;
            return new Promise<unknown>((resolve) => {
              pendingServerReqs.set(reqId, resolve);
              sendFrame({
                jsonrpc: "2.0",
                id: reqId,
                method: "session/request_permission",
                params: { sessionId, toolCall, options: permOptions },
              });
            });
          };

          try {
            let res: AcpPromptResult;
            if (this.behavior.onPrompt) {
              res = await this.behavior.onPrompt({
                session: stored,
                prompt,
                emitUpdate: recordAndEmit,
                requestPermission,
                elicit,
                signal: abort.signal,
              });
            } else {
              if (!stored.title) {
                recordAndEmit({ sessionUpdate: "session_info_update", title: "Auto Generated Agy Title" });
              }
              recordAndEmit({ sessionUpdate: "agent_thought_chunk", content: { type: "text", text: "Thinking carefully..." } });
              recordAndEmit({ sessionUpdate: "agent_message_chunk", content: { type: "text", text: `Echo: ${firstText}` } });
              recordAndEmit({ sessionUpdate: "usage_update", used: 12_345, size: 1_048_576 });
              res = {
                stopReason: abort.signal.aborted ? "cancelled" : "end_turn",
                usage: { inputTokens: 12_000, outputTokens: 345, thoughtTokens: 50, totalTokens: 12_395 },
              };
            }
            stored.updatedAt = new Date().toISOString();
            sendFrame({ jsonrpc: "2.0", id, result: res });
          } catch (error) {
            sendFrame({
              jsonrpc: "2.0",
              id,
              error: { code: -32603, message: error instanceof Error ? error.message : String(error) },
            });
          } finally {
            activePromptAborts.delete(sessionId);
          }
          return;
        }
      }
    };

    return {
      stdin,
      stdout,
      pid,
      async close() {
        stdin.end();
        stdout.end();
      },
    };
  };
}
