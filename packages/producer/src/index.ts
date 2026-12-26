import {
  encodeBatch, encodeEvent, ERROR_CODE, EVENT_ID, HOST, INSTANCE, MAX_BATCH_BYTES, MAX_DURATION_MS, MAX_EVENTS, MAX_FUTURE_SKEW_MS, OPERATION, OUTCOME, PRODUCER_FIELD_BYTES, RELEASE, RETENTION_MS, SERVICE, SUCCESS_OUTCOME, TRACE_ID, SPAN_ID,
  boundedDiagnostics, workOf, type Diagnostics, type OperationEvent, type Trace
} from "./protocol.ts";
import {
  FRAME_IDLE_MS, FRAME_MINUTE_MS, FRAME_QUEUE_LIMIT, accumulateSeries, buildIntervalFrame, encodeIntervalFrame, type FrameSeriesAccumulator, type FrameTotals
} from "./frames.ts";

export type { Diagnostics, EventError, OperationEvent, Trace } from "./protocol.ts";
export { MAX_BATCH_BYTES, MAX_EVENTS, PRODUCER_PACKAGE, SCHEMA_VERSION } from "./protocol.ts";
export { formatTraceparent, parseTraceparent, sampledTraceFlags, traceFlagsSampled, type TraceParent } from "./trace-context.ts";

/** Whether a success with this trace ID is kept at `rate`: the decision `sample` makes, so a caller can give a related event the same fate. */
export function traceSampled(traceId: string, rate: number): boolean {
  if (rate >= 1) return true;
  if (rate <= 0) return false;
  let hash = 2166136261;
  for (let index = 0; index < traceId.length; index += 1) {
    hash ^= traceId.charCodeAt(index);
    hash = Math.imul(hash, 16777619) >>> 0;
  }
  return hash / 4294967296 < rate;
}

const MAX_ACK_BYTES = 4096;
const DEFAULT_QUEUE_LIMIT = 256;
const MAX_QUEUE_LIMIT = 256;
const DEFAULT_BATCH_SIZE = 64;
const DEFAULT_FLUSH_INTERVAL_MS = 5000;
const DEFAULT_TIMEOUT_MS = 5000;
const DEFAULT_MAX_RETRIES = 5;
const DEFAULT_BACKOFF_BASE_MS = 250;
const DEFAULT_MAX_RETRY_AFTER_MS = 30_000;

export interface ProducerConfig {
  readonly endpoint: string;
  readonly service: string;
  readonly token: string | (() => string);
  readonly release: string;
  readonly instance?: string;
  readonly host?: string;
  readonly queueLimit?: number;
  readonly batchSize?: number;
  readonly flushIntervalMs?: number;
  readonly timeoutMs?: number;
  readonly maxRetries?: number;
  readonly backoffBaseMs?: number;
  readonly maxRetryAfterMs?: number;
  readonly fetch?: typeof fetch;
  readonly random?: () => number;
  readonly sleep?: (ms: number) => Promise<void>;
  readonly now?: () => number;
  readonly newEventId?: () => string;
  readonly producerId?: string;
  readonly frames?: boolean;
  readonly sample?: Readonly<Record<string, number>>;
}

export type BindingProducerConfig = Omit<ProducerConfig, "endpoint" | "token" | "fetch"> & {
  readonly postBatch: (body: string, signal: AbortSignal) => Promise<Response>;
};

/**
 * The trace of a recorded operation. `sampled` is the root's keep decision, read from an incoming traceparent with
 * `traceFlagsSampled`; omit it where this service starts the trace, which then decides by its own rate. It is never sent.
 */
export interface TraceInput extends Trace {
  readonly sampled?: boolean;
}

export interface OperationInput {
  readonly release?: string;
  readonly operation: string;
  readonly outcome: string;
  readonly durationMs: number;
  readonly work?: Readonly<Record<string, number>>;
  readonly eventId?: string;
  readonly atMs?: number;
  readonly instance?: string;
  readonly host?: string;
  readonly trace?: TraceInput;
  readonly errorCode?: string;
  readonly diagnostics?: Diagnostics;
}

export interface ProducerStats {
  readonly queued: number;
  readonly dropped: number;
  readonly sent: number;
  readonly duplicates: number;
  readonly batches: number;
  readonly retries: number;
  readonly lastError: string | null;
}

export interface Producer {
  record(event: OperationInput): void;
  /** Whether this service, as the root of a trace, keeps success detail for `operation` at `traceId`: its configured rate's decision, or true with none. Send it downstream with `sampledTraceFlags`. */
  sampled(operation: string, traceId: string): boolean;
  flush(): Promise<void>;
  shutdown(): Promise<void>;
  stats(): ProducerStats;
}

const EMPTY_STATS: ProducerStats = { queued: 0, dropped: 0, sent: 0, duplicates: 0, batches: 0, retries: 0, lastError: null };

function disabledProducer(): Producer {
  return {
    record: () => {},
    sampled: () => true,
    flush: () => Promise.resolve(),
    shutdown: () => Promise.resolve(),
    stats: () => EMPTY_STATS
  };
}

function bound(value: number | undefined, fallback: number, low: number, high: number): number {
  if (value === undefined) return fallback;
  if (!Number.isSafeInteger(value) || value < low || value > high) throw new TypeError(`producer limit must be an integer from ${low} to ${high}`);
  return value;
}

function defaultEventId(): string {
  const randomUUID = (globalThis.crypto as { randomUUID?: () => string } | undefined)?.randomUUID;
  if (typeof randomUUID === "function") return randomUUID.call(globalThis.crypto);
  return `${Date.now().toString(36)}-${Math.floor(Math.random() * 1_000_000_000).toString(36)}`;
}

function serverMessage(error: unknown): string {
  return error instanceof Error && (error.name === "TimeoutError" || error.name === "AbortError") ? "timeout" : "network";
}

export function createProducer(config?: ProducerConfig | null): Producer {
  return configuredProducer(config);
}

export function createBindingProducer(config?: BindingProducerConfig | null): Producer {
  return configuredProducer(config);
}

function configuredProducer(config?: ProducerConfig | BindingProducerConfig | null): Producer {
  if (config === undefined || config === null) return disabledProducer();
  const settings = config;
  const service = settings.service.trim();
  const release = settings.release.trim();
  if (service === "" || release === "") return disabledProducer();
  let delivery: { readonly kind: "binding"; readonly post: BindingProducerConfig["postBatch"] } | { readonly kind: "http"; readonly target: string; readonly fetch: typeof fetch; readonly token: () => string };
  if ("postBatch" in settings) {
    if (typeof settings.postBatch !== "function") throw new TypeError("postBatch must be a function");
    delivery = { kind: "binding", post: settings.postBatch };
  } else {
    const endpoint = settings.endpoint.trim();
    const staticToken = typeof settings.token === "string" ? settings.token.trim() : null;
    if (endpoint === "" || staticToken === "") return disabledProducer();
    let base: URL;
    try { base = new URL(endpoint); } catch { throw new TypeError("endpoint must be a URL"); }
    if ((base.protocol !== "https:" && base.protocol !== "http:") || base.pathname !== "/" || base.search !== "" || base.hash !== "" || base.username !== "" || base.password !== "") throw new TypeError("endpoint must be a bare http or https origin");
    const fetchFn = settings.fetch ?? globalThis.fetch;
    if (typeof fetchFn !== "function") return disabledProducer();
    delivery = { kind: "http", target: new URL(`/ingest/observe/v1/${encodeURIComponent(service)}/batches`, base).toString(), fetch: fetchFn, token: () => typeof settings.token === "string" ? settings.token : settings.token() };
  }
  if (!SERVICE.test(service)) throw new TypeError("service must be 1-32 lowercase letters, digits, or hyphens, starting with a letter");
  if (!RELEASE.test(release)) throw new TypeError("release must be 1-64 letters, digits, or ._:+- starting with a letter or digit");
  if (config.instance !== undefined && !INSTANCE.test(config.instance)) throw new TypeError("instance must be 1-128 letters, digits, or ._:- starting with a letter or digit");
  if (config.host !== undefined && !HOST.test(config.host)) throw new TypeError("host must be 1-128 letters, digits, or ._:- starting with a letter or digit");
  if (config.frames !== undefined && typeof config.frames !== "boolean") throw new TypeError("frames must be a boolean");
  if (config.producerId !== undefined && !EVENT_ID.test(config.producerId)) throw new TypeError("producerId must be 1-64 letters, digits, or ._:- starting with a letter or digit");
  const sample: Record<string, number> = {};
  if (config.sample !== undefined) {
    for (const [operation, rate] of Object.entries(config.sample)) {
      if (!OPERATION.test(operation)) throw new TypeError("sample operation must be 1-64 letters, digits, or ._- starting with a lowercase letter");
      if (typeof rate !== "number" || !Number.isFinite(rate) || rate < 0 || rate > 1) throw new TypeError("sample rate must be a number from 0 to 1");
      sample[operation] = rate;
    }
  }
  const samplingEnabled = Object.keys(sample).length > 0;
  const framesEnabled = config.frames === true;
  const queueLimit = bound(config.queueLimit, DEFAULT_QUEUE_LIMIT, 1, MAX_QUEUE_LIMIT);
  const batchSize = bound(config.batchSize, DEFAULT_BATCH_SIZE, 1, MAX_EVENTS);
  const flushIntervalMs = bound(config.flushIntervalMs, DEFAULT_FLUSH_INTERVAL_MS, 1, 3_600_000);
  const timeoutMs = bound(config.timeoutMs, DEFAULT_TIMEOUT_MS, 1, 120_000);
  const maxRetries = bound(config.maxRetries, DEFAULT_MAX_RETRIES, 0, 10);
  const backoffBaseMs = bound(config.backoffBaseMs, DEFAULT_BACKOFF_BASE_MS, 1, 60_000);
  const maxRetryAfterMs = bound(config.maxRetryAfterMs, DEFAULT_MAX_RETRY_AFTER_MS, 1, 300_000);
  const random = config.random ?? Math.random;
  const sleep = config.sleep ?? ((ms: number) => new Promise<void>(resolve => setTimeout(resolve, ms)));
  const now = config.now ?? Date.now;
  const newEventId = config.newEventId ?? defaultEventId;
  const encoder = new TextEncoder();

  const producerId = config.producerId ?? defaultEventId();
  const startedAtMs = now();
  let accepted = 0;
  const successQueue: { event: OperationEvent; size: number }[] = [];
  const failureQueue: { event: OperationEvent; size: number }[] = [];
  interface BuiltFrame { readonly sequence: number; readonly toMs: number; readonly json: string; readonly size: number; }
  const frameQueue: BuiltFrame[] = [];
  const totals: FrameTotals = { recorded: 0, failed: 0, invalid: 0, sampledOut: 0, eventsDropped: 0 };
  let frameFromMs = startedAtMs;
  let frameSeries = new Map<string, FrameSeriesAccumulator>();
  let nextFrameSequence = 1;
  let frameFinalized = false;
  let timer: ReturnType<typeof setTimeout> | null = null;
  let frameTimer: ReturnType<typeof setTimeout> | null = null;
  let frameTimerDeadline: number | null = null;
  let active: Promise<void> | null = null;
  let closed = false;
  let dropped = 0;
  let sent = 0;
  let duplicates = 0;
  let batches = 0;
  let retries = 0;
  let lastError: string | null = null;
  const successSeen = new Map<string, number>();
  let failureMinute: number | null = null;
  const failureSeen = new Map<string, number>();

  function queueLength(): number { return successQueue.length + failureQueue.length; }

  function normalize(input: OperationInput, defaultAtMs: number): OperationEvent | null {
    const eventId = input.eventId ?? newEventId();
    const atMs = input.atMs ?? defaultAtMs;
    const durationMs = input.durationMs;
    const eventRelease = input.release ?? release;
    const work = workOf(input.work ?? {});
    const instance = input.instance ?? settings.instance;
    const host = input.host ?? settings.host;
    if (!EVENT_ID.test(eventId) || !OPERATION.test(input.operation) || !OUTCOME.test(input.outcome)) return null;
    if (!Number.isSafeInteger(atMs) || atMs <= 0 || !Number.isSafeInteger(durationMs) || durationMs < 0 || durationMs > MAX_DURATION_MS) return null;
    if (work === null || typeof eventRelease !== "string" || !RELEASE.test(eventRelease)) return null;
    if (instance !== undefined && !INSTANCE.test(instance)) return null;
    if (host !== undefined && !HOST.test(host)) return null;
    if (input.trace !== undefined && ((input.trace.sampled !== undefined && typeof input.trace.sampled !== "boolean") || !TRACE_ID.test(input.trace.traceId) || !SPAN_ID.test(input.trace.spanId)
      || (input.trace.parentSpanId !== undefined && (typeof input.trace.parentSpanId !== "string" || !SPAN_ID.test(input.trace.parentSpanId) || input.trace.parentSpanId === input.trace.spanId)))) return null;
    if (input.errorCode !== undefined && (typeof input.errorCode !== "string" || !ERROR_CODE.test(input.errorCode) || input.outcome === SUCCESS_OUTCOME)) return null;
    if (input.diagnostics !== undefined && (input.diagnostics.version !== 1 || typeof input.diagnostics.name !== "string" || typeof input.diagnostics.message !== "string" || !Array.isArray(input.diagnostics.frames) || !input.diagnostics.frames.every(frame => typeof frame === "string"))) return null;
    return {
      schemaVersion: 1,
      eventId,
      atMs,
      operation: input.operation,
      outcome: input.outcome,
      durationMs,
      work,
      release: eventRelease,
      service,
      ...(instance === undefined ? {} : { instance }),
      ...(host === undefined ? {} : { host }),
      ...(input.trace === undefined ? {} : { trace: { traceId: input.trace.traceId, spanId: input.trace.spanId, ...(input.trace.parentSpanId === undefined ? {} : { parentSpanId: input.trace.parentSpanId }) } }),
      ...(input.errorCode === undefined ? {} : { error: { code: input.errorCode } }),
      ...(input.diagnostics === undefined ? {} : { diagnostics: boundedDiagnostics(input.diagnostics) })
    };
  }

  function minuteStartOf(ms: number): number { return Math.floor(ms / FRAME_MINUTE_MS) * FRAME_MINUTE_MS; }
  function minuteEndOf(ms: number): number { return minuteStartOf(ms) + FRAME_MINUTE_MS; }

  function emitFrame(toMs: number, final: boolean): void {
    const end = toMs > frameFromMs ? toMs : frameFromMs + 1;
    const frame = buildIntervalFrame({ producer: { id: producerId, startedAtMs }, sequence: nextFrameSequence, fromMs: frameFromMs, toMs: end, final, totals, series: frameSeries });
    nextFrameSequence += 1;
    const json = encodeIntervalFrame(frame);
    if (frameQueue.length >= FRAME_QUEUE_LIMIT) frameQueue.shift();
    frameQueue.push({ sequence: frame.sequence, toMs: end, json, size: json.length });
    frameSeries = new Map();
    frameFromMs = end;
  }

  /**
   * Fills idle time with empty frames while at least `leastMs` is left before `target`. Only frames the queue can still hold are built:
   * when a clock that started at 1970 is set, the others are millions, and each would be dropped for a later one.
   */
  function fillIdle(target: number, leastMs: number): boolean {
    const skipped = Math.floor((target - frameFromMs) / FRAME_IDLE_MS) - FRAME_QUEUE_LIMIT - 1;
    if (skipped > 0) {
      nextFrameSequence += skipped;
      frameFromMs += skipped * FRAME_IDLE_MS;
    }
    let emitted = false;
    while (target - frameFromMs >= leastMs) { emitFrame(frameFromMs + FRAME_IDLE_MS, false); emitted = true; }
    return emitted;
  }

  function rollForRecord(t: number): void {
    if (!framesEnabled || frameFinalized) return;
    if (frameSeries.size > 0) {
      const minuteEnd = minuteEndOf(frameFromMs);
      if (t >= minuteEnd) emitFrame(minuteEnd, false);
      else return;
    }
    const target = minuteStartOf(t);
    if (target > frameFromMs) {
      fillIdle(target, FRAME_IDLE_MS + 1);
      if (target > frameFromMs) emitFrame(target, false);
    }
  }

  function rollForTimer(t: number): boolean {
    if (!framesEnabled || frameFinalized) return false;
    let emitted = false;
    if (frameSeries.size > 0) {
      const minuteEnd = minuteEndOf(frameFromMs);
      if (t >= minuteEnd) { emitFrame(minuteEnd, false); emitted = true; }
      else return false;
    }
    return fillIdle(t, FRAME_IDLE_MS) || emitted;
  }

  function rollFinal(t: number): void {
    if (!framesEnabled || frameFinalized) return;
    frameFinalized = true;
    if (frameSeries.size > 0) {
      const minuteEnd = minuteEndOf(frameFromMs);
      if (t <= minuteEnd) { emitFrame(Math.max(t, frameFromMs + 1), true); return; }
      emitFrame(minuteEnd, false);
    }
    if (t <= frameFromMs) { emitFrame(frameFromMs + 1, true); return; }
    fillIdle(t, FRAME_IDLE_MS + 1);
    emitFrame(t, true);
  }

  function clearFrameTimer(): void {
    if (frameTimer !== null) { clearTimeout(frameTimer); frameTimer = null; }
    frameTimerDeadline = null;
  }

  function scheduleFrameTimer(): void {
    if (!framesEnabled || closed || frameFinalized) return;
    const deadline = frameSeries.size > 0 ? minuteEndOf(frameFromMs) : frameFromMs + FRAME_IDLE_MS;
    if (frameTimer !== null && frameTimerDeadline === deadline) return;
    clearFrameTimer();
    frameTimerDeadline = deadline;
    const delay = Math.max(1, deadline - now());
    frameTimer = setTimeout(() => {
      frameTimer = null;
      frameTimerDeadline = null;
      if (!framesEnabled || closed || frameFinalized) return;
      const emitted = rollForTimer(now());
      scheduleFrameTimer();
      if (emitted) void drain().catch(() => { lastError = "internal"; });
    }, delay);
    (frameTimer as unknown as { unref?: () => void }).unref?.();
  }

  function keepSuccess(operation: string, traceId: string | undefined, configured: number | undefined, root: boolean | undefined): boolean {
    if (configured !== undefined && root !== undefined) return root;
    const rate = configured ?? 1;
    if (rate >= 1) return true;
    if (rate <= 0) return false;
    if (traceId !== undefined) return traceSampled(traceId, rate);
    const every = Math.max(1, Math.round(1 / rate));
    const seen = (successSeen.get(operation) ?? 0) + 1;
    successSeen.set(operation, seen);
    return seen % every === 0;
  }

  function keepFailure(operation: string, errorCode: string | undefined, atMs: number): boolean {
    const minute = Math.floor(atMs / FRAME_MINUTE_MS);
    if (failureMinute !== minute) { failureMinute = minute; failureSeen.clear(); }
    const key = `${operation}\u0000${errorCode ?? ""}`;
    const seen = (failureSeen.get(key) ?? 0) + 1;
    failureSeen.set(key, seen);
    if (seen <= 5) return true;
    return (seen - 5) % 100 === 0;
  }

  function backoff(attempt: number, retryAfterMs: number | null): number {
    if (retryAfterMs !== null) return Math.min(retryAfterMs, maxRetryAfterMs);
    const ceiling = Math.min(backoffBaseMs * 2 ** attempt, maxRetryAfterMs);
    return Math.max(1, Math.round(ceiling * (0.5 + random() * 0.5)));
  }

  function frontEligible(boundary: number): { queue: { event: OperationEvent; size: number }[]; entry: { event: OperationEvent; size: number } } | null {
    const success = successQueue[0];
    const failure = failureQueue[0];
    const successOk = success !== undefined && success.event.delivery!.sequence <= boundary;
    const failureOk = failure !== undefined && failure.event.delivery!.sequence <= boundary;
    if (!successOk && !failureOk) return null;
    if (successOk && (!failureOk || success.event.delivery!.sequence < failure.event.delivery!.sequence)) return { queue: successQueue, entry: success! };
    return { queue: failureQueue, entry: failure! };
  }

  /**
   * The receiver refuses a whole batch for one time outside its window or one event id that appears twice. So what it would refuse never
   * shares a batch with what it takes, and an event recorded again waits for the next batch, where it counts as a duplicate.
   */
  function takeBatch(boundary: number, frameBoundary: number): { events: OperationEvent[]; frames: BuiltFrame[] } | null {
    const events: OperationEvent[] = [];
    const frames: BuiltFrame[] = [];
    const eventIds = new Set<string>();
    const atMs = now();
    const latestMs = atMs + MAX_FUTURE_SKEW_MS;
    const timely = (ms: number): boolean => ms > atMs - RETENTION_MS && ms <= latestMs;
    let batchTimely: boolean | null = null;
    const shares = (itemTimely: boolean): boolean => (batchTimely ??= itemTimely) === itemTimely;
    let size = 13 + PRODUCER_FIELD_BYTES; // {"events":[]} and the producer field
    while (frameQueue.length > 0 && frameQueue[0]!.sequence <= frameBoundary) {
      const next = frameQueue[0]!;
      const added = next.size + (frames.length === 0 ? 15 : 1);
      if (size + added > MAX_BATCH_BYTES || !shares(timely(next.toMs) && startedAtMs <= latestMs)) break;
      size += added;
      frames.push(frameQueue.shift()!);
    }
    while (events.length < batchSize) {
      const next = frontEligible(boundary);
      if (next === null) break;
      const added = next.entry.size + (events.length === 0 ? 0 : 1);
      if (size + added > MAX_BATCH_BYTES) {
        if (events.length === 0 && frames.length === 0) {
          next.queue.shift();
          dropped += 1;
          totals.eventsDropped += 1;
          lastError = "event_too_large";
          continue;
        }
        break;
      }
      const { eventId, atMs: eventAtMs } = next.entry.event;
      if (eventIds.has(eventId) || !shares(timely(eventAtMs))) break;
      eventIds.add(eventId);
      size += added;
      events.push(next.queue.shift()!.event);
    }
    if (events.length === 0 && frames.length === 0) return null;
    const queued = queueLength();
    const snapshot = events.map(event => ({
      ...event,
      delivery: {
        ...event.delivery!,
        accepted,
        dropped,
        queued,
        // The receiver refuses a snapshot from before its own start, which a clock set back would give; the lifetime then began no later than now.
        startedAtMs: Math.min(startedAtMs, atMs),
        atMs,
        ...(samplingEnabled ? { sampledOut: totals.sampledOut } : {})
      }
    }));
    return { events: snapshot, frames };
  }

  async function readAck(response: Response): Promise<{ readonly accepted: number; readonly duplicate: number } | null> {
    if (response.body === null) return null;
    const reader = response.body.getReader();
    const chunks: Uint8Array[] = [];
    let size = 0;
    try {
      for (;;) {
        const step = await reader.read();
        if (step.done) break;
        size += step.value.byteLength;
        if (size > MAX_ACK_BYTES) {
          await reader.cancel();
          return null;
        }
        chunks.push(step.value);
      }
    } catch {
      return null;
    }
    const bytes = new Uint8Array(size);
    let offset = 0;
    for (const chunk of chunks) {
      bytes.set(chunk, offset);
      offset += chunk.byteLength;
    }
    let value: unknown;
    try {
      value = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes));
    } catch {
      return null;
    }
    if (typeof value !== "object" || value === null || !("accepted" in value) || !("duplicate" in value)) return null;
    const { accepted: ackAccepted, duplicate } = value;
    if (typeof ackAccepted !== "number" || !Number.isSafeInteger(ackAccepted) || ackAccepted < 0 ||
        typeof duplicate !== "number" || !Number.isSafeInteger(duplicate) || duplicate < 0) return null;
    return { accepted: ackAccepted, duplicate };
  }

  function drop(batch: { events: readonly OperationEvent[]; frames: readonly BuiltFrame[] }, reason: string): void {
    dropped += batch.events.length;
    totals.eventsDropped += batch.events.length;
    lastError = reason;
  }

  function encodeBody(batch: { events: readonly OperationEvent[]; frames: readonly BuiltFrame[] }): string {
    return encodeBatch(batch.events, batch.frames.map(frame => frame.json));
  }

  /** A conflict stores nothing of its batch and does not say which item it was, so the batch goes out again in two parts until that item is alone. */
  function parts(batch: { events: OperationEvent[]; frames: BuiltFrame[] }): { events: OperationEvent[]; frames: BuiltFrame[] }[] {
    if (batch.events.length > 0 && batch.frames.length > 0) return [{ events: [], frames: batch.frames }, { events: batch.events, frames: [] }];
    const half = (length: number): number => Math.ceil(length / 2);
    const events = half(batch.events.length), frames = half(batch.frames.length);
    return [{ events: batch.events.slice(0, events), frames: batch.frames.slice(0, frames) }, { events: batch.events.slice(events), frames: batch.frames.slice(frames) }];
  }

  async function send(batch: { events: OperationEvent[]; frames: BuiltFrame[] }): Promise<void> {
    const body = encodeBody(batch);
    for (let attempt = 0; attempt <= maxRetries; attempt += 1) {
      let token: string | undefined;
      try {
        if (delivery.kind === "http") token = delivery.token();
      } catch {
        if (attempt === maxRetries) {
          drop(batch, "token_unavailable");
          return;
        }
        await sleep(backoff(attempt, null));
        retries += 1;
        continue;
      }
      let response: Response;
      try {
        const signal = AbortSignal.timeout(timeoutMs);
        response = delivery.kind === "binding" ? await delivery.post(body, signal) : await delivery.fetch(delivery.target, {
          method: "POST",
          headers: { authorization: `Bearer ${token}`, "content-type": "application/json" },
          body,
          signal
        });
      } catch (error) {
        if (attempt === maxRetries) {
          drop(batch, serverMessage(error));
          return;
        }
        await sleep(backoff(attempt, null));
        retries += 1;
        continue;
      }
      if (response.ok) {
        const ack = await readAck(response);
        if (ack !== null && ack.accepted + ack.duplicate === batch.events.length + batch.frames.length) {
          sent += ack.accepted;
          duplicates += ack.duplicate;
          batches += 1;
          return;
        }
        if (attempt === maxRetries) {
          drop(batch, "malformed_response");
          return;
        }
        await sleep(backoff(attempt, null));
        retries += 1;
        continue;
      }
      if (response.status === 401 || response.status === 403) {
        let next: string | null = null;
        try {
          next = delivery.kind === "http" ? delivery.token() : null;
        } catch {
          next = null;
        }
        if (next !== null && next !== token && attempt < maxRetries) {
          retries += 1;
          continue;
        }
        drop(batch, `http_${response.status}`);
        return;
      }
      if (response.status === 408 || response.status === 425 || response.status === 429 || response.status >= 500) {
        if (attempt === maxRetries) {
          drop(batch, `http_${response.status}`);
          return;
        }
        const header = response.headers.get("retry-after");
        const retryAfter = header !== null && /^\d{1,10}$/u.test(header) ? Number(header) * 1000 : null;
        await sleep(backoff(attempt, retryAfter));
        retries += 1;
        continue;
      }
      if (response.status === 409 && batch.events.length + batch.frames.length > 1) {
        for (const part of parts(batch)) await send(part);
        return;
      }
      drop(batch, `http_${response.status}`);
      return;
    }
  }

  function schedule(delay = flushIntervalMs): void {
    if (timer !== null || closed) return;
    timer = setTimeout(() => {
      timer = null;
      void drain();
    }, delay);
    (timer as unknown as { unref?: () => void }).unref?.();
  }

  function hasEligible(boundary: number, frameBoundary: number): boolean {
    return frontEligible(boundary) !== null || (frameQueue.length > 0 && frameQueue[0]!.sequence <= frameBoundary);
  }

  function drain(boundary = accepted, frameBoundary = nextFrameSequence - 1): Promise<void> {
    if (active !== null) return active;
    if (timer !== null) { clearTimeout(timer); timer = null; }
    active = (async () => {
      for (;;) {
        const batch = takeBatch(boundary, frameBoundary);
        if (batch === null) return;
        await send(batch);
      }
    })().finally(() => {
      active = null;
      const remainingEvents = queueLength();
      if (!closed && (remainingEvents > 0 || (framesEnabled && frameQueue.length > 0))) {
        if (remainingEvents >= batchSize && timer !== null) { clearTimeout(timer); timer = null; }
        schedule(remainingEvents >= batchSize ? 0 : flushIntervalMs);
      }
    });
    return active;
  }

  function record(input: OperationInput): void {
    const recordNow = now();
    if (closed) {
      dropped += 1;
      totals.eventsDropped += 1;
      lastError = "closed";
      return;
    }
    const event = normalize(input, recordNow);
    if (event === null) {
      dropped += 1;
      totals.invalid += 1;
      lastError = "invalid_event";
      return;
    }
    if (framesEnabled) rollForRecord(recordNow);
    totals.recorded += 1;
    const failed = event.outcome !== SUCCESS_OUTCOME;
    if (failed) totals.failed += 1;
    const series = framesEnabled
      ? accumulateSeries(frameSeries, { release: event.release, operation: event.operation, outcome: event.outcome, errorCode: event.error?.code }, event.durationMs, event.work)
      : undefined;
    let kept = true;
    if (samplingEnabled) {
      if (!failed) kept = keepSuccess(event.operation, event.trace?.traceId, sample[event.operation], input.trace?.sampled);
      else kept = keepFailure(event.operation, event.error?.code, recordNow);
    }
    if (!kept) {
      totals.sampledOut += 1;
    } else {
      if (series !== undefined) series.kept += 1;
      const queue = failed ? failureQueue : successQueue;
      if (queue.length >= queueLimit) {
        queue.shift();
        dropped += 1;
        totals.eventsDropped += 1;
        lastError = "queue_overflow";
      }
      accepted += 1;
      const queuedEvent: OperationEvent = {
        ...event,
        delivery: {
          id: producerId, sequence: accepted, accepted, dropped, queued: 0, startedAtMs, atMs: recordNow,
          ...(samplingEnabled ? { sampledOut: totals.sampledOut } : {})
        }
      };
      const sized: OperationEvent = {
        ...queuedEvent,
        delivery: {
          ...queuedEvent.delivery!,
          accepted: Number.MAX_SAFE_INTEGER,
          dropped: Number.MAX_SAFE_INTEGER,
          queued: MAX_QUEUE_LIMIT,
          atMs: Number.MAX_SAFE_INTEGER,
          ...(samplingEnabled ? { sampledOut: Number.MAX_SAFE_INTEGER } : {})
        }
      };
      queue.push({ event: queuedEvent, size: encoder.encode(encodeEvent(sized)).byteLength });
    }
    if (framesEnabled) scheduleFrameTimer();
    if (kept && queueLength() >= batchSize) void drain().catch(() => { lastError = "internal"; });
    else if (kept || (framesEnabled && frameQueue.length > 0)) schedule();
  }

  async function flush(): Promise<void> {
    if (framesEnabled) rollForTimer(now());
    const boundary = accepted;
    const frameBoundary = nextFrameSequence - 1;
    if (timer !== null) {
      clearTimeout(timer);
      timer = null;
    }
    for (;;) {
      if (active !== null) {
        await active;
        continue;
      }
      if (!hasEligible(boundary, frameBoundary)) return;
      await drain(boundary, frameBoundary);
    }
  }

  if (framesEnabled) scheduleFrameTimer();

  return {
    record,
    sampled: (operation, traceId) => traceSampled(traceId, sample[operation] ?? 1),
    flush,
    async shutdown() {
      closed = true;
      if (timer !== null) {
        clearTimeout(timer);
        timer = null;
      }
      clearFrameTimer();
      if (framesEnabled) rollFinal(now());
      await flush();
    },
    stats: () => ({ queued: queueLength(), dropped, sent, duplicates, batches, retries, lastError })
  };
}
