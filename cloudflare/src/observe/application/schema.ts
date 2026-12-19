import type { SnapshotPolicy } from "../../core/export/snapshot.ts";
import type { SqlStatements } from "../../core/sql.ts";
import { aggregateMeasures, measureColumns, measureDefinitions, scalarMeasures, updateMeasures } from "./measures.ts";

export const APPLICATION_ROLLUP_TABLE = "observe_application_rollups";
export const APPLICATION_SUMMARY_TABLE = "observe_application_projection";
export const APPLICATION_SNAPSHOT_POLICY: SnapshotPolicy = { derivedTables: new Set([APPLICATION_SUMMARY_TABLE]) };
export const MINUTE_MS = 60_000;
export const SECOND_MS = 1_000;
const FIELDS = [
  ["json_extract(payload, '$.operation')", "operation"],
  ["json_extract(payload, '$.outcome')", "outcome"],
  ["json_extract(payload, '$.durationMs')", "duration_ms"],
  ["CASE WHEN json_type(payload, '$.work.http_status') = 'integer' AND json_extract(payload, '$.work.http_status') BETWEEN 100 AND 599 THEN json_extract(payload, '$.work.http_status') END", "http_status"]
] as const;

const COLUMNS = "service, event_at, event_id, operation, outcome, duration_ms, http_status";
const VALUES = ["service", "event_at", "event_id", ...FIELDS.map(([expression, name]) => name === "http_status" ? `COALESCE(${expression}, 0)` : expression)];

export const PROJECT_NEW_EVENT = `INSERT INTO ${APPLICATION_SUMMARY_TABLE} (${COLUMNS}) VALUES (${VALUES.map(expression => expression.replace(/\b(service|event_at|event_id|payload)\b/gu, "NEW.$1")).join(", ")});`;
export const UNPROJECT_OLD_EVENT = `DELETE FROM ${APPLICATION_SUMMARY_TABLE} WHERE service = OLD.service AND event_at = OLD.event_at AND event_id = OLD.event_id;`;

export function createApplicationProjection(db: SqlStatements): void {
  if (hasTable(db, APPLICATION_SUMMARY_TABLE)) return;
  db.run(`CREATE TABLE ${APPLICATION_SUMMARY_TABLE} (
    service TEXT NOT NULL,
    event_at INTEGER NOT NULL,
    event_id TEXT NOT NULL,
    operation TEXT,
    outcome TEXT,
    duration_ms INTEGER,
    http_status INTEGER NOT NULL,
    PRIMARY KEY (service, event_at, event_id)
  ) WITHOUT ROWID`);
  db.run(`INSERT INTO ${APPLICATION_SUMMARY_TABLE} (${COLUMNS}) SELECT ${VALUES.join(", ")} FROM observe_external_events`);
}

const bucket = (value: string, unit: number) => `(${value} - ((${value} % ${unit} + ${unit}) % ${unit}))`;
const ROLLUP_COLUMNS = `service, resolution, bucket, operation_present, operation, ${measureColumns}`;

const addNewEvent = (unit: number) => `INSERT INTO ${APPLICATION_ROLLUP_TABLE} (${ROLLUP_COLUMNS}) SELECT NEW.service, ${unit}, ${bucket("NEW.event_at", unit)}, NEW.operation IS NOT NULL, COALESCE(NEW.operation, ''), ${scalarMeasures("NEW")} WHERE true ON CONFLICT DO UPDATE SET ${updateMeasures};`;
export const ROLL_UP_NEW_EVENT = `${addNewEvent(SECOND_MS)} ${addNewEvent(MINUTE_MS)}`;
export const DROP_OLD_EVENT_SECOND = `DELETE FROM ${APPLICATION_ROLLUP_TABLE} WHERE service = OLD.service AND resolution = ${SECOND_MS} AND bucket = ${bucket("OLD.event_at", SECOND_MS)} AND operation_present = (OLD.operation IS NOT NULL) AND operation = COALESCE(OLD.operation, '');`;

export function createApplicationRollups(db: SqlStatements): void {
  if (hasTable(db, APPLICATION_ROLLUP_TABLE)) return;
  db.run(`CREATE TABLE ${APPLICATION_ROLLUP_TABLE} (
    service TEXT NOT NULL, resolution INTEGER NOT NULL CHECK (resolution IN (1000, 60000)),
    bucket INTEGER NOT NULL, operation_present INTEGER NOT NULL CHECK (operation_present IN (0, 1)),
    operation TEXT NOT NULL, ${measureDefinitions},
    CHECK (operation_present = 1 OR operation = ''), CHECK (bucket % resolution = 0),
    PRIMARY KEY (service, resolution, bucket, operation_present, operation)
  ) WITHOUT ROWID`);
  db.run(`INSERT INTO ${APPLICATION_ROLLUP_TABLE} (${ROLLUP_COLUMNS}) SELECT service, ${SECOND_MS}, ${bucket("event_at", SECOND_MS)}, operation IS NOT NULL, COALESCE(operation, ''), ${aggregateMeasures("v")} FROM (SELECT p.*, ${scalarMeasures("p")} FROM ${APPLICATION_SUMMARY_TABLE} p) v GROUP BY service, ${bucket("event_at", SECOND_MS)}, operation`);
  db.run(`INSERT INTO ${APPLICATION_ROLLUP_TABLE} (${ROLLUP_COLUMNS}) SELECT service, ${MINUTE_MS}, ${bucket("bucket", MINUTE_MS)}, operation_present, operation, ${aggregateMeasures("v")} FROM ${APPLICATION_ROLLUP_TABLE} v WHERE resolution = ${SECOND_MS} GROUP BY service, ${bucket("bucket", MINUTE_MS)}, operation_present, operation`);
}

export function hasTable(db: SqlStatements, name: string): boolean {
  return db.rows("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", name).length > 0;
}
