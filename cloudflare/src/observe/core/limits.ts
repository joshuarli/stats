import { FRAME_IDLE_MS, FRAME_MINUTE_MS } from "../ingest/model.ts";

export const RETENTION_MS = 7 * 24 * 60 * 60 * 1000;
export const MAX_FUTURE_SKEW_MS = 5 * 60 * 1000;
export const MAX_SUMMARY_BUCKETS = 120;

export const MAX_ERRORS_PER_INVOCATION = 4;
export const MAX_FRAMES_PER_ERROR = 32;
export const MAX_STACK_BYTES = 4096;
export const MAX_MESSAGE_BYTES = 512;
export const MAX_NAME_BYTES = 128;
export const MAX_LABEL_BYTES = 128;
export const GROUPING_FRAMES = 5;

export const MAX_RETAINED_INVOCATIONS = 200_000;
export const MAX_ISSUES = 1_000;
export const MAX_TRACE_INVOCATIONS = 16;
export const MAX_PAGE_SIZE = 100;
export const CLEANUP_BATCH = 1_000;
export const EXTERNAL_EVENT_CAP = { rows: 50_000, failedRows: 25_000, payloadBytes: 96 * 1024 * 1024, protectedMs: 15 * 60 * 1000, evictionsPerPass: 250 } as const;
export const INTERVAL_FRAME_CAP = { rows: 50_000, payloadBytes: 96 * 1024 * 1024, protectedMs: 15 * 60 * 1000, evictionsPerPass: 250 } as const;
export const HEALTH_BUCKET_MS = 60 * 60 * 1000;
export const MAX_RETAINED_OCCURRENCES = 20_000;
export const CLEANUP_INTERVAL_MS = 60 * 60 * 1000;
export const ROLLOUT_RETENTION_MS = 30 * 24 * 60 * 60 * 1000;
export const MAX_ROLLOUTS_PER_BATCH = 300;
export const MAX_ARTIFACT_BYTES = 1_572_864;
export const MAX_ARTIFACTS = 12;
export const OPERATION_BUCKET_MS = 5 * 60 * 1000;
export const MAX_RETAINED_OPERATION_ROWS = 100_000;
export const OUTCOME_BUCKET_MS = 5 * 60 * 1000;
export const MAX_RETAINED_OUTCOME_ROWS = 100_000;
export const COUNT_BUCKET_MS = OUTCOME_BUCKET_MS;
export const OBSERVE_FILTER_REVISION = 1;
export const MAX_OUTCOME_ROUTES_PER_CLASS = 32;

/** The thresholds an incident read applies; every read returns them so a reader can repeat the arithmetic. */
export const INCIDENT_RULE = {
  /** How far back the read looks for the onset and the baseline, less when that holds more than `maxHistoryFrames` frames. */
  lookbackMinutes: 24 * 60,
  maxHistoryFrames: 15_000,
  /** The current share covers the last 5 whole minutes, widened a minute at a time up to 30 until it holds `minEvents`. */
  currentMinutes: 5,
  maxCurrentMinutes: 30,
  minEvents: 20,
  minFailed: 10,
  /** Whole minutes since the onset whose own share reached the threshold. */
  minBadMinutes: 3,
  minBaselineEvents: 100,
  /** Points above the baseline a share must reach; three times the baseline when that is more, halfway to 1 when that is less. */
  minRise: 0.1,
  /** A service that failed at least this share with no healthier history is unknown, never clear. */
  unprovenShare: 0.5,
  /** Counted minutes in a row that add no evidence of failure and so end the search for an earlier onset. */
  recoveryMinutes: 15,
  /** An idle producer sends an empty frame every 5 minutes; 2 more minutes allow for delivery and its retries. */
  silentAfterMs: FRAME_IDLE_MS + 2 * FRAME_MINUTE_MS
} as const;

export const MAX_INCIDENT_OPERATIONS = 20;
export const MAX_SILENT_PRODUCERS = 20;

/** What Stats can say about whether a finite service's runs finished. */
export const FINITE_COMPLETENESS = "this service is finite: Stats sees only what was sent, so it cannot say whether every run finished; judge completeness from the run's own receipts";
