/** Interval-frame aggregation and canonical encoding shared by the producer. */

export const FRAME_MINUTE_MS = 60_000;
export const FRAME_IDLE_MS = 5 * FRAME_MINUTE_MS;
export const MAX_FRAME_SERIES = 32;
export const MAX_FRAME_SERIES_BYTES = 48 * 1024;
export const MAX_HISTOGRAM_BUCKET = 103;
export const FRAME_QUEUE_LIMIT = 15;
export const SUCCESS_OUTCOME = "ok";

export interface FrameTotals {
  recorded: number;
  failed: number;
  invalid: number;
  sampledOut: number;
  eventsDropped: number;
}

export interface FrameSeriesAccumulator {
  readonly release: string;
  readonly operation: string;
  readonly outcome: string;
  readonly errorCode: string | undefined;
  count: number;
  kept: number;
  durationMsSum: number;
  durationMsMax: number;
  readonly buckets: Map<number, number>;
  readonly work: Map<string, { present: number; total: number }>;
}

export interface FrameSeriesPlain {
  readonly release: string;
  readonly operation: string;
  readonly outcome: string;
  readonly errorCode?: string;
  readonly count: number;
  readonly kept: number;
  readonly durationMsSum: number;
  readonly durationMsMax: number;
  readonly buckets: readonly (readonly [number, number])[];
  readonly work: Readonly<Record<string, readonly [number, number]>>;
}

export interface IntervalFramePlain {
  readonly schemaVersion: 1;
  readonly producer: { readonly id: string; readonly startedAtMs: number };
  readonly sequence: number;
  readonly fromMs: number;
  readonly toMs: number;
  readonly final: boolean;
  readonly totals: FrameTotals;
  readonly series: readonly FrameSeriesPlain[];
  readonly overflow: { readonly series: number; readonly count: number; readonly failed: number };
}

/** `log4/1`: exact integer milliseconds below 8, then four equal buckets per power of two. */
export function histogramBucket(ms: number): number {
  if (!Number.isSafeInteger(ms) || ms < 0 || ms > 86_400_000) throw new RangeError("durationMs must be an integer from 0 to 86400000");
  if (ms < 8) return ms;
  const power = Math.floor(Math.log2(ms));
  const width = 2 ** (power - 2);
  return 8 + 4 * (power - 3) + Math.floor((ms - 2 ** power) / width);
}

export function seriesKeyOf(release: string, operation: string, outcome: string, errorCode: string | undefined): string {
  return `${release}\u0000${operation}\u0000${outcome}\u0000${errorCode ?? ""}`;
}

export function compareSeriesFields(left: { release: string; operation: string; outcome: string; errorCode: string | undefined }, right: { release: string; operation: string; outcome: string; errorCode: string | undefined }): number {
  const keys: readonly (keyof typeof left)[] = ["release", "operation", "outcome", "errorCode"];
  for (const key of keys) {
    const a = key === "errorCode" ? left.errorCode ?? "" : left[key];
    const b = key === "errorCode" ? right.errorCode ?? "" : right[key];
    if (a < b) return -1;
    if (a > b) return 1;
  }
  return 0;
}

export function accumulateSeries(
  series: Map<string, FrameSeriesAccumulator>,
  fields: { release: string; operation: string; outcome: string; errorCode: string | undefined },
  durationMs: number,
  work: Readonly<Record<string, number>>
): FrameSeriesAccumulator {
  const key = seriesKeyOf(fields.release, fields.operation, fields.outcome, fields.errorCode);
  let entry = series.get(key);
  if (entry === undefined) {
    entry = {
      ...fields,
      count: 0, kept: 0, durationMsSum: 0, durationMsMax: 0,
      buckets: new Map(), work: new Map()
    };
    series.set(key, entry);
  }
  entry.count += 1;
  entry.durationMsSum += durationMs;
  entry.durationMsMax = Math.max(entry.durationMsMax, durationMs);
  const bucket = histogramBucket(durationMs);
  entry.buckets.set(bucket, (entry.buckets.get(bucket) ?? 0) + 1);
  for (const [name, value] of Object.entries(work)) {
    const current = entry.work.get(name);
    if (current === undefined) entry.work.set(name, { present: 1, total: value });
    else { current.present += 1; current.total += value; }
  }
  return entry;
}

function plainSeries(entry: FrameSeriesAccumulator): FrameSeriesPlain {
  const buckets: [number, number][] = [...entry.buckets].filter(([, count]) => count > 0).sort((left, right) => left[0] - right[0]);
  const work: Record<string, [number, number]> = {};
  for (const name of [...entry.work.keys()].sort()) {
    const value = entry.work.get(name)!;
    work[name] = [value.present, value.total];
  }
  return {
    release: entry.release,
    operation: entry.operation,
    outcome: entry.outcome,
    ...(entry.errorCode === undefined ? {} : { errorCode: entry.errorCode }),
    count: entry.count,
    kept: entry.kept,
    durationMsSum: entry.durationMsSum,
    durationMsMax: entry.durationMsMax,
    buckets,
    work
  };
}

export function buildIntervalFrame(options: {
  readonly producer: { readonly id: string; readonly startedAtMs: number };
  readonly sequence: number;
  readonly fromMs: number;
  readonly toMs: number;
  readonly final: boolean;
  readonly totals: FrameTotals;
  readonly series: ReadonlyMap<string, FrameSeriesAccumulator>;
}): IntervalFramePlain {
  const ordered = [...options.series.values()].sort(compareSeriesFields);
  const included: FrameSeriesPlain[] = [];
  let encodedSeriesBytes = 2; // []
  let overflowSeries = 0;
  let overflowCount = 0;
  let overflowFailed = 0;
  for (const entry of ordered) {
    const plain = plainSeries(entry);
    if (included.length < MAX_FRAME_SERIES) {
      const entryBytes = JSON.stringify(plain).length;
      const nextBytes = encodedSeriesBytes + entryBytes + (included.length === 0 ? 0 : 1);
      if (nextBytes <= MAX_FRAME_SERIES_BYTES) {
        encodedSeriesBytes = nextBytes;
        included.push(plain);
        continue;
      }
    }
    overflowSeries += 1;
    overflowCount += entry.count;
    if (entry.outcome !== SUCCESS_OUTCOME) overflowFailed += entry.count;
  }
  return {
    schemaVersion: 1,
    producer: { id: options.producer.id, startedAtMs: options.producer.startedAtMs },
    sequence: options.sequence,
    fromMs: options.fromMs,
    toMs: options.toMs,
    final: options.final,
    totals: {
      recorded: options.totals.recorded,
      failed: options.totals.failed,
      invalid: options.totals.invalid,
      sampledOut: options.totals.sampledOut,
      eventsDropped: options.totals.eventsDropped
    },
    series: included,
    overflow: { series: overflowSeries, count: overflowCount, failed: overflowFailed }
  };
}

export function encodeIntervalFrame(frame: IntervalFramePlain): string {
  return JSON.stringify(frame);
}
