import { For, Show } from "solid-js";
import type { JSX } from "@solidjs/web";
import type { HostVolume } from "../../../host-volume";
import { Widget } from "../../components/ui";
import { bytes } from "../../format";

const rows = [
  { label: "Disk read", field: "diskReadBytes" },
  { label: "Disk written", field: "diskWriteBytes" },
  { label: "Network received", field: "netRxBytes" },
  { label: "Network sent", field: "netTxBytes" }
] as const;

function volumeCell(value: string | undefined): JSX.Element {
  return <td title={value === undefined ? undefined : `${value} B`}>{bytes(value === undefined ? undefined : Number(value))}</td>;
}

export function HostVolumeWidget(props: { readonly volume: HostVolume }): JSX.Element {
  return (
    <Widget title="Data volume">
      <div class="table-scroll">
        <table class="data-table compact" aria-label="Host data volume">
          <thead><tr>
            <th scope="col">Metric</th>
            <th scope="col">Recorded in window</th>
            <th scope="col" title="Cumulative counters from devices and interfaces in the latest sample">Since boot</th>
          </tr></thead>
          <tbody>
            <For each={rows}>{row => (
              <tr>
                <th scope="row">{row.label}</th>
                {volumeCell(props.volume.window[row.field])}
                {volumeCell(props.volume.sinceBoot[row.field])}
              </tr>
            )}</For>
          </tbody>
        </table>
      </div>
      <Show when={props.volume.boundaryLimited}>
        <p class="cell-note">Partial buckets at the window edges are excluded where finer history has expired.</p>
      </Show>
    </Widget>
  );
}
