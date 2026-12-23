import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { test } from "node:test";
import { tokenHash } from "../../src/auth.ts";
import { InstallationCore } from "../../src/core/installation/installation.ts";
import { nodeSqlScopes } from "../../src/node/sql.ts";
import { TimerScheduler } from "../../src/node/ports.ts";
import { frame, sampleTimes } from "./cadence.ts";
import { recordReads, type RecordedRead } from "./release-reads.ts";
import { ingestRequest, NOW_MS, ROOT } from "./support.ts";

const FIXTURE = resolve(ROOT, "../fixtures/release-4ec18abadc83");
const TOKEN = `nft_${"R".repeat(43)}`;
const recorded = JSON.parse(readFileSync(join(FIXTURE, "reads.json"), "utf8")) as { hosts: Readonly<Record<"steady" | "gapped" | "slow" | "never" | "revoked", string>>; reads: readonly RecordedRead[] };

await test("a database written by release 4ec18abadc83 reads byte for byte the same after the upgrade, and its agents keep uploading", async () => {
  const db = new DatabaseSync(":memory:");
  let nowMs = NOW_MS;
  const clock = { now: () => nowMs };
  const scheduler = new TimerScheduler(clock, async () => undefined, error => { throw error; });
  try {
    db.exec(readFileSync(join(FIXTURE, "installation.sql"), "utf8"));
    assert.equal(db.prepare("SELECT version FROM schema_version").get()!["version"], 13);
    const core = new InstallationCore({ sql: nodeSqlScopes(db), clock, scheduler, operations: { invocation: () => {}, operation: () => {} }, probesServices: true }, { projects: () => "[]", deploymentsEnabled: () => false });
    core.initialize();
    assert.equal(db.prepare("SELECT version FROM schema_version").get()!["version"], 15);

    const times = [...new Set(recorded.reads.map(read => read.atMs))];
    const reads = await recordReads(core, ms => { nowMs = ms; }, times, Object.values(recorded.hosts), ["web", "batch"]);
    assert.equal(reads.length, recorded.reads.length);
    for (const [index, read] of reads.entries()) assert.deepEqual(read, recorded.reads[index], `${read.path} at ${read.atMs}`);

    const { steady } = recorded.hosts;
    db.prepare("UPDATE hosts SET token_hash = ? WHERE host_id = ?").run(await tokenHash(TOKEN), steady);
    nowMs = NOW_MS + 30_000;
    const upload = await core.fetch(ingestRequest(TOKEN, frame(steady, "3f2a9c1e-8b7d-4c6a-9e5f-1a2b3c4d5e6f", sampleTimes(nowMs, 15_000, 2, 1_000_000 + 32 * 15_000))));
    assert.equal(upload.status, 200);
    assert.equal(db.prepare("SELECT min(elapsed_ms) AS elapsed FROM samples WHERE host_id = ? AND at_ms > ?").get(steady, NOW_MS)!["elapsed"], 15_000);
  } finally {
    scheduler.stop();
    db.close();
  }
});
