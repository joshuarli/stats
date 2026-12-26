import { createMemo, For } from "solid-js";
import type { JSX } from "@solidjs/web";
import { ResultBar } from "../../components/ResultBar";
import { compareSortValues, createSort, SortHeader } from "../../components/sort";
import { count, elapsed, percent } from "../../format";
import { quantile, resultShares, type AppEvent } from "./application-events";
import type { EventFilter } from "./event-filter";
import { operationLabel } from "./native-overview";

type Column = "operation" | "count" | "failed" | "median" | "p95";

function operationRows(events: readonly AppEvent[]) {
  const groups = new Map<string, AppEvent[]>();
  for (const event of events) {
    const group = groups.get(event.operation);
    if (group === undefined) groups.set(event.operation, [event]);
    else group.push(event);
  }
  return [...groups].map(([operation, group]) => {
    const times = group.map(event => event.ms).sort((left, right) => left - right);
    return { operation, count: group.length, failed: group.filter(event => event.failed).length, median: quantile(times, 0.5) ?? 0, p95: quantile(times, 0.95) ?? 0, shares: resultShares(group) };
  });
}

/** Every operation with how its events ended. A row filters by the operation, a bar segment by the operation and that result. */
export function OperationResults(props: { readonly events: readonly AppEvent[]; readonly filter: EventFilter; readonly onOperation: (operation: string) => void; readonly onResult: (operation: string, result: string) => void }): JSX.Element {
  const { sort, sortBy } = createSort<Column>({ key: "count", direction: -1 }, { count: -1, failed: -1, median: -1, p95: -1 });
  const rows = createMemo(() => operationRows(props.events));
  const sorted = () => [...rows()].sort((left, right) => compareSortValues(left[sort().key], right[sort().key]) * sort().direction || right.count - left.count || left.operation.localeCompare(right.operation));
  return (
    <div class="table-scroll operation-results">
      <table class="data-table" aria-label="Results by operation">
        <thead><tr>
          <SortHeader label="Operation" sortKey="operation" sort={sort()} onSort={sortBy} />
          <th>Results</th>
          <SortHeader label="Events" sortKey="count" sort={sort()} onSort={sortBy} class="numeric" />
          <SortHeader label="Failed" sortKey="failed" sort={sort()} onSort={sortBy} class="numeric" />
          <SortHeader label="Median" sortKey="median" sort={sort()} onSort={sortBy} class="numeric" />
          <SortHeader label="95th pct" sortKey="p95" sort={sort()} onSort={sortBy} class="numeric" />
        </tr></thead>
        <tbody>
          <For each={sorted()} keyed={row => row.operation}>
            {row => (
              <tr class="link-row" data-selected={props.filter.operation === row().operation ? "" : undefined} onClick={() => props.onOperation(row().operation)}>
                <td><button type="button" class="operation-name" title={row().operation} aria-pressed={props.filter.operation === row().operation ? "true" : "false"} onClick={event => { event.stopPropagation(); props.onOperation(row().operation); }}>{operationLabel(row().operation)}</button></td>
                <td><ResultBar shares={row().shares} selected={props.filter.result} onPick={result => props.onResult(row().operation, result)} /></td>
                <td class="numeric">{count(row().count)}</td>
                <td class={row().failed > 0 ? "numeric text-critical" : "numeric cell-note"}>{row().failed === 0 ? "0" : `${count(row().failed)} (${percent(row().failed / row().count * 100)})`}</td>
                <td class="numeric">{elapsed(row().median)}</td>
                <td class="numeric">{elapsed(row().p95)}</td>
              </tr>
            )}
          </For>
        </tbody>
      </table>
    </div>
  );
}
