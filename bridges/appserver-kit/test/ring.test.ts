import { describe, expect, test } from "bun:test";
import { Buffer } from "node:buffer";
import { notificationFrame, type OutboundFrame } from "../src/rpc/frames.ts";
import { SessionRegistry } from "../src/session/registry.ts";
import { ReplayRing, SEQ_FIELD } from "../src/session/ring.ts";
import { Session } from "../src/session/session.ts";

const DEFAULT_MAX_FRAMES = 2048;
const DEFAULT_MAX_BYTES = 16 * 1024 * 1024;
const textEncoder = new TextEncoder();

const note = (n: number): OutboundFrame => notificationFrame("turn/started", { n });

/** 计算盖章后的 UTF-8 JSON 本体字节数（不含末尾 LF，与 ring.ts:43 一致）。 */
function stampedJsonBytes(frame: OutboundFrame, seq: number): number {
  const json = JSON.stringify({ ...frame, [SEQ_FIELD]: seq });
  return Buffer.byteLength(json, "utf8");
}

function expectStrictlyContiguous(seqs: number[], start: number, count: number): void {
  expect(seqs).toHaveLength(count);
  expect(seqs[0]).toBe(start);
  expect(seqs[count - 1]).toBe(start + count - 1);
  for (let i = 1; i < seqs.length; i += 1) {
    expect(seqs[i]).toBe(seqs[i - 1]! + 1);
  }
}

describe("ReplayRing", () => {
  test("R1: starts empty with currentSeq 0 and floorSeq 1", () => {
    const ring = new ReplayRing();
    expect(ring.currentSeq).toBe(0);
    expect(ring.floorSeq).toBe(1);
    expect(ring.replayFrom(0)).toEqual({ ok: true, frames: [] });
    expect(ring.replayFrom(10)).toEqual({ ok: true, frames: [] });
    expect(ring.replayFrom(-1)).toEqual({ ok: false, drift: true });
  });

  test("R2: stamps monotonic _alleycat_seq without mutating caller frame", () => {
    const ring = new ReplayRing();
    const raw: OutboundFrame = Object.freeze({
      jsonrpc: "2.0",
      method: "item/agentMessage/delta",
      params: Object.freeze({ threadId: "thr-test-1", delta: "hello" }),
    });
    const first = ring.push(raw);
    const second = ring.push(raw);
    const third = ring.push(raw);

    expect([first.seq, second.seq, third.seq]).toEqual([1, 2, 3]);
    expect(first.frame[SEQ_FIELD]).toBe(1);
    expect(second.frame[SEQ_FIELD]).toBe(2);
    expect(third.frame[SEQ_FIELD]).toBe(3);
    expect(SEQ_FIELD in raw).toBe(false);
    expect(third.bytes).toBe(stampedJsonBytes(raw, 3));
    expect(ring.currentSeq).toBe(3);
    expect(ring.floorSeq).toBe(1);
  });

  test("R3: enforces default maxFrames (2048) and evicts oldest on overflow", () => {
    const ring = new ReplayRing();
    for (let i = 1; i <= DEFAULT_MAX_FRAMES; i += 1) {
      ring.push(note(i));
    }
    expect(ring.currentSeq).toBe(DEFAULT_MAX_FRAMES);
    expect(ring.floorSeq).toBe(1);
    const full = ring.replayFrom(0);
    expect(full.ok).toBe(true);
    if (full.ok) {
      expectStrictlyContiguous(full.frames.map((e) => e.seq), 1, DEFAULT_MAX_FRAMES);
    }

    ring.push(note(DEFAULT_MAX_FRAMES + 1));
    expect(ring.currentSeq).toBe(2049);
    expect(ring.floorSeq).toBe(2);
    expect(ring.replayFrom(0)).toEqual({ ok: false, drift: true });
    const afterOne = ring.replayFrom(1);
    expect(afterOne.ok).toBe(true);
    if (afterOne.ok) {
      expectStrictlyContiguous(afterOne.frames.map((e) => e.seq), 2, DEFAULT_MAX_FRAMES);
    }

    for (let i = 2050; i <= 3000; i += 1) {
      ring.push(note(i));
    }
    expect(ring.currentSeq).toBe(3000);
    expect(ring.floorSeq).toBe(953);
    expect(ring.replayFrom(951)).toEqual({ ok: false, drift: true });
    const afterMany = ring.replayFrom(952);
    expect(afterMany.ok).toBe(true);
    if (afterMany.ok) {
      expectStrictlyContiguous(afterMany.frames.map((e) => e.seq), 953, DEFAULT_MAX_FRAMES);
    }
  });

  test("R4: enforces default maxBytes (16 MiB) exact and +1 byte boundaries on stamped JSON body", () => {
    const emptyFrame: OutboundFrame = { jsonrpc: "2.0", method: "test", params: { text: "" } };
    const overhead = stampedJsonBytes(emptyFrame, 1);
    const quarter = DEFAULT_MAX_BYTES / 4; // 4,194,304 B
    const frameExact: OutboundFrame = {
      jsonrpc: "2.0",
      method: "test",
      params: { text: "a".repeat(quarter - overhead) },
    };
    const framePlusOne: OutboundFrame = {
      jsonrpc: "2.0",
      method: "test",
      params: { text: "a".repeat(quarter - overhead + 1) },
    };

    // (a) 4 帧之和精确等于 16,777,216 B（不含 LF）
    const exactRing = new ReplayRing();
    for (let seq = 1; seq <= 4; seq += 1) {
      const entry = exactRing.push(frameExact);
      expect(entry.bytes).toBe(quarter);
    }
    expect(exactRing.floorSeq).toBe(1);
    const retainedExact = exactRing.replayFrom(0);
    expect(retainedExact.ok).toBe(true);
    if (retainedExact.ok) {
      expect(retainedExact.frames.map((e) => e.seq)).toEqual([1, 2, 3, 4]);
      const sum = retainedExact.frames.reduce((acc, e) => acc + e.bytes, 0);
      expect(sum).toBe(DEFAULT_MAX_BYTES);
    }

    // 推入第 5 条小帧触发淘汰 seq=1
    exactRing.push(note(5));
    expect(exactRing.floorSeq).toBe(2);
    expect(exactRing.replayFrom(0)).toEqual({ ok: false, drift: true });
    const afterFifth = exactRing.replayFrom(1);
    expect(afterFifth.ok).toBe(true);
    if (afterFifth.ok) {
      expect(afterFifth.frames.map((e) => e.seq)).toEqual([2, 3, 4, 5]);
      const sum = afterFifth.frames.reduce((acc, e) => acc + e.bytes, 0);
      expect(sum).toBeLessThanOrEqual(DEFAULT_MAX_BYTES);
    }

    // (b) 3 帧 4,194,304 B + 第 4 帧 4,194,305 B = 16 MiB + 1 B
    const overflowRing = new ReplayRing();
    for (let seq = 1; seq <= 3; seq += 1) {
      expect(overflowRing.push(frameExact).bytes).toBe(quarter);
    }
    expect(overflowRing.push(framePlusOne).bytes).toBe(quarter + 1);
    expect(overflowRing.floorSeq).toBe(2);
    expect(overflowRing.replayFrom(0)).toEqual({ ok: false, drift: true });
    const retainedOverflow = overflowRing.replayFrom(1);
    expect(retainedOverflow.ok).toBe(true);
    if (retainedOverflow.ok) {
      expect(retainedOverflow.frames.map((e) => e.seq)).toEqual([2, 3, 4]);
      const sum = retainedOverflow.frames.reduce((acc, e) => acc + e.bytes, 0);
      expect(sum).toBe(quarter * 2 + quarter + 1);
      expect(sum).toBe(12_582_913);
    }
  });

  test.each(["hello", "中文", "🙂🚀"])(
    "R5: enforces exact UTF-8 stamped JSON body byte boundary for %s",
    (text) => {
      const frame: OutboundFrame = { jsonrpc: "2.0", method: "test", params: { text } };
      const bodyJson = JSON.stringify({ ...frame, [SEQ_FIELD]: 1 });
      const bodyBytes = stampedJsonBytes(frame, 1);
      expect(textEncoder.encode(bodyJson).byteLength).toBe(bodyBytes);

      const exact = new ReplayRing(10, bodyBytes);
      expect(exact.push(frame).bytes).toBe(bodyBytes);
      expect(exact.floorSeq).toBe(1);
      const retained = exact.replayFrom(0);
      expect(retained.ok && retained.frames.map((e) => e.seq)).toEqual([1]);

      const tooSmall = new ReplayRing(10, bodyBytes - 1);
      tooSmall.push(frame);
      expect(tooSmall.currentSeq).toBe(1);
      expect(tooSmall.floorSeq).toBe(2);
      expect(tooSmall.replayFrom(0)).toEqual({ ok: false, drift: true });
      expect(tooSmall.replayFrom(1)).toEqual({ ok: true, frames: [] });
    },
  );

  test("R6: evicts by cumulative UTF-8 bytes and releases evicted budget", () => {
    const text = "中文🙂".repeat(24);
    const frame: OutboundFrame = { jsonrpc: "2.0", method: "test", params: { text } };
    const bodyBytes = stampedJsonBytes(frame, 1);
    expect(Buffer.byteLength(text, "utf8")).toBeGreaterThan(text.length);

    const ring = new ReplayRing(10, bodyBytes * 2);
    ring.push(frame);
    ring.push(frame);
    expect(ring.floorSeq).toBe(1);

    for (let seq = 3; seq <= 6; seq += 1) {
      ring.push(frame);
      expect(ring.currentSeq).toBe(seq);
      expect(ring.floorSeq).toBe(seq - 1);
      expect(ring.replayFrom(seq - 3)).toEqual({ ok: false, drift: true });
      const replay = ring.replayFrom(seq - 2);
      expect(replay.ok && replay.frames.map((e) => e.seq)).toEqual([seq - 1, seq]);
    }
  });

  test("R7: accounts for _alleycat_seq digit width growth (9 -> 10)", () => {
    const frame: OutboundFrame = { jsonrpc: "2.0", method: "tick", params: {} };
    const bytesAt9 = stampedJsonBytes(frame, 9);
    const bytesAt10 = stampedJsonBytes(frame, 10);
    expect(bytesAt10).toBe(bytesAt9 + 1);

    const ring = new ReplayRing(10, bytesAt9);
    for (let seq = 1; seq <= 9; seq += 1) {
      expect(ring.push(frame).bytes).toBe(bytesAt9);
      expect(ring.floorSeq).toBe(seq);
    }
    expect(ring.push(frame).bytes).toBe(bytesAt10);
    expect(ring.currentSeq).toBe(10);
    expect(ring.floorSeq).toBe(11);
    expect(ring.replayFrom(9)).toEqual({ ok: false, drift: true });
    expect(ring.replayFrom(10)).toEqual({ ok: true, frames: [] });
  });

  test("R8: single oversize frame empties prior entries and allows later recovery", () => {
    const threeBudget =
      stampedJsonBytes(note(1), 1) + stampedJsonBytes(note(2), 2) + stampedJsonBytes(note(3), 3);
    const ring = new ReplayRing(10, threeBudget);
    ring.push(note(1));
    ring.push(note(2));
    ring.push(note(3));
    expect(ring.floorSeq).toBe(1);

    ring.push({ jsonrpc: "2.0", method: "big", params: { text: "x".repeat(threeBudget + 64) } });
    expect(ring.currentSeq).toBe(4);
    expect(ring.floorSeq).toBe(5);
    expect(ring.replayFrom(0)).toEqual({ ok: false, drift: true });
    expect(ring.replayFrom(3)).toEqual({ ok: false, drift: true });
    expect(ring.replayFrom(4)).toEqual({ ok: true, frames: [] });

    ring.push(note(5));
    expect(ring.floorSeq).toBe(5);
    const recovered = ring.replayFrom(4);
    expect(recovered.ok && recovered.frames.map((e) => e.seq)).toEqual([5]);
  });

  test("R9: handles maxFrames = 0 without storing entries", () => {
    const ring = new ReplayRing(0, 1024);
    ring.push(note(1));
    ring.push(note(2));
    expect(ring.currentSeq).toBe(2);
    expect(ring.floorSeq).toBe(3);
    expect(ring.replayFrom(0)).toEqual({ ok: false, drift: true });
    expect(ring.replayFrom(1)).toEqual({ ok: false, drift: true });
    expect(ring.replayFrom(2)).toEqual({ ok: true, frames: [] });
  });

  test("R10: handles replayFrom cursor boundaries around floor and currentSeq", () => {
    const ring = new ReplayRing(4);
    for (let i = 1; i <= 7; i += 1) ring.push(note(i));
    expect(ring.floorSeq).toBe(4);
    expect(ring.currentSeq).toBe(7);

    expect(ring.replayFrom(-5)).toEqual({ ok: false, drift: true });
    expect(ring.replayFrom(2)).toEqual({ ok: false, drift: true });
    const atFloorMinusOne = ring.replayFrom(3);
    expect(atFloorMinusOne.ok && atFloorMinusOne.frames.map((e) => e.seq)).toEqual([4, 5, 6, 7]);
    const mid = ring.replayFrom(5);
    expect(mid.ok && mid.frames.map((e) => e.seq)).toEqual([6, 7]);
    expect(ring.replayFrom(7)).toEqual({ ok: true, frames: [] });
    expect(ring.replayFrom(999)).toEqual({ ok: true, frames: [] });
  });

  test("replay keeps the original cursor semantics across gaps and evictions", () => {
    const ring = new ReplayRing(3);
    ring.push(note(1));
    const circular: Record<string, unknown> = {};
    circular.self = circular;
    expect(() => ring.push(notificationFrame("invalid", circular))).toThrow();
    ring.push(note(3));
    ring.push(note(4));

    for (const cursor of [1, 1.5, 2, 2.5, 3, Number.NaN]) {
      const replay = ring.replayFrom(cursor);
      expect(replay.ok && replay.frames.map((frame) => frame.seq)).toEqual(
        [1, 3, 4].filter((seq) => seq > cursor),
      );
    }
    ring.push(note(5));
    expect(ring.replayFrom(1)).toEqual({ ok: false, drift: true });
    const tail = ring.replayFrom(3);
    if (tail.ok) tail.frames.pop();
    const repeat = ring.replayFrom(3);
    expect(repeat.ok && repeat.frames.map((frame) => frame.seq)).toEqual([4, 5]);
  });

  test("R11: replays tail, mid, and large slices on both unwrapped (2048) and wrapped (2053) rings", () => {
    const unwrapped = new ReplayRing();
    for (let i = 1; i <= 2048; i += 1) unwrapped.push(note(i));
    const uTail = unwrapped.replayFrom(2038);
    const uMid = unwrapped.replayFrom(1024);
    const uLarge = unwrapped.replayFrom(10);
    expect(uTail.ok && uMid.ok && uLarge.ok).toBe(true);
    if (uTail.ok) expectStrictlyContiguous(uTail.frames.map((e) => e.seq), 2039, 10);
    if (uMid.ok) expectStrictlyContiguous(uMid.frames.map((e) => e.seq), 1025, 1024);
    if (uLarge.ok) expectStrictlyContiguous(uLarge.frames.map((e) => e.seq), 11, 2038);

    const wrapped = new ReplayRing();
    for (let i = 1; i <= 2053; i += 1) wrapped.push(note(i));
    expect(wrapped.floorSeq).toBe(6);
    expect(wrapped.currentSeq).toBe(2053);
    const wTail = wrapped.replayFrom(2043);
    const wMid = wrapped.replayFrom(1029);
    const wLarge = wrapped.replayFrom(15);
    expect(wTail.ok && wMid.ok && wLarge.ok).toBe(true);
    if (wTail.ok) {
      const seqs = wTail.frames.map((e) => e.seq);
      expectStrictlyContiguous(seqs, 2044, 10);
      expect(seqs.includes(2048) && seqs.includes(2049)).toBe(true);
    }
    if (wMid.ok) expectStrictlyContiguous(wMid.frames.map((e) => e.seq), 1030, 1024);
    if (wLarge.ok) expectStrictlyContiguous(wLarge.frames.map((e) => e.seq), 16, 2038);
  });
});

describe("Session.attach & SessionRegistry.publishAll", () => {
  test("R12: maps ring drift to AttachKind driftReload with empty backlog", () => {
    const session = new Session("client-drift", new ReplayRing(2));
    for (let i = 1; i <= 4; i += 1) session.publish(note(i));

    const fresh = session.attach(1, () => {}, false);
    expect(fresh.kind).toBe("fresh");
    expect(fresh.backlog).toEqual([]);
    expect(fresh.generation).toBe(1);

    const drifted = session.attach(1, () => {}, true);
    expect(drifted.kind).toBe("driftReload");
    expect(drifted.backlog).toEqual([]);
    expect(drifted.floorSeq).toBe(3);
    expect(drifted.currentSeq).toBe(4);
    expect(drifted.generation).toBe(2);

    const resumed = session.attach(2, () => {}, true);
    expect(resumed.kind).toBe("resumed");
    expect(resumed.backlog.map((e) => e.seq)).toEqual([3, 4]);
    expect(resumed.generation).toBe(3);
  });

  test("R13: cursorless reconnect handles drift and filters non-replayable frames after request settlement", () => {
    // (a) 缺口触发 driftReload
    const small = new Session("client-small", new ReplayRing(2));
    const initSmall = small.attach(undefined, () => {}, false);
    small.publish(note(1));
    small.detach(initSmall.generation);
    small.publish(note(2));
    small.publish(note(3));
    small.publish(note(4));
    const smallResumed = small.attach(undefined, () => {}, true);
    expect(smallResumed.kind).toBe("driftReload");
    expect(smallResumed.backlog).toEqual([]);

    // (b) 断连后入环普通通知、服务端请求、客户端响应、同一 requestId 结算与 resolved 通知
    const session = new Session("client-filter");
    const first = session.attach(undefined, () => {}, false);
    session.publish(note(1)); // seq=1（在线投递，lastAttemptedSeq=1）
    session.detach(first.generation);

    session.publish(note(2)); // seq=2
    const requestId = "req-test-1";
    session.publishRequest(requestId, "item/commandExecution/requestApproval", {
      threadId: "thr-test-1",
      itemId: "cmd-1",
    }); // seq=3（服务端请求，不可从环补发）
    expect(session.hasOutstanding(requestId)).toBe(true);
    session.ring.push({ jsonrpc: "2.0", id: 9, result: {} }); // seq=4（客户端响应，防御性过滤）
    session.resolveRequest(requestId);
    expect(session.hasOutstanding(requestId)).toBe(false);
    session.publish(
      notificationFrame("serverRequest/resolved", { threadId: "thr-test-1", requestId }),
    ); // seq=5

    const replayOut: OutboundFrame[] = [];
    const resumed = session.attach(undefined, (frame) => replayOut.push(frame), true);
    expect(resumed.kind).toBe("resumed");
    expect(resumed.backlog.map((e) => e.seq)).toEqual([1, 2, 5]);
    session.sendReplay(resumed.generation);
    expect(replayOut).toEqual([]);
  });

  test("R14: publishAll fans out once, keeps detached sink silent, and delivers single frame via flushBacklog", () => {
    const registry = new SessionRegistry();
    const s1 = registry.resolve("s1").session;
    const s2 = registry.resolve("s2").session;
    const s3 = registry.resolve("s3").session;
    const anon = new Session("anonymous");

    for (let i = 1; i <= 3; i += 1) s1.ring.push(note(i));

    const s1Out: OutboundFrame[] = [];
    const s2Out: OutboundFrame[] = [];
    const anonOut: OutboundFrame[] = [];
    let detachedCalls = 0;

    s1.attach(undefined, (frame) => s1Out.push(frame), false);
    s2.attach(undefined, (frame) => s2Out.push(frame), false);
    const s3Init = s3.attach(undefined, () => {
      detachedCalls += 1;
    }, false);
    s3.detach(s3Init.generation);
    anon.attach(undefined, (frame) => anonOut.push(frame), false);

    const broadcastFrame = notificationFrame("thread/status/changed", {
      threadId: "thr-test-1",
      status: { type: "idle" },
      canAcceptDirectInput: true,
      claudeOwner: null,
      externalActivity: "idle",
      externalSyncReason: "released",
    });

    registry.publishAll(broadcastFrame, [s1, anon, anon, s3]);

    expect(s1Out).toEqual([{ ...broadcastFrame, [SEQ_FIELD]: 4 }]);
    expect(s2Out).toEqual([{ ...broadcastFrame, [SEQ_FIELD]: 1 }]);
    expect(anonOut).toEqual([{ ...broadcastFrame, [SEQ_FIELD]: 1 }]);
    expect(detachedCalls).toBe(0);

    const replaySinkOut: OutboundFrame[] = [];
    const resumed = s3.attach(0, (frame) => replaySinkOut.push(frame), true);
    expect(resumed.kind).toBe("resumed");
    expect(resumed.backlog.map((e) => e.seq)).toEqual([1]);
    expect(replaySinkOut).toEqual([]);

    s3.flushBacklog(resumed.backlog, resumed.generation);
    expect(detachedCalls).toBe(0);
    expect(replaySinkOut).toEqual([{ ...broadcastFrame, [SEQ_FIELD]: 1 }]);
  });
});
