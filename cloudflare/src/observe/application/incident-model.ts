import type { INCIDENT_RULE } from "../core/limits.ts";

/** What this read cannot see, returned with every result. */
export const INCIDENT_BLIND_SPOT = "A failure before the producer, such as at the edge, is never reported to Stats and cannot appear here; use an external probe.";

export type IncidentState = "incident" | "silent" | "unknown" | "stopped" | "idle" | "ok";
export type OperationIncidentState = "failing" | "unproven" | "insufficient" | "clear";
export type ProducersState = "reporting" | "silent" | "stopped" | "unknown";
export type IncidentSource = "frames" | "rollups" | "mixed";

export interface FailureShare {
  readonly events: number;
  readonly failed: number;
  readonly share: number;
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
  readonly gaps: readonly string[];
  readonly notDetected: string;
}
