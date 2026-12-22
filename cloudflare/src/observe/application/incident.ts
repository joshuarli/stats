import type { SqlStatements } from "../../core/sql.ts";
import { FRAME_IDLE_MS } from "../ingest/model.ts";
import { APPLICATION_ROLLUP_TABLE, FRAME_DIGEST_TABLE, MINUTE_MS, type FrameDigestTuple } from "./schema.ts";

const HOUR_MINUTES = 60;

/** The thresholds an incident read applies; every read returns them so a reader can repeat the arithmetic. */
export const INCIDENT_RULE = {
  /** How far back the read looks for the onset and the baseline, less when that holds more than `maxHistoryFrames` frames. */
  lookbackMinutes: 24 * HOUR_MINUTES,
  maxHistoryFrames: 15_000,
  /** The current share covers the last 5 whole minutes, widened a minute at a time up to 30 until it holds `minEvents`. */
  currentMinutes: 5,
  maxCurrentMinutes: 30,
  minEvents: 20,
  minFailed: 10,
  /** Whole minutes since the onset whose own share reached the threshold. */
  minBadMinutes: 3,
  minBaselineEvents: 100,
  /** Points above the baseline a share must reach; three times the baseline when that is more, halfway to 1 when that is less. */
  minRise: 0.1,
  /** A service that failed at least this share with no healthier history is unknown, never clear. */
  unprovenShare: 0.5,
  /** Counted minutes in a row that add no evidence of failure and so end the search for an earlier onset. */
  recoveryMinutes: 15,
  /** An idle producer sends an empty frame every 5 minutes; 2 more minutes allow for delivery and its retries. */
  silentAfterMs: FRAME_IDLE_MS + 2 * MINUTE_MS
} as const;

export const MAX_INCIDENT_OPERATIONS = 20;
export const MAX_SILENT_PRODUCERS = 20;
/** What this read cannot see, returned with every result. */
export const INCIDENT_BLIND_SPOT = "A failure before the producer, such as at the edge, is never reported to Stats and cannot appear here; use an external probe.";

export type IncidentState = "incident" | "silent" | "unknown" | "stopped" | "idle" | "ok";
export type OperationIncidentState = "failing" | "unproven" | "insufficient" | "clear";
export type ProducersState = "reporting" | "silent" | "stopped" | "unknown";
export type IncidentSource = "frames" | "rollups" | "mixed";

export interface FailureShare {
  readonly events: number;
  readonly failed: number;
  readonly share: number;
}

export interface OperationIncident {
  readonly operation: string;
  readonly state: OperationIncidentState;
  readonly reason: string;
  readonly source: IncidentSource;
  readonly current: FailureShare & { readonly fromMs: number; readonly toMs: number };
  /** The median hourly share before the onset, with the events it was taken from; null when too few came before it. */
  readonly baseline: FailureShare & { readonly fromMs: number; readonly toMs: number; readonly hours: number } | null;
  /** The share the current window had to reach; null without a baseline. */
  readonly threshold: number | null;
  /** Everything counted since the onset; null unless the operation is failing or unproven. */
  readonly sinceOnset: FailureShare & { readonly onsetMs: number; readonly durationMs: number; readonly badMinutes: number } | null;
}

export interface SilentProducer {
  readonly id: string;
  readonly startedAtMs: number;
  /** The end of the last interval the producer reported. */
  readonly lastReportedMs: number;
  readonly silentMs: number;
}

export interface IncidentProducers {
  readonly state: ProducersState;
  readonly reporting: number;
  readonly stopped: number;
  readonly silentCount: number;
  /** Longest silent first. */
  readonly silent: readonly SilentProducer[];
}

export interface IncidentRead {
  readonly state: IncidentState;
  readonly reason: string;
  readonly atMs: number;
  readonly fromMs: number;
  readonly toMs: number;
  readonly rule: Readonly<Record<keyof typeof INCIDENT_RULE, number>>;
  /** Operations with a failure in the last 30 minutes, failing ones first. */
  readonly operations: readonly OperationIncident[];
  readonly moreOperations: boolean;
  readonly producers: IncidentProducers;
  readonly gaps: readonly string[];
  readonly notDetected: string;
}

export interface MinuteCount {
  readonly atMs: number;
  readonly events: number;
  readonly failed: number;
}

const share = (events: number, failed: number): number => events === 0 ? 0 : failed / events;
const percent = (value: number): string => `${(value * 100).toFixed(1)}%`;

function total(minutes: readonly MinuteCount[]): FailureShare {
  let events = 0, failed = 0;
  for (const minute of minutes) { events += minute.events; failed += minute.failed; }
  return { events, failed, share: share(events, failed) };
}

export function failureThreshold(baseline: number): number {
  return Math.min(baseline + Math.max(INCIDENT_RULE.minRise, 2 * baseline), (1 + baseline) / 2);
}

function currentWindow(minutes: readonly MinuteCount[], toMs: number): OperationIncident["current"] {
  for (let width: number = INCIDENT_RULE.currentMinutes; ; width++) {
    const fromMs = toMs - width * MINUTE_MS;
    const counted = total(minutes.filter(minute => minute.atMs >= fromMs));
    if (counted.events >= INCIDENT_RULE.minEvents || width === INCIDENT_RULE.maxCurrentMinutes) return { fromMs, toMs, ...counted };
  }
}

function startOfFailingStretch(minutes: readonly MinuteCount[], currentShare: number): number | null {
  let sum = 0, best = 0, onset: number | null = null, sinceBest = 0;
  for (let index = minutes.length - 1; index >= 0; index--) {
    const minute = minutes[index]!;
    sum += minute.failed - minute.events * currentShare / 2;
    if (sum > best) { best = sum; onset = index; sinceBest = 0; }
    else if (++sinceBest >= INCIDENT_RULE.recoveryMinutes) break;
  }
  return onset;
}

function baselineOf(before: readonly MinuteCount[], onsetMs: number): OperationIncident["baseline"] {
  const counted = total(before);
  if (counted.events < INCIDENT_RULE.minBaselineEvents) return null;
  const hours = new Map<number, MinuteCount[]>();
  for (const minute of before) {
    const hour = Math.floor((onsetMs - minute.atMs - 1) / (HOUR_MINUTES * MINUTE_MS));
    const group = hours.get(hour) ?? [];
    group.push(minute);
    hours.set(hour, group);
  }
  const shares = [...hours.values()].map(total).filter(hour => hour.events >= INCIDENT_RULE.minEvents).map(hour => hour.share).sort((left, right) => left - right);
  return { ...counted, share: shares[Math.floor((shares.length - 1) / 2)] ?? counted.share, hours: shares.length, fromMs: before[0]!.atMs, toMs: onsetMs };
}

/** Judges one operation from its whole-minute counts, oldest first, up to `toMs`. */
export function judgeOperation(operation: string, source: IncidentSource, minutes: readonly MinuteCount[], toMs: number): OperationIncident {
  const counted = minutes.filter(minute => minute.events > 0 && minute.atMs < toMs);
  const current = currentWindow(counted, toMs);
  const result = (state: OperationIncidentState, reason: string, evidence: Partial<Pick<OperationIncident, "baseline" | "threshold" | "sinceOnset">> = {}): OperationIncident =>
    ({ operation, state, reason, source, current, baseline: null, threshold: null, sinceOnset: null, ...evidence });
  if (current.events < INCIDENT_RULE.minEvents) return result("insufficient", `${current.events} events in the last ${INCIDENT_RULE.maxCurrentMinutes} minutes; ${INCIDENT_RULE.minEvents} are needed`);
  if (current.share < INCIDENT_RULE.minRise) return result("clear", `${percent(current.share)} fail now, below the least rise of ${percent(INCIDENT_RULE.minRise)}`);
  let index = startOfFailingStretch(counted, current.share);
  if (index === null) return result("clear", "failures stopped within the current window");
  const early = baselineOf(counted.slice(0, index), counted[index]!.atMs);
  const earlyThreshold = early === null ? null : failureThreshold(early.share);
  while (earlyThreshold !== null && index > 0 && counted[index - 1]!.atMs === counted[index]!.atMs - MINUTE_MS && share(counted[index - 1]!.events, counted[index - 1]!.failed) >= earlyThreshold) index--;
  const onsetMs = counted[index]!.atMs;
  const since = counted.slice(index);
  const baseline = baselineOf(counted.slice(0, index), onsetMs);
  const threshold = baseline === null ? null : failureThreshold(baseline.share);
  const least = threshold ?? INCIDENT_RULE.unprovenShare;
  const sinceOnset = { onsetMs, durationMs: toMs - onsetMs, badMinutes: since.filter(minute => share(minute.events, minute.failed) >= least).length, ...total(since) };
  const evidence = { baseline, threshold };
  if (current.share < least || sinceOnset.share < least) {
    return result("clear", baseline === null ? `${percent(current.share)} fail, with no healthier period before it to compare` : `${percent(current.share)} fail now, below the threshold of ${percent(least)}`, evidence);
  }
  if (sinceOnset.badMinutes < INCIDENT_RULE.minBadMinutes || sinceOnset.failed < INCIDENT_RULE.minFailed || sinceOnset.events < INCIDENT_RULE.minEvents) {
    return result("clear", `not sustained: ${sinceOnset.badMinutes} bad minutes and ${sinceOnset.failed} failures of ${sinceOnset.events} events`, evidence);
  }
  if (baseline === null) return result("unproven", `${percent(current.share)} fail, but fewer than ${INCIDENT_RULE.minBaselineEvents} events came before it, so there is no baseline`, { ...evidence, sinceOnset });
  return result("failing", `${percent(current.share)} fail now against a baseline of ${percent(baseline.share)}`, { ...evidence, sinceOnset });
}

export interface ProducerLifetime {
  readonly id: string;
  readonly startedAtMs: number;
  readonly lastReportedMs: number;
  readonly final: boolean;
}

/**
 * Splits lifetimes into reporting, stopped (a final frame) and silent (neither).
 * A lifetime that stopped reporting without a final frame counts as replaced, not silent, when a later start accounts for it.
 * Starts are first set against the lifetimes that ended with a final frame since, so a rolling restart cannot hide a dead instance.
 */
export function judgeProducers(lifetimes: readonly ProducerLifetime[], nowMs: number): IncidentProducers {
  const stopped = lifetimes.filter(lifetime => lifetime.final);
  const overdue = lifetimes.filter(lifetime => !lifetime.final && nowMs - lifetime.lastReportedMs > INCIDENT_RULE.silentAfterMs).sort((left, right) => right.lastReportedMs - left.lastReportedMs);
  const reporting = lifetimes.length - stopped.length - overdue.length;
  const silent: SilentProducer[] = [];
  let replaced = 0;
  for (const { id, startedAtMs, lastReportedMs } of overdue) {
    const starts = lifetimes.filter(lifetime => lifetime.startedAtMs > lastReportedMs).length;
    const finals = stopped.filter(lifetime => lifetime.lastReportedMs > lastReportedMs).length;
    if (starts - finals - replaced > 0) replaced++;
    else silent.push({ id, startedAtMs, lastReportedMs, silentMs: nowMs - lastReportedMs });
  }
  silent.reverse();
  return {
    state: silent.length > 0 ? "silent" : reporting > 0 ? "reporting" : stopped.length > 0 ? "stopped" : "unknown",
    reporting, stopped: stopped.length, silentCount: silent.length, silent: silent.slice(0, MAX_SILENT_PRODUCERS)
  };
}

const DIGEST_SERIES = `FROM ${FRAME_DIGEST_TABLE} d, json_each(d.digest, '$[7]') s WHERE d.service = ? AND d.from_ms >= ? AND d.from_ms < ?`;
const DIGEST_FAILURES = "SUM(CASE WHEN json_extract(s.value, '$[1]') = 1 THEN 0 ELSE json_extract(s.value, '$[2]') END)";
const ROLLUP_MINUTES = `FROM ${APPLICATION_ROLLUP_TABLE} WHERE service = ? AND resolution = ${MINUTE_MS} AND bucket >= ? AND bucket < ? AND operation_present = 1`;
const CANDIDATES = `HAVING failures > 0 ORDER BY failures DESC, operation LIMIT ${MAX_INCIDENT_OPERATIONS + 1}`;
export const INCIDENT_SQL = {
  frameCandidates: `SELECT json_extract(s.value, '$[0]') AS operation, ${DIGEST_FAILURES} AS failures ${DIGEST_SERIES} GROUP BY 1 ${CANDIDATES}`,
  rollupCandidates: `SELECT operation, SUM(failed) AS failures ${ROLLUP_MINUTES} GROUP BY operation ${CANDIDATES}`,
  frameHistory: `SELECT from_ms AS fromMs, digest FROM ${FRAME_DIGEST_TABLE} WHERE service = ? AND from_ms >= ? AND from_ms < ? ORDER BY from_ms`,
  frameBudget: `SELECT from_ms AS fromMs FROM ${FRAME_DIGEST_TABLE} WHERE service = ? AND from_ms < ? ORDER BY from_ms DESC LIMIT 1 OFFSET ${INCIDENT_RULE.maxHistoryFrames}`,
  rollupMinutes: `SELECT operation, bucket AS atMs, events, failed ${ROLLUP_MINUTES} AND operation IN (SELECT value FROM json_each(?)) ORDER BY bucket`,
  lifetimes: `SELECT d.producer_id AS id, json_extract(d.digest, '$[0]') AS startedAtMs, json_extract(d.digest, '$[1]') AS final, d.to_ms AS lastReportedMs
    FROM (SELECT producer_id, MAX(sequence) AS sequence, from_ms FROM ${FRAME_DIGEST_TABLE} WHERE service = ? AND from_ms >= ? GROUP BY producer_id) newest
    CROSS JOIN ${FRAME_DIGEST_TABLE} d ON d.service = ? AND d.from_ms = newest.from_ms AND d.producer_id = newest.producer_id AND d.sequence = newest.sequence`,
  newestFrame: `SELECT producer_id AS id, json_extract(digest, '$[0]') AS startedAtMs, json_extract(digest, '$[1]') AS final, to_ms AS lastReportedMs FROM ${FRAME_DIGEST_TABLE} WHERE service = ? ORDER BY from_ms DESC LIMIT 1`,
  overflow: `SELECT COALESCE(SUM(json_extract(digest, '$[5]')), 0) AS events FROM ${FRAME_DIGEST_TABLE} WHERE service = ? AND from_ms >= ? AND from_ms < ?`,
  sampledSince: "SELECT MIN(first_event_at) AS atMs FROM observe_event_evidence WHERE service = ? AND last_event_at >= ? AND sampled_out = 1",
  recentSenders: "SELECT producer_id AS id, sampled_out AS sampled FROM observe_event_evidence WHERE service = ? AND last_event_at >= ? AND first_event_at < ?",
  activity: `SELECT EXISTS (SELECT 1 ${ROLLUP_MINUTES}) OR EXISTS (SELECT 1 FROM ${FRAME_DIGEST_TABLE} WHERE service = ? AND from_ms >= ? AND from_ms < ? AND (json_array_length(digest, '$[7]') > 0 OR json_extract(digest, '$[5]') > 0)) AS active`
} as const;

type CountRow = MinuteCount & { readonly operation: string };

function* frameMinutes(rows: Iterable<{ readonly fromMs: number; readonly digest: string }>): Generator<CountRow> {
  for (const { fromMs, digest } of rows) {
    for (const [operation, success, count] of (JSON.parse(digest) as FrameDigestTuple)[7]) yield { operation, atMs: fromMs - fromMs % MINUTE_MS, events: count, failed: success === 1 ? 0 : count };
  }
}
type LifetimeRow = Omit<ProducerLifetime, "final"> & { readonly final: number };

function readMinutes(db: SqlStatements, service: string, fromMs: number, toMs: number, operations: readonly string[], sampledSinceMs: number): Map<string, { source: IncidentSource; minutes: MinuteCount[] }> {
  const names = JSON.stringify(operations);
  const grouped = new Map(operations.map(operation => [operation, { frames: [] as MinuteCount[], rollups: [] as MinuteCount[] }]));
  for (const { operation, atMs, events, failed } of frameMinutes(db.rows(INCIDENT_SQL.frameHistory, service, fromMs, toMs))) {
    const frames = grouped.get(operation)?.frames;
    if (frames === undefined) continue;
    const last = frames.at(-1);
    if (last?.atMs === atMs) frames[frames.length - 1] = { atMs, events: last.events + events, failed: last.failed + failed };
    else frames.push({ atMs, events, failed });
  }
  for (const { operation, ...minute } of db.rows<CountRow>(INCIDENT_SQL.rollupMinutes, service, fromMs, toMs, names)) {
    const group = grouped.get(operation);
    if (group !== undefined && minute.atMs + MINUTE_MS <= Math.min(group.frames[0]?.atMs ?? Infinity, sampledSinceMs)) group.rollups.push(minute);
  }
  return new Map([...grouped].map(([operation, { frames, rollups }]) =>
    [operation, { source: frames.length === 0 ? "rollups" : rollups.length === 0 ? "frames" : "mixed", minutes: [...rollups, ...frames] }]));
}

const OPERATION_ORDER: readonly OperationIncidentState[] = ["failing", "unproven", "insufficient", "clear"];

/**
 * Says whether a service has an incident now, from exact frame counts and, for a producer without frames, its unsampled minute rollups.
 * It reads the last 30 minutes, then up to 24 hours or 15,000 frames for at most 20 operations that failed in them.
 */
export function readIncident(db: SqlStatements, service: string, nowMs: number): IncidentRead {
  const toMs = Math.floor(nowMs / MINUTE_MS) * MINUTE_MS;
  const lookbackMs = toMs - INCIDENT_RULE.lookbackMinutes * MINUTE_MS;
  const recentMs = toMs - INCIDENT_RULE.maxCurrentMinutes * MINUTE_MS;
  const budgetMs = db.rows<{ fromMs: number }>(INCIDENT_SQL.frameBudget, service, toMs)[0]?.fromMs ?? 0;
  const fromMs = Math.max(lookbackMs, Math.min(recentMs, Math.ceil((budgetMs + 1) / MINUTE_MS) * MINUTE_MS));
  const currentMs = toMs - INCIDENT_RULE.currentMinutes * MINUTE_MS;

  const active = db.rows<{ active: number }>(INCIDENT_SQL.activity, service, currentMs, toMs, service, currentMs, toMs)[0]?.active === 1;
  let rows = db.rows<LifetimeRow>(INCIDENT_SQL.lifetimes, service, lookbackMs, service);
  if (rows.length === 0 && !active) rows = db.rows<LifetimeRow>(INCIDENT_SQL.newestFrame, service);
  const lifetimes = rows.map(row => ({ ...row, final: row.final === 1 }));
  const producers = judgeProducers(lifetimes, nowMs);

  const sampledSinceMs = db.rows<{ atMs: number | null }>(INCIDENT_SQL.sampledSince, service, lookbackMs)[0]?.atMs ?? Infinity;
  const framed = new Set(lifetimes.map(lifetime => lifetime.id));
  const unframed = db.rows<{ id: string; sampled: number }>(INCIDENT_SQL.recentSenders, service, currentMs, toMs - 2 * MINUTE_MS).filter(sender => !framed.has(sender.id));
  const overflowed = db.rows<{ events: number }>(INCIDENT_SQL.overflow, service, recentMs, toMs)[0]?.events ?? 0;
  const gaps: string[] = [];
  if (unframed.some(sender => sender.sampled === 1)) gaps.push("a producer sends sampled events and no interval frames, so its failure share is not known");
  if (framed.size > 0 && unframed.some(sender => sender.sampled === 0)) gaps.push("a producer without interval frames sends events beside framed ones; its share of a framed operation is not counted");
  if (overflowed > 0) gaps.push(`${overflowed} operations in the last ${INCIDENT_RULE.maxCurrentMinutes} minutes overflowed their frames and name no operation`);

  const failures = new Map<string, number>();
  for (const query of [INCIDENT_SQL.rollupCandidates, INCIDENT_SQL.frameCandidates]) {
    for (const row of db.rows<{ operation: string; failures: number }>(query, service, recentMs, toMs)) failures.set(row.operation, row.failures);
  }
  const candidates = [...failures].sort((left, right) => right[1] - left[1] || (left[0] < right[0] ? -1 : 1)).map(([operation]) => operation);
  const read = candidates.slice(0, MAX_INCIDENT_OPERATIONS);
  const operations = read.length === 0 ? [] : [...readMinutes(db, service, fromMs, toMs, read, sampledSinceMs)]
    .map(([operation, { source, minutes }]) => judgeOperation(operation, source, minutes, toMs))
    .sort((left, right) => OPERATION_ORDER.indexOf(left.state) - OPERATION_ORDER.indexOf(right.state));
  const moreOperations = candidates.length > read.length;

  const inState = (state: OperationIncidentState): readonly OperationIncident[] => operations.filter(operation => operation.state === state);
  const [failing] = inState("failing");
  const [unproven] = inState("unproven");
  const [state, reason] = ((): [IncidentState, string] => {
    if (failing !== undefined) return ["incident", `${failing.operation}: ${failing.reason}`];
    if (producers.state === "silent") return ["silent", `${producers.silentCount} producer(s) stopped reporting without a final frame and nothing replaced them`];
    if (unproven !== undefined) return ["unknown", `${unproven.operation}: ${unproven.reason}`];
    if (gaps[0] !== undefined) return ["unknown", gaps[0]];
    if (active) {
      const insufficient = inState("insufficient").length;
      return ["ok", `no operation meets the incident rule${insufficient === 0 ? "" : `; ${insufficient} that failed had too few events to judge`}`];
    }
    if (producers.state === "reporting") return ["idle", "producers send heartbeats and recorded no operation in the last 5 minutes"];
    if (producers.state === "stopped") return ["stopped", "every producer ended with a final frame; a new one first reports within 5 minutes"];
    return ["unknown", "no event in the last 5 minutes and no producer sends interval frames, so idle and dead look the same"];
  })();
  return { state, reason, atMs: nowMs, fromMs, toMs, rule: INCIDENT_RULE, operations, moreOperations, producers, gaps, notDetected: INCIDENT_BLIND_SPOT };
}
