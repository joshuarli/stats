import { readFileSync, realpathSync, statSync } from "node:fs";
import { basename, dirname, resolve, sep } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { encodeFrame } from "../../../cloudflare/src/ingest/encode.ts";
import { InstallationCore } from "../../../cloudflare/src/core/installation/installation.ts";
import { nodeSqlScopes } from "../../../cloudflare/src/node/sql.ts";
import type { OperationSummary } from "../../../cloudflare/src/observe/producer/channel.ts";

const ROOT = resolve(import.meta.dirname, "../../..");
const SCRATCH = realpathSync(resolve(ROOT, ".work/tmp"));
const [commandArg, databaseArg, tokenArg, scenarioArg, nowArg, ...extra] = process.argv.slice(2);
const command = (["frame", "send"] as const).find(value => value === commandArg);
const scenario = (["accept", "reject", "old", "conflict", "malformed", "mixed"] as const).find(value => value === scenarioArg);
if (!command || !databaseArg || !tokenArg || !scenario || !nowArg || extra.length !== 0) throw new Error("invalid fixture arguments");
const parent = realpathSync(dirname(resolve(databaseArg)));
if (parent !== SCRATCH && !parent.startsWith(SCRATCH + sep)) throw new Error("database must be in scratch");
const database = resolve(parent, basename(databaseArg));
if (realpathSync(database) !== database) throw new Error("invalid database path");
const tokenPath = realpathSync(tokenArg);
const tokenStat = statSync(tokenPath);
if (tokenPath !== resolve(parent, "token") || !tokenStat.isFile() || (tokenStat.mode & 0o077) !== 0) throw new Error("token must be a private fixture file");
const token = readFileSync(tokenPath, "utf8").trim();
if (!/^nft_a{43}$/u.test(token)) throw new Error("expected synthetic token");
const now = Number(nowArg);
if (!Number.isSafeInteger(now)) throw new Error("invalid clock");
const base = { seq: "1", atMs: "1793510460000", monoMs: "1", cpuCount: 8, uptimeMs: "10" };
const sample = scenario === "reject" ? { ...base, seq: "9", atMs: String(now + 300001) }
  : scenario === "old" ? { ...base, seq: "8", atMs: String(now - 172800001) }
  : scenario === "conflict" ? { ...base, uptimeMs: "11" } : base;
const body = scenario === "malformed" ? Buffer.from("broken") : Buffer.from(encodeFrame({
  hostId: "h_0123456789abcdef0123456789abcdef", bootId: "3f2a9c1e-8b7d-4c6a-9e5f-1a2b3c4d5e6f", samples: scenario === "mixed" ? [sample, { ...base, seq: "9", atMs: String(now + 300001) }] : [sample],
}));
if (command === "frame") process.stdout.write(body);
else if (command === "send") {
  const db = new DatabaseSync(database);
  try {
    const operations: OperationSummary[] = [];
    const core = new InstallationCore({ sql: nodeSqlScopes(db), clock: { now: () => now },
      scheduler: { pending: async () => null, at: async () => {} },
      operations: { invocation: () => {}, operation: value => operations.push(value) }, probesServices: false,
    }, { projects: () => "[]", deploymentsEnabled: () => false });
    const response = await core.fetch(new Request("https://installation/ingest", {
      method: "POST", headers: { authorization: `Bearer ${token}`, "content-type": "application/vnd.stats.ingest.v2" }, body,
    }));
    const raw = Buffer.from(await response.arrayBuffer());
    process.stdout.write(JSON.stringify({ status: response.status, body: raw.toString("hex"), text: response.status === 200 ? null : raw.toString("utf8"), retryAfter: response.headers.get("retry-after"), operations }));
  } finally { db.close(); }
} else throw new Error("unknown fixture command");
