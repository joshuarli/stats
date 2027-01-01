import assert from "node:assert/strict";
import { closeSync, openSync, readFileSync, realpathSync, statSync } from "node:fs";
import { basename, dirname, resolve, sep } from "node:path";
import { DatabaseSync } from "node:sqlite";
import linuxNormal from "../../../fixtures/v2/sources/linux-normal.json" with { type: "json" };
import linuxNormalSystem from "../../../fixtures/v2/sources/linux-normal-system.json" with { type: "json" };
import { encodeFrame } from "../../../cloudflare/src/ingest/encode.ts";
import { computeDelta } from "../../../cloudflare/src/delta.ts";
import { tokenHash } from "../../../cloudflare/src/auth.ts";
import { InstallationCore } from "../../../cloudflare/src/core/installation/installation.ts";
import { nodeSqlScopes } from "../../../cloudflare/src/node/sql.ts";

const ROOT = resolve(import.meta.dirname, "../../..");
const HOST = "h_0123456789abcdef0123456789abcdef";
const NOW = 1_793_510_460_000;
const frame = readFileSync(resolve(ROOT, "fixtures/v2/frames/minimal.stb2"));
const multiFrame = readFileSync(resolve(ROOT, "fixtures/v2/frames/partial-acceptance.stb2"));
const linuxNormalFrame = readFileSync(resolve(ROOT, "fixtures/v2/frames/linux-normal.stb2"));
const linuxNormalSystemFrame = readFileSync(resolve(ROOT, "fixtures/v2/frames/linux-normal-system.stb2"));
const accepted = Buffer.from([83, 84, 65, 50, 2, 1, 0, 0]);
const duplicate = Buffer.from([83, 84, 65, 50, 2, 0, 1, 0]);
const linuxAccepted = Buffer.from("5354413202020000", "hex");
const linuxDuplicate = Buffer.from("5354413202000200", "hex");
const multiAccepted = Buffer.from("53544132020200020101808080808080801001", "hex");
const multiDuplicate = Buffer.from("53544132020002020101808080808080801001", "hex");
const scratch = realpathSync(resolve(ROOT, ".work/tmp"));
const [commandArg, pathArg, tokenPath, ...extra] = process.argv.slice(2);
const commands = ["setup", "seed", "replay", "seed-multi", "replay-multi", "linux-frame", "linux-ingest", "linux-replay", "history"] as const;
const command = commands.find(candidate => candidate === commandArg);
const acceptsSystem = command === "linux-frame" || command === "linux-ingest" || command === "linux-replay";
if (!command || !pathArg || !tokenPath || extra.length > 1 || (extra.length === 1 && extra[0] !== "--system" && extra[0] !== "--changed-system") || (extra.length > 0 && !acceptsSystem)) throw new Error("usage: oracle.ts setup|seed|replay|seed-multi|replay-multi|linux-frame|linux-ingest|linux-replay|history DB TOKEN_FILE [--system|--changed-system]");
const systemMode = extra[0] === "--system" ? "original" : extra[0] === "--changed-system" ? "changed" : undefined;
const parent = realpathSync(dirname(resolve(pathArg)));
if (parent !== scratch && !parent.startsWith(scratch + sep)) throw new Error("database must be under .work/tmp");
const path = resolve(parent, basename(pathArg));
const tokenStat = statSync(tokenPath);
if (!tokenStat.isFile() || (tokenStat.mode & 0o077) !== 0) throw new Error("token file must be private");
const token = readFileSync(tokenPath, "utf8").trim();
if (!/^nft_[A-Za-z0-9_-]{43}$/u.test(token)) throw new Error("invalid token file");
if (command === "setup") closeSync(openSync(path, "wx", 0o600));
else if (realpathSync(path) !== path) throw new Error("database must not be a symlink");

function harness(db: DatabaseSync, initialize: boolean) {
  const core = new InstallationCore({
    sql: nodeSqlScopes(db), clock: { now: () => NOW },
    scheduler: { pending: async () => null, at: async () => {} },
    operations: { invocation: () => {}, operation: () => {} }, probesServices: false
  }, { projects: () => "[]", deploymentsEnabled: () => false });
  if (initialize) core.initialize();
  return core;
}
async function provision(db: DatabaseSync) {
  db.prepare("INSERT INTO hosts (host_id, name, token_hash, created_at_ms) VALUES (?, ?, ?, ?)").run(HOST, "synthetic", await tokenHash(token), NOW);
}
async function ingest(core: InstallationCore, body: Buffer, expected: Buffer) {
  const response = await core.fetch(new Request("https://installation/ingest", { method: "POST", headers: { authorization: `Bearer ${token}`, "content-type": "application/vnd.stats.ingest.v2" }, body }));
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("content-type"), "application/vnd.stats.ingest-ack.v2");
  const actual = Buffer.from(await response.arrayBuffer());
  assert.deepEqual(actual, expected);
  return actual;
}
function linuxFrame(system?: "original" | "changed") {
  const source = system === undefined ? linuxNormal : linuxNormalSystem;
  const batch = system === "changed"
    ? { ...source, system: { ...linuxNormalSystem.system, hostname: "threadripper-replay" } }
    : source;
  const encoded = Buffer.from(encodeFrame(batch));
  if (system === undefined) assert.deepEqual(encoded, linuxNormalFrame);
  if (system === "original") assert.deepEqual(encoded, linuxNormalSystemFrame);
  return encoded;
}
async function history(core: InstallationCore) {
  const response = await core.fetch(new Request(`https://installation/hosts/${HOST}/history?range=1h&kind=summary`));
  assert.equal(response.status, 200);
  return Buffer.from(await response.arrayBuffer());
}
function rows(db: DatabaseSync) {
  return ["samples", "rollups", "rollup_pending_hours", "host_system"].map(table => db.prepare(`SELECT * FROM ${table} ORDER BY 1, 2`).all());
}
function accounting(db: DatabaseSync) {
  return ["hosts", "host_history_versions"].map(table => db.prepare(`SELECT * FROM ${table} ORDER BY 1`).all());
}
async function assertLinuxSample(core: InstallationCore) {
  const expected = linuxNormal.samples[linuxNormal.samples.length - 1];
  const previous = linuxNormal.samples[linuxNormal.samples.length - 2];
  assert.ok(expected);
  assert.ok(previous);
  const latest = await core.latest(HOST);
  assert.ok(latest);
  assert.deepEqual(latest.sample.load, expected.load);
  assert.deepEqual(latest.sample.mem, expected.mem);
  assert.deepEqual(latest.sample.disks, expected.disks);
  assert.deepEqual(latest.sample.nets, expected.nets);
  const stored = db.prepare("SELECT delta FROM samples WHERE host_id = ? AND seq = ?").get(HOST, expected.seq) as { delta: string } | undefined;
  assert.ok(stored);
  assert.deepEqual(JSON.parse(stored.delta), computeDelta(previous, expected, Number(BigInt(expected.monoMs) - BigInt(previous.monoMs))));
}
const db = new DatabaseSync(path);
try {
  if (command !== "setup") assert.equal(db.prepare("SELECT version FROM schema_version").get()?.["version"], 16);
  const core = harness(db, command === "setup");
  if (command === "setup") await provision(db);
  if (command === "seed") await ingest(core, frame, accepted);
  if (command === "seed-multi") await ingest(core, multiFrame, multiAccepted);
  if (command === "history") process.stdout.write(await history(core));
  if (command === "replay" || command === "replay-multi") {
    const batch = command === "replay" ? frame : multiFrame;
    const firstAck = command === "replay" ? accepted : multiAccepted;
    const duplicateAck = command === "replay" ? duplicate : multiDuplicate;
    const reference = new DatabaseSync(":memory:");
    try {
      const control = harness(reference, true);
      await provision(reference);
      await ingest(control, batch, firstAck);
      assert.deepEqual(rows(db), rows(reference));
      assert.deepEqual(accounting(db), accounting(reference));
      const before = await history(core);
      assert.deepEqual(before, await history(control));
      await ingest(core, batch, duplicateAck);
      await ingest(control, batch, duplicateAck);
      assert.deepEqual(rows(db), rows(reference));
      assert.deepEqual(accounting(db), accounting(reference));
      assert.deepEqual(await history(core), before);
    } finally { reference.close(); }
  }
  if (command === "linux-frame") process.stdout.write(linuxFrame(systemMode));
  else if (command === "linux-ingest") {
    process.stdout.write(await ingest(core, linuxFrame(systemMode), linuxAccepted));
    await assertLinuxSample(core);
  } else if (command === "linux-replay" && systemMode !== undefined) {
    const reference = new DatabaseSync(":memory:");
    try {
      const control = harness(reference, true);
      await provision(reference);
      await ingest(control, linuxFrame("original"), linuxAccepted);
      assert.deepEqual((await control.system(HOST))?.system, linuxNormalSystem.system);
      const changedFrame = linuxFrame("changed");
      process.stdout.write(await ingest(core, changedFrame, linuxDuplicate));
      await ingest(control, changedFrame, linuxDuplicate);
      assert.deepEqual(rows(db), rows(reference));
      assert.deepEqual(accounting(db), accounting(reference));
      assert.deepEqual((await core.system(HOST))?.system, { ...linuxNormalSystem.system, hostname: "threadripper-replay" });
      await assertLinuxSample(core);
      assert.deepEqual(await history(core), await history(control));
    } finally { reference.close(); }
  } else if (command === "linux-replay") {
    const reference = new DatabaseSync(":memory:");
    try {
      const control = harness(reference, true);
      await provision(reference);
      await ingest(control, linuxFrame(), linuxAccepted);
      assert.deepEqual(rows(db), rows(reference));
      assert.deepEqual(accounting(db), accounting(reference));
      const before = await history(core);
      assert.deepEqual(before, await history(control));
      process.stdout.write(await ingest(core, linuxFrame(), linuxDuplicate));
      await ingest(control, linuxFrame(), linuxDuplicate);
      assert.deepEqual(rows(db), rows(reference));
      assert.deepEqual(accounting(db), accounting(reference));
      assert.deepEqual(await history(core), before);
      await assertLinuxSample(core);
    } finally { reference.close(); }
  } else if (command !== "history") console.log(`${command}: ok`);
} finally { db.close(); }
