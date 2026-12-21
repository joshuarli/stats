import type { SqlStatements } from "../../core/sql.ts";
import { REMOVED_THROUGH } from "./retention.ts";
import { aggregateMeasures, APPLICATION_ROLLUP_TABLE, APPLICATION_SUMMARY_TABLE, FRAME_DIGEST_TABLE, measureColumns, MINUTE_MS, scalarMeasures, SECOND_MS } from "./schema.ts";
import { MAX_SUMMARY_BUCKETS, RETENTION_MS } from "../core/limits.ts";
import { eventWindow, OPEN_ISSUES, readFrameDigests, type ExternalOperationsWindow, type ExternalOperationTotals } from "../core/store.ts";
import { PROVENANCE, type ExternalEvent, type ExternalEventRecord, type ExternalFilter, type FrameDigestRecord } from "../ingest/model.ts";
import { evaluateFrameSide, frameCoverageSummary, type FrameEventEvidenceItem } from "../ingest/frames.ts";

export interface ApplicationTotals {
  readonly events: number;
  readonly failed: number;
  readonly cancelled: number;
  readonly requests: number;
  readonly requestDurationMsSum: number;
  readonly requestDurationMsMax: number;
  readonly status2xx: number;
  readonly status3xx: number;
  readonly status4xx: number;
  readonly status5xx: number;
  readonly durationMsSum: number;
  readonly durationMsMax: number;
  readonly firstAtMs: number;
  readonly lastAtMs: number;
}

export interface ApplicationSummary {
  readonly provenance: "application";
  readonly fromMs: number;
  readonly toMs: number;
  readonly stepMs: number;
  readonly totals: ApplicationTotals | null;
  readonly openIssues: number;
  readonly buckets: readonly (ApplicationTotals & { readonly atMs: number })[];
  readonly operations: readonly (ApplicationTotals & { readonly operation: string })[];
  readonly moreOperations: boolean;
}

export interface ApplicationTelemetry extends ApplicationSummary {
  readonly recent: readonly ExternalEventRecord[];
  readonly moreRecent: boolean;
}

export interface ApplicationSummaryRead {
  readonly data: ApplicationSummary;
  readonly queryMs: number;
  readonly issuesMs: number;
  readonly readMs: number;
}

interface ReadClock {
  readonly now: () => number;
  queryMs: number;
  issuesMs: number;
}

export type SummaryInterval = readonly [resolution: 0 | typeof SECOND_MS | typeof MINUTE_MS, fromMs: number, toMs: number, bucketAtMs: number];
const SUMMARY_RESOLUTIONS = [MINUTE_MS, SECOND_MS] as const;
// SQLite-backed Durable Objects allow 100 bound parameters: https://developers.cloudflare.com/durable-objects/platform/limits/
const RANGES = `ranges AS MATERIALIZED (
      SELECT json_extract(value, '$[0]') AS resolution, json_extract(value, '$[1]') AS lo, json_extract(value, '$[2]') AS hi, json_extract(value, '$[3]') AS atMs FROM json_each(?)
    )`;
const RANGE_EVENTS = `SELECT r.atMs, CASE WHEN v.operation_present = 1 THEN v.operation END AS operation, ${measureColumns.split(", ").map(name => `v.${name}`).join(", ")}
      FROM ranges r CROSS JOIN ${APPLICATION_ROLLUP_TABLE} v WHERE r.resolution IN (1000, 60000) AND v.service = ? AND v.resolution = r.resolution AND v.bucket >= r.lo AND v.bucket < r.hi
      UNION ALL
      SELECT r.atMs, p.operation, ${scalarMeasures("p")} FROM ranges r CROSS JOIN ${APPLICATION_SUMMARY_TABLE} p WHERE r.resolution = 0 AND p.service = ? AND p.event_at >= r.lo AND p.event_at < r.hi`;
const SUMMARY_SQL = `SELECT * FROM (WITH ${RANGES}, events AS MATERIALIZED (${RANGE_EVENTS}), buckets AS (
      SELECT 0 AS kind, atMs, NULL AS operation, ${aggregateMeasures("events")} FROM events GROUP BY atMs
    ), operations AS (
      SELECT 1 AS kind, NULL AS atMs, operation, ${aggregateMeasures("events")} FROM events GROUP BY operation ORDER BY events DESC, operation LIMIT 21
    ) SELECT * FROM buckets UNION ALL SELECT * FROM operations) ORDER BY kind, atMs, events DESC, operation`;
export const OPERATIONS_SQL = `SELECT * FROM (WITH ${RANGES} SELECT operation, ${aggregateMeasures("events", ["events", "failed", "durationMsSum", "durationMsMax", "firstAtMs", "lastAtMs"])} FROM (${RANGE_EVENTS}) events GROUP BY operation) ORDER BY events DESC, operation`;

type SummaryRow = ApplicationTotals & (
  | { readonly kind: 0; readonly atMs: number; readonly operation: null }
  | { readonly kind: 1; readonly atMs: null; readonly operation: string }
);

function checked(row: ApplicationTotals): ApplicationTotals {
  for (const value of Object.values(row)) {
    if (typeof value === "number" && (!Number.isSafeInteger(value) || value < 0)) throw new RangeError("application telemetry exceeds exact numeric bounds");
  }
  return row;
}

function windowTotals(buckets: readonly ApplicationTotals[]): ApplicationTotals | null {
  const first = buckets[0];
  if (first === undefined) return null;
  const total = { events: 0, failed: 0, cancelled: 0, requests: 0, requestDurationMsSum: 0, requestDurationMsMax: 0, status2xx: 0, status3xx: 0, status4xx: 0, status5xx: 0, durationMsSum: 0, durationMsMax: 0, firstAtMs: first.firstAtMs, lastAtMs: first.lastAtMs };
  for (const bucket of buckets) {
    for (const key of ["events", "failed", "cancelled", "requests", "requestDurationMsSum", "status2xx", "status3xx", "status4xx", "status5xx", "durationMsSum"] as const) total[key] += bucket[key];
    total.requestDurationMsMax = Math.max(total.requestDurationMsMax, bucket.requestDurationMsMax);
    total.durationMsMax = Math.max(total.durationMsMax, bucket.durationMsMax);
    total.firstAtMs = Math.min(total.firstAtMs, bucket.firstAtMs);
    total.lastAtMs = Math.max(total.lastAtMs, bucket.lastAtMs);
  }
  return checked(total);
}

export interface RollupWindow {
  readonly fromMs: number;
  readonly toMs: number;
  readonly unitMs: typeof SECOND_MS | typeof MINUTE_MS;
}

/** Only whole minutes outlive their raw rows, so a window that starts where rows were removed widens to the minutes that hold its edges. */
export function rollupWindow(nowMs: number, filter: Pick<ExternalFilter, "fromMs" | "toMs">, removedThrough: number): RollupWindow {
  const { fromMs, toMs } = eventWindow(nowMs, filter.fromMs, filter.toMs);
  if (fromMs > removedThrough) return { fromMs, toMs, unitMs: SECOND_MS };
  const minuteOf = (atMs: number): number => Math.floor(atMs / MINUTE_MS) * MINUTE_MS;
  return { fromMs: minuteOf(fromMs), toMs: minuteOf(toMs) > removedThrough ? toMs : Math.ceil(toMs / MINUTE_MS) * MINUTE_MS, unitMs: MINUTE_MS };
}

export function rollupIntervals({ fromMs, toMs }: RollupWindow, stepMs: number): readonly SummaryInterval[] {
  const intervals: SummaryInterval[] = [];
  const split = (lo: number, hi: number, level: number, atMs: number): void => {
    if (lo >= hi) return;
    const unit = SUMMARY_RESOLUTIONS[level];
    if (unit === undefined) { intervals.push([0, lo, hi, atMs]); return; }
    const first = Math.ceil(lo / unit) * unit, last = Math.floor(hi / unit) * unit;
    if (first < last) { split(lo, first, level + 1, atMs); intervals.push([unit, first, last, atMs]); split(last, hi, level + 1, atMs); }
    else split(lo, hi, level + 1, atMs);
  };
  for (let atMs = fromMs; atMs < toMs; atMs += stepMs) split(atMs, Math.min(toMs, atMs + stepMs), 0, atMs);
  return intervals;
}

export const FRAME_EVENT_EVIDENCE = `SELECT producer_id AS producer, sampled_out AS sampled
  FROM observe_event_evidence WHERE service = ? AND last_event_at >= ? AND first_event_at < ? ORDER BY producer_id`;

/** Everything an operations read takes from the store, so the frame evaluation that follows needs none of it. */
export interface ExternalOperationsRead {
  readonly nowMs: number;
  readonly fromMs: number;
  readonly toMs: number;
  readonly operations: readonly ExternalOperationTotals[];
  readonly frames: readonly FrameDigestRecord[];
  readonly evidence: readonly FrameEventEvidenceItem[];
}

export function readExternalOperations(db: SqlStatements, service: string, nowMs: number, filter: Pick<ExternalFilter, "fromMs" | "toMs"> = {}): ExternalOperationsRead {
  const removedThrough = db.rows<{ removed_through: number }>(REMOVED_THROUGH, service)[0]?.removed_through ?? 0;
  const requested = eventWindow(nowMs, filter.fromMs, filter.toMs);
  let window = rollupWindow(nowMs, filter, removedThrough);
  const alignedFromMs = Math.ceil(requested.fromMs / MINUTE_MS) * MINUTE_MS;
  const alignedToMs = Math.floor(requested.toMs / MINUTE_MS) * MINUTE_MS;
  const hasRequestedOverlap = db.rows(`SELECT 1 FROM ${FRAME_DIGEST_TABLE} WHERE service = ? AND to_ms > ? AND from_ms < ? LIMIT 1`, service, requested.fromMs, requested.toMs).length > 0;
  if (hasRequestedOverlap && alignedToMs > alignedFromMs) window = { fromMs: alignedFromMs, toMs: alignedToMs, unitMs: MINUTE_MS };
  const { fromMs, toMs } = window;
  return {
    nowMs, fromMs, toMs,
    frames: readFrameDigests(db, service, fromMs, toMs, true),
    operations: db.rows<ExternalOperationTotals>(OPERATIONS_SQL, JSON.stringify(rollupIntervals(window, toMs - fromMs)), service, service).map(row => ({ ...row })),
    evidence: db.rows<{ producer: string; sampled: number }>(FRAME_EVENT_EVIDENCE, service, fromMs, toMs)
      .map(row => ({ producerId: row.producer === "" ? null : row.producer, sampledOut: row.sampled === 1 }))
  };
}

export function evaluateExternalOperations({ nowMs, fromMs, toMs, operations, frames, evidence }: ExternalOperationsRead): ExternalOperationsWindow {
  const evaluation = evaluateFrameSide({ frames, events: evidence, bounds: { fromMs, toMs }, readFromMs: fromMs, nowMs });
  return { fromMs, toMs, operations, ...(evaluation.status === "legacy" ? {} : { frames: frameCoverageSummary(evaluation) }) };
}

export function summarizeExternalOperations(db: SqlStatements, service: string, nowMs: number, filter: Pick<ExternalFilter, "fromMs" | "toMs"> = {}): ExternalOperationsWindow {
  return evaluateExternalOperations(readExternalOperations(db, service, nowMs, filter));
}

function summarize(db: SqlStatements, service: string, nowMs: number, filter: Pick<ExternalFilter, "fromMs" | "toMs">, clock?: ReadClock): ApplicationSummary {
  const issuesStarted = clock?.now();
  const state = db.rows<{ openIssues: number; removedThrough: number | null }>(`SELECT (${OPEN_ISSUES}) AS openIssues, (${REMOVED_THROUGH}) AS removedThrough`, nowMs - RETENTION_MS, service)[0];
  if (clock !== undefined) clock.issuesMs = clock.now() - issuesStarted!;
  const window = rollupWindow(nowMs, filter, state?.removedThrough ?? 0);
  const { fromMs, toMs, unitMs } = window;
  const stepMs = Math.max(MINUTE_MS, Math.ceil((toMs - fromMs) / MAX_SUMMARY_BUCKETS / unitMs) * unitMs);
  // OpenOrange 1.0.2 treats a leading WITH as a write turn. Keep SELECT first until its read classifier supports CTEs.
  const queryStarted = clock?.now();
  const rows = db.rows<SummaryRow>(
    SUMMARY_SQL,
    JSON.stringify(rollupIntervals(window, stepMs)), service, service
  );
  if (clock !== undefined) clock.queryMs = clock.now() - queryStarted!;
  const buckets: (ApplicationTotals & { readonly atMs: number })[] = [];
  const operations: (ApplicationTotals & { readonly operation: string })[] = [];
  for (const { kind, atMs, operation, ...totals } of rows) {
    if (kind === 0) buckets.push({ ...checked(totals), atMs });
    else operations.push({ ...checked(totals), operation });
  }
  return {
    provenance: PROVENANCE, fromMs, toMs, stepMs,
    totals: windowTotals(buckets),
    openIssues: state?.openIssues ?? 0,
    buckets,
    operations: operations.slice(0, 20),
    moreOperations: operations.length > 20,
  };
}

export function readApplicationSummary(db: SqlStatements, service: string, nowMs: number, filter: Pick<ExternalFilter, "fromMs" | "toMs">): ApplicationSummary {
  return summarize(db, service, nowMs, filter);
}

export function readApplicationSummaryTimed(db: SqlStatements, service: string, nowMs: number, filter: Pick<ExternalFilter, "fromMs" | "toMs">, monotonic: () => number): ApplicationSummaryRead {
  const started = monotonic();
  const clock: ReadClock = { now: monotonic, queryMs: 0, issuesMs: 0 };
  const data = summarize(db, service, nowMs, filter, clock);
  return { data, queryMs: clock.queryMs, issuesMs: clock.issuesMs, readMs: monotonic() - started };
}

export function readApplicationTelemetry(db: SqlStatements, service: string, nowMs: number, filter: Pick<ExternalFilter, "fromMs" | "toMs">): ApplicationTelemetry {
  const summary = readApplicationSummary(db, service, nowMs, filter);
  const recent = db.rows<{ event_id: string; service: string; received_at: number; payload: string }>(
    "SELECT event_id, service, received_at, payload FROM observe_external_events WHERE service = ? AND event_at >= ? AND event_at < ? ORDER BY event_at DESC, event_id DESC LIMIT 51", service, summary.fromMs, summary.toMs
  );
  return {
    ...summary,
    recent: recent.slice(0, 50).map(row => ({ eventId: row.event_id, service: row.service, receivedAtMs: row.received_at, provenance: PROVENANCE, event: JSON.parse(row.payload) as ExternalEvent })),
    moreRecent: recent.length > 50
  };
}
