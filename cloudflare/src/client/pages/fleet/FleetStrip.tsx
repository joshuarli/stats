import type { JSX } from "@solidjs/web";
import { Meter } from "@laputa-systems/ui-dashboard";
import type { Track } from "../../columns";
import { Sparkline } from "../../components/Sparkline";
import { SummaryStrip, type SummaryCell } from "../../components/SummaryStrip";
import { bytes, count, percent, rate } from "../../format";
import { healthOf, LIMITS } from "../../health";
import { fleetTrack, total, type Machine } from "./machine";

export function FleetStrip(props: { readonly machines: readonly Machine[] }): JSX.Element {
  const sum = (pick: (entry: Machine) => number | undefined) => total(props.machines.map(pick));
  const share = (part: number | undefined, whole: number | undefined) => part === undefined || whole === undefined || whole === 0 ? undefined : part / whole * 100;
  const most = (pick: (entry: Machine) => number | undefined) => {
    const top = props.machines.reduce<{ readonly name: string; readonly value: number } | undefined>((best, entry) => { const value = pick(entry); return value === undefined || (best !== undefined && best.value >= value) ? best : { name: entry.name, value }; }, undefined);
    return top === undefined ? "" : `most on ${top.name}`;
  };
  const trend = (label: string, tracks: readonly Track[], high?: number) => () => {
    const track = fleetTrack(tracks, Math.max(...props.machines.map(entry => entry.stepMs)));
    return <Sparkline series={[{ values: track.values }]} times={track.times} zeroBased domain={high === undefined ? undefined : { low: 0, high }} label={`All hosts, ${label}`} />;
  };
  const cells = (): readonly SummaryCell[] => {
    const cores = sum(entry => entry.cores), memory = sum(entry => entry.memoryBytes);
    const cpuUsed = sum(entry => entry.cpu.now), memoryUsed = sum(entry => entry.memory.now);
    const disk = sum(entry => entry.disk?.totalBytes), diskUsed = sum(entry => entry.disk?.usedBytes);
    const diskTraffic = (entry: Machine) => total([entry.read.now, entry.write.now]);
    const networkTraffic = (entry: Machine) => total([entry.received.now, entry.sent.now]);
    return [
      { label: "CPU", value: `${count(cpuUsed)} of ${count(cores)} cores`, detail: most(entry => entry.cpu.now), health: healthOf(share(cpuUsed, cores), LIMITS.cpuPercent) ?? undefined, trend: trend("CPU", props.machines.map(entry => entry.cpu.track), cores) },
      { label: "Memory", value: bytes(memoryUsed), detail: `of ${bytes(memory)}`, health: healthOf(share(memoryUsed, memory), LIMITS.memoryUsedPercent) ?? undefined, trend: trend("memory", props.machines.map(entry => entry.memory.track), memory) },
      { label: "Disk space", value: bytes(disk === undefined || diskUsed === undefined ? undefined : disk - diskUsed), detail: `free of ${bytes(disk)}, ${percent(share(diskUsed, disk))} used`, health: healthOf(share(diskUsed, disk), LIMITS.filesystemUsedPercent) ?? undefined,
        trend: () => <span class="strip-meter"><Meter value={share(diskUsed, disk)} warn={LIMITS.filesystemUsedPercent.elevated} bad={LIMITS.filesystemUsedPercent.critical} /></span> },
      { label: "Disk traffic", value: rate(sum(diskTraffic)), detail: most(diskTraffic), trend: trend("disk traffic", props.machines.flatMap(entry => [entry.read.track, entry.write.track])) },
      { label: "Network", value: rate(sum(networkTraffic)), detail: most(networkTraffic), trend: trend("network traffic", props.machines.flatMap(entry => [entry.received.track, entry.sent.track])) }
    ];
  };
  return <SummaryStrip label="All hosts" cells={cells()} />;
}
