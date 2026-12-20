import assert from "node:assert/strict";
import test from "node:test";
import { INTERVAL_FRAME_CAP } from "../../src/observe/core/limits.ts";
import { ingestExternal } from "../../src/observe/core/store.ts";
import { evictIntervalFrames } from "../../src/observe/application/retention.ts";
import type { IntervalFrame } from "../../src/observe/ingest/model.ts";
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
