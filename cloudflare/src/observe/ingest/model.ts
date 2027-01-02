export const INGEST_SCHEMA_VERSION = 1;
export const MAX_BATCH_BYTES = 64 * 1024;
export const MAX_EVENTS = 128;
export const MAX_WORK_MEASUREMENTS = 16;
export const MAX_BATCHES_PER_WINDOW = 120;
export const RATE_LIMIT_WINDOW_MS = 60_000;
export const MAX_DURATION_MS = 86_400_000;
export const MAX_WORK_VALUE = 1_000_000_000_000;
export const PROVENANCE = "application";
export const MAX_FRAME_SERIES = 32;
export const MAX_FRAME_SERIES_BYTES = 48 * 1024;
export const FRAME_MINUTE_MS = 60_000;
export const FRAME_IDLE_MS = 5 * 60_000;
export const HISTOGRAM_BUCKETS = 104;
export const MAX_HISTOGRAM_BUCKET = HISTOGRAM_BUCKETS - 1;

export const SERVICE_SLUG = /^[a-z][a-z0-9-]{0,31}$/u;
export const EVENT_ID = /^[A-Za-z0-9][A-Za-z0-9._:-]{0,63}$/u;
export const OPERATION = /^[a-z][A-Za-z0-9_.-]{0,63}$/u;
export const OUTCOME = /^[a-z][a-z0-9_-]{0,31}$/u;
export const RELEASE = /^[A-Za-z0-9][A-Za-z0-9._:+-]{0,63}$/u;
export const INSTANCE = /^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$/u;
export const HOST = /^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$/u;
export const WORK_KEY = /^[a-z][a-z0-9_]{0,31}$/u;
export const TRACE_ID = /^(?!0{32})[0-9a-f]{32}$/u;
export const SPAN_ID = /^(?!0{16})[0-9a-f]{16}$/u;
export const ERROR_CODE = /^[a-z][a-z0-9_.-]{0,63}$/u;
export const PRODUCER_PACKAGE_NAME = /^[A-Za-z@][A-Za-z0-9@._/-]{0,63}$/u;
export const PRODUCER_PACKAGE_VERSION = /^[0-9][A-Za-z0-9._+-]{0,63}$/u;
export const SUCCESS_OUTCOME = "ok";

/** What a workload read can group its events by. */
export const WORKLOAD_GROUPINGS = ["host", "release", "backend", "operation", "outcome"] as const;
export type WorkloadGrouping = (typeof WORKLOAD_GROUPINGS)[number];
/** An operation named `NAME.job.BACKEND` is a job that ran on that execution backend. Any other operation has no backend. */
export const WORKLOAD_BACKENDS = ["native", "container"] as const;
/** The backend filter that keeps every job, whichever backend ran it. */
export const ANY_BACKEND = "any";
export const MAX_WORKLOAD_GROUPS = 100;
export const MAX_WORKLOAD_OUTCOMES = 16;
export const MAX_WORKLOAD_RELEASES = 16;
export const DURATION_UNKNOWN = "duration_unknown";

export interface ExternalTrace {
  readonly traceId: string;
  readonly spanId: string;
  readonly parentSpanId?: string;
}

export interface ExternalError {
  readonly code: string;
}

export interface ExternalDiagnostics {
  readonly version: 1;
  readonly name: string;
  readonly message: string;
  readonly frames: readonly string[];
}

export interface ProducerDelivery {
  readonly id: string;
  readonly sequence: number;
  readonly accepted: number;
  readonly dropped: number;
  readonly queued: number;
  readonly startedAtMs: number;
  readonly atMs: number;
  readonly sampledOut?: number;
}

export interface ExternalEvent {
  readonly delivery?: ProducerDelivery;
  readonly schemaVersion: typeof INGEST_SCHEMA_VERSION;
  readonly eventId: string;
  readonly atMs: number;
  readonly operation: string;
  readonly outcome: string;
  readonly durationMs: number;
  readonly work: Readonly<Record<string, number>>;
  readonly release: string;
  readonly service: string;
  readonly instance?: string;
  readonly host?: string;
  readonly trace?: ExternalTrace;
  readonly error?: ExternalError;
  readonly diagnostics?: ExternalDiagnostics;
}

export interface ApplicationFailure {
  readonly fingerprint: string;
  readonly invocationKey: string;
  readonly code: string;
  readonly prepared?: import("../core/model.ts").PreparedError;
}

export interface ReceivedEvent {
  readonly event: ExternalEvent;
  readonly failure: ApplicationFailure | null;
}

export interface FrameProducer {
  readonly id: string;
  readonly startedAtMs: number;
}

export interface FrameTotals {
  readonly recorded: number;
  readonly failed: number;
  readonly invalid: number;
  readonly sampledOut: number;
  readonly eventsDropped: number;
}

export type FrameSeriesWork = readonly number[];

export interface FrameSeries {
  readonly release: string;
  readonly operation: string;
  readonly outcome: string;
  readonly errorCode?: string;
  readonly count: number;
  readonly kept: number;
  readonly durationMsSum: number;
  readonly durationMsMax: number;
  readonly buckets: readonly (readonly number[])[];
  readonly work: Readonly<Record<string, FrameSeriesWork>>;
}

export interface FrameOverflow {
  readonly series: number;
  readonly count: number;
  readonly failed: number;
}

export interface IntervalFrame {
  readonly schemaVersion: typeof INGEST_SCHEMA_VERSION;
  readonly producer: FrameProducer;
  readonly sequence: number;
  readonly fromMs: number;
  readonly toMs: number;
  readonly final: boolean;
  readonly totals: FrameTotals;
  readonly series: readonly FrameSeries[];
  readonly overflow: FrameOverflow;
}

export interface IntervalFrameRecord {
  readonly service: string;
  readonly receivedAtMs: number;
  readonly provenance: typeof PROVENANCE;
  readonly frame: IntervalFrame;
}

/** A series reduced to what coverage and operation totals read; the histogram and work sums stay in the stored frame. */
export type FrameSeriesDigest = Pick<FrameSeries, "operation" | "outcome" | "count" | "durationMsSum" | "durationMsMax"> & Partial<Pick<FrameSeries, "buckets" | "work">>;

/** What coverage reads of a frame: its position, its lifetime totals and its series merged per operation and success. */
export interface FrameDigest {
  readonly producer: FrameProducer;
  readonly sequence: number;
  readonly fromMs: number;
  readonly toMs: number;
  readonly final: boolean;
  readonly totals: Pick<FrameTotals, "recorded" | "failed">;
  readonly series: readonly FrameSeriesDigest[];
  readonly overflow: FrameOverflow;
}

export interface FrameDigestRecord {
  readonly frame: FrameDigest;
}

/** The package that built a batch, as its own name and version; frame producers identify a process lifetime instead. */
export interface ProducerPackage {
  readonly name: string;
  readonly version: string;
}

export interface ProducerPackageRecord extends ProducerPackage {
  readonly lastSeenAtMs: number;
}

export interface ExternalProducers {
  readonly producers: readonly ProducerPackageRecord[];
}

export interface ExternalBatch {
  readonly events: readonly ExternalEvent[];
  readonly intervals?: readonly IntervalFrame[];
  readonly producer?: ProducerPackage;
}

export interface ExternalEventRecord {
  readonly eventId: string;
  readonly service: string;
  readonly receivedAtMs: number;
  readonly provenance: typeof PROVENANCE;
  readonly event: ExternalEvent;
}

/** Retained events of a window. Raw events are complete only after `removedThroughMs`; null when the service has lost none. */
export interface ExternalRead {
  readonly events: readonly ExternalEventRecord[];
  readonly removedThroughMs: number | null;
  readonly frames?: readonly IntervalFrameRecord[];
}

/** Checks the shape of an /external response body, whose records the store already validated at ingestion. */
export function externalRead(body: unknown): ExternalRead {
  const { events, removedThroughMs, frames } = (body ?? {}) as { readonly events?: unknown; readonly removedThroughMs?: unknown; readonly frames?: unknown };
  if (!Array.isArray(events)) throw new Error("observe external read returned no events array");
  if (removedThroughMs !== null && !Number.isSafeInteger(removedThroughMs)) throw new Error("observe external read returned no removal floor");
  if (frames !== undefined && !Array.isArray(frames)) throw new Error("observe external read returned invalid frames");
  return { events: events as readonly ExternalEventRecord[], removedThroughMs: removedThroughMs as number | null, ...(frames === undefined ? {} : { frames: frames as readonly IntervalFrameRecord[] }) };
}

export interface ExternalFilter {
  readonly fromMs?: number;
  readonly toMs?: number;
  readonly limit?: number;
  /** `false` reads the events alone. */
  readonly frames?: boolean;
}

export type ExternalDecodeCode =
  | "invalid_json"
  | "invalid_batch"
  | "too_many_events"
  | "invalid_event"
  | "invalid_schema_version"
  | "invalid_event_id"
  | "duplicate_event_id"
  | "invalid_time"
  | "expired_event"
  | "future_event"
  | "invalid_operation"
  | "invalid_outcome"
  | "invalid_duration"
  | "invalid_work"
  | "invalid_release"
  | "invalid_service"
  | "invalid_instance"
  | "invalid_host"
  | "invalid_trace"
  | "invalid_error"
  | "invalid_intervals"
  | "invalid_interval"
  | "invalid_producer"
  | "invalid_sequence"
  | "invalid_totals"
  | "invalid_series"
  | "invalid_histogram"
  | "invalid_overflow"
  | "interval_too_large";

export type ExternalDecode =
  | { readonly ok: true; readonly batch: ExternalBatch }
  | { readonly ok: false; readonly code: ExternalDecodeCode; readonly message: string };

export type ExternalIngest =
  | { readonly ok: true; readonly accepted: number; readonly duplicate: number }
  | { readonly ok: false; readonly code: "rate_limited" | "event_conflict" | "expired_event" };
