import { For, Show } from "solid-js";
import type { JSX } from "@solidjs/web";
import type { Health } from "../health";
import { HealthMark, MetricValue } from "./ui";

export interface SummaryCell {
  readonly label: string;
  readonly value: string;
  readonly detail: string;
  readonly health?: Health | undefined;
  readonly trend?: (() => JSX.Element) | undefined;
  /** Present when the cell acts on the page below it; `active` says whether that action is in force. */
  readonly onPick?: (() => void) | undefined;
  readonly active?: boolean | undefined;
}

function CellBody(props: { readonly cell: SummaryCell; readonly compact: boolean }): JSX.Element {
  return <>
    <span class="tile-label"><span>{props.cell.label}</span><HealthMark health={props.cell.health} showOk labelled /></span>
    <span class="tile-value"><MetricValue text={props.cell.value} /></span>
    <span class="tile-detail">{props.cell.detail}</span>
    <Show when={!props.compact}><span class="tile-spark">{props.cell.trend?.()}</span></Show>
  </>;
}

/** The headline figures of a page, in the look of the host summary. */
export function SummaryStrip(props: { readonly label: string; readonly cells: readonly SummaryCell[]; readonly compact?: boolean | undefined }): JSX.Element {
  const look = (cell: SummaryCell) => `strip-cell${cell.health === "elevated" || cell.health === "critical" ? ` is-${cell.health}` : ""}`;
  return (
    <section class={props.compact === true ? "status-strip dense compact" : "status-strip dense"} style={`--cells:${props.cells.length}`} aria-label={props.label}>
      <For each={props.cells} keyed={cell => cell.label}>
        {cell => (
          <Show when={cell().onPick !== undefined} fallback={<div class={`${look(cell())} strip-still`}><CellBody cell={cell()} compact={props.compact === true} /></div>}>
            <button type="button" class={look(cell())} aria-pressed={cell().active === undefined ? undefined : cell().active === true ? "true" : "false"} onClick={() => cell().onPick?.()}><CellBody cell={cell()} compact={props.compact === true} /></button>
          </Show>
        )}
      </For>
    </section>
  );
}
