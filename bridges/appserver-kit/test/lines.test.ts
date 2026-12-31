import { describe, expect, test } from "bun:test";
import { Buffer } from "node:buffer";
import { Readable } from "node:stream";
import { MAX_LINE_BYTES, readLines, type LineEvent } from "../src/rpc/lines.ts";

/** 收集 readLines 产出的全部事件。 */
async function collectEvents(stream: Readable, maxBytes?: number): Promise<LineEvent[]> {
  const events: LineEvent[] = [];
  const iterator = maxBytes === undefined ? readLines(stream) : readLines(stream, maxBytes);
  for await (const event of iterator) {
    events.push(event);
  }
  return events;
}

/** 构造 objectMode 可控流，防止异步迭代把多次写入合并为单个 chunk，并计数实际产出分片。 */
function chunkedStream(chunks: ReadonlyArray<Buffer | string>): {
  stream: Readable;
  yieldedCount: () => number;
} {
  let count = 0;
  async function* generate() {
    for (const chunk of chunks) {
      count += 1;
      yield chunk;
    }
  }
  return {
    stream: Readable.from(generate(), { objectMode: true }),
    yieldedCount: () => count,
  };
}

describe("readLines", () => {
  test("L1: exports MAX_LINE_BYTES as 32 MiB", () => {
    expect(MAX_LINE_BYTES).toBe(32 * 1024 * 1024);
  });

  test("L2: splits single chunk with LF, CRLF, surrounding whitespace, and blank lines", async () => {
    const input = Buffer.from('  {"a":1}  \n\r\n   \t \n{"b":2}\r\n', "utf8");
    const { stream, yieldedCount } = chunkedStream([input]);
    const events = await collectEvents(stream);

    expect(yieldedCount()).toBe(1);
    expect(events).toEqual([
      { type: "line", text: '{"a":1}' },
      { type: "line", text: '{"b":2}' },
    ]);
  });

  test("L3: reassembles lines split into 1-byte chunks without coalescing", async () => {
    const raw = Buffer.from('{"id":1,"ok":true}\n{"id":2,"msg":"hi"}\n', "utf8");
    const oneByteChunks: Buffer[] = [];
    for (let i = 0; i < raw.length; i += 1) {
      oneByteChunks.push(raw.subarray(i, i + 1));
    }
    const { stream, yieldedCount } = chunkedStream(oneByteChunks);
    const events = await collectEvents(stream);

    expect(yieldedCount()).toBe(raw.length);
    expect(events).toEqual([
      { type: "line", text: '{"id":1,"ok":true}' },
      { type: "line", text: '{"id":2,"msg":"hi"}' },
    ]);
  });

  test("L4: preserves multi-byte UTF-8 characters split mid-codepoint across chunks", async () => {
    const expected = '{"text":"中文🙂🚀"}';
    const raw = Buffer.from(`${expected}\n`, "utf8");
    // 确认多字节字符起始位置并在 3 字节汉字与 4 字节 emoji 内部切分。
    const zhIndex = raw.indexOf(Buffer.from("中", "utf8"));
    const emojiIndex = raw.indexOf(Buffer.from("🙂", "utf8"));
    expect(zhIndex).toBeGreaterThan(0);
    expect(emojiIndex).toBeGreaterThan(zhIndex);

    const slices = [
      raw.subarray(0, zhIndex + 1), // 切开“中”的第 1 / 后 2 字节
      raw.subarray(zhIndex + 1, zhIndex + 4), // 跨到“文”的第 1 字节
      raw.subarray(zhIndex + 4, emojiIndex + 2), // 切开“🙂”的前 2 / 后 2 字节
      raw.subarray(emojiIndex + 2, emojiIndex + 5), // 跨到“🚀”的第 1 字节
      raw.subarray(emojiIndex + 5),
    ];
    expect(slices.every((slice) => slice.length > 0)).toBe(true);

    const { stream, yieldedCount } = chunkedStream(slices);
    const events = await collectEvents(stream);

    expect(yieldedCount()).toBe(slices.length);
    expect(events).toEqual([{ type: "line", text: expected }]);
    const line = events[0];
    if (line?.type === "line") {
      expect(line.text.includes("\uFFFD")).toBe(false);
    }
  });

  test("L5: emits trailing non-empty line without newline at EOF and skips blank/empty tails", async () => {
    const withTail = chunkedStream([Buffer.from('{"eof":true}', "utf8")]);
    expect(await collectEvents(withTail.stream)).toEqual([
      { type: "line", text: '{"eof":true}' },
    ]);

    const whitespaceTail = chunkedStream([Buffer.from("  \r\t ", "utf8")]);
    expect(await collectEvents(whitespaceTail.stream)).toEqual([]);

    const empty = chunkedStream([]);
    expect(await collectEvents(empty.stream)).toEqual([]);
  });

  test("L6: accepts string chunks via object-mode stream", async () => {
    const { stream, yieldedCount } = chunkedStream(['{"k":"中', '文"}\n']);
    const events = await collectEvents(stream);

    expect(yieldedCount()).toBe(2);
    expect(events).toEqual([{ type: "line", text: '{"k":"中文"}' }]);
  });

  test("L7: enforces exact maxBytes boundary (including CR before LF) and recovers on next line", async () => {
    const payload = Buffer.from(
      "12345678\n" + // 8 B == maxBytes -> line
        "12345678\r\n" + // 9 B (含 CR) > maxBytes -> oversize
        "123456789\n" + // 9 B > maxBytes -> oversize
        "ok\n",
      "utf8",
    );
    const { stream } = chunkedStream([payload]);
    const events = await collectEvents(stream, 8);

    expect(events).toEqual([
      { type: "line", text: "12345678" },
      { type: "oversize" },
      { type: "oversize" },
      { type: "line", text: "ok" },
    ]);
  });

  test("L8: emits exactly one oversize event for multi-chunk oversize line and resumes in same chunk", async () => {
    const recovery = '{"ok":1}';
    expect(Buffer.byteLength(recovery, "utf8")).toBe(8);

    const chunks = [
      Buffer.from("123456", "utf8"), // 6 B <= 10
      Buffer.from("789012", "utf8"), // 累计 12 B > 10 -> 立即 yield 1 次 oversize 并进入 discarding
      Buffer.from("a".repeat(20), "utf8"), // discarding 中静默丢弃
      Buffer.from(`1234567890\n${recovery}\n`, "utf8"), // 结束超限行并同 chunk 恢复
    ];
    const { stream, yieldedCount } = chunkedStream(chunks);
    const events = await collectEvents(stream, 10);

    expect(yieldedCount()).toBe(4);
    expect(events).toEqual([
      { type: "oversize" },
      { type: "line", text: recovery },
    ]);
  });

  test("L9: emits one oversize event and no tail fragment when oversize line ends at EOF", async () => {
    const chunks = [
      Buffer.from("1234567", "utf8"),
      Buffer.from("1234567", "utf8"),
      Buffer.from("1234567", "utf8"),
    ];
    const { stream, yieldedCount } = chunkedStream(chunks);
    const events = await collectEvents(stream, 10);

    expect(yieldedCount()).toBe(3);
    expect(events).toEqual([{ type: "oversize" }]);
  });

  test("L10: discards consecutive oversize lines and enforces default 32 MiB MAX_LINE_BYTES", async () => {
    const consecutive = chunkedStream([Buffer.from("12345\n67890\nok\n", "utf8")]);
    expect(await collectEvents(consecutive.stream, 4)).toEqual([
      { type: "oversize" },
      { type: "oversize" },
      { type: "line", text: "ok" },
    ]);

    // 复用单个 1 MiB Buffer 推送 33 块，覆盖默认 MAX_LINE_BYTES（32 MiB）边界。
    const oneMiB = Buffer.alloc(1024 * 1024, 0x61);
    let yielded = 0;
    async function* generate33MiB() {
      for (let i = 0; i < 33; i += 1) {
        yielded += 1;
        yield oneMiB;
      }
      yielded += 1;
      yield Buffer.from('\n{"ok":1}\n', "utf8");
    }
    const stream = Readable.from(generate33MiB(), { objectMode: true });
    const events = await collectEvents(stream);

    expect(yielded).toBe(34);
    expect(events).toEqual([
      { type: "oversize" },
      { type: "line", text: '{"ok":1}' },
    ]);
  });
});
