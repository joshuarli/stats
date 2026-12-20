import { initializeMaintenance, MAINTENANCE_TABLE } from "../../core/export/maintenance.ts";
import type { SqlStatements } from "../../core/sql.ts";
import { CLEANUP_BATCH, EXTERNAL_EVENT_CAP, INTERVAL_FRAME_CAP, MAX_FUTURE_SKEW_MS, RETENTION_MS } from "../core/limits.ts";
import { APPLICATION_ROLLUP_TABLE, APPLICATION_SUMMARY_TABLE, createApplicationProjection, createApplicationRollups, createFrameDigests, DROP_OLD_EVENT_SECOND, hasTable, MINUTE_MS, PROJECT_NEW_EVENT, ROLL_UP_NEW_EVENT, UNPROJECT_OLD_EVENT } from "./schema.ts";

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
  createFrameDigests(db);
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
  const receivedBy = nowMs - EXTERNAL_EVENT_CAP.protectedMs;
  let removed = 0;
  for (const { service, events, payload_bytes } of db.rows<{ service: string; events: number; payload_bytes: number }>(
    `SELECT service, events, payload_bytes FROM ${RETENTION_TABLE} WHERE events > ? OR payload_bytes > ? ORDER BY service`, EXTERNAL_EVENT_CAP.rows, EXTERNAL_EVENT_CAP.payloadBytes
  )) {
    let excessRows = events - EXTERNAL_EVENT_CAP.rows, excessBytes = payload_bytes - EXTERNAL_EVENT_CAP.payloadBytes;
    const failuresOverShare = db.rows<{ n: number }>(
      `SELECT COUNT(*) AS n FROM (SELECT 1 FROM ${APPLICATION_SUMMARY_TABLE} WHERE service = ? AND outcome IS NOT 'ok' ORDER BY event_at DESC, event_id DESC LIMIT ? OFFSET ?)`,
      service, limit - removed, EXTERNAL_EVENT_CAP.failedRows
    )[0]?.n ?? 0;
    for (const [outcome, most] of [["p.outcome IS NOT 'ok'", failuresOverShare], ["p.outcome IS 'ok'", limit], ["p.outcome IS NOT 'ok'", limit]] as const) {
      if (most === 0) continue;
      const oldest = db.rows<{ event_id: string; bytes: number }>(
        `SELECT p.event_id, ${bytesOf("e.payload")} AS bytes FROM ${APPLICATION_SUMMARY_TABLE} p CROSS JOIN observe_external_events e ON e.service = p.service AND e.event_id = p.event_id
         WHERE p.service = ? AND p.event_at <= ? AND ${outcome} AND e.received_at <= ? ORDER BY p.event_at, p.event_id LIMIT ?`,
        service, receivedBy + MAX_FUTURE_SKEW_MS, receivedBy, Math.min(most, limit - removed)
      );
      const evicted: string[] = [];
      for (const { event_id, bytes } of oldest) {
        if (excessRows <= 0 && excessBytes <= 0) break;
        evicted.push(event_id);
        excessRows -= 1;
        excessBytes -= bytes;
      }
      db.run("DELETE FROM observe_external_events WHERE service = ? AND event_id IN (SELECT value FROM json_each(?))", service, JSON.stringify(evicted));
      removed += evicted.length;
      if (excessRows <= 0 && excessBytes <= 0) break;
      if (removed === limit) return { removed, more: true };
    }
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

export function evictIntervalFrames(db: SqlStatements, nowMs: number): BoundedRemoval {
  const limit = INTERVAL_FRAME_CAP.evictionsPerPass;
  const receivedBy = nowMs - INTERVAL_FRAME_CAP.protectedMs;
  let removed = 0;
  const over = db.rows<{ service: string; frames: number; payload_bytes: number }>(
    `SELECT service, COUNT(*) AS frames, COALESCE(SUM(payload_bytes), 0) AS payload_bytes
     FROM observe_interval_frames GROUP BY service HAVING frames > ? OR COALESCE(SUM(payload_bytes), 0) > ? ORDER BY service`,
    INTERVAL_FRAME_CAP.rows, INTERVAL_FRAME_CAP.payloadBytes
  );
  for (const { service, frames, payload_bytes } of over) {
    let excessRows = frames - INTERVAL_FRAME_CAP.rows;
    let excessBytes = payload_bytes - INTERVAL_FRAME_CAP.payloadBytes;
    if (excessRows <= 0 && excessBytes <= 0) continue;
    const candidates = db.rows<{ producer_id: string; sequence: number; bytes: number }>(
      `SELECT producer_id, sequence, payload_bytes AS bytes FROM observe_interval_frames
       WHERE service = ? AND received_at <= ? ORDER BY to_ms, received_at, producer_id, sequence LIMIT ?`,
      service, receivedBy, limit - removed
    );
    const chosen: [string, number][] = [];
    for (const row of candidates) {
      if (excessRows <= 0 && excessBytes <= 0) break;
      chosen.push([row.producer_id, row.sequence]);
      excessRows -= 1;
      excessBytes -= row.bytes;
    }
    if (chosen.length > 0) {
      db.run(
        `DELETE FROM observe_interval_frames WHERE service = ? AND (producer_id, sequence) IN (SELECT json_extract(value, '$[0]'), json_extract(value, '$[1]') FROM json_each(?))`,
        service, JSON.stringify(chosen)
      );
      removed += chosen.length;
    }
    if (removed >= limit && (excessRows > 0 || excessBytes > 0)) return { removed, more: true };
  }
  return { removed, more: false };
}

export function nearIntervalFrameCap(db: SqlStatements): boolean {
  return db.rows(
    `SELECT service FROM observe_interval_frames GROUP BY service HAVING COUNT(*) > ? OR COALESCE(SUM(payload_bytes), 0) > ? LIMIT 1`,
    INTERVAL_FRAME_CAP.rows / 2, INTERVAL_FRAME_CAP.payloadBytes / 2
  ).length > 0;
}

export function nearExternalCap(db: SqlStatements): boolean {
  return db.rows(`SELECT 1 FROM ${RETENTION_TABLE} WHERE events > ? OR payload_bytes > ? LIMIT 1`, EXTERNAL_EVENT_CAP.rows / 2, EXTERNAL_EVENT_CAP.payloadBytes / 2).length > 0;
}
