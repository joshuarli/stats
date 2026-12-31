import assert from "node:assert/strict";
import { closeSync, openSync, readFileSync, realpathSync, statSync } from "node:fs";
import { basename, dirname, resolve, sep } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { tokenHash } from "../../../cloudflare/src/auth.ts";
import { InstallationCore } from "../../../cloudflare/src/core/installation/installation.ts";
import { nodeSqlScopes } from "../../../cloudflare/src/node/sql.ts";

const ROOT = resolve(import.meta.dirname, "../../..");
const HOST = "h_0123456789abcdef0123456789abcdef";
const NOW = 1_793_510_460_000;
const frame = readFileSync(resolve(ROOT, "fixtures/v2/frames/minimal.stb2"));
const accepted = Buffer.from([83, 84, 65, 50, 2, 1, 0, 0]);
const duplicate = Buffer.from([83, 84, 65, 50, 2, 0, 1, 0]);
const scratch = realpathSync(resolve(ROOT, ".work/tmp"));
const [command, pathArg, tokenPath, ...extra] = process.argv.slice(2);
if (!command || !pathArg || !tokenPath || extra.length || !["setup", "seed", "replay"].includes(command)) throw new Error("usage: oracle.ts setup|seed|replay DB TOKEN_FILE");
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
async function ingest(core: InstallationCore, expected: Buffer) {
  const response = await core.fetch(new Request("https://installation/ingest", { method: "POST", headers: { authorization: `Bearer ${token}`, "content-type": "application/vnd.stats.ingest.v2" }, body: frame }));
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("content-type"), "application/vnd.stats.ingest-ack.v2");
  assert.deepEqual(Buffer.from(await response.arrayBuffer()), expected);
}
async function history(core: InstallationCore) {
  const response = await core.fetch(new Request(`https://installation/hosts/${HOST}/history?range=1h&kind=summary`));
  assert.equal(response.status, 200);
  return Buffer.from(await response.arrayBuffer());
}
function rows(db: DatabaseSync) {
  return ["samples", "rollups", "rollup_pending_hours", "host_system"].map(table => db.prepare(`SELECT * FROM ${table} ORDER BY 1, 2`).all());
}
const db = new DatabaseSync(path);
try {
  if (command !== "setup") assert.equal(db.prepare("SELECT version FROM schema_version").get()?.["version"], 16);
  const core = harness(db, command === "setup");
  if (command === "setup") await provision(db);
  if (command === "seed") await ingest(core, accepted);
  if (command === "replay") {
    const reference = new DatabaseSync(":memory:");
    try {
      const control = harness(reference, true);
      await provision(reference);
      await ingest(control, accepted);
      assert.deepEqual(rows(db), rows(reference));
      const before = await history(core);
      assert.deepEqual(before, await history(control));
      await ingest(core, duplicate);
      assert.deepEqual(rows(db), rows(reference));
      assert.deepEqual(await history(core), before);
    } finally { reference.close(); }
  }
  console.log(`${command}: ok`);
} finally { db.close(); }
