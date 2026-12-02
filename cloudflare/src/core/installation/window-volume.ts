import type { RollupPayload, RowPoints } from "../../aggregate.ts";
import { parseDelta } from "../../delta.ts";
import { VolumeSum, type HostVolume } from "../../host-volume.ts";
import { HOUR_MS, MINUTE_MS, MINUTE_RETENTION_MS, RAW_RETENTION_MS } from "../../limits.ts";
import type { SqlDatabase } from "../sql.ts";

type RolledResolution = "1m" | "1h";
type Window = { readonly fromMs: number; readonly toMs: number };

function addRows(totals: VolumeSum, rows: readonly RowPoints[]): void {
  for (const row of rows) {
    for (const disk of row.disks) totals.disk(disk);
    for (const net of row.nets) totals.net(net);
  }
}

function addRollup(totals: VolumeSum, payload: RollupPayload): void {
  for (const disk of Object.values(payload.disks)) totals.disk(disk);
  for (const net of Object.values(payload.nets)) totals.net(net);
}

function addRawEdge(totals: VolumeSum, sql: SqlDatabase, hostId: string, window: Window): void {
  for (const { delta } of sql.rows<{ delta: string }>("SELECT delta FROM samples WHERE host_id = ? AND at_ms >= ? AND at_ms < ?", hostId, window.fromMs, window.toMs)) {
    const { disks, nets } = parseDelta(delta);
    for (const disk of Object.values(disks)) totals.disk(disk);
    for (const net of Object.values(nets)) totals.net(net);
  }
}

function addEdge(totals: VolumeSum, sql: SqlDatabase, hostId: string, window: Window, resolution: RolledResolution, now: number): boolean {
  if (window.fromMs >= window.toMs) return false;
  if (resolution === "1m") {
    if (window.fromMs < now - RAW_RETENTION_MS) return true;
    addRawEdge(totals, sql, hostId, window);
    return false;
  }
  if (window.fromMs < now - MINUTE_RETENTION_MS) return true;

  const payloads = sql.rows<{ payload: string }>(
    "SELECT payload FROM rollups WHERE host_id = ? AND resolution = '1m' AND bucket_ms >= ? AND bucket_ms < ?",
    hostId, window.fromMs, window.toMs
  ).map(row => JSON.parse(row.payload) as RollupPayload);
  return addWindow(totals, sql, hostId, window, "1m", now, payloads);
}

function addWindow(totals: VolumeSum, sql: SqlDatabase, hostId: string, window: Window, resolution: RolledResolution, now: number, payloads: readonly RollupPayload[]): boolean {
  const step = resolution === "1m" ? MINUTE_MS : HOUR_MS;
  const leftEnd = Math.min(window.toMs, Math.ceil(window.fromMs / step) * step);
  const rightStart = Math.max(leftEnd, Math.floor(window.toMs / step) * step);
  for (const payload of payloads) {
    if (payload.bucketMs >= leftEnd && payload.bucketMs < rightStart) addRollup(totals, payload);
  }
  const leftLimited = addEdge(totals, sql, hostId, { fromMs: window.fromMs, toMs: leftEnd }, resolution, now);
  const rightLimited = addEdge(totals, sql, hostId, { fromMs: rightStart, toMs: window.toMs }, resolution, now);
  return leftLimited || rightLimited;
}

export function rawWindowVolume(rows: readonly RowPoints[]): Pick<HostVolume, "window" | "boundaryLimited"> {
  const totals = new VolumeSum();
  addRows(totals, rows);
  return { window: totals.bytes(), boundaryLimited: false };
}

export function rolledWindowVolume(sql: SqlDatabase, hostId: string, window: Window, resolution: RolledResolution, now: number, payloads: readonly RollupPayload[]): Pick<HostVolume, "window" | "boundaryLimited"> {
  const totals = new VolumeSum();
  const boundaryLimited = addWindow(totals, sql, hostId, { fromMs: window.fromMs, toMs: window.toMs + 1 }, resolution, now, payloads);
  return { window: totals.bytes(), boundaryLimited };
}
