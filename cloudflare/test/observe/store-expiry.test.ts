import assert from "node:assert/strict";
import { DatabaseSync } from "node:sqlite";
import test from "node:test";
import { CLEANUP_BATCH, CLEANUP_INTERVAL_MS, EXTERNAL_EVENT_CAP, RETENTION_MS } from "../../src/observe/core/limits.ts";
import { cleanup, health, ingestExternal, initializeStore, nextCleanupAt, readExternalEvents } from "../../src/observe/core/store.ts";
import { createObserveService } from "../../src/observe/core/service.ts";
import { readApplicationTelemetry, summarizeExternalOperations } from "../../src/observe/application/telemetry.ts";
import { encodeBatch } from "../../src/observe/ingest/codec.ts";
import { receiveEvents } from "../../src/observe/ingest/failures.ts";
import type { ExternalEvent } from "../../src/observe/ingest/model.ts";
import { handleApi } from "../../src/observe/http/api.ts";
import type { SqlValue } from "../../src/core/sql.ts";
import { database, H, T0, wrap, type TestDatabase } from "./support.ts";

const now = T0 + RETENTION_MS;
const cutoff = T0;

function insert(db: ReturnType<typeof database>, id: string, received: number, event: number): void {
  db.run("INSERT INTO observe_external_events VALUES (?, ?, ?, ?, ?, ?)", "service", id, received, event, "application", "{}");
}

await test("external expiry uses either timestamp including the cutoff", () => {
  const db = database();
  insert(db, "received", cutoff, cutoff + 1);
  insert(db, "event", cutoff + 1, cutoff);
  insert(db, "both", cutoff - 1, cutoff - 1);
  insert(db, "retained", cutoff + 1, cutoff + 1);
  assert.deepEqual(cleanup(db, now), { deleted: 3, evicted: 0, more: false });
  assert.deepEqual(db.rows<{ event_id: string }>("SELECT event_id FROM observe_external_events").map(row => row.event_id), ["retained"]);
  const report = health(db, now);
  assert.equal(report.evicted, 0);
  assert.equal(report.writes.cleanupRows, 3);
  assert.equal(report.writes.accepted, 0);
});

await test("external cleanup is bounded and immediately schedules a backlog", () => {
  const db = database();
  for (let i = 0; i < CLEANUP_BATCH + 1; i++) insert(db, String(i), cutoff, cutoff + 1);
  const first = cleanup(db, now);
  assert.deepEqual(first, { deleted: CLEANUP_BATCH + 1, evicted: 0, more: true });
  assert.equal(nextCleanupAt(db, now, first), now);
  assert.equal(db.rows<{ n: number }>("SELECT COUNT(*) AS n FROM observe_external_events")[0]!.n, 1);
  assert.equal(health(db, now).writes.cleanupRows, CLEANUP_BATCH + 1);
  const second = cleanup(db, now);
  assert.deepEqual(second, { deleted: 1, evicted: 0, more: false });
  assert.equal(nextCleanupAt(db, now, second), now + CLEANUP_INTERVAL_MS, "the minute rollup still has to expire");  assert.equal(health(db, now).writes.cleanupRows, CLEANUP_BATCH + 2);
  const last = cleanup(db, now + CLEANUP_INTERVAL_MS);
  assert.deepEqual(db.rows("SELECT * FROM observe_application_rollups"), []);
  assert.equal(nextCleanupAt(db, now + CLEANUP_INTERVAL_MS, last), null);
});

const M = 60_000;
const START = T0 - 24 * H;

interface Seed { readonly prefix: string; readonly count: number; readonly outcome: string; readonly fromMs: number; readonly stepMs: number; readonly receivedMs?: number; readonly padding?: number }

function seed(db: TestDatabase, { prefix, count, outcome, fromMs, stepMs, receivedMs, padding = 0 }: Seed): void {
  db.run(`WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM n WHERE i + 1 < ?)
    INSERT INTO observe_external_events SELECT 'stats', ? || '-' || i, COALESCE(?, ? + i * ?), ? + i * ?, 'application',
      json_object('schemaVersion', 1, 'eventId', ? || '-' || i, 'atMs', ? + i * ?, 'operation', ?, 'outcome', ?, 'durationMs', i % 100, 'work', json_object(), 'release', substr(hex(zeroblob(?)), 1, ?), 'service', 'stats') FROM n`,
  count, prefix, receivedMs ?? null, fromMs, stepMs, fromMs, stepMs, prefix, fromMs, stepMs, prefix, outcome, padding, padding);
}

const remaining = (db: TestDatabase, operation: string) => db.rows<{ event_id: string }>("SELECT event_id FROM observe_application_projection WHERE operation = ? ORDER BY event_at, event_id", operation).map(row => Number(row.event_id.split("-")[1]));

function drain(db: TestDatabase, nowMs: number): { readonly evicted: number; readonly passes: number } {
  for (let passes = 1, evicted = 0; ; passes++) {
    const result = cleanup(db, nowMs);
    assert.ok(result.evicted <= EXTERNAL_EVENT_CAP.evictionsPerPass);
    evicted += result.evicted;
    if (!result.more) return { evicted, passes };
    assert.equal(nextCleanupAt(db, nowMs, result), nowMs);
  }
}

await test("the row cap evicts failures beyond half the cap, then successes, and keeps every count", () => {
  const db = database();
  seed(db, { prefix: "failure", count: 48_600, outcome: "error", fromMs: START, stepMs: 1_000 });
  seed(db, { prefix: "success", count: 2_500, outcome: "ok", fromMs: START + 500, stepMs: 1_000 });
  const window = { fromMs: START, toMs: T0 };
  const before = summarizeExternalOperations(db, "stats", T0, window);
  assert.deepEqual(before.operations.map(row => row.events), [48_600, 2_500]);
  assert.deepEqual(drain(db, T0), { evicted: 1_100, passes: 5 });
  assert.deepEqual([remaining(db, "failure").length, remaining(db, "success")[0]], [47_500, 0]);
  assert.deepEqual(summarizeExternalOperations(db, "stats", T0, window), before);

  seed(db, { prefix: "later", count: 3_000, outcome: "error", fromMs: T0 - 4 * H, stepMs: 1_000 });
  assert.deepEqual(drain(db, T0), { evicted: 3_000, passes: 12 });
  assert.deepEqual([remaining(db, "success").length, remaining(db, "success")[0], remaining(db, "failure")[0], remaining(db, "later").length], [2_500, 0, 4_100, 3_000]);
  assert.deepEqual(summarizeExternalOperations(db, "stats", T0, window).operations.map(row => [row.operation, row.events]), [["failure", 48_600], ["later", 3_000], ["success", 2_500]]);
  assert.deepEqual(health(db, T0).reasons.map(({ counter, reason, count }) => [counter, reason, count]), [["evicted", "external_events", 4_100]]);
});

await test("a failure surge beyond the cap keeps the newest failures and successes and leaves the floor old", () => {
  const db = database();
  const failed = EXTERNAL_EVENT_CAP.rows + 10_000;
  const protectedCutoff = T0 - EXTERNAL_EVENT_CAP.protectedMs;
  seed(db, { prefix: "failure", count: failed, outcome: "error", fromMs: START, stepMs: 1_000 });
  seed(db, { prefix: "older", count: 500, outcome: "ok", fromMs: START - H, stepMs: 1_000 });
  seed(db, { prefix: "newer", count: 500, outcome: "ok", fromMs: protectedCutoff + 60_000, stepMs: 100, receivedMs: protectedCutoff });
  const excess = failed + 1_000 - EXTERNAL_EVENT_CAP.rows;
  assert.deepEqual(drain(db, T0), { evicted: excess, passes: Math.ceil(excess / EXTERNAL_EVENT_CAP.evictionsPerPass) });
  assert.deepEqual([remaining(db, "older").length, remaining(db, "newer").length], [500, 500]);
  assert.deepEqual([remaining(db, "failure").length, remaining(db, "failure")[0], remaining(db, "failure").at(-1)], [failed - excess, excess, failed - 1]);
  const floor = db.rows<{ removed_through: number }>("SELECT removed_through FROM observe_external_retention WHERE service = 'stats'")[0]!.removed_through;
  assert.ok(floor < protectedCutoff, `removed_through ${floor} reached the protection window ${protectedCutoff}`);
});

await test("the byte cap evicts by payload size and never a row received in the last 15 minutes", () => {
  const db = database();
  const padding = 1024 * 1024;
  seed(db, { prefix: "old", count: 4, outcome: "ok", fromMs: START, stepMs: M, padding });
  seed(db, { prefix: "late", count: 60, outcome: "ok", fromMs: START - H, stepMs: M, receivedMs: T0 - EXTERNAL_EVENT_CAP.protectedMs + 1, padding });
  seed(db, { prefix: "fresh", count: 40, outcome: "ok", fromMs: T0 - M, stepMs: 1, padding });
  const cleaned = cleanup(db, T0);
  assert.deepEqual(cleaned, { deleted: 0, evicted: 4, more: false });
  assert.deepEqual([remaining(db, "old").length, remaining(db, "late").length, remaining(db, "fresh").length], [0, 60, 40]);
  const due = nextCleanupAt(db, T0, cleaned);
  assert.equal(due, T0 + EXTERNAL_EVENT_CAP.protectedMs);
  assert.equal(cleanup(db, due!).evicted, 5);
  assert.equal(remaining(db, "late")[0], 5);
});

await test("a replay at or below the removal floor is refused whole and counted once, while retained and newer ids behave as before", async () => {
  const db = database();
  const event = (eventId: string, atMs: number): ExternalEvent => ({ schemaVersion: 1, eventId, atMs, operation: "save", outcome: "ok", durationMs: 1, work: {}, release: "r1", service: "stats" });
  const first = event("first", START), second = event("second", START + 1), retained = event("retained", START - 1);
  assert.ok(ingestExternal(db, "stats", await receiveEvents("stats", [first, second, retained]), START).ok);
  db.run("DELETE FROM observe_external_events WHERE event_id IN ('first', 'second')");
  const counted = () => summarizeExternalOperations(db, "stats", T0).operations[0]!.events;
  const service = createObserveService(db, { now: () => T0, databaseBytes: () => 0 });
  const post = (events: readonly ExternalEvent[]) => handleApi(new Request("https://observe.test/ingest/observe/v1/batches", { method: "POST", headers: { "content-type": "application/json" }, body: encodeBatch({ events }) }), "/ingest/observe/v1/batches", service, "stats", T0);
  for (const batch of [[first], [second], [event("unknown", START + 1)], [event("newer", START + 2), first]]) {
    const response = await post(batch);
    assert.equal(response.status, 400);
    assert.equal((await response.json() as { error: { code: string } }).error.code, "expired_event");
  }
  assert.equal(counted(), 3);
  assert.deepEqual(await (await post([retained])).json(), { accepted: 0, duplicate: 1 });
  assert.deepEqual(await (await post([event("newer", START + 2)])).json(), { accepted: 1, duplicate: 0 });
  assert.equal(counted(), 4);
});

await test("minute rollups outlive expired raw rows and expire by their own age in bounded passes", () => {
  const db = database();
  db.run(`WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM n WHERE i + 1 < ?) INSERT INTO observe_external_events SELECT 'stats', 'e' || i, ?, ?, 'application', json_object('operation', 'op' || i, 'outcome', 'ok', 'durationMs', 1) FROM n`, CLEANUP_BATCH + 1, T0, T0 + 1);
  const minutes = () => db.rows<{ n: number }>("SELECT COUNT(*) AS n FROM observe_application_rollups WHERE resolution = 60000")[0]!.n;
  assert.deepEqual(cleanup(db, now).more, true);
  assert.deepEqual(cleanup(db, now), { deleted: 1, evicted: 0, more: false });
  assert.deepEqual([minutes(), db.rows("SELECT 1 FROM observe_application_rollups WHERE resolution = 1000").length], [CLEANUP_BATCH + 1, 0]);
  assert.equal(cleanup(db, now + M).more, false);
  assert.equal(minutes(), CLEANUP_BATCH + 1);
  assert.equal(cleanup(db, now + M + 1).more, true);
  assert.equal(minutes(), 1);
  assert.equal(cleanup(db, now + M + 1).more, false);
  assert.equal(minutes(), 0);
});

await test("every query on raw events seeks an index", async context => {
  const db = database();
  seed(db, { prefix: "bulk", count: EXTERNAL_EVENT_CAP.rows + 10, outcome: "ok", fromMs: START, stepMs: 1_000 });
  const queries = new Map<string, SqlValue[]>();
  for (const method of ["rows", "run"] as const) {
    const original = db[method].bind(db) as (query: string, ...params: SqlValue[]) => never;
    context.mock.method(db, method, (query: string, ...params: SqlValue[]) => { if (query.includes("observe_external_events")) queries.set(query, params); return original(query, ...params); });
  }
  const fresh: ExternalEvent = { schemaVersion: 1, eventId: "fresh", atMs: T0, operation: "save", outcome: "ok", durationMs: 1, work: {}, release: "r1", service: "stats" };
  assert.ok(ingestExternal(db, "stats", await receiveEvents("stats", [fresh]), T0).ok);
  readExternalEvents(db, "stats", T0);
  readApplicationTelemetry(db, "stats", T0, {});
  const cleaned = cleanup(db, T0);
  assert.equal(cleaned.evicted, 11);
  nextCleanupAt(db, T0, cleaned);
  context.mock.restoreAll();
  assert.equal(queries.size, 9);
  for (const [query, params] of queries) {
    const plan = db.db.prepare(`EXPLAIN QUERY PLAN ${query}`).all(...params) as { detail: string }[];
    assert.ok(!plan.some(row => /^SCAN (?:observe_external_events|e)\b/u.test(row.detail)), `${query}\n${plan.map(row => row.detail).join("\n")}`);
  }
});

await test("the failure-share probe seeks the projection primary key", async context => {
  const db = database();
  seed(db, { prefix: "failure", count: EXTERNAL_EVENT_CAP.rows + EXTERNAL_EVENT_CAP.evictionsPerPass, outcome: "error", fromMs: START, stepMs: 1_000 });
  const probes = new Map<string, SqlValue[]>();
  const original = db.rows.bind(db) as (query: string, ...params: SqlValue[]) => never;
  context.mock.method(db, "rows", (query: string, ...params: SqlValue[]) => {
    if (query.includes("observe_application_projection") && query.includes("OFFSET")) probes.set(query, params);
    return original(query, ...params);
  });
  const cleaned = cleanup(db, T0);
  context.mock.restoreAll();
  assert.equal(cleaned.evicted, EXTERNAL_EVENT_CAP.evictionsPerPass);
  assert.equal(probes.size, 1);
  for (const [query, params] of probes) {
    const plan = db.db.prepare(`EXPLAIN QUERY PLAN ${query}`).all(...params) as { detail: string }[];
    assert.ok(plan.some(row => row.detail.startsWith("SEARCH observe_application_projection USING PRIMARY KEY")), `${query}\n${plan.map(row => row.detail).join("\n")}`);
  }
});

await test("next expiry considers both timestamps and respects the moving interval floor", () => {
  const db = database();
  insert(db, "event", cutoff + 10, cutoff + 2);
  insert(db, "received", cutoff + 1, cutoff + 20);
  const cleaned = { deleted: 0, evicted: 0, more: false };
  assert.equal(nextCleanupAt(db, T0, cleaned), cutoff + 1 + RETENTION_MS);
  assert.equal(nextCleanupAt(db, now, cleaned), now + CLEANUP_INTERVAL_MS);
  assert.equal(nextCleanupAt(db, now + 10, cleaned), now + 10 + CLEANUP_INTERVAL_MS);
});

await test("existing external-event tables acquire expiry indexes without rewriting rows", () => {
  const raw = new DatabaseSync(":memory:");
  raw.exec("CREATE TABLE observe_external_events (service TEXT NOT NULL, event_id TEXT NOT NULL, received_at INTEGER NOT NULL, event_at INTEGER NOT NULL, provenance TEXT NOT NULL CHECK (provenance = 'application'), payload TEXT NOT NULL, PRIMARY KEY (service, event_id)) WITHOUT ROWID");
  raw.exec("INSERT INTO observe_external_events VALUES ('service', 'old', 1, 2, 'application', '{}')");
  const db = wrap(raw);
  initializeStore(db);
  initializeStore(db);
  assert.deepEqual(db.rows<{ event_id: string }>("SELECT event_id FROM observe_external_events").map(row => row.event_id), ["old"]);
  assert.equal(db.rows("SELECT name FROM sqlite_master WHERE name IN ('observe_external_events_event_at', 'observe_external_events_received_at')").length, 2);
});
