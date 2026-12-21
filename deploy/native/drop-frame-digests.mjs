import { existsSync, readdirSync } from "node:fs";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";

const usage = "usage: STATS_DATA_DIR=DIR node drop-frame-digests.mjs";
const STATEMENTS = [
  "DROP TRIGGER IF EXISTS observe_frame_digest_insert",
  "DROP TRIGGER IF EXISTS observe_frame_digest_delete",
  "DROP TABLE IF EXISTS observe_frame_digests",
];
const PRESENT = "SELECT name FROM sqlite_master WHERE name IN ('observe_frame_digest_insert', 'observe_frame_digest_delete', 'observe_frame_digests') ORDER BY name";

function stores(dataDir) {
  const installation = join(dataDir, "stats.sqlite");
  const observed = `${installation}.observe`;
  const found = existsSync(installation) ? [installation] : [];
  if (existsSync(observed)) for (const file of readdirSync(observed).sort()) if (file.endsWith(".sqlite")) found.push(join(observed, file));
  return found;
}

function main() {
  const dataDir = process.env.STATS_DATA_DIR ?? "";
  if (dataDir === "" || process.argv.length > 2) { console.error(usage); return 2; }
  const open = [];
  try {
    for (const path of stores(dataDir)) {
      const db = new DatabaseSync(path);
      open.push({ path, db });
      try {
        db.exec("PRAGMA locking_mode = EXCLUSIVE; BEGIN IMMEDIATE");
      } catch {
        console.error(`drop-frame-digests: ${path} is in use; stop the server first`);
        return 2;
      }
    }
    const report = open.map(({ path, db }) => {
      const dropped = db.prepare(PRESENT).all().map(row => row.name);
      for (const statement of STATEMENTS) db.exec(statement);
      return { store: path, dropped };
    });
    for (const { db } of open) db.exec("COMMIT");
    for (const entry of report) console.log(JSON.stringify({ event: "frame_digests_dropped", ...entry }));
    return 0;
  } catch (error) {
    console.error(`drop-frame-digests: ${error.message}`);
    for (const { db } of open) try { db.exec("ROLLBACK"); } catch { /* closed below */ }
    return 1;
  } finally {
    for (const { db } of open) db.close();
  }
}

process.exitCode = main();
