import { encodeFrame } from "../../src/ingest/encode.ts";

export const MINUTE_MS = 60_000;
export const HOUR_MS = 60 * MINUTE_MS;

export interface SampleTime {
  /** What the sender's wall clock says. */
  readonly atMs: number;
  readonly monoMs: number;
}

/** One host sample whose counters all grow with the sender's monotonic clock, so every rate is constant. */
function sample({ atMs, monoMs }: SampleTime): Record<string, unknown> {
  const ticks = Math.floor(monoMs / 10);
  return {
    seq: String(Math.floor(monoMs / 1000)), atMs: String(atMs), monoMs: String(monoMs),
    cpu: { user: String(ticks), system: String(ticks), idle: String(ticks * 2), total: String(ticks * 4) },
    load: { one: "1.000", five: "0.500", fifteen: "0.250" },
    mem: { total: "8000000000", available: "6000000000", swapTotal: "0", swapFree: "0" },
    uptimeMs: String(monoMs), cpuCount: 4,
    disks: [{ id: "8:0", name: "sda", reads: String(ticks), readSectors: String(ticks * 8), writes: String(ticks), writeSectors: String(ticks * 8), ioMs: String(ticks) }],
    nets: [{ id: "eth0", rxBytes: String(ticks * 100), rxPackets: String(ticks), rxDrops: "0", rxErrors: "0", txBytes: String(ticks * 50), txPackets: String(ticks), txErrors: "0", txDrops: "0" }],
    services: [{ name: "web", cpuUsec: String(monoMs * 100), memoryCurrent: "1000000", memoryPeak: "2000000" }]
  };
}

/** `count` samples at one interval, the last one taken at `lastAtMs`. */
export function sampleTimes(lastAtMs: number, intervalMs: number, count: number, monoStartMs = 1_000_000): SampleTime[] {
  return Array.from({ length: count }, (_, index) => ({ atMs: lastAtMs - (count - 1 - index) * intervalMs, monoMs: monoStartMs + index * intervalMs }));
}

export function frame(hostId: string, bootId: string, times: readonly SampleTime[]): Uint8Array<ArrayBuffer> {
  return Uint8Array.from(encodeFrame({ hostId, bootId, samples: times.map(sample) }));
}
