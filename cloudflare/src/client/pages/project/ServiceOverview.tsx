import { createEffect, createMemo, createSignal, For, onSettled, Show } from "solid-js";
import type { JSX } from "@solidjs/web";
import { EmptyState, Skeleton } from "@laputa-systems/ui-dashboard";
import { getApplicationEvents } from "../../api";
import type { ApplicationSummary } from "../../../observe/application/telemetry";
import type { Track } from "../../columns";
import { createServiceHealth, meanLatency } from "../../components/HealthBars";
import { SummaryStrip, type SummaryCell } from "../../components/SummaryStrip";
import { Notice, Widget } from "../../components/ui";
import { createUpdateEffect } from "../../effect";
import { axisTime, count, elapsed, errorMessage, percent } from "../../format";
import { uptime } from "../../service-metrics";
import { useTelemetry } from "../../state";
import { PanelChart } from "../host/shared";
import { loadEvents, resultShares, type AppEvent } from "./application-events";
import { EVERY_EVENT, filterEvents, isFiltered, type EventFilter } from "./event-filter";
import { EventInspector } from "./EventInspector";
import { EventPlot } from "./EventPlot";
import { applicationOverview, operationLabel } from "./native-overview";
import { OperationResults } from "./OperationResults";
import { failingHealth, probeHealth } from "./service-state";
import "./service-overview.css";

const COMMON_RESULTS = 8;
const AROUND_EVENT_MS = 300_000;

/** The events of one summary window; a refresh replaces both together, so the plot never mixes windows. */
interface LoadedEvents {
  readonly data: ApplicationSummary;
  readonly events: readonly AppEvent[];
}

export function ServiceOverview(props: {
  readonly service: string;
  readonly data: ApplicationSummary;
  readonly refreshing: boolean;
  readonly probed: boolean;
  readonly onErrors: () => void;
  readonly onReady: (data: ApplicationSummary) => void;
}): JSX.Element {
  const model = createMemo(() => applicationOverview(props.data));
  const health = createServiceHealth(() => props.probed ? props.service : null);
  const [loaded, setLoaded] = createSignal<LoadedEvents | null>(null);
  const [failure, setFailure] = createSignal<string | null>(null);
  const [filter, setFilter] = createSignal<EventFilter>(EVERY_EVENT);
  const [picked, setPicked] = createSignal<string | null>(null);
  const change = (next: Partial<EventFilter>) => { setFilter(current => ({ ...current, ...next })); setPicked(null); };

  createEffect(() => props.data, data => {
    if ((data.totals?.events ?? 0) === 0) { setLoaded(null); return; }
    const controller = new AbortController();
    void loadEvents(data, window => getApplicationEvents(props.service, window, controller.signal))
      .then(events => { if (!controller.signal.aborted) { setLoaded({ data, events }); setFailure(null); } })
      .catch((error: unknown) => { if (!controller.signal.aborted) { setFailure(errorMessage(error)); props.onReady(data); } });
    return () => controller.abort();
  });
  const readyWhenQuiet = () => { if (model().events === 0) props.onReady(props.data); };
  onSettled(readyWhenQuiet);
  createUpdateEffect(() => props.data, readyWhenQuiet);

  const slowest = () => setPicked(filterEvents(loaded()?.events ?? [], filter()).reduce<AppEvent | undefined>((top, event) => top === undefined || event.ms > top.ms ? event : top, undefined)?.id ?? null);
  const cells = (): readonly SummaryCell[] => {
    const { count: total, failures, http } = model();
    const history = health.history();
    const up = history === null ? null : uptime(history.bars);
    return [
      { label: "Failing", value: percent(total === 0 ? undefined : failures / total * 100), detail: `${count(failures)} of ${count(total)}`, health: failingHealth(failures, total), active: filter().failed, onPick: failures > 0 || filter().failed ? () => change({ failed: !filter().failed, result: null }) : undefined },
      { label: http ? "Requests" : "Work", value: count(total), detail: isFiltered(filter()) ? "clear filters" : http ? "requests" : "events", onPick: isFiltered(filter()) ? () => change(EVERY_EVENT) : undefined },
      { label: "Typical time", value: elapsed(model().meanMs), detail: `longest ${elapsed(model().maxMs)}`, onPick: loaded() === null ? undefined : slowest },
      ...(history === null ? [] : [{ label: "Health check", value: up === null ? "—" : `${Number(up.toFixed(2))}%`, detail: `answers in ${elapsed(meanLatency(history.bars))}`, health: probeHealth(up) }]),
      { label: "Open issues", value: count(props.data.openIssues), detail: props.data.openIssues > 0 ? "review" : "none", onPick: props.data.openIssues > 0 ? props.onErrors : undefined }
    ];
  };

  return (
    <div class="service-overview" aria-busy={props.refreshing ? "true" : "false"} data-from-ms={props.data.fromMs} data-to-ms={props.data.toMs}>
      <SummaryStrip label="Service summary" cells={cells()} compact />
      <Show when={failure()}>{message => <Notice tone="warn">Events could not be loaded: {message()}</Notice>}</Show>
      <Show when={model().events > 0} fallback={<Widget title="Events"><EmptyState title="No application events in this window" detail="Choose a wider range or wait for this service to report activity." /></Widget>}>
        <Show when={loaded()} fallback={<Show when={failure() === null}><Widget title="Events"><Skeleton rows={4} chart /></Widget></Show>}>
          {current => <Events loaded={current()} filter={filter()} picked={picked()} change={change} onPick={setPicked} onDraw={() => props.onReady(current().data)} />}
        </Show>
      </Show>
      <Show when={health.error()}>{message => <Notice tone="warn">Health checks could not be loaded: {message()}</Notice>}</Show>
      <Show when={health.history()}>{history => {
        const track = (): Track => ({ times: history().bars.map(bar => bar.atMs), values: history().bars.map(bar => bar.meanMs) });
        const up = () => uptime(history().bars);
        return (
          <Widget title="Health check" expandable meta={<span class="cell-note">{up() === null ? "" : `${Number(up()!.toFixed(2))}% up`}</span>}>
            <PanelChart label="Probe time" area series={[{ label: "probe time", color: "blue", track: track() }]} format={elapsed} min={0} stepMs={history().stepMs} />
          </Widget>
        );
      }}</Show>
    </div>
  );
}

function Events(props: {
  readonly loaded: LoadedEvents;
  readonly filter: EventFilter;
  readonly picked: string | null;
  readonly change: (next: Partial<EventFilter>) => void;
  readonly onPick: (id: string | null) => void;
  readonly onDraw: () => void;
}): JSX.Element {
  const { showWindow } = useTelemetry();
  const [hovered, setHovered] = createSignal<string | null>(null);
  const all = () => props.loaded.events;
  const shown = createMemo(() => filterEvents(all(), props.filter));
  const plotted = createMemo(() => filterEvents(all(), props.filter, "brush"));
  const byResult = createMemo(() => resultShares(filterEvents(all(), props.filter, "result")));
  const byOperation = createMemo(() => filterEvents(all(), props.filter, "operation", "result"));
  /** The event under the pointer, else the chosen one, else the newest failure, else the newest. */
  const current = createMemo(() => {
    const byId = (id: string | null) => id === null ? undefined : shown().find(event => event.id === id);
    return byId(hovered()) ?? byId(props.picked) ?? shown().filter(event => event.failed).at(-1) ?? shown().at(-1);
  });
  const step = (by: number) => {
    const at = shown().findIndex(event => event.id === current()?.id);
    const next = shown()[Math.min(shown().length - 1, Math.max(0, at + by))];
    if (next !== undefined) { setHovered(null); props.onPick(next.id); }
  };
  const toggleResult = (result: string) => props.change({ result: props.filter.result === result ? null : result });
  const toggleOperation = (operation: string) => props.change({ operation: props.filter.operation === operation ? null : operation });
  const note = () => {
    const total = props.loaded.data.totals?.events ?? 0;
    return all().length >= total ? `${count(shown().length)} events` : `${count(shown().length)} of the newest ${count(all().length)} events; ${count(total)} in this window`;
  };
  return <>
    <Widget title="Events" expandable meta={<span class="cell-note">{note()}</span>}>
      <ResultFilters filter={props.filter} shares={byResult()} window={props.loaded.data} change={props.change} onResult={toggleResult} onZoom={showWindow} />
      <div class="event-split">
        <EventPlot events={plotted()} window={props.loaded.data} brush={props.filter.brush} selected={current()?.id} onHover={setHovered} onPick={props.onPick} onBrush={brush => props.change({ brush })} onStep={step} onDraw={props.onDraw} />
        <div class="event-inspect">
          <Show when={current()} fallback={<p class="cell-note">Nothing matches these filters.</p>}>
            {event => <EventInspector event={event()} all={all()} position={shown().findIndex(entry => entry.id === event().id)} of={shown().length} filter={props.filter} onStep={step} onResult={toggleResult} onOperation={toggleOperation}
              onZoom={() => showWindow({ fromMs: event().atMs - event().ms - AROUND_EVENT_MS, toMs: event().atMs + AROUND_EVENT_MS })} />}
          </Show>
        </div>
      </div>
    </Widget>
    <Widget title="Results by operation" bodyClass="flush">
      <OperationResults events={byOperation()} filter={props.filter} onOperation={toggleOperation}
        onResult={(operation, result) => props.change(props.filter.operation === operation && props.filter.result === result ? { operation: null, result: null } : { operation, result })} />
    </Widget>
  </>;
}

function ResultFilters(props: {
  readonly filter: EventFilter;
  readonly shares: ReturnType<typeof resultShares>;
  readonly window: { readonly fromMs: number; readonly toMs: number };
  readonly change: (next: Partial<EventFilter>) => void;
  readonly onResult: (result: string) => void;
  readonly onZoom: (window: { readonly fromMs: number; readonly toMs: number }) => void;
}): JSX.Element {
  const [everyResult, setEveryResult] = createSignal(false);
  const folded = () => !everyResult() && props.shares.length > COMMON_RESULTS + 1;
  const shares = () => {
    if (!folded()) return props.shares;
    const common = new Set([...props.shares].sort((left, right) => right.count - left.count).slice(0, COMMON_RESULTS));
    return props.shares.filter(share => common.has(share) || share.result === props.filter.result);
  };
  const time = (atMs: number) => axisTime(atMs, props.window.toMs - props.window.fromMs);
  return (
    <div class="result-chips" role="group" aria-label="Filter events">
      <For each={shares()} keyed={share => share.result}>
        {share => <button type="button" class="result-chip" aria-pressed={props.filter.result === share().result ? "true" : "false"} onClick={() => props.onResult(share().result)}><i class={`result-swatch result-${share().tone}`} />{share().result}<span class="cell-note">{count(share().count)}</span></button>}
      </For>
      <Show when={folded()}><button type="button" class="link" onClick={() => setEveryResult(true)}>{props.shares.length - COMMON_RESULTS} rarer results</button></Show>
      <span class="result-active">
        <Show when={props.filter.operation}>{operation => <button type="button" class="result-chip" aria-pressed="true" onClick={() => props.change({ operation: null })}>{operationLabel(operation())} ×</button>}</Show>
        <Show when={props.filter.failed}><button type="button" class="result-chip" aria-pressed="true" onClick={() => props.change({ failed: false })}>failed ×</button></Show>
        <Show when={props.filter.brush}>{brush => <>
          <button type="button" class="result-chip" aria-pressed="true" onClick={() => props.change({ brush: null })}>{time(brush().fromMs)} to {time(brush().toMs)} ×</button>
          <button type="button" class="link" onClick={() => props.onZoom(brush())}>Zoom page here</button>
        </>}</Show>
      </span>
    </div>
  );
}
