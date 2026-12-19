import { initializeMaintenance, MAINTENANCE_TABLE } from "../../core/export/maintenance.ts";
import type { SqlStatements } from "../../core/sql.ts";
import { CLEANUP_BATCH, EXTERNAL_EVENT_CAP, EXTERNAL_EVENT_FAILURE_SHARE, MAX_FUTURE_SKEW_MS, RETENTION_MS } from "../core/limits.ts";
import { APPLICATION_ROLLUP_TABLE, APPLICATION_SUMMARY_TABLE, createApplicationProjection, createApplicationRollups, DROP_OLD_EVENT_SECOND, hasTable, MINUTE_MS, PROJECT_NEW_EVENT, ROLL_UP_NEW_EVENT, UNPROJECT_OLD_EVENT } from "./schema.ts";

const RETENTION_TABLE = "observe_external_retention";
const REPLACED_TRIGGERS = ["observe_projection_insert", "observe_projection_delete", "observe_projection_update", "observe_rollup_insert", "observe_rollup_delete"];
const NOT_IMPORTING = `NOT EXISTS (SELECT 1 FROM ${MAINTENANCE_TABLE} WHERE state = 'importing')`;
const bytesOf = (payload: string) => `LENGTH(CAST(${payload} AS BLOB))`;

/** The newest event time whose raw row is gone, so raw rows are complete only after it. Takes the service as its one parameter. */
export const REMOVED_THROUGH = `SELECT removed_through FROM ${RETENTION_TABLE} WHERE service = ?`;

/** Must run within the canonical store's schema transaction. */
export function upgradeApplicationState(db: SqlStatements): void {
  initializeMaintenance(db);
  createApplicationProjection(db);
  createApplicationRollups(db);
  if (!hasTable(db, RETENTION_TABLE)) createRetention(db);
  db.run("DROP INDEX IF EXISTS observe_external_events_covering");
}

function createRetention(db: SqlStatements): void {
  db.run(`CREATE TABLE ${RETENTION_TABLE} (
    service TEXT PRIMARY KEY,
    events INTEGER NOT NULL CHECK (events >= 0),
    payload_bytes INTEGER NOT NULL CHECK (payload_bytes >= 0),
    removed_through INTEGER NOT NULL
  ) WITHOUT ROWID`);
  db.run(`INSERT INTO ${RETENTION_TABLE} (service, events, payload_bytes, removed_through) SELECT service, COUNT(*), SUM(${bytesOf("payload")}), 0 FROM observe_external_events GROUP BY service`);
  for (const trigger of REPLACED_TRIGGERS) db.run(`DROP TRIGGER IF EXISTS ${trigger}`);
  db.run(`CREATE TRIGGER observe_projection_insert AFTER INSERT ON observe_external_events BEGIN ${PROJECT_NEW_EVENT} END`);
  db.run(`CREATE TRIGGER observe_projection_delete AFTER DELETE ON observe_external_events BEGIN ${UNPROJECT_OLD_EVENT} END`);
  db.run("CREATE TRIGGER observe_external_immutable BEFORE UPDATE ON observe_external_events BEGIN SELECT RAISE(ABORT, 'external events are immutable'); END");
  db.run(`CREATE TRIGGER observe_rollup_insert AFTER INSERT ON ${APPLICATION_SUMMARY_TABLE} WHEN ${NOT_IMPORTING} BEGIN ${ROLL_UP_NEW_EVENT} END`);
  db.run(`CREATE TRIGGER observe_rollup_delete AFTER DELETE ON ${APPLICATION_SUMMARY_TABLE} BEGIN ${DROP_OLD_EVENT_SECOND} END`);
  db.run(`CREATE TRIGGER observe_retention_insert AFTER INSERT ON observe_external_events WHEN ${NOT_IMPORTING} BEGIN
    INSERT INTO ${RETENTION_TABLE} (service, events, payload_bytes, removed_through) VALUES (NEW.service, 1, ${bytesOf("NEW.payload")}, 0)
    ON CONFLICT (service) DO UPDATE SET events = events + 1, payload_bytes = payload_bytes + excluded.payload_bytes; END`);
  db.run(`CREATE TRIGGER observe_retention_delete AFTER DELETE ON observe_external_events BEGIN
    UPDATE ${RETENTION_TABLE} SET events = events - 1, payload_bytes = payload_bytes - ${bytesOf("OLD.payload")}, removed_through = MAX(removed_through, OLD.event_at) WHERE service = OLD.service; END`);
}

export interface BoundedRemoval {
  readonly removed: number;
  readonly more: boolean;
}

export function evictExternalEvents(db: SqlStatements, nowMs: number): BoundedRemoval {
  const limit = EXTERNAL_EVENT_CAP.evictionsPerPass;
  const failureRows = Math.floor(EXTERNAL_EVENT_CAP.rows * EXTERNAL_EVENT_FAILURE_SHARE);
  const receivedBy = nowMs - EXTERNAL_EVENT_CAP.protectedMs;
  const eventBy = receivedBy + MAX_FUTURE_SKEW_MS;
  let removed = 0;

  const oldest = (service: string, outcome: string, max: number) => db.rows<{ event_id: string; bytes: number }>(
    `SELECT p.event_id, ${bytesOf("e.payload")} AS bytes FROM ${APPLICATION_SUMMARY_TABLE} p CROSS JOIN observe_external_events e ON e.service = p.service AND e.event_id = p.event_id
     WHERE p.service = ? AND p.event_at <= ? AND ${outcome} AND e.received_at <= ? ORDER BY p.event_at, p.event_id LIMIT ?`,
    service, eventBy, receivedBy, max
  );

  const evict = (service: string, candidates: readonly { event_id: string; bytes: number }[], excess: { rows: number; bytes: number }): number => {
    const evicted: string[] = [];
    for (const { event_id, bytes } of candidates) {
      if (excess.rows <= 0 && excess.bytes <= 0) break;
      evicted.push(event_id);
      excess.rows -= 1;
      excess.bytes -= bytes;
    }
    if (evicted.length === 0) return 0;
    db.run("DELETE FROM observe_external_events WHERE service = ? AND event_id IN (SELECT value FROM json_each(?))", service, JSON.stringify(evicted));
    return evicted.length;
  };

  // Bounded indexed probe: count at most `max` failures older than the newest
  // failure share, seeking the projection primary key in reverse. It never
  // counts all failures and returns min(failures - failureRows, max). The share
  // bounds failed rows only: a byte share would need an unbounded sum of failed
  // payload sizes, while the row bound already stops an outage from displacing
  // every success when the byte cap binds.
  const failureExcess = (service: string, max: number): number => db.rows<{ n: number }>(
    `SELECT COUNT(*) AS n FROM (SELECT 1 FROM ${APPLICATION_SUMMARY_TABLE} WHERE service = ? AND outcome IS NOT 'ok' ORDER BY event_at DESC, event_id DESC LIMIT ? OFFSET ?)`,
    service, max, failureRows
  )[0]?.n ?? 0;

  for (const { service, events, payload_bytes } of db.rows<{ service: string; events: number; payload_bytes: number }>(
    `SELECT service, events, payload_bytes FROM ${RETENTION_TABLE} WHERE events > ? OR payload_bytes > ? ORDER BY service`, EXTERNAL_EVENT_CAP.rows, EXTERNAL_EVENT_CAP.payloadBytes
  )) {
    const excess = { rows: events - EXTERNAL_EVENT_CAP.rows, bytes: payload_bytes - EXTERNAL_EVENT_CAP.payloadBytes };
    const over = () => excess.rows > 0 || excess.bytes > 0;

    // (1) Oldest failures beyond the failure share of the row cap.
    while (over() && removed < limit) {
      const excessFailures = failureExcess(service, limit - removed);
      if (excessFailures === 0) break;
      const count = evict(service, oldest(service, "p.outcome IS NOT 'ok'", excessFailures), excess);
      removed += count;
      if (count === 0) break;
    }
    if (!over()) continue;
    if (removed === limit) return { removed, more: true };

    // (2) Oldest successes.
    while (over() && removed < limit) {
      const count = evict(service, oldest(service, "p.outcome IS 'ok'", limit - removed), excess);
      removed += count;
      if (count === 0) break;
    }
    if (!over()) continue;
    if (removed === limit) return { removed, more: true };

    // (3) Oldest failures beyond any share when successes are protected or gone.
    while (over() && removed < limit) {
      const count = evict(service, oldest(service, "p.outcome IS NOT 'ok'", limit - removed), excess);
      removed += count;
      if (count === 0) break;
    }
    if (!over()) continue;
    if (removed === limit) return { removed, more: true };
  }
  return { removed, more: false };
}

export function expireMinuteRollups(db: SqlStatements, cutoff: number): BoundedRemoval {
  let removed = 0;
  for (const { service } of db.rows<{ service: string }>(`SELECT service FROM ${RETENTION_TABLE} ORDER BY service`)) {
    const expired = db.rows<{ n: number }>(
      `SELECT COUNT(*) AS n FROM (SELECT 1 FROM ${APPLICATION_ROLLUP_TABLE} WHERE service = ? AND resolution = ${MINUTE_MS} AND bucket < ? LIMIT ?)`, service, cutoff - MINUTE_MS, CLEANUP_BATCH - removed
    )[0]?.n ?? 0;
    if (expired === 0) continue;
    db.run(
      `DELETE FROM ${APPLICATION_ROLLUP_TABLE} WHERE (service, resolution, bucket, operation_present, operation) IN (
        SELECT service, resolution, bucket, operation_present, operation FROM ${APPLICATION_ROLLUP_TABLE} WHERE service = ? AND resolution = ${MINUTE_MS} AND bucket < ? ORDER BY bucket LIMIT ?)`,
      service, cutoff - MINUTE_MS, expired
    );
    removed += expired;
    if (removed === CLEANUP_BATCH) return { removed, more: true };
  }
  return { removed, more: false };
}

export function oldestMinuteRollupExpiryMs(db: SqlStatements): number | null {
  const oldest = db.rows<{ at: number | null }>(
    `SELECT MIN((SELECT MIN(bucket) FROM ${APPLICATION_ROLLUP_TABLE} r WHERE r.service = s.service AND r.resolution = ${MINUTE_MS})) AS at FROM ${RETENTION_TABLE} s`
  )[0]?.at ?? null;
  return oldest === null ? null : oldest + MINUTE_MS + RETENTION_MS + 1;
}

export function nearExternalCap(db: SqlStatements): boolean {
  return db.rows(`SELECT 1 FROM ${RETENTION_TABLE} WHERE events > ? OR payload_bytes > ? LIMIT 1`, EXTERNAL_EVENT_CAP.rows / 2, EXTERNAL_EVENT_CAP.payloadBytes / 2).length > 0;
}
