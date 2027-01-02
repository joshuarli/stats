import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createServer, type IncomingMessage, type ServerResponse } from "node:http";
import type { AddressInfo } from "node:net";
import { join, resolve } from "node:path";
import { test } from "node:test";
import { createProducer, MAX_BATCH_BYTES, PRODUCER_PACKAGE, type ProducerConfig } from "../../../packages/producer/src/index.ts";
import { encodeBatch as encodeProducerBatch } from "../../../packages/producer/src/protocol.ts";
import { decodeBatch } from "../../src/observe/ingest/codec.ts";
import { encodeBatch } from "../support/observe-ingest.ts";

const FIXTURES = resolve(import.meta.dirname, "../../../fixtures/observe-ingest");
const SERVICE = "tansu";

interface Received {
  readonly url: string;
  readonly headers: IncomingMessage["headers"];
  readonly body: string;
}

interface Served {
  readonly endpoint: string;
  readonly received: Received[];
  close(): Promise<void>;
}

function json(response: ServerResponse, body: unknown, status = 200): void {
  response.writeHead(status, { "content-type": "application/json" });
  response.end(JSON.stringify(body));
}

async function serve(handler: (request: Received, index: number, response: ServerResponse) => void): Promise<Served> {
  const received: Received[] = [];
  const server = createServer((incoming, outgoing) => {
    let body = "";
    incoming.setEncoding("utf8");
    incoming.on("data", (chunk: string) => { body += chunk; });
    incoming.on("end", () => {
      const entry = { url: incoming.url ?? "", headers: incoming.headers, body };
      received.push(entry);
      handler(entry, received.length - 1, outgoing);
    });
  });
  await new Promise<void>(resolveListen => server.listen(0, "127.0.0.1", resolveListen));
  return {
    endpoint: `http://127.0.0.1:${(server.address() as AddressInfo).port}`,
    received,
    close: () => new Promise<void>(resolveClose => { server.closeAllConnections(); server.close(() => resolveClose()); })
  };
}

function configure(endpoint: string, overrides: Partial<ProducerConfig> = {}): ProducerConfig {
  return {
    endpoint,
    service: SERVICE,
    token: "ingest-token",
    release: "9df651c1a2b3",
    flushIntervalMs: 60_000,
    ...overrides
  };
}

const noSleep = () => Promise.resolve();

await test("the queue cap rejects a bound above 256 events", () => {
  assert.throws(() => createProducer(configure("http://127.0.0.1:9", { queueLimit: 257 })), /integer from 1 to 256/u);
});

await test("every batch names the producer package and version that match package.json, with and without frames", async () => {
  const manifest = JSON.parse(readFileSync(join(FIXTURES, "manifest.json"), "utf8")) as { nowMs: number };
  const published = JSON.parse(readFileSync(resolve(import.meta.dirname, "../../../packages/producer/package.json"), "utf8")) as { name: string; version: string };
  const server = await serve((_request, _index, response) => json(response, { accepted: 1, duplicate: 0 }));
  try {
    for (const frames of [false, true]) {
      const producer = createProducer(configure(server.endpoint, { frames, batchSize: 1, now: () => manifest.nowMs, sleep: noSleep }));
      producer.record({ operation: "note.save", outcome: "ok", durationMs: 1, eventId: `package-${frames}` });
      await producer.shutdown();
    }
    for (const { body } of server.received) {
      const sent = decodeBatch(body, { service: SERVICE, nowMs: manifest.nowMs });
      assert.ok(sent.ok, body);
      assert.deepEqual(sent.batch.producer, { name: published.name, version: published.version });
      assert.deepEqual(PRODUCER_PACKAGE, { name: published.name, version: published.version });
      assert.ok(new TextEncoder().encode(body).length <= MAX_BATCH_BYTES);
    }
    const framed = server.received.filter(({ body }) => body.includes('"intervals":'));
    assert.ok(framed.length > 0);
    assert.ok(framed.every(({ body }) => body.indexOf('"producer":') < body.indexOf('"intervals":')));
    assert.ok(server.received.length > framed.length);
  } finally {
    await server.close();
  }
});

await test("an unconfigured producer is a no-op with no network activity", async () => {
  const producer = createProducer();
  producer.record({ operation: "note.save", outcome: "ok", durationMs: 1 });
  await producer.flush();
  await producer.shutdown();
  assert.deepEqual(producer.stats(), { queued: 0, dropped: 0, sent: 0, duplicates: 0, batches: 0, retries: 0, lastError: null });
  assert.equal(createProducer({ endpoint: "", service: "", token: "", release: "" }).stats().dropped, 0);
});

await test("the producer encodes the golden frame exactly and accepts a duplicate acknowledgment", async () => {
  const manifest = JSON.parse(readFileSync(join(FIXTURES, "manifest.json"), "utf8")) as { nowMs: number };
  const golden = readFileSync(join(FIXTURES, "golden.json"), "utf8").trim();
  const decoded = decodeBatch(golden, { service: SERVICE, nowMs: manifest.nowMs });
  assert.ok(decoded.ok);
  const server = await serve((request, _index, response) => {
    assert.equal(request.url, `/ingest/observe/v1/${SERVICE}/batches`);
    assert.equal(request.headers.authorization, "Bearer ingest-token");
    const sent = decodeBatch(request.body, { service: SERVICE, nowMs: manifest.nowMs });
    assert.ok(sent.ok);
    assert.deepEqual(sent.batch.events.map(event => event.delivery?.sequence), [1, 2]);
    assert.equal(encodeBatch({ events: sent.batch.events.map(({ delivery: _delivery, ...event }) => event) }), golden);
    json(response, { accepted: 0, duplicate: 2 });
  });
  try {
    const producer = createProducer(configure(server.endpoint, { batchSize: 2, now: () => manifest.nowMs, sleep: noSleep }));
    for (const event of decoded.batch.events) {
      producer.record({
        operation: event.operation,
        outcome: event.outcome,
        durationMs: event.durationMs,
        work: event.work,
        eventId: event.eventId,
        atMs: event.atMs,
        ...(event.instance === undefined ? {} : { instance: event.instance }),
        ...(event.host === undefined ? {} : { host: event.host }),
        ...(event.trace === undefined ? {} : { trace: event.trace })
      });
    }
    await producer.flush();
    assert.equal(server.received.length, 1);
    assert.deepEqual(producer.stats(), { queued: 0, dropped: 0, sent: 0, duplicates: 2, batches: 1, retries: 0, lastError: null });
    assert.equal(encodeBatch(decoded.batch), golden);
  } finally {
    await server.close();
  }
});

await test("the producer encodes the failing golden frame with its error codes exactly", async () => {
  const manifest = JSON.parse(readFileSync(join(FIXTURES, "manifest.json"), "utf8")) as { nowMs: number };
  const golden = readFileSync(join(FIXTURES, "golden-error.json"), "utf8").trim();
  const decoded = decodeBatch(golden, { service: SERVICE, nowMs: manifest.nowMs });
  assert.ok(decoded.ok);
  assert.deepEqual(decoded.batch.events.map(event => event.error?.code), ["db.timeout", "upstream-unavailable", undefined]);
  const server = await serve((_request, _index, response) => json(response, { accepted: 3, duplicate: 0 }));
  try {
    const producer = createProducer(configure(server.endpoint, { batchSize: 3, now: () => manifest.nowMs, sleep: noSleep }));
    for (const event of decoded.batch.events) {
      producer.record({
        operation: event.operation,
        outcome: event.outcome,
        durationMs: event.durationMs,
        work: event.work,
        eventId: event.eventId,
        atMs: event.atMs,
        ...(event.instance === undefined ? {} : { instance: event.instance }),
        ...(event.host === undefined ? {} : { host: event.host }),
        ...(event.trace === undefined ? {} : { trace: event.trace }),
        ...(event.error === undefined ? {} : { errorCode: event.error.code })
      });
    }
    await producer.flush();
    assert.equal(server.received.length, 1);
    const sent = decodeBatch(server.received[0]!.body, { service: SERVICE, nowMs: manifest.nowMs });
    assert.ok(sent.ok);
    assert.equal(encodeBatch({ events: sent.batch.events.map(({ delivery: _delivery, ...event }) => event) }), golden);
    assert.equal(encodeBatch(decoded.batch), golden);
  } finally {
    await server.close();
  }
});

await test("an error code on an ok event or outside its pattern is dropped without a request", async () => {
  const server = await serve((_request, _index, response) => json(response, { accepted: 1, duplicate: 0 }));
  try {
    const producer = createProducer(configure(server.endpoint, { batchSize: 1, sleep: noSleep }));
    const rejected = [
      { outcome: "ok", errorCode: "db.timeout" },
      { outcome: "error", errorCode: "" },
      { outcome: "error", errorCode: "db timeout" },
      { outcome: "error", errorCode: "DbTimeout" },
      { outcome: "error", errorCode: "1timeout" },
      { outcome: "error", errorCode: "a".repeat(65) },
      { outcome: "error", errorCode: 7 as unknown as string }
    ];
    for (const input of rejected) producer.record({ operation: "note.save", durationMs: 1, ...input });
    await producer.flush();
    assert.equal(server.received.length, 0);
    assert.deepEqual(producer.stats(), { queued: 0, dropped: rejected.length, sent: 0, duplicates: 0, batches: 0, retries: 0, lastError: "invalid_event" });
    producer.record({ operation: "note.save", outcome: "error", durationMs: 1, errorCode: "a".repeat(64) });
    await producer.flush();
    assert.equal(server.received.length, 1);
  } finally {
    await server.close();
  }
});

await test("a 401 retries once when the token provider has rotated", async () => {
  let token = "old-token";
  const server = await serve((request, index, response) => {
    if (index === 0) {
      assert.equal(request.headers.authorization, "Bearer old-token");
      token = "new-token";
      json(response, { error: { code: "unauthorized", message: "rotated" } }, 401);
      return;
    }
    assert.equal(request.headers.authorization, "Bearer new-token");
    json(response, { accepted: 1, duplicate: 0 });
  });
  try {
    const producer = createProducer(configure(server.endpoint, { batchSize: 1, token: () => token, maxRetries: 2, backoffBaseMs: 1, sleep: noSleep }));
    producer.record({ operation: "note.save", outcome: "ok", durationMs: 5, work: { bytes: 1 } });
    await producer.flush();
    assert.equal(server.received.length, 2);
    assert.deepEqual(producer.stats(), { queued: 0, dropped: 0, sent: 1, duplicates: 0, batches: 1, retries: 1, lastError: null });
  } finally {
    await server.close();
  }
});

await test("a token that cannot be read for a moment is tried again before its batch is dropped", async () => {
  for (const { failures, stats } of [{ failures: 1, stats: { sent: 1, dropped: 0, retries: 1, lastError: null } }, { failures: 3, stats: { sent: 0, dropped: 1, retries: 2, lastError: "token_unavailable" } }]) {
    let reads = 0;
    const producer = createProducer(configure("http://localhost", {
      maxRetries: 2, sleep: noSleep,
      token: () => {
        reads += 1;
        if (reads <= failures) throw new Error("the token file is being replaced");
        return "ingest-token";
      },
      fetch: async (_input, init) => storedAll(init)
    }));
    producer.record({ operation: "note.save", outcome: "ok", durationMs: 5 });
    await producer.shutdown();
    const { sent, dropped, retries, lastError } = producer.stats();
    assert.deepEqual({ sent, dropped, retries, lastError }, stats);
  }
});

await test("retries use exponential backoff with jitter and stop on success", async () => {
  const delays: number[] = [];
  const server = await serve((_request, index, response) => {
    if (index < 2) return json(response, { error: { code: "unavailable", message: "retry" } }, 503);
    json(response, { accepted: 1, duplicate: 0 });
  });
  try {
    const producer = createProducer(configure(server.endpoint, { batchSize: 1, maxRetries: 3, backoffBaseMs: 10, random: () => 0, sleep: async ms => { delays.push(ms); } }));
    producer.record({ operation: "note.save", outcome: "ok", durationMs: 5, work: { bytes: 1 } });
    await producer.flush();
    assert.deepEqual(delays, [5, 10]);
    assert.equal(server.received.length, 3);
    assert.deepEqual(producer.stats(), { queued: 0, dropped: 0, sent: 1, duplicates: 0, batches: 1, retries: 2, lastError: null });
  } finally {
    await server.close();
  }
});

await test("a malformed success body is retried a bounded number of times and then dropped", async () => {
  const server = await serve((_request, _index, response) => {
    response.writeHead(200, { "content-type": "application/json" });
    response.end("not json");
  });
  try {
    const producer = createProducer(configure(server.endpoint, { batchSize: 1, maxRetries: 1, backoffBaseMs: 1, sleep: noSleep }));
    producer.record({ operation: "note.save", outcome: "ok", durationMs: 5, work: { bytes: 1 } });
    await producer.flush();
    assert.equal(server.received.length, 2);
    assert.deepEqual(producer.stats(), { queued: 0, dropped: 1, sent: 0, duplicates: 0, batches: 0, retries: 1, lastError: "malformed_response" });
  } finally {
    await server.close();
  }
});

await test("success acknowledgments require two nonnegative safe integers that account for every event", async () => {
  const invalid = [
    null,
    "text",
    7,
    { duplicate: 0 },
    { accepted: 1 },
    { accepted: "1", duplicate: 0 },
    { accepted: 1, duplicate: "0" },
    { accepted: -1, duplicate: 0 },
    { accepted: 1, duplicate: -1 },
    { accepted: 0.5, duplicate: 0 },
    { accepted: 1, duplicate: Number.MAX_SAFE_INTEGER + 1 },
    { accepted: 0, duplicate: 0 },
    { accepted: 1, duplicate: 1 },
  ];
  for (const ack of invalid) {
    const producer = createProducer(configure("http://localhost", {
      batchSize: 1, maxRetries: 0, fetch: async () => Response.json(ack),
    }));
    producer.record({ operation: "note.save", outcome: "ok", durationMs: 5 });
    await producer.shutdown();
    assert.deepEqual(producer.stats(), {
      queued: 0, dropped: 1, sent: 0, duplicates: 0, batches: 0, retries: 0, lastError: "malformed_response",
    }, JSON.stringify(ack));
  }
});

await test("acknowledgment size includes every chunk and cancels an oversized stream", async () => {
  for (const size of [4096, 4097]) {
    const bytes = new TextEncoder().encode('{"accepted":1,"duplicate":0}'.padEnd(size, " "));
    let canceled = false;
    const body = new ReadableStream({
      start(controller) {
        controller.enqueue(bytes.subarray(0, 12));
        controller.enqueue(bytes.subarray(12));
        if (size === 4096) controller.close();
      },
      pull(controller) { controller.close(); },
      cancel() { canceled = true; },
    }, { highWaterMark: 0 });
    const producer = createProducer(configure("http://localhost", {
      batchSize: 1, maxRetries: 0, fetch: async () => new Response(body),
    }));
    producer.record({ operation: "note.save", outcome: "ok", durationMs: 5 });
    await producer.shutdown();
    const { sent, dropped, lastError } = producer.stats();
    if (size === 4096) {
      assert.deepEqual({ sent, dropped, lastError, canceled }, { sent: 1, dropped: 0, lastError: null, canceled: false });
    } else {
      assert.deepEqual({ sent, dropped, lastError, canceled }, { sent: 0, dropped: 1, lastError: "malformed_response", canceled: true });
    }
  }
});

await test("successful status still requires a complete UTF-8 acknowledgment", async () => {
  const encoder = new TextEncoder();
  const invalidUtf8 = encoder.encode('{"accepted":1,"duplicate":0,"note":"?"}');
  invalidUtf8[invalidUtf8.indexOf(0x3f)] = 0x80;
  let delivered = false;
  const interrupted = new ReadableStream({
    pull(controller) {
      if (delivered) {
        controller.error(new Error("fixture interrupted"));
      } else {
        delivered = true;
        controller.enqueue(encoder.encode('{"accepted":1,"duplicate":0}'));
      }
    },
  }, { highWaterMark: 0 });
  for (const body of [null, invalidUtf8, interrupted]) {
    const producer = createProducer(configure("http://localhost", {
      batchSize: 1, maxRetries: 0, fetch: async () => new Response(body),
    }));
    producer.record({ operation: "note.save", outcome: "ok", durationMs: 5 });
    await producer.shutdown();
    assert.deepEqual(producer.stats(), {
      queued: 0, dropped: 1, sent: 0, duplicates: 0, batches: 0, retries: 0, lastError: "malformed_response",
    });
  }
});

await test("a permanent rejection is not retried, including an oversized body", async () => {
  const server = await serve((_request, _index, response) => json(response, { error: { code: "too_large", message: "too large" } }, 413));
  try {
    const producer = createProducer(configure(server.endpoint, { batchSize: 1, maxRetries: 5, backoffBaseMs: 1, sleep: noSleep }));
    producer.record({ operation: "note.save", outcome: "ok", durationMs: 5, work: { bytes: 1 } });
    await producer.flush();
    assert.equal(server.received.length, 1);
    assert.deepEqual(producer.stats(), { queued: 0, dropped: 1, sent: 0, duplicates: 0, batches: 0, retries: 0, lastError: "http_413" });
  } finally {
    await server.close();
  }
});

await test("a timeout is dropped after the retry budget", async () => {
  const server = await serve(() => {});
  try {
    const producer = createProducer(configure(server.endpoint, { batchSize: 1, timeoutMs: 10, maxRetries: 0, backoffBaseMs: 1, sleep: noSleep }));
    producer.record({ operation: "note.save", outcome: "ok", durationMs: 5, work: { bytes: 1 } });
    await producer.flush();
    assert.deepEqual(producer.stats(), { queued: 0, dropped: 1, sent: 0, duplicates: 0, batches: 0, retries: 0, lastError: "timeout" });
  } finally {
    await server.close();
  }
});

await test("queue overflow drops the oldest event and keeps the newest", async () => {
  const server = await serve((_request, _index, response) => json(response, { accepted: 2, duplicate: 0 }));
  try {
    const producer = createProducer(configure(server.endpoint, { queueLimit: 2, batchSize: 128, now: () => 1_793_966_340_000 }));
    let sequence = 0;
    producer.record({ operation: "note.save", outcome: "ok", durationMs: 1, work: { bytes: 1 }, eventId: `event-${sequence++}` });
    producer.record({ operation: "note.save", outcome: "ok", durationMs: 1, work: { bytes: 2 }, eventId: `event-${sequence++}` });
    producer.record({ operation: "note.save", outcome: "ok", durationMs: 1, work: { bytes: 3 }, eventId: `event-${sequence++}` });
    assert.equal(producer.stats().dropped, 1);
    assert.equal(producer.stats().queued, 2);
    await producer.flush();
    const decoded = decodeBatch(server.received[0]!.body, { service: SERVICE, nowMs: 1_793_966_400_000 });
    assert.ok(decoded.ok);
    assert.deepEqual(decoded.batch.events.map(event => event.work["bytes"]), [2, 3]);
  } finally {
    await server.close();
  }
});

await test("a batch never exceeds 128 events, and shutdown flushes the queue", async () => {
  const server = await serve(({ body }, _index, response) => json(response, storedCounts(body)));
  try {
    const producer = createProducer(configure(server.endpoint, { batchSize: 128, now: () => 1_793_966_340_000 }));
    for (let index = 0; index < 130; index += 1) producer.record({ operation: "note.save", outcome: "ok", durationMs: 1, work: { bytes: index }, eventId: `event-${index.toString().padStart(3, "0")}` });
    await producer.shutdown();
    assert.equal(server.received.length, 2);
    for (const request of server.received) {
      const decoded = decodeBatch(request.body, { service: SERVICE, nowMs: 1_793_966_400_000 });
      assert.ok(decoded.ok);
      assert.ok(decoded.batch.events.length <= 128);
    }
    assert.equal(producer.stats().queued, 0);
    producer.record({ operation: "note.save", outcome: "ok", durationMs: 1, work: { bytes: 1 } });
    assert.equal(producer.stats().dropped, 1);
    assert.equal(producer.stats().lastError, "closed");
  } finally {
    await server.close();
  }
});

await test("an invalid event is dropped without a request", async () => {
  const server = await serve((_request, _index, response) => json(response, { accepted: 1, duplicate: 0 }));
  try {
    const producer = createProducer(configure(server.endpoint, { batchSize: 1 }));
    producer.record({ operation: "Note.Save", outcome: "ok", durationMs: 1, work: { bytes: 1 } });
    await producer.flush();
    assert.equal(server.received.length, 0);
    assert.deepEqual(producer.stats(), { queued: 0, dropped: 1, sent: 0, duplicates: 0, batches: 0, retries: 0, lastError: "invalid_event" });
  } finally {
    await server.close();
  }
});

await test("large events split into bounded batches including delivery snapshots", async () => {
  const server = await serve((request, _index, response) => {
    assert.ok(new TextEncoder().encode(request.body).byteLength <= 64 * 1024);
    const decoded = decodeBatch(request.body, { service: SERVICE, nowMs: Date.now() });
    assert.ok(decoded.ok);
    assert.ok(decoded.batch.events.every(event => event.delivery !== undefined));
    json(response, { accepted: decoded.batch.events.length, duplicate: 0 });
  });
  const producer = createProducer(configure(server.endpoint, { batchSize: 128 }));
  try {
    const work = Object.fromEntries(Array.from({ length: 16 }, (_, index) => [`key${index}${"a".repeat(25)}`, 1_000_000_000_000]));
    for (let index = 0; index < 128; index++) producer.record({ operation: "save", outcome: "ok", durationMs: 1, work });
    await producer.flush();
    assert.equal(producer.stats().sent, 128);
    assert.equal(producer.stats().dropped, 0);
    assert.ok(server.received.length > 1);
  } finally { await producer.shutdown(); await server.close(); }
});

await test("a forwarder preserves per-event source releases and rejects invalid overrides", async () => {
  const server = await serve((_request, _index, response) => json(response, { accepted: 2, duplicate: 0 }));
  const producer = createProducer(configure(server.endpoint));
  try {
    producer.record({ operation: "forward.span", outcome: "ok", durationMs: 1, release: "source-r2" });
    producer.record({ operation: "forward.span", outcome: "ok", durationMs: 1 });
    producer.record({ operation: "forward.span", outcome: "ok", durationMs: 1, release: "unsafe release" });
    await producer.flush();
    const decoded = decodeBatch(server.received[0]!.body, { service: SERVICE, nowMs: Date.now() });
    assert.ok(decoded.ok);
    assert.deepEqual(decoded.batch.events.map(event => event.release), ["source-r2", "9df651c1a2b3"]);
    assert.equal(producer.stats().dropped, 1);
  } finally { await producer.shutdown(); await server.close(); }
});

await test("arrivals during a send coalesce behind the drain boundary", async t => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const bodies: number[][] = [];
  const releases: (() => void)[] = [];
  const fetch: typeof globalThis.fetch = async (_url, init) => {
    const raw = init?.body;
    if (typeof raw !== "string") throw new TypeError("expected a string body");
    const body = JSON.parse(raw) as { events: { delivery: { sequence: number } }[] };
    bodies.push(body.events.map(event => event.delivery.sequence));
    await new Promise<void>(resolveSend => { releases.push(resolveSend); });
    return Response.json({ accepted: body.events.length - 1, duplicate: 1 });
  };
  const producer = createProducer(configure("http://localhost", { batchSize: 2, flushIntervalMs: 100, fetch }));
  const record = () => producer.record({ operation: "save", outcome: "ok", durationMs: 1 });
  record(); record();
  record();
  releases.shift()!();
  await new Promise<void>(resolve => { setImmediate(resolve); });
  assert.deepEqual(bodies, [[1, 2]]);
  assert.equal(producer.stats().queued, 1);
  t.mock.timers.tick(100);
  assert.deepEqual(bodies, [[1, 2], [3]]);
  releases.shift()!();
  await producer.flush();
  assert.deepEqual(producer.stats(), { queued: 0, dropped: 0, sent: 1, duplicates: 2, batches: 2, retries: 0, lastError: null });
  await producer.shutdown();
});

await test("concurrent flush and shutdown honor their boundaries under overflow", async t => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const bodies: number[][] = [];
  const releases: (() => void)[] = [];
  const fetch: typeof globalThis.fetch = async (_url, init) => {
    const raw = init?.body;
    if (typeof raw !== "string") throw new TypeError("expected a string body");
    const body = JSON.parse(raw) as { events: { delivery: { sequence: number } }[] };
    bodies.push(body.events.map(event => event.delivery.sequence));
    await new Promise<void>(resolveSend => { releases.push(resolveSend); });
    return Response.json({ accepted: body.events.length, duplicate: 0 });
  };
  const producer = createProducer(configure("http://localhost", { batchSize: 2, queueLimit: 2, flushIntervalMs: 100, fetch }));
  const record = () => producer.record({ operation: "save", outcome: "ok", durationMs: 1 });
  record(); record(); record(); record(); record();
  assert.equal(producer.stats().dropped, 1);
  assert.equal(producer.stats().lastError, "queue_overflow");
  const flushed = producer.flush();
  record();
  releases.shift()!();
  await new Promise<void>(resolve => { setImmediate(resolve); });
  assert.deepEqual(bodies, [[1, 2], [5]]);
  releases.shift()!();
  await flushed;
  assert.equal(producer.stats().queued, 1);
  const stopped = producer.shutdown();
  record();
  assert.deepEqual(bodies, [[1, 2], [5], [6]]);
  releases.shift()!();
  await stopped;
  t.mock.timers.tick(1000);
  assert.deepEqual(producer.stats(), { queued: 0, dropped: 3, sent: 4, duplicates: 0, batches: 3, retries: 0, lastError: "closed" });
  assert.equal(bodies.length, 3);
});

function intervalsText(text: string): string {
  const marker = '"intervals":';
  const start = text.indexOf(marker);
  if (start < 0) return "[]";
  return text.slice(start + marker.length, text.lastIndexOf("}"));
}

function bodyOfInit(init: RequestInit | undefined): string {
  const body = init?.body;
  if (typeof body !== "string") throw new TypeError("expected a string body");
  return body;
}

function combinedIntervals(bodies: readonly string[]): string {
  const parts = bodies.map(intervalsText).filter(part => part !== "[]").map(part => part.slice(1, -1));
  return `[${parts.join(",")}]`;
}

/** What a receiver answers that stored every event and frame of the batch. */
function storedCounts(body: string): { accepted: number; duplicate: number } {
  const batch = JSON.parse(body) as { events: unknown[]; intervals?: unknown[] };
  return { accepted: batch.events.length + (batch.intervals?.length ?? 0), duplicate: 0 };
}

function storedAll(init: RequestInit | undefined): Response {
  return Response.json(storedCounts(bodyOfInit(init)));
}

await test("the producer body pins events, producer and intervals in that order byte for byte, apart from the package name", () => {
  const fixture = readFileSync(join(FIXTURES, "golden-producer-intervals.json"), "utf8").trim();
  const { events } = JSON.parse(fixture) as { events: Parameters<typeof encodeProducerBatch>[0] };
  assert.equal(encodeProducerBatch(events, [intervalsText(fixture).slice(1, -1)]), fixture.replace('"name":"stats-producer"', `"name":"${PRODUCER_PACKAGE.name}"`));
});

function fixtureIntervals(path: string): string {
  return intervalsText(readFileSync(join(FIXTURES, path), "utf8").trim());
}

interface FixtureStep {
  readonly at: number;
  readonly event: Parameters<ReturnType<typeof createProducer>["record"]>[0];
}

async function produceFixtureFrames(options: { readonly producerId: string; readonly start: number; readonly end: number; readonly steps: readonly FixtureStep[] }): Promise<string> {
  const bodies: string[] = [];
  let current = options.start;
  const producer = createProducer(configure("http://127.0.0.1:9", {
    release: "1.0.0", producerId: options.producerId, frames: true, batchSize: 128, flushIntervalMs: 60_000,
    now: () => current,
    sleep: noSleep,
    fetch: async (_input, init) => {
      bodies.push(bodyOfInit(init));
      return storedAll(init);
    }
  }));
  for (const step of options.steps) {
    current = step.at;
    producer.record(step.event);
  }
  current = options.end;
  await producer.shutdown();
  return combinedIntervals(bodies);
}

await test("the producers reproduce the shared contiguous-lifetime interval frames byte for byte", async () => {
  const produced = await produceFixtureFrames({
    producerId: "producer-tansu-1",
    start: 1793966100000,
    end: 1793966280000,
    steps: [
      { at: 1793966100000, event: { operation: "note.save", outcome: "ok", durationMs: 12, work: { bytes: 1200 } } },
      { at: 1793966110000, event: { operation: "note.save", outcome: "ok", durationMs: 30, work: { bytes: 1200 } } },
      { at: 1793966160000, event: { operation: "note.save", outcome: "error", durationMs: 5, errorCode: "db.timeout" } },
      { at: 1793966170000, event: { operation: "note.save", outcome: "ok", durationMs: 7, work: { bytes: 600 } } }
    ]
  });
  assert.equal(produced, fixtureIntervals("intervals/contiguous-lifetime.json"));
});

await test("the producers reproduce the shared log4/1 histogram interval frame byte for byte", async () => {
  const durations = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 30, 31, 32, 33, 62, 63, 64];
  const produced = await produceFixtureFrames({
    producerId: "producer-hist-1",
    start: 1793966340000,
    end: 1793966400000,
    steps: durations.map(durationMs => ({ at: 1793966340000, event: { operation: "hist.edges", outcome: "ok", durationMs } }))
  });
  assert.equal(produced, fixtureIntervals("intervals/histogram-edges.json"));
});

await test("the producers reproduce the shared empty idle and duplicate interval frames byte for byte", async () => {
  const idle = await produceFixtureFrames({ producerId: "producer-idle-1", start: 1793966100000, end: 1793966400000, steps: [] });
  assert.equal(idle, fixtureIntervals("intervals/empty-idle-frame.json"));
  const duplicate = await produceFixtureFrames({
    producerId: "producer-dup-1", start: 1793966340000, end: 1793966400000,
    steps: [{ at: 1793966340000, event: { operation: "note.save", outcome: "ok", durationMs: 8 } }]
  });
  assert.equal(duplicate, fixtureIntervals("intervals/duplicate-frame.json"));
});

await test("the producers reproduce the shared restart-at-sequence-1 interval frames byte for byte", async () => {
  const oldLifetime = await produceFixtureFrames({
    producerId: "producer-old", start: 1793966040000, end: 1793966100000,
    steps: [{ at: 1793966040000, event: { operation: "note.save", outcome: "ok", durationMs: 10 } }]
  });
  const newLifetime = await produceFixtureFrames({
    producerId: "producer-new", start: 1793966100000, end: 1793966160000,
    steps: [
      { at: 1793966100000, event: { operation: "note.save", outcome: "ok", durationMs: 9 } },
      { at: 1793966100000, event: { operation: "note.save", outcome: "ok", durationMs: 11 } }
    ]
  });
  assert.equal(`[${oldLifetime.slice(1, -1)},${newLifetime.slice(1, -1)}]`, fixtureIntervals("intervals/restart-sequence-1.json"));
});

function framesInBodies(bodies: readonly string[]): { totals: { recorded: number; failed: number; invalid: number; sampledOut: number; eventsDropped: number }; series: { release: string; operation: string; outcome: string; errorCode?: string; count: number; kept: number; durationMsSum: number; durationMsMax: number; buckets: [number, number][]; work: Record<string, [number, number]> }[]; overflow: { series: number; count: number; failed: number }; sequence: number; fromMs: number; toMs: number; final: boolean }[] {
  const frames = [] as ReturnType<typeof framesInBodies>;
  for (const body of bodies) {
    const parsed = JSON.parse(body) as { intervals?: typeof frames };
    frames.push(...(parsed.intervals ?? []));
  }
  return frames;
}

function aggregateSignature(frames: ReturnType<typeof framesInBodies>) {
  return frames.flatMap(frame => frame.series.map(series => ({
    release: series.release, operation: series.operation, outcome: series.outcome,
    errorCode: series.errorCode, count: series.count, durationMsSum: series.durationMsSum,
    durationMsMax: series.durationMsMax, buckets: series.buckets, work: series.work
  })));
}

async function sampleRun(rate: number) {
  const bodies: string[] = [];
  let current = 1793966100000;
  const producer = createProducer(configure("http://127.0.0.1:9", {
    release: "1.0.0", producerId: `producer-sample-${rate}`, frames: true, sample: { "note.save": rate },
    batchSize: 128, flushIntervalMs: 60_000, now: () => current, sleep: noSleep,
    fetch: async (_input, init) => {
      bodies.push(bodyOfInit(init));
      return storedAll(init);
    }
  }));
  for (let index = 0; index < 120; index += 1) producer.record({ operation: "note.save", outcome: "ok", durationMs: (index % 40) + 1, work: { bytes: index } });
  for (let index = 0; index < 30; index += 1) producer.record({ operation: "note.save", outcome: "error", durationMs: 5, errorCode: "db.timeout" });
  current = 1793966160000;
  await producer.shutdown();
  return { frames: framesInBodies(bodies), events: bodies.flatMap(body => (JSON.parse(body) as { events: unknown[] }).events) };
}

await test("aggregate frame counts, durations, buckets and work are identical at sample rates 1, 0.1 and 0.01", async () => {
  const one = await sampleRun(1);
  const tenth = await sampleRun(0.1);
  const hundredth = await sampleRun(0.01);
  assert.equal(one.frames.length, 1);
  assert.equal(tenth.frames.length, 1);
  assert.equal(hundredth.frames.length, 1);
  assert.deepEqual(aggregateSignature(one.frames), aggregateSignature(tenth.frames));
  assert.deepEqual(aggregateSignature(one.frames), aggregateSignature(hundredth.frames));
  const signatures = [one, tenth, hundredth].map(run => ({
    recorded: run.frames[0]!.totals.recorded, failed: run.frames[0]!.totals.failed,
    okCount: run.frames[0]!.series.find(series => series.outcome === "ok")!.count,
    errorCount: run.frames[0]!.series.find(series => series.outcome === "error")!.count
  }));
  assert.deepEqual(signatures, [
    { recorded: 150, failed: 30, okCount: 120, errorCount: 30 },
    { recorded: 150, failed: 30, okCount: 120, errorCount: 30 },
    { recorded: 150, failed: 30, okCount: 120, errorCount: 30 }
  ]);
  const keptAt = [one, tenth, hundredth].map(run => {
    const ok = run.frames[0]!.series.find(series => series.outcome === "ok")!;
    const error = run.frames[0]!.series.find(series => series.outcome === "error")!;
    return { okKept: ok.kept, errorKept: error.kept, sampledOut: run.frames[0]!.totals.sampledOut, events: run.events.length };
  });
  assert.deepEqual(keptAt, [
    { okKept: 120, errorKept: 5, sampledOut: 25, events: 125 },
    { okKept: 12, errorKept: 5, sampledOut: 133, events: 17 },
    { okKept: 1, errorKept: 5, sampledOut: 144, events: 6 }
  ]);
  for (const run of [one, tenth, hundredth]) {
    const expected = run.frames[0]!.totals.sampledOut;
    const deliveries = run.events.map(event => (event as { delivery?: { sampledOut?: number } }).delivery?.sampledOut);
    assert.ok(deliveries.length > 0 && deliveries.every(value => value === expected));
  }
});

await test("with frames and sampling disabled the wire body matches 0.2 plus the producer package, with no intervals or sampledOut", async () => {
  const bodies: string[] = [];
  let current = 1793966100000;
  const producer = createProducer(configure("http://127.0.0.1:9", {
    release: "1.0.0", producerId: "producer-legacy-wire-1", batchSize: 128,
    now: () => current, sleep: noSleep,
    fetch: async (_input, init) => {
      bodies.push(bodyOfInit(init));
      return storedAll(init);
    }
  }));
  producer.record({ operation: "note.save", outcome: "ok", durationMs: 3, eventId: "event-1" });
  current = 1793966160000;
  await producer.shutdown();
  assert.equal(bodies.length, 1);
  assert.deepEqual(Object.keys(JSON.parse(bodies[0]!) as Record<string, unknown>), ["events", "producer"]);
  assert.ok(!bodies[0]!.includes('"intervals"'));
  assert.ok(!bodies[0]!.includes('"sampledOut"'));
});

await test("failure detail sampling keeps the first five a minute then one in a hundred per operation and error code", async () => {
  const bodies: string[] = [];
  let current = 1793966100000;
  const producer = createProducer(configure("http://127.0.0.1:9", {
    release: "1.0.0", producerId: "producer-failures-1", frames: true, sample: { "note.save": 0.1 },
    batchSize: 128, flushIntervalMs: 60_000, now: () => current, sleep: noSleep,
    fetch: async (_input, init) => {
      bodies.push(bodyOfInit(init));
      return storedAll(init);
    }
  }));
  for (let index = 0; index < 300; index += 1) producer.record({ operation: "note.save", outcome: "error", durationMs: 5, errorCode: "db.timeout" });
  for (let index = 0; index < 5; index += 1) producer.record({ operation: "note.save", outcome: "error", durationMs: 5, errorCode: "other.code" });
  current = 1793966160000;
  producer.record({ operation: "note.save", outcome: "error", durationMs: 5, errorCode: "db.timeout" });
  current = 1793966160001;
  await producer.shutdown();
  const frames = framesInBodies(bodies);
  assert.equal(frames.length, 2);
  const first = frames[0]!;
  const timeout = first.series.find(series => series.errorCode === "db.timeout")!;
  const other = first.series.find(series => series.errorCode === "other.code")!;
  assert.equal(timeout.count, 300);
  assert.equal(timeout.kept, 7);
  assert.equal(other.count, 5);
  assert.equal(other.kept, 5);
  assert.equal(first.totals.recorded, 305);
  assert.equal(first.totals.failed, 305);
  assert.equal(first.totals.sampledOut, 293);
  const second = frames[1]!;
  assert.equal(second.series[0]!.count, 1);
  assert.equal(second.series[0]!.kept, 1);
  assert.equal(second.totals.sampledOut, 293);
  assert.equal(second.totals.recorded, 306);
});

await test("success and failure detail queues are bounded separately so storms cannot evict the other class", async () => {
  async function run(storm: "failures" | "successes"): Promise<{ ids: string[]; dropped: number; sampledOut: number }> {
    const bodies: string[] = [];
    let current = 1793966100000;
    const producer = createProducer(configure("http://127.0.0.1:9", {
      release: "1.0.0", producerId: `producer-storm-${storm}`, queueLimit: 2, batchSize: 128,
      sample: { "note.save": 1, "note.other": 1 }, flushIntervalMs: 60_000, now: () => current, sleep: noSleep,
      fetch: async (_input, init) => {
        bodies.push(bodyOfInit(init));
        return storedAll(init);
      }
    }));
    if (storm === "failures") {
      producer.record({ operation: "note.save", outcome: "ok", durationMs: 1, eventId: "ok-1" });
      producer.record({ operation: "note.save", outcome: "ok", durationMs: 1, eventId: "ok-2" });
      for (let index = 0; index < 10; index += 1) producer.record({ operation: "note.other", outcome: "error", durationMs: 1, errorCode: `e${index}`, eventId: `fail-${index}` });
    } else {
      producer.record({ operation: "note.other", outcome: "error", durationMs: 1, errorCode: "e0", eventId: "fail-0" });
      for (let index = 0; index < 10; index += 1) producer.record({ operation: "note.save", outcome: "ok", durationMs: 1, eventId: `ok-${index}` });
    }
    await producer.flush();
    await producer.shutdown();
    const events = bodies.flatMap(body => (JSON.parse(body) as { events: { eventId: string }[] }).events);
    return { ids: events.map(event => event.eventId), dropped: producer.stats().dropped, sampledOut: producer.stats().dropped };
  }
  const failures = await run("failures");
  assert.deepEqual(failures.ids, ["ok-1", "ok-2", "fail-8", "fail-9"]);
  assert.equal(failures.dropped, 8);
  const successes = await run("successes");
  assert.deepEqual(successes.ids, ["fail-0", "ok-8", "ok-9"]);
  assert.equal(successes.dropped, 8);
});

await test("frames hold at most fifteen unsent frames and drop the oldest, leaving a sequence gap", async () => {
  const bodies: string[] = [];
  const start = 1793966100000;
  let current = start;
  const producer = createProducer(configure("http://127.0.0.1:9", {
    release: "1.0.0", producerId: "producer-frame-queue-1", frames: true, batchSize: 128, flushIntervalMs: 60_000,
    now: () => current, sleep: noSleep,
    fetch: async (_input, init) => {
      bodies.push(bodyOfInit(init));
      return storedAll(init);
    }
  }));
  for (let index = 0; index < 17; index += 1) {
    current = start + index * 60_000;
    producer.record({ operation: "note.save", outcome: "ok", durationMs: index + 1, eventId: `e-${index}` });
  }
  await producer.shutdown();
  const frames = framesInBodies(bodies);
  assert.deepEqual(frames.map(frame => frame.sequence), [3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17]);
  assert.equal(frames[0]!.fromMs, start + 2 * 60_000);
  assert.equal(frames.at(-1)!.final, true);
  assert.equal(frames.at(-1)!.totals.recorded, 17);
});

await test("retries resend an immutable frame batch byte for byte", async () => {
  const bodies: string[] = [];
  let current = 1793966100000;
  let calls = 0;
  const producer = createProducer(configure("http://127.0.0.1:9", {
    release: "1.0.0", producerId: "producer-retry-frame-1", frames: true, batchSize: 128, flushIntervalMs: 60_000,
    maxRetries: 2, backoffBaseMs: 1, now: () => current, sleep: noSleep,
    fetch: async (_input, init) => {
      calls += 1;
      bodies.push(bodyOfInit(init));
      return calls === 1
        ? Response.json({ error: { code: "unavailable", message: "retry" } }, { status: 503 })
        : Response.json({ accepted: 2, duplicate: 0 });
    }
  }));
  producer.record({ operation: "note.save", outcome: "ok", durationMs: 3, eventId: "event-1" });
  current = 1793966160000;
  await producer.shutdown();
  assert.equal(bodies.length, 2);
  assert.equal(bodies[0], bodies[1]);
  assert.ok(bodies[0]!.includes('"intervals":'));
  assert.deepEqual(framesInBodies(bodies).map(frame => frame.sequence), [1, 1]);
  assert.equal(producer.stats().retries, 1);
  assert.equal(producer.stats().sent, 2);
});

await test("frames beyond thirty-two series account overflow and withhold per-operation series", async () => {
  const bodies: string[] = [];
  let current = 1793966100000;
  const producer = createProducer(configure("http://127.0.0.1:9", {
    release: "1.0.0", producerId: "producer-overflow-1", frames: true, batchSize: 128, flushIntervalMs: 60_000,
    now: () => current, sleep: noSleep,
    fetch: async (_input, init) => {
      bodies.push(bodyOfInit(init));
      return storedAll(init);
    }
  }));
  for (let index = 0; index < 40; index += 1) producer.record({ operation: `op${index}`, outcome: "error", durationMs: 1, errorCode: "e.x" });
  current = 1793966160000;
  await producer.shutdown();
  const frame = framesInBodies(bodies)[0]!;
  assert.equal(frame.series.length, 32);
  assert.equal(frame.overflow.series, 8);
  assert.equal(frame.overflow.count, 8);
  assert.equal(frame.overflow.failed, 8);
  assert.equal(frame.totals.recorded, 40);
  assert.equal(frame.totals.failed, 40);
  assert.equal(frame.series.reduce((sum, series) => sum + series.count, 0) + frame.overflow.count, 40);
});

await test("frames whose series exceed 48 KiB encoded move the remaining series into overflow", async () => {
  const intervalsManifest = JSON.parse(readFileSync(join(FIXTURES, "intervals.json"), "utf8")) as { histogram: { upperBounds: number[] } };
  const bodies: string[] = [];
  let current = 1793966100000;
  const operations = Array.from({ length: 32 }, (_, index) => `op${index}`);
  const work = Object.fromEntries(Array.from({ length: 16 }, (_, index) => [`k${index}${"a".repeat(29)}`, 1_000_000_000_000]));
  const sample = Object.fromEntries(operations.map(operation => [operation, 0]));
  const producer = createProducer(configure("http://127.0.0.1:9", {
    release: "1.0.0", producerId: "producer-byte-overflow-1", frames: true, sample, batchSize: 128, flushIntervalMs: 60_000,
    now: () => current, sleep: noSleep,
    fetch: async (_input, init) => {
      bodies.push(bodyOfInit(init));
      return storedAll(init);
    }
  }));
  const durations = intervalsManifest.histogram.upperBounds.filter(ms => ms <= 86_400_000);
  for (const operation of operations) {
    for (const durationMs of durations) {
      producer.record({ operation, outcome: "ok", durationMs, work });
    }
  }
  current = 1793966160000;
  await producer.shutdown();
  const frame = framesInBodies(bodies).at(-1)!;
  assert.ok(frame.series.length > 0 && frame.series.length <= 32);
  assert.ok(frame.overflow.series > 0);
  assert.ok(JSON.stringify(frame.series).length <= 48 * 1024);
  assert.equal(frame.totals.recorded, 32 * durations.length);
  assert.equal(frame.overflow.count, 32 * durations.length - frame.series.reduce((sum, series) => sum + series.count, 0));
  assert.equal(frame.totals.sampledOut, 32 * durations.length);
});

await test("idle producers emit an empty frame for each five minutes of elapsed time", async () => {
  const bodies: string[] = [];
  let current = 1793966100000;
  const producer = createProducer(configure("http://127.0.0.1:9", {
    release: "1.0.0", producerId: "producer-idle-periodic-1", frames: true, flushIntervalMs: 60_000,
    now: () => current, sleep: noSleep,
    fetch: async (_input, init) => {
      bodies.push(bodyOfInit(init));
      return storedAll(init);
    }
  }));
  current = 1793966700000;
  await producer.flush();
  const frames = framesInBodies(bodies);
  assert.deepEqual(frames.map(frame => [frame.fromMs, frame.toMs, frame.final]), [
    [1793966100000, 1793966400000, false],
    [1793966400000, 1793966700000, false]
  ]);
  await producer.shutdown();
});

await test("a clock that starts at 1970 and is then set does not hold up record, and leaves the sequence as if every idle frame had been built", async () => {
  const bodies: string[] = [];
  const start = 60_000;
  const set = 1793966400000;
  let current = start;
  const producer = createProducer(configure("http://127.0.0.1:9", {
    release: "1.0.0", producerId: "producer-clock-set-1", frames: true, now: () => current, sleep: noSleep,
    fetch: async (_input, init) => {
      bodies.push(bodyOfInit(init));
      return storedAll(init);
    }
  }));
  current = set;
  const before = performance.now();
  producer.record({ operation: "note.save", outcome: "ok", durationMs: 1, eventId: "after-the-set" });
  const heldMs = performance.now() - before;
  await producer.shutdown();
  const frames = framesInBodies(bodies);
  const last = Math.ceil((set - start) / 300_000);
  assert.deepEqual(frames.map(frame => [frame.sequence, frame.final]), [...Array.from({ length: 14 }, (_, index) => [last - 13 + index, false]), [last + 1, true]]);
  assert.deepEqual(frames.slice(0, 13).map(frame => (frame.toMs - start) / 300_000), frames.slice(0, 13).map(frame => frame.sequence));
  assert.equal(frames[13]!.toMs, set);
  assert.ok(heldMs < 1000, `record took ${heldMs} ms`);
});

/** Answers as the receiver does: a batch is refused whole, or every event and frame in it is stored or already was. */
function receiverAnswer(response: ServerResponse, body: string, nowMs: number, stored: Set<string>): void {
  const decoded = decodeBatch(body, { service: SERVICE, nowMs });
  if (!decoded.ok) {
    json(response, { error: { code: decoded.code, message: decoded.message } }, 400);
    return;
  }
  const ids = [...decoded.batch.events.map(event => event.eventId), ...(decoded.batch.intervals ?? []).map(frame => `frame ${frame.sequence}`)];
  const fresh = ids.filter(id => !stored.has(id));
  for (const id of fresh) stored.add(id);
  json(response, { accepted: fresh.length, duplicate: ids.length - fresh.length }, fresh.length > 0 ? 202 : 200);
}

await test("events recorded after the clock is set back are stored, with and without frames", async () => {
  const nowMs = 1793966400000;
  for (const frames of [false, true]) {
    const stored = new Set<string>();
    const server = await serve((request, _index, response) => { receiverAnswer(response, request.body, nowMs, stored); });
    let current = nowMs + 3000;
    try {
      const producer = createProducer(configure(server.endpoint, { frames, now: () => current, sleep: noSleep }));
      current = nowMs;
      producer.record({ operation: "note.save", outcome: "ok", durationMs: 1, eventId: "while-behind" });
      await producer.flush();
      current = nowMs + 4000;
      producer.record({ operation: "note.save", outcome: "ok", durationMs: 1, eventId: "caught-up" });
      await producer.shutdown();
      const { dropped, lastError } = producer.stats();
      assert.deepEqual({ stored: [...stored].filter(id => !id.startsWith("frame")), dropped, lastError }, { stored: ["while-behind", "caught-up"], dropped: 0, lastError: null });
      const starts = server.received.flatMap(({ body }) => (JSON.parse(body) as { events: { delivery: { startedAtMs: number } }[] }).events.map(event => event.delivery.startedAtMs));
      assert.deepEqual(starts, [nowMs, nowMs + 3000]);
    } finally {
      await server.close();
    }
  }
});

await test("an event the receiver refuses, or one recorded again, does not take the good events of its batch with it", async () => {
  const nowMs = 1793966400000;
  const day = 86_400_000;
  const cases = [
    { again: "good-3", atMs: nowMs, dropped: 0, duplicates: 1 },
    { again: "too-old", atMs: nowMs - 8 * day, dropped: 1, duplicates: 0 },
    { again: "in-the-future", atMs: nowMs + 600_000, dropped: 1, duplicates: 0 }
  ];
  for (const frames of [false, true]) {
    for (const { again, atMs, dropped, duplicates } of cases) {
      const stored = new Set<string>();
      const server = await serve((request, _index, response) => { receiverAnswer(response, request.body, nowMs, stored); });
      try {
        const producer = createProducer(configure(server.endpoint, { frames, now: () => nowMs, sleep: noSleep }));
        const good = Array.from({ length: 8 }, (_, index) => `good-${index}`);
        for (const [index, eventId] of good.entries()) {
          producer.record({ operation: "note.save", outcome: "ok", durationMs: 1, eventId });
          if (index === 4) producer.record({ operation: "note.save", outcome: "ok", durationMs: 1, eventId: again, atMs });
        }
        await producer.shutdown();
        const stats = producer.stats();
        assert.deepEqual({ stored: [...stored].filter(id => !id.startsWith("frame")).sort(), dropped: stats.dropped, duplicates: stats.duplicates }, { stored: good, dropped, duplicates }, `${again}, frames ${frames}`);
        assert.equal(stored.size, good.length + (frames ? 1 : 0));
      } finally {
        await server.close();
      }
    }
  }
});

await test("a frame that ends too far in the future does not take the events recorded after the clock was set back with it", async () => {
  const nowMs = 1793966400000;
  const stored = new Set<string>();
  const server = await serve((request, _index, response) => { receiverAnswer(response, request.body, nowMs, stored); });
  let current = nowMs + 3_600_000;
  try {
    const producer = createProducer(configure(server.endpoint, { frames: true, now: () => current, sleep: noSleep }));
    current = nowMs;
    producer.record({ operation: "note.save", outcome: "ok", durationMs: 1, eventId: "good" });
    await producer.shutdown();
    assert.deepEqual([...stored], ["good"]);
    assert.equal(producer.stats().dropped, 0);
  } finally {
    await server.close();
  }
});

await test("an event id already stored with other content costs that event alone, with and without frames", async () => {
  const nowMs = 1793966400000;
  for (const frames of [false, true]) {
    const stored = new Map<string, string>([["taken", "stored earlier with other content"]]);
    const server = await serve((request, _index, response) => {
      const decoded = decodeBatch(request.body, { service: SERVICE, nowMs });
      assert.ok(decoded.ok, request.body);
      const items = [...decoded.batch.events.map(({ delivery: _delivery, ...event }) => [event.eventId, JSON.stringify(event)] as const), ...(decoded.batch.intervals ?? []).map(frame => [`frame ${frame.sequence}`, JSON.stringify(frame)] as const)];
      if (items.some(([id, content]) => stored.has(id) && stored.get(id) !== content)) {
        json(response, { error: { code: "event_conflict", message: "stored with different content" } }, 409);
        return;
      }
      const fresh = items.filter(([id]) => !stored.has(id));
      for (const [id, content] of fresh) stored.set(id, content);
      json(response, { accepted: fresh.length, duplicate: items.length - fresh.length }, 202);
    });
    try {
      const producer = createProducer(configure(server.endpoint, { frames, now: () => nowMs, sleep: noSleep }));
      for (let index = 0; index < 64; index += 1) producer.record({ operation: "note.save", outcome: "ok", durationMs: 1, eventId: index === 20 ? "taken" : `good-${index}` });
      await producer.shutdown();
      const { sent, dropped, lastError } = producer.stats();
      assert.deepEqual({ sent, dropped, lastError }, { sent: frames ? 64 : 63, dropped: 1, lastError: "http_409" });
      assert.equal(stored.size, frames ? 65 : 64);
      assert.ok(server.received.length <= 14, `${server.received.length} requests`);
    } finally {
      await server.close();
    }
  }
});
