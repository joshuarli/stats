export const SCHEMA_VERSION = 1;
export const MAX_BATCH_BYTES = 64 * 1024;
export const MAX_EVENTS = 128;
export const MAX_WORK_MEASUREMENTS = 16;
export const MAX_DURATION_MS = 86_400_000;
export const MAX_WORK_VALUE = 1_000_000_000_000;
/** The receiver takes times after now less the retention and up to the skew ahead of now. */
export const RETENTION_MS = 7 * 86_400_000;
export const MAX_FUTURE_SKEW_MS = 300_000;

export const SERVICE = /^[a-z][a-z0-9-]{0,31}$/u;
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
export const SUCCESS_OUTCOME = "ok";

/** Names this package in every batch; `version` must equal package.json, which a test enforces. */
export const PRODUCER_PACKAGE = { name: "@stats/producer", version: "0.4.0" } as const;
const PRODUCER_FIELD = `,"producer":${JSON.stringify(PRODUCER_PACKAGE)}`;
export const PRODUCER_FIELD_BYTES = PRODUCER_FIELD.length;

export interface Trace {
  readonly traceId: string;
  readonly spanId: string;
  readonly parentSpanId?: string;
}

export interface EventError {
  readonly code: string;
}

export interface Diagnostics {
  readonly version: 1;
  readonly name: string;
  readonly message: string;
  readonly frames: readonly string[];
}

export function boundedDiagnostics(value: Diagnostics): Diagnostics {
  return { version: 1, name: value.name.slice(0, 128), message: value.message.slice(0, 512), frames: value.frames.slice(0, 32).map(frame => frame.slice(0, 512)) };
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

export interface OperationEvent {
  readonly delivery?: ProducerDelivery;
  readonly schemaVersion: typeof SCHEMA_VERSION;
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
  readonly trace?: Trace;
  readonly error?: EventError;
  readonly diagnostics?: Diagnostics;
}

export function workOf(value: Readonly<Record<string, number>>): Readonly<Record<string, number>> | null {
  const keys = Object.keys(value);
  if (keys.length > MAX_WORK_MEASUREMENTS) return null;
  const work: Record<string, number> = {};
  for (const key of keys) {
    const count = value[key];
    if (!WORK_KEY.test(key) || count === undefined || !Number.isSafeInteger(count) || count < 0 || count > MAX_WORK_VALUE) return null;
    work[key] = count;
  }
  return Object.fromEntries(Object.keys(work).sort().map(key => [key, work[key]!]));
}

function plainEvent(event: OperationEvent): Record<string, unknown> {
  return {
    ...(event.delivery === undefined ? {} : { delivery: { id: event.delivery.id, sequence: event.delivery.sequence, accepted: event.delivery.accepted, dropped: event.delivery.dropped, queued: event.delivery.queued, startedAtMs: event.delivery.startedAtMs, atMs: event.delivery.atMs, ...(event.delivery.sampledOut === undefined ? {} : { sampledOut: event.delivery.sampledOut }) } }),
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
    ...(event.diagnostics === undefined ? {} : { diagnostics: boundedDiagnostics(event.diagnostics) })
  };
}

export function encodeEvent(event: OperationEvent): string {
  return JSON.stringify(plainEvent(event));
}

export function encodeBatch(events: readonly OperationEvent[], intervalsJson: readonly string[] = []): string {
  const body = JSON.stringify({ events: events.map(plainEvent) }).slice(0, -1);
  return `${body}${PRODUCER_FIELD}${intervalsJson.length === 0 ? "" : `,"intervals":[${intervalsJson.join(",")}]`}}`;
}
