import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import test from "node:test";
import { RETENTION_MS } from "../../src/observe/core/limits.ts";
import { createObserveService } from "../../src/observe/core/service.ts";
import { CLEANUP_BATCH } from "../../src/observe/core/limits.ts";
import { cleanup, ingestExternal as storeExternal, readExternalEvents } from "../../src/observe/core/store.ts";
import { receiveEvents } from "../../src/observe/ingest/failures.ts";
import { decodeBatch, encodeBatch, encodeIntervalFrame } from "../../src/observe/ingest/codec.ts";
import { histogramBucket, histogramPercentile, histogramUpperBound, mergeHistogram } from "../../src/observe/ingest/frames.ts";
import { MAX_BATCH_BYTES, MAX_BATCHES_PER_WINDOW, MAX_EVENTS, PROVENANCE, externalRead, type ExternalEvent, type ExternalIngest, type IntervalFrame } from "../../src/observe/ingest/model.ts";
import { handleApi } from "../../src/observe/http/api.ts";
import { decodeIssues, decodeOccurrences } from "../../src/observe/client/decode.ts";
import { database } from "./support.ts";
import type { SqlStatements, SqlValue } from "../../src/core/sql.ts";

const FIXTURES = resolve(import.meta.dirname, "../../../fixtures/observe-ingest");
const BATCH_PATH = "/ingest/observe/v1/batches";

interface Case {
  readonly name: string;
  readonly code: string;
  readonly text?: string;
  readonly body?: unknown;
  readonly events?: readonly Record<string, unknown>[];
}

interface Manifest {
  readonly service: string;
  readonly nowMs: number;
  readonly golden: string;
  readonly base: Record<string, unknown>;
  readonly cases: readonly Case[];
}

const manifest = JSON.parse(readFileSync(join(FIXTURES, "manifest.json"), "utf8")) as Manifest;
const golden = readFileSync(join(FIXTURES, manifest.golden), "utf8").trim();
const options = { service: manifest.service, nowMs: manifest.nowMs };
const valid = decodeBatch(golden, options);
if (!valid.ok) throw new Error(`golden batch did not decode: ${valid.code}`);
const events = valid.batch.events;

await test("a full external batch bounds SQLite crossings and rolls back every inserted chunk", async () => {
  const db = database();
  let statements = 0;
  const measured: SqlStatements = {
    rows<T>(query: string, ...params: SqlValue[]): T[] { statements++; assert.ok(params.length <= 100); return db.rows<T>(query, ...params); },
    run(query: string, ...params: SqlValue[]): void { statements++; assert.ok(params.length <= 100); db.run(query, ...params); },
    transaction: fn => db.transaction(fn), rowsWritten: () => db.rowsWritten()
  };
  const batch = Array.from({ length: 64 }, (_, index): ExternalEvent => ({ ...events[0]!, eventId: `bulk-${index}`, atMs: manifest.nowMs - 1000 + index }));
  try {
    assert.deepEqual(storeExternal(measured, manifest.service, await receiveEvents(manifest.service, batch), manifest.nowMs), { ok: true, accepted: 64, duplicate: 0 });
    assert.ok(statements <= 10, `one batch used ${statements} SQLite calls`);
    const records = readExternalEvents(db, manifest.service, manifest.nowMs).events;
    assert.deepEqual(records.map(row => row.event).sort((a, b) => a.eventId.localeCompare(b.eventId)), [...batch].sort((a, b) => a.eventId.localeCompare(b.eventId)));
    assert.deepEqual(storeExternal(db, manifest.service, await receiveEvents(manifest.service, batch), manifest.nowMs), { ok: true, accepted: 0, duplicate: 64 });
    const changed = batch.map((event, index) => index === 63 ? { ...event, durationMs: event.durationMs + 1 } : { ...event, eventId: `new-${index}` });
    assert.deepEqual(storeExternal(db, manifest.service, await receiveEvents(manifest.service, changed), manifest.nowMs), { ok: false, code: "event_conflict" });
    assert.equal(count(db), 64);
    let inserts = 0;
    db.failOnRun = query => query.includes("INSERT INTO observe_external_events") && ++inserts === 2;
    const failed = await receiveEvents(manifest.service, batch.map(event => ({ ...event, eventId: `failure-${event.eventId}` })));
    assert.throws(() => storeExternal(db, manifest.service, failed, manifest.nowMs), /injected write failure/u);
    assert.equal(count(db), 64);
    assert.deepEqual(readExternalEvents(db, manifest.service, manifest.nowMs).events, records);
  } finally { db.db.close(); }
});

async function ingestExternal(db: ReturnType<typeof database>, service: string, batch: readonly ExternalEvent[], nowMs: number): Promise<ExternalIngest> {
  return storeExternal(db, service, await receiveEvents(service, batch), nowMs);
}

function count(db: ReturnType<typeof database>): number {
  return db.rows<{ n: number }>("SELECT COUNT(*) AS n FROM observe_external_events")[0]?.n ?? 0;
}

function bodyOf(item: Case): string {
  if (item.text !== undefined) return item.text;
  if (item.body !== undefined) return JSON.stringify(item.body);
  return JSON.stringify({ events: item.events!.map(patch => ({ ...manifest.base, ...patch })) });
}

function request(body: string, headers: Record<string, string> = { "content-type": "application/json" }, query = ""): Request {
  return new Request(`https://observe.test${BATCH_PATH}${query}`, { method: "POST", headers, body });
}

await test("the failing golden batch decodes to its canonical encoding with error last", () => {
  const failing = readFileSync(join(FIXTURES, "golden-error.json"), "utf8").trim();
  const decoded = decodeBatch(failing, options);
  assert.ok(decoded.ok);
  assert.equal(encodeBatch(decoded.batch), failing);
  const first = (JSON.parse(failing) as { events: Record<string, unknown>[] }).events[0]!;
  assert.equal(Object.keys(first).at(-1), "error");
});

await test("the golden batch decodes to its canonical encoding", () => {
  assert.equal(encodeBatch(valid.batch), golden);
  assert.equal(events.length, 2);
  assert.deepEqual(events[0], {
    schemaVersion: 1, eventId: "01J8Z9K4Q7Y6V5X3W2T1S0R9P8", atMs: 1793966340000, operation: "note.save", outcome: "ok",
    durationMs: 42, work: { bytes: 1200, revisions: 1 }, release: "9df651c1a2b3", service: "tansu", instance: "tansu-1", host: "lisa",
    trace: { traceId: "0123456789abcdef0123456789abcdef", spanId: "0123456789abcdef" }
  });
  assert.deepEqual(events[1]?.work, { bytes: 512, results: 3 });
});

await test("every malformed fixture is rejected whole with a stable code", () => {
  for (const item of manifest.cases) {
    const result = decodeBatch(bodyOf(item), options);
    assert.equal(result.ok, false, item.name);
    if (!result.ok) assert.equal(result.code, item.code, item.name);
  }
});

await test("a batch may carry at most 128 events, and every label is bounded", () => {
  const atLimit = Array.from({ length: MAX_EVENTS }, (_, index) => ({ ...manifest.base, eventId: `event-${index.toString().padStart(3, "0")}` }));
  assert.equal(decodeBatch(JSON.stringify({ events: atLimit }), options).ok, true);
  const over = decodeBatch(JSON.stringify({ events: [...atLimit, { ...manifest.base, eventId: "event-over" }] }), options);
  assert.equal(over.ok, false);
  if (!over.ok) assert.equal(over.code, "too_many_events");
  const longWork = decodeBatch(JSON.stringify({ events: [{ ...manifest.base, work: { ["a".repeat(33)]: 1 } }] }), options);
  assert.equal(longWork.ok, false);
  if (!longWork.ok) assert.equal(longWork.code, "invalid_work");
});

await test("a replayed batch stores nothing twice and a conflicting event id stores nothing", async () => {
  const db = database();
  assert.deepEqual(await ingestExternal(db, manifest.service, events, manifest.nowMs), { ok: true, accepted: 2, duplicate: 0 });
  assert.equal(count(db), 2);
  assert.deepEqual(await ingestExternal(db, manifest.service, events, manifest.nowMs + 1_000), { ok: true, accepted: 0, duplicate: 2 });
  assert.equal(count(db), 2);
  const { events: records, removedThroughMs } = readExternalEvents(db, manifest.service, manifest.nowMs + 1_000);
  assert.equal(removedThroughMs, null);
  assert.equal(records.length, 2);
  assert.deepEqual(records.map(record => record.event), events);
  assert.ok(records.every(record => record.provenance === PROVENANCE));
  assert.deepEqual(records.map(record => record.receivedAtMs), [manifest.nowMs, manifest.nowMs]);

  const changed: ExternalEvent[] = [{ ...events[0]!, durationMs: events[0]!.durationMs + 1 }, events[1]!];
  assert.deepEqual(await ingestExternal(db, manifest.service, changed, manifest.nowMs + 2_000), { ok: false, code: "event_conflict" });
  assert.equal(count(db), 2);
});

await test("cleanup expires external events and allows their ids to be stored again", async () => {
  const db = database();
  assert.ok((await ingestExternal(db, manifest.service, [events[0]!], manifest.nowMs)).ok);
  const later = manifest.nowMs + RETENTION_MS + 1_000;
  cleanup(db, later);
  assert.equal(count(db), 0);
  assert.deepEqual(readExternalEvents(db, manifest.service, later), { events: [], removedThroughMs: events[0]!.atMs });
  assert.deepEqual(await ingestExternal(db, manifest.service, [{ ...events[0]!, atMs: later }], later), { ok: true, accepted: 1, duplicate: 0 });
  assert.equal(count(db), 1);
});

await test("the external read carries the removal floor over HTTP, and a body without it is refused", async () => {
  const db = database();
  assert.ok((await ingestExternal(db, manifest.service, [events[0]!], manifest.nowMs)).ok);
  const later = manifest.nowMs + RETENTION_MS + 1_000;
  cleanup(db, later);
  assert.ok((await ingestExternal(db, manifest.service, [{ ...events[1]!, atMs: later }], later)).ok);
  const service = createObserveService(db, { now: () => later, databaseBytes: () => 0 });
  const response = await handleApi(new Request("https://observe.test/external"), "/external", service, manifest.service, later);
  const read = externalRead(await response.json());
  assert.deepEqual(read.events.map(record => record.event.eventId), [events[1]!.eventId]);
  assert.equal(read.removedThroughMs, events[0]!.atMs);
  assert.throws(() => externalRead({ events: [] }), /no removal floor/u);
  assert.throws(() => externalRead({ removedThroughMs: null }), /no events array/u);
});

await test("cleanup keeps a shared event id in a service whose row is not expired", async () => {
  const db = database();
  const eventId = "shared-event-id";
  const expired = { ...events[0]!, eventId, atMs: manifest.nowMs };
  const fresh = { ...events[1]!, eventId, atMs: manifest.nowMs + RETENTION_MS };
  assert.ok((await ingestExternal(db, "service-a", [expired], manifest.nowMs)).ok);
  assert.ok((await ingestExternal(db, "service-b", [fresh], manifest.nowMs + RETENTION_MS)).ok);
  cleanup(db, manifest.nowMs + RETENTION_MS + 1_000);
  assert.deepEqual(readExternalEvents(db, "service-a", manifest.nowMs + RETENTION_MS + 1_000), { events: [], removedThroughMs: manifest.nowMs });
  const kept = readExternalEvents(db, "service-b", manifest.nowMs + RETENTION_MS + 1_000);
  assert.equal(kept.events.length, 1);
  assert.equal(kept.removedThroughMs, null);
});

await test("the ingest route caps the body before parse, deduplicates, and authenticates nothing itself", async () => {
  const db = database();
  const service = createObserveService(db, { now: () => manifest.nowMs, databaseBytes: () => 0 });
  const first = await handleApi(request(golden), BATCH_PATH, service, manifest.service, manifest.nowMs);
  assert.equal(first.status, 202, await first.clone().text());
  assert.deepEqual(await first.json(), { accepted: 2, duplicate: 0 });
  const replay = await handleApi(request(golden), BATCH_PATH, service, manifest.service, manifest.nowMs);
  assert.equal(replay.status, 200, await replay.clone().text());
  assert.deepEqual(await replay.json(), { accepted: 0, duplicate: 2 });

  const read = await handleApi(new Request(`https://observe.test/external?from=${manifest.nowMs - 60_000}&to=${manifest.nowMs}`), "/external", service, manifest.service, manifest.nowMs);
  assert.equal(read.status, 200);
  const body = await read.json() as { events: { event: ExternalEvent }[] };
  assert.deepEqual(body.events.map(item => item.event), events);
  const unknown = await handleApi(new Request("https://observe.test/external?frames=1"), "/external", service, manifest.service, manifest.nowMs);
  assert.equal(unknown.status, 400);

  const oversized = await handleApi(request("x".repeat(MAX_BATCH_BYTES + 1)), BATCH_PATH, service, manifest.service, manifest.nowMs);
  assert.equal(oversized.status, 413);
  assert.equal((await oversized.json() as { error: { code: string } }).error.code, "too_large");

  const media = await handleApi(request(golden, { "content-type": "text/plain" }), BATCH_PATH, service, manifest.service, manifest.nowMs);
  assert.equal(media.status, 415);
  const query = await handleApi(request(golden, undefined, "?extra=1"), BATCH_PATH, service, manifest.service, manifest.nowMs);
  assert.equal(query.status, 400);
  const malformed = await handleApi(request("{"), BATCH_PATH, service, manifest.service, manifest.nowMs);
  assert.equal(malformed.status, 400);
  assert.equal((await malformed.json() as { error: { code: string } }).error.code, "invalid_json");
});

await test("the ingest route rate-limits each service independently", async () => {
  const db = database();
  const service = createObserveService(db, { now: () => manifest.nowMs, databaseBytes: () => 0 });
  const event = { ...manifest.base, atMs: manifest.nowMs - 1_000, eventId: "rate-event-000000000001" };
  const body = JSON.stringify({ events: [event] });
  for (let index = 0; index < MAX_BATCHES_PER_WINDOW; index += 1) {
    const response = await handleApi(request(body), BATCH_PATH, service, manifest.service, manifest.nowMs);
    assert.ok(response.status === 202 || response.status === 200, `${index}: ${response.status}`);
  }
  const limited = await handleApi(request(body), BATCH_PATH, service, manifest.service, manifest.nowMs);
  assert.equal(limited.status, 429);
  assert.equal((await limited.json() as { error: { code: string } }).error.code, "rate_limited");
  const otherEvent = { ...event, service: "usr-memories", eventId: "rate-other-00000000001" };
  const other = await handleApi(request(JSON.stringify({ events: [otherEvent] })), BATCH_PATH, service, "usr-memories", manifest.nowMs);
  assert.equal(other.status, 202);
  assert.deepEqual(await other.json(), { accepted: 1, duplicate: 0 });
});

await test("application operations total in the store by operation over a half-open window, with no event cap", async () => {
  const db = database();
  const service = createObserveService(db, { now: () => manifest.nowMs, databaseBytes: () => 0 });
  const at = manifest.nowMs - 60_000;
  const event = (index: number, operation: string, outcome: string, durationMs: number, atMs = at + index) => ({ ...manifest.base, eventId: `agg-${String(index).padStart(20, "0")}`, atMs, operation, outcome, durationMs });
  const saves = Array.from({ length: 5100 }, (_, index) => event(index, "note.save", index % 100 === 0 ? "error" : "ok", index % 2 === 0 ? 10 : 30));
  for (let start = 0; start < saves.length; start += MAX_EVENTS) {
    const ingested = await ingestExternal(db, manifest.service, saves.slice(start, start + MAX_EVENTS) as unknown as ExternalEvent[], manifest.nowMs);
    assert.ok(ingested.ok);
  }
  assert.ok((await ingestExternal(db, manifest.service, [event(6000, "spool.ingest", "ok", 2), event(6001, "spool.ingest", "ok", 4, manifest.nowMs - 10_000)] as unknown as ExternalEvent[], manifest.nowMs)).ok);

  const read = await handleApi(new Request(`https://observe.test/external/operations?from=${at}&to=${manifest.nowMs - 10_000}`), "/external/operations", service, manifest.service, manifest.nowMs);
  assert.equal(read.status, 200, await read.clone().text());
  assert.deepEqual(await read.json(), {
    fromMs: at, toMs: manifest.nowMs - 10_000,
    operations: [
      { operation: "note.save", events: 5100, failed: 51, durationMsSum: 2550 * 10 + 2550 * 30, durationMsMax: 30, firstAtMs: at, lastAtMs: at + 5099 },
      { operation: "spool.ingest", events: 1, failed: 0, durationMsSum: 2, durationMsMax: 2, firstAtMs: at + 6000, lastAtMs: at + 6000 }
    ]
  });
  const extra = await handleApi(new Request(`https://observe.test/external/operations?from=${at}&limit=5`), "/external/operations", service, manifest.service, manifest.nowMs);
  assert.equal(extra.status, 400);
  const empty = await handleApi(new Request(`https://observe.test/external/operations?from=${at}`), "/external/operations", service, "other-service", manifest.nowMs);
  assert.deepEqual((await empty.json() as { operations: unknown[] }).operations, []);
});

const FAILED_AT = manifest.nowMs - 60_000;

function failing(eventId: string, operation: string, code: string | null, outcome = "error"): Record<string, unknown> {
  return { ...manifest.base, eventId, atMs: FAILED_AT, operation, outcome, ...(code === null ? {} : { error: { code } }) };
}

function coded(eventId: string, atMs: number, code: string): ExternalEvent {
  return { ...events[0]!, eventId, atMs, outcome: "error", error: { code } };
}

async function post(service: ReturnType<typeof createObserveService>, batch: readonly Record<string, unknown>[]): Promise<Response> {
  return handleApi(request(JSON.stringify({ events: batch })), BATCH_PATH, service, manifest.service, manifest.nowMs);
}

async function read(service: ReturnType<typeof createObserveService>, path: string): Promise<unknown> {
  const response = await handleApi(new Request(`https://observe.test${path}`), path, service, manifest.service, manifest.nowMs);
  assert.equal(response.status, 200, await response.clone().text());
  return response.json();
}

function rowCount(db: ReturnType<typeof database>, table: string): number {
  return db.rows<{ n: number }>(`SELECT COUNT(*) AS n FROM ${table}`)[0]!.n;
}

await test("a failing event's error code is a bounded closed-set label that encodes canonically", () => {
  const code = `a${"z09_.-".repeat(10)}abc`;
  assert.equal(code.length, 64);
  const decoded = decodeBatch(JSON.stringify({ events: [failing("coded-1", "note.save", code)] }), options);
  assert.ok(decoded.ok);
  assert.deepEqual(decoded.batch.events[0]?.error, { code });
  const encoded = encodeBatch(decoded.batch);
  assert.ok(encoded.endsWith(`"trace":{"traceId":"0123456789abcdef0123456789abcdef","spanId":"0123456789abcdef"},"error":{"code":"${code}"}}]}`), encoded);
  const again = decodeBatch(encoded, options);
  assert.ok(again.ok);
  assert.equal(encodeBatch(again.batch), encoded);
});

await test("equal operation and error code group into one issue whose occurrences are the failing events", async () => {
  const db = database();
  const service = createObserveService(db, { now: () => manifest.nowMs, databaseBytes: () => 0 });
  const untraced = failing("fail-3", "note.save", "db.timeout");
  delete untraced["trace"];
  const batch = [
    failing("fail-1", "note.save", "db.timeout"),
    failing("fail-2", "note.save", "db.timeout", "timeout"),
    { ...untraced, release: "r2" },
    failing("fail-4", "note.save", "quota_exceeded"),
    failing("fail-5", "note.search", "db.timeout"),
    failing("fail-6", "note.save", null),
    { ...manifest.base, eventId: "ok-1", atMs: FAILED_AT }
  ];
  const first = await post(service, batch);
  assert.equal(first.status, 202, await first.clone().text());
  assert.deepEqual(await first.json(), { accepted: 7, duplicate: 0 });
  const replay = await post(service, batch);
  assert.deepEqual(await replay.json(), { accepted: 0, duplicate: 7 });

  const issues = decodeIssues(await read(service, "/issues"));
  assert.deepEqual(issues.items.map(issue => `${issue.operation} ${issue.name} ${issue.occurrences} ${issue.state} ${issue.frame}`).sort(), [
    "note.save db.timeout 3 open null",
    "note.save quota_exceeded 1 open null",
    "note.search db.timeout 1 open null"
  ]);
  const grouped = issues.items.find(issue => issue.operation === "note.save" && issue.name === "db.timeout")!;
  assert.equal(grouped.firstAtMs, FAILED_AT);
  assert.equal(grouped.versions, 2);

  const occurrences = decodeOccurrences(await read(service, `/issues/${grouped.fingerprint}/occurrences`));
  assert.equal(occurrences.items.length, 3);
  for (const occurrence of occurrences.items) {
    assert.deepEqual({ source: occurrence.source, name: occurrence.name, operation: occurrence.operation, message: occurrence.message, frames: occurrence.frames, atMs: occurrence.atMs }, {
      source: "application", name: "db.timeout", operation: "note.save", message: null, frames: [], atMs: FAILED_AT
    });
  }
  assert.deepEqual(occurrences.items.map(item => item.version), ["r2", "9df651c1a2b3", "9df651c1a2b3"]);
  assert.deepEqual(occurrences.items.map(item => item.traceId), [null, "0123456789abcdef0123456789abcdef", "0123456789abcdef0123456789abcdef"]);
  assert.equal(new Set(occurrences.items.map(item => item.invocationKey)).size, 3);
  assert.equal(rowCount(db, "observe_occurrences"), 5);
});

await test("a resolved application issue reopens on a later failure with its code", async () => {
  let now = manifest.nowMs;
  const db = database();
  const service = createObserveService(db, { now: () => now, databaseBytes: () => 0 });
  const [received] = await receiveEvents(manifest.service, [coded("first", FAILED_AT, "db.timeout")]);
  assert.ok(storeExternal(db, manifest.service, [received!], now).ok);
  const fingerprint = received!.failure!.fingerprint;
  assert.equal(await service.setIssueState(fingerprint, "resolved"), true);
  assert.equal((await service.issue(fingerprint))?.state, "resolved");
  now += 1_000;
  assert.ok((await ingestExternal(db, manifest.service, [coded("second", now, "db.timeout")], now)).ok);
  const reopened = await service.issue(fingerprint);
  assert.equal(reopened?.state, "open");
  assert.equal(reopened?.occurrences, 2);
});

await test("the grouping key is derived from the service, operation and code, never supplied by the client", async () => {
  const event = coded("one-event", FAILED_AT, "db.timeout");
  const [a, b, otherOperation] = await receiveEvents("tansu", [event, { ...event, eventId: "another-event" }, { ...event, operation: "note.search" }]);
  const [otherService] = await receiveEvents("niceforge", [event]);
  assert.equal(a!.failure!.fingerprint, b!.failure!.fingerprint);
  assert.match(a!.failure!.fingerprint, /^[0-9a-f]{64}$/u);
  assert.notEqual(a!.failure!.invocationKey, b!.failure!.invocationKey);
  assert.notEqual(a!.failure!.fingerprint, otherOperation!.failure!.fingerprint);
  assert.notEqual(a!.failure!.fingerprint, otherService!.failure!.fingerprint);
  assert.equal((await receiveEvents("tansu", [{ ...events[0]!, outcome: "error" }]))[0]?.failure, null);
});

await test("cleanup expires application occurrences and their issue with the event", async () => {
  const db = database();
  assert.ok((await ingestExternal(db, manifest.service, [coded("expiring", FAILED_AT, "db.timeout")], manifest.nowMs)).ok);
  assert.equal(rowCount(db, "observe_issues"), 1);
  cleanup(db, FAILED_AT + RETENTION_MS);
  assert.equal(rowCount(db, "observe_occurrences"), 0);
  assert.equal(rowCount(db, "observe_issues"), 0);
  assert.equal(count(db), 0);
});

await test("an event id stored again after its event expired adds an occurrence even while the old one awaits cleanup", async () => {
  const db = database();
  assert.ok((await ingestExternal(db, manifest.service, [coded("reused-id", FAILED_AT, "db.timeout")], manifest.nowMs)).ok);
  db.run("DELETE FROM observe_external_events");
  const later = FAILED_AT + RETENTION_MS;
  assert.deepEqual(await ingestExternal(db, manifest.service, [coded("reused-id", later, "db.timeout")], later), { ok: true, accepted: 1, duplicate: 0 });
  assert.equal(rowCount(db, "observe_occurrences"), 2);
});

await test("external-only stores keep their next retention alarm after an early cleanup", async () => {
  const db = database();
  const now = manifest.nowMs;
  const service = createObserveService(db, { now: () => now, databaseBytes: () => 0 });
  await service.ingestExternal(manifest.service, [events[0]!]);
  const maintained = service.cleanup();
  assert.ok(maintained.nextAtMs !== null);
  assert.equal(maintained.nextAtMs, Math.min(now, events[0]!.atMs) + RETENTION_MS);
  db.db.close();
});

await test("producer delivery evidence round-trips, survives storage, and never changes event identity", async () => {
  const text = readFileSync(join(FIXTURES, "golden-delivery.json"), "utf8").trim();
  const decoded = decodeBatch(text, options);
  assert.ok(decoded.ok);
  assert.equal(encodeBatch(decoded.batch), text);
  const db = database();
  try {
    const service = createObserveService(db, { now: () => manifest.nowMs, databaseBytes: () => 0 });
    assert.deepEqual(await service.ingestExternal(manifest.service, decoded.batch.events), { ok: true, accepted: 2, duplicate: 0 });
    assert.deepEqual((await service.external(manifest.service, {})).events.map(record => record.event.delivery?.sequence), [1, 2]);
    assert.deepEqual(await service.ingestExternal(manifest.service, events), { ok: true, accepted: 0, duplicate: 2 });
    const invalid = JSON.parse(text) as { events: { delivery: { sequence: number } }[] };
    invalid.events[0]!.delivery.sequence = 3;
    assert.equal(decodeBatch(JSON.stringify(invalid), options).ok, false);
  } finally { db.db.close(); }
});

await test("diagnostics are bounded and malformed extensions use the invalid event path", () => {
  const extended = { ...manifest.base, outcome: "error", error: { code: "note.save" }, diagnostics: { version: 1, name: "E".repeat(200), message: "secret".repeat(200), frames: Array.from({ length: 40 }, () => `    at run (https://example.test/index.js?token=secret:3:5)`) } };
  const decoded = decodeBatch(JSON.stringify({ events: [extended] }), options);
  assert.ok(decoded.ok);
  const diagnostic = decoded.batch.events[0]!.diagnostics!;
  assert.equal(diagnostic.name.length, 128);
  assert.equal(diagnostic.message, "");
  assert.equal(diagnostic.frames.length, 32);
  assert.ok(diagnostic.frames.every(frame => frame.length <= 512 && !frame.includes("secret")));
  for (const diagnostics of [null, { version: 2, name: "E", message: "", frames: [] }, { version: 1, name: "E", message: "", frames: [42] }]) {
    const bad = decodeBatch(JSON.stringify({ events: [{ ...extended, diagnostics }] }), options);
    assert.ok(!bad.ok);
    assert.equal(bad.code, "invalid_event");
  }
  assert.equal(decodeBatch(golden, options).ok, true);
  assert.equal(encodeBatch(valid.batch), golden);
});

interface IntervalsManifest {
  readonly service: string;
  readonly nowMs: number;
  readonly histogram: { readonly edges: readonly { readonly ms: number; readonly bucket: number; readonly upperBoundMs: number }[] };
  readonly scenarios: readonly { readonly name: string; readonly batch?: string; readonly steps: readonly { readonly batch?: string; readonly status: number; readonly accepted?: number; readonly duplicate?: number; readonly code?: string }[] }[];
  readonly malformed: readonly { readonly name: string; readonly frame: unknown; readonly code: string }[];
}

const intervalsManifest = JSON.parse(readFileSync(join(FIXTURES, "intervals.json"), "utf8")) as IntervalsManifest;
const intervalOptions = { service: intervalsManifest.service, nowMs: intervalsManifest.nowMs };

function intervalBatchText(path: string): string {
  return readFileSync(join(FIXTURES, path), "utf8");
}

function intervalBatch(path: string): readonly IntervalFrame[] {
  const decoded = decodeBatch(intervalBatchText(path), intervalOptions);
  if (!decoded.ok) throw new Error(`${path} did not decode: ${decoded.code}`);
  return decoded.batch.intervals ?? [];
}

function testFrame(producer: string, startedAtMs: number, sequence: number, fromMs: number, toMs: number, options: { readonly final?: boolean; readonly recorded: number; readonly failed?: number; readonly count?: number } = { recorded: 0 }): IntervalFrame {
  const count = options.count ?? 0;
  const failed = options.failed ?? 0;
  const success = count - failed;
  const series: IntervalFrame["series"] = [
    ...(success > 0 ? [{ release: "1.0.0", operation: "note.save", outcome: "ok", count: success, kept: success, durationMsSum: success * 5, durationMsMax: success > 0 ? 5 : 0, buckets: [[histogramBucket(5), success]] as [number, number][], work: {} }] : []),
    ...(failed > 0 ? [{ release: "1.0.0", operation: "note.save", outcome: "error", count: failed, kept: failed, durationMsSum: failed * 5, durationMsMax: 5, buckets: [[histogramBucket(5), failed]] as [number, number][], work: {} }] : [])
  ];
  return {
    schemaVersion: 1, producer: { id: producer, startedAtMs }, sequence, fromMs, toMs, final: options.final ?? false,
    totals: { recorded: options.recorded, failed, invalid: 0, sampledOut: 0, eventsDropped: 0 }, series, overflow: { series: 0, count: 0, failed: 0 }
  };
}
await test("the shared interval frames decode to their canonical golden bytes and match the log4/1 edges", () => {
  for (const scenario of intervalsManifest.scenarios) {
    for (const step of scenario.steps) {
      const path = step.batch ?? scenario.batch;
      assert.ok(path !== undefined, scenario.name);
      const text = intervalBatchText(path);
      const decoded = decodeBatch(text, intervalOptions);
      assert.equal(decoded.ok, true, `${scenario.name}: ${path}`);
      if (!decoded.ok) continue;
      assert.equal(encodeBatch(decoded.batch), text, `${scenario.name}: ${path}`);
      for (const frame of decoded.batch.intervals ?? []) {
        const encoded = JSON.parse(encodeIntervalFrame(frame)) as { series: unknown[] };
        const original = (JSON.parse(text) as { intervals: { producer: unknown; sequence: number; series: unknown[] }[] }).intervals.find(item => JSON.stringify(item.producer) === JSON.stringify(frame.producer) && item.sequence === frame.sequence);
        assert.ok(original !== undefined);
        assert.deepEqual(encoded.series, original.series);
      }
    }
  }
  for (const item of intervalsManifest.malformed) {
    const result = decodeBatch(JSON.stringify({ events: [], intervals: [item.frame] }), intervalOptions);
    assert.equal(result.ok, false, item.name);
    if (!result.ok) assert.equal(result.code, item.code, item.name);
  }
  for (const edge of intervalsManifest.histogram.edges) {
    assert.equal(histogramBucket(edge.ms), edge.bucket, `${edge.ms} ms bucket`);
    assert.equal(histogramUpperBound(edge.bucket), edge.upperBoundMs, `bucket ${edge.bucket} upper bound`);
  }
  assert.throws(() => histogramBucket(-1), /durationMs/u);
  assert.throws(() => histogramUpperBound(104), /bucket/u);
});

await test("log4/1 frames merge histograms by adding buckets and report percentile upper bounds", () => {
  const histFrames = intervalBatch("intervals/histogram-edges.json");
  const frame = histFrames[0]!;
  const merged = new Map<number, number>();
  mergeHistogram(merged, frame.series[0]!.buckets);
  mergeHistogram(merged, [[20, 1], [4, 1]]);
  assert.equal(merged.get(0), 1);
  assert.equal(merged.get(4), 2);
  assert.equal(merged.get(20), 2);
  assert.equal(histogramPercentile(merged, 0.5), 14);
  assert.equal(histogramPercentile(merged, 0.95), 80);
  assert.equal(histogramPercentile(new Map(), 0.5), null);
});

await test("interval frame batches ingest idempotently, preserve canonical bytes, and reject conflicting frames without partial writes", async () => {
  const db = database();
  const service = createObserveService(db, { now: () => intervalsManifest.nowMs, databaseBytes: () => 0 });
  try {
    const contiguousText = intervalBatchText("intervals/contiguous-lifetime.json");
    const first = await handleApi(request(contiguousText), BATCH_PATH, service, intervalsManifest.service, intervalsManifest.nowMs);
    assert.equal(first.status, 202, await first.clone().text());
    assert.deepEqual(await first.json(), { accepted: 3, duplicate: 0 });
    const replay = await handleApi(request(contiguousText), BATCH_PATH, service, intervalsManifest.service, intervalsManifest.nowMs);
    assert.equal(replay.status, 200, await replay.clone().text());
    assert.deepEqual(await replay.json(), { accepted: 0, duplicate: 3 });
    const readWindow = await service.external(intervalsManifest.service, { fromMs: 1793966100000, toMs: 1793966280000 });
    assert.deepEqual(readWindow.events, []);
    assert.equal(readWindow.frames?.length, 3);
    assert.deepEqual(readWindow.frames?.map(record => record.frame.sequence), [1, 2, 3]);
    assert.equal(encodeIntervalFrame(readWindow.frames![0]!.frame), JSON.stringify((JSON.parse(contiguousText) as { intervals: unknown[] }).intervals[0]));
    const eventsAlone = await handleApi(new Request("https://observe.test/external?from=1793966100000&to=1793966280000&frames=0"), "/external", service, intervalsManifest.service, intervalsManifest.nowMs);
    assert.deepEqual(await eventsAlone.json(), { events: [], removedThroughMs: readWindow.removedThroughMs });

    const conflictFirst = await handleApi(request(intervalBatchText("intervals/conflicting-frame.json")), BATCH_PATH, service, intervalsManifest.service, intervalsManifest.nowMs);
    assert.equal(conflictFirst.status, 202);
    assert.deepEqual(await conflictFirst.json(), { accepted: 1, duplicate: 0 });
    const changed = await handleApi(request(intervalBatchText("intervals/conflicting-frame-changed.json")), BATCH_PATH, service, intervalsManifest.service, intervalsManifest.nowMs);
    assert.equal(changed.status, 409);
    assert.equal((await changed.json() as { error: { code: string } }).error.code, "event_conflict");
    assert.equal(rowCount(db, "observe_interval_frames"), 4);

    const missing = await handleApi(request(intervalBatchText("intervals/missing-sequence.json")), BATCH_PATH, service, intervalsManifest.service, intervalsManifest.nowMs);
    assert.equal(missing.status, 202, await missing.clone().text());
    assert.deepEqual(await missing.json(), { accepted: 2, duplicate: 0 });
    const overflow = await handleApi(request(intervalBatchText("intervals/overflow.json")), BATCH_PATH, service, intervalsManifest.service, intervalsManifest.nowMs);
    assert.equal(overflow.status, 202);
    assert.deepEqual(await overflow.json(), { accepted: 1, duplicate: 0 });
    const idle = await handleApi(request(intervalBatchText("intervals/empty-idle-frame.json")), BATCH_PATH, service, intervalsManifest.service, intervalsManifest.nowMs);
    assert.equal(idle.status, 202);
    assert.deepEqual(await idle.json(), { accepted: 1, duplicate: 0 });
  } finally { db.db.close(); }
});

await test("events and frames of one batch commit in one transaction and a frame conflict stores no event", async () => {
  const db = database();
  const service = createObserveService(db, { now: () => intervalsManifest.nowMs, databaseBytes: () => 0 });
  try {
    const frame = intervalBatch("intervals/duplicate-frame.json")[0]!;
    const event = { ...manifest.base, eventId: "txn-event-00000000001", atMs: manifest.nowMs - 60_000 };
    const body = JSON.stringify({ events: [event], intervals: [frame] });
    let frameInserts = 0;
    db.failOnRun = query => query.includes("INSERT INTO observe_interval_frames") && ++frameInserts === 1;
    await assert.rejects(() => handleApi(request(body), BATCH_PATH, service, intervalsManifest.service, intervalsManifest.nowMs), /injected write failure/u);
    assert.equal(count(db), 0);
    assert.equal(rowCount(db, "observe_interval_frames"), 0);
    assert.equal(rowCount(db, "observe_event_evidence"), 0);
    db.failOnRun = null;
    const stored = await handleApi(request(body), BATCH_PATH, service, intervalsManifest.service, intervalsManifest.nowMs);
    assert.equal(stored.status, 202, await stored.clone().text());
    assert.deepEqual(await stored.json(), { accepted: 2, duplicate: 0 });
    assert.equal(count(db), 1);
    assert.equal(rowCount(db, "observe_interval_frames"), 1);
    assert.equal(rowCount(db, "observe_event_evidence"), 1);

    const conflictFrame = { ...frame, final: false, series: [] } as IntervalFrame;
    const another = { ...manifest.base, eventId: "txn-event-00000000002", atMs: manifest.nowMs - 30_000 };
    const conflict = await handleApi(request(JSON.stringify({ events: [another], intervals: [conflictFrame] })), BATCH_PATH, service, intervalsManifest.service, intervalsManifest.nowMs);
    assert.equal(conflict.status, 409);
    assert.equal(count(db), 1);
    assert.equal(rowCount(db, "observe_interval_frames"), 1);
    assert.equal(rowCount(db, "observe_event_evidence"), 1);
  } finally { db.db.close(); }
});

await test("interval frames expire after seven days in the bounded cleanup pass", async () => {
  const db = database();
  try {
    const base = intervalBatch("intervals/empty-idle-frame.json")[0]!;
    const frames: IntervalFrame[] = Array.from({ length: CLEANUP_BATCH + 1 }, (_, index) => ({ ...base, sequence: index + 1 }));
    const received = storeExternal(db, intervalsManifest.service, [], intervalsManifest.nowMs, frames);
    assert.deepEqual(received, { ok: true, accepted: CLEANUP_BATCH + 1, duplicate: 0 });
    const later = intervalsManifest.nowMs + RETENTION_MS + 1;
    const first = cleanup(db, later);
    assert.equal(first.deleted, CLEANUP_BATCH);
    assert.equal(first.more, true);
    assert.equal(rowCount(db, "observe_interval_frames"), 1);
    const second = cleanup(db, later);
    assert.equal(second.deleted, 1);
    assert.equal(second.more, false);
    assert.equal(rowCount(db, "observe_interval_frames"), 0);
    assert.deepEqual(readExternalEvents(db, intervalsManifest.service, later), { events: [], removedThroughMs: null });
  } finally { db.db.close(); }
});

await test("event evidence rows expire after seven days in the bounded cleanup pass", async () => {
  const db = database();
  try {
    const receivedAt = manifest.nowMs - 1_000;
    const batch: ExternalEvent[] = Array.from({ length: CLEANUP_BATCH + 1 }, (_, index) => ({
      ...manifest.base,
      eventId: `evidence-${index}`,
      atMs: receivedAt,
      delivery: {
        id: `producer-${index}`, sequence: 1, accepted: 1, dropped: 0, queued: 0,
        startedAtMs: manifest.nowMs - 60_000, atMs: receivedAt,
        ...(index === 0 ? { sampledOut: 2 } : {})
      }
    }) as unknown as ExternalEvent);
    assert.deepEqual(storeExternal(db, manifest.service, await receiveEvents(manifest.service, batch), manifest.nowMs), { ok: true, accepted: CLEANUP_BATCH + 1, duplicate: 0 });
    assert.equal(rowCount(db, "observe_event_evidence"), CLEANUP_BATCH + 1);
    assert.equal(db.rows<{ n: number }>("SELECT COUNT(*) AS n FROM observe_event_evidence WHERE sampled_out = 1")[0]?.n, 1);
    assert.deepEqual(db.rows<{ producer_id: string; sampled_out: number; first_event_at: number; last_event_at: number }>("SELECT producer_id, sampled_out, first_event_at, last_event_at FROM observe_event_evidence WHERE producer_id = 'producer-0'").map(row => [row.producer_id, row.sampled_out, row.first_event_at, row.last_event_at]), [["producer-0", 1, receivedAt, receivedAt]]);
    const later = manifest.nowMs + RETENTION_MS + 1;
    const first = cleanup(db, later);
    assert.equal(first.deleted, CLEANUP_BATCH * 2);
    assert.equal(first.more, true);
    assert.equal(rowCount(db, "observe_external_events"), 1);
    assert.equal(rowCount(db, "observe_event_evidence"), 1);
    const second = cleanup(db, later);
    assert.equal(second.deleted, 2);
    assert.equal(second.more, false);
    assert.equal(rowCount(db, "observe_external_events"), 0);
    assert.equal(rowCount(db, "observe_event_evidence"), 0);
  } finally { db.db.close(); }
});

await test("event evidence upserts one producer lifetime row with its event range and keeps sampledOut", async () => {
  const db = database();
  try {
    const now = manifest.nowMs;
    const event = (eventId: string, atMs: number, sampledOut?: number): ExternalEvent => ({
      ...manifest.base,
      eventId,
      atMs,
      delivery: {
        id: "producer-range", sequence: 1, accepted: 1, dropped: 0, queued: 0,
        startedAtMs: now - 60_000, atMs, ...(sampledOut === undefined ? {} : { sampledOut })
      }
    }) as unknown as ExternalEvent;
    const row = () => db.rows<{ producer_id: string; sampled_out: number; first_event_at: number; last_event_at: number; last_received_at: number }>("SELECT producer_id, sampled_out, first_event_at, last_event_at, last_received_at FROM observe_event_evidence").map(item => [item.producer_id, item.sampled_out, item.first_event_at, item.last_event_at, item.last_received_at]);
    assert.ok((await ingestExternal(db, manifest.service, [event("range-a", now - 5_000), event("range-b", now - 1_000, 4)], now)).ok);
    assert.deepEqual(row(), [["producer-range", 1, now - 5_000, now - 1_000, now]]);
    assert.ok((await ingestExternal(db, manifest.service, [event("range-c", now - 2_000)], now + 60_000)).ok);
    assert.deepEqual(row(), [["producer-range", 1, now - 5_000, now - 1_000, now + 60_000]]);
    assert.ok((await ingestExternal(db, manifest.service, [event("range-d", now + 30_000)], now + 60_000)).ok);
    assert.deepEqual(row(), [["producer-range", 1, now - 5_000, now + 30_000, now + 60_000]]);
  } finally { db.db.close(); }
});

await test("delivery.sampledOut is accepted, preserved canonically, and marks a sampling producer", () => {
  const delivery = { id: "producer-sampled", sequence: 1, accepted: 1, dropped: 0, queued: 0, startedAtMs: manifest.nowMs - 60_000, atMs: manifest.nowMs, sampledOut: 7 };
  const text = JSON.stringify({ events: [{ ...manifest.base, eventId: "sampled-event-000001", atMs: manifest.nowMs - 1_000, delivery }] });
  const decoded = decodeBatch(text, options);
  assert.ok(decoded.ok);
  assert.equal(decoded.batch.events[0]?.delivery?.sampledOut, 7);
  const canonical = encodeBatch(decoded.batch);
  assert.ok(canonical.includes('"sampledOut":7'));
  const again = decodeBatch(canonical, options);
  assert.ok(again.ok);
  assert.equal(again.batch.events[0]?.delivery?.sampledOut, 7);
  assert.equal(encodeBatch(again.batch), canonical);
  const invalid = decodeBatch(JSON.stringify({ events: [{ ...manifest.base, eventId: "sampled-event-000002", atMs: manifest.nowMs - 1_000, delivery: { ...delivery, sampledOut: -1 } }] }), options);
  assert.equal(invalid.ok, false);
});

await test("observe application operations derive frame counts and report coverage gaps, overflow, and missing frames explicitly", async () => {
  interface FrameResult {
    readonly status: string;
    readonly complete: boolean;
    readonly gaps: string[];
    readonly frames: number;
    readonly totals: { operations: number; successes: number; failures: number } | null;
    readonly overflow: { series: number; count: number; failed: number } | null;
    readonly operations: { operation: string; events: number; failed: number; durationMsSum: number; durationMsMax: number }[];
  }
  const readScenario = async (file: string, fromMs: number, toMs: number) => {
    const db = database();
    const service = createObserveService(db, { now: () => intervalsManifest.nowMs, databaseBytes: () => 0 });
    try {
      assert.ok((await service.ingestExternal(intervalsManifest.service, [], intervalBatch(file))).ok);
      const response = await handleApi(new Request(`https://observe.test/external/operations?from=${fromMs}&to=${toMs}`), "/external/operations", service, intervalsManifest.service, intervalsManifest.nowMs);
      assert.equal(response.status, 200, await response.clone().text());
      return response.json() as Promise<{ operations: unknown[]; frames?: FrameResult }>;
    } finally { db.db.close(); }
  };
  const complete = await readScenario("intervals/contiguous-lifetime.json", 1793966100000, 1793966280000);
  assert.equal(complete.frames?.status, "complete");
  assert.equal(complete.frames?.complete, true);
  assert.equal(complete.frames?.frames, 3);
  assert.deepEqual(complete.frames?.totals, { operations: 4, successes: 3, failures: 1 });
  assert.deepEqual(complete.frames?.operations.map(row => [row.operation, row.events, row.failed, row.durationMsSum, row.durationMsMax]), [["note.save", 4, 1, 54, 30]]);
  assert.deepEqual(complete.operations, []);

  const missing = await readScenario("intervals/missing-sequence.json", 1793966220000, 1793966400000);
  assert.equal(missing.frames?.status, "incomplete");
  assert.equal(missing.frames?.complete, false);
  assert.ok(missing.frames?.gaps.some(gap => /missing sequence 2/u.test(gap)));
  assert.equal(missing.frames?.totals?.operations, 2);

  const overflow = await readScenario("intervals/overflow.json", 1793966040000, 1793966100000);
  assert.equal(overflow.frames?.status, "overflow");
  assert.equal(overflow.frames?.complete, false);
  assert.deepEqual(overflow.frames?.totals, { operations: 10, successes: 9, failures: 1 });
  assert.deepEqual(overflow.frames?.overflow, { series: 2, count: 9, failed: 1 });
  assert.deepEqual(overflow.frames?.operations, []);
  assert.ok(overflow.frames?.gaps.some(gap => /overflowed 2 series, 9 operations, 1 failed/u.test(gap)));

  const idle = await readScenario("intervals/empty-idle-frame.json", 1793966100000, 1793966400000);
  assert.equal(idle.frames?.status, "complete");
  assert.equal(idle.frames?.frames, 1);
  assert.deepEqual(idle.frames?.totals, { operations: 0, successes: 0, failures: 0 });
});

await test("sampledOut events without frames are insufficient data rather than an empty legacy window", async () => {
  const db = database();
  const service = createObserveService(db, { now: () => manifest.nowMs, databaseBytes: () => 0 });
  try {
    const delivery = { id: "producer-sampled", sequence: 1, accepted: 1, dropped: 0, queued: 0, startedAtMs: manifest.nowMs - 300_000, atMs: manifest.nowMs - 60_000, sampledOut: 3 };
    const event = { ...manifest.base, eventId: "sampled-only-00000001", atMs: manifest.nowMs - 60_000, delivery };
    assert.ok((await ingestExternal(db, manifest.service, [event as unknown as ExternalEvent], manifest.nowMs)).ok);
    assert.deepEqual(db.rows<{ producer_id: string; sampled_out: number; first_event_at: number; last_event_at: number }>("SELECT producer_id, sampled_out, first_event_at, last_event_at FROM observe_event_evidence").map(row => [row.producer_id, row.sampled_out, row.first_event_at, row.last_event_at]), [["producer-sampled", 1, manifest.nowMs - 60_000, manifest.nowMs - 60_000]]);
    const response = await handleApi(new Request(`https://observe.test/external/operations?from=${manifest.nowMs - 300_000}&to=${manifest.nowMs}`), "/external/operations", service, manifest.service, manifest.nowMs);
    assert.equal(response.status, 200);
    const body = await response.json() as { operations: unknown[]; frames?: { status: string; complete: boolean; gaps: string[]; totals: unknown; operations: unknown[] } };
    assert.equal(body.frames?.status, "sampled-unframed");
    assert.equal(body.frames?.complete, false);
    assert.equal(body.frames?.totals, null);
    assert.deepEqual(body.frames?.operations, []);
    assert.ok(body.frames?.gaps.some(gap => /sampledOut events have no interval frames/u.test(gap)));
  } finally { db.db.close(); }
});

await test("frame lifetime totals that disagree with interval counts make coverage incomplete instead of trusting either", async () => {
  const db = database();
  const service = createObserveService(db, { now: () => intervalsManifest.nowMs, databaseBytes: () => 0 });
  try {
    const T = intervalsManifest.nowMs, fromMs = T - 60_000, toMs = T;
    assert.ok((await service.ingestExternal(intervalsManifest.service, [], [testFrame("producer-totals", fromMs, 1, fromMs, toMs, { final: true, recorded: 5, count: 1 })])).ok);
    const response = await handleApi(new Request(`https://observe.test/external/operations?from=${fromMs}&to=${toMs}`), "/external/operations", service, intervalsManifest.service, intervalsManifest.nowMs);
    assert.equal(response.status, 200);
    const body = await response.json() as { frames?: { status: string; complete: boolean; gaps: string[] } };
    assert.equal(body.frames?.complete, false);
    assert.equal(body.frames?.status, "incomplete");
    assert.ok(body.frames?.gaps.some(gap => /lifetime totals.*reconcile|reconcile.*interval counts/u.test(gap)), JSON.stringify(body.frames?.gaps));
  } finally { db.db.close(); }
});

await test("long missing sequence runs are reported as one bounded range per producer lifetime", async () => {
  const db = database();
  const service = createObserveService(db, { now: () => intervalsManifest.nowMs, databaseBytes: () => 0 });
  try {
    const T = intervalsManifest.nowMs, fromMs = T - 120_000, midMs = T - 60_000;
    const frames = [
      testFrame("producer-range", fromMs, 1, fromMs, midMs, { recorded: 1, count: 1 }),
      testFrame("producer-range", fromMs, 1001, midMs, T, { final: true, recorded: 2, count: 1 })
    ];
    assert.ok((await service.ingestExternal(intervalsManifest.service, [], frames)).ok);
    const response = await handleApi(new Request(`https://observe.test/external/operations?from=${fromMs}&to=${T}`), "/external/operations", service, intervalsManifest.service, intervalsManifest.nowMs);
    const body = await response.json() as { frames?: { status: string; gaps: string[] } };
    assert.equal(body.frames?.status, "incomplete");
    const missing = body.frames?.gaps.filter(gap => /missing sequence/u.test(gap)) ?? [];
    assert.equal(missing.length, 1, JSON.stringify(body.frames?.gaps));
    assert.match(missing[0] ?? "", /missing sequences 2\.\.1000/u);
  } finally { db.db.close(); }
});

await test("a complete concurrent producer does not mask another lifetime missing coverage in the same window", async () => {
  const db = database();
  const service = createObserveService(db, { now: () => intervalsManifest.nowMs, databaseBytes: () => 0 });
  try {
    const T = intervalsManifest.nowMs, fromMs = T - 120_000, midMs = T - 60_000;
    const frames = [
      testFrame("producer-a", fromMs, 1, fromMs, midMs, { recorded: 1, count: 1 }),
      testFrame("producer-a", fromMs, 2, midMs, T, { final: true, recorded: 2, count: 1 }),
      testFrame("producer-b", fromMs - 60_000, 1, fromMs - 60_000, fromMs, { recorded: 1, count: 1 })
    ];
    assert.ok((await service.ingestExternal(intervalsManifest.service, [], frames)).ok);
    const response = await handleApi(new Request(`https://observe.test/external/operations?from=${fromMs}&to=${T}`), "/external/operations", service, intervalsManifest.service, intervalsManifest.nowMs);
    const body = await response.json() as { frames?: { status: string; complete: boolean; gaps: string[] } };
    assert.equal(body.frames?.complete, false);
    assert.ok(body.frames?.gaps.some(gap => /producer-b.*no final frame/u.test(gap)), JSON.stringify(body.frames?.gaps));
  } finally { db.db.close(); }
});

await test("frame-based windows align inward to clock minutes and partial edge minutes never read as complete", async () => {
  const db = database();
  const service = createObserveService(db, { now: () => intervalsManifest.nowMs, databaseBytes: () => 0 });
  try {
    const T = intervalsManifest.nowMs;
    const frames = [
      testFrame("producer-align", T - 180_000, 1, T - 180_000, T - 120_000, { recorded: 1, count: 1 }),
      testFrame("producer-align", T - 180_000, 2, T - 120_000, T - 60_000, { recorded: 2, count: 1 }),
      testFrame("producer-align", T - 180_000, 3, T - 60_000, T, { final: true, recorded: 3, count: 1 })
    ];
    assert.ok((await service.ingestExternal(intervalsManifest.service, [], frames)).ok);
    const unaligned = await handleApi(new Request(`https://observe.test/external/operations?from=${T - 179_999}&to=${T - 1}`), "/external/operations", service, intervalsManifest.service, intervalsManifest.nowMs);
    const aligned = await unaligned.json() as { fromMs: number; toMs: number; frames?: { status: string; complete: boolean; totals: { operations: number } | null } };
    assert.equal(aligned.fromMs, T - 120_000);
    assert.equal(aligned.toMs, T - 60_000);
    assert.equal(aligned.frames?.complete, true);
    assert.equal(aligned.frames?.totals?.operations, 1);

    const partial = await handleApi(new Request(`https://observe.test/external/operations?from=${T - 30_000}&to=${T}`), "/external/operations", service, intervalsManifest.service, intervalsManifest.nowMs);
    const partialBody = await partial.json() as { frames?: { complete: boolean; gaps: string[] } };
    assert.equal(partialBody.frames?.complete, false);
    assert.ok(partialBody.frames?.gaps.some(gap => /partial edge minutes|clock minutes/u.test(gap)), JSON.stringify(partialBody.frames?.gaps));
  } finally { db.db.close(); }
});

await test("a flood of tiny frames is bounded by the per-service frame row cap and evicted oldest first", async () => {
  const db = database();
  const capRows = 50_000, extra = 300, T = intervalsManifest.nowMs, fromMs = T - 300_000;
  try {
    const frames = Array.from({ length: capRows + extra }, (_, index) => testFrame("producer-flood", fromMs, index + 1, fromMs, T, { recorded: 0 }));
    assert.deepEqual(storeExternal(db, intervalsManifest.service, [], T, frames), { ok: true, accepted: capRows + extra, duplicate: 0 });
    const cleanupNow = T + 15 * 60_000 + 1;
    let cleaned = cleanup(db, cleanupNow);
    for (let pass = 0; cleaned.more && pass < 20; pass++) cleaned = cleanup(db, cleanupNow);
    assert.equal(cleaned.more, false);
    assert.equal(db.rows<{ n: number }>("SELECT COUNT(*) AS n FROM observe_interval_frames")[0]?.n, capRows);
    const bytes = db.rows<{ bytes: number }>("SELECT COALESCE(SUM(LENGTH(CAST(payload AS BLOB))), 0) AS bytes FROM observe_interval_frames")[0]?.bytes ?? 0;
    assert.ok(bytes <= 96 * 1024 * 1024, `retained ${bytes} bytes`);
    const evicted = db.rows<{ count: number | null }>("SELECT SUM(count) AS count FROM observe_health_events WHERE counter = 'evicted' AND reason = 'interval_frames'")[0]?.count ?? 0;
    assert.equal(evicted, extra);
  } finally { db.db.close(); }
});

await test("a lifetime without a final frame is incomplete after its last frame and never reads as zero", async () => {
  const db = database();
  const service = createObserveService(db, { now: () => intervalsManifest.nowMs, databaseBytes: () => 0 });
  try {
    const T = intervalsManifest.nowMs, fromMs = T - 120_000, midMs = T - 60_000;
    assert.ok((await service.ingestExternal(intervalsManifest.service, [], [testFrame("producer-open", fromMs, 1, fromMs, midMs, { recorded: 0 })])).ok);
    const response = await handleApi(new Request(`https://observe.test/external/operations?from=${midMs}&to=${T}`), "/external/operations", service, intervalsManifest.service, intervalsManifest.nowMs);
    const body = await response.json() as { operations: unknown[]; frames?: { status: string; complete: boolean; gaps: string[]; totals: unknown } };
    assert.equal(body.frames?.status, "incomplete");
    assert.equal(body.frames?.complete, false);
    assert.equal(body.frames?.totals, null);
    assert.deepEqual(body.operations, []);
    assert.ok(body.frames?.gaps.some(gap => /no final frame/u.test(gap)), JSON.stringify(body.frames?.gaps));
  } finally { db.db.close(); }
});

await test("a producer clock regression names the backwards interval and stays incomplete", async () => {
  const db = database();
  const service = createObserveService(db, { now: () => intervalsManifest.nowMs, databaseBytes: () => 0 });
  try {
    const T = intervalsManifest.nowMs, fromMs = T - 120_000, midMs = T - 60_000;
    const frames = [
      testFrame("producer-regress", fromMs, 1, midMs, T, { recorded: 1, count: 1 }),
      testFrame("producer-regress", fromMs, 2, fromMs, midMs, { final: true, recorded: 2, count: 1 })
    ];
    assert.ok((await service.ingestExternal(intervalsManifest.service, [], frames)).ok);
    const response = await handleApi(new Request(`https://observe.test/external/operations?from=${fromMs}&to=${T}`), "/external/operations", service, intervalsManifest.service, intervalsManifest.nowMs);
    const body = await response.json() as { frames?: { status: string; complete: boolean; gaps: string[] } };
    assert.equal(body.frames?.complete, false);
    assert.equal(body.frames?.status, "incomplete");
    assert.ok(body.frames?.gaps.some(gap => /clock regression.*toMs backwards|toMs backwards.*clock regression/u.test(gap)), JSON.stringify(body.frames?.gaps));
  } finally { db.db.close(); }
});
