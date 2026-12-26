import type { SqlDatabase } from "../sql.ts";
import { rowPoints, type RawRow, type RowPoints } from "../../aggregate.ts";
import { parseDelta } from "../../delta.ts";
import { RAW_RETENTION_MS } from "../../limits.ts";
import type { Sample } from "../../protocol.ts";

const CACHED_RAW_ROWS_KEPT = 16_000;

interface CachedRow {
  readonly atMs: number;
  readonly monoMs: number;
  readonly points: RowPoints;
}

interface HostRawRows {
  fromMs: number;
  lookbackMs: number;
  through: number;
  readonly rows: CachedRow[];
  refresh?: { key: string; etag: string; fromMs: number; toMs: number; rows: readonly RowPoints[] };
}

type RawSampleRow = {
  readonly payload: string;
  readonly delta: string;
  readonly at_ms: number;
  readonly mono_ms: number;
};

function cachedRow(row: RawSampleRow): CachedRow {
  const raw: RawRow = { sample: JSON.parse(row.payload) as Sample, delta: parseDelta(row.delta) };
  return { atMs: row.at_ms, monoMs: row.mono_ms, points: rowPoints(raw) };
}

function rowOrder(left: CachedRow, right: CachedRow): number {
  return left.atMs - right.atMs || left.monoMs - right.monoMs;
}

function firstAtOrAfter(rows: readonly CachedRow[], atMs: number): number {
  let low = 0;
  let high = rows.length;
  while (low < high) {
    const middle = (low + high) >>> 1;
    if (rows[middle]!.atMs < atMs) low = middle + 1;
    else high = middle;
  }
  return low;
}

export class RawRowCache {
  private readonly rows = new Map<string, HostRawRows>();

  clear(): void {
    this.rows.clear();
  }

  forget(hostId: string): void {
    this.rows.delete(hostId);
  }

  /** The raw cache replaces row objects on corrections. Only reuse an identical retained prefix. */
  overlap(hostId: string, key: string, etag: string, validator: string | null, fromMs: number, toMs: number, rows: readonly RowPoints[]): number | undefined {
    const host = this.rows.get(hostId);
    if (host === undefined) return;
    const previous = host.refresh;
    host.refresh = { key, etag, fromMs, toMs, rows };
    if (previous === undefined || previous.key !== key || previous.etag !== validator ||
      previous.fromMs > fromMs || previous.toMs > toMs) return;
    let kept = 0;
    for (const row of previous.rows) {
      if (row.atMs < fromMs) continue;
      if (row !== rows[kept]) return;
      kept++;
    }
    return kept;
  }

  between(sql: SqlDatabase, hostId: string, fromMs: number, toMs: number, now: number): readonly RowPoints[] {
    const latest = sql.rows<{ rowid: number | null }>("SELECT MAX(rowid) AS rowid FROM samples")[0]?.rowid ?? 0;
    let cached = this.rows.get(hostId);
    const newest = cached?.rows.at(-1);
    if (cached === undefined || newest === undefined || fromMs < cached.fromMs || newest.atMs < fromMs) {
      const rows = sql.rows<RawSampleRow>("SELECT payload, delta, at_ms, mono_ms FROM samples WHERE host_id = ? AND at_ms >= ? ORDER BY at_ms ASC, mono_ms ASC", hostId, fromMs);
      cached = { fromMs, lookbackMs: now - fromMs, through: latest, rows: rows.map(cachedRow) };
    } else {
      cached.lookbackMs = Math.max(cached.lookbackMs, now - fromMs);
      const keptFromMs = now - Math.min(cached.lookbackMs, RAW_RETENTION_MS);
      if (keptFromMs > cached.fromMs) {
        cached.rows.splice(0, firstAtOrAfter(cached.rows, keptFromMs));
        cached.fromMs = keptFromMs;
      }
      if (latest > cached.through) {
        for (const row of sql.rows<RawSampleRow>("SELECT payload, delta, at_ms, mono_ms FROM samples INDEXED BY samples_by_time WHERE host_id = ? AND at_ms >= ? AND rowid > ? ORDER BY rowid", hostId, cached.fromMs, cached.through)) {
          const entry = cachedRow(row);
          const last = cached.rows.at(-1);
          if (last === undefined || rowOrder(last, entry) <= 0) cached.rows.push(entry);
          else cached.rows.splice(cached.rows.findIndex(existing => rowOrder(existing, entry) > 0), 0, entry);
        }
        cached.through = latest;
      }
    }
    this.rows.delete(hostId);
    this.rows.set(hostId, cached);
    let total = 0;
    for (const entry of this.rows.values()) total += entry.rows.length;
    for (const [otherId, other] of this.rows) {
      if (total <= CACHED_RAW_ROWS_KEPT || otherId === hostId) break;
      this.rows.delete(otherId);
      total -= other.rows.length;
    }
    return cached.rows.slice(firstAtOrAfter(cached.rows, fromMs), firstAtOrAfter(cached.rows, toMs + 1)).map(row => row.points);
  }
}
