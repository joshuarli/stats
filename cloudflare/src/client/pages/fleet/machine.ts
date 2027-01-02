import { alignTracks, sumTracks, type TimeWindow } from "../../chart-data.ts";
import type { Track } from "../../columns.ts";
import { cpuUsed, lastCell, lastValue, memoryUsedBytes, usedShare } from "../../metrics.ts";
import type { FleetMetrics } from "../../queries.ts";
import type { HostSortKey } from "../../list-state.ts";

interface Usage {
  /** Null where the host reported nothing for that time. */
  readonly track: Track;
  readonly now: number | undefined;
}

/** One host in absolute units, so that hosts of different sizes compare on one scale. */
export interface Machine {
  readonly id: string;
  readonly name: string;
  readonly window: TimeWindow;
  readonly stepMs: number;
  readonly cores: number | undefined;
  readonly memoryBytes: number | undefined;
  readonly cpu: Usage;
  readonly cpuPercent: number | undefined;
  readonly gpuPercent: Usage;
  readonly memory: Usage;
  readonly load: Usage;
  readonly read: Usage;
  readonly write: Usage;
  readonly received: Usage;
  readonly sent: Usage;
  readonly disk: { readonly totalBytes: number; readonly usedBytes: number } | undefined;
  readonly fullest: { readonly mount: string; readonly usedPercent: number } | undefined;
}

export interface Scale {
  readonly cores: number;
  readonly memory: number;
  readonly load: number;
  readonly disk: number;
  readonly read: number;
  readonly write: number;
  readonly received: number;
  readonly sent: number;
}

export function machine(row: FleetMetrics): Machine {
  const table = row.summary;
  const usage = (tracks: readonly Track[]): Usage => {
    const { times, columns } = alignTracks([sumTracks(tracks)], row.stepMs);
    const values = columns[0] ?? [];
    return { track: { times, values }, now: lastCell(values) };
  };
  const cores = lastValue(table.cells("cpuCount"));
  const filesystems = row.filesystems.flatMap(entry => {
    const totalBytes = lastValue(entry.table.cells("total")), availableBytes = lastValue(entry.table.cells("available")), usedPercent = lastValue(usedShare(entry.table));
    return totalBytes === undefined || availableBytes === undefined || usedPercent === undefined ? [] : [{ mount: entry.name ?? entry.id, totalBytes, usedBytes: Math.max(0, totalBytes - availableBytes), usedPercent }];
  });
  return {
    id: row.host.hostId,
    name: row.host.name,
    window: { fromMs: row.fromMs, toMs: row.toMs },
    stepMs: row.stepMs,
    cores,
    memoryBytes: lastValue(table.cells("mem.total")),
    cpu: usage([{ times: table.times, values: cpuUsed(table).map(value => value === null || cores === undefined ? null : value / 100 * cores) }]),
    cpuPercent: lastCell(cpuUsed(table)),
    gpuPercent: usage([table.track("gpu.busyPct")]),
    memory: usage([{ times: table.times, values: memoryUsedBytes(table) }]),
    load: usage([table.track("load.one")]),
    read: usage(row.disks.map(entry => entry.table.track("readBytesPerSec"))),
    write: usage(row.disks.map(entry => entry.table.track("writeBytesPerSec"))),
    received: usage(row.nets.map(entry => entry.table.track("rxBytesPerSec"))),
    sent: usage(row.nets.map(entry => entry.table.track("txBytesPerSec"))),
    disk: filesystems.length === 0 ? undefined : { totalBytes: total(filesystems.map(entry => entry.totalBytes))!, usedBytes: total(filesystems.map(entry => entry.usedBytes))! },
    fullest: filesystems.reduce<Machine["fullest"]>((top, entry) => top === undefined || entry.usedPercent > top.usedPercent ? { mount: entry.mount, usedPercent: entry.usedPercent } : top, undefined)
  };
}

export function total(values: readonly (number | undefined)[]): number | undefined {
  return values.reduce((sum, value) => value === undefined ? sum : (sum ?? 0) + value, undefined);
}

/** The figure a column leads with, which is also what sorting by that column compares. */
export function headline(entry: Machine, key: HostSortKey): number | undefined {
  switch (key) {
    case "cpu": return entry.cpu.now;
    case "gpu": return entry.gpuPercent.now;
    case "memory": return entry.memory.now;
    case "load": return entry.load.now;
    case "diskSpace": return entry.disk === undefined ? undefined : entry.disk.totalBytes - entry.disk.usedBytes;
    case "diskIO": return entry.read.now;
    case "network": return entry.received.now;
    case "size": return entry.cores;
    case "name": return undefined;
  }
}

export function fleetScale(machines: readonly Machine[]): Scale {
  const most = (pick: (entry: Machine) => readonly (number | null | undefined)[]) => {
    let high = 1;
    for (const entry of machines) for (const value of pick(entry)) if (value !== null && value !== undefined && value > high) high = value;
    return high;
  };
  return {
    cores: most(entry => [entry.cores]),
    memory: most(entry => [entry.memoryBytes]),
    load: most(entry => entry.load.track.values),
    disk: most(entry => [entry.disk?.totalBytes]),
    read: most(entry => entry.read.track.values),
    write: most(entry => entry.write.track.values),
    received: most(entry => entry.received.track.values),
    sent: most(entry => entry.sent.track.values)
  };
}

/** The fleet's total over time. A bucket is null when a host that had already reported is missing from it, and the partly filled buckets at either end are left out. */
export function fleetTrack(tracks: readonly Track[], stepMs: number): Track {
  const hosts = tracks.map(track => {
    const buckets = new Map<number, { sum: number; samples: number }>();
    track.times.forEach((time, index) => {
      const value = track.values[index];
      if (value === null || value === undefined) return;
      const at = Math.floor(time / stepMs) * stepMs;
      const bucket = buckets.get(at) ?? { sum: 0, samples: 0 };
      buckets.set(at, { sum: bucket.sum + value, samples: bucket.samples + 1 });
    });
    return { buckets, firstAt: Math.min(...buckets.keys()) };
  });
  const seen = [...new Set(hosts.flatMap(host => [...host.buckets.keys()]))].sort((left, right) => left - right);
  const times: number[] = [];
  for (let at = (seen[0] ?? 0) + stepMs; at < (seen.at(-1) ?? 0); at += stepMs) times.push(at);
  return { times, values: times.map(at => {
    let sum: number | null = null;
    for (const host of hosts) {
      if (host.firstAt > at) continue;
      const bucket = host.buckets.get(at);
      if (bucket === undefined) return null;
      sum = (sum ?? 0) + bucket.sum / bucket.samples;
    }
    return sum;
  }) };
}
