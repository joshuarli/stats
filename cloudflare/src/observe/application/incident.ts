import type { SqlStatements } from "../../core/sql.ts";
import { FINITE_COMPLETENESS, INCIDENT_RULE, MAX_INCIDENT_OPERATIONS, MAX_SILENT_PRODUCERS } from "../core/limits.ts";
import {
  INCIDENT_BLIND_SPOT,
  type FailureShare, type IncidentProducers, type IncidentRead, type IncidentSource, type IncidentState, type OperationIncident, type OperationIncidentState
} from "./incident-model.ts";
import { judgeProducerCoverage, silentLifetimes, type ProducerCoverage, type ProducerLifetime } from "./producer-coverage.ts";
import { APPLICATION_ROLLUP_TABLE, FRAME_DIGEST_TABLE, MINUTE_MS, type FrameDigestTuple } from "./schema.ts";

const HOUR_MINUTES = 60;

export interface MinuteCount {
  readonly atMs: number;
  /** All recorded operations, cancellations included. */
  readonly events: number;
  /** Outcomes other than `ok` and `cancelled`. */
  readonly failed: number;
  readonly cancelled: number;
}

const share = (events: number, cancelled: number, failed: number): number => events - cancelled <= 0 ? 0 : failed / (events - cancelled);
const cancelledShare = (events: number, cancelled: number): number => events === 0 ? 0 : cancelled / events;
const percent = (value: number): string => `${(value * 100).toFixed(1)}%`;

function total(minutes: readonly MinuteCount[]): FailureShare {
  let events = 0, failed = 0, cancelled = 0;
  for (const minute of minutes) { events += minute.events; failed += minute.failed; cancelled += minute.cancelled; }
  return { events, failed, cancelled, share: share(events, cancelled, failed), cancelledShare: cancelledShare(events, cancelled) };
}

function median(values: readonly number[]): number | null {
  const ordered = [...values].sort((left, right) => left - right);
  return ordered.length === 0 ? null : ordered[Math.floor((ordered.length - 1) / 2)]!;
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
    sum += minute.failed - (minute.events - minute.cancelled) * currentShare / 2;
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
  const retained = [...hours.values()].map(total).filter(hour => hour.events >= INCIDENT_RULE.minEvents);
  const shares = retained.map(hour => hour.share);
  const cancelledShares = retained.map(hour => hour.cancelledShare);
  return {
    ...counted,
    share: median(shares) ?? counted.share,
    cancelledShare: median(cancelledShares) ?? counted.cancelledShare,
    hours: shares.length,
    fromMs: before[0]!.atMs,
    toMs: onsetMs
  };
}

function cancellationEvidence(counted: readonly MinuteCount[], current: OperationIncident["current"]): Pick<OperationIncident, "cancellationRise" | "cancellationBaseline" | "cancellationThreshold"> {
  const baseline = baselineOf(counted.filter(minute => minute.atMs < current.fromMs), current.fromMs);
  if (baseline === null) return { cancellationRise: false, cancellationBaseline: null, cancellationThreshold: null };
  const threshold = failureThreshold(baseline.cancelledShare);
  const rising = current.cancelled >= INCIDENT_RULE.minFailed && current.cancelledShare > baseline.cancelledShare && current.cancelledShare >= threshold;
  return { cancellationRise: rising, cancellationBaseline: baseline, cancellationThreshold: threshold };
}

/** Judges one operation from its whole-minute counts, oldest first, up to `toMs`. */
export function judgeOperation(operation: string, source: IncidentSource, minutes: readonly MinuteCount[], toMs: number): OperationIncident {
  const counted = minutes.filter(minute => minute.events > 0 && minute.atMs < toMs);
  const current = currentWindow(counted, toMs);
  const cancellation = cancellationEvidence(counted, current);
  const result = (state: OperationIncidentState, reason: string, evidence: Partial<Pick<OperationIncident, "baseline" | "threshold" | "sinceOnset">> = {}): OperationIncident =>
    ({ operation, state, reason, source, current, baseline: null, threshold: null, sinceOnset: null, ...cancellation, ...evidence });
  const clear = (reason: string, evidence: Partial<Pick<OperationIncident, "baseline" | "threshold" | "sinceOnset">> = {}): OperationIncident =>
    cancellation.cancellationRise && cancellation.cancellationBaseline !== null
      ? result("cancelling", `${percent(current.cancelledShare)} cancelled now against a baseline of ${percent(cancellation.cancellationBaseline.cancelledShare)}`, evidence)
      : result("clear", reason, evidence);
  if (current.events < INCIDENT_RULE.minEvents) return result("insufficient", `${current.events} events in the last ${INCIDENT_RULE.maxCurrentMinutes} minutes; ${INCIDENT_RULE.minEvents} are needed`);
  if (current.share < INCIDENT_RULE.minRise) return clear(`${percent(current.share)} fail now, below the least rise of ${percent(INCIDENT_RULE.minRise)}`);
  let index = startOfFailingStretch(counted, current.share);
  if (index === null) return clear("failures stopped within the current window");
  const early = baselineOf(counted.slice(0, index), counted[index]!.atMs);
  const earlyThreshold = early === null ? null : failureThreshold(early.share);
  while (earlyThreshold !== null && index > 0 && counted[index - 1]!.atMs === counted[index]!.atMs - MINUTE_MS && share(counted[index - 1]!.events, counted[index - 1]!.cancelled, counted[index - 1]!.failed) >= earlyThreshold) index--;
  const onsetMs = counted[index]!.atMs;
  const since = counted.slice(index);
  const baseline = baselineOf(counted.slice(0, index), onsetMs);
  const threshold = baseline === null ? null : failureThreshold(baseline.share);
  const least = threshold ?? INCIDENT_RULE.unprovenShare;
  const sinceOnset = { onsetMs, durationMs: toMs - onsetMs, badMinutes: since.filter(minute => share(minute.events, minute.cancelled, minute.failed) >= least).length, ...total(since) };
  const evidence = { baseline, threshold };
  if (current.share < least || sinceOnset.share < least) {
    return clear(baseline === null ? `${percent(current.share)} fail, with no healthier period before it to compare` : `${percent(current.share)} fail now, below the threshold of ${percent(least)}`, evidence);
  }
  if (sinceOnset.badMinutes < INCIDENT_RULE.minBadMinutes || sinceOnset.failed < INCIDENT_RULE.minFailed || sinceOnset.events < INCIDENT_RULE.minEvents) {
    return clear(`not sustained: ${sinceOnset.badMinutes} bad minutes and ${sinceOnset.failed} failures of ${sinceOnset.events} events`, evidence);
  }
  if (baseline === null) return result("unproven", `${percent(current.share)} fail, but fewer than ${INCIDENT_RULE.minBaselineEvents} events came before it, so there is no baseline`, { ...evidence, sinceOnset });
  return result("failing", `${percent(current.share)} fail now against a baseline of ${percent(baseline.share)}`, { ...evidence, sinceOnset });
}

/** Splits lifetimes into reporting, stopped (a final frame) and silent (neither, and not replaced). */
export function judgeProducers(lifetimes: readonly ProducerLifetime[], nowMs: number, expectedProducers: number | null = null): IncidentProducers {
  const stopped = lifetimes.filter(lifetime => lifetime.final).length;
  const reporting = lifetimes.filter(lifetime => !lifetime.final && nowMs - lifetime.lastReportedMs <= INCIDENT_RULE.silentAfterMs).length;
  const silent = silentLifetimes(lifetimes, nowMs);
  const enough = expectedProducers !== null && reporting >= expectedProducers;
  return {
    state: silent.length > 0 && !enough ? "silent" : reporting > 0 ? "reporting" : stopped > 0 ? "stopped" : "unknown",
    reporting, stopped, silentCount: silent.length, expected: expectedProducers, silent: silent.slice(0, MAX_SILENT_PRODUCERS)
  };
}

function incidentCoverage(lifetimes: readonly ProducerLifetime[], nowMs: number, expectedProducers: number | null, producers: IncidentProducers, unframed: number): ProducerCoverage {
  const seen = producers.reporting + producers.silentCount;
  return judgeProducerCoverage({
    fromMs: nowMs - INCIDENT_RULE.silentAfterMs, toMs: nowMs,
    expected: expectedProducers ?? (seen === 0 ? null : seen + unframed), basis: expectedProducers === null ? "recent-lifetimes" : "declared",
    reported: producers.reporting, unframed,
    restarting: lifetimes.filter(lifetime => lifetime.final && nowMs - lifetime.lastReportedMs <= INCIDENT_RULE.silentAfterMs).length,
    silent: silentLifetimes(lifetimes, nowMs)
  });
}

const DIGEST_SERIES = `FROM ${FRAME_DIGEST_TABLE} d, json_each(d.digest, '$[7]') s WHERE d.service = ? AND d.from_ms >= ? AND d.from_ms < ?`;
const DIGEST_FAILURES = "SUM(CASE WHEN json_extract(s.value, '$[1]') = 1 THEN 0 ELSE MAX(json_extract(s.value, '$[2]') - COALESCE(json_extract(s.value, '$[5]'), 0), 0) END)";
const DIGEST_CANCELLED = "SUM(CASE WHEN json_extract(s.value, '$[1]') = 1 THEN 0 ELSE MIN(MAX(COALESCE(json_extract(s.value, '$[5]'), 0), 0), json_extract(s.value, '$[2]')) END)";
const ROLLUP_MINUTES = `FROM ${APPLICATION_ROLLUP_TABLE} WHERE service = ? AND resolution = ${MINUTE_MS} AND bucket >= ? AND bucket < ? AND operation_present = 1`;
const ROLLUP_FAILURES = "SUM(CASE WHEN failed > COALESCE(cancelled, 0) THEN failed - COALESCE(cancelled, 0) ELSE 0 END)";
const ROLLUP_CANCELLED = "SUM(MIN(MAX(COALESCE(cancelled, 0), 0), events))";
const CANDIDATES = `HAVING failures > 0 OR cancelled > 0 ORDER BY failures DESC, cancelled DESC, operation LIMIT ${MAX_INCIDENT_OPERATIONS + 1}`;
export const INCIDENT_SQL = {
  frameCandidates: `SELECT json_extract(s.value, '$[0]') AS operation, ${DIGEST_FAILURES} AS failures, ${DIGEST_CANCELLED} AS cancelled ${DIGEST_SERIES} GROUP BY 1 ${CANDIDATES}`,
  rollupCandidates: `SELECT operation, ${ROLLUP_FAILURES} AS failures, ${ROLLUP_CANCELLED} AS cancelled ${ROLLUP_MINUTES} GROUP BY operation ${CANDIDATES}`,
  frameHistory: `SELECT from_ms AS fromMs, digest FROM ${FRAME_DIGEST_TABLE} WHERE service = ? AND from_ms >= ? AND from_ms < ? ORDER BY from_ms`,
  frameBudget: `SELECT from_ms AS fromMs FROM ${FRAME_DIGEST_TABLE} WHERE service = ? AND from_ms < ? ORDER BY from_ms DESC LIMIT 1 OFFSET ${INCIDENT_RULE.maxHistoryFrames}`,
  rollupMinutes: `SELECT operation, bucket AS atMs, events, failed, cancelled ${ROLLUP_MINUTES} AND operation IN (SELECT value FROM json_each(?)) ORDER BY bucket`,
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
type RollupRow = { readonly operation: string; readonly atMs: number; readonly events: number; readonly failed: number | null; readonly cancelled: number | null };

function* frameMinutes(rows: Iterable<{ readonly fromMs: number; readonly digest: string }>): Generator<CountRow> {
  for (const { fromMs, digest } of rows) {
    for (const [operation, success, count, , , rawCancelled] of (JSON.parse(digest) as FrameDigestTuple)[7]) {
      const cancelled = success === 1 ? 0 : Math.min(count, Math.max(Number(rawCancelled ?? 0), 0));
      yield { operation, atMs: fromMs - fromMs % MINUTE_MS, events: count, failed: success === 1 ? 0 : Math.max(count - cancelled, 0), cancelled };
    }
  }
}
type LifetimeRow = Omit<ProducerLifetime, "final"> & { readonly final: number };

function readMinutes(db: SqlStatements, service: string, fromMs: number, toMs: number, operations: readonly string[], sampledSinceMs: number): Map<string, { source: IncidentSource; minutes: MinuteCount[] }> {
  const names = JSON.stringify(operations);
  const grouped = new Map(operations.map(operation => [operation, { frames: [] as MinuteCount[], rollups: [] as MinuteCount[] }]));
  for (const { operation, atMs, events, failed, cancelled } of frameMinutes(db.rows(INCIDENT_SQL.frameHistory, service, fromMs, toMs))) {
    const frames = grouped.get(operation)?.frames;
    if (frames === undefined) continue;
    const last = frames.at(-1);
    if (last?.atMs === atMs) frames[frames.length - 1] = { atMs, events: last.events + events, failed: last.failed + failed, cancelled: last.cancelled + cancelled };
    else frames.push({ atMs, events, failed, cancelled });
  }
  for (const { operation, atMs, events, failed, cancelled } of db.rows<RollupRow>(INCIDENT_SQL.rollupMinutes, service, fromMs, toMs, names)) {
    const group = grouped.get(operation);
    const minute = { atMs, events, cancelled: Math.min(events, Math.max(cancelled ?? 0, 0)), failed: Math.max((failed ?? 0) - Math.min(events, Math.max(cancelled ?? 0, 0)), 0) };
    if (group !== undefined && minute.atMs + MINUTE_MS <= Math.min(group.frames[0]?.atMs ?? Infinity, sampledSinceMs)) group.rollups.push(minute);
  }
  return new Map([...grouped].map(([operation, { frames, rollups }]) =>
    [operation, { source: frames.length === 0 ? "rollups" : rollups.length === 0 ? "frames" : "mixed", minutes: [...rollups, ...frames] }]));
}

/** What the service's registration says about its producers. */
export interface ServiceExpectation {
  readonly expectedProducers?: number | null;
  /** A finite service runs to an end, so a producer that stopped reporting is not silent. */
  readonly finite?: boolean;
}

const OPERATION_ORDER: readonly OperationIncidentState[] = ["failing", "unproven", "cancelling", "insufficient", "clear"];
/**
 * Says whether a service has an incident now, from exact frame counts and, for a producer without frames, its unsampled minute rollups.
 * It reads the last 30 minutes, then up to 24 hours or 15,000 frames for at most 20 operations that failed or were cancelled in them.
 */
export function readIncident(db: SqlStatements, service: string, nowMs: number, { expectedProducers = null, finite = false }: ServiceExpectation = {}): IncidentRead {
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
  const judged = judgeProducers(lifetimes, nowMs, expectedProducers);
  const producers: IncidentProducers = finite ? { ...judged, state: judged.reporting > 0 ? "reporting" : lifetimes.length > 0 ? "stopped" : "unknown", stopped: judged.stopped + judged.silentCount, silentCount: 0, silent: [] } : judged;

  const sampledSinceMs = db.rows<{ atMs: number | null }>(INCIDENT_SQL.sampledSince, service, lookbackMs)[0]?.atMs ?? Infinity;
  const framed = new Set(lifetimes.map(lifetime => lifetime.id));
  const unframedSince = (sinceMs: number) => db.rows<{ id: string; sampled: number }>(INCIDENT_SQL.recentSenders, service, sinceMs, toMs - 2 * MINUTE_MS).filter(sender => !framed.has(sender.id));
  const unframed = unframedSince(currentMs);
  const coverage = finite ? {
    ...judgeProducerCoverage({ fromMs: nowMs - INCIDENT_RULE.silentAfterMs, toMs: nowMs, expected: null, basis: "recent-lifetimes", reported: producers.reporting, unframed: unframed.length, silent: [] }),
    reason: "a finite service ends by design, so no producer counts as missing"
  } : incidentCoverage(lifetimes, nowMs, expectedProducers, producers, framed.size > 0 ? unframed.length : unframedSince(lookbackMs).length);
  const overflowed = db.rows<{ events: number }>(INCIDENT_SQL.overflow, service, recentMs, toMs)[0]?.events ?? 0;
  const gaps: string[] = [];
  if (unframed.some(sender => sender.sampled === 1)) gaps.push("a producer sends sampled events and no interval frames, so its failure share is not known");
  if (framed.size > 0 && unframed.some(sender => sender.sampled === 0)) gaps.push("a producer without interval frames sends events beside framed ones; its share of a framed operation is not counted");
  if (overflowed > 0) gaps.push(`${overflowed} operations in the last ${INCIDENT_RULE.maxCurrentMinutes} minutes overflowed their frames and name no operation`);

  const candidates = new Map<string, { failures: number; cancelled: number }>();
  for (const query of [INCIDENT_SQL.rollupCandidates, INCIDENT_SQL.frameCandidates]) {
    for (const row of db.rows<{ operation: string; failures: number; cancelled: number }>(query, service, recentMs, toMs)) candidates.set(row.operation, { failures: row.failures, cancelled: row.cancelled });
  }
  const ordered = [...candidates].sort((left, right) => right[1].failures - left[1].failures || right[1].cancelled - left[1].cancelled || (left[0] < right[0] ? -1 : 1)).map(([operation]) => operation);
  const read = ordered.slice(0, MAX_INCIDENT_OPERATIONS);
  const operations = read.length === 0 ? [] : [...readMinutes(db, service, fromMs, toMs, read, sampledSinceMs)]
    .map(([operation, { source, minutes }]) => judgeOperation(operation, source, minutes, toMs))
    .sort((left, right) => OPERATION_ORDER.indexOf(left.state) - OPERATION_ORDER.indexOf(right.state));
  const moreOperations = ordered.length > read.length;

  const inState = (state: OperationIncidentState): readonly OperationIncident[] => operations.filter(operation => operation.state === state);
  const [failing] = inState("failing");
  const [unproven] = inState("unproven");
  const [cancelling] = inState("cancelling");
  const [state, reason] = ((): [IncidentState, string] => {
    if (failing !== undefined) return ["incident", `${failing.operation}: ${failing.reason}`];
    if (producers.state === "silent") return ["silent", `${producers.silentCount} producer(s) stopped reporting without a final frame and nothing replaced them`];
    if (unproven !== undefined) return ["unknown", `${unproven.operation}: ${unproven.reason}`];
    if (coverage.state === "insufficient") return ["insufficient-coverage", coverage.reason];
    if (gaps[0] !== undefined) return ["unknown", gaps[0]];
    if (cancelling !== undefined) return ["cancelling", `${cancelling.operation}: ${cancelling.reason}`];
    if (active) {
      const insufficient = inState("insufficient").length;
      return ["ok", `no operation meets the incident rule${insufficient === 0 ? "" : `; ${insufficient} that failed had too few events to judge`}`];
    }
    if (finite) return ["idle", `no operation in the last 5 minutes; ${FINITE_COMPLETENESS}`];
    if (producers.state === "reporting") return ["idle", "producers send heartbeats and recorded no operation in the last 5 minutes"];
    if (producers.state === "stopped") return ["stopped", "every producer ended with a final frame; a new one first reports within 5 minutes"];
    return ["unknown", "no event in the last 5 minutes and no producer sends interval frames, so idle and dead look the same"];
  })();
  return { state, reason, atMs: nowMs, fromMs, toMs, rule: INCIDENT_RULE, operations, moreOperations, producers, coverage, gaps, notDetected: INCIDENT_BLIND_SPOT };
}
