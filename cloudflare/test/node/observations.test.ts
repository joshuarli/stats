import assert from "node:assert/strict";
import { mkdirSync, rmSync } from "node:fs";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { test } from "node:test";
import { DatabaseInUseError, drainNodeObservations } from "../../src/node/installation.ts";
import { NodeObservations } from "../../src/node/observations.ts";
import { nodeSqlScopes } from "../../src/node/sql.ts";
import { createObserveService } from "../../src/observe/core/service.ts";
import { initializeStore } from "../../src/observe/core/store.ts";
import { CLEANUP_BATCH, RETENTION_MS } from "../../src/observe/core/limits.ts";
import type { ExternalEvent, IntervalFrame } from "../../src/observe/ingest/model.ts";
import { scratchDirectory } from "./support.ts";

const T = Date.UTC(2026, 10, 10);
const event = (service: string): ExternalEvent => ({ schemaVersion: 1, eventId: "same", atMs: T, operation: "save", outcome: "error", durationMs: 1, work: {}, release: "r1", service, error: { code: "db.timeout" } });

await test("service stores isolate derived state and artifacts, preserve resolutions on migration, and expire while idle after restart", async t => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const directory = scratchDirectory("observe-isolation");
  const path = join(directory, "stats.sqlite");
  const legacy = new DatabaseSync(path);
  const sql = nodeSqlScopes(legacy).open();
  initializeStore(sql);
  let now = T;
  const clock = { now: () => now };
  const old = createObserveService(sql, { now: clock.now, databaseBytes: () => 0 });
  await old.ingestExternal("alpha", [event("alpha")]);
  const fingerprint = (await old.issues({})).items[0]!.fingerprint;
  await old.setIssueState(fingerprint, "resolved");
  let registry = new NodeObservations(legacy, path, clock);
  try {
    const alpha = registry.forService("alpha"), beta = registry.forService("beta");
    assert.equal((await alpha.issue(fingerprint))!.state, "resolved");
    assert.deepEqual((await beta.issues({})).items, []);
    assert.equal(await beta.setIssueState(fingerprint, "resolved"), false);
    await beta.ingestExternal("beta", [event("beta")]);
    assert.notEqual((await beta.issues({})).items[0]!.fingerprint, fingerprint);
    const artifact = { version: "v1", file: "index.js", map: JSON.stringify({ version: 3, sources: [], names: [], mappings: "" }) };
    assert.deepEqual(await alpha.artifact(artifact), { result: "accepted" });
    assert.deepEqual(await beta.artifact({ ...artifact, map: artifact.map.replace('"names":[]', '"names":["other"]') }), { result: "accepted" });
    assert.deepEqual(await alpha.artifact(artifact), { result: "duplicate" });
    assert.equal((await alpha.external("alpha", {})).events.length, 1);
    assert.equal((await beta.external("beta", {})).events.length, 1);
    assert.throws(() => registry.forService("../alpha"), RangeError);
    registry.close();
    registry = new NodeObservations(legacy, path, clock);
    assert.equal((await registry.forService("alpha").issue(fingerprint))!.state, "resolved");
    now += RETENTION_MS + 1;
    t.mock.timers.tick(3_600_000);
    registry.close();
    for (const service of ["alpha", "beta"]) {
      const db = new DatabaseSync(join(`${path}.observe`, `${service}.sqlite`));
      for (const table of ["observe_external_events", "observe_occurrences", "observe_issues", "observe_ingest_windows"]) {
        assert.equal(db.prepare(`SELECT COUNT(*) AS n FROM ${table}`).get()!["n"], 0, `${service} ${table}`);
      }
      db.close();
    }
    assert.equal(sql.rows<{ n: number }>("SELECT COUNT(*) AS n FROM observe_external_events")[0]!.n, 1);
  } finally {
    registry.close();
    legacy.close();
    rmSync(directory, { recursive: true, force: true });
  }
});

await test("drain empties a store's backlog while the server is stopped and refuses a running one", async () => {
  const directory = scratchDirectory("observe-drain");
  const path = join(directory, "stats.sqlite");
  const legacy = new DatabaseSync(path);
  initializeStore(nodeSqlScopes(legacy).open());
  let now = T;
  const registry = new NodeObservations(legacy, path, { now: () => now });
  const alpha = registry.forService("alpha");
  for (let batch = 0; batch < 20; batch++) {
    await alpha.ingestExternal("alpha", Array.from({ length: 128 }, (_, i): ExternalEvent => ({ schemaVersion: 1, eventId: `e-${batch}-${i}`, atMs: T, operation: "save", outcome: "ok", durationMs: 1, work: {}, release: "r1", service: "alpha" })));
  }
  registry.close();
  legacy.close();
  now += RETENTION_MS + 1;
  try {
    assert.throws(() => { const holder = new DatabaseSync(path); holder.exec("PRAGMA locking_mode = EXCLUSIVE; BEGIN IMMEDIATE; COMMIT"); try { drainNodeObservations(path, { now: () => now }); } finally { holder.close(); } }, DatabaseInUseError);
    const [report] = drainNodeObservations(path, { now: () => now });
    assert.deepEqual(report, { service: "alpha", passes: 2, deleted: 2_560 - CLEANUP_BATCH, evicted: 0 }, "opening the stores runs one batch");
    const store = new DatabaseSync(join(`${path}.observe`, "alpha.sqlite"));
    assert.equal(store.prepare("SELECT COUNT(*) AS n FROM observe_external_events").get()!["n"], 0);
    store.close();
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

await test("an interrupted legacy import rolls back and resumes without duplicating or guessing ownership", async () => {
  const directory = scratchDirectory("observe-migration");
  const path = join(directory, "stats.sqlite");
  const legacy = new DatabaseSync(path);
  const sql = nodeSqlScopes(legacy).open();
  initializeStore(sql);
  const old = createObserveService(sql, { now: () => T, databaseBytes: () => 0 });
  await old.ingestExternal("alpha", [event("alpha")]);
  mkdirSync(`${path}.observe`);
  const targetPath = join(`${path}.observe`, "alpha.sqlite");
  const target = new DatabaseSync(targetPath);
  target.exec("CREATE TABLE node_observe_migration (id INTEGER PRIMARY KEY CHECK (id = 1)); CREATE TRIGGER interrupt_migration BEFORE INSERT ON node_observe_migration BEGIN SELECT RAISE(ABORT, 'interrupted'); END");
  target.close();
  try {
    assert.throws(() => new NodeObservations(legacy, path, { now: () => T }), /interrupted/u);
    const partial = new DatabaseSync(targetPath);
    assert.equal(partial.prepare("SELECT COUNT(*) AS n FROM observe_external_events").get()!["n"], 0);
    partial.exec("DROP TRIGGER interrupt_migration");
    partial.close();
    const registry = new NodeObservations(legacy, path, { now: () => T });
    assert.equal((await registry.forService("alpha").external("alpha", {})).events.length, 1);
    assert.throws(() => registry.forService("alpha").external("beta", {}), RangeError);
    registry.close();
  } finally {
    legacy.close();
    rmSync(directory, { recursive: true, force: true });
  }
});

await test("producer packages stay in the store that received them and only its owner reads them", async () => {
  const directory = scratchDirectory("observe-producers");
  const path = join(directory, "stats.sqlite");
  const legacy = new DatabaseSync(path);
  initializeStore(nodeSqlScopes(legacy).open());
  const registry = new NodeObservations(legacy, path, { now: () => T });
  try {
    const alpha = registry.forService("alpha"), beta = registry.forService("beta");
    await alpha.ingestExternal("alpha", [event("alpha")], undefined, { name: "stats-producer", version: "0.4.0" });
    await beta.ingestExternal("beta", [event("beta")]);
    assert.deepEqual((await alpha.externalProducers("alpha")).producers, [{ name: "stats-producer", version: "0.4.0", lastSeenAtMs: T }]);
    assert.deepEqual(await beta.externalProducers("beta"), { producers: [] });
    assert.throws(() => alpha.externalProducers("beta"), RangeError);
    assert.throws(() => alpha.incident("beta"), RangeError);
  } finally {
    registry.close();
    legacy.close();
    rmSync(directory, { recursive: true, force: true });
  }
});

await test("the observation store reads the service's expected producer count from the service catalog", async () => {
  const directory = scratchDirectory("observe-expected");
  const path = join(directory, "stats.sqlite");
  const legacy = new DatabaseSync(path);
  initializeStore(nodeSqlScopes(legacy).open());
  const MINUTE = 60_000;
  legacy.exec("CREATE TABLE services (name TEXT PRIMARY KEY, expected_producers INTEGER)");
  legacy.prepare("INSERT INTO services (name, expected_producers) VALUES (?, ?)").run("alpha", 1);
  const frame = (id: string, startedAtMs: number, fromMs: number, toMs: number): IntervalFrame => ({
    schemaVersion: 1, producer: { id, startedAtMs }, sequence: 1, fromMs, toMs, final: false,
    totals: { recorded: 1, failed: 0, invalid: 0, sampledOut: 0, eventsDropped: 0 },
    series: [{ release: "r1", operation: "save", outcome: "ok", count: 1, kept: 0, durationMsSum: 1, durationMsMax: 1, buckets: [[1, 1]], work: {} }],
    overflow: { series: 0, count: 0, failed: 0 }
  });
  const registry = new NodeObservations(legacy, path, { now: () => T });
  try {
    const alpha = registry.forService("alpha");
    const startedAtMs = T - 13 * MINUTE;
    await alpha.ingestExternal("alpha", [], [frame("dead", startedAtMs, T - 13 * MINUTE, T - 12 * MINUTE), frame("live", startedAtMs, T - MINUTE, T)]);
    const enough = await alpha.incident("alpha");
    assert.equal(enough.state, "ok", enough.reason);
    assert.equal(enough.producers.expected, 1);
    assert.equal(enough.producers.reporting, 1);
    assert.deepEqual(enough.producers.silent.map(item => item.id), ["dead"]);
    legacy.prepare("UPDATE services SET expected_producers = ? WHERE name = ?").run(2, "alpha");
    const short = await alpha.incident("alpha");
    assert.equal(short.state, "silent", short.reason);
    assert.equal(short.producers.expected, 2);
    legacy.prepare("UPDATE services SET expected_producers = NULL WHERE name = ?").run("alpha");
    const unset = await alpha.incident("alpha");
    assert.equal(unset.state, "silent", unset.reason);
    assert.equal(unset.producers.expected, null);
    legacy.exec("ALTER TABLE services ADD COLUMN lifecycle TEXT NOT NULL DEFAULT 'continuous'");
    assert.deepEqual(await alpha.incident("alpha"), unset);
    legacy.prepare("UPDATE services SET lifecycle = 'finite' WHERE name = ?").run("alpha");
    const finite = await alpha.incident("alpha");
    assert.equal(finite.state, "ok", finite.reason);
    assert.deepEqual([finite.producers.state, finite.producers.silentCount, finite.producers.stopped, finite.coverage?.state], ["reporting", 0, 1, "unknown"]);
  } finally {
    registry.close();
    legacy.close();
    rmSync(directory, { recursive: true, force: true });
  }
});

await test("a store that cannot remove its old rows neither stops the other stores nor the server's start", async t => {
  const directory = scratchDirectory("observe-cleanup-failure");
  const path = join(directory, "stats.sqlite");
  const legacy = new DatabaseSync(path);
  initializeStore(nodeSqlScopes(legacy).open());
  let now = T;
  const clock = { now: () => now };
  const reported: string[] = [];
  t.mock.method(console, "error", (line: string) => { reported.push(line); });
  let registry = new NodeObservations(legacy, path, clock);
  const stored = (service: string): unknown => {
    const db = new DatabaseSync(join(`${path}.observe`, `${service}.sqlite`));
    try { return db.prepare("SELECT COUNT(*) AS n FROM observe_external_events").get()!["n"]; } finally { db.close(); }
  };
  try {
    for (const service of ["alpha", "beta"]) await registry.forService(service).ingestExternal(service, [event(service)]);
    registry.close();
    const alpha = new DatabaseSync(join(`${path}.observe`, "alpha.sqlite"));
    alpha.exec("CREATE TRIGGER refuse_removal BEFORE DELETE ON observe_external_events BEGIN SELECT RAISE(ABORT, 'refused'); END");
    alpha.close();
    now += RETENTION_MS + 1;
    registry = new NodeObservations(legacy, path, clock);
    registry.close();
    assert.deepEqual({ alpha: stored("alpha"), beta: stored("beta") }, { alpha: 1, beta: 0 });
    assert.deepEqual(reported.map(line => JSON.parse(line) as unknown), [{ event: "observe_cleanup_failed", service: "alpha", name: "Error" }]);
  } finally {
    registry.close();
    legacy.close();
    rmSync(directory, { recursive: true, force: true });
  }
});
