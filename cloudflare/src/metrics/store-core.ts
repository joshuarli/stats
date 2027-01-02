import type { SqlDatabase } from "../core/sql.ts";
import { nativeCatalog, type NativeMetricValue } from "./catalog.ts";

const retention = 86400000;
/** Expired runtime samples are deleted this often, not on every sample; readers filter by window and cap, so rows linger for at most this long. */
const EXPIRY_INTERVAL_MS = 3_600_000;
const NATIVE_SERIES_CAP = 8640;
export class MetricStoreCore {
  readonly db: SqlDatabase;
  private trimmed = false;
  private expiredAt: number | undefined;
  constructor(db: SqlDatabase) {
    this.db = db;
    db.run("CREATE TABLE IF NOT EXISTS native_runtime_samples (at_ms INTEGER PRIMARY KEY, payload TEXT NOT NULL)");
  }
  recordNativeRuntime(atMs: number, payload: string): void {
    const expire = this.expiredAt === undefined || Math.abs(atMs - this.expiredAt) >= EXPIRY_INTERVAL_MS;
    this.db.transaction(() => {
      this.db.run("INSERT OR REPLACE INTO native_runtime_samples VALUES (?, ?)", atMs, payload);
      if (expire) this.db.run("DELETE FROM native_runtime_samples WHERE at_ms <= ?", atMs - retention);
      if (!this.trimmed) this.db.run(`DELETE FROM native_runtime_samples WHERE at_ms IN (SELECT at_ms FROM native_runtime_samples ORDER BY at_ms DESC LIMIT -1 OFFSET ${NATIVE_SERIES_CAP})`);
    });
    this.trimmed = true;
    if (expire) this.expiredAt = atMs;
  }
  /** Returns the newest `NATIVE_SERIES_CAP` samples in the window, oldest first. */
  nativeSeries(family: string, from: number, to: number): { atMs: number; identity: unknown; value: NativeMetricValue }[] {
    if (!Object.hasOwn(nativeCatalog, family)) throw new RangeError("unknown native metric family");
    const rows = this.db.rows<{ at_ms: number; payload: string }>("SELECT at_ms, payload FROM native_runtime_samples WHERE at_ms >= ? AND at_ms <= ? ORDER BY at_ms DESC LIMIT ?", from, to, NATIVE_SERIES_CAP);
    // Expired rows can outlive a day by up to EXPIRY_INTERVAL_MS, so a window wider than the cap keeps the newest rows.
    return rows.reverse().map(row => {
      const payload = JSON.parse(row.payload) as { identity?: unknown; families?: Record<string, NativeMetricValue> };
      return { atMs: row.at_ms, identity: payload.identity ?? null, value: payload.families?.[family] ?? null };
    });
  }
}
