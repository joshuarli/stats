import { combineRollups, rollupPoints, type DiskPoint, type FilesystemPoint, type NetPoint, type RollupPayload, type Series, type SummaryPoint } from "../../aggregate.ts";
import { DAY_MS, HOUR_MS, HOUR_RETENTION_MS, MINUTE_MS, MINUTE_RETENTION_MS } from "../../limits.ts";
import type { HostUsage, UsageLevel, UsageResource } from "./host-usage-model.ts";

export interface UsageWindow {
  readonly fromMs: number;
  readonly toMs: number;
  readonly bucketMs: number;
}

/** Whole buckets inside the requested window: minutes for up to a day, hours for more. */
export function usageWindow(params: URLSearchParams, now: number): UsageWindow | null {
  if ([...params.keys()].some(key => key !== "fromMs" && key !== "toMs")) return null;
  const [from, to] = [params.getAll("fromMs"), params.getAll("toMs")];
  if (from.length !== 1 || to.length !== 1 || ![...from, ...to].every(value => /^\d{1,15}$/u.test(value))) return null;
  const toMs = Math.min(Number(to[0]), now);
  const requested = Math.max(Number(from[0]), now - HOUR_RETENTION_MS);
  const bucketMs = toMs - requested <= DAY_MS && requested >= now - MINUTE_RETENTION_MS ? MINUTE_MS : HOUR_MS;
  const fromMs = Math.ceil(requested / bucketMs) * bucketMs;
  return fromMs < toMs ? { fromMs, toMs, bucketMs } : null;
}

/** The mean over all covered time and the highest mean of one bucket; null when no bucket has the value. */
function level<P>(whole: P | undefined, points: readonly P[], value: (point: P) => number | undefined): UsageLevel | null {
  const mean = whole === undefined ? undefined : value(whole);
  if (mean === undefined || !Number.isFinite(mean)) return null;
  return { mean, peak: points.reduce((highest, point) => Math.max(highest, value(point) ?? mean), mean) };
}

/** Of several devices, the one whose mean is the highest. */
function busiest<P, T extends { readonly level: UsageLevel }>(whole: readonly Series<P>[], points: readonly Series<P>[], measured: (id: string, whole: P | undefined, points: readonly P[]) => T | null): T | null {
  const byId = new Map(points.map(series => [series.id, series.points]));
  return whole.map(series => measured(series.id, series.points[0], byId.get(series.id) ?? [])).reduce<T | null>((best, next) => next === null || (best !== null && best.level.mean >= next.level.mean) ? best : next, null);
}

const usedPct = ({ total, available }: { readonly total: number; readonly available: number }) => total > 0 ? (1 - available / total) * 100 : undefined;

export function hostUsage(hostId: string, window: UsageWindow, life: { readonly fromMs: number; readonly toMs: number }, sampleIntervalMs: number | null, stored: readonly RollupPayload[]): HostUsage {
  const payloads = stored.map(({ services: _services, block: _block, ...payload }): RollupPayload => payload);
  const whole = combineRollups(payloads, window.fromMs, window.toMs - window.fromMs, sampleIntervalMs);
  const totals = whole === null ? [] : [whole];
  const summary = (rollupPoints(totals, "summary") as SummaryPoint[])[0];
  const summaries = rollupPoints(payloads, "summary") as SummaryPoint[];
  const of = (value: (point: SummaryPoint) => number | undefined) => level(summary, summaries, value);
  const disk = busiest(rollupPoints(totals, "disks") as Series<DiskPoint>[], rollupPoints(payloads, "disks") as Series<DiskPoint>[], (id, mean, points) => {
    const busy = level(mean, points, point => point.busyPct);
    return busy === null ? null : { id, level: busy, bytesPerSec: level(mean, points, point => point.readBytesPerSec + point.writeBytesPerSec)! };
  });
  const net = busiest(rollupPoints(totals, "nets") as Series<NetPoint>[], rollupPoints(payloads, "nets") as Series<NetPoint>[], (id, mean, points) => {
    const bytes = level(mean, points, point => point.rxBytesPerSec + point.txBytesPerSec);
    return bytes === null ? null : { id, level: bytes, faultsPerSec: level(mean, points, point => point.rxDropsPerSec + (point.txDropsPerSec ?? 0) + point.rxErrorsPerSec + point.txErrorsPerSec)! };
  });
  const filesystem = busiest(rollupPoints(totals, "filesystems") as Series<FilesystemPoint>[], rollupPoints(payloads, "filesystems") as Series<FilesystemPoint>[], (id, mean, points) => {
    const used = level(mean, points, usedPct);
    return used === null ? null : { id, level: used };
  });
  const usage = {
    cpuUsedPct: of(point => point.cpu === undefined ? undefined : point.cpu.user + point.cpu.system),
    cpuStealPct: of(point => point.cpu?.steal),
    cpuWaitingPct: of(point => point.psi?.cpu?.some60),
    memoryUsedPct: of(point => point.mem === undefined ? undefined : usedPct(point.mem)),
    memoryWaitingPct: of(point => point.psi?.memory?.some60),
    ioWaitingPct: of(point => point.psi?.io?.some60),
    disk: disk === null ? null : { id: disk.id, busyPct: disk.level, bytesPerSec: disk.bytesPerSec },
    filesystem: filesystem === null ? null : { id: filesystem.id, usedPct: filesystem.level },
    network: net === null ? null : { id: net.id, bytesPerSec: net.level, faultsPerSec: net.faultsPerSec }
  };
  const expectedMs = Math.max(0, Math.min(window.toMs, life.toMs) - Math.max(window.fromMs, life.fromMs));
  return {
    hostId, ...window, cpuCount: summary?.cpuCount ?? null, memoryBytes: summary?.mem?.total ?? null,
    buckets: payloads.length, coveredMs: whole?.coverageMs ?? 0, expectedMs,
    ...usage,
    unavailable: (Object.keys(usage) as UsageResource[]).filter(resource => usage[resource] === null)
  };
}
