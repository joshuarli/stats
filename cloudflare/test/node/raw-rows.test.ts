import assert from "node:assert/strict";
import { test } from "node:test";
import type { RowPoints } from "../../src/aggregate.ts";
import { RawRowCache } from "../../src/core/installation/raw-rows.ts";
import type { SqlDatabase, SqlValue } from "../../src/core/sql.ts";
import { canonicalJson } from "../../src/protocol.ts";
import { nodeSqlScopes } from "../../src/node/sql.ts";
import { NOW_MS, openHarness, type Harness } from "./support.ts";

const STEP_MS = 15_000;
const HOUR_MS = 3_600_000;
const BOOT = "3f2a9c1e-8b7d-4c6a-9e5f-1a2b3c4d5e6f";

interface Fixture {
  readonly harness: Harness;
  readonly sql: SqlDatabase;
  fetched(): number;
  insert(hostId: string, atMs: number): void;
  fill(hostIds: readonly string[], fromMs: number, toMs: number): void;
}

function open(): Fixture {
  const harness = openHarness();
  const database = nodeSqlScopes(harness.db).open();
  let fetched = 0;
  const sql: SqlDatabase = {
    rows<T>(query: string, ...params: SqlValue[]): T[] {
      const rows = database.rows<T>(query, ...params);
      fetched += rows.length;
      return rows;
    },
    run: (query, ...params) => database.run(query, ...params),
    transaction: fn => database.transaction(fn),
    rowsWritten: () => database.rowsWritten(),
    each: (query, params, visit) => database.each(query, params, visit),
    total: () => database.total(),
    databaseBytes: () => database.databaseBytes()
  };
  const insert = harness.db.prepare("INSERT INTO samples (host_id, boot_id, seq, at_ms, received_at_ms, mono_ms, elapsed_ms, payload) VALUES (?, ?, ?, ?, ?, ?, ?, ?)");
  const fixture: Fixture = {
    harness,
    sql,
    fetched: () => fetched,
    insert(hostId, atMs) {
      const monoMs = atMs - NOW_MS + 10 * 24 * HOUR_MS;
      const seq = String(Math.floor(monoMs / 1000));
      insert.run(hostId, BOOT, seq, atMs, atMs, monoMs, STEP_MS, canonicalJson({ seq, atMs: String(atMs), monoMs: String(monoMs), uptimeMs: String(monoMs) }));
    },
    fill(hostIds, fromMs, toMs) {
      for (let atMs = fromMs; atMs < toMs; atMs += STEP_MS) for (const hostId of hostIds) fixture.insert(hostId, atMs);
    }
  };
  return fixture;
}

function uncached(fixture: Fixture, hostId: string, fromMs: number, toMs: number, now: number): readonly RowPoints[] {
  return new RawRowCache().between(fixture.sql, hostId, fromMs, toMs, now);
}

await test("a warm raw-row cache returns what an empty cache reads, through appends, late samples and other hosts' writes", () => {
  const fixture = open();
  try {
    const cache = new RawRowCache();
    let now = NOW_MS;
    fixture.fill(["a", "b"], now - 2 * HOUR_MS, now);
    assert.deepEqual(cache.between(fixture.sql, "a", now - HOUR_MS, now, now), uncached(fixture, "a", now - HOUR_MS, now, now));
    assert.equal(cache.between(fixture.sql, "a", now - HOUR_MS, now, now).length, 240);

    fixture.fill(["a", "b"], now, now + 10 * STEP_MS);
    now += 10 * STEP_MS;
    assert.deepEqual(cache.between(fixture.sql, "a", now - HOUR_MS, now, now), uncached(fixture, "a", now - HOUR_MS, now, now));

    fixture.insert("a", now - 30 * 60_000 + 7_000);
    fixture.insert("b", now - 30 * 60_000 + 7_000);
    const late = cache.between(fixture.sql, "a", now - HOUR_MS, now, now);
    assert.deepEqual(late, uncached(fixture, "a", now - HOUR_MS, now, now));
    assert.equal(late.length, 241);

    assert.deepEqual(cache.between(fixture.sql, "b", now - HOUR_MS, now, now), uncached(fixture, "b", now - HOUR_MS, now, now));
    assert.deepEqual(cache.between(fixture.sql, "a", now - 2 * HOUR_MS, now, now), uncached(fixture, "a", now - 2 * HOUR_MS, now, now));
    assert.deepEqual(cache.between(fixture.sql, "a", now - HOUR_MS, now - 30 * 60_000, now), uncached(fixture, "a", now - HOUR_MS, now - 30 * 60_000, now));
  } finally {
    fixture.harness.close();
  }
});

await test("a request after a long idle gap reads only its own host's window, not every row written since", () => {
  const fixture = open();
  try {
    const cache = new RawRowCache();
    let now = NOW_MS;
    fixture.fill(["a", "b", "c"], now - HOUR_MS, now);
    cache.between(fixture.sql, "a", now - HOUR_MS, now, now);
    cache.between(fixture.sql, "b", now - HOUR_MS, now, now);

    fixture.fill(["a", "b", "c"], now, now + 10 * HOUR_MS);
    now += 10 * HOUR_MS;
    const before = fixture.fetched();
    const rows = cache.between(fixture.sql, "a", now - HOUR_MS, now, now);
    assert.equal(rows.length, 240);
    assert.equal(fixture.fetched() - before, 241);
    assert.deepEqual(rows, uncached(fixture, "a", now - HOUR_MS, now, now));

    fixture.fill(["a", "b", "c"], now, now + 4 * STEP_MS);
    now += 4 * STEP_MS;
    const appended = fixture.fetched();
    assert.deepEqual(cache.between(fixture.sql, "a", now - HOUR_MS, now, now), uncached(fixture, "a", now - HOUR_MS, now, now));
    assert.equal(fixture.fetched() - appended, 5 + 241);
  } finally {
    fixture.harness.close();
  }
});

await test("a host polled at one hour keeps one hour of rows however long the polling runs", () => {
  const fixture = open();
  try {
    const cache = new RawRowCache();
    let now = NOW_MS;
    fixture.fill(["a"], now - HOUR_MS, now);
    cache.between(fixture.sql, "a", now - HOUR_MS, now, now);
    for (let poll = 0; poll < 12; poll += 1) {
      fixture.fill(["a"], now, now + 15 * 60_000);
      now += 15 * 60_000;
      assert.deepEqual(cache.between(fixture.sql, "a", now - HOUR_MS, now, now), uncached(fixture, "a", now - HOUR_MS, now, now));
    }
    const before = fixture.fetched();
    const wider = cache.between(fixture.sql, "a", now - 2 * HOUR_MS, now, now);
    assert.equal(wider.length, 480);
    assert.equal(fixture.fetched() - before, 481);
    assert.deepEqual(wider, uncached(fixture, "a", now - 2 * HOUR_MS, now, now));
  } finally {
    fixture.harness.close();
  }
});
