import { MAX_DURATION_MS } from "../../src/observe/ingest/model.ts";
import type { ExternalEventRecord, IntervalFrame, IntervalFrameRecord } from "../../src/observe/ingest/model.ts";

const FRAME_BUCKET_MS = 300_000;
const FRAME_MINUTE_MS = 60_000;

export interface FrameEventEvidenceItem {
  readonly producerId: string | null;
  readonly sampledOut: boolean;
}

export type FrameSideStatus = "legacy" | "complete" | "incomplete" | "overflow" | "sampled-unframed" | "mixed";

export interface FrameOperationTotals {
  readonly operation: string;
  successes: number;
  failures: number;
  durationMsSum: number;
  durationMsMax: number;
  successDurationMsSum: number;
  successDurationMsMax: number;
  readonly work: Map<string, { present: number; total: number }>;
  readonly buckets: Map<number, { successes: number; failures: number }>;
  readonly histogram: Map<number, number>;
  firstAtMs: number;
  lastToMs: number;
}

export interface FrameWindowTotals {
  readonly operations: number;
  readonly successes: number;
  readonly failures: number;
  readonly durationMsSum: number;
  readonly durationMsMax: number;
}

export interface FrameOverflowTotals {
  readonly series: number;
  readonly count: number;
  readonly failed: number;
}

export interface FrameSideEvaluation {
  readonly status: FrameSideStatus;
  readonly frameSide: boolean;
  readonly complete: boolean;
  readonly gaps: readonly string[];
  readonly overlappingFrames: number;
  readonly containedFrames: number;
  readonly lifetimes: number;
  readonly overflow: boolean;
  readonly overflowTotals: FrameOverflowTotals | null;
  readonly operations: ReadonlyMap<string, FrameOperationTotals>;
  readonly totals: FrameWindowTotals;
  readonly firstAtMs: number | null;
  readonly lastToMs: number | null;
}

export interface FrameOperationSummary {
  readonly operation: string;
  readonly events: number;
  readonly failed: number;
  readonly durationMsSum: number;
  readonly durationMsMax: number;
  readonly firstAtMs: number;
  readonly lastAtMs: number;
}

export interface FrameCoverageSummary {
  readonly status: FrameSideStatus;
  readonly complete: boolean;
  readonly gaps: readonly string[];
  readonly frames: number;
  readonly lifetimes: number;
  readonly totals: { readonly operations: number; readonly successes: number; readonly failures: number } | null;
  readonly overflow: FrameOverflowTotals | null;
  readonly operations: readonly FrameOperationSummary[];
  readonly firstAtMs: number | null;
  readonly lastToMs: number | null;
}

export interface FrameSideInput {
  readonly frames: readonly IntervalFrameRecord[];
  readonly events: readonly FrameEventEvidenceItem[];
  readonly bounds: { readonly fromMs: number; readonly toMs: number };
  readonly readFromMs?: number;
  readonly nowMs: number;
}

const EMPTY_TOTALS: FrameWindowTotals = { operations: 0, successes: 0, failures: 0, durationMsSum: 0, durationMsMax: 0 };
const RETENTION_MS = 7 * 24 * 60 * 60 * 1000;
const SUCCESS_OUTCOME = "ok";

/** `log4/1`: exact integer millisecond buckets below 8, then four equal buckets per power of two. */
export function histogramBucket(ms: number): number {
  if (!Number.isSafeInteger(ms) || ms < 0 || ms > MAX_DURATION_MS) throw new RangeError("durationMs must be an integer from 0 to 86400000");
  if (ms < 8) return ms;
  const power = Math.floor(Math.log2(ms));
  const width = 2 ** (power - 2);
  return 8 + 4 * (power - 3) + Math.floor((ms - 2 ** power) / width);
}

/** Upper bound of a log4/1 bucket in integer milliseconds. */
export function histogramUpperBound(bucket: number): number {
  if (!Number.isSafeInteger(bucket) || bucket < 0 || bucket > 103) throw new RangeError("bucket must be an integer from 0 to 103");
  if (bucket < 8) return bucket;
  const relative = bucket - 8;
  const power = 3 + Math.floor(relative / 4);
  return 2 ** power + ((relative % 4) + 1) * 2 ** (power - 2);
}

export function mergeHistogram(target: Map<number, number>, source: readonly (readonly number[])[]): void {
  for (const entry of source) {
    const bucket = entry[0];
    const count = entry[1];
    if (bucket === undefined || count === undefined) throw new RangeError("histogram entries must be [bucket, count]");
    target.set(bucket, (target.get(bucket) ?? 0) + count);
  }
}

/** Percentiles are reported as the upper bound of the bucket that holds the quantile; buckets are never averaged. */
export function histogramPercentile(buckets: ReadonlyMap<number, number>, fraction: number): number | null {
  if (!(fraction > 0 && fraction <= 1)) throw new RangeError("fraction must be in (0, 1]");
  const ordered = [...buckets].filter(([, count]) => count > 0).sort((left, right) => left[0] - right[0]);
  const total = ordered.reduce((sum, [, count]) => sum + count, 0);
  if (total === 0) return null;
  const target = Math.ceil(total * fraction);
  let seen = 0;
  for (const [bucket, count] of ordered) {
    seen += count;
    if (seen >= target) return histogramUpperBound(bucket);
  }
  return histogramUpperBound(ordered.at(-1)![0]);
}

export function evidenceFromEvents(events: readonly ExternalEventRecord[]): readonly FrameEventEvidenceItem[] {
  return events.map(record => ({
    producerId: record.event.delivery?.id ?? null,
    sampledOut: record.event.delivery !== undefined && record.event.delivery.sampledOut !== undefined
  }));
}

function emptyOperation(operation: string, firstAtMs: number, lastToMs: number): FrameOperationTotals {
  return {
    operation, successes: 0, failures: 0, durationMsSum: 0, durationMsMax: 0, successDurationMsSum: 0, successDurationMsMax: 0,
    work: new Map(), buckets: new Map(), histogram: new Map(), firstAtMs, lastToMs
  };
}

function overlap(frame: IntervalFrame, bounds: { fromMs: number; toMs: number }): boolean {
  return frame.toMs > bounds.fromMs && frame.fromMs < bounds.toMs;
}

function formatGap(fromMs: number, toMs: number): string {
  return `${new Date(fromMs).toISOString()}..${new Date(toMs).toISOString()}`;
}

function frameIntervalCounts(frame: IntervalFrame): { recorded: number; failed: number } {
  let recorded = frame.overflow.count;
  let failed = frame.overflow.failed;
  for (const series of frame.series) {
    recorded += series.count;
    if (series.outcome !== SUCCESS_OUTCOME) failed += series.count;
  }
  return { recorded, failed };
}

function reconcileLifetimeTotals(producer: string, ordered: readonly IntervalFrameRecord[], gaps: string[]): void {
  const first = ordered[0]?.frame;
  if (first === undefined) return;
  const firstCounts = frameIntervalCounts(first);
  if (first.sequence === 1) {
    let recorded = 0;
    let failed = 0;
    for (const record of ordered) {
      const counts = frameIntervalCounts(record.frame);
      recorded += counts.recorded;
      failed += counts.failed;
      if (record.frame.totals.recorded !== recorded || record.frame.totals.failed !== failed) {
        gaps.push(`producer ${producer} lifetime totals do not reconcile with interval counts at sequence ${record.frame.sequence}: totals recorded ${record.frame.totals.recorded} vs interval counts ${recorded}, totals failed ${record.frame.totals.failed} vs interval counts ${failed}`);
        return;
      }
    }
    return;
  }
  if (first.totals.recorded < firstCounts.recorded || first.totals.failed < firstCounts.failed) {
    gaps.push(`producer ${producer} lifetime totals do not reconcile with interval counts at sequence ${first.sequence}: totals recorded ${first.totals.recorded} vs interval counts ${firstCounts.recorded}, totals failed ${first.totals.failed} vs interval counts ${firstCounts.failed}`);
    return;
  }
  for (let index = 1; index < ordered.length; index++) {
    const previous = ordered[index - 1]!.frame;
    const next = ordered[index]!.frame;
    const counts = frameIntervalCounts(next);
    if (next.sequence === previous.sequence + 1) {
      const deltaRecorded = next.totals.recorded - previous.totals.recorded;
      const deltaFailed = next.totals.failed - previous.totals.failed;
      if (deltaRecorded !== counts.recorded || deltaFailed !== counts.failed) {
        gaps.push(`producer ${producer} lifetime totals do not reconcile with interval counts at sequence ${next.sequence}: totals delta recorded ${deltaRecorded} vs interval counts ${counts.recorded}, totals delta failed ${deltaFailed} vs interval counts ${counts.failed}`);
        return;
      }
    } else if (next.sequence > previous.sequence && (next.totals.recorded < previous.totals.recorded + counts.recorded || next.totals.failed < previous.totals.failed + counts.failed)) {
      gaps.push(`producer ${producer} lifetime totals do not reconcile with interval counts at sequence ${next.sequence}: totals recorded ${next.totals.recorded} vs interval counts ${counts.recorded}, totals failed ${next.totals.failed} vs interval counts ${counts.failed}`);
      return;
    }
  }
}

function addTemporalGap(producer: string, previous: IntervalFrame, next: IntervalFrame, location: string, gaps: string[]): void {
  if (next.fromMs < previous.toMs) {
    gaps.push(`producer ${producer} has a clock regression (toMs backwards) from ${new Date(previous.toMs).toISOString()} to ${new Date(next.fromMs).toISOString()} ${location}`);
  } else if (next.fromMs > previous.toMs) {
    gaps.push(`producer ${producer} has an uncovered interval ${formatGap(previous.toMs, next.fromMs)} ${location}`);
  }
}

/**
 * Evaluates one comparison/read window from interval frames and event delivery evidence.
 *
 * A side is on the frame path when it has frames overlapping the window, frames from a lifetime that spans or
 * remains open at the window, or events from a producer known to send frames. It is complete only when every
 * contributing lifetime has contiguous sequence and time coverage, cumulative totals reconcile with its interval
 * counts, the frames cover the whole window, each count-bearing frame is wholly inside the window, and no frame
 * overflowed.
 */
export function evaluateFrameSide(input: FrameSideInput): FrameSideEvaluation {
  const { frames, bounds, nowMs } = input;
  const readFromMs = input.readFromMs ?? bounds.fromMs;
  const producerIds = new Set(frames.map(record => record.frame.producer.id));
  const overlapping = frames.filter(record => overlap(record.frame, bounds));
  const events = input.events;
  const hasSampledOut = events.some(event => event.sampledOut);
  const legacyEvents = events.some(event => event.producerId === null || !producerIds.has(event.producerId));
  const frameEventProducers = new Set(events.flatMap(event => event.producerId !== null && producerIds.has(event.producerId) ? [event.producerId] : []));

  // Group all retained frames from this read by producer lifetime so gaps outside the overlapping slice are visible.
  const lifetimes = new Map<string, IntervalFrameRecord[]>();
  for (const record of frames) {
    const group = lifetimes.get(record.frame.producer.id) ?? [];
    group.push(record);
    lifetimes.set(record.frame.producer.id, group);
  }
  const groups = [...lifetimes].map(([producer, group]) => {
    const ordered = [...group].sort((left, right) => left.frame.sequence - right.frame.sequence);
    const first = ordered[0]!.frame;
    const last = ordered.at(-1)!.frame;
    const overlaps = ordered.some(record => overlap(record.frame, bounds));
    const endedBefore = last.final && last.toMs <= bounds.fromMs;
    const relevant = overlaps || frameEventProducers.has(producer) || (first.fromMs < bounds.toMs && !endedBefore);
    return { producer, ordered, relevant };
  });
  const relevantGroups = groups.filter(entry => entry.relevant);
  const frameSide = overlapping.length > 0 || frameEventProducers.size > 0 || relevantGroups.length > 0;
  if (!frameSide) {
    if (hasSampledOut) {
      return {
        status: "sampled-unframed", frameSide: false, complete: false, gaps: ["sampledOut events have no interval frames in this window; a sampled population cannot pass for a full one"],
        overlappingFrames: 0, containedFrames: 0, lifetimes: 0, overflow: false, overflowTotals: null, operations: new Map(), totals: EMPTY_TOTALS, firstAtMs: null, lastToMs: null
      };
    }
    return {
      status: "legacy", frameSide: false, complete: false, gaps: [], overlappingFrames: 0, containedFrames: 0, lifetimes: 0, overflow: false, overflowTotals: null,
      operations: new Map(), totals: EMPTY_TOTALS, firstAtMs: null, lastToMs: null
    };
  }

  const gaps: string[] = [];
  if (bounds.fromMs % FRAME_MINUTE_MS !== 0 || bounds.toMs % FRAME_MINUTE_MS !== 0) {
    gaps.push("window boundaries are not aligned to clock minutes; partial edge minutes cannot be read as complete");
  }
  if (legacyEvents) gaps.push("events from producers without interval frames are mixed with frame producers");
  const overlappingProducers = new Set(overlapping.map(record => record.frame.producer.id));
  for (const producer of frameEventProducers) {
    if (!overlappingProducers.has(producer)) gaps.push(`producer ${producer} sent events in this window but no frame covers it`);
  }
  if (hasSampledOut && overlapping.length === 0) {
    return {
      status: "sampled-unframed", frameSide: true, complete: false, gaps: [...gaps, "sampledOut events have no interval frames covering this window"],
      overlappingFrames: 0, containedFrames: 0, lifetimes: 0, overflow: false, overflowTotals: null, operations: new Map(), totals: EMPTY_TOTALS, firstAtMs: null, lastToMs: null
    };
  }

  let overflow = false;
  const overflowTotals = { series: 0, count: 0, failed: 0 };
  for (const { producer, ordered } of relevantGroups) {
    let baseline: IntervalFrameRecord | undefined;
    for (let index = ordered.length - 1; index >= 0; index--) {
      if (ordered[index]!.frame.toMs <= bounds.fromMs) {
        baseline = ordered[index];
        break;
      }
    }
    const selected = ordered.filter(record => record === baseline || overlap(record.frame, bounds));
    const startedAtMs = ordered[0]!.frame.producer.startedAtMs;
    if (ordered.some(record => record.frame.producer.startedAtMs !== startedAtMs)) gaps.push(`producer ${producer} reused its id with a different startedAtMs`);
    for (let index = 1; index < selected.length; index++) {
      const previous = selected[index - 1]!.frame;
      const next = selected[index]!.frame;
      if (next.sequence === previous.sequence + 1) {
        addTemporalGap(producer, previous, next, `between sequences ${previous.sequence} and ${next.sequence}`, gaps);
      } else if (next.sequence > previous.sequence) {
        const from = previous.sequence + 1;
        const to = next.sequence - 1;
        gaps.push(from === to ? `producer ${producer} is missing sequence ${from}` : `producer ${producer} is missing sequences ${from}..${to}`);
        addTemporalGap(producer, previous, next, `before sequence ${next.sequence}`, gaps);
      } else {
        gaps.push(`producer ${producer} has out-of-order sequences ${previous.sequence} and ${next.sequence}`);
      }
    }
    const first = selected[0]?.frame;
    if (first !== undefined && first.sequence !== 1 && first.fromMs > readFromMs && startedAtMs >= nowMs - RETENTION_MS) gaps.push(`producer ${producer} starts at sequence ${first.sequence} without sequence 1`);
    const last = ordered.at(-1)!.frame;
    if (last.toMs < bounds.toMs && !last.final) gaps.push(`producer ${producer} has no final frame after sequence ${last.sequence} at ${new Date(last.toMs).toISOString()}`);
    reconcileLifetimeTotals(producer, selected, gaps);
    for (const record of selected) {
      const frame = record.frame;
      if (!overlap(frame, bounds)) continue;
      const frameOverflow = frame.overflow.series > 0 || frame.overflow.count > 0 || frame.overflow.failed > 0;
      if (frameOverflow) {
        overflow = true;
        overflowTotals.series += frame.overflow.series;
        overflowTotals.count += frame.overflow.count;
        overflowTotals.failed += frame.overflow.failed;
        gaps.push(`producer ${producer} sequence ${frame.sequence} overflowed ${frame.overflow.series} series, ${frame.overflow.count} operations, ${frame.overflow.failed} failed`);
      }
      const holdsCounts = frame.series.length > 0 || frameOverflow;
      if (holdsCounts && (frame.fromMs < bounds.fromMs || frame.toMs > bounds.toMs)) {
        gaps.push(`producer ${producer} sequence ${frame.sequence} straddles the window boundary and cannot be split`);
      }
    }
  }

  const intervals = overlapping.map(record => [Math.max(record.frame.fromMs, bounds.fromMs), Math.min(record.frame.toMs, bounds.toMs)] as const)
    .filter(([from, to]) => to > from).sort((left, right) => left[0] - right[0] || left[1] - right[1]);
  let cursor = bounds.fromMs;
  for (const [from, to] of intervals) {
    if (to <= cursor) continue;
    if (from > cursor) gaps.push(`no interval frame covers ${formatGap(cursor, from)}`);
    cursor = Math.max(cursor, to);
    if (cursor >= bounds.toMs) break;
  }
  if (cursor < bounds.toMs) gaps.push(`no interval frame covers ${formatGap(cursor, bounds.toMs)}`);

  const operations = new Map<string, FrameOperationTotals>();
  let containedFrames = 0;
  let totalOperations = 0;
  let totalSuccesses = 0;
  let totalFailures = 0;
  let durationSum = 0;
  let durationMax = 0;
  let firstAtMs: number | null = null;
  let lastToMs: number | null = null;
  for (const record of overlapping) {
    const frame = record.frame;
    if (frame.fromMs < bounds.fromMs || frame.toMs > bounds.toMs) continue;
    if (frame.series.length > 0 && frame.fromMs >= bounds.fromMs && frame.toMs <= bounds.toMs) containedFrames += 1;
    else if (frame.series.length === 0 && (frame.overflow.series > 0 || frame.overflow.count > 0 || frame.overflow.failed > 0)) containedFrames += 1;
    firstAtMs = firstAtMs === null ? frame.fromMs : Math.min(firstAtMs, frame.fromMs);
    lastToMs = lastToMs === null ? frame.toMs : Math.max(lastToMs, frame.toMs);
    let frameOperations = 0;
    let frameSuccesses = 0;
    let frameFailures = 0;
    for (const series of frame.series) {
      const success = series.outcome === SUCCESS_OUTCOME;
      const operation = operations.get(series.operation) ?? emptyOperation(series.operation, frame.fromMs, frame.toMs);
      operation.firstAtMs = Math.min(operation.firstAtMs, frame.fromMs);
      operation.lastToMs = Math.max(operation.lastToMs, frame.toMs);
      operation.durationMsSum += series.durationMsSum;
      operation.durationMsMax = Math.max(operation.durationMsMax, series.durationMsMax);
      mergeHistogram(operation.histogram, series.buckets);
      const bucketAt = Math.floor(frame.fromMs / FRAME_BUCKET_MS) * FRAME_BUCKET_MS;
      const bucket = operation.buckets.get(bucketAt) ?? { successes: 0, failures: 0 };
      if (success) {
        operation.successes += series.count;
        operation.successDurationMsSum += series.durationMsSum;
        operation.successDurationMsMax = Math.max(operation.successDurationMsMax, series.durationMsMax);
        bucket.successes += series.count;
        for (const [key, work] of Object.entries(series.work)) {
          const present = work[0];
          const total = work[1];
          if (present === undefined || total === undefined) throw new RangeError("series work must be [present, total]");
          const count = operation.work.get(key) ?? { present: 0, total: 0 };
          count.present += present;
          count.total += total;
          operation.work.set(key, count);
        }
      } else {
        operation.failures += series.count;
        bucket.failures += series.count;
      }
      operation.buckets.set(bucketAt, bucket);
      operations.set(series.operation, operation);
      frameOperations += series.count;
      if (success) frameSuccesses += series.count;
      else frameFailures += series.count;
    }
    frameOperations += frame.overflow.count;
    frameSuccesses += frame.overflow.count - frame.overflow.failed;
    frameFailures += frame.overflow.failed;
    totalOperations += frameOperations;
    totalSuccesses += frameSuccesses;
    totalFailures += frameFailures;
    durationSum += frame.series.reduce((sum, series) => sum + series.durationMsSum, 0);
    durationMax = Math.max(durationMax, ...frame.series.map(series => series.durationMsMax), 0);
  }
  const complete = gaps.length === 0 && !overflow;
  const status: FrameSideStatus = legacyEvents ? "mixed" : overflow ? "overflow" : complete ? "complete" : "incomplete";
  return {
    status, frameSide: true, complete, gaps, overlappingFrames: overlapping.length, containedFrames,
    lifetimes: relevantGroups.length, overflow, overflowTotals: overflow ? overflowTotals : null, operations,
    totals: { operations: totalOperations, successes: totalSuccesses, failures: totalFailures, durationMsSum: durationSum, durationMsMax: durationMax },
    firstAtMs, lastToMs
  };
}

export function frameCoverageSummary(evaluation: FrameSideEvaluation): FrameCoverageSummary {
  const operations: FrameOperationSummary[] = evaluation.status === "overflow" ? [] : [...evaluation.operations.values()].map(operation => ({
    operation: operation.operation,
    events: operation.successes + operation.failures,
    failed: operation.failures,
    durationMsSum: operation.durationMsSum,
    durationMsMax: operation.durationMsMax,
    firstAtMs: operation.firstAtMs,
    lastAtMs: operation.lastToMs
  })).sort((left, right) => right.events - left.events || (left.operation < right.operation ? -1 : left.operation > right.operation ? 1 : 0));
  return {
    status: evaluation.status,
    complete: evaluation.complete,
    gaps: evaluation.gaps,
    frames: evaluation.overlappingFrames,
    lifetimes: evaluation.lifetimes,
    totals: evaluation.overlappingFrames === 0 || (!evaluation.complete && evaluation.totals.operations === 0 && evaluation.containedFrames === 0)
      ? null : { operations: evaluation.totals.operations, successes: evaluation.totals.successes, failures: evaluation.totals.failures },
    overflow: evaluation.overflowTotals,
    operations,
    firstAtMs: evaluation.firstAtMs,
    lastToMs: evaluation.lastToMs
  };
}

