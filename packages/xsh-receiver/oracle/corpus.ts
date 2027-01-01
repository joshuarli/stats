import { readFileSync, realpathSync, statSync } from "node:fs";
import { resolve, sep } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { InstallationCore } from "../../../cloudflare/src/core/installation/installation.ts";
import { nodeSqlScopes } from "../../../cloudflare/src/node/sql.ts";

const [command, databaseArg, tokenArg, nameArg] = process.argv.slice(2);
const names = ["gpu-power", "linux-power", "services", "services-boundaries", "block-histogram"] as const;
const name = names.find(candidate => candidate === nameArg);
if ((command !== "frame" && command !== "ingest") || !databaseArg || !tokenArg || !name) throw new Error("invalid corpus request");
const root = resolve(import.meta.dirname, "../../..");
const scratch = realpathSync(resolve(root, ".work/tmp"));
const database = realpathSync(databaseArg);
if (!database.startsWith(scratch + sep) || !realpathSync(tokenArg).startsWith(scratch + sep)) throw new Error("fixture paths must be under .work/tmp");
const stat = statSync(tokenArg);
if (!stat.isFile() || (stat.mode & 0o077) !== 0) throw new Error("token file must be private");
const token = readFileSync(tokenArg, "utf8").trim();
if (!/^nft_[A-Za-z0-9_-]{43}$/u.test(token)) throw new Error("invalid token file");
const frame = readFileSync(resolve(root, `fixtures/v2/frames/${name}.stb2`));
if (command === "frame") {
  process.stdout.write(frame);
} else {
  const db = new DatabaseSync(database);
  try {
    const core = new InstallationCore({
      sql: nodeSqlScopes(db), clock: { now: () => 1_793_510_460_000 },
      scheduler: { pending: async () => null, at: async () => {} },
      operations: { invocation: () => {}, operation: () => {} }, probesServices: false
    }, { projects: () => "[]", deploymentsEnabled: () => false });
    const response = await core.fetch(new Request("https://installation/ingest", {
      method: "POST", headers: { authorization: `Bearer ${token}`, "content-type": "application/vnd.stats.ingest.v2" }, body: frame
    }));
    if (response.status !== 200 || response.headers.get("content-type") !== "application/vnd.stats.ingest-ack.v2") throw new Error(`unexpected Node response ${response.status}: ${await response.text()}`);
    process.stdout.write(Buffer.from(await response.arrayBuffer()));
  } finally { db.close(); }
}
