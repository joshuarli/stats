import type { INCIDENT_RULE } from "../core/limits.ts";
import type { ProducerCoverage } from "./producer-coverage.ts";

/** What this read cannot see, returned with every result. */
export const INCIDENT_BLIND_SPOT = "A failure before the producer, such as at the edge, is never reported to Stats and cannot appear here; use an external probe.";

export type IncidentState = "incident" | "silent" | "insufficient-coverage" | "cancelling" | "unknown" | "stopped" | "idle" | "ok";
export type OperationIncidentState = "failing" | "unproven" | "cancelling" | "insufficient" | "clear";
export type ProducersState = "reporting" | "silent" | "stopped" | "unknown";
export type IncidentSource = "frames" | "rollups" | "mixed";

/** `events` includes cancellations; `failed` excludes `ok` and `cancelled` outcomes. */
export interface FailureShare {
  readonly events: number;
  readonly failed: number;
  readonly cancelled: number;
  /** `failed / (events - cancelled)`: the share of completed operations that failed, or 0 when all were cancelled. */
  readonly share: number;
  /** `cancelled / events`: the share of all recorded operations that were cancelled, or 0 when there are none. */
  readonly cancelledShare: number;
}

export interface OperationIncident {
  readonly operation: string;
  readonly state: OperationIncidentState;
  readonly reason: string;
  readonly source: IncidentSource;
  readonly current: FailureShare & { readonly fromMs: number; readonly toMs: number };
  /** The median hourly share before the onset, with the events it was taken from; null when too few came before it. */
  readonly baseline: FailureShare & { readonly fromMs: number; readonly toMs: number; readonly hours: number } | null;
  /** The share the current window had to reach; null without a baseline. */
  readonly threshold: number | null;
  /** Everything counted since the onset; null unless the operation is failing or unproven. */
  readonly sinceOnset: FailureShare & { readonly onsetMs: number; readonly durationMs: number; readonly badMinutes: number } | null;
  /** Whether the current cancellation share rose above its own baseline threshold; this never makes an incident. */
  readonly cancellationRise: boolean;
  /** Median hourly cancellation share before the current window, with the events it was taken from; null when too few came before it. */
  readonly cancellationBaseline: FailureShare & { readonly fromMs: number; readonly toMs: number; readonly hours: number } | null;
  /** The cancellation share the current window had to reach; null without a cancellation baseline. */
  readonly cancellationThreshold: number | null;
}

export interface SilentProducer {
  readonly id: string;
  readonly startedAtMs: number;
  /** The end of the last interval the producer reported. */
  readonly lastReportedMs: number;
  readonly silentMs: number;
}

export interface IncidentProducers {
  readonly state: ProducersState;
  readonly reporting: number;
  readonly stopped: number;
  readonly silentCount: number;
  /** Configured expected producer lifetimes for the service; null when unset. */
  readonly expected: number | null;
  /** Longest silent first. */
  readonly silent: readonly SilentProducer[];
}

export interface IncidentRead {
  readonly state: IncidentState;
  readonly reason: string;
  readonly atMs: number;
  readonly fromMs: number;
  readonly toMs: number;
  readonly rule: Readonly<Record<keyof typeof INCIDENT_RULE, number>>;
  /** Operations with a failure in the last 30 minutes, failing ones first. */
  readonly operations: readonly OperationIncident[];
  readonly moreOperations: boolean;
  readonly producers: IncidentProducers;
  /** Whether enough of the expected producers reported to judge the service; null from a server without this field. */
  readonly coverage: ProducerCoverage | null;
  readonly gaps: readonly string[];
  readonly notDetected: string;
}
