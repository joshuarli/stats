export const SERVICE_PROBE_NAME = "health";

export const SERVICE_COMPARISON_CAVEAT = "Resource levels and per-work ratios are descriptive, not causal. A per-work ratio is shown only when the resource is attributable and the work counter is complete; otherwise it is unavailable. Service CPU and I/O per work unit divide by observed work: producer drops, rejected batches and sequence gaps are not recorded, so completion is unproven.";

export type WorkMetricKind = "application.duration" | "application.failure" | "application.durationPerWork" | "application.cpuPerWork" | "application.ioPerWork";

export interface WorkMetricDefinition {
  readonly metric: WorkMetricKind;
  readonly label: string;
  readonly unit: string;
  readonly floor: number;
  readonly needsWork: boolean;
}

export const SERVICE_WORK_METRICS: readonly WorkMetricDefinition[] = [
  { metric: "application.duration", label: "Application duration per successful event", unit: "ms", floor: 1, needsWork: false },
  { metric: "application.failure", label: "Application failure share", unit: "%", floor: 1, needsWork: false },
  { metric: "application.durationPerWork", label: "Application duration per work unit", unit: "ms", floor: 0.01, needsWork: true },
  { metric: "application.cpuPerWork", label: "Service CPU per work unit", unit: "CPU-s", floor: 0.0001, needsWork: true },
  { metric: "application.ioPerWork", label: "Service I/O per work unit", unit: "B", floor: 1, needsWork: true }
];

export function applicationMetricName(metric: WorkMetricKind, operation: string, work?: string): string {
  if (metric === "application.duration") return `application.${operation}.duration`;
  if (metric === "application.failure") return `application.${operation}.failure`;
  if (work === undefined) throw new Error("a per-work metric needs a work key");
  const suffix = metric === "application.durationPerWork" ? "duration" : metric === "application.cpuPerWork" ? "cpu" : "io";
  return `application.${operation}.${work}.${suffix}`;
}

export type SourceName = "hosts" | "cgroup" | "probe" | "application";
export const SOURCE_NAMES: readonly SourceName[] = ["hosts", "cgroup", "probe", "application"];

export const UNRECORDED_COVERAGE_EVIDENCE = ["producer-drops", "rejected-batches", "sequence-gaps"] as const;
export type UnrecordedCoverageEvidence = typeof UNRECORDED_COVERAGE_EVIDENCE[number];

export interface LevelMetric {
  readonly metric: string;
  readonly label: string;
  readonly unit: string;
  readonly floor: number;
  readonly source: SourceName;
  readonly replaces?: string;
}

export const SERVICE_LEVEL_METRICS: readonly LevelMetric[] = [
  { metric: "host.cpu", label: "Host CPU used", unit: "%", floor: 2, source: "hosts" },
  { metric: "service.cpu", label: "Service CPU used (cgroup)", unit: "cores", floor: 0.02, source: "cgroup", replaces: "host.cpu" },
  { metric: "host.memory", label: "Host memory used", unit: "%", floor: 2, source: "hosts" },
  { metric: "service.memory", label: "Service memory used (cgroup)", unit: "B", floor: 1_048_576, source: "cgroup", replaces: "host.memory" },
  { metric: "host.pressure.cpu", label: "Host CPU pressure (some, 60 s)", unit: "%", floor: 1, source: "hosts" },
  { metric: "host.pressure.memory", label: "Host memory pressure (some, 60 s)", unit: "%", floor: 1, source: "hosts" },
  { metric: "host.pressure.io", label: "Host I/O pressure (some, 60 s)", unit: "%", floor: 1, source: "hosts" },
  { metric: "host.net", label: "Host network throughput (rx + tx, excluding lo)", unit: "B/s", floor: 1024, source: "hosts" },
  { metric: "host.disk", label: "Host disk throughput (read + write)", unit: "B/s", floor: 1024, source: "hosts" },
  { metric: "service.io", label: "Service I/O throughput (cgroup read + write)", unit: "B/s", floor: 1024, source: "cgroup", replaces: "host.disk" },
  { metric: `probe.${SERVICE_PROBE_NAME}.ms`, label: "Health probe mean response time", unit: "ms", floor: 10, source: "probe" },
  { metric: `probe.${SERVICE_PROBE_NAME}.failure`, label: "Health probe failure share", unit: "%", floor: 1, source: "probe" }
];
