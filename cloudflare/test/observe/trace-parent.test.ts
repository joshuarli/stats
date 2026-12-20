import assert from "node:assert/strict";
import test from "node:test";
import { prepareInvocation, type MessagePolicy } from "../../src/observe/core/model.ts";
import { ingest, ingestExternal, readTrace } from "../../src/observe/core/store.ts";
import { decodeBatch } from "../../src/observe/ingest/codec.ts";
import { receiveEvents } from "../../src/observe/ingest/failures.ts";
import type { ExternalEvent } from "../../src/observe/ingest/model.ts";
import { database, T0, worker } from "./support.ts";

const TRACE_ID = "0123456789abcdef0123456789abcdef";
const POLICY: MessagePolicy = { safeNames: new Set() };

function applicationEvent(eventId: string, service: string, release: string, operation: string, spanId: string, parentSpanId?: string, atMs = T0 - 5000): ExternalEvent {
  return {
    schemaVersion: 1, eventId, atMs, operation, outcome: "ok", durationMs: 7, work: {}, release, service,
    trace: { traceId: TRACE_ID, spanId, ...(parentSpanId === undefined ? {} : { parentSpanId }) }
  };
}

await test("trace detail exposes application spans with releases and parents, including missing parents", async () => {
  const db = database();
  const serviceA = [
    applicationEvent("a-root", "service-a", "release-a", "order.create", "aaaaaaaaaaaaaaaa", undefined, T0 - 5000),
    applicationEvent("a-child", "service-a", "release-a", "order.store", "cccccccccccccccc", "dddddddddddddddd", T0 - 3000)
  ];
  const serviceB = [
    applicationEvent("b-child", "service-b", "release-b", "inventory.reserve", "bbbbbbbbbbbbbbbb", "aaaaaaaaaaaaaaaa", T0 - 4000)
  ];
  ingestExternal(db, "service-a", await receiveEvents("service-a", serviceA), T0);
  ingestExternal(db, "service-b", await receiveEvents("service-b", serviceB), T0);
  const trace = readTrace(db, T0, TRACE_ID);
  assert.ok(trace !== null);
  assert.equal(trace.rootPresent, false);
  assert.deepEqual(trace.spans.map(span => ({
    eventId: span.eventId, service: span.service, release: span.release, operation: span.operation,
    spanId: span.spanId, parentSpanId: span.parentSpanId, missingParent: span.missingParent
  })), [
    { eventId: "a-root", service: "service-a", release: "release-a", operation: "order.create", spanId: "aaaaaaaaaaaaaaaa", parentSpanId: null, missingParent: false },
    { eventId: "b-child", service: "service-b", release: "release-b", operation: "inventory.reserve", spanId: "bbbbbbbbbbbbbbbb", parentSpanId: "aaaaaaaaaaaaaaaa", missingParent: false },
    { eventId: "a-child", service: "service-a", release: "release-a", operation: "order.store", spanId: "cccccccccccccccc", parentSpanId: "dddddddddddddddd", missingParent: true }
  ]);
});

await test("a span whose parent is a worker invocation is not reported missing and nothing is reparented or dropped", async () => {
  const db = database();
  const rootSpan = "1111111111111111";
  const prepared = await prepareInvocation(worker(1, { trace: { traceId: TRACE_ID, spanId: rootSpan } }), POLICY);
  assert.ok(prepared.ok);
  assert.equal(ingest(db, [prepared], T0).accepted, 1);
  const [event] = await receiveEvents("stats", [applicationEvent("app-child", "stats", "stats-1", "sql.query", "2222222222222222", rootSpan)]);
  ingestExternal(db, "stats", [event!], T0);
  const [orphan] = await receiveEvents("stats", [applicationEvent("app-orphan", "stats", "stats-1", "sql.query", "3333333333333333", "9999999999999999")]);
  ingestExternal(db, "stats", [orphan!], T0);
  const trace = readTrace(db, T0, TRACE_ID);
  assert.ok(trace !== null);
  assert.equal(trace.rootPresent, true);
  assert.equal(trace.spans.length, 2);
  assert.deepEqual(trace.spans.map(span => [span.eventId, span.parentSpanId, span.missingParent]), [
    ["app-child", rootSpan, false],
    ["app-orphan", "9999999999999999", true]
  ]);
});

await test("the receiver rejects invalid parent span ids exactly like invalid span ids", () => {
  const base = applicationEvent("event-1", "service-a", "release-a", "order.create", "aaaaaaaaaaaaaaaa");
  const withTrace = (trace: unknown) => JSON.stringify({ events: [{ ...base, trace }] });
  for (const trace of [
    { traceId: TRACE_ID, spanId: "aaaaaaaaaaaaaaaa", parentSpanId: "0000000000000000" },
    { traceId: TRACE_ID, spanId: "aaaaaaaaaaaaaaaa", parentSpanId: "AAAAAAAAAAAAAAAA" },
    { traceId: TRACE_ID, spanId: "aaaaaaaaaaaaaaaa", parentSpanId: "bbbbbbbbbbbbbbb" },
    { traceId: TRACE_ID, spanId: "aaaaaaaaaaaaaaaa", parentSpanId: "aaaaaaaaaaaaaaaa" },
    { traceId: TRACE_ID, spanId: "aaaaaaaaaaaaaaaa", parentSpanId: 7 }
  ]) {
    const result = decodeBatch(withTrace(trace), { service: "service-a", nowMs: T0 });
    assert.equal(result.ok, false);
    if (!result.ok) assert.equal(result.code, "invalid_trace");
  }
  const valid = decodeBatch(withTrace({ traceId: TRACE_ID, spanId: "aaaaaaaaaaaaaaaa", parentSpanId: "bbbbbbbbbbbbbbbb" }), { service: "service-a", nowMs: T0 });
  assert.equal(valid.ok, true);
  if (valid.ok) assert.equal(valid.batch.events[0]?.trace?.parentSpanId, "bbbbbbbbbbbbbbbb");
  const absent = decodeBatch(withTrace({ traceId: TRACE_ID, spanId: "aaaaaaaaaaaaaaaa" }), { service: "service-a", nowMs: T0 });
  assert.equal(absent.ok, true);
  if (absent.ok) assert.equal(absent.batch.events[0]?.trace?.parentSpanId, undefined);
});
