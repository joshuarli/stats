import assert from "node:assert/strict";
import { test } from "node:test";
import { decodeBatch } from "../../src/observe/ingest/codec.ts";
import { toApplicationEvent, APPLICATION_EVENTS_SERVICE } from "../../src/observe/application/sink.ts";
import type { OperationSummary } from "../../src/observe/producer/channel.ts";

const NOW = 1_793_510_415_000;
const OPTIONS = { post: () => Promise.resolve(true), now: () => NOW, release: "stats-eval-1234567" } as const;

const INGEST: OperationSummary = {
  operation: "host.ingest",
  rows: { read: 3, written: 5, statements: 4 },
  durationMs: 17,
  work: { received: 10, persisted: 7, duplicate: 2, rejected: { invalid_sample: 1, too_old: 0, conflict: 0 }, inputBytes: 900 }
} as OperationSummary;

const HISTORY: OperationSummary = {
  operation: "host.history",
  rows: { read: 0, written: 0, statements: 1 },
  workloadClass: "24h:cpu",
  work: { points: 60, cells: 120, outputBytes: 4000, cache: "rebuilt" }
} as OperationSummary;

await test("every operation summary becomes an application event that satisfies the ingestion contract", () => {
  for (const summary of [INGEST, HISTORY]) {
    const event = toApplicationEvent(summary, OPTIONS);
    const decoded = decodeBatch(JSON.stringify({ events: [event] }), { service: APPLICATION_EVENTS_SERVICE, nowMs: NOW });
    assert.equal(decoded.ok, true, `${summary.operation}: ${decoded.ok ? "" : decoded.message}`);
    if (decoded.ok) {
      const [parsed] = decoded.batch.events;
      assert.equal(parsed!.operation, summary.operation);
      assert.equal(parsed!.service, APPLICATION_EVENTS_SERVICE);
      assert.equal(parsed!.release, "stats-eval-1234567");
      assert.equal(parsed!.durationMs, summary.durationMs ?? 0);
    }
  }
});

await test("work fields are logical counts with snake_case names and stay within the contract", () => {
  const event = toApplicationEvent(INGEST, OPTIONS);
  const withFlag = { ...INGEST, synthetic: { arbitrary: 1 } };
  const withExtra = { ...INGEST, extra: { arbitrary: 1 } };
  assert.deepEqual(toApplicationEvent(withFlag, OPTIONS).work, toApplicationEvent(withExtra, OPTIONS).work);
  assert.deepEqual(event.work, {
    sql_rows_read: 3,
    sql_rows_written: 5,
    sql_statements: 4,
    received: 10,
    persisted: 7,
    duplicate: 2,
    input_bytes: 900,
    rejected_invalid_sample: 1,
    rejected_too_old: 0,
    rejected_conflict: 0
  });
  const wide = toApplicationEvent({ ...INGEST, work: Object.fromEntries(Array.from({ length: 40 }, (_unused, index) => [`field${index}`, index])) } as unknown as OperationSummary, OPTIONS);
  assert.ok(Object.keys(wide.work).length <= 16);
});

await test("the TypeScript producer bounds diagnostics before encoding", async () => {
  const { createProducer } = await import("../../../packages/producer/src/index.ts");
  let sent: { events: { diagnostics: { name: string; message: string; frames: string[] } }[] } | undefined;
  const producer = createProducer({ endpoint: "https://example.test", service: "stats", token: "test", release: "v1", now: () => NOW, newEventId: () => "event-1", fetch: async (_url, init) => {
    if (typeof init?.body !== "string") throw new TypeError("expected JSON body");
    sent = JSON.parse(init.body) as typeof sent;
    return Response.json({ accepted: 1, duplicate: 0 });
  } });
  producer.record({ operation: "deployments.api", outcome: "error", durationMs: 1, errorCode: "deployments.api", diagnostics: { version: 1, name: "x".repeat(200), message: "m".repeat(600), frames: Array.from({ length: 40 }, () => "f".repeat(600)) } });
  await producer.flush();
  const diagnostic = sent!.events[0]!.diagnostics;
  assert.equal(diagnostic.name.length, 128);
  assert.equal(diagnostic.message.length, 512);
  assert.equal(diagnostic.frames.length, 32);
  assert.ok(diagnostic.frames.every(frame => frame.length === 512));
  await producer.shutdown();
});
