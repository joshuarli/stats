import assert from "node:assert/strict";
import test from "node:test";
import { RETENTION_MS } from "../../src/observe/core/limits.ts";
import { initializeMaintenance } from "../../src/core/export/maintenance.ts";
import { beginImport, exportManifest, exportPage, finishImport, importRows, setFence, type SnapshotPolicy } from "../../src/core/export/snapshot.ts";
import { nodeSqlScopes } from "../../src/node/sql.ts";
import { APPLICATION_SUMMARY_TABLE, FRAME_DIGEST_TABLE } from "../../src/observe/application/schema.ts";
import { REMOVED_THROUGH } from "../../src/observe/application/retention.ts";
import { cleanup, eventWindow, ingestExternal, initializeStore, readFrameDigests, readIntervalFrames, type ExternalOperationsWindow, type ExternalOperationTotals } from "../../src/observe/core/store.ts";
import { FRAME_EVENT_EVIDENCE, OPERATIONS_SQL, rollupIntervals, rollupWindow, summarizeExternalOperations } from "../../src/observe/application/telemetry.ts";
import { receiveEvents } from "../../src/observe/ingest/failures.ts";
import { evaluateFrameSide, frameCoverageSummary, type FrameEventEvidenceItem } from "./frames-b55d8838.ts";
import type { ExternalEvent, ExternalFilter, FrameSeries, IntervalFrame, IntervalFrameRecord } from "../../src/observe/ingest/model.ts";
import { database, T0, type TestDatabase } from "./support.ts";

const APPLICATION_SNAPSHOT_POLICY = { derivedTables: new Set<string>([APPLICATION_SUMMARY_TABLE, FRAME_DIGEST_TABLE]) };

const SERVICE = "digest";
const MINUTE = 60_000;
const SECOND = 1_000;
const NOW = T0 + 3 * 3_600_000;
const OPERATIONS = ["registry.request", "stuff.native.runtime", "registry.publish"];
const OUTCOMES = ["ok", "ok", "ok", "error", "timeout"];

function random(seed: number): () => number {
  let state = seed >>> 0;
  return () => {
    state = (Math.imul(state, 1_664_525) + 1_013_904_223) >>> 0;
    return state / 2 ** 32;
  };
}

function seriesOf(next: () => number, length: number): FrameSeries[] {
  return Array.from({ length }, (): FrameSeries => {
    const count = 1 + Math.floor(next() * 40);
    const duration = Math.floor(next() * 90);
    return {
      release: next() < 0.5 ? "r1" : "r2", operation: OPERATIONS[Math.floor(next() * OPERATIONS.length)]!, outcome: OUTCOMES[Math.floor(next() * OUTCOMES.length)]!,
      count, kept: 1, durationMsSum: count * duration, durationMsMax: duration + Math.floor(next() * 500), buckets: [[Math.min(duration, 100), count]], work: { requests: [count, count * 3] }
    };
  });
}

interface Lifetime {
  readonly id: string;
  readonly startedAtMs: number;
  readonly sequences: readonly number[];
  readonly offsetMs: number;
  readonly lengthMs: number;
  readonly overflowAt?: number;
  readonly final?: boolean;
  readonly reconciles: boolean;
}

function framesOf(next: () => number, lifetime: Lifetime): IntervalFrame[] {
  const totals = { recorded: 0, failed: 0, invalid: 0, sampledOut: 0, eventsDropped: 0 };
  return lifetime.sequences.map((sequence, index): IntervalFrame => {
    const series = next() < 0.1 ? [] : seriesOf(next, 1 + Math.floor(next() * 4));
    const overflow = sequence === lifetime.overflowAt ? { series: 2, count: 9, failed: 1 } : { series: 0, count: 0, failed: 0 };
    totals.recorded += overflow.count + series.reduce((sum, item) => sum + item.count, 0);
    totals.failed += overflow.failed + series.reduce((sum, item) => sum + (item.outcome === "ok" ? 0 : item.count), 0);
    const fromMs = T0 + lifetime.offsetMs + index * lifetime.lengthMs;
    return {
      schemaVersion: 1, producer: { id: lifetime.id, startedAtMs: lifetime.startedAtMs }, sequence, fromMs, toMs: fromMs + lifetime.lengthMs,
      final: lifetime.final === true && index === lifetime.sequences.length - 1,
      totals: { ...totals, recorded: totals.recorded + (lifetime.reconciles ? 0 : 3) }, series, overflow
    };
  });
}

const range = (from: number, to: number): number[] => Array.from({ length: to - from + 1 }, (_, index) => from + index);

/** Four producer lifetimes, the last reusing the first one's id after a restart, with a contiguous run, a missing sequence, an overflow, a final frame, totals that do not reconcile and frames that straddle minute boundaries, plus one event from a frame producer and one without. */
async function seed(db: TestDatabase): Promise<number> {
  const next = random(20_261_220);
  const frames = [
    ...framesOf(next, { id: "a", startedAtMs: T0 - 3_600_000, sequences: range(1, 120), offsetMs: -3_600_000, lengthMs: 30_000, reconciles: true }),
    ...framesOf(next, { id: "b", startedAtMs: T0 - 1_800_000, sequences: [...range(1, 20), ...range(23, 40)], offsetMs: -1_800_000, lengthMs: 60_000, overflowAt: 30, final: true, reconciles: false }),
    ...framesOf(next, { id: "c", startedAtMs: T0, sequences: range(5, 30), offsetMs: 15_000, lengthMs: 45_000, reconciles: false }),
    ...framesOf(next, { id: "a", startedAtMs: T0 + 5 * MINUTE, sequences: range(121, 135), offsetMs: 0, lengthMs: 30_000, reconciles: true })
  ];
  const events = ["a", null].map((producer, index) => ({
    schemaVersion: 1, eventId: `digest-event-${index}`, atMs: T0 + index * 1000, operation: "registry.request", outcome: "ok", durationMs: 3, work: {}, release: "r1", service: SERVICE,
    ...(producer === null ? {} : { delivery: { id: producer, sequence: index + 1, accepted: 1, dropped: 0, queued: 0, startedAtMs: T0 - 3_600_000, atMs: T0 } })
  }) as unknown as ExternalEvent);
  assert.deepEqual(ingestExternal(db, SERVICE, await receiveEvents(SERVICE, events), NOW, frames), { ok: true, accepted: events.length + frames.length, duplicate: 0 });
  return frames.length;
}

/** summarizeExternalOperations and the frame evaluation exactly as release b55d8838 ran them: every frame selected and parsed, twice when the window is realigned. */
function releasedSummary(db: TestDatabase, service: string, nowMs: number, filter: Pick<ExternalFilter, "fromMs" | "toMs">): ExternalOperationsWindow {
  const removedThrough = db.rows<{ removed_through: number }>(REMOVED_THROUGH, service)[0]?.removed_through ?? 0;
  const requested = eventWindow(nowMs, filter.fromMs, filter.toMs);
  let window = rollupWindow(nowMs, filter, removedThrough);
  const alignedFromMs = Math.ceil(requested.fromMs / MINUTE) * MINUTE;
  const alignedToMs = Math.floor(requested.toMs / MINUTE) * MINUTE;
  let frames: readonly IntervalFrameRecord[] = readIntervalFrames(db, service, window.fromMs, window.toMs, true);
  const hasRequestedOverlap = frames.some(record => record.frame.toMs > requested.fromMs && record.frame.fromMs < requested.toMs);
  if (hasRequestedOverlap && alignedToMs > alignedFromMs) {
    window = { fromMs: alignedFromMs, toMs: alignedToMs, unitMs: MINUTE };
    frames = readIntervalFrames(db, service, alignedFromMs, alignedToMs, true);
  }
  const { fromMs, toMs } = window;
  const operations = db.rows<ExternalOperationTotals>(OPERATIONS_SQL, JSON.stringify(rollupIntervals(window, toMs - fromMs)), service, service).map(row => ({ ...row }));
  const evidence: FrameEventEvidenceItem[] = db.rows<{ producer: string; sampled: number }>(FRAME_EVENT_EVIDENCE, service, fromMs, toMs)
    .map(row => ({ producerId: row.producer === "" ? null : row.producer, sampledOut: row.sampled === 1 }));
  const evaluation = evaluateFrameSide({ frames, events: evidence, bounds: { fromMs, toMs }, readFromMs: fromMs, nowMs });
  return { fromMs, toMs, operations, ...(evaluation.status === "legacy" ? {} : { frames: frameCoverageSummary(evaluation) }) };
}

const WINDOWS: readonly { fromMs?: number; toMs?: number }[] = [
  {},
  { fromMs: T0 - 30 * MINUTE, toMs: T0 + 30 * MINUTE },
  { fromMs: T0 - 3_600_000, toMs: T0 },
  { fromMs: T0 - 50 * MINUTE, toMs: T0 - 40 * MINUTE },
  { fromMs: T0 - 1_800_123, toMs: T0 + 1_800_456 },
  { fromMs: T0 - 2 * 3_600_000, toMs: T0 + 3 * 3_600_000 },
  { fromMs: T0 + 10 * MINUTE + 12_345, toMs: T0 + 10 * MINUTE + 47_000 },
  { fromMs: T0 + 5 * MINUTE, toMs: T0 + 5 * MINUTE + 45_000 },
  { fromMs: T0 + 40 * MINUTE, toMs: NOW },
  { fromMs: T0 - 6 * 3_600_000, toMs: T0 - 5 * 3_600_000 },
  { fromMs: NOW - 2 * MINUTE, toMs: NOW }
];

await test("the aggregate read from frame digests returns what the released read returned", async () => {
  const db = database();
  try {
    await seed(db);
    const statuses = new Set<string>();
    const widened = new Set<number>();
    for (const removedThrough of [0, T0 + 2 * MINUTE + 17 * SECOND]) {
      db.run("UPDATE observe_external_retention SET removed_through = ? WHERE service = ?", removedThrough, SERVICE);
      for (const filter of WINDOWS) {
        const read = summarizeExternalOperations(db, SERVICE, NOW, filter);
        const label = JSON.stringify({ removedThrough, ...filter });
        assert.deepEqual(read, releasedSummary(db, SERVICE, NOW, filter), label);
        statuses.add(read.frames?.status ?? "legacy");
        widened.add(rollupWindow(NOW, filter, removedThrough).unitMs);
        for (const boundaries of [false, true]) {
          const key = (records: readonly { readonly frame: { readonly producer: { readonly id: string; readonly startedAtMs: number }; readonly sequence: number } }[]) => records.map(record => `${record.frame.producer.id}@${record.frame.producer.startedAtMs}/${record.frame.sequence}`);
          assert.deepEqual(key(readFrameDigests(db, SERVICE, read.fromMs, read.toMs, boundaries)), key(readIntervalFrames(db, SERVICE, read.fromMs, read.toMs, boundaries)), label);
        }
      }
    }
    assert.ok(statuses.has("complete") && statuses.has("incomplete") && statuses.has("overflow") && statuses.has("mixed"), [...statuses].join());
    assert.deepEqual([...widened].sort((left, right) => left - right), [SECOND, MINUTE]);
  } finally { db.db.close(); }
});

await test("frame digests rebuild from the stored frames and follow their removal", async () => {
  const db = database();
  try {
    const stored = await seed(db);
    const digests = () => db.rows("SELECT * FROM observe_frame_digests ORDER BY service, producer_id, sequence");
    const derived = digests();
    assert.equal(derived.length, stored);
    db.run("DROP TRIGGER observe_frame_digest_insert");
    db.run("DROP TRIGGER observe_frame_digest_delete");
    db.run("DROP TABLE observe_frame_digests");
    initializeStore(db);
    assert.deepEqual(digests(), derived);
    db.run("DELETE FROM observe_interval_frames WHERE producer_id = 'b' AND sequence = 7");
    assert.equal(digests().length, stored - 1);
    cleanup(db, NOW + RETENTION_MS + 1);
    assert.deepEqual(db.rows("SELECT * FROM observe_interval_frames"), []);
    assert.deepEqual(digests(), []);
  } finally { db.db.close(); }
});

await test("a snapshot leaves the frame digests out and the import derives them again", async () => {
  const source = database(), target = database();
  try {
    await seed(source);
    const from = nodeSqlScopes(source.db).open(), to = nodeSqlScopes(target.db).open();
    for (const sql of [from, to]) initializeMaintenance(sql);
    setFence(from, true);
    const manifest = exportManifest(from, "observe:stats", NOW, null, APPLICATION_SNAPSHOT_POLICY);
    assert.ok(!manifest.tables.some(table => table.name === FRAME_DIGEST_TABLE));
    beginImport(to, manifest, APPLICATION_SNAPSHOT_POLICY);
    for (const table of manifest.tables) importRows(to, table.name, 0, exportPage(from, table.name, null, 2000, APPLICATION_SNAPSHOT_POLICY).rows);
    finishImport(to, APPLICATION_SNAPSHOT_POLICY);
    const digests = (db: TestDatabase) => db.rows(`SELECT * FROM ${FRAME_DIGEST_TABLE} ORDER BY service, from_ms, producer_id, sequence`);
    assert.ok(digests(source).length > 0);
    assert.deepEqual(digests(target), digests(source));
    assert.deepEqual(summarizeExternalOperations(target, SERVICE, NOW, {}), summarizeExternalOperations(source, SERVICE, NOW, {}));
  } finally { source.db.close(); target.db.close(); }
});

await test("an export taken after a rollback, which lists the frame digests, imports and the digests derive again", async () => {
  const source = database(), target = database();
  try {
    await seed(source);
    const previousRelease: SnapshotPolicy = { derivedTables: new Set([APPLICATION_SUMMARY_TABLE]) };
    const from = nodeSqlScopes(source.db).open(), to = nodeSqlScopes(target.db).open();
    for (const sql of [from, to]) initializeMaintenance(sql);
    setFence(from, true);
    const manifest = exportManifest(from, "observe:stats", NOW, null, previousRelease);
    assert.ok(manifest.tables.some(table => table.name === FRAME_DIGEST_TABLE && table.rows > 0));
    beginImport(to, manifest, APPLICATION_SNAPSHOT_POLICY);
    for (const table of manifest.tables) importRows(to, table.name, 0, exportPage(from, table.name, null, 2000, previousRelease).rows, APPLICATION_SNAPSHOT_POLICY);
    assert.deepEqual(finishImport(to, APPLICATION_SNAPSHOT_POLICY), manifest);
    const digests = (db: TestDatabase) => db.rows(`SELECT * FROM ${FRAME_DIGEST_TABLE} ORDER BY service, from_ms, producer_id, sequence`);
    assert.ok(digests(source).length > 0);
    assert.deepEqual(digests(target), digests(source));
  } finally { source.db.close(); target.db.close(); }
});

await test("an upgrade rebuilds the frame digests when either trigger or the table is missing", async () => {
  for (const missing of ["TRIGGER observe_frame_digest_insert", "TRIGGER observe_frame_digest_delete", "TABLE observe_frame_digests"]) {
    const db = database();
    try {
      const stored = await seed(db);
      const digests = () => db.rows<{ producer_id: string; sequence: number }>(`SELECT * FROM ${FRAME_DIGEST_TABLE} ORDER BY service, from_ms, producer_id, sequence`);
      const derived = digests();
      if (missing.startsWith("TABLE")) {
        db.run("DROP TRIGGER observe_frame_digest_insert");
        db.run("DROP TRIGGER observe_frame_digest_delete");
      }
      db.run(`DROP ${missing}`);
      if (!missing.startsWith("TABLE")) db.run(`DELETE FROM ${FRAME_DIGEST_TABLE} WHERE producer_id = 'c'`);
      db.run("DELETE FROM observe_interval_frames WHERE producer_id = 'b' AND sequence = 7");
      initializeStore(db);
      assert.equal(digests().length, stored - 1, missing);
      assert.deepEqual(digests(), derived.filter(row => !(row.producer_id === "b" && row.sequence === 7)), missing);
      assert.equal(db.rows("SELECT 1 FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'observe_frame_digest_%'").length, 2, missing);
      db.run("DELETE FROM observe_interval_frames WHERE producer_id = 'b' AND sequence = 8");
      assert.equal(digests().length, stored - 2, missing);
    } finally { db.db.close(); }
  }
});
