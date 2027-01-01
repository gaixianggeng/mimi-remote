import { mkdir, mkdtemp, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { Session } from "@mimi/appserver-kit/session/session.ts";
import { createApp } from "../../src/app.ts";
import { FakeAgyWorld, type FakeAgyBehavior } from "./fake-agy.ts";

type Frame = Record<string, unknown>;

export async function routerFixture(behavior: FakeAgyBehavior = {}, env: Record<string, string> = {}) {
  const home = await mkdtemp(path.join(os.tmpdir(), "agy-router-"));
  const cwd = path.join(home, "workspace");
  await mkdir(cwd);
  await mkdir(path.join(home, ".gemini", "antigravity-cli", "conversations"), { recursive: true });
  const world = new FakeAgyWorld(behavior);
  const app = createApp({
    stateDir: path.join(home, "state"),
    log: () => {},
    env: () => ({ ...env, HOME: home }),
    agyExecutable: () => "fake-agy",
    probeAgy: async () => ({ version: "1.6.7" }),
    spawnTransport: world.spawnTransport,
    findExternalHolderPid: world.findExternalHolderPid,
    fetchRateLimits: async () => null,
  });
  const session = new Session("synthetic-phone");
  const frames: Frame[] = [];
  const { generation } = session.attach(undefined, (frame) => frames.push(frame), false);
  let seq = 0;
  const rpc = async <T = Frame>(method: string, params: Frame = {}): Promise<T> => {
    const frame = await app.router.dispatch({ id: ++seq, method, params }, { session, generation });
    if (frame.error) throw new Error(JSON.stringify(frame.error));
    return frame.result as T;
  };
  return {
    home, cwd, app, world, session, frames, rpc,
    async start(params: Frame = {}) {
      const result = await rpc<{ thread: { id: string } }>("thread/start", { cwd, ...params });
      return result.thread.id;
    },
    async prompt(threadId: string, params: Frame = {}) {
      return rpc("turn/start", { threadId, cwd, input: [{ type: "text", text: "test", text_elements: [] }], ...params });
    },
    async waitFor(method: string, ordinal = 1): Promise<Frame> {
      const deadline = Date.now() + 3_000;
      while (Date.now() < deadline) {
        const frame = frames.filter((f) => f.method === method)[ordinal - 1];
        if (frame) return frame;
        await Bun.sleep(5);
      }
      throw new Error("Missing frame " + method);
    },
    respond(id: unknown, result: Frame) {
      app.manager.handleClientResponse(session, generation, { jsonrpc: "2.0", id, result });
    },
    async close() {
      app.manager.unsubscribeSession(session);
      await app.close();
      await rm(home, { recursive: true, force: true });
    },
  };
}
