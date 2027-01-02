import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import test from "node:test";
import { EXTERNAL_EVENT_CAP } from "../../src/observe/core/limits.ts";
import { cleanup, initializeStore } from "../../src/observe/core/store.ts";
import { readApplicationSummary, summarizeExternalOperations } from "../../src/observe/application/telemetry.ts";
import { encodeEvent } from "../../src/observe/ingest/codec.ts";
import { D, database, H, T0, wrap, type TestDatabase } from "./support.ts";

const PREVIOUS_SCHEMA = readFileSync(new URL("./fixtures/store-before-external-retention.sql", import.meta.url), "utf8");

function previousStore(): TestDatabase {
  const db = wrap(new DatabaseSync(":memory:"));
  db.db.exec(PREVIOUS_SCHEMA);
  for (let i = 0; i < 300; i++) {
    const event = { schemaVersion: 1 as const, eventId: `e${i}`, atMs: T0 - 6 * H + i * 61_007, operation: `op${i % 3}`, outcome: i % 10 === 0 ? "error" : "ok", durationMs: i, work: i % 2 === 0 ? { http_status: 200 } : {}, release: "é", service: i % 5 === 0 ? "other" : "stats" };
    db.run("INSERT INTO observe_external_events VALUES (?, ?, ?, ?, 'application', ?)", event.service, event.eventId, event.atMs, event.atMs, encodeEvent(event));
  }
  return db;
}

const schema = (db: TestDatabase) => db.rows<{ type: string; name: string; sql: string | null }>("SELECT type, name, sql FROM sqlite_master ORDER BY type, name").map(row => ({ ...row, sql: row.sql?.replace(/\s+/gu, " ") ?? null }));
/** Tables from retired collectors stay in an existing store; only the live schema has to converge. */
const liveSchema = (db: TestDatabase) => { const live = new Set(schema(database()).map(row => row.name)); return schema(db).filter(row => live.has(row.name)); };
const contents = (db: TestDatabase) => ["observe_external_events", "observe_application_projection", "observe_application_rollups"].map(table => db.rows(`SELECT * FROM ${table}`));

await test("a store of the previous release converges on the fresh schema and keeps its rows, rollups and answers", () => {
  const db = previousStore(), fresh = database();
  const before = contents(db);
  const raw = db.rows("SELECT operation, COUNT(*) AS events, SUM(outcome <> 'ok') AS failed, SUM(duration_ms) AS durationMsSum, MAX(duration_ms) AS durationMsMax, MIN(event_at) AS firstAtMs, MAX(event_at) AS lastAtMs FROM observe_application_projection WHERE service = 'stats' AND event_at < ? GROUP BY operation ORDER BY events DESC, operation", T0).map(row => ({ ...row as object }));
  initializeStore(db);
  assert.deepEqual(liveSchema(db), schema(fresh));
  assert.deepEqual(contents(db), before);
  assert.deepEqual(summarizeExternalOperations(db, "stats", T0).operations, raw);
  assert.deepEqual(db.rows("SELECT * FROM observe_external_retention ORDER BY service").map(row => ({ ...row as object })),
    db.rows("SELECT service, COUNT(*) AS events, SUM(octet_length(payload)) AS payload_bytes, 0 AS removed_through FROM observe_external_events GROUP BY service ORDER BY service").map(row => ({ ...row as object })));
  const summary = readApplicationSummary(db, "stats", T0, {});
  db.run("DELETE FROM observe_external_events");
  assert.deepEqual(readApplicationSummary(db, "stats", T0, {}), summary);
  initializeStore(db);
  assert.deepEqual(liveSchema(db), schema(fresh));
  assert.deepEqual(readApplicationSummary(db, "stats", T0, {}), summary);
});

await test("a migration that stops at any statement leaves the previous store intact and completes on the next start", () => {
  const db = previousStore();
  const previous = schema(db), rows = contents(db);
  let stopped = 0;
  for (let finished = false; !finished;) {
    let statement = 0;
    db.failOnRun = () => statement++ === stopped;
    try { initializeStore(db); finished = true; } catch (error) {
      assert.match(String(error), /injected write failure/u);
      assert.deepEqual(schema(db), previous, `statement ${stopped}`);
      stopped++;
    }
  }
  assert.ok(stopped > 40);
  assert.deepEqual(liveSchema(db), schema(database()));
  assert.deepEqual(contents(db), rows);
});

await test("a migrated store over the cap drains in bounded passes", () => {
  const db = previousStore();
  db.run(`WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM n WHERE i + 1 < 52500) INSERT INTO observe_external_events SELECT 'stats', 'bulk-' || i, ? + i, ? + i, 'application', json_object('operation', 'bulk', 'outcome', 'ok', 'durationMs', 1) FROM n`, T0 - D, T0 - D);
  initializeStore(db);
  const passes: number[] = [];
  for (let more = true; more;) { const result = cleanup(db, T0); passes.push(result.evicted); more = result.more; }
  assert.deepEqual(passes, [...Array<number>(10).fill(EXTERNAL_EVENT_CAP.evictionsPerPass), 240]);
  assert.equal(summarizeExternalOperations(db, "stats", T0).operations[0]!.events, 52_500);
});
