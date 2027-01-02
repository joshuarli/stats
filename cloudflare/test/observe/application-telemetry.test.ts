import assert from "node:assert/strict";
import test from "node:test";
import { DatabaseSync } from "node:sqlite";
import { createObserveService } from "../../src/observe/core/service.ts";
import { readApplicationSummary, readApplicationSummaryTimed, readApplicationTelemetry, summarizeExternalOperations } from "../../src/observe/application/telemetry.ts";
import { cleanup, initializeStore, ingestExternal, listIssues } from "../../src/observe/core/store.ts";
import { APPLICATION_ROLLUP_TABLE, APPLICATION_SUMMARY_TABLE } from "../../src/observe/application/schema.ts";
import { initializeMaintenance } from "../../src/core/export/maintenance.ts";
import { beginImport, exportManifest, exportPage, finishImport, importRows, setFence } from "../../src/core/export/snapshot.ts";
import { nodeSqlScopes } from "../../src/node/sql.ts";
import { receiveEvents } from "../../src/observe/ingest/failures.ts";
import { PROVENANCE } from "../../src/observe/ingest/model.ts";
import { encodeEvent } from "../../src/observe/ingest/codec.ts";
import type { SqlValue } from "../../src/core/sql.ts";
import type { ExternalEvent } from "../../src/observe/ingest/model.ts";
import { handleApi } from "../../src/observe/http/api.ts";
import { database, wrap, T0, H, D, type TestDatabase } from "./support.ts";

const APPLICATION_SNAPSHOT_POLICY = { derivedTables: new Set<string>([APPLICATION_SUMMARY_TABLE, "observe_frame_digests"]) };

const event = (index: number, service = "stats"): ExternalEvent => ({
  schemaVersion: 1, eventId: `event-${index}`, atMs: T0 - H + index,
  operation: `operation-${index % 25}`, outcome: index % 2 === 0 ? "ok" : "error",
  durationMs: 10, work: index % 3 === 0 ? { http_status: 503 } : {}, release: "release-1", service
});

const ACCUMULATED_TABLES: ReadonlySet<string> = new Set([APPLICATION_ROLLUP_TABLE, "observe_external_retention"]);

function storeRaw(db: TestDatabase, batch: readonly ExternalEvent[]): void {
  for (const entry of batch) db.run("INSERT INTO observe_external_events VALUES (?, ?, ?, ?, ?, ?)", entry.service, entry.eventId, T0, entry.atMs, PROVENANCE, encodeEvent(entry));
}

function legacyDatabase() {
  const template = database();
  try {
    const sql = nodeSqlScopes(template.db).open();
    initializeMaintenance(sql);
    setFence(sql, true);
    const manifest = exportManifest(sql, "observe:stats", T0, null, APPLICATION_SNAPSHOT_POLICY);
    const canonical = manifest.tables.filter(table => !ACCUMULATED_TABLES.has(table.name));
    assert.equal(canonical.length, 7);
    const legacy = wrap(new DatabaseSync(":memory:"));
    for (const table of canonical) legacy.run(table.sql);
    return legacy;
  } finally { template.db.close(); }
}

await test("summary reads use compact scalar rows without opening canonical events or their payload index", async context => {
  const db = database();
  try {
    ingestExternal(db, "stats", await receiveEvents("stats", [event(0), event(1)]), T0);
    const original = db.rows.bind(db);
    let query = "";
    let parameters: SqlValue[] = [];
    context.mock.method(db, "rows", (sql: string, ...values: SqlValue[]) => {
      if (sql.includes("WITH ranges AS MATERIALIZED")) { query = sql; parameters = values; }
      return original(sql, ...values);
    });
    assert.equal(readApplicationSummary(db, "stats", T0, {}).totals?.events, 2);
    const plan = db.db.prepare(`EXPLAIN QUERY PLAN ${query}`).all(...parameters) as { detail: string }[];
    assert.ok(plan.some(row => row.detail.includes("SEARCH p USING PRIMARY KEY")));
    const roots = db.rows<{ rootpage: number }>("SELECT rootpage FROM sqlite_master WHERE name = 'observe_external_events' OR tbl_name = 'observe_external_events'");
    const code = db.db.prepare(`EXPLAIN ${query}`).all(...parameters) as { opcode: string; p1: number; p2: number }[];
    assert.ok(!code.some(op => op.opcode === "OpenRead" && roots.some(root => op.p2 === root.rootpage)));
  } finally { db.db.close(); }
});

await test("the summary and operations read open no raw event row or index", async context => {
  const db = database();
  try {
    const delivery = (base: ExternalEvent, id: string, sampledOut?: number): ExternalEvent => ({
      ...base,
      delivery: { id, sequence: 1, accepted: 1, dropped: 0, queued: 0, startedAtMs: T0 - H, atMs: base.atMs, ...(sampledOut === undefined ? {} : { sampledOut }) }
    });
    ingestExternal(db, "stats", await receiveEvents("stats", [delivery(event(0), "producer-a"), delivery(event(1), "producer-a"), event(2)]), T0);
    const queries: { readonly sql: string; readonly values: SqlValue[] }[] = [];
    const original = db.rows.bind(db);
    context.mock.method(db, "rows", (sql: string, ...values: SqlValue[]) => { queries.push({ sql, values }); return original(sql, ...values); });
    const filter = { fromMs: T0 - H + 1, toMs: T0 - 1 };
    assert.equal(summarizeExternalOperations(db, "stats", T0, filter).operations.length, 2);
    assert.equal(queries.length, 5);
    assert.equal(queries.filter(entry => entry.sql.includes("observe_event_evidence")).length, 1);
    assert.ok(!queries.some(entry => entry.sql.includes("observe_external_events")));
    readApplicationSummary(db, "stats", T0, filter);
    assert.equal(queries.length, 7);
    const raw = new Set(original<{ rootpage: number }>("SELECT rootpage FROM sqlite_master WHERE tbl_name = 'observe_external_events' AND rootpage > 0").map(row => row.rootpage));
    assert.equal(raw.size, 5);
    for (const { sql, values } of queries) {
      const code = db.db.prepare(`EXPLAIN ${sql}`).all(...values) as { opcode: string; p2: number }[];
      assert.ok(!code.some(op => op.opcode === "OpenRead" && raw.has(op.p2)), sql);
    }
  } finally { db.db.close(); }
});

await test("backfilling the compact projection preserves canonical rows, export compatibility and duplicate identity", async () => {
  const db = legacyDatabase();
  try {
    const sql = nodeSqlScopes(db.db).open();
    const batch = [event(0), { ...event(1), outcome: "cancelled" }, { ...event(2), work: { http_status: 503.5 } }];
    const received = await receiveEvents("stats", batch);
    storeRaw(db, batch);
    initializeMaintenance(sql);
    setFence(sql, true);
    const before = exportManifest(sql, "observe:stats", T0, null, APPLICATION_SNAPSHOT_POLICY);
    assert.equal(db.rows("SELECT 1 FROM sqlite_master WHERE name = ?", APPLICATION_SUMMARY_TABLE).length, 0);
    initializeStore(db);
    const after = exportManifest(sql, "observe:stats", T0, null, APPLICATION_SNAPSHOT_POLICY);
    assert.deepEqual(after.tables.filter(table => !ACCUMULATED_TABLES.has(table.name)), before.tables);
    const summary = readApplicationSummary(db, "stats", T0, {});
    assert.equal(summary.totals?.events, 3);
    assert.equal(summary.totals.requests, 1);
    assert.equal(summary.totals.cancelled, 1);
    setFence(sql, false);
    assert.deepEqual(ingestExternal(db, "stats", received, T0), { ok: true, accepted: 0, duplicate: 3 });
    assert.deepEqual(ingestExternal(db, "stats", await receiveEvents("stats", [{ ...batch[0]!, durationMs: 999 }]), T0), { ok: false, code: "event_conflict" });
    assert.deepEqual(readApplicationSummary(db, "stats", T0, {}).totals, summary.totals);
  } finally { db.db.close(); }
});

await test("projection creation and backfill roll back together and repeat initialization avoids another backfill", () => {
  const db = legacyDatabase();
  try {
    storeRaw(db, [event(0)]);
    db.failOnRun = query => query.startsWith(`INSERT INTO ${APPLICATION_SUMMARY_TABLE}`);
    assert.throws(() => initializeStore(db), /injected write failure/u);
    assert.deepEqual(db.rows("SELECT name FROM sqlite_master WHERE name = ? OR name LIKE 'observe_projection_%'", APPLICATION_SUMMARY_TABLE), []);
    db.failOnRun = null;
    db.failOnRun = query => query.startsWith(`INSERT INTO ${APPLICATION_ROLLUP_TABLE}`);
    assert.throws(() => initializeStore(db), /injected write failure/u);
    assert.deepEqual(db.rows("SELECT name FROM sqlite_master WHERE name = ? OR name LIKE 'observe_rollup_%'", APPLICATION_ROLLUP_TABLE), []);
    db.failOnRun = null;
    initializeStore(db);
    db.failOnRun = query => query.startsWith(`INSERT INTO ${APPLICATION_SUMMARY_TABLE}`);
    initializeStore(db);
    assert.equal(readApplicationSummary(db, "stats", T0, {}).totals?.events, 1);
  } finally { db.db.close(); }
});

await test("a refused update, a rollback and cleanup leave exact projection rows", async () => {
  const db = database();
  try {
    ingestExternal(db, "stats", await receiveEvents("stats", [{ ...event(0), atMs: T0 - H / 2, durationMs: 999, work: { http_status: 200.5 } }, event(1)]), T0);
    assert.throws(() => db.run("UPDATE observe_external_events SET event_at = ?", T0), /external events are immutable/u);
    const summary = readApplicationSummary(db, "stats", T0, {});
    const detail = readApplicationTelemetry(db, "stats", T0, {});
    assert.deepEqual(summary.totals, detail.totals);
    assert.equal(summary.totals?.requests, 0);
    assert.throws(() => db.transaction(() => { db.run("DELETE FROM observe_external_events"); throw new Error("abort mutation"); }), /abort mutation/u);
    assert.deepEqual(readApplicationSummary(db, "stats", T0, {}), summary);
    assert.equal(cleanup(db, T0 + 8 * D).deleted, 3);
    assert.deepEqual(db.rows(`SELECT * FROM ${APPLICATION_SUMMARY_TABLE}`), []);
    assert.deepEqual(db.rows(`SELECT * FROM ${APPLICATION_ROLLUP_TABLE}`), []);
  } finally { db.db.close(); }
});

await test("snapshot import rebuilds the projection, keeps rollups whose raw rows are gone, and resumes without clearing accepted rows", async () => {
  const source = database(), target = database();
  try {
    const removed = await receiveEvents("stats", [{ ...event(3), atMs: T0 - 2 * H }]);
    ingestExternal(source, "stats", removed, T0);
    ingestExternal(source, "stats", await receiveEvents("stats", [event(0), event(1), event(2)]), T0);
    source.run("DELETE FROM observe_external_events WHERE event_id = 'event-3'");
    const from = nodeSqlScopes(source.db).open(), to = nodeSqlScopes(target.db).open();
    for (const sql of [from, to]) initializeMaintenance(sql);
    setFence(from, true);
    const manifest = exportManifest(from, "observe:stats", T0, null, APPLICATION_SNAPSHOT_POLICY);
    assert.equal(manifest.tables.length, 9);
    beginImport(to, manifest, APPLICATION_SNAPSHOT_POLICY);
    for (const table of manifest.tables) {
      const page = exportPage(from, table.name, null, 2000, APPLICATION_SNAPSHOT_POLICY);
      importRows(to, table.name, 0, page.rows);
      if (table.name === "observe_external_events") {
        beginImport(to, manifest, APPLICATION_SNAPSHOT_POLICY);
        assert.equal(to.rows<{ n: number }>(`SELECT COUNT(*) AS n FROM ${APPLICATION_SUMMARY_TABLE}`)[0]?.n, 3);
        assert.ok(to.rows<{ n: number }>(`SELECT COUNT(*) AS n FROM ${APPLICATION_ROLLUP_TABLE}`)[0]!.n > 0);
        importRows(to, table.name, 0, page.rows);
      }
    }
    finishImport(to, APPLICATION_SNAPSHOT_POLICY);
    assert.equal(readApplicationSummary(target, "stats", T0, {}).totals?.events, 4);
    assert.deepEqual(readApplicationSummary(target, "stats", T0, {}), readApplicationSummary(source, "stats", T0, {}));
    setFence(to, true);
    assert.deepEqual(exportManifest(to, "observe:stats", T0, null, APPLICATION_SNAPSHOT_POLICY), manifest);
    setFence(to, false);
    assert.deepEqual(ingestExternal(target, "stats", removed, T0), { ok: false, code: "expired_event" });
    ingestExternal(target, "stats", await receiveEvents("stats", [event(4)]), T0);
    assert.equal(readApplicationSummary(target, "stats", T0, {}).totals?.events, 5);
  } finally { source.db.close(); target.db.close(); }
});

await test("application telemetry summarizes the full window with bounded detail and service isolation", async () => {
  const db = database();
  try {
    for (let start = 0; start < 6000; start += 100) {
      const batch = Array.from({ length: 100 }, (_, index) => event(start + index));
      ingestExternal(db, "stats", await receiveEvents("stats", batch), T0);
    }
    ingestExternal(db, "other", await receiveEvents("other", [event(0, "other")]), T0);
    const result = readApplicationTelemetry(db, "stats", T0, { fromMs: T0 - H, toMs: T0 });
    assert.equal(result.totals?.events, 6000);
    assert.equal(result.totals?.failed, 3000);
    assert.equal(result.totals?.requests, 2000);
    assert.equal(result.totals?.status5xx, 2000);
    assert.equal(result.totals?.durationMsSum, 60_000);
    assert.equal(result.totals?.requestDurationMsSum, 20_000);
    assert.equal(result.totals?.requestDurationMsMax, 10);
    assert.equal(result.operations.length, 20);
    assert.equal(result.moreOperations, true);
    assert.deepEqual(result.operations.map(row => row.operation), Array.from({ length: 25 }, (_, index) => `operation-${index}`).sort().slice(0, 20));
    assert.equal(result.recent.length, 50);
    assert.equal(result.moreRecent, true);
    assert.equal(result.recent[0]?.eventId, "event-5999");
    assert.equal(result.buckets.reduce((sum, bucket) => sum + bucket.events, 0), 6000);
    assert.ok(result.buckets.length <= 121);
    assert.equal(result.provenance, "application");
    assert.equal("cpuMs" in result.totals!, false);
    const absent = readApplicationTelemetry(db, "absent", T0, {});
    assert.equal(absent.totals, null);
    assert.deepEqual(absent.buckets, []);
  } finally { db.db.close(); }
});

await test("summary reads preserve complete aggregates without loading recent event payloads", async context => {
  const db = database();
  try {
    const batch: ExternalEvent[] = [
      { ...event(0), eventId: "private-request-id", durationMs: 20, work: { http_status: 200 } },
      { ...event(1), outcome: "ok", durationMs: 120, work: {} },
      { ...event(2), outcome: "cancelled", durationMs: 10, work: {} }
    ];
    ingestExternal(db, "stats", await receiveEvents("stats", batch), T0);
    const detail = readApplicationTelemetry(db, "stats", T0, {});
    const read = db.rows.bind(db);
    const reads = context.mock.method(db, "rows", (query: string, ...parameters: SqlValue[]) => {
      assert.match(query, /^\s*SELECT\b/iu, "OpenOrange 1.0.2 sends other leading keywords through a write turn");
      return read(query, ...parameters);
    });
    const summary = readApplicationSummary(db, "stats", T0, {});
    assert.deepEqual(summary.totals, detail.totals);
    assert.deepEqual(summary.buckets, detail.buckets);
    assert.deepEqual(summary.operations, detail.operations);
    assert.equal(summary.totals?.cancelled, 1);
    assert.equal(summary.totals?.requestDurationMsSum, 20);
    assert.equal(summary.totals?.durationMsSum, 150);
    assert.equal(reads.mock.callCount(), 2);
    assert.equal("recent" in summary, false);
    assert.doesNotMatch(JSON.stringify(summary), /private-request-id/);
    const store = createObserveService(db, { now: () => T0 });
    const response = await handleApi(new Request("https://observe/external/telemetry/summary"), "/external/telemetry/summary", store, "stats", T0);
    assert.equal(response.status, 200);
    assert.match(response.headers.get("Server-Timing")!, /app-store;dur=\d+\.\d{3}, app-query;dur=\d+\.\d{3}, app-issues;dur=\d+\.\d{3}, app-read;dur=\d+\.\d{3}, app-encode;dur=\d+\.\d{3}/u);
    assert.deepEqual(await response.json(), summary);
  } finally { db.db.close(); }
});

await test("application telemetry uses a half-open window and rejects malformed HTTP filters", async () => {
  const db = database();
  try {
    const batch = [event(0), { ...event(1), atMs: T0 }];
    ingestExternal(db, "stats", await receiveEvents("stats", batch), T0);
    const result = readApplicationTelemetry(db, "stats", T0, { fromMs: T0 - H, toMs: T0 });
    assert.equal(result.totals?.events, 1);
    const store = createObserveService(db, { now: () => T0 });
    const response = await handleApi(new Request("https://observe/external/telemetry?from=1&from=2"), "/external/telemetry", store, "stats", T0);
    assert.equal(response.status, 400);
    const valid = await handleApi(new Request(`https://observe/external/telemetry?from=${T0 - H}&to=${T0}`), "/external/telemetry", store, "stats", T0);
    assert.equal(valid.status, 200);
    assert.equal((await valid.json() as { totals: { events: number } }).totals.events, 1);
  } finally { db.db.close(); }
});

await test("summary keeps HTTP status boundaries and background durations distinct", async () => {
  const db = database();
  try {
    const statuses = [99, 100, 199, 200, 299, 300, 399, 400, 499, 500, 599, 600];
    const batch = statuses.map((status, index) => ({ ...event(index), outcome: "ok", durationMs: index + 1, work: { http_status: status } }));
    ingestExternal(db, "stats", await receiveEvents("stats", batch), T0);
    const result = readApplicationSummary(db, "stats", T0, { fromMs: T0 - H, toMs: T0 });
    assert.equal(result.totals?.events, 12);
    assert.equal(result.totals?.requests, 10);
    assert.equal(result.totals?.requestDurationMsSum, 65);
    assert.equal(result.totals?.requestDurationMsMax, 11);
    assert.equal(result.totals?.durationMsSum, 78);
    assert.equal(result.totals?.durationMsMax, 12);
    assert.deepEqual([result.totals?.status2xx, result.totals?.status3xx, result.totals?.status4xx, result.totals?.status5xx], [2, 2, 2, 2]);
    assert.equal(result.totals?.failed, 0);
    assert.deepEqual(Object.keys(result.buckets[0]!).sort(), [...Object.keys(result.totals!), "atMs"].sort());
    assert.deepEqual(Object.keys(result.operations[0]!).sort(), [...Object.keys(result.totals!), "operation"].sort());
  } finally { db.db.close(); }
});

await test("summary diagnostics separate aggregate and issue reads without changing data", async context => {
  const db = database();
  try {
    ingestExternal(db, "stats", await receiveEvents("stats", [event(1)]), T0);
    const expected = readApplicationSummary(db, "stats", T0, {});
    let monotonic = 100;
    const read = db.rows.bind(db);
    context.mock.method(db, "rows", (query: string, ...parameters: SqlValue[]) => {
      monotonic += query.includes("WITH ranges") ? 37 : 7;
      return read(query, ...parameters);
    });
    const result = readApplicationSummaryTimed(db, "stats", T0, {}, () => monotonic);
    assert.deepEqual(result.data, expected);
    assert.deepEqual({ queryMs: result.queryMs, issuesMs: result.issuesMs, readMs: result.readMs }, { queryMs: 37, issuesMs: 7, readMs: 44 });
  } finally { db.db.close(); }
});

await test("an application issue keeps its exact count and onset after its occurrence rows are gone", async () => {
  const db = database();
  try {
    const failure = (index: number): ExternalEvent => ({ ...event(index), operation: "note.save", outcome: "error", error: { code: "db.timeout" } });
    for (let index = 0; index < 3; index += 1) ingestExternal(db, "stats", await receiveEvents("stats", [failure(index)]), T0 - H + index);
    db.run("DELETE FROM observe_occurrences WHERE id IN (SELECT id FROM observe_occurrences ORDER BY observed_at LIMIT 2)");
    const [issue] = listIssues(db, T0).items;
    assert.deepEqual([issue!.occurrences, issue!.retainedOccurrences, issue!.countExact, issue!.firstAtMs, issue!.lastAtMs], [3, 1, true, T0 - H, T0 - H + 2]);
  } finally { db.db.close(); }
});

await test("an exact two-hour window reads one-minute buckets with exact bounds, half-open at both ends", async () => {
  const db = database();
  try {
    const M = 60_000;
    const fromMs = T0 - 3 * H;
    const toMs = fromMs + 2 * H;
    const failing = new Set([30, 31, 32, 33]);
    const minutes = [-1, 0, 1, 2, 29, 30, 31, 32, 33, 34, 119, 120];
    const at = (minute: number) => fromMs + minute * M + (minute === -1 || minute === 120 ? 0 : 17_000);
    const events: ExternalEvent[] = minutes.flatMap(minute => [0, 1].map(copy => ({
      schemaVersion: 1, eventId: `m${minute}-${copy}`, atMs: minute === -1 ? fromMs - 1 : at(minute) + copy, operation: "publish",
      outcome: failing.has(minute) ? "error" : "ok", durationMs: 5, work: failing.has(minute) ? { http_status: 503 } : {}, release: "r", service: "stats"
    })));
    ingestExternal(db, "stats", await receiveEvents("stats", events), T0);
    const summary = readApplicationSummary(db, "stats", T0, { fromMs, toMs });
    assert.deepEqual([summary.fromMs, summary.toMs, summary.stepMs], [fromMs, toMs, M]);
    const expected = [0, 1, 2, 29, 30, 31, 32, 33, 34, 119];
    assert.deepEqual(summary.buckets.map(bucket => bucket.atMs), expected.map(minute => fromMs + minute * M));
    assert.deepEqual(summary.buckets.filter(bucket => bucket.failed > 0).map(bucket => [bucket.atMs, bucket.events, bucket.failed, bucket.status5xx]), [30, 31, 32, 33].map(minute => [fromMs + minute * M, 2, 2, 2]));
    assert.equal(summary.totals?.events, 20);
    assert.equal(summary.totals?.failed, 8);
    for (const [hours, stepMs] of [[1, M], [2, M], [3, 90_000], [6, 180_000]] as const) assert.equal(readApplicationSummary(db, "stats", T0, { fromMs: toMs - hours * H, toMs }).stepMs, stepMs, `${hours} h`);
  } finally { db.db.close(); }
});
