import { MINUTE_RETENTION_MS } from "../../limits.ts";
import type { ServiceProbeResult } from "../../projects/service-probes.ts";
import type { SqlDatabase } from "../sql.ts";

/** Rows kept per service; a service that flaps faster loses its oldest changes first. */
export const MAX_PROBE_TRANSITIONS = 200;
export const PROBE_TRANSITION_RETENTION_MS = MINUTE_RETENTION_MS;
const PURGE_BATCH = 1000;

export type ProbeTransitionStatus = ServiceProbeResult["status"];

/** The state a service's health probe entered, and when the probe saw it. */
export interface ProbeTransition {
  readonly atMs: number;
  readonly status: ProbeTransitionStatus;
  readonly httpStatus: number | null;
  readonly reason: string | null;
}

export interface ServiceProbeTransitions {
  readonly service: string;
  readonly retentionMs: number;
  readonly limit: number;
  /** Newest first. The oldest row is the oldest kept: the state in force at the start of the kept history, not necessarily a change. */
  readonly transitions: readonly ProbeTransition[];
}

type Entered = Pick<ServiceProbeResult, "status" | "httpStatus" | "reason" | "atMs">;

/**
 * Records `result` when its status, HTTP status or reason differs from the last recorded state, or when none is recorded yet.
 * A clock that steps back onto the time of an existing row keeps that earlier row.
 */
export function recordProbeTransition(sql: SqlDatabase, service: string, result: Entered): void {
  const last = sql.rows<{ status: ProbeTransitionStatus; http_status: number | null; reason: string | null }>(
    "SELECT status, http_status, reason FROM service_probe_transitions WHERE service = ? ORDER BY rowid DESC LIMIT 1", service
  )[0];
  if (last?.status === result.status && last.http_status === result.httpStatus && last.reason === result.reason) return;
  sql.run("INSERT OR IGNORE INTO service_probe_transitions (service, at_ms, status, http_status, reason) VALUES (?, ?, ?, ?, ?)", service, result.atMs, result.status, result.httpStatus, result.reason);
  sql.run(
    "DELETE FROM service_probe_transitions WHERE service = ? AND at_ms NOT IN (SELECT at_ms FROM service_probe_transitions WHERE service = ? ORDER BY at_ms DESC LIMIT ?)",
    service, service, MAX_PROBE_TRANSITIONS
  );
}

/** Drops transitions older than retention but keeps each service's newest row at or before the cutoff, which is the state in force when the retained window starts. */
export function purgeProbeTransitions(sql: SqlDatabase, now: number): void {
  const cutoff = now - PROBE_TRANSITION_RETENTION_MS;
  sql.run(
    `DELETE FROM service_probe_transitions WHERE rowid IN (
       SELECT t.rowid FROM service_probe_transitions t
       WHERE t.at_ms < ? AND t.at_ms < (SELECT MAX(u.at_ms) FROM service_probe_transitions u WHERE u.service = t.service AND u.at_ms <= ?) LIMIT ?)`,
    cutoff, cutoff, PURGE_BATCH
  );
}

export function readProbeTransitions(sql: SqlDatabase, service: string): ServiceProbeTransitions {
  const rows = sql.rows<{ at_ms: number; status: ProbeTransitionStatus; http_status: number | null; reason: string | null }>(
    "SELECT at_ms, status, http_status, reason FROM service_probe_transitions WHERE service = ? ORDER BY at_ms DESC LIMIT ?", service, MAX_PROBE_TRANSITIONS
  );
  return {
    service, retentionMs: PROBE_TRANSITION_RETENTION_MS, limit: MAX_PROBE_TRANSITIONS,
    transitions: rows.map(row => ({ atMs: row.at_ms, status: row.status, httpStatus: row.http_status, reason: row.reason }))
  };
}

function fail(what: string): never {
  throw new Error(`invalid probe transitions: ${what}`);
}

export function decodeProbeTransitions(value: unknown, service: string): ServiceProbeTransitions {
  if (typeof value !== "object" || value === null) fail("not an object");
  const item = value as Record<string, unknown>;
  if (item["service"] !== service || !Array.isArray(item["transitions"])) fail("service mismatch");
  const integer = (field: unknown, what: string): number => typeof field === "number" && Number.isSafeInteger(field) && field >= 0 ? field : fail(what);
  const transitions = (item["transitions"] as unknown[]).slice(0, MAX_PROBE_TRANSITIONS).map((raw): ProbeTransition => {
    const row = typeof raw === "object" && raw !== null ? raw as Record<string, unknown> : fail("row");
    const status = row["status"];
    if (status !== "ok" && status !== "degraded" && status !== "down") fail("status");
    const httpStatus = row["httpStatus"];
    const reason = row["reason"];
    if (reason !== null && (typeof reason !== "string" || reason.length > 64)) fail("reason");
    return { atMs: integer(row["atMs"], "time"), status, httpStatus: httpStatus === null ? null : integer(httpStatus, "http status"), reason };
  });
  return { service, retentionMs: integer(item["retentionMs"], "retention"), limit: integer(item["limit"], "limit"), transitions };
}
