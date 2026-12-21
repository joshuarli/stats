import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import test from "node:test";
import { createBindingProducer, formatTraceparent, parseTraceparent, sampledTraceFlags, traceFlagsSampled, traceSampled } from "../../../packages/producer/src/index.ts";
import { decodeBatch } from "../../src/observe/ingest/codec.ts";

const NOW = 1_793_966_400_000;
const TRACES = 6_000;
const ROUND = 100;

function traceIdOf(n: number): string {
  return createHash("sha256").update(`trace-${n}`).digest("hex").slice(0, 32);
}

function service(name: string, operation: string, rate: number, kept: Set<string>) {
  return createBindingProducer({
    service: name, release: "release-1", batchSize: 128, flushIntervalMs: 60_000, now: () => NOW, sample: { [operation]: rate },
    postBatch: async body => {
      const decoded = decodeBatch(body, { service: name, nowMs: NOW });
      assert.ok(decoded.ok);
      for (const event of decoded.batch.events) kept.add(event.trace!.traceId);
      return Response.json({ accepted: decoded.batch.events.length, duplicate: 0 });
    }
  });
}

interface Outcome { readonly root: number; readonly child: number; readonly whole: number }

async function run(rootRate: number, childRate: number, carry: boolean): Promise<Outcome> {
  const rootKept = new Set<string>();
  const childKept = new Set<string>();
  const root = service("edge", "http.get.order", rootRate, rootKept);
  const child = service("store", "http.post.reserve", childRate, childKept);
  for (let start = 0; start < TRACES; start += ROUND) {
    for (let n = start; n < start + ROUND; n += 1) {
      const traceId = traceIdOf(n);
      const rootSpan = `${(n + 1).toString(16).padStart(16, "0")}`;
      root.record({ operation: "http.get.order", outcome: "ok", durationMs: 3, work: {}, atMs: NOW - 1000, eventId: `root-${n}`, trace: { traceId, spanId: rootSpan } });
      const outgoing = formatTraceparent(traceId, rootSpan, sampledTraceFlags(traceSampled(traceId, rootRate)));
      assert.ok(outgoing !== null);
      const parent = parseTraceparent(outgoing);
      assert.ok(parent !== null);
      child.record({
        operation: "http.post.reserve", outcome: "ok", durationMs: 4, work: {}, atMs: NOW - 900, eventId: `child-${n}`,
        trace: { traceId: parent.traceId, spanId: `${(n + 1).toString(16).padStart(15, "0")}f`, parentSpanId: parent.parentSpanId, ...(carry ? { sampled: traceFlagsSampled(parent.traceFlags) } : {}) }
      });
    }
    await Promise.all([root.flush(), child.flush()]);
  }
  await Promise.all([root.shutdown(), child.shutdown()]);
  return { root: rootKept.size, child: childKept.size, whole: [...rootKept].filter(id => childKept.has(id)).length };
}

await test("a child at a different rate keeps exactly the traces its root kept when it honors the carried decision", async () => {
  for (const [rootRate, childRate] of [[1, 0.05], [0.05, 1], [0.01, 0.5], [0.5, 0.01], [0.1, 0.1]] as const) {
    const carried = await run(rootRate, childRate, true);
    assert.ok(carried.root > 0, `root ${rootRate}`);
    assert.deepEqual([carried.child, carried.whole], [carried.root, carried.root], `root ${rootRate}, child ${childRate}`);
  }
});

await test("without the carried decision a child at a different rate keeps traces whose root was dropped", async () => {
  const independent = await run(1, 0.05, false);
  assert.equal(independent.root, TRACES);
  assert.ok(independent.child > 0 && independent.child < independent.root, "most root traces have no child span");
  const dropped = await run(0.05, 1, false);
  assert.ok(dropped.child > dropped.root, `${dropped.child} child traces against ${dropped.root} root traces`);
  assert.ok(dropped.whole < dropped.child);
});
