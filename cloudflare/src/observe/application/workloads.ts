import type { SqlStatements } from "../../core/sql.ts";
import { eventWindow } from "../core/store.ts";
import { ANY_BACKEND, DURATION_UNKNOWN, MAX_WORKLOAD_GROUPS, MAX_WORKLOAD_OUTCOMES, MAX_WORKLOAD_RELEASES, PROVENANCE, SUCCESS_OUTCOME, WORKLOAD_BACKENDS, type WorkloadGrouping } from "../ingest/model.ts";
import { REMOVED_THROUGH } from "./retention.ts";
import { APPLICATION_SUMMARY_TABLE } from "./schema.ts";

/** Rows one statement reads before the event loop runs again. */
export const WORKLOAD_SLICE_ROWS = 2_000;

export interface WorkloadFilter {
  readonly host?: string;
  readonly release?: string;
  readonly backend?: string;
  readonly operation?: string;
  readonly outcome?: string;
}

export interface WorkloadQuery {
  readonly fromMs?: number;
  readonly toMs?: number;
  readonly by: WorkloadGrouping;
  readonly filter: WorkloadFilter;
}

export interface WorkloadDurations {
  /** Events whose duration the producer knew. The percentiles and the maximum come from these alone. */
  readonly known: number;
  /** Events sent with `work.duration_unknown`, whose stored duration of 0 is not a measurement. */
  readonly unknown: number;
  readonly medianMs: number | null;
  readonly p95Ms: number | null;
  readonly maxMs: number | null;
}

export interface WorkloadMeasures {
  readonly events: number;
  readonly ok: number;
  readonly outcomes: readonly { readonly outcome: string; readonly events: number }[];
  readonly moreOutcomes: boolean;
  readonly durations: WorkloadDurations;
  readonly firstAtMs: number;
  readonly lastAtMs: number;
  /** When Stats newly received one of these events most recently. Work that ended before this may still be undelivered. */
  readonly lastReceivedAtMs: number;
}

export interface WorkloadRead {
  readonly provenance: typeof PROVENANCE;
  /** The window the counts cover. It starts later than requested when older events are already removed. */
  readonly fromMs: number;
  readonly toMs: number;
  readonly requestedFromMs: number;
  readonly by: WorkloadGrouping;
  /** Whether a producer that sends only part of its events reported in the window. */
  readonly sampled: boolean;
  /** Every matching event of the window, whether or not its group is listed; null when none matched. */
  readonly totals: WorkloadMeasures | null;
  readonly groups: readonly (WorkloadMeasures & { readonly key: string | null })[];
  readonly groupCount: number;
  readonly releases: readonly { readonly release: string; readonly events: number }[];
  readonly releaseCount: number;
}

interface WorkloadRow {
  readonly at: number;
  readonly receivedAt: number;
  readonly id: string;
  readonly operation: string;
  readonly outcome: string;
  readonly durationMs: number;
  readonly release: string;
  readonly host: string | null;
  readonly unknown: number;
}

const SLICE = `SELECT p.event_at AS at, e.received_at AS receivedAt, p.event_id AS id, p.operation, p.outcome, p.duration_ms AS durationMs,
  json_extract(e.payload, '$.release') AS release, json_extract(e.payload, '$.host') AS host, json_extract(e.payload, '$.work.${DURATION_UNKNOWN}') IS 1 AS unknown
  FROM ${APPLICATION_SUMMARY_TABLE} p CROSS JOIN observe_external_events e ON e.service = p.service AND e.event_id = p.event_id
  WHERE p.service = ? AND (p.event_at, p.event_id) > (?, ?) AND p.event_at < ? ORDER BY p.event_at, p.event_id LIMIT ${WORKLOAD_SLICE_ROWS}`;
const SAMPLED = "SELECT 1 FROM observe_event_evidence WHERE service = ? AND last_event_at >= ? AND first_event_at < ? AND sampled_out = 1 LIMIT 1";
const JOB = new RegExp(`\\.job\\.(${WORKLOAD_BACKENDS.join("|")})$`, "u");

export function workloadBackend(operation: string): string | null {
  return JOB.exec(operation)?.[1] ?? null;
}

function keyOf(row: WorkloadRow, by: WorkloadGrouping): string | null {
  return by === "backend" ? workloadBackend(row.operation) : row[by];
}

function matches(row: WorkloadRow, { host, release, backend, operation, outcome }: WorkloadFilter): boolean {
  if (host !== undefined && row.host !== host) return false;
  if (release !== undefined && row.release !== release) return false;
  if (operation !== undefined && row.operation !== operation) return false;
  if (outcome !== undefined && row.outcome !== outcome) return false;
  if (backend === undefined) return true;
  const ran = workloadBackend(row.operation);
  return backend === ANY_BACKEND ? ran !== null : ran === backend;
}

/** The smallest value that at least this share of the values does not exceed, so always one that was measured. */
function nearestRank(sorted: Float64Array, share: number): number | null {
  return sorted.length === 0 ? null : sorted[Math.max(0, Math.ceil(sorted.length * share) - 1)]!;
}

function countBy(rows: readonly WorkloadRow[], key: (row: WorkloadRow) => string): [string, number][] {
  const counts = new Map<string, number>();
  for (const row of rows) counts.set(key(row), (counts.get(key(row)) ?? 0) + 1);
  return [...counts].sort(([a, left], [b, right]) => right - left || (a < b ? -1 : 1));
}

/** `rows` in time order, at least one. */
function measure(rows: readonly WorkloadRow[]): WorkloadMeasures {
  const outcomes = countBy(rows, row => row.outcome);
  const sorted = Float64Array.from(rows.filter(row => row.unknown === 0), row => row.durationMs).sort();
  return {
    events: rows.length,
    ok: outcomes.find(([outcome]) => outcome === SUCCESS_OUTCOME)?.[1] ?? 0,
    outcomes: outcomes.slice(0, MAX_WORKLOAD_OUTCOMES).map(([outcome, events]) => ({ outcome, events })),
    moreOutcomes: outcomes.length > MAX_WORKLOAD_OUTCOMES,
    durations: { known: sorted.length, unknown: rows.length - sorted.length, medianMs: nearestRank(sorted, 0.5), p95Ms: nearestRank(sorted, 0.95), maxMs: sorted.at(-1) ?? null },
    firstAtMs: rows[0]!.at,
    lastAtMs: rows.at(-1)!.at,
    lastReceivedAtMs: rows.reduce((latest, row) => Math.max(latest, row.receivedAt), 0)
  };
}

/**
 * Groups every matching event of the window, in slices with `pause` between them so other requests are served meanwhile.
 * Rows older than the newest removed one are dropped at the end, because some of their neighbours may be gone.
 */
export async function readWorkloads(db: SqlStatements, service: string, nowMs: number, { by, filter, ...requested }: WorkloadQuery, pause: () => Promise<void>): Promise<WorkloadRead> {
  const { fromMs: requestedFromMs, toMs } = eventWindow(nowMs, requested.fromMs, requested.toMs);
  const firstComplete = () => Math.max(requestedFromMs, (db.rows<{ removed_through: number }>(REMOVED_THROUGH, service)[0]?.removed_through ?? 0) + 1);
  const found: WorkloadRow[] = [];
  let at = firstComplete(), id = "";
  for (;;) {
    const slice = db.rows<WorkloadRow>(SLICE, service, at, id, toMs);
    for (const row of slice) if (matches(row, filter)) found.push(row);
    const last = slice.at(-1);
    await pause();
    if (last === undefined || slice.length < WORKLOAD_SLICE_ROWS) break;
    ({ at, id } = last);
  }
  const fromMs = Math.min(toMs, firstComplete());
  const rows = found.filter(row => row.at >= fromMs);
  const grouped = new Map<string | null, WorkloadRow[]>();
  for (const row of rows) {
    const key = keyOf(row, by);
    const group = grouped.get(key);
    if (group === undefined) grouped.set(key, [row]);
    else group.push(row);
  }
  const latest = (group: readonly WorkloadRow[]) => group.at(-1)!.at;
  const listed = [...grouped].sort(([a, left], [b, right]) => (by === "release" ? latest(right) - latest(left) : right.length - left.length) || (String(a) < String(b) ? -1 : 1)).slice(0, MAX_WORKLOAD_GROUPS);
  const releases = countBy(rows, row => row.release);
  return {
    provenance: PROVENANCE, fromMs, toMs, requestedFromMs, by,
    sampled: db.rows(SAMPLED, service, fromMs, toMs).length > 0,
    totals: rows.length === 0 ? null : measure(rows),
    groups: listed.map(([key, group]) => ({ key, ...measure(group) })),
    groupCount: grouped.size,
    releases: releases.slice(0, MAX_WORKLOAD_RELEASES).map(([release, events]) => ({ release, events })),
    releaseCount: releases.length
  };
}
