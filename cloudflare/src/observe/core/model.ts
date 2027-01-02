import { MAX_LABEL_BYTES, MAX_MESSAGE_BYTES, MAX_NAME_BYTES, MAX_STACK_BYTES } from "./limits.ts";
import { parseStack, type StackFrame } from "./stack.ts";
import type { OperationSummary, R2Account, RowAccount } from "../producer/channel.ts";
import { fingerprint } from "./grouping.ts";

export type Stage = "worker" | "object";

export type InvocationKind = "fetch" | "rpc" | "alarm" | "scheduled";
export type ErrorSource = "uncaught" | "caught";
export const OCCURRENCE_SOURCES = ["uncaught", "caught", "application"] as const satisfies readonly (ErrorSource | "application")[];
export type OccurrenceSource = typeof OCCURRENCE_SOURCES[number];

export interface ServiceOperationReading {
  readonly name: string;
  readonly rows: RowAccount | null;
  readonly r2?: R2Account;
  readonly workLagMs: number | null;
}

export interface TraceContext {
  readonly traceId: string;
  readonly spanId: string;
  readonly parentSpanId?: string;
}

export interface ObservedError {
  readonly source: ErrorSource;
  readonly operation: string | null;
  readonly name: string;
  readonly message: string;
  readonly stack: string | null;
}

export interface ObservedInvocation {
  readonly version: string | null;
  readonly stage: Stage;
  readonly objectId: string | null;
  readonly kind: InvocationKind;
  readonly label: string;
  readonly status: number | null;
  readonly outcome: string;
  readonly cpuMs: number;
  readonly wallMs: number;
  readonly eventAtMs: number;
  readonly trace: TraceContext | null;
  readonly operation?: OperationSummary;
  readonly serviceOperation?: ServiceOperationReading;
  readonly errors: readonly ObservedError[];
}

export interface MessagePolicy {
  readonly safeNames: ReadonlySet<string>;
}

export const DEFAULT_MESSAGE_POLICY: MessagePolicy = { safeNames: new Set() };

export function redactedMessage(name: string, message: string, policy: MessagePolicy): string | null {
  return policy.safeNames.has(name) ? truncateUtf8(message, MAX_MESSAGE_BYTES) : null;
}

export interface PreparedError {
  readonly ordinal: number;
  readonly source: ErrorSource;
  readonly operation: string | null;
  readonly name: string;
  readonly message: string | null;
  readonly frames: readonly StackFrame[];
  readonly fingerprint: string;
}

export type Rejection = "invalid_event" | "invalid_trace" | "invalid_version" | "invalid_object" | "invalid_label" | "invalid_status" | "invalid_outcome" | "invalid_timing" | "invalid_operation";

const TRACE_ID = /^(?!0{32})[0-9a-f]{32}$/u;
const SPAN_ID = /^(?!0{16})[0-9a-f]{16}$/u;
export const VERSION = /^[A-Za-z0-9][A-Za-z0-9._:+-]{0,63}$/u;
const OBJECT_ID = /^[0-9a-f]{64}$/u;
const OUTCOME = /^[A-Za-z]{1,32}$/u;
export const OPERATION = /^[a-z][A-Za-z0-9_.-]{0,63}$/u;

export function rejection(input: ObservedInvocation): Rejection | null {
  if (input.trace !== null && (!TRACE_ID.test(input.trace.traceId) || !SPAN_ID.test(input.trace.spanId)
    || (input.trace.parentSpanId !== undefined && (typeof input.trace.parentSpanId !== "string" || !SPAN_ID.test(input.trace.parentSpanId) || input.trace.parentSpanId === input.trace.spanId)))) return "invalid_trace";
  if (input.version !== null && !VERSION.test(input.version)) return "invalid_version";
  if ((input.stage === "object") !== (input.objectId !== null) || (input.objectId !== null && !OBJECT_ID.test(input.objectId))) return "invalid_object";
  if (input.label === "" || utf8Length(input.label) > MAX_LABEL_BYTES || hasControlCharacter(input.label)) return "invalid_label";
  if (input.status !== null && !(Number.isInteger(input.status) && input.status >= 100 && input.status <= 599)) return "invalid_status";
  if (!OUTCOME.test(input.outcome)) return "invalid_outcome";
  if (![input.cpuMs, input.wallMs].every(ms => Number.isSafeInteger(ms) && ms >= 0) || !Number.isSafeInteger(input.eventAtMs) || input.eventAtMs <= 0) return "invalid_timing";
  if (input.errors.some(error => error.operation !== null && !OPERATION.test(error.operation))) return "invalid_operation";
  if (input.serviceOperation !== undefined && !OPERATION.test(input.serviceOperation.name)) return "invalid_operation";
  return null;
}

export async function prepareError(error: ObservedError, ordinal: number, policy: MessagePolicy): Promise<PreparedError> {
  const name = truncateUtf8(error.name, MAX_NAME_BYTES);
  const message = redactedMessage(name, error.message, policy);
  const frames = error.stack === null ? [] : parseStack(truncateUtf8(error.stack, MAX_STACK_BYTES));
  return { ordinal, source: error.source, operation: error.operation, name, message, frames, fingerprint: await fingerprint({ operation: error.operation, name, message, frames }) };
}

function hasControlCharacter(text: string): boolean {
  for (const char of text) {
    const code = char.codePointAt(0) ?? 0;
    if (code < 0x20 || code === 0x7f) return true;
  }
  return false;
}

export function utf8Length(text: string): number {
  let bytes = 0;
  for (const char of text) bytes += utf8Width(char.codePointAt(0) ?? 0);
  return bytes;
}

export function truncateUtf8(text: string, maxBytes: number): string {
  let bytes = 0;
  let end = 0;
  for (const char of text) {
    const width = utf8Width(char.codePointAt(0) ?? 0);
    if (bytes + width > maxBytes) break;
    bytes += width;
    end += char.length;
  }
  return text.slice(0, end);
}

function utf8Width(codePoint: number): number {
  if (codePoint < 0x80) return 1;
  if (codePoint < 0x800) return 2;
  if (codePoint < 0x10000) return 3;
  return 4;
}
