import { SPAN_ID, TRACE_ID } from "./protocol.ts";

export interface TraceParent {
  readonly traceId: string;
  readonly parentSpanId: string;
  readonly traceFlags: string;
}

const TRACEPARENT = /^00-([0-9a-f]{32})-([0-9a-f]{16})-([0-9a-f]{2})$/u;
const FLAGS = /^[0-9a-f]{2}$/u;

/** Parses a version 00 W3C traceparent header, rejecting unsafe or unsupported forms. */
export function parseTraceparent(value: string): TraceParent | null {
  const match = TRACEPARENT.exec(value);
  if (match === null) return null;
  const traceId = match[1]!;
  const parentSpanId = match[2]!;
  const traceFlags = match[3]!;
  if (!TRACE_ID.test(traceId) || !SPAN_ID.test(parentSpanId)) return null;
  return { traceId, parentSpanId, traceFlags };
}

/** Whether the W3C `sampled` bit (the lowest bit of the flags byte) is set: the keep decision of the trace's root. */
export function traceFlagsSampled(traceFlags: string): boolean {
  return FLAGS.test(traceFlags) && (Number.parseInt(traceFlags, 16) & 1) === 1;
}

/** The flags byte a root sends downstream for its own keep decision. */
export function sampledTraceFlags(sampled: boolean): string {
  return sampled ? "01" : "00";
}

/** Formats a version 00 traceparent for a new child span, carrying the incoming flags unchanged. */
export function formatTraceparent(traceId: string, spanId: string, traceFlags: string): string | null {
  if (!TRACE_ID.test(traceId) || !SPAN_ID.test(spanId) || !FLAGS.test(traceFlags)) return null;
  return `00-${traceId}-${spanId}-${traceFlags}`;
}
