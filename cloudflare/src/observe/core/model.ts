import { MAX_ARTIFACT_BYTES, MAX_ERRORS_PER_INVOCATION, MAX_LABEL_BYTES, MAX_MESSAGE_BYTES, MAX_NAME_BYTES, MAX_STACK_BYTES } from "./limits.ts";
import { parseStack, type StackFrame } from "./stack.ts";
import type { OperationSummary, R2Account, RowAccount } from "../producer/channel.ts";
import { fingerprint, sha256Hex } from "./grouping.ts";

export type Stage = "worker" | "object";
export type OutcomeStage = Stage | "unknown";
export const EXCLUDED_OUTCOMES = ["excluded-status:401", "excluded-status:403", "excluded-status:404", "excluded-route"] as const;
export type ExcludedOutcome = typeof EXCLUDED_OUTCOMES[number];
export const OUTCOME_CLASSES = [...EXCLUDED_OUTCOMES, "rejected-invalid", "unknown-service"] as const;
export type OutcomeClass = typeof OUTCOME_CLASSES[number];
export const OTHER_ROUTE = "other";

export interface OutcomeEvent {
  readonly version: string;
  readonly stage: OutcomeStage;
  readonly outcome: OutcomeClass;
  readonly route: string;
  readonly eventAtMs: number | null;
}
export const COUNT_OUTCOMES = ["ok", "failed", ...EXCLUDED_OUTCOMES, "rejected-invalid"] as const;
export type CountOutcome = typeof COUNT_OUTCOMES[number];

export interface SummaryTotals {
  readonly rowAccounts: number;
  readonly rowsRead: number;
  readonly rowsWritten: number;
  readonly statements: number;
  readonly workLagCount: number;
  readonly workLagMsMax: number;
  readonly workLagMsSum: number;
}

export const NO_SUMMARY_TOTALS: SummaryTotals = { rowAccounts: 0, rowsRead: 0, rowsWritten: 0, statements: 0, workLagCount: 0, workLagMsMax: 0, workLagMsSum: 0 };

export function summaryTotals(operation: ServiceOperationReading | undefined): SummaryTotals {
  if (operation === undefined) return NO_SUMMARY_TOTALS;
  const rows = operation.rows;
  const lag = operation.workLagMs;
  return {
    rowAccounts: rows === null ? 0 : 1, rowsRead: rows?.read ?? 0, rowsWritten: rows?.written ?? 0, statements: rows?.statements ?? 0,
    workLagCount: lag === null ? 0 : 1, workLagMsMax: lag ?? 0, workLagMsSum: lag ?? 0
  };
}

export interface CountDelta extends SummaryTotals {
  readonly bucketAt: number;
  readonly version: string;
  readonly stage: Stage;
  readonly route: string;
  readonly operation: string;
  readonly outcome: CountOutcome;
  readonly kept: number;
  readonly sampledOut: number;
  readonly capped: number;
  readonly cpuMsSum: number;
  readonly wallMsSum: number;
}
export interface UnsentTally {
  readonly batches: number;
  readonly invocations: number;
  readonly outcomes: number;
  readonly countedEvents: number;
}

export const NOTHING_UNSENT: UnsentTally = { batches: 0, invocations: 0, outcomes: 0, countedEvents: 0 };

export interface Flush {
  readonly id: string;
  readonly unsent: UnsentTally;
  readonly ambiguousMarks: number;
}

const CLIENT_ENDED_OUTCOMES: ReadonlySet<string> = new Set(["canceled", "responseStreamDisconnected"]);

export function isFailedInvocation(invocation: { readonly errorCount: number; readonly status: number | null; readonly outcome: string }): boolean {
  if (invocation.errorCount > 0 || (invocation.status !== null && invocation.status >= 500)) return true;
  if (invocation.outcome === "ok") return false;
  return !(CLIENT_ENDED_OUTCOMES.has(invocation.outcome) && invocation.status !== null);
}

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

export type KeySource = "span" | "fallback";

export interface PreparedInvocation {
  readonly key: string;
  readonly keySource: KeySource;
  readonly digest: string;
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
  readonly errorCount: number;
  readonly errors: readonly PreparedError[];
}

export type Rejection = "invalid_event" | "invalid_trace" | "invalid_version" | "invalid_object" | "invalid_label" | "invalid_status" | "invalid_outcome" | "invalid_timing" | "invalid_operation";

export type Preparation = { readonly ok: true; readonly invocation: PreparedInvocation } | { readonly ok: false; readonly reason: Rejection };

const TRACE_ID = /^(?!0{32})[0-9a-f]{32}$/u;
const SPAN_ID = /^(?!0{16})[0-9a-f]{16}$/u;
export const VERSION = /^[A-Za-z0-9][A-Za-z0-9._:+-]{0,63}$/u;
const SOURCE = /^[a-z][a-z0-9_-]{0,31}$/u;
const OBJECT_ID = /^[0-9a-f]{64}$/u;
const OUTCOME = /^[A-Za-z]{1,32}$/u;
export const OPERATION = /^[a-z][A-Za-z0-9_.-]{0,63}$/u;

export async function prepareInvocation(input: ObservedInvocation, policy: MessagePolicy): Promise<Preparation> {
  const reason = rejection(input);
  if (reason !== null) return { ok: false, reason };
  const errors = await Promise.all(input.errors.slice(0, MAX_ERRORS_PER_INVOCATION).map((error, ordinal) => prepareError(error, ordinal, policy)));
  const fields = {
    version: input.version,
    stage: input.stage,
    objectId: input.objectId,
    kind: input.kind,
    label: input.label,
    status: input.status,
    outcome: input.outcome,
    cpuMs: input.cpuMs,
    wallMs: input.wallMs,
    eventAtMs: input.eventAtMs,
    trace: input.trace,
    ...(input.operation === undefined ? {} : { operation: input.operation }),
    errorCount: input.errors.length,
    errors
  };
  const key = input.trace === null
    ? (await sha256Hex(["observe.key.v1", input.version ?? "", input.objectId ?? "", input.kind, input.label, String(input.eventAtMs), String(input.wallMs), String(input.cpuMs)].join("\u0000"))).slice(0, 32)
    : input.trace.spanId;
  const digest = await sha256Hex(JSON.stringify(fields));
  return { ok: true, invocation: { key, keySource: input.trace === null ? "fallback" : "span", digest, ...fields, ...(input.serviceOperation === undefined ? {} : { serviceOperation: input.serviceOperation }) } };
}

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

export interface RolloutShare {
  readonly version: string;
  readonly percent: number;
}

export interface ObservedRollout {
  readonly id: string;
  readonly atMs: number;
  readonly source: string;
  readonly message: string | null;
  readonly shares: readonly RolloutShare[];
}

export interface VersionLabel {
  readonly version: string;
  readonly label: string | null;
  readonly message: string | null;
}

export interface PreparedRollout extends ObservedRollout {
  readonly digest: string;
}

export type RolloutPreparation = { readonly ok: true; readonly rollout: PreparedRollout } | { readonly ok: false };

const MAX_SHARES = 4;

export async function prepareRollout(input: ObservedRollout): Promise<RolloutPreparation> {
  const percents = input.shares.map(share => share.percent);
  const total = percents.reduce((sum, percent) => sum + percent, 0);
  const valid = VERSION.test(input.id) && Number.isSafeInteger(input.atMs) && input.atMs > 0 && SOURCE.test(input.source)
    && input.shares.length > 0 && input.shares.length <= MAX_SHARES && new Set(input.shares.map(share => share.version)).size === input.shares.length
    && input.shares.every(share => VERSION.test(share.version) && Number.isFinite(share.percent) && share.percent >= 0 && share.percent <= 100)
    && Math.abs(total - 100) <= 0.5;
  if (!valid) return { ok: false };
  const rollout = {
    id: input.id,
    atMs: input.atMs,
    source: input.source,
    message: input.message === null ? null : truncateUtf8(input.message, MAX_MESSAGE_BYTES),
    shares: [...input.shares].sort((a, b) => a.version.localeCompare(b.version)).map(share => ({ version: share.version, percent: share.percent }))
  };
  return { ok: true, rollout: { ...rollout, digest: await sha256Hex(JSON.stringify(rollout)) } };
}

export function prepareVersionLabel(input: VersionLabel): VersionLabel | null {
  if (!VERSION.test(input.version)) return null;
  const label = input.label === null ? null : truncateUtf8(input.label, MAX_LABEL_BYTES);
  return { version: input.version, label: label === null || hasControlCharacter(label) ? null : label, message: input.message === null ? null : truncateUtf8(input.message, MAX_MESSAGE_BYTES) };
}

export interface Artifact {
  readonly version: string;
  readonly file: string;
  readonly map: string;
}

export const ARTIFACT_FILE = /^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/u;

export function artifactProblem(artifact: Artifact): string | null {
  if (!VERSION.test(artifact.version)) return "invalid version";
  if (!ARTIFACT_FILE.test(artifact.file)) return "invalid file name";
  if (utf8Length(artifact.map) > MAX_ARTIFACT_BYTES) return `source map exceeds ${MAX_ARTIFACT_BYTES} bytes`;
  let parsed: unknown;
  try { parsed = JSON.parse(artifact.map); } catch { return "source map is not JSON"; }
  if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) return "source map is not an object";
  const fields = parsed as Record<string, unknown>;
  const sources = fields["sources"];
  if (fields["version"] !== 3 || typeof fields["mappings"] !== "string" || !Array.isArray(sources) || !sources.every(source => typeof source === "string" || source === null)) {
    return "not a version 3 source map";
  }
  return null;
}
