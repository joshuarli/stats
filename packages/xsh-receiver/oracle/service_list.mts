// Synthetic fixture only; the read operation invokes the production inner route.
import { lstatSync, realpathSync, statSync } from "node:fs";
import { dirname, resolve, sep } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { InstallationCore } from "../../../cloudflare/src/core/installation/installation.ts";
import { nodeSqlScopes } from "../../../cloudflare/src/node/sql.ts";

const [action, file, clock, query = ""] = process.argv.slice(2);
const scratch = realpathSync(".work/tmp");
const parent = realpathSync(dirname(file));
if (!parent.startsWith(scratch + sep) || (statSync(parent).mode & 0o077) !== 0 || resolve(file) !== parent + sep + "services.db" || !lstatSync(file).isFile() || realpathSync(file) !== file) throw new Error("fixture path required");
if (!["setup", "read"].includes(action) || !Number.isSafeInteger(Number(clock)) || (query !== "" && !query.startsWith("?"))) throw new Error("invalid fixture operation");
const db = new DatabaseSync(file, { readOnly: action === "read" });
try {
  const core = new InstallationCore({ sql: nodeSqlScopes(db), clock: { now: () => Number(clock) }, scheduler: { pending: async () => null, at: async () => {} }, operations: { invocation: () => {}, operation: () => {} }, probesServices: false }, { projects: () => "[]", deploymentsEnabled: () => false });
  if (action === "setup") core.initialize();
  else {
    const response = await core.fetch(new Request(`http://127.0.0.1/services${query}`));
    process.stdout.write(JSON.stringify({ status: response.status, media: response.headers.get("content-type"), body: await response.json() }));
  }
} finally { db.close(); }
