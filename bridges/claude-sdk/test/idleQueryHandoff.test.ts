import { expect, test } from "bun:test";
import { runSettingsFor } from "../src/runtime/settings.ts";
import { ThreadRuntime, type RuntimeHost, type TurnRequest } from "../src/runtime/threadRuntime.ts";
import { ScriptedQuery } from "./support/scripted-query.ts";

const userTurn = (body: string): TurnRequest => ({
  input: [{ type: "text", text: body, text_elements: [] }],
  clientUserMessageId: null,
  settings: {},
});

class ObservedQuery extends ScriptedQuery {
  readonly inputSeen = Promise.withResolvers<void>();

  override attach(prompt: AsyncIterable<unknown>) {
    void (async () => {
      for await (const message of prompt) {
        this.sent.push(message as Record<string, unknown>);
        this.inputSeen.resolve();
      }
    })();
  }
}

async function withIdleQueryClosing(
  check: (runtime: ThreadRuntime, queries: ObservedQuery[], started: unknown[], finishClose: () => void) => Promise<void>,
) {
  const closeEntered = Promise.withResolvers<void>();
  const allowExit = Promise.withResolvers<void>();
  const queries: ObservedQuery[] = [];
  const started: unknown[] = [];
  class DelayedCloseQuery extends ObservedQuery {
    override close() {
      closeEntered.resolve();
      void allowExit.promise.then(() => super.close());
    }
  }
  const runtime = new ThreadRuntime("test-thread", process.cwd(), {
    idleCloseMs: 1,
    ownPids: new Set(),
    claudeExecutable: () => "unused",
    log: () => {},
    processReady: () => {},
    request: async () => undefined,
    turnFinished: () => {},
    publish: (_threadId, method, params) => {
      if (method === "turn/started") started.push(params.turn);
    },
    startQuery: (({ prompt }: { prompt: AsyncIterable<unknown> }) => {
      const query = queries.length ? new ObservedQuery() : new DelayedCloseQuery();
      queries.push(query);
      query.attach(prompt);
      return query;
    }) as unknown as RuntimeHost["startQuery"],
  }, runSettingsFor({ sandbox: "dangerFullAccess" }), false);
  try {
    const warm = await runtime.startTurn(userTurn("first"));
    queries[0]!.emit({ type: "result", subtype: "success", user_message_uuids: [warm.id] });
    await closeEntered.promise;
    expect(started).toHaveLength(1);
    await check(runtime, queries, started, allowExit.resolve);
  } finally {
    allowExit.resolve();
    await runtime.close();
  }
}

test("a turn arriving during idle exit uses the replacement query", async () => {
  await withIdleQueryClosing(async (runtime, queries, started, finishClose) => {
    const pending = runtime.startTurn(userTurn("next")).then(
      (turn) => ({ turn }),
      (error) => ({ error }),
    );
    await Bun.sleep(0);
    expect(started).toHaveLength(1);
    expect(queries).toHaveLength(1);
    expect(runtime.activeTurnId).toBeDefined();
    finishClose();
    const result = await pending;
    expect(result).toHaveProperty("turn");
    if (!("turn" in result)) throw result.error;
    expect(started).toHaveLength(2);
    expect(queries).toHaveLength(2);
    const replacement = queries[1]!;
    await replacement.inputSeen.promise;
    expect(queries[0]!.sent).toHaveLength(1);
    expect(replacement.sent.map((message) => message.uuid)).toEqual([result.turn.id]);
  });
});

test("yield during idle exit refuses the reserved turn without opening a replacement", async () => {
  await withIdleQueryClosing(async (runtime, queries, started, finishClose) => {
    const pending = runtime.startTurn(userTurn("next")).then(
      (turn) => ({ turn }),
      (error) => ({ error }),
    );
    const yielded = runtime.yieldToHolder();
    finishClose();
    await yielded;
    expect(await pending).toMatchObject({ error: { data: { reason: "owned_elsewhere", retryable: true } } });
    expect(started).toHaveLength(1);
    expect(queries).toHaveLength(1);
    expect(runtime.activeTurnId).toBeUndefined();
  });
});
