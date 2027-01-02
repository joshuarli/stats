import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { test } from "node:test";
import { createBindingProducer, formatTraceparent, parseTraceparent, sampledTraceFlags, traceFlagsSampled } from "../../../packages/producer/src/index.ts";
import { decodeBatch } from "../../src/observe/ingest/codec.ts";
import { encodeBatch } from "../support/observe-ingest.ts";

const FIXTURES = resolve(import.meta.dirname, "../../../fixtures/observe-ingest");
const SERVICE = "tansu";

interface TraceContextFixture {
  readonly parse: readonly { readonly input: string; readonly result: { readonly traceId: string; readonly parentSpanId: string; readonly traceFlags: string } | null }[];
  readonly format: readonly { readonly traceId: string; readonly spanId: string; readonly traceFlags: string; readonly result: string | null }[];
}

interface SamplingFixture {
  readonly operation: string;
  readonly rates: readonly {
    readonly rate: number;
    readonly cases: readonly { readonly traceId: string; readonly outcome: string; readonly errorCode?: string; readonly keep: boolean }[];
  }[];
}

await test("traceparent parsing and formatting follow the shared vectors", () => {
  const fixture = JSON.parse(readFileSync(join(FIXTURES, "trace-context.json"), "utf8")) as TraceContextFixture;
  assert.ok(fixture.parse.length > 0);
  assert.ok(fixture.format.length > 0);
  for (const vector of fixture.parse) assert.deepEqual(parseTraceparent(vector.input), vector.result, vector.input);
  for (const vector of fixture.format) {
    assert.equal(formatTraceparent(vector.traceId, vector.spanId, vector.traceFlags), vector.result, `${vector.traceId} ${vector.spanId} ${vector.traceFlags}`);
  }
});

interface RootSamplingFixture {
  readonly operation: string;
  readonly flags: readonly { readonly traceFlags: string; readonly sampled: boolean }[];
  readonly rates: readonly {
    readonly rate: number;
    readonly cases: readonly { readonly traceId: string; readonly sampled?: boolean; readonly outcome: string; readonly errorCode?: string; readonly keep: boolean }[];
  }[];
}

await test("the root's keep decision round-trips through the traceparent flags and overrides the local rate downstream", async () => {
  const fixture = JSON.parse(readFileSync(join(FIXTURES, "root-sampling.json"), "utf8")) as RootSamplingFixture;
  for (const { traceFlags, sampled } of fixture.flags) assert.equal(traceFlagsSampled(traceFlags), sampled, traceFlags);
  assert.equal(traceFlagsSampled("1"), false);
  assert.equal(traceFlagsSampled("zz"), false);
  assert.equal(sampledTraceFlags(true), "01");
  assert.equal(sampledTraceFlags(false), "00");
  const now = 1_793_966_400_000;
  for (const [rateIndex, group] of fixture.rates.entries()) {
    const sent: string[] = [];
    const producer = createBindingProducer({
      service: SERVICE, release: "9df651c1a2b3", batchSize: 128, flushIntervalMs: 60_000, now: () => now,
      sample: { [fixture.operation]: group.rate },
      postBatch: async body => {
        const decoded = decodeBatch(body, { service: SERVICE, nowMs: now });
        assert.ok(decoded.ok);
        sent.push(...decoded.batch.events.map(event => event.eventId));
        assert.ok(decoded.batch.events.every(event => !("sampled" in (event.trace ?? {}))));
        return Response.json({ accepted: decoded.batch.events.length, duplicate: 0 });
      }
    });
    const expected: string[] = [];
    for (const [caseIndex, item] of group.cases.entries()) {
      const eventId = `r${rateIndex}-c${caseIndex}`;
      if (item.keep) expected.push(eventId);
      producer.record({
        eventId, atMs: now - 1000, operation: fixture.operation, outcome: item.outcome, durationMs: 1,
        work: {}, trace: { traceId: item.traceId, spanId: "00000000000000a1", ...(item.sampled === undefined ? {} : { sampled: item.sampled }) },
        ...(item.errorCode === undefined ? {} : { errorCode: item.errorCode })
      });
    }
    await producer.flush();
    assert.deepEqual(sent.sort(), expected.sort(), `rate ${group.rate}`);
    await producer.shutdown();
  }
});

await test("an operation without a configured rate keeps everything whatever the root decided, and a non-boolean decision is invalid", async () => {
  const sent: string[] = [];
  const producer = createBindingProducer({
    service: SERVICE, release: "9df651c1a2b3", batchSize: 128, flushIntervalMs: 60_000, now: () => 1_793_966_400_000,
    sample: { "other.operation": 0.1 },
    postBatch: async body => {
      const decoded = decodeBatch(body, { service: SERVICE, nowMs: 1_793_966_400_000 });
      assert.ok(decoded.ok);
      sent.push(...decoded.batch.events.map(event => event.eventId));
      return Response.json({ accepted: decoded.batch.events.length, duplicate: 0 });
    }
  });
  const base = { operation: "note.save", outcome: "ok", durationMs: 1, work: {}, atMs: 1_793_966_399_000 };
  const trace = { traceId: "0123456789abcdef0123456789abcdef", spanId: "0123456789abcdef" };
  producer.record({ ...base, eventId: "unlisted", trace: { ...trace, sampled: false } });
  producer.record({ ...base, eventId: "invalid", trace: { ...trace, sampled: "yes" as unknown as boolean } });
  await producer.flush();
  assert.deepEqual(sent, ["unlisted"]);
  assert.equal(producer.stats().dropped, 1);
  await producer.shutdown();
});

await test("the parent-span golden frame is byte-identical through producer and receiver", async () => {
  const text = readFileSync(join(FIXTURES, "golden-parent.json"), "utf8").trim();
  const decoded = decodeBatch(text, { service: SERVICE, nowMs: 1793966400000 });
  assert.ok(decoded.ok);
  assert.equal(decoded.batch.events[0]?.trace?.parentSpanId, "fedcba9876543210");
  assert.equal(decoded.batch.events[1]?.trace?.parentSpanId, undefined);
  assert.equal(encodeBatch({ events: decoded.batch.events }), text);
  const sent: string[] = [];
  const producer = createBindingProducer({
    service: SERVICE, release: "9df651c1a2b3", batchSize: 2, flushIntervalMs: 60_000, now: () => 1793966400000,
    postBatch: async body => {
      const incoming = decodeBatch(body, { service: SERVICE, nowMs: 1793966400000 });
      assert.ok(incoming.ok);
      sent.push(JSON.stringify({ events: incoming.batch.events.map(({ delivery: _delivery, ...event }) => event) }));
      return Response.json({ accepted: incoming.batch.events.length, duplicate: 0 });
    }
  });
  for (const event of decoded.batch.events) {
    producer.record({
      operation: event.operation, outcome: event.outcome, durationMs: event.durationMs, work: event.work,
      eventId: event.eventId, atMs: event.atMs,
      ...(event.instance === undefined ? {} : { instance: event.instance }),
      ...(event.host === undefined ? {} : { host: event.host }),
      ...(event.trace === undefined ? {} : { trace: event.trace })
    });
  }
  await producer.flush();
  await producer.shutdown();
  assert.deepEqual(sent, [text]);
});

await test("success sampling and failure retention match the shared cross-language vectors", async () => {
  const fixture = JSON.parse(readFileSync(join(FIXTURES, "sampling.json"), "utf8")) as SamplingFixture;
  const now = 1_793_966_400_000;
  for (const [rateIndex, group] of fixture.rates.entries()) {
    const sent: string[] = [];
    const producer = createBindingProducer({
      service: SERVICE, release: "9df651c1a2b3", batchSize: 128, flushIntervalMs: 60_000, now: () => now,
      sample: { [fixture.operation]: group.rate },
      postBatch: async body => {
        const decoded = decodeBatch(body, { service: SERVICE, nowMs: now });
        assert.ok(decoded.ok);
        sent.push(...decoded.batch.events.map(event => event.eventId));
        return Response.json({ accepted: decoded.batch.events.length, duplicate: 0 });
      }
    });
    const expected: string[] = [];
    for (const [caseIndex, item] of group.cases.entries()) {
      const eventId = `r${rateIndex}-c${caseIndex}`;
      if (item.keep) expected.push(eventId);
      producer.record({
        eventId, atMs: now - 1000, operation: fixture.operation, outcome: item.outcome, durationMs: 1,
        work: {}, trace: { traceId: item.traceId, spanId: "00000000000000a1" },
        ...(item.errorCode === undefined ? {} : { errorCode: item.errorCode })
      });
    }
    await producer.flush();
    assert.deepEqual(sent.sort(), expected.sort(), `rate ${group.rate}`);
    await producer.shutdown();
  }
});

await test("the producer rejects invalid parent span ids and keeps old events without one", async () => {
  const sent: string[] = [];
  const producer = createBindingProducer({
    service: SERVICE, release: "9df651c1a2b3", batchSize: 128, flushIntervalMs: 60_000, now: () => 1_793_966_400_000,
    postBatch: async body => {
      const decoded = decodeBatch(body, { service: SERVICE, nowMs: 1_793_966_400_000 });
      assert.ok(decoded.ok);
      sent.push(...decoded.batch.events.map(event => event.eventId));
      return Response.json({ accepted: decoded.batch.events.length, duplicate: 0 });
    }
  });
  const base = { operation: "note.save", outcome: "ok", durationMs: 1, work: {}, atMs: 1_793_966_399_000 };
  const trace = { traceId: "0123456789abcdef0123456789abcdef", spanId: "0123456789abcdef" };
  for (const [index, parentSpanId] of ["0000000000000000", "0123456789ABCDEF", "0123456789abcde", "not-a-span-id"].entries()) {
    producer.record({ ...base, eventId: `invalid-${index}`, trace: { ...trace, parentSpanId } });
  }
  producer.record({ ...base, eventId: "same-span", trace: { ...trace, parentSpanId: trace.spanId } });
  producer.record({ ...base, eventId: "root", trace });
  producer.record({ ...base, eventId: "child", trace: { ...trace, parentSpanId: "fedcba9876543210" } });
  await producer.flush();
  assert.deepEqual(sent.sort(), ["child", "root"]);
  await producer.shutdown();
});
