import assert from "node:assert/strict";
import test from "node:test";
import { INTERVAL_FRAME_CAP } from "../../src/observe/core/limits.ts";
import { cleanup, ingestExternal } from "../../src/observe/core/store.ts";
import { evictIntervalFrames } from "../../src/observe/application/retention.ts";
import type { IntervalFrame } from "../../src/observe/ingest/model.ts";
import type { SqlValue } from "../../src/core/sql.ts";
import { database, T0, type TestDatabase } from "./support.ts";

const MIB = 1024 * 1024;
const RECEIVED = T0;
const LATER = RECEIVED + INTERVAL_FRAME_CAP.protectedMs + 1;

const frame = (sequence: number): IntervalFrame => ({
  schemaVersion: 1, producer: { id: "producer", startedAtMs: T0 - 3_600_000 }, sequence, fromMs: T0 + (sequence - 1) * 30_000, toMs: T0 + sequence * 30_000, final: false,
  totals: { recorded: 0, failed: 0, invalid: 0, sampledOut: 0, eventsDropped: 0 }, series: [], overflow: { series: 0, count: 0, failed: 0 }
});

function seed(db: TestDatabase, sizes: readonly number[]): void {
  assert.deepEqual(ingestExternal(db, "stuff", [], RECEIVED, sizes.map((_, index) => frame(index + 1))), { ok: true, accepted: sizes.length, duplicate: 0 });
  sizes.forEach((bytes, index) => db.run("UPDATE observe_interval_frames SET payload_bytes = ? WHERE sequence = ?", bytes, index + 1));
}

const sequences = (db: TestDatabase) => db.rows<{ sequence: number }>("SELECT sequence FROM observe_interval_frames ORDER BY sequence").map(row => row.sequence);

await test("the frame byte cap evicts the oldest frames while the row count is far below its cap", () => {
  const db = database();
  try {
    seed(db, [30 * MIB, 30 * MIB, 30 * MIB, 30 * MIB]);
    assert.deepEqual(evictIntervalFrames(db, LATER), { removed: 1, more: false });
    assert.deepEqual(sequences(db), [2, 3, 4]);
    assert.deepEqual(evictIntervalFrames(db, LATER), { removed: 0, more: false });
  } finally { db.db.close(); }
});

await test("a service under both caps keeps every frame", () => {
  const db = database();
  try {
    seed(db, [30 * MIB, 30 * MIB, 30 * MIB]);
    assert.deepEqual(evictIntervalFrames(db, LATER), { removed: 0, more: false });
    assert.deepEqual(sequences(db), [1, 2, 3]);
  } finally { db.db.close(); }
});

await test("frame eviction seeks an index in eviction order and frame expiry still seeks its own indexes", async context => {
  const db = database();
  try {
    seed(db, [40 * MIB, 40 * MIB, 40 * MIB]);
    const probes = new Map<string, SqlValue[]>();
    for (const method of ["rows", "run"] as const) {
      const original = db[method].bind(db) as (query: string, ...params: SqlValue[]) => never;
      context.mock.method(db, method, (query: string, ...params: SqlValue[]) => {
        if (query.includes("FROM observe_interval_frames") && (query.includes("ORDER BY to_ms") || query.includes("received_at <= ? OR to_ms <= ?"))) probes.set(query, params);
        return original(query, ...params);
      });
    }
    assert.equal(cleanup(db, LATER).evicted, 1);
    context.mock.restoreAll();
    assert.equal(probes.size, 3);
    for (const [query, params] of probes) {
      const plan = (db.db.prepare(`EXPLAIN QUERY PLAN ${query}`).all(...params) as { detail: string }[]).map(row => row.detail);
      const shown = `${query}\n${plan.join("\n")}`;
      assert.ok(!plan.some(detail => /^SCAN observe_interval_frames\b/u.test(detail) || detail.includes("TEMP B-TREE")), shown);
      assert.ok(plan.some(detail => detail.startsWith("SEARCH observe_interval_frames USING") && (query.includes("ORDER BY to_ms") ? detail.includes("observe_interval_frames_eviction") : !detail.includes("observe_interval_frames_eviction"))), shown);
    }
  } finally { db.db.close(); }
});
