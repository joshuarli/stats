import { Show } from "solid-js";
import type { JSX } from "@solidjs/web";
import { Icon, Meter } from "@laputa-systems/ui-dashboard";
import type { Track } from "../../columns";
import { OsLogo } from "../../components/OsLogo";
import { Sparkline } from "../../components/Sparkline";
import { EntityCell } from "../../components/ui";
import { bytes, count, percent, rate } from "../../format";
import { LIMITS, loadLimits, memoryUsedLimits, type Limits } from "../../health";
import { osFamily } from "../../os";
import type { FleetRow } from "../../queries";
import { useTelemetry } from "../../state";
import { routeWithRange } from "../../urlState";
import type { Machine, Scale } from "./machine";

/** Sparklines keep this much of their 40 units clear above and below the plotted range. */
const SPARK_INSET = 4, SPARK_RANGE = 30, SPARK_UNITS = 40;

function Trend(props: { readonly label: string; readonly machine: Machine; readonly track: Track; readonly high: number; readonly mirror?: { readonly track: Track; readonly high: number }; readonly capacity?: number | undefined; readonly limits?: Limits | undefined; readonly compact?: boolean }): JSX.Element {
  const well = () => props.capacity === undefined ? 0 : (SPARK_INSET + SPARK_RANGE * Math.min(1, props.capacity / props.high)) / SPARK_UNITS * 100;
  return (
    <span class={["trend-plot", { "trend-plot-compact": props.compact === true }]} style={`--well:${well().toFixed(2)}%`}>
      <Sparkline
        series={props.mirror === undefined ? [{ values: props.track.values }] : [{ values: props.track.values, class: "viz-blue" }, { values: props.mirror.track.values, class: "viz-aqua", mirror: true }]}
        times={props.track.times} window={props.machine.window} zeroBased domain={{ low: -(props.mirror?.high ?? 0), high: props.high }} limits={props.limits} label={`${props.machine.name} ${props.label}`} />
    </span>
  );
}

export function HostRow(props: {
  readonly row: FleetRow;
  readonly machine: Machine;
  readonly scale: Scale;
  readonly guest?: boolean | undefined;
  readonly guests?: number | undefined;
  readonly open?: boolean | undefined;
  readonly onToggle?: (() => void) | undefined;
  readonly onNavigate: (id: string) => void;
  readonly onMount: (id: string, link: HTMLAnchorElement) => void;
}): JSX.Element {
  const { range } = useTelemetry();
  const own = () => props.machine;
  const system = () => props.row.system?.system;
  const cpuLimits = (): Limits | undefined => { const cores = own().cores; return cores === undefined ? undefined : { ...LIMITS.cpuPercent, elevated: LIMITS.cpuPercent.elevated / 100 * cores, critical: LIMITS.cpuPercent.critical / 100 * cores }; };
  const memoryPercent = () => { const { memoryBytes, memory } = own(); return memoryBytes === undefined || memoryBytes === 0 || memory.now === undefined ? undefined : memory.now / memoryBytes * 100; };
  const filling = () => { const fullest = own().fullest; return fullest !== undefined && fullest.usedPercent >= LIMITS.filesystemUsedPercent.elevated ? fullest : undefined; };
  return (
    <tr>
      <td>
        <div class={props.guest === true ? "trend-guest" : undefined}>
          <EntityCell
            marker={
              <span class="host-mark">
                <Show when={osFamily(system()?.os)} fallback={<span class="host-mark-empty"><Icon name="host" size={13} /></span>}><OsLogo os={system()?.os} size={14} tile /></Show>
                <span class="status-dot marker-status tone-ok" role="img" aria-label="online" title="online" />
              </span>
            }
            name={own().name}
            href={routeWithRange(`#/host/${own().id}`, range())}
            id={own().id}
            note={props.guest === true ? "guest, already counted" : processorName(system()?.cpu.model)}
            onNavigate={() => props.onNavigate(own().id)}
            onLinkMount={link => props.onMount(own().id, link)}
          />
          <Show when={(props.guests ?? 0) > 0}><button type="button" class="link trend-guests" aria-expanded={props.open === true ? "true" : "false"} onClick={() => props.onToggle?.()}>{props.open === true ? "Hide" : "Show"} {props.guests} {props.guests === 1 ? "guest" : "guests"}</button></Show>
        </div>
      </td>
      <td>
        <Trend label="CPU" machine={own()} track={own().cpu.track} high={props.scale.cores} capacity={own().cores} limits={cpuLimits()} />
        <div class="trend-read"><b>{count(own().cpu.now)}</b><span class="cell-note">of {count(own().cores)} cores</span><span class="trend-end">{percent(own().cpuPercent)}</span></div>
        <div class="trend-minor"><span class="cell-note">Load</span><b>{count(own().load.now)}</b><Trend label="load" machine={own()} track={own().load.track} high={props.scale.load} limits={loadLimits(own().cores)} compact /></div>
      </td>
      <td>
        <Show when={own().gpuPercent.track.values.some(value => value !== null)} fallback={<span class="trend-none">Not reported</span>}>
          <Trend label="GPU" machine={own()} track={own().gpuPercent.track} high={100} capacity={100} />
          <div class="trend-read"><b>{percent(own().gpuPercent.now)}</b><span class="cell-note">busy</span></div>
        </Show>
      </td>
      <td>
        <Trend label="memory" machine={own()} track={own().memory.track} high={props.scale.memory} capacity={own().memoryBytes} limits={memoryUsedLimits(own().memoryBytes)} />
        <div class="trend-read"><b>{bytes(own().memory.now)}</b><span class="cell-note">of {bytes(own().memoryBytes)}</span><span class="trend-end">{percent(memoryPercent())}</span></div>
      </td>
      <td>
        <Trend label="disk traffic" machine={own()} track={own().read.track} high={props.scale.read} mirror={{ track: own().write.track, high: props.scale.write }} />
        <div class="trend-read"><b>{rate(own().read.now)}</b><span class="cell-note">/ {rate(own().write.now)}</span></div>
      </td>
      <td>
        <Trend label="network traffic" machine={own()} track={own().received.track} high={props.scale.received} mirror={{ track: own().sent.track, high: props.scale.sent }} />
        <div class="trend-read"><b>{rate(own().received.now)}</b><span class="cell-note">/ {rate(own().sent.now)}</span></div>
      </td>
      <td>
        <Show when={own().disk} fallback={<span class="trend-none">Not reported</span>}>{disk => <>
          <span class="trend-track" style={`width:${Math.max(3, disk().totalBytes / props.scale.disk * 100).toFixed(1)}%`}><Meter value={disk().totalBytes === 0 ? undefined : disk().usedBytes / disk().totalBytes * 100} warn={LIMITS.filesystemUsedPercent.elevated} bad={LIMITS.filesystemUsedPercent.critical} /></span>
          <div class="trend-read"><b>{bytes(disk().totalBytes - disk().usedBytes)}</b><span class="cell-note">free of {bytes(disk().totalBytes)}</span></div>
          <Show when={filling()}>{fullest => <span class={`trend-line cell-note ${fullest().usedPercent >= LIMITS.filesystemUsedPercent.critical ? "text-critical" : "text-elevated"}`}>{fullest().mount} {percent(fullest().usedPercent)} full</span>}</Show>
        </>}</Show>
      </td>
    </tr>
  );
}

function processorName(model: string | undefined): string | undefined {
  return model?.replace(/ \d+-Core Processor|\(R\)|\(TM\)| CPU @.*/gu, "");
}
