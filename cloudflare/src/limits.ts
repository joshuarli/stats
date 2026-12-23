export const MINUTE_MS = 60_000;
export const HOUR_MS = 60 * MINUTE_MS;
export const DAY_MS = 24 * HOUR_MS;

export const RAW_STEP_MS = 15_000;
export const RAW_RETENTION_MS = 2 * DAY_MS;
export const RAW_HISTORY_SPAN_MS = 12 * HOUR_MS;
export const MINUTE_RETENTION_MS = 7 * DAY_MS;
export const HOUR_RETENTION_MS = 30 * DAY_MS;

export const PROJECT_SETTLE_MS = 45 * MINUTE_MS;

/** A host that uploaded within this window counts as online; a sample older than it no longer describes the host. */
export const ONLINE_WINDOW_MS = 45_000;

/** What the receiver knows of a host registered with a collection profile. */
export const FRESHNESS_STATES = ["reporting", "stale", "offline", "awaiting-first-observation", "unknown"] as const;
export type FreshnessState = (typeof FRESHNESS_STATES)[number];
export const isFreshnessState = (value: unknown): value is FreshnessState => (FRESHNESS_STATES as readonly unknown[]).includes(value);

export const MAX_POINTS = 900;
export const MAX_BODY_BYTES = 65_536;
export const BLOCK_BUCKETS = 16;
export const BLOCK_BOUNDS_US = [100, 250, 500, 1_000, 2_500, 5_000, 10_000, 25_000, 50_000, 100_000, 250_000, 500_000, 1_000_000, 2_500_000, 5_000_000] as const;

export const RANGES = ["1h", "6h", "24h", "7d", "30d"] as const;
export type RangeKey = (typeof RANGES)[number];

export const RANGE_MS: Record<RangeKey, number> = {
  "1h": HOUR_MS,
  "6h": 6 * HOUR_MS,
  "24h": DAY_MS,
  "7d": 7 * DAY_MS,
  "30d": HOUR_RETENTION_MS
};

export const HISTORY_KINDS = ["summary", "disks", "nets", "filesystems", "block"] as const;
export type HistoryKind = (typeof HISTORY_KINDS)[number];
