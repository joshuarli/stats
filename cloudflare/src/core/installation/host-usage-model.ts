export interface UsageLevel {
  readonly mean: number;
  readonly peak: number;
}

/** What one machine did over a window, from every rollup stored for it. A level that no sample carried is null, never zero. */
export interface HostUsage {
  readonly hostId: string;
  readonly fromMs: number;
  readonly toMs: number;
  /** A peak is the highest mean of one bucket this long, so a shorter burst is flattened. */
  readonly bucketMs: number;
  readonly buckets: number;
  /** Time covered by samples, of the part of the window in which the host was registered and not retired. */
  readonly coveredMs: number;
  readonly expectedMs: number;
  readonly cpuCount: number | null;
  readonly memoryBytes: number | null;
  readonly cpuUsedPct: UsageLevel | null;
  readonly cpuStealPct: UsageLevel | null;
  /** Share of time in which some task waited for the resource (Linux pressure stall, 60-second average). */
  readonly cpuWaitingPct: UsageLevel | null;
  readonly memoryUsedPct: UsageLevel | null;
  readonly memoryWaitingPct: UsageLevel | null;
  readonly ioWaitingPct: UsageLevel | null;
  readonly disk: { readonly id: string; readonly busyPct: UsageLevel; readonly bytesPerSec: UsageLevel } | null;
  readonly filesystem: { readonly id: string; readonly usedPct: UsageLevel } | null;
  readonly network: { readonly id: string; readonly bytesPerSec: UsageLevel; readonly faultsPerSec: UsageLevel } | null;
  readonly unavailable: readonly UsageResource[];
}

export type UsageResource = "cpuUsedPct" | "cpuStealPct" | "cpuWaitingPct" | "memoryUsedPct" | "memoryWaitingPct" | "ioWaitingPct" | "disk" | "filesystem" | "network";
