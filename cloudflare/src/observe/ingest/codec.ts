import { DEFAULT_MESSAGE_POLICY, redactedMessage } from "../core/model.ts";
import { parseStack } from "../core/stack.ts";
import { MAX_FUTURE_SKEW_MS, RETENTION_MS } from "../core/limits.ts";
import {
  ERROR_CODE, EVENT_ID, FRAME_IDLE_MS, FRAME_MINUTE_MS, HOST, INGEST_SCHEMA_VERSION, INSTANCE, MAX_DURATION_MS, MAX_EVENTS, MAX_FRAME_SERIES, MAX_FRAME_SERIES_BYTES,
  MAX_HISTOGRAM_BUCKET, MAX_WORK_MEASUREMENTS, MAX_WORK_VALUE, OPERATION, OUTCOME, PRODUCER_PACKAGE_NAME, PRODUCER_PACKAGE_VERSION, RELEASE, SERVICE_SLUG, SPAN_ID, SUCCESS_OUTCOME, TRACE_ID, WORK_KEY,
  type ProducerPackage, type ProducerDelivery, type ExternalBatch, type ExternalDecode, type ExternalDecodeCode, type ExternalError, type ExternalEvent, type ExternalTrace,
  type FrameOverflow, type FrameProducer, type FrameSeries, type FrameSeriesWork, type FrameTotals, type IntervalFrame
} from "./model.ts";

const FRAME_KEYS = ["schemaVersion", "producer", "sequence", "fromMs", "toMs", "final", "totals", "series", "overflow"] as const;
const PRODUCER_KEYS = ["id", "startedAtMs"] as const;
const TOTALS_KEYS = ["recorded", "failed", "invalid", "sampledOut", "eventsDropped"] as const;
const SERIES_KEYS = ["release", "operation", "outcome", "errorCode", "count", "kept", "durationMsSum", "durationMsMax", "buckets", "work"] as const;
const SERIES_REQUIRED_KEYS = ["release", "operation", "outcome", "count", "kept", "durationMsSum", "durationMsMax", "buckets", "work"] as const;
const OVERFLOW_KEYS = ["series", "count", "failed"] as const;
const utf8 = new TextEncoder();

const EVENT_KEYS = ["delivery", "schemaVersion", "eventId", "atMs", "operation", "outcome", "durationMs", "work", "release", "service", "instance", "host", "trace", "error", "diagnostics"] as const;
const REQUIRED_KEYS = ["schemaVersion", "eventId", "atMs", "operation", "outcome", "durationMs", "work", "release", "service"] as const;
const TRACE_KEYS = ["traceId", "spanId", "parentSpanId"] as const;
const TRACE_REQUIRED_KEYS = ["traceId", "spanId"] as const;
const ERROR_KEYS = ["code"] as const;

export interface DecodeOptions {
  readonly service: string;
  readonly nowMs: number;
}

function fail(code: ExternalDecodeCode, message: string): ExternalDecode {
  return { ok: false, code, message };
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function workOf(value: unknown): Readonly<Record<string, number>> | null {
  if (!isRecord(value) || Object.keys(value).length > MAX_WORK_MEASUREMENTS) return null;
  const work: Record<string, number> = {};
  for (const [key, count] of Object.entries(value)) {
    if (!WORK_KEY.test(key) || typeof count !== "number" || !Number.isSafeInteger(count) || count < 0 || count > MAX_WORK_VALUE) return null;
    work[key] = count;
  }
  return Object.fromEntries(Object.keys(work).sort().map(key => [key, work[key]!]));
}

function traceOf(value: unknown): ExternalTrace | null {
  if (!isRecord(value)) return null;
  if (Object.keys(value).some(key => !(TRACE_KEYS as readonly string[]).includes(key))) return null;
  if (!TRACE_REQUIRED_KEYS.every(key => key in value)) return null;
  const { traceId, spanId, parentSpanId } = value;
  if (typeof traceId !== "string" || !TRACE_ID.test(traceId) || typeof spanId !== "string" || !SPAN_ID.test(spanId)) return null;
  if (parentSpanId !== undefined && (typeof parentSpanId !== "string" || !SPAN_ID.test(parentSpanId) || parentSpanId === spanId)) return null;
  return { traceId, spanId, ...(parentSpanId === undefined ? {} : { parentSpanId: parentSpanId as string }) };
}

function errorOf(value: unknown): ExternalError | null {
  if (!isRecord(value) || Object.keys(value).length !== ERROR_KEYS.length || !ERROR_KEYS.every(key => key in value)) return null;
  const { code } = value;
  return typeof code === "string" && ERROR_CODE.test(code) ? { code } : null;
}

export function diagnosticsOf(value: unknown): import("./model.ts").ExternalDiagnostics | null {
  if (!isRecord(value) || value["version"] !== 1 || typeof value["name"] !== "string" || typeof value["message"] !== "string" || !Array.isArray(value["frames"]) || !value["frames"].every(frame => typeof frame === "string") || Object.keys(value).some(key => !["version", "name", "message", "frames"].includes(key))) return null;
  const frames = parseStack(value["frames"].slice(0, 32).map(frame => (frame as string).slice(0, 512)).join("\n"));
  return { version: 1, name: value["name"].slice(0, 128), message: redactedMessage(value["name"].slice(0, 128), value["message"].slice(0, 512), DEFAULT_MESSAGE_POLICY) ?? "", frames: frames.map(frame => (frame.fn === null ? `    at ${frame.file}:${frame.line}:${frame.column}` : `    at ${frame.fn} (${frame.file}:${frame.line}:${frame.column})`).slice(0, 512)) };
}

function deliveryOf(value: unknown): ProducerDelivery | null {
  if (!isRecord(value)) return null;
  const keys = Object.keys(value).sort().join(",");
  if (keys !== "accepted,atMs,dropped,id,queued,sequence,startedAtMs" && keys !== "accepted,atMs,dropped,id,queued,sampledOut,sequence,startedAtMs") return null;
  if (typeof value["id"] !== "string" || !EVENT_ID.test(value["id"])) return null;
  for (const key of ["sequence", "accepted", "dropped", "queued", "startedAtMs", "atMs"]) {
    const count = value[key];
    if (typeof count !== "number" || !Number.isSafeInteger(count) || count < 0) return null;
  }
  const sampledOut = value["sampledOut"];
  if (sampledOut !== undefined && (typeof sampledOut !== "number" || !Number.isSafeInteger(sampledOut) || sampledOut < 0)) return null;
  const delivery = value as unknown as ProducerDelivery;
  if (!(delivery.sequence > 0 && delivery.sequence <= delivery.accepted && delivery.queued <= delivery.accepted && delivery.startedAtMs > 0 && delivery.atMs >= delivery.startedAtMs)) return null;
  return {
    id: delivery.id, sequence: delivery.sequence, accepted: delivery.accepted, dropped: delivery.dropped, queued: delivery.queued,
    startedAtMs: delivery.startedAtMs, atMs: delivery.atMs, ...(sampledOut === undefined ? {} : { sampledOut: sampledOut as number })
  };
}

function isCount(value: unknown, minimum = 0): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= minimum;
}

function compareText(left: string, right: string): number {
  return left < right ? -1 : left > right ? 1 : 0;
}

function seriesKey(series: Pick<FrameSeries, "release" | "operation" | "outcome" | "errorCode">): string {
  return [series.release, series.operation, series.outcome, series.errorCode ?? ""].join("\u0000");
}

function compareSeries(left: FrameSeries, right: FrameSeries): number {
  return compareText(left.release, right.release) || compareText(left.operation, right.operation) || compareText(left.outcome, right.outcome) || compareText(left.errorCode ?? "", right.errorCode ?? "");
}

function frameProducerOf(value: unknown, options: DecodeOptions): FrameProducer | ExternalDecode {
  if (!isRecord(value) || Object.keys(value).length !== PRODUCER_KEYS.length || !PRODUCER_KEYS.every(key => key in value)) return fail("invalid_producer", "producer must be exactly { id, startedAtMs }");
  const { id, startedAtMs } = value;
  if (typeof id !== "string" || !EVENT_ID.test(id)) return fail("invalid_producer", "producer.id must be 1-64 letters, digits, or ._:- starting with a letter or digit");
  if (!isCount(startedAtMs, 1) || startedAtMs > options.nowMs + MAX_FUTURE_SKEW_MS) return fail("invalid_producer", "producer.startedAtMs must be a positive integer no more than five minutes in the future");
  return { id, startedAtMs };
}

function producerPackageOf(value: unknown): ProducerPackage | null {
  if (!isRecord(value) || Object.keys(value).length !== 2 || !("name" in value) || !("version" in value)) return null;
  const { name, version } = value;
  return typeof name === "string" && PRODUCER_PACKAGE_NAME.test(name) && typeof version === "string" && PRODUCER_PACKAGE_VERSION.test(version) ? { name, version } : null;
}

function frameTotalsOf(value: unknown): FrameTotals | null {
  if (!isRecord(value) || Object.keys(value).length !== TOTALS_KEYS.length || !TOTALS_KEYS.every(key => key in value)) return null;
  const totals: Record<string, number> = {};
  for (const key of TOTALS_KEYS) {
    const count = value[key];
    if (!isCount(count)) return null;
    totals[key] = count;
  }
  return totals as unknown as FrameTotals;
}

function frameOverflowOf(value: unknown): FrameOverflow | null {
  if (!isRecord(value) || Object.keys(value).length !== OVERFLOW_KEYS.length || !OVERFLOW_KEYS.every(key => key in value)) return null;
  const { series, count, failed } = value;
  if (!isCount(series) || !isCount(count) || !isCount(failed)) return null;
  if (series === 0 ? count !== 0 || failed !== 0 : count < series || failed > count) return null;
  return { series, count, failed };
}

function frameSeriesOf(value: unknown): FrameSeries | ExternalDecode {
  if (!isRecord(value)) return fail("invalid_series", "each series entry must be an object");
  const unknown = Object.keys(value).find(key => !(SERIES_KEYS as readonly string[]).includes(key));
  if (unknown !== undefined) return fail("invalid_series", `series has an unexpected field ${unknown}`);
  const missing = SERIES_REQUIRED_KEYS.find(key => !(key in value));
  if (missing !== undefined) return fail("invalid_series", `series is missing ${missing}`);
  const { release, operation, outcome, errorCode, count, kept, durationMsSum, durationMsMax, buckets, work } = value;
  if (typeof release !== "string" || !RELEASE.test(release)) return fail("invalid_series", "series release is invalid");
  if (typeof operation !== "string" || !OPERATION.test(operation)) return fail("invalid_series", "series operation is invalid");
  if (typeof outcome !== "string" || !OUTCOME.test(outcome)) return fail("invalid_series", "series outcome is invalid");
  if (errorCode !== undefined && (typeof errorCode !== "string" || !ERROR_CODE.test(errorCode) || outcome === SUCCESS_OUTCOME)) return fail("invalid_series", "series errorCode is allowed only for a failing outcome");
  if (!isCount(count, 1) || !isCount(kept) || kept > count) return fail("invalid_series", "series count must be positive and kept must be between 0 and count");
  if (!isCount(durationMsSum) || !isCount(durationMsMax) || durationMsMax > MAX_DURATION_MS || durationMsMax > durationMsSum) return fail("invalid_series", "series durations must be non-negative integers with durationMsMax <= durationMsSum and <= 86400000");
  if (!Array.isArray(buckets)) return fail("invalid_histogram", "series buckets must be an array of [bucket, count] pairs");
  const seenBuckets = new Set<number>();
  let bucketTotal = 0;
  const canonicalBuckets: [number, number][] = [];
  for (const entry of buckets) {
    if (!Array.isArray(entry) || entry.length !== 2) return fail("invalid_histogram", "each histogram bucket must be [bucket, count]");
    const pair = entry as readonly unknown[];
    const bucket = pair[0];
    const bucketCount = pair[1];
    if (!isCount(bucket) || bucket > MAX_HISTOGRAM_BUCKET || !isCount(bucketCount, 1) || seenBuckets.has(bucket)) return fail("invalid_histogram", `bucket index must be 0-${MAX_HISTOGRAM_BUCKET}, counts positive and indices unique`);
    seenBuckets.add(bucket);
    bucketTotal += bucketCount;
    if (!Number.isSafeInteger(bucketTotal)) return fail("invalid_histogram", "histogram counts overflow");
    canonicalBuckets.push([bucket, bucketCount]);
  }
  if (bucketTotal !== count) return fail("invalid_histogram", `histogram buckets sum to ${bucketTotal}, not ${count}`);
  canonicalBuckets.sort((left, right) => left[0]! - right[0]!);
  if (!isRecord(work) || Object.keys(work).length > MAX_WORK_MEASUREMENTS) return fail("invalid_series", `series work must be at most ${MAX_WORK_MEASUREMENTS} keys`);
  const canonicalWork: Record<string, FrameSeriesWork> = {};
  for (const key of Object.keys(work).sort()) {
    const entry = work[key];
    if (!WORK_KEY.test(key) || !Array.isArray(entry) || entry.length !== 2 || !isCount(entry[0]) || !isCount(entry[1]) || entry[0] > count) return fail("invalid_series", "series work must map work keys to [present, total] non-negative integers with present <= count");
    canonicalWork[key] = [entry[0], entry[1]];
  }
  if (canonicalBuckets.reduce((sum, [, bucketCount]) => sum + bucketCount, 0) !== count) return fail("invalid_histogram", "histogram counts do not match series count");
  return {
    release, operation, outcome, ...(errorCode === undefined ? {} : { errorCode: errorCode as string }), count, kept,
    durationMsSum, durationMsMax, buckets: canonicalBuckets, work: canonicalWork
  };
}

function intervalFrameOf(value: unknown, options: DecodeOptions): IntervalFrame | ExternalDecode {
  if (!isRecord(value)) return fail("invalid_interval", "each interval frame must be an object");
  const unknown = Object.keys(value).find(key => !(FRAME_KEYS as readonly string[]).includes(key));
  if (unknown !== undefined) return fail("invalid_interval", `interval frame has an unexpected field ${unknown}`);
  if ("schemaVersion" in value && value["schemaVersion"] !== INGEST_SCHEMA_VERSION) return fail("invalid_schema_version", `schemaVersion must be ${INGEST_SCHEMA_VERSION}`);
  const missing = FRAME_KEYS.find(key => !(key in value));
  if (missing !== undefined) return fail("invalid_interval", `interval frame is missing ${missing}`);
  const producer = frameProducerOf(value["producer"], options);
  if ("ok" in producer) return producer;
  const sequence = value["sequence"];
  if (!isCount(sequence, 1)) return fail("invalid_sequence", "sequence must be a positive integer");
  const fromMs = value["fromMs"];
  const toMs = value["toMs"];
  if (!isCount(fromMs, 1) || !isCount(toMs, 1)) return fail("invalid_time", "frame times must be positive integers");
  if (toMs <= fromMs || producer.startedAtMs > fromMs) return fail("invalid_time", "frame must end after it starts and start within its producer lifetime");
  if (toMs <= options.nowMs - RETENTION_MS) return fail("expired_event", `frame is older than the ${RETENTION_MS} ms retention`);
  if (toMs > options.nowMs + MAX_FUTURE_SKEW_MS) return fail("future_event", `frame is more than ${MAX_FUTURE_SKEW_MS} ms in the future`);
  const final = value["final"];
  if (typeof final !== "boolean") return fail("invalid_interval", "final must be a boolean");
  const totals = frameTotalsOf(value["totals"]);
  if (totals === null) return fail("invalid_totals", "totals must hold non-negative integer recorded, failed, invalid, sampledOut and eventsDropped");
  const overflow = frameOverflowOf(value["overflow"]);
  if (overflow === null) return fail("invalid_overflow", "overflow must hold non-negative integer series, count and failed with failed <= count");
  const rawSeries = value["series"];
  if (!Array.isArray(rawSeries) || rawSeries.length > MAX_FRAME_SERIES) return fail("invalid_series", `series must be an array of at most ${MAX_FRAME_SERIES} entries`);
  const series: FrameSeries[] = [];
  const keys = new Set<string>();
  let frameCount = 0;
  let frameFailed = 0;
  let safeCounts = true;
  for (const item of rawSeries) {
    const parsed = frameSeriesOf(item);
    if ("ok" in parsed) return parsed;
    const key = seriesKey(parsed);
    if (keys.has(key)) return fail("invalid_series", "series keys must be unique within a frame");
    keys.add(key);
    series.push(parsed);
    frameCount += parsed.count;
    if (parsed.outcome !== SUCCESS_OUTCOME) frameFailed += parsed.count;
    if (!Number.isSafeInteger(frameCount) || !Number.isSafeInteger(frameFailed)) safeCounts = false;
  }
  series.sort(compareSeries);
  if (utf8.encode(JSON.stringify(series.map(plainSeries))).length > MAX_FRAME_SERIES_BYTES) return fail("interval_too_large", `encoded series exceeds ${MAX_FRAME_SERIES_BYTES} bytes`);
  frameCount += overflow.count;
  frameFailed += overflow.failed;
  if (!safeCounts || !Number.isSafeInteger(frameCount) || !Number.isSafeInteger(frameFailed) || frameCount > totals.recorded || frameFailed > totals.failed) return fail("invalid_totals", "frame counts exceed lifetime totals");
  const holdsCounts = series.length > 0 || overflow.series > 0 || overflow.count > 0 || overflow.failed > 0;
  if (holdsCounts) {
    if (Math.floor(fromMs / FRAME_MINUTE_MS) !== Math.floor((toMs - 1) / FRAME_MINUTE_MS)) return fail("invalid_interval", "a frame holding counts must lie within one clock minute");
  } else if (toMs - fromMs > FRAME_IDLE_MS) return fail("invalid_interval", `an empty frame must last at most ${FRAME_IDLE_MS} ms`);
  return { schemaVersion: INGEST_SCHEMA_VERSION, producer, sequence, fromMs, toMs, final, totals, series, overflow };
}

function eventOf(value: unknown, options: DecodeOptions, seen: Set<string>): ExternalDecode | ExternalEvent {
  if (!isRecord(value)) return fail("invalid_event", "each event must be an object");
  const unknown = Object.keys(value).find(key => !(EVENT_KEYS as readonly string[]).includes(key));
  if (unknown !== undefined) return fail("invalid_event", `event has an unexpected field ${unknown}`);
  const missing = REQUIRED_KEYS.find(key => !(key in value));
  if (missing !== undefined) return fail("invalid_event", `event is missing ${missing}`);
  if (value["schemaVersion"] !== INGEST_SCHEMA_VERSION) return fail("invalid_schema_version", `schemaVersion must be ${INGEST_SCHEMA_VERSION}`);
  const eventId = value["eventId"];
  if (typeof eventId !== "string" || !EVENT_ID.test(eventId)) return fail("invalid_event_id", "eventId must be 1-64 letters, digits, or ._:- starting with a letter or digit");
  if (seen.has(eventId)) return fail("duplicate_event_id", `eventId ${eventId} appears more than once`);
  const service = value["service"];
  if (typeof service !== "string" || !SERVICE_SLUG.test(service) || service !== options.service) return fail("invalid_service", `service must be ${options.service}`);
  const atMs = value["atMs"];
  if (typeof atMs !== "number" || !Number.isSafeInteger(atMs) || atMs <= 0) return fail("invalid_time", "atMs must be a positive integer");
  if (atMs <= options.nowMs - RETENTION_MS) return fail("expired_event", `atMs is older than the ${RETENTION_MS} ms retention`);
  if (atMs > options.nowMs + MAX_FUTURE_SKEW_MS) return fail("future_event", `atMs is more than ${MAX_FUTURE_SKEW_MS} ms in the future`);
  const operation = value["operation"];
  if (typeof operation !== "string" || !OPERATION.test(operation)) return fail("invalid_operation", "operation must be 1-64 letters, digits, or ._- starting with a lowercase letter");
  const outcome = value["outcome"];
  if (typeof outcome !== "string" || !OUTCOME.test(outcome)) return fail("invalid_outcome", "outcome must be 1-32 lowercase letters, digits, or _- starting with a letter");
  const durationMs = value["durationMs"];
  if (typeof durationMs !== "number" || !Number.isSafeInteger(durationMs) || durationMs < 0 || durationMs > MAX_DURATION_MS) return fail("invalid_duration", `durationMs must be an integer from 0 to ${MAX_DURATION_MS}`);
  const work = workOf(value["work"]);
  if (work === null) return fail("invalid_work", `work must be at most ${MAX_WORK_MEASUREMENTS} lowercase keys with non-negative integer counts`);
  const release = value["release"];
  if (typeof release !== "string" || !RELEASE.test(release)) return fail("invalid_release", "release must be 1-64 letters, digits, or ._:+- starting with a letter or digit");
  const instance = value["instance"];
  if (instance !== undefined && (typeof instance !== "string" || !INSTANCE.test(instance))) return fail("invalid_instance", "instance must be 1-128 letters, digits, or ._:- starting with a letter or digit");
  const host = value["host"];
  if (host !== undefined && (typeof host !== "string" || !HOST.test(host))) return fail("invalid_host", "host must be 1-128 letters, digits, or ._:- starting with a letter or digit");
  const trace = value["trace"];
  if (trace !== undefined && traceOf(trace) === null) return fail("invalid_trace", "trace must hold a nonzero 32-hex traceId, 16-hex spanId and optional distinct 16-hex parentSpanId");
  const raised = value["error"];
  const error = raised === undefined ? undefined : errorOf(raised);
  if (error === null) return fail("invalid_error", "error must be exactly { code } with 1-64 lowercase letters, digits, or _.- starting with a letter");
  if (error !== undefined && outcome === SUCCESS_OUTCOME) return fail("invalid_error", `error is allowed only when outcome is not ${SUCCESS_OUTCOME}`);
  const diagnostics = value["diagnostics"] === undefined ? undefined : diagnosticsOf(value["diagnostics"]);
  if (diagnostics === null) return fail("invalid_event", "invalid diagnostics");
  const delivery = value["delivery"] === undefined ? undefined : deliveryOf(value["delivery"]);
  if (delivery === null || (delivery !== undefined && delivery.atMs > options.nowMs + MAX_FUTURE_SKEW_MS)) return fail("invalid_event", "invalid producer delivery evidence");
  seen.add(eventId);
  return {
    ...(delivery === undefined ? {} : { delivery }),
    schemaVersion: INGEST_SCHEMA_VERSION,
    eventId,
    atMs,
    operation,
    outcome,
    durationMs,
    work,
    release,
    service,
    ...(instance === undefined ? {} : { instance: instance as string }),
    ...(host === undefined ? {} : { host: host as string }),
    ...(trace === undefined ? {} : { trace: trace as ExternalTrace }),
    ...(error === undefined ? {} : { error }),
    ...(diagnostics === undefined ? {} : { diagnostics })
  };
}

export function decodeBatchValue(value: unknown, options: DecodeOptions): ExternalDecode {
  if (!isRecord(value)) return fail("invalid_batch", "body must be an object with events");
  const keys = Object.keys(value);
  if (keys.some(key => key !== "events" && key !== "intervals" && key !== "producer")) return fail("invalid_batch", "body must be an object with only events, intervals and producer");
  if (!("events" in value)) return fail("invalid_batch", "body is missing events");
  const raw = value["events"];
  if (!Array.isArray(raw)) return fail("invalid_batch", "events must be an array");
  if (raw.length > MAX_EVENTS) return fail("too_many_events", `events must hold at most ${MAX_EVENTS} entries`);
  const rawIntervals = value["intervals"];
  if (rawIntervals !== undefined && (!Array.isArray(rawIntervals) || rawIntervals.length === 0)) return fail("invalid_intervals", "intervals must be a non-empty array when present");
  if (raw.length === 0 && rawIntervals === undefined) return fail("invalid_batch", "events must be a non-empty array when intervals is absent");
  const producer = value["producer"] === undefined ? undefined : producerPackageOf(value["producer"]);
  if (producer === null) return fail("invalid_producer", "producer must be exactly { name, version } with a package name and a version starting with a digit");
  const seen = new Set<string>();
  const events: ExternalEvent[] = [];
  for (const item of raw) {
    const event = eventOf(item, options, seen);
    if (!("schemaVersion" in event)) return event;
    events.push(event);
  }
  const intervals: IntervalFrame[] = [];
  if (rawIntervals !== undefined) {
    for (const item of rawIntervals) {
      const frame = intervalFrameOf(item, options);
      if (!("schemaVersion" in frame)) return frame;
      intervals.push(frame);
    }
  }
  return { ok: true, batch: { events, ...(rawIntervals === undefined ? {} : { intervals }), ...(producer === undefined ? {} : { producer }) } };
}

export function decodeBatch(text: string, options: DecodeOptions): ExternalDecode {
  let value: unknown;
  try {
    value = JSON.parse(text);
  } catch {
    return fail("invalid_json", "body is not valid JSON");
  }
  return decodeBatchValue(value, options);
}

function plainDelivery(delivery: ProducerDelivery): Record<string, unknown> {
  return {
    id: delivery.id, sequence: delivery.sequence, accepted: delivery.accepted, dropped: delivery.dropped, queued: delivery.queued,
    startedAtMs: delivery.startedAtMs, atMs: delivery.atMs, ...(delivery.sampledOut === undefined ? {} : { sampledOut: delivery.sampledOut })
  };
}

function plainEvent(event: ExternalEvent): Record<string, unknown> {
  return {
    ...(event.delivery === undefined ? {} : { delivery: plainDelivery(event.delivery) }),
    schemaVersion: event.schemaVersion,
    eventId: event.eventId,
    atMs: event.atMs,
    operation: event.operation,
    outcome: event.outcome,
    durationMs: event.durationMs,
    work: Object.fromEntries(Object.keys(event.work).sort().map(key => [key, event.work[key]!])),
    release: event.release,
    service: event.service,
    ...(event.instance === undefined ? {} : { instance: event.instance }),
    ...(event.host === undefined ? {} : { host: event.host }),
    ...(event.trace === undefined ? {} : { trace: { traceId: event.trace.traceId, spanId: event.trace.spanId, ...(event.trace.parentSpanId === undefined ? {} : { parentSpanId: event.trace.parentSpanId }) } }),
    ...(event.error === undefined ? {} : { error: { code: event.error.code } }),
    ...(event.diagnostics === undefined ? {} : { diagnostics: event.diagnostics })
  };
}

export function encodeEvent(event: ExternalEvent): string {
  return JSON.stringify(plainEvent(event));
}

function plainSeries(series: FrameSeries): Record<string, unknown> {
  return {
    release: series.release,
    operation: series.operation,
    outcome: series.outcome,
    ...(series.errorCode === undefined ? {} : { errorCode: series.errorCode }),
    count: series.count,
    kept: series.kept,
    durationMsSum: series.durationMsSum,
    durationMsMax: series.durationMsMax,
    buckets: [...series.buckets].sort((left, right) => left[0]! - right[0]!).map(([bucket, count]) => [bucket, count]),
    work: Object.fromEntries(Object.keys(series.work).sort().map(key => [key, [...series.work[key]!]]))
  };
}

function plainFrame(frame: IntervalFrame): Record<string, unknown> {
  const series = [...frame.series].sort(compareSeries).map(plainSeries);
  return {
    schemaVersion: frame.schemaVersion,
    producer: { id: frame.producer.id, startedAtMs: frame.producer.startedAtMs },
    sequence: frame.sequence,
    fromMs: frame.fromMs,
    toMs: frame.toMs,
    final: frame.final,
    totals: { recorded: frame.totals.recorded, failed: frame.totals.failed, invalid: frame.totals.invalid, sampledOut: frame.totals.sampledOut, eventsDropped: frame.totals.eventsDropped },
    series,
    overflow: { series: frame.overflow.series, count: frame.overflow.count, failed: frame.overflow.failed }
  };
}

export function encodeIntervalFrame(frame: IntervalFrame): string {
  return JSON.stringify(plainFrame(frame));
}

export function encodeBatch(batch: ExternalBatch): string {
  const intervals = batch.intervals;
  return JSON.stringify({ events: batch.events.map(plainEvent), ...(batch.producer === undefined ? {} : { producer: { name: batch.producer.name, version: batch.producer.version } }), ...(intervals === undefined || intervals.length === 0 ? {} : { intervals: intervals.map(plainFrame) }) });
}
