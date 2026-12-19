import type { SqlDatabase } from "../sql.ts";

export const MAINTENANCE_TABLE = "stats_maintenance";
export const IMPORT_TABLE = "stats_import";

export function initializeMaintenance(sql: Pick<SqlDatabase, "run">): void {
  sql.run(`CREATE TABLE IF NOT EXISTS ${MAINTENANCE_TABLE} (id INTEGER PRIMARY KEY CHECK (id = 1), state TEXT NOT NULL CHECK (state IN ('fenced', 'importing'))) STRICT`);
  sql.run(`CREATE TABLE IF NOT EXISTS ${IMPORT_TABLE} (table_name TEXT PRIMARY KEY, manifest TEXT NOT NULL, rows INTEGER NOT NULL) STRICT`);
}
