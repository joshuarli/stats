import type { SnapshotPolicy } from "../../core/export/snapshot.ts";
import type { SqlStatements } from "../../core/sql.ts";
import type { ApplicationTotals } from "./telemetry.ts";

export const APPLICATION_ROLLUP_TABLE = "observe_application_rollups";
export const APPLICATION_SUMMARY_TABLE = "observe_application_projection";
export const FRAME_DIGEST_TABLE = "observe_frame_digests";
const FRAME_DIGEST_TRIGGERS = ["observe_frame_digest_insert", "observe_frame_digest_delete"] as const;
export const APPLICATION_SNAPSHOT_POLICY: SnapshotPolicy = { derivedTables: new Set([APPLICATION_SUMMARY_TABLE, FRAME_DIGEST_TABLE]) };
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

const measures = [
  ["events", "1", "SUM"],
  ["failed", "outcome <> 'ok'", "SUM"],
  ["cancelled", "outcome = 'cancelled'", "SUM"],
  ["requests", "http_status IS NOT NULL", "SUM"],
  ["requestDurationMsSum", "CASE WHEN http_status IS NOT NULL THEN duration_ms ELSE 0 END", "SUM"],
  ["requestDurationMsMax", "CASE WHEN http_status IS NOT NULL THEN duration_ms ELSE 0 END", "MAX"],
  ["status2xx", "CASE WHEN http_status BETWEEN 200 AND 299 THEN 1 ELSE 0 END", "SUM"],
  ["status3xx", "CASE WHEN http_status BETWEEN 300 AND 399 THEN 1 ELSE 0 END", "SUM"],
  ["status4xx", "CASE WHEN http_status BETWEEN 400 AND 499 THEN 1 ELSE 0 END", "SUM"],
  ["status5xx", "CASE WHEN http_status BETWEEN 500 AND 599 THEN 1 ELSE 0 END", "SUM"],
  ["durationMsSum", "duration_ms", "SUM"],
  ["durationMsMax", "duration_ms", "MAX"],
  ["firstAtMs", "event_at", "MIN"],
  ["lastAtMs", "event_at", "MAX"]
] as const satisfies readonly (readonly [keyof ApplicationTotals, string, "SUM" | "MIN" | "MAX"])[];

const column = (name: string) => name.replace(/[A-Z]/gu, letter => `_${letter.toLowerCase()}`);
export const measureColumns = measures.map(([name]) => column(name)).join(", ");
const measureDefinitions = measures.map(([name]) => `${column(name)} INTEGER${name === "events" ? " NOT NULL CHECK (events > 0)" : ""}`).join(", ");
export function scalarMeasures(alias: string): string {
  return measures.map(([name, expression]) => `${expression.replace(/\b(event_at|duration_ms|outcome|http_status)\b/gu, field => field === "http_status" ? `NULLIF(${alias}.http_status, 0)` : `${alias}.${field}`)} AS ${column(name)}`).join(", ");
}
export function aggregateMeasures(alias: string, names: readonly (keyof ApplicationTotals)[] = measures.map(([name]) => name)): string {
  return measures.filter(([name]) => names.includes(name)).map(([name, , aggregate]) => `${aggregate}(${alias}.${column(name)}) AS ${name}`).join(", ");
}
const updateMeasures = measures.map(([name, , aggregate]) => `${column(name)} = CASE WHEN ${column(name)} IS NULL THEN excluded.${column(name)} WHEN excluded.${column(name)} IS NULL THEN ${column(name)} ELSE ${aggregate === "SUM" ? `${column(name)} + excluded.${column(name)}` : `${aggregate}(${column(name)}, excluded.${column(name)})`} END`).join(", ");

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

const frameField = (row: string, path: string): string => `json_extract(${row}.payload, '${path}')`;

/** What `observe_frame_digests.digest` holds, in this order: the header coverage compares and each operation's counts and durations merged by success, with the cancelled part of the unsuccessful count at index 5. */
export type FrameDigestTuple = readonly [
  startedAtMs: number, final: 0 | 1, totalRecorded: number, totalFailed: number, overflowSeries: number, overflowCount: number, overflowFailed: number,
  operations: readonly (readonly [operation: string, success: 0 | 1, count: number, durationMsSum: number, durationMsMax: number, cancelled: number])[]
];

const DIGEST_CANCELLED = "SUM(CASE WHEN json_extract(s.value, '$.outcome') = 'cancelled' THEN json_extract(s.value, '$.count') ELSE 0 END) AS cancelled";

/** One frame's digest row; `row` names the frame row it reads: NEW in the insert trigger, the table itself in the backfill. */
const frameDigest = (row: string): string => `SELECT ${row}.service, ${row}.from_ms, ${row}.producer_id, ${row}.sequence, ${row}.to_ms, json_array(
  ${frameField(row, "$.producer.startedAtMs")}, ${frameField(row, "$.final")}, ${frameField(row, "$.totals.recorded")}, ${frameField(row, "$.totals.failed")},
  ${frameField(row, "$.overflow.series")}, ${frameField(row, "$.overflow.count")}, ${frameField(row, "$.overflow.failed")},
  json((SELECT json_group_array(json_array(operation, success, count, duration_ms_sum, duration_ms_max, cancelled)) FROM (
    SELECT json_extract(s.value, '$.operation') AS operation, json_extract(s.value, '$.outcome') = 'ok' AS success, SUM(json_extract(s.value, '$.count')) AS count,
      SUM(json_extract(s.value, '$.durationMsSum')) AS duration_ms_sum, MAX(json_extract(s.value, '$.durationMsMax')) AS duration_ms_max, ${DIGEST_CANCELLED}
    FROM json_each(${row}.payload, '$.series') s GROUP BY 1, 2))))`;
const DIGEST_COLUMNS = "service, from_ms, producer_id, sequence, to_ms, digest";

/**
 * Keeps one narrow row per stored frame, in time order, so the aggregate read never parses a frame.
 * Derived from the frame in the insert's own statement, and removed with it. A missing table, trigger or cancellation column rebuilds all three, inside the upgrade transaction.
 */
export function createFrameDigests(db: SqlStatements): void {
  const present = db.rows("SELECT 1 FROM sqlite_master WHERE name IN (?, ?, ?)", FRAME_DIGEST_TABLE, ...FRAME_DIGEST_TRIGGERS);
  const current = db.rows<{ sql: string | null }>("SELECT sql FROM sqlite_master WHERE type = 'trigger' AND name = ?", FRAME_DIGEST_TRIGGERS[0])[0]?.sql?.includes("AS cancelled") === true;
  if (present.length === FRAME_DIGEST_TRIGGERS.length + 1 && current) return;
  for (const trigger of FRAME_DIGEST_TRIGGERS) db.run(`DROP TRIGGER IF EXISTS ${trigger}`);
  db.run(`DROP TABLE IF EXISTS ${FRAME_DIGEST_TABLE}`);
  db.run(`CREATE TABLE ${FRAME_DIGEST_TABLE} (
    service TEXT NOT NULL, from_ms INTEGER NOT NULL, producer_id TEXT NOT NULL, sequence INTEGER NOT NULL, to_ms INTEGER NOT NULL, digest TEXT NOT NULL,
    PRIMARY KEY (service, from_ms, producer_id, sequence)
  ) WITHOUT ROWID`);
  db.run(`CREATE TRIGGER observe_frame_digest_insert AFTER INSERT ON observe_interval_frames BEGIN INSERT INTO ${FRAME_DIGEST_TABLE} (${DIGEST_COLUMNS}) ${frameDigest("NEW")}; END`);
  db.run(`CREATE TRIGGER observe_frame_digest_delete AFTER DELETE ON observe_interval_frames BEGIN DELETE FROM ${FRAME_DIGEST_TABLE} WHERE service = OLD.service AND from_ms = OLD.from_ms AND producer_id = OLD.producer_id AND sequence = OLD.sequence; END`);
  db.run(`INSERT INTO ${FRAME_DIGEST_TABLE} (${DIGEST_COLUMNS}) ${frameDigest("observe_interval_frames")} FROM observe_interval_frames`);
}

export function hasTable(db: SqlStatements, name: string): boolean {
  return db.rows("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", name).length > 0;
}
