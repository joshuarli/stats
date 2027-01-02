import { DAY_MS, HOUR_MS, HOUR_RETENTION_MS } from "../limits.ts";
import { affectedBy } from "../operations.ts";
import type { SqlDatabase } from "../core/sql.ts";

const SAMPLE_RETENTION_MS = 7 * DAY_MS;
const PURGE_BATCH = 1000;

const PROJECT_SAMPLES = `CREATE TABLE IF NOT EXISTS project_samples (
  project TEXT NOT NULL,
  metric TEXT NOT NULL,
  bucket_ms INTEGER NOT NULL,
  value REAL NOT NULL,
  PRIMARY KEY (project, metric, bucket_ms)
) STRICT, WITHOUT ROWID`;
const PROJECT_SAMPLES_EXPIRY = "CREATE INDEX IF NOT EXISTS project_samples_by_bucket ON project_samples (bucket_ms)";
const PROJECT_HOURS = `CREATE TABLE IF NOT EXISTS project_hours (
  project TEXT NOT NULL,
  metric TEXT NOT NULL,
  hour_ms INTEGER NOT NULL,
  value REAL NOT NULL,
  PRIMARY KEY (project, metric, hour_ms)
) STRICT, WITHOUT ROWID`;
const PROJECT_HOURS_EXPIRY = "CREATE INDEX IF NOT EXISTS project_hours_by_hour ON project_hours (hour_ms)";
const COLLECTOR_RUNS = `CREATE TABLE IF NOT EXISTS collector_runs (
  id INTEGER PRIMARY KEY,
  at_ms INTEGER NOT NULL,
  ok INTEGER NOT NULL,
  detail TEXT NOT NULL,
  rows_read INTEGER NOT NULL,
  duration_ms INTEGER NOT NULL
) STRICT`;

export const PROJECT_STATEMENTS: readonly string[] = [
  PROJECT_SAMPLES,
  PROJECT_SAMPLES_EXPIRY,
  PROJECT_HOURS,
  PROJECT_HOURS_EXPIRY,
  COLLECTOR_RUNS,
];

export type ProbeMeasure = "up" | "ms" | "degraded";

export interface ProbePoint {
  readonly metric: `probe.${string}.${ProbeMeasure}`;
  readonly bucketMs: number;
  readonly value: number;
}

/** Writes the changed points and rebuilds the hour of each: an hour is up only when every bucket was, and as slow as its slowest. */
export function upsertPoints(sql: SqlDatabase, owner: string, points: readonly ProbePoint[]): void {
  for (const { metric, bucketMs, value } of points) {
    const changed = affectedBy(sql, "INSERT INTO project_samples (project, metric, bucket_ms, value) VALUES (?, ?, ?, ?) ON CONFLICT (project, metric, bucket_ms) DO UPDATE SET value = excluded.value WHERE value <> excluded.value", owner, metric, bucketMs, value);
    if (changed === 0) continue;
    const hourMs = Math.floor(bucketMs / HOUR_MS) * HOUR_MS;
    sql.run(
      `INSERT INTO project_hours (project, metric, hour_ms, value)
         SELECT project, metric, ?, ${metric.endsWith(".up") ? "MIN" : "MAX"}(value) FROM project_samples WHERE project = ? AND metric = ? AND bucket_ms >= ? AND bucket_ms < ? GROUP BY project, metric
         ON CONFLICT (project, metric, hour_ms) DO UPDATE SET value = excluded.value WHERE value <> excluded.value`,
      hourMs, owner, metric, hourMs, hourMs + HOUR_MS
    );
  }
}

export function purgeExpired(sql: SqlDatabase, nowMs: number): { samples: number; hours: number } {
  const samples = affectedBy(
    sql,
    `DELETE FROM project_samples WHERE (project, metric, bucket_ms) IN (
       SELECT project, metric, bucket_ms FROM project_samples WHERE bucket_ms < ? LIMIT ?)`,
    nowMs - SAMPLE_RETENTION_MS,
    PURGE_BATCH,
  );
  const hours = affectedBy(
    sql,
    `DELETE FROM project_hours WHERE (project, metric, hour_ms) IN (
       SELECT project, metric, hour_ms FROM project_hours WHERE hour_ms < ? LIMIT ?)`,
    nowMs - HOUR_RETENTION_MS,
    PURGE_BATCH,
  );
  return { samples, hours };
}
