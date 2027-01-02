import { describe, expect, it } from "vitest";
import { Table } from "../src/client/columns";
import { fleetScale, fleetTrack, headline, machine } from "../src/client/pages/fleet/machine";
import type { FleetMetrics } from "../src/client/queries";
import { tableView, type Cell } from "./support/history";

const table = (columns: Record<string, Cell[]>): never => Table.from(tableView(2, columns), [0, 1000]) as never;

function row(name: string, summary: Record<string, Cell[]>, filesystems: readonly (readonly [string, number, number])[] = []): FleetMetrics {
  return {
    host: { hostId: name, name, createdAtMs: 0, lastReceivedAtMs: 0, online: true } as unknown as FleetMetrics["host"],
    summary: table(summary), fromMs: 0, toMs: 2000, stepMs: 1000, filesystemStepMs: 1000, disks: [], nets: [],
    filesystems: filesystems.map(([mount, total, available]) => ({ id: mount, name: mount, table: table({ total: [total, total], available: [available, available] }) })) as unknown as FleetMetrics["filesystems"]
  };
}

describe("a host in the fleet", () => {
  it("is measured in its own cores and bytes, so equal percentages of unequal hosts differ", () => {
    const busy = { "cpu.user": [40, 50], "cpu.system": [0, 0] };
    const big = machine(row("big", { ...busy, cpuCount: [64, 64] })), small = machine(row("small", { ...busy, cpuCount: [2, 2] }));
    expect([big.cpu.now, small.cpu.now]).toEqual([32, 1]);
    expect([big.cpuPercent, small.cpuPercent]).toEqual([50, 50]);
    expect(fleetScale([big, small]).cores).toBe(64);
    expect(headline(big, "size")).toBe(64);
  });

  it("leaves unreported figures absent", () => {
    const quiet = machine(row("quiet", { "cpu.user": [10, null], "cpu.system": [1, null] }));
    expect([quiet.cores, quiet.cpu.now, quiet.memory.now, quiet.read.now, quiet.disk, quiet.fullest]).toEqual([undefined, undefined, undefined, undefined, undefined, undefined]);
  });

  it("sorts by GPU use, and a host without a GPU reading has none", () => {
    const busy = machine(row("busy", { "gpu.busyPct": [10, 35] })), none = machine(row("none", { "cpu.user": [1, 2] }));
    expect([headline(busy, "gpu"), headline(none, "gpu")]).toEqual([35, undefined]);
  });

  it("adds up its filesystems and still names the fullest", () => {
    const disks = machine(row("disks", {}, [["/", 100, 5], ["/data", 900, 800]]));
    expect(disks.disk).toEqual({ totalBytes: 1000, usedBytes: 195 });
    expect(disks.fullest).toEqual({ mount: "/", usedPercent: 95 });
  });
});

describe("the fleet total", () => {
  it("is a gap while a host that had reported is missing, and waits for no host that has not started", () => {
    const times = [0, 1000, 2000, 3000, 4000, 5000];
    const total = fleetTrack([
      { times, values: [1, 1, null, 1, 1, 1] },
      { times, values: [null, null, null, 5, 5, 5] }
    ], 1000);
    expect(total).toEqual({ times: [1000, 2000, 3000, 4000], values: [1, null, 6, 6] });
  });

  it("averages finer samples into one bucket", () => {
    expect(fleetTrack([{ times: [0, 1000, 1500, 2000], values: [9, 2, 4, 9] }], 1000)).toEqual({ times: [1000], values: [3] });
    expect(fleetTrack([], 1000)).toEqual({ times: [], values: [] });
  });
});
