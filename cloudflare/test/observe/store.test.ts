import { describe, it as test } from "node:test";
import assert from "node:assert/strict";
import { DatabaseSync } from "node:sqlite";
import { prepareInvocation, prepareRollout, type MessagePolicy, type ObservedError, type ObservedInvocation, type Preparation } from "../../src/observe/core/model.ts";
import { receiveEvents } from "../../src/observe/ingest/failures.ts";
import { cleanup, DURATION_EDGES, explore, health, objectMethods, ingest, ingestExternal, initializeStore, issueOccurrences, listIssues, listTraces, nextCleanupAt, readIssue, readTrace, recordRollouts, rolloutImpact, setIssueState } from "../../src/observe/core/store.ts";
import type { SqlStatements } from "../../src/core/sql.ts";
import { MAX_ISSUES, MAX_RETAINED_INVOCATIONS, MAX_RETAINED_OCCURRENCES, RETENTION_MS } from "../../src/observe/core/limits.ts";

const M = 60_000;
import { BUNDLE_STACK, D, DO_STACK, H, OBJECT, T0, database, object, synthetic, traceId, worker, wrap } from "./support.ts";

const POLICY: MessagePolicy = { safeNames: new Set() };
const NOW = T0 + 1000;

async function prepare(...invocations: ObservedInvocation[]): Promise<Preparation[]> {
  return Promise.all(invocations.map(invocation => prepareInvocation(invocation, POLICY)));
}

const uncaught: ObservedError = { source: "uncaught", operation: null, name: "TypeError", message: "cause b", stack: DO_STACK };
const propagated: ObservedError = { ...uncaught, stack: null };
const caught: ObservedError = { source: "caught", operation: "ingest.store", name: "AppError", message: "cause a", stack: BUNDLE_STACK };

function counts(db: SqlStatements): { invocations: number; occurrences: number; issues: number } {
  const n = (table: string): number => db.rows<{ n: number }>(`SELECT COUNT(*) AS n FROM ${table}`)[0]!.n;
  return { invocations: n("observe_invocations"), occurrences: n("observe_occurrences"), issues: n("observe_issues") };
}

await describe("store", { concurrency: true }, () => {
  void test("replaying an envelope many times stores one invocation and one occurrence", async () => {
  const db = database();
  const batch = await prepare(worker(1, { status: 500, errors: [caught] }));
  assert.equal(ingest(db, batch, NOW).accepted, 1);
  for (let i = 0; i < 5; i++) assert.deepEqual(ingest(db, batch, NOW + i * H), { accepted: 0, duplicate: 1, conflict: 0, expired: 0, future: 0, rejected: 0, issueCapacity: 0 });
  assert.deepEqual(counts(db), { invocations: 1, occurrences: 1, issues: 1 });
  assert.equal(listIssues(db, NOW + 6 * H).items[0]!.occurrences, 1);
  assert.equal(health(db, NOW + 6 * H).duplicate, 5);
});

void test("the same key with different content is a conflict and leaves the original", async () => {
  const db = database();
  ingest(db, await prepare(worker(1, { cpuMs: 2 })), NOW);
  assert.equal(ingest(db, await prepare(worker(1, { cpuMs: 9 })), NOW).conflict, 1);
  assert.equal(listTraces(db, NOW).items[0]!.cpuMs, 2);
});

void test("health names each conflict's key source and the fields that differ from the stored invocation", async () => {
  const db = database();
  const untraced = { trace: null, kind: "rpc", stage: "object", objectId: OBJECT, label: "Installation.ingest" } as const;
  ingest(db, await prepare(worker(1, { cpuMs: 2 }), worker(2, { ...untraced, wallMs: 40 })), NOW);
  ingest(db, await prepare(worker(1, { cpuMs: 9 }), worker(2, { ...untraced, wallMs: 40, outcome: "exception" }), worker(1, { cpuMs: 2 })), NOW);
  const reasons = health(db, NOW).reasons;
  assert.deepEqual(reasons.filter(reason => reason.counter === "conflict").sort((a, b) => a.reason.localeCompare(b.reason)), [
    { counter: "conflict", reason: "fallback", count: 1, example: "rpc Installation.ingest; differs: outcome" },
    { counter: "conflict", reason: "span", count: 1, example: "fetch GET /api/v1/hosts; differs: cpu_ms" }
  ]);
  assert.deepEqual(reasons.find(reason => reason.counter === "duplicate"), { counter: "duplicate", reason: "span", count: 1, example: "fetch GET /api/v1/hosts" });
  assert.equal(health(db, NOW).conflict, 2);
});

void test("same-millisecond untraced invocations with different wall times produce distinct keys", async () => {
  const db = database();
  const untraced = { trace: null, kind: "rpc", stage: "object", objectId: OBJECT, label: "Installation.knownDeploymentVersions" } as const;
  const result = ingest(db, await prepare(worker(1, { ...untraced, wallMs: 2 }), worker(2, { ...untraced, wallMs: 4 })), NOW);
  assert.equal(result.accepted, 2);
  assert.equal(result.conflict, 0);
});

void test("rejections, expiries, and issue capacity are counted by reason", async () => {
  const db = database();
  ingest(db, [{ ok: false, reason: "invalid_trace" }, { ok: false, reason: "invalid_trace" }, { ok: false, reason: "invalid_label" }, ...await prepare(worker(1, { eventAtMs: NOW - RETENTION_MS - 1 }))], NOW);
  const reasons = health(db, NOW).reasons.map(({ counter, reason, count }) => `${counter}:${reason}:${count}`).sort();
  assert.deepEqual(reasons, ["expired:fetch:1", "rejected:invalid_label:1", "rejected:invalid_trace:2"]);
  assert.equal(health(db, NOW).rejected, 3);
});

void test("health reports the rows each ingest and cleanup wrote against the invocations accepted", async () => {
  const db = database();
  const batch: Preparation[] = [];
  for (let n = 0; n < 20; n++) batch.push(synthetic(n, T0 + n));
  const before = db.rowsWritten();
  ingest(db, batch, T0 + 100);
  const ingested = db.rowsWritten() - before;
  const later = T0 + RETENTION_MS + 1000;
  const beforeCleanup = db.rowsWritten();
  cleanup(db, later);
  const cleaned = db.rowsWritten() - beforeCleanup;
  const writes = health(db, later).writes;
  assert.equal(writes.accepted, 20);
  assert.equal(writes.ingestBatches, 1);
  assert.ok(writes.ingestRows > 0 && writes.ingestRows < ingested, `${writes.ingestRows} of ${ingested}`);
  assert.ok(writes.cleanupRows >= 20 && writes.cleanupRows < cleaned, `${writes.cleanupRows} of ${cleaned}`);
});

void test("opening a store from before reasons keeps its counters as unrecorded", () => {
  const legacy = new DatabaseSync(":memory:");
  legacy.exec("CREATE TABLE observe_health (bucket_at INTEGER PRIMARY KEY, duplicate INTEGER NOT NULL, conflict INTEGER NOT NULL, expired INTEGER NOT NULL, future INTEGER NOT NULL, rejected INTEGER NOT NULL, issue_capacity INTEGER NOT NULL, evicted INTEGER NOT NULL)");
  legacy.exec(`INSERT INTO observe_health VALUES (${NOW - (NOW % H)}, 3, 1, 0, 0, 0, 0, 0)`);
  const db = wrap(legacy);
  initializeStore(db);
  initializeStore(db);
  const reported = health(db, NOW);
  assert.equal(reported.conflict, 1);
  assert.equal(reported.duplicate, 3);
  assert.deepEqual(reported.reasons.map(({ counter, reason, count }) => `${counter}:${reason}:${count}`).sort(), ["conflict:unrecorded:1", "duplicate:unrecorded:3"]);
  assert.equal(db.rows("SELECT name FROM sqlite_master WHERE name = 'observe_health'").length, 0);
});

void test("a write failure mid-batch rolls back every row of the batch", async () => {
  const db = database();
  db.failOnRun = query => query.startsWith("INSERT INTO observe_issues");
  const batch = await prepare(worker(1), worker(2, { errors: [caught] }));
  assert.throws(() => ingest(db, batch, NOW), /injected write failure/u);
  db.failOnRun = null;
  assert.deepEqual(counts(db), { invocations: 0, occurrences: 0, issues: 0 });
  assert.equal(ingest(db, batch, NOW).accepted, 2);
});

void test("nothing older than the retention window is readable, even before cleanup", async () => {
  const db = database();
  ingest(db, await prepare(worker(1, { errors: [caught] }), object(1)), NOW);
  const fingerprint = listIssues(db, NOW).items[0]!.fingerprint;
  const edge = T0 + RETENTION_MS;
  const visible = (at: number) => ({
    traces: listTraces(db, at).items.length,
    trace: readTrace(db, at, traceId(1))?.invocations.length ?? 0,
    issues: listIssues(db, at).items.length,
    occurrences: issueOccurrences(db, at, fingerprint).items.length,
    live: health(db, at).liveInvocations,
    open: health(db, at).openIssues
  });
  assert.deepEqual(visible(edge - 1), { traces: 1, trace: 2, issues: 1, occurrences: 1, live: 2, open: 1 });
  assert.deepEqual(visible(edge), { traces: 0, trace: 1, issues: 0, occurrences: 0, live: 1, open: 0 });
  assert.deepEqual(visible(edge + 1), { traces: 0, trace: 0, issues: 0, occurrences: 0, live: 0, open: 0 });
  assert.equal(setIssueState(db, edge + 1, fingerprint, "resolved"), false);
  assert.equal(health(db, edge + 1).cleanupBacklog, 2);
  assert.equal(health(db, edge + H).cleanupLagMs, H);
});

void test("a replay after expiry cannot resurrect or extend an invocation", async () => {
  const db = database();
  const batch = await prepare(worker(1));
  ingest(db, batch, NOW);
  const later = T0 + RETENTION_MS + H;
  assert.equal(ingest(db, batch, later).expired, 1);
  cleanup(db, later);
  assert.equal(ingest(db, batch, later).expired, 1);
  assert.deepEqual(counts(db), { invocations: 0, occurrences: 0, issues: 0 });
});

void test("future-dated events are rejected, and slightly early ones count from receipt", async () => {
  const db = database();
  const result = ingest(db, await prepare(worker(1, { eventAtMs: NOW + 10 * 60_000 }), worker(2, { eventAtMs: NOW + 60_000 })), NOW);
  assert.equal(result.future, 1);
  assert.equal(result.accepted, 1);
  assert.equal(listTraces(db, NOW + RETENTION_MS - 1).items.length, 1);
  assert.equal(listTraces(db, NOW + RETENTION_MS).items.length, 0);
});

void test("an object's uncaught error seen by its caller counts once, in either arrival order", async () => {
  for (const order of ["caller-first", "object-first"] as const) {
    const db = database();
    const callerSide = worker(1, { status: 500, outcome: "exception", errors: [propagated] });
    const objectSide = object(1, { outcome: "exception", errors: [uncaught] });
    const batches = order === "caller-first" ? [callerSide, objectSide] : [objectSide, callerSide];
    for (const invocation of batches) ingest(db, await prepare(invocation), NOW);
    const together = database();
    ingest(together, await prepare(...batches), NOW);
    assert.equal(together.rows<{ total: number }>("SELECT SUM(occurrence_total) AS total FROM observe_issues")[0]!.total, 1, order);
    assert.deepEqual(listIssues(together, NOW).items.map(item => item.occurrences), [1], order);
    const issues = listIssues(db, NOW).items;
    assert.equal(issues.length, 1, order);
    assert.equal(issues[0]!.occurrences, 1, order);
    assert.equal(db.rows<{ total: number }>("SELECT SUM(occurrence_total) AS total FROM observe_issues")[0]!.total, 1, order);
    assert.equal(issues[0]!.frame, "failB (src/index.ts:15)", order);
    const trace = readTrace(db, NOW, traceId(1))!;
    assert.equal(trace.occurrences.length, 1, order);
    assert.equal(trace.rootPresent, true, order);
  }
});

void test("a resolved issue reopens on a new occurrence after resolution, not on a replay or a late one", async () => {
  const db = database();
  const first = await prepare(worker(1, { errors: [caught] }));
  ingest(db, first, NOW);
  const fingerprint = listIssues(db, NOW).items[0]!.fingerprint;
  assert.equal(setIssueState(db, NOW + H, fingerprint, "resolved"), true);
  ingest(db, first, NOW + 2 * H);
  ingest(db, await prepare(worker(2, { eventAtMs: NOW + H - 1, errors: [caught] })), NOW + 2 * H);
  assert.equal(listIssues(db, NOW + 2 * H).items[0]!.state, "resolved");
  ingest(db, await prepare(worker(3, { eventAtMs: NOW + 2 * H, errors: [caught] })), NOW + 2 * H);
  const issue = listIssues(db, NOW + 2 * H).items[0]!;
  assert.equal(issue.state, "open");
  assert.equal(issue.occurrences, 3);
  assert.equal(listIssues(db, NOW + 2 * H, { state: "resolved" }).items.length, 0);
});

void test("issue counts and first seen cover the issue's life, and retained occurrences are reported beside them", async () => {
  const db = database();
  ingest(db, await prepare(worker(1, { errors: [caught] })), NOW);
  ingest(db, await prepare(worker(2, { eventAtMs: T0 + 3 * D, errors: [caught] })), T0 + 3 * D);
  const at = T0 + RETENTION_MS + H;
  const issue = listIssues(db, at).items[0]!;
  assert.equal(issue.occurrences, 2);
  assert.equal(issue.retainedOccurrences, 1);
  assert.equal(issue.countExact, true);
  assert.equal(issue.firstAtMs, T0);
  assert.equal(issue.lastAtMs, T0 + 3 * D);
});

void test("an issue past the occurrence cap keeps its exact count and onset while the oldest occurrences are evicted", async () => {
  const db = database();
  const quiet = { ...uncaught, stack: "    at quiet (index.js:1:1)" };
  for (let n = 0; n < 10; n += 1) ingest(db, await prepare(worker(1_000_000 + n, { eventAtMs: NOW, errors: [quiet] })), NOW);
  const batches = Math.ceil((MAX_RETAINED_OCCURRENCES + 1500) / 500);
  for (let batch = 0; batch < batches; batch += 1) {
    ingest(db, await prepare(...Array.from({ length: 500 }, (_, n) => worker(batch * 500 + n, { eventAtMs: NOW + batch * 1000, errors: [caught] }))), NOW + batch * 1000);
  }
  const lastAt = NOW + (batches - 1) * 1000;
  for (let evicted = 1; evicted > 0;) evicted = cleanup(db, lastAt).evicted;
  assert.equal(db.rows<{ n: number }>("SELECT COUNT(*) AS n FROM observe_occurrences")[0]!.n, MAX_RETAINED_OCCURRENCES);
  const quieter = listIssues(db, lastAt).items.find(item => item.name === quiet.name && item.occurrences !== batches * 500)!;
  assert.deepEqual([quieter.occurrences, quieter.retainedOccurrences, quieter.countExact, quieter.firstAtMs], [10, 0, true, NOW]);
  ingest(db, await prepare(worker(1_000_010, { eventAtMs: lastAt, errors: [quiet] })), lastAt);
  const recurred = readIssue(db, lastAt, quieter.fingerprint)!;
  assert.deepEqual([recurred.occurrences, recurred.retainedOccurrences, recurred.countExact, recurred.firstAtMs, recurred.lastAtMs], [11, 1, true, NOW, lastAt]);
  const issue = listIssues(db, lastAt).items.find(item => item.fingerprint !== quieter.fingerprint)!;
  assert.equal(issue.occurrences, batches * 500);
  assert.equal(issue.retainedOccurrences, MAX_RETAINED_OCCURRENCES);
  assert.equal(issue.countExact, true);
  assert.equal(issue.firstAtMs, NOW);
  assert.equal(issue.lastAtMs, lastAt);
  assert.equal(readIssue(db, lastAt, issue.fingerprint)!.occurrences, batches * 500);
});

void test("an issue idles out by its last occurrence, not by its surviving rows", async () => {
  const db = database();
  ingest(db, await prepare(worker(1, { eventAtMs: T0, errors: [caught] })), T0);
  db.run("DELETE FROM observe_occurrences");
  assert.equal(listIssues(db, T0 + RETENTION_MS - 1).items.length, 1);
  assert.equal(setIssueState(db, T0 + RETENTION_MS - 1, listIssues(db, T0 + 1).items[0]!.fingerprint, "resolved"), true);
  cleanup(db, T0 + RETENTION_MS - 1);
  assert.equal(counts(db).issues, 1);
  cleanup(db, T0 + RETENTION_MS);
  assert.equal(counts(db).issues, 0);
});

void test("occurrences stored while the issue table is full are not lost from the count of an issue that gets a row later", async () => {
  const db = database();
  const distinct = (n: number): ObservedError => ({ ...caught, stack: `    at fn${n} (index.js:1:1)` });
  ingest(db, await prepare(...Array.from({ length: MAX_ISSUES }, (_, n) => worker(n, { eventAtMs: NOW, errors: [distinct(n)] }))), NOW);
  const late = distinct(MAX_ISSUES);
  const full = ingest(db, await prepare(...[1, 2, 3].map(n => worker(MAX_ISSUES + n, { eventAtMs: NOW + n, errors: [late] }))), NOW + 3);
  assert.equal(full.issueCapacity, 3);
  db.run("DELETE FROM observe_issues WHERE fingerprint IN (SELECT fingerprint FROM observe_issues LIMIT 1)");
  ingest(db, await prepare(worker(MAX_ISSUES + 4, { eventAtMs: NOW + 4, errors: [late] })), NOW + 4);
  const issue = listIssues(db, NOW + 4, { limit: 1, state: "open" }).items.find(item => item.lastAtMs === NOW + 4)!;
  assert.deepEqual([issue.occurrences, issue.retainedOccurrences, issue.countExact, issue.firstAtMs], [4, 4, false, NOW + 1]);
});

void test("a flood of one issue in one batch writes its counters once", async () => {
  const db = database();
  ingest(db, await prepare(worker(0, { eventAtMs: NOW, errors: [caught] })), NOW);
  const issueWrites: string[] = [];
  db.failOnRun = query => { if (query.includes("observe_issues")) issueWrites.push(query); return false; };
  ingest(db, await prepare(...Array.from({ length: 500 }, (_, n) => worker(n + 1, { eventAtMs: NOW + 1, errors: [caught] }))), NOW + 1);
  db.failOnRun = null;
  assert.equal(issueWrites.length, 1);
  const issue = listIssues(db, NOW + 1).items[0]!;
  assert.deepEqual([issue.occurrences, issue.retainedOccurrences, issue.countExact], [501, 501, true]);
});

void test("an issue that predates its counters takes them from retained occurrences and stays marked inexact", async () => {
  const db = database();
  for (let n = 1; n <= 3; n += 1) ingest(db, await prepare(worker(n, { eventAtMs: NOW + n * 1000, errors: [caught] })), NOW + n * 1000);
  for (const column of ["occurrence_total", "first_seen_at", "last_seen_at", "counts_exact"]) db.run(`ALTER TABLE observe_issues DROP COLUMN ${column}`);
  initializeStore(db);
  const upgraded = listIssues(db, NOW + 10_000).items[0]!;
  assert.deepEqual([upgraded.occurrences, upgraded.retainedOccurrences, upgraded.countExact, upgraded.firstAtMs, upgraded.lastAtMs], [3, 3, false, NOW + 1000, NOW + 3000]);
  ingest(db, await prepare(worker(4, { eventAtMs: NOW + 4000, errors: [caught] })), NOW + 4000);
  const after = listIssues(db, NOW + 10_000).items[0]!;
  assert.deepEqual([after.occurrences, after.retainedOccurrences, after.countExact, after.firstAtMs, after.lastAtMs], [4, 4, false, NOW + 1000, NOW + 4000]);

  const copied = database();
  for (let n = 1; n <= 2; n += 1) ingest(copied, await prepare(worker(n, { eventAtMs: NOW + n * 1000, errors: [caught] })), NOW + n * 1000);
  copied.run("UPDATE observe_issues SET occurrence_total = NULL, first_seen_at = NULL, last_seen_at = NULL, counts_exact = 0");
  const bare = listIssues(copied, NOW + 10_000).items[0]!;
  assert.deepEqual([bare.occurrences, bare.countExact, bare.firstAtMs, bare.lastAtMs], [2, false, NOW + 1000, NOW + 2000]);
  ingest(copied, await prepare(worker(3, { eventAtMs: NOW + 3000, errors: [caught] })), NOW + 3000);
  const counted = listIssues(copied, NOW + 10_000).items[0]!;
  assert.deepEqual([counted.occurrences, counted.countExact, counted.firstAtMs, counted.lastAtMs], [3, false, NOW + 1000, NOW + 3000]);
});

void test("trace pages are deterministic across equal timestamps, and bad cursors fail", async () => {
  const db = database();
  ingest(db, await prepare(...Array.from({ length: 7 }, (_, n) => worker(n))), NOW);
  const seen: string[] = [];
  let cursor: string | undefined;
  do {
    const page = listTraces(db, NOW, cursor === undefined ? { limit: 3 } : { limit: 3, cursor });
    seen.push(...page.items.map(item => item.key));
    cursor = page.next ?? undefined;
  } while (cursor !== undefined);
  assert.equal(seen.length, 7);
  assert.equal(new Set(seen).size, 7);
  assert.throws(() => listTraces(db, NOW, { cursor: "1' OR 1=1" }), RangeError);
  assert.throws(() => listTraces(db, NOW, { limit: 0 }), RangeError);
  assert.throws(() => readTrace(db, NOW, "not-a-trace"), RangeError);
});

void test("trace filters select failed roots and summarize their object stages", async () => {
  const db = database();
  ingest(db, await prepare(worker(1), object(1, { cpuMs: 7 }), object(1, { cpuMs: 5, trace: { traceId: traceId(1), spanId: "00000000000000aa" } }), worker(2, { status: 503 })), NOW);
  const failed = listTraces(db, NOW, { failed: true }).items;
  assert.deepEqual(failed.map(trace => trace.traceId), [traceId(2)]);
  const ok = listTraces(db, NOW, { failed: false }).items[0]!;
  assert.equal(ok.objectInvocations, 2);
  assert.equal(ok.objectCpuMs, 12);
});

void test("a trace lists its root first, then object stages in time order", async () => {
  const db = database();
  ingest(db, await prepare(object(1, { eventAtMs: T0 + 5, trace: { traceId: traceId(1), spanId: "00000000000000b2" } }), object(1, { eventAtMs: T0 }), worker(1, { eventAtMs: T0 + 3 })), NOW);
  const trace = readTrace(db, NOW, traceId(1))!;
  assert.deepEqual(trace.invocations.map(invocation => [invocation.stage, invocation.atMs]), [["worker", T0 + 3], ["object", T0], ["object", T0 + 5]]);
});

void test("a trace whose root never arrived is marked incomplete", async () => {
  const db = database();
  ingest(db, await prepare(object(1)), NOW);
  assert.equal(readTrace(db, NOW, traceId(1))!.rootPresent, false);
  assert.equal(readTrace(db, NOW, traceId(9)), null);
});

void test("new issue groups beyond the cap are counted, and their occurrences stay on traces", async () => {
  const db = database();
  const errors = Array.from({ length: MAX_ISSUES + 1 }, (_, n): ObservedInvocation =>
    worker(n, { errors: [{ ...caught, stack: `    at fn${n} (index.js:1:1)` }] }));
  const result = ingest(db, await prepare(...errors), NOW);
  assert.equal(result.issueCapacity, 1);
  assert.equal(counts(db).issues, MAX_ISSUES);
  assert.equal(readTrace(db, NOW, traceId(MAX_ISSUES))!.occurrences.length, 1);
});

void test("over capacity, cleanup evicts the oldest successful invocations first and reports it", () => {
  const db = database();
  const batch: Preparation[] = [];
  for (let n = 0; n < MAX_RETAINED_INVOCATIONS + 10; n++) batch.push(synthetic(n, T0 + n, n < 5));
  ingest(db, batch, T0 + MAX_RETAINED_INVOCATIONS + 10);
  const cleaned = cleanup(db, T0 + MAX_RETAINED_INVOCATIONS + 10);
  assert.equal(cleaned.evicted, 10);
  assert.equal(counts(db).invocations, MAX_RETAINED_INVOCATIONS);
  assert.equal(db.rows<{ n: number }>("SELECT COUNT(*) AS n FROM observe_invocations WHERE failed = 1")[0]!.n, 5);
  assert.equal(health(db, T0 + MAX_RETAINED_INVOCATIONS + 10).evicted, 10);
});

void test("fourteen days at the measured volume reach a flat steady state", () => {
  const db = database();
  const perHour = Math.ceil(10_000 / 24);
  let n = 0;
  let alarmAt: number | null = null;
  const live: number[] = [];
  const pages: number[] = [];
  for (let hour = 0; hour < 14 * 24; hour++) {
    const start = T0 + hour * H;
    const batch: Preparation[] = [];
    for (let i = 0; i < perHour; i++) batch.push(synthetic(n++, start + Math.floor((i * H) / perHour), i % 50 === 0));
    ingest(db, batch, start + H - 1);
    const now = start + H;
    if (alarmAt === null || alarmAt <= now) {
      let cleaned = cleanup(db, now);
      while (cleaned.more) cleaned = cleanup(db, now);
      alarmAt = nextCleanupAt(db, now, cleaned);
    }
    if (hour % 24 === 23) {
      live.push(health(db, now).liveInvocations);
      pages.push(db.rows<{ page_count: number }>("PRAGMA page_count")[0]!.page_count);
    }
  }
  const steady = live.slice(7);
  assert.ok(steady.every(value => Math.abs(value - perHour * 24 * 7) <= perHour * 2), `live counts ${steady.join(",")}`);
  assert.ok(pages.at(-1)! <= pages[7]! * 1.05, `page counts ${pages.join(",")}`);
  const final = health(db, T0 + 14 * D);
  assert.ok(final.cleanupLagMs <= H, `cleanup lag ${final.cleanupLagMs}`);
});

const V1 = "v1-3172128e";
const V2 = "v2-2221f9c2";
const errorB: ObservedError = { ...caught, operation: "deployments.poll", stack: "    at pollB (index.js:9:1)" };
const errorC: ObservedError = { ...caught, operation: "collector.record", stack: "    at recordC (index.js:7:1)" };

async function rollout(id: string, atMs: number, shares: { version: string; percent: number }[]) {
  return prepareRollout({ id, atMs, source: "api", message: null, shares });
}

void test("rollouts are idempotent by id, and conflicting, malformed, or expired ones are counted", async () => {
  const db = database();
  const first = await rollout("r1", T0, [{ version: V1, percent: 100 }]);
  assert.deepEqual(recordRollouts(db, [first, first], [{ version: V1, label: "v1.0", message: null }], NOW), { accepted: 1, duplicate: 1, conflict: 0, expired: 0, rejected: 0 });
  const changed = await rollout("r1", T0, [{ version: V2, percent: 100 }]);
  const malformed = await rollout("r2", T0, [{ version: V1, percent: 60 }, { version: V2, percent: 20 }]);
  const old = await rollout("r3", T0 - 31 * D, [{ version: V1, percent: 100 }]);
  assert.deepEqual(recordRollouts(db, [changed, malformed, old], [], NOW), { accepted: 0, duplicate: 0, conflict: 1, expired: 1, rejected: 1 });
});

void test("a rollout's impact separates new issue groups, carried-over issues, and regressions by version", async () => {
  const db = database();
  const R2 = T0 + 2 * D;
  recordRollouts(db, [await rollout("r1", T0 - D, [{ version: V1, percent: 100 }]), await rollout("r2", R2, [{ version: V2, percent: 100 }])], [{ version: V2, label: "v2.0", message: null }], R2);
  ingest(db, await prepare(
    worker(1, { version: V1, eventAtMs: T0 + D, errors: [caught] }),
    worker(2, { version: V1, eventAtMs: T0 + D + 1, errors: [errorC] })
  ), T0 + D + 2);
  const fingerprintC = listIssues(db, T0 + D + 2).items.find(issue => issue.operation === "collector.record")!.fingerprint;
  setIssueState(db, T0 + D + H, fingerprintC, "resolved");
  ingest(db, await prepare(
    worker(3, { version: V2, eventAtMs: R2 + H, errors: [caught] }),
    worker(4, { version: V2, eventAtMs: R2 + H + 1, status: 500, errors: [errorB] }),
    worker(5, { version: V2, eventAtMs: R2 + H + 2, errors: [errorC] }),
    worker(6, { version: V2, eventAtMs: R2 + H + 3 })
  ), R2 + 2 * H);
  const impact = rolloutImpact(db, R2 + 2 * H, "r2")!;
  assert.equal(impact.state, "measured");
  assert.deepEqual(impact.introduced, [V2]);
  assert.equal(impact.previousRolloutId, "r1");
  assert.deepEqual(impact.newIssues.map(issue => issue.operation), ["deployments.poll"]);
  assert.deepEqual(impact.regressions.map(issue => issue.operation), ["collector.record"]);
  assert.deepEqual(impact.versions, [
    { version: V1, label: null, introduced: false, requests: 2, failed: 2 },
    { version: V2, label: "v2.0", introduced: true, requests: 4, failed: 3 }
  ]);
  assert.equal(impact.baselineMs, D);
  const introducedB = listIssues(db, R2 + 2 * H, { introducedIn: V2 }).items;
  assert.deepEqual(introducedB.map(issue => [issue.operation, issue.firstVersion, issue.firstVersionLabel]), [["deployments.poll", V2, "v2.0"]]);
});

void test("a rollout's impact compares CPU and wall time per route and stage across its versions", async () => {
  const db = database();
  const R2 = T0 + 2 * D;
  recordRollouts(db, [await rollout("r1", T0 - D, [{ version: V1, percent: 100 }]), await rollout("r2", R2, [{ version: V2, percent: 100 }])], [], R2);
  const before = [0, 0, 1, 1, 1, 0, 1, 2, 0, 1];
  const after = [1, 1, 1, 2, 1, 1, 0, 1, 1, 2];
  ingest(db, await prepare(
    ...before.map((cpuMs, n) => worker(n, { version: V1, label: "POST /ingest/v1/batches", cpuMs, wallMs: 40 + n, eventAtMs: T0 + D + n })),
    ...after.map((cpuMs, n) => worker(100 + n, { version: V2, label: "POST /ingest/v1/batches", cpuMs, wallMs: 30 + n, eventAtMs: R2 + H + n })),
    object(200, { version: V2, cpuMs: 14, wallMs: 50, eventAtMs: R2 + H })
  ), R2 + 2 * H);
  const routes = rolloutImpact(db, R2 + 2 * H, "r2")!.routes;
  const ingestRoute = routes.find(route => route.stage === "worker" && route.label === "POST /ingest/v1/batches")!;
  const [v1, v2] = ingestRoute.versions;
  assert.equal(v1!.version, V1);
  assert.equal(v1!.requests, 10);
  assert.equal(v1!.cpuMeanMs, 0.7);
  assert.ok(Math.abs(v1!.cpuStdErrMs! - Math.sqrt(0.4556 / 10)) < 1e-3, `${v1!.cpuStdErrMs}`);
  assert.deepEqual([v1!.p50CpuMs, v1!.p95CpuMs, v1!.p50WallMs, v1!.p95WallMs], [1, 2, 44, 49]);
  assert.equal(v2!.version, V2);
  assert.equal(v2!.cpuMeanMs, 1.1);
  assert.deepEqual([v2!.p50WallMs, v2!.p95WallMs], [34, 39]);
  const objectRoute = routes.find(route => route.stage === "object" && route.label === "Installation.ingest")!;
  assert.deepEqual(objectRoute.versions.map(version => [version.version, version.requests, version.cpuMeanMs, version.cpuStdErrMs]), [[V1, 0, null, null], [V2, 1, 14, null]]);
});

void test("a split rollout introduces only its new version, so errors also seen on the old one are not new", async () => {
  const db = database();
  recordRollouts(db, [await rollout("r1", T0, [{ version: V1, percent: 100 }]), await rollout("r2", T0 + D, [{ version: V1, percent: 50 }, { version: V2, percent: 50 }])], [], T0 + D);
  ingest(db, await prepare(
    worker(1, { version: V1, eventAtMs: T0 + D + H, errors: [errorB] }),
    worker(2, { version: V2, eventAtMs: T0 + D + H, errors: [errorC] }),
    worker(3, { version: V1, eventAtMs: T0 + D + H, errors: [caught] }),
    worker(4, { version: V2, eventAtMs: T0 + D + H, errors: [caught] })
  ), T0 + D + 2 * H);
  const impact = rolloutImpact(db, T0 + D + 2 * H, "r2")!;
  assert.deepEqual(impact.introduced, [V2]);
  assert.deepEqual(impact.newIssues.map(issue => issue.operation), ["collector.record"]);
});

void test("a rollout older than the observation window reports expired instead of guessing", async () => {
  const db = database();
  recordRollouts(db, [await rollout("r1", T0, [{ version: V2, percent: 100 }])], [], T0);
  ingest(db, await prepare(worker(1, { version: V2, eventAtMs: T0 + H, errors: [errorB] })), T0 + H);
  const impact = rolloutImpact(db, T0 + RETENTION_MS + H, "r1")!;
  assert.equal(impact.state, "expired");
  assert.deepEqual(impact.newIssues, []);
  assert.equal(rolloutImpact(db, NOW, "missing"), null);
});

void test("cleanup keeps 30 days of rollouts plus the newest older one as the baseline", async () => {
  const db = database();
  const now = T0 + 40 * D;
  recordRollouts(db, [], [{ version: "v0", label: "gone", message: null }, { version: V2, label: "kept", message: null }], T0 + D);
  recordRollouts(db, [await rollout("old-a", T0 + 1 * D, [{ version: V1, percent: 100 }]), await rollout("old-b", T0 + 5 * D, [{ version: V1, percent: 100 }]), await rollout("recent", T0 + 20 * D, [{ version: V2, percent: 100 }])], [], T0 + 20 * D);
  cleanup(db, now);
  assert.deepEqual(db.rows<{ id: string }>("SELECT id FROM observe_rollouts ORDER BY at_ms").map(row => row.id), ["old-b", "recent"]);
  assert.equal(db.rows<{ n: number }>("SELECT COUNT(*) AS n FROM observe_rollout_shares WHERE rollout_id = 'old-a'")[0]!.n, 0);
  assert.deepEqual(db.rows<{ version: string }>("SELECT version FROM observe_version_labels").map(row => row.version), [V2]);
});

void test("opening a store from before rollouts adds the resolution column and keeps its issues", () => {
  const legacy = new DatabaseSync(":memory:");
  legacy.exec("CREATE TABLE observe_issues (fingerprint TEXT PRIMARY KEY, name TEXT NOT NULL, operation TEXT, frame TEXT, state TEXT NOT NULL CHECK (state IN ('open', 'resolved')), state_at INTEGER NOT NULL) WITHOUT ROWID");
  legacy.exec("INSERT INTO observe_issues VALUES ('f', 'Error', NULL, NULL, 'open', 1)");
  const db = wrap(legacy);
  initializeStore(db);
  initializeStore(db);
  assert.ok(db.rows<{ name: string }>("PRAGMA table_info(observe_issues)").some(column => column.name === "resolved_at"));
  assert.equal(db.rows<{ n: number }>("SELECT COUNT(*) AS n FROM observe_issues")[0]!.n, 1);
});

void test("opening a store from before application occurrences rebuilds the table and keeps every row, id and index", async () => {
  const legacy = new DatabaseSync(":memory:");
  legacy.exec(`CREATE TABLE observe_occurrences (
    id INTEGER PRIMARY KEY, invocation_key TEXT NOT NULL, ordinal INTEGER NOT NULL, fingerprint TEXT NOT NULL, observed_at INTEGER NOT NULL, trace_id TEXT, version TEXT,
    has_stack INTEGER NOT NULL CHECK (has_stack IN (0, 1)), propagated INTEGER NOT NULL CHECK (propagated IN (0, 1)), source TEXT NOT NULL CHECK (source IN ('uncaught', 'caught')),
    operation TEXT, name TEXT NOT NULL, message TEXT, frames TEXT NOT NULL, UNIQUE (invocation_key, ordinal))`);
  legacy.exec("CREATE INDEX observe_occurrences_issue ON observe_occurrences (fingerprint, observed_at)");
  legacy.exec("CREATE INDEX observe_occurrences_time ON observe_occurrences (observed_at)");
  legacy.exec("CREATE INDEX observe_occurrences_trace ON observe_occurrences (trace_id) WHERE trace_id IS NOT NULL");
  legacy.exec("CREATE TABLE observe_issues (fingerprint TEXT PRIMARY KEY, name TEXT NOT NULL, operation TEXT, frame TEXT, state TEXT NOT NULL CHECK (state IN ('open', 'resolved')), state_at INTEGER NOT NULL, resolved_at INTEGER) WITHOUT ROWID");
  const fingerprint = "a".repeat(64);
  legacy.exec(`INSERT INTO observe_issues VALUES ('${fingerprint}', 'TypeError', NULL, 'failB (src/index.ts:15)', 'open', ${T0}, NULL)`);
  legacy.exec(`INSERT INTO observe_occurrences VALUES (7, 'k1', 0, '${fingerprint}', ${T0}, '${traceId(1)}', 'v1', 1, 0, 'uncaught', NULL, 'TypeError', 'cause b', 'failB\tsrc/index.ts\t15\t13')`);
  legacy.exec(`INSERT INTO observe_occurrences VALUES (12, 'k2', 1, '${fingerprint}', ${T0 + 1}, NULL, NULL, 0, 1, 'caught', 'ingest.store', 'TypeError', NULL, '')`);
  const db = wrap(legacy);
  const before = db.rows("SELECT * FROM observe_occurrences ORDER BY id");
  initializeStore(db);
  initializeStore(db);
  assert.deepEqual(db.rows("SELECT * FROM observe_occurrences ORDER BY id"), before);
  assert.deepEqual(db.rows<{ name: string }>("SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'observe_occurrences' ORDER BY name").map(row => row.name), [
    "observe_occurrences_issue", "observe_occurrences_time", "observe_occurrences_trace", "sqlite_autoindex_observe_occurrences_1"
  ]);
  assert.equal(db.rows("SELECT name FROM sqlite_master WHERE name = 'observe_occurrences_next'").length, 0);
  assert.equal(listIssues(db, T0 + 2).items[0]?.occurrences, 1);
  const [received] = await receiveEvents("tansu", [{
    schemaVersion: 1, eventId: "after-upgrade", atMs: T0, operation: "note.save", outcome: "error", durationMs: 1, work: {}, release: "r1", service: "tansu", error: { code: "db.timeout" }
  }]);
  assert.ok(ingestExternal(db, "tansu", [received!], T0 + 2).ok);
  assert.deepEqual(db.rows<{ id: number; source: string }>("SELECT id, source FROM observe_occurrences ORDER BY id").map(row => ({ ...row })), [{ id: 7, source: "uncaught" }, { id: 12, source: "caught" }, { id: 13, source: "application" }]);
});

void test("an issue a rollout introduced stays new in it when it also appears on a later version", async () => {
  const db = database();
  const V3 = "v3-7f3a4b5c";
  recordRollouts(db, [await rollout("r1", T0, [{ version: V1, percent: 100 }]), await rollout("r2", T0 + D, [{ version: V2, percent: 100 }]), await rollout("r3", T0 + 2 * D, [{ version: V3, percent: 100 }])], [], T0 + 2 * D);
  ingest(db, await prepare(worker(1, { version: V1, eventAtMs: T0 + H }), worker(2, { version: V2, eventAtMs: T0 + D + H, errors: [errorB] }), worker(3, { version: V3, eventAtMs: T0 + 2 * D + H, errors: [errorB] })), T0 + 2 * D + 2 * H);
  assert.deepEqual(rolloutImpact(db, T0 + 2 * D + 2 * H, "r2")!.newIssues.map(issue => issue.operation), ["deployments.poll"]);
  assert.deepEqual(rolloutImpact(db, T0 + 2 * D + 2 * H, "r3")!.newIssues, []);
});

void test("exploring a window ranks routes by trace CPU with wall-time percentiles and a heatmap", async () => {
  const db = database();
  const batch: ObservedInvocation[] = [];
  for (let n = 0; n < 20; n++) {
    batch.push(worker(n, { label: "GET /api/v1/hosts/:host/history", eventAtMs: T0 + n * M, wallMs: (n + 1) * 10, cpuMs: 1 }));
    batch.push(object(n, { eventAtMs: T0 + n * M + 1, cpuMs: n === 19 ? 400 : 20 }));
  }
  for (let n = 20; n < 23; n++) batch.push(worker(n, { label: "GET /api/v1/hosts", eventAtMs: T0 + n * M, wallMs: 30, cpuMs: 2, status: n === 22 ? 500 : 200 }));
  ingest(db, await prepare(...batch), T0 + H);
  const result = explore(db, T0 + H, { fromMs: T0, toMs: T0 + H, route: "GET /api/v1/hosts/:host/history" });
  assert.deepEqual(result.routes.map(route => [route.label, route.requests, route.failed, route.cpuMs]), [["GET /api/v1/hosts/:host/history", 20, 0, 20 * 1 + 19 * 20 + 400], ["GET /api/v1/hosts", 3, 1, 6]]);
  const history = result.routes[0]!;
  assert.deepEqual([history.p50WallMs, history.p95WallMs, history.p99WallMs, history.p50CpuMs, history.p95CpuMs], [100, 190, 200, 21, 21]);
  assert.equal(result.route, "GET /api/v1/hosts/:host/history");
  assert.equal(result.heatmap.cells.flat().reduce((sum, value) => sum + value, 0), 20);
  assert.equal(result.heatmap.cells[0]![DURATION_EDGES.indexOf(20)], 1);
  assert.equal(result.heatmap.p95WallMs.filter(value => value !== null).length, 0);
  assert.equal(explore(db, T0 + H, { route: "unknown route" }).route, null);
  assert.throws(() => explore(db, T0 + H, { fromMs: T0 + H, toMs: T0 }), RangeError);
});

void test("object methods total Durable Object wall time per method in a window for duration cost", async () => {
  const db = database();
  const batch: ObservedInvocation[] = [];
  for (let n = 0; n < 4; n++) batch.push(object(n, { label: "Installation.ingest", eventAtMs: T0 + n * M, wallMs: 10 * (n + 1), cpuMs: 2 }));
  batch.push(object(4, { label: "Installation GET /hosts/:host/history", eventAtMs: T0 + 5 * M, wallMs: 300, cpuMs: 90, outcome: "exception" }));
  batch.push(object(5, { label: "Installation.ingest", eventAtMs: T0 + 2 * H, wallMs: 1000, cpuMs: 1 }));
  ingest(db, await prepare(...batch), T0 + 3 * H);
  const result = objectMethods(db, T0 + 3 * H, { fromMs: T0, toMs: T0 + H });
  assert.deepEqual([result.fromMs, result.toMs], [T0, T0 + H]);
  assert.deepEqual(result.methods.map(method => [method.label, method.requests, method.failed, method.wallMs, method.cpuMs]), [
    ["Installation GET /hosts/:host/history", 1, 1, 300, 90],
    ["Installation.ingest", 4, 0, 100, 8]
  ]);
  assert.deepEqual([result.methods[1]!.p50WallMs, result.methods[1]!.p95WallMs], [20, 40]);
});

void test("the slowest calls in a duration band page deterministically", async () => {
  const db = database();
  ingest(db, await prepare(...Array.from({ length: 9 }, (_, n) => worker(n, { eventAtMs: T0 + n, wallMs: n % 3 === 0 ? 500 : 50 + n }))), T0 + H);
  const seen: number[] = [];
  let cursor: string | undefined;
  do {
    const page = listTraces(db, T0 + H, { order: "slowest", minWallMs: 51, limit: 2, ...(cursor === undefined ? {} : { cursor }) });
    seen.push(...page.items.map(item => item.wallMs));
    cursor = page.next ?? undefined;
  } while (cursor !== undefined);
  assert.deepEqual(seen, [500, 500, 500, 58, 57, 55, 54, 52, 51]);
  assert.equal(listTraces(db, T0 + H, { fromMs: T0 + 4, toMs: T0 + 6 }).items.length, 3);
});

void test("one issue reads back in any state, and not once its occurrences have expired", async () => {
  const db = database();
  ingest(db, await prepare(worker(1, { errors: [caught] })), NOW);
  const fingerprint = listIssues(db, NOW).items[0]!.fingerprint;
  setIssueState(db, NOW + 1, fingerprint, "resolved");
  assert.equal(readIssue(db, NOW + 1, fingerprint)?.state, "resolved");
  assert.equal(readIssue(db, NOW + 1, "f".repeat(64)), null);
  assert.equal(readIssue(db, T0 + RETENTION_MS, fingerprint), null);
});

void test("a request the client abandoned after a successful response is not a failure", async () => {
  const db = database();
  ingest(db, await prepare(
    worker(1, { outcome: "canceled", status: 200 }),
    worker(2, { outcome: "responseStreamDisconnected", status: 204 }),
    worker(3, { outcome: "canceled", status: null }),
    worker(4, { outcome: "canceled", status: 503 }),
    worker(5, { outcome: "exceededCpu", status: 200 })
  ), NOW);
  const failed = listTraces(db, NOW, { failed: true }).items.map(trace => trace.traceId ?? "").sort((a, b) => a.localeCompare(b));
  assert.deepEqual(failed, [traceId(3), traceId(4), traceId(5)].sort((a, b) => a.localeCompare(b)));
  assert.equal(explore(db, NOW, { fromMs: T0 - H, toMs: NOW }).routes[0]!.failed, 3);
});
});

