import { createEffect, createMemo, createSignal, For, Show } from "solid-js";
import type { JSX } from "@solidjs/web";
import { ApiFailure, failureForResponse } from "../../api";
import { age } from "../../format";
import { minimumZoomMs, useTelemetry, type Range } from "../../state";
import { readParam, writeParam } from "../../urlState";
import { Skeleton } from "@laputa-systems/ui-dashboard";
import { createPagedList, jumpTo, ShowMore, Widget } from "../../components/ui";
import { compareSortValues, createSort, SortHeader } from "../../components/sort";
import { Info } from "../../components/Info";
import { decodeServiceComparison, decodeServiceDeploymentHistory } from "../../../deployments/service-decode";
import type { Deployment, DeploymentHistory } from "../../../deployments/model";
import type { ServiceComparison } from "../../../deployments/service-compare";
import type { SourceName } from "../../../deployments/service-metrics";
import { rolloutWindow } from "./rollout";
import type { ComparisonWindow, MetricComparison } from "../../../deployments/compare";
import "./deployments.css";

async function read<T>(what: "Deployment history" | "Deployment comparison", path: string, signal: AbortSignal, decode: (value: unknown) => T): Promise<T> {
  let response: Response;
  try { response = await fetch(path, { signal, credentials: "same-origin", cache: "no-store" }); }
  catch (cause) { throw new ApiFailure(0, `${what} request failed`, cause); }
  if (!response.ok) throw await failureForResponse(response, `${what} unavailable (${response.status})`);
  try { return decode(await response.json()); }
  catch (cause) { throw new ApiFailure(0, `Invalid ${what.toLowerCase()} response`, cause); }
}

export function loadServiceDeploymentHistory(service: string, signal: AbortSignal): Promise<DeploymentHistory> {
  return read("Deployment history", `/api/v1/services/${encodeURIComponent(service)}/deployments`, signal, value => decodeServiceDeploymentHistory(value, service));
}

function versionLabel(id: string, tag: string | null): string {
  return tag ?? id;
}

export function deploymentTitle(history: Pick<DeploymentHistory, "versions">, deployment: Deployment): string {
  const tag = (id: string) => versionLabel(id, history.versions.find(version => version.id === id)?.tag ?? null);
  return deployment.versions.map(version => deployment.versions.length === 1 ? tag(version.id) : `${tag(version.id)} ${version.percentage}%`).join(" / ");
}

function figure(value: number | null, unit = ""): string {
  if (value === null) return "—";
  return value.toLocaleString(undefined, { maximumFractionDigits: unit === "USD" ? 6 : 3 });
}

function suffix(unit: string): string {
  return unit === "%" ? "%" : unit === "" ? "" : ` ${unit}`;
}

function signed(value: number, text: string): string {
  return value > 0 ? `+${text}` : text;
}

function movement(metric: MetricComparison): string {
  return `${figure(metric.before, metric.unit)} → ${figure(metric.after, metric.unit)}${suffix(metric.unit)}`;
}

function delta(metric: MetricComparison): string {
  if (metric.delta === null) return "";
  if (metric.unit === "%") return `${signed(metric.delta, figure(metric.delta))} pp`;
  if (metric.deltaPercent === null) return `${signed(metric.delta, figure(metric.delta, metric.unit))}${suffix(metric.unit)}`;
  return `${signed(metric.deltaPercent, metric.deltaPercent.toLocaleString(undefined, { maximumFractionDigits: 1 }))}%`;
}

const VERDICT_CLASS: Record<MetricComparison["verdict"], string> = {
  improved: "improved",
  regressed: "regressed",
  unchanged: "quiet",
  "insufficient-data": "quiet",
  confounded: "quiet"
};

const RANGE = new Intl.DateTimeFormat(undefined, { month: "short", day: "numeric", hour: "numeric", minute: "2-digit" });
const MOMENT = new Intl.DateTimeFormat(undefined, { month: "short", day: "numeric", year: "numeric", hour: "numeric", minute: "2-digit" });
const COMPARISON_MOMENT = new Intl.DateTimeFormat(undefined, { year: "numeric", month: "short", day: "numeric", hour: "numeric", minute: "2-digit", timeZoneName: "short" });

function span(bounds: { readonly fromMs: number; readonly toMs: number }): string {
  return COMPARISON_MOMENT.formatRange(bounds.fromMs, bounds.toMs);
}

export type ServiceDeployments = ReturnType<typeof createServiceDeployments>;

const DEPLOYMENT_PAGE = 8;
const WINDOW_FOR_RANGE: Record<Range, ComparisonWindow> = { "1h": "1h", "6h": "6h", "24h": "24h", "7d": "24h", "30d": "24h" };

type ComparisonState =
  | { readonly kind: "ok"; readonly value: ServiceComparison }
  | { readonly kind: "error"; readonly deploymentId: string; readonly window: ComparisonWindow; readonly message: string };

export function createServiceDeployments(serviceName: () => string, range: () => Range, refreshKey: () => string, options: { readonly active: () => boolean } = { active: () => true }) {
  const [history, setHistory] = createSignal<DeploymentHistory | null>(null);
  const [selected, setSelected] = createSignal("");
  const window = createMemo(() => WINDOW_FOR_RANGE[range()]);
  const [comparisonState, setComparisonState] = createSignal<ComparisonState | null>(null);
  const [historyError, setHistoryError] = createSignal<string | null>(null);
  const comparison = (): ServiceComparison | null => {
    const state = comparisonState();
    return state?.kind === "ok" && state.value.deploymentId === selected() ? state.value : null;
  };
  const comparisonError = (): string | null => {
    const state = comparisonState();
    return state?.kind === "error" && state.deploymentId === selected() && state.window === window() ? state.message : null;
  };
  let linkPending = true;
  const { now, showWindow } = useTelemetry();

  createEffect(() => ({ service: serviceName(), tick: refreshKey() }), ({ service }) => {
    const controller = new AbortController();
    void loadServiceDeploymentHistory(service, controller.signal).then(value => {
      if (controller.signal.aborted) return;
      setHistory(value);
      setHistoryError(null);
      setSelected(current => value.deployments.some(deployment => deployment.id === current) ? current : value.deployments.find(deployment => deployment.id === readParam("deployment"))?.id ?? value.deployments[0]?.id ?? "");
      if (linkPending) {
        linkPending = false;
        const linked = readParam("deployment");
        if (linked !== null && value.deployments.some(deployment => deployment.id === linked)) focusOn(value.deployments, linked);
      }
    }).catch((error: unknown) => { if (!controller.signal.aborted) setHistoryError(error instanceof Error ? error.message : "Deployment history unavailable"); });
    return () => controller.abort();
  });

  createEffect(() => ({ service: serviceName(), id: selected(), window: window(), tick: refreshKey(), active: options.active() }), query => {
    if (!query.active) return;
    const controller = new AbortController();
    if (query.id === "") { setComparisonState(null); return; }
    setComparisonState(current => current?.kind === "error" ? null : current);
    void read("Deployment comparison", `/api/v1/services/${encodeURIComponent(query.service)}/deployments/${query.id}/comparison?window=${query.window}`, controller.signal, value => decodeServiceComparison(value, query.id, query.window)).then(value => {
      if (!controller.signal.aborted) setComparisonState({ kind: "ok", value });
    }).catch((error: unknown) => {
      if (controller.signal.aborted) return;
      setComparisonState({ kind: "error", deploymentId: query.id, window: query.window, message: error instanceof Error ? error.message : "Deployment comparison unavailable" });
    });
    return () => controller.abort();
  });

  const versions = createMemo(() => new Map((history()?.versions ?? []).map(version => [version.id, version])));
  const tag = (id: string) => versionLabel(id, versions().get(id)?.tag ?? null);
  const name = (deployment: Deployment) => deployment.versions.map(version => `${tag(version.id)} ${version.percentage}%`).join(" / ");
  const title = (deployment: Deployment) => {
    const value = history();
    return value === null ? deployment.id.slice(0, 8) : deploymentTitle(value, deployment);
  };
  const select = (id: string) => {
    setSelected(id);
    writeParam("deployment", id);
  };

  const focusOn = (deployments: readonly Deployment[], id: string) => {
    const target = deployments.find(deployment => deployment.id === id);
    if (target === undefined) return;
    select(id);
    showWindow(rolloutWindow(deployments, target, now(), minimumZoomMs(target.atMs, now())));
  };
  const focus = (id: string) => focusOn(history()?.deployments ?? [], id);

  const events = createMemo(() => (history()?.deployments ?? []).map(deployment => ({
    id: deployment.id,
    atMs: deployment.atMs,
    label: `deploy ${name(deployment)}`,
    short: title(deployment),
    plural: "deploys",
    onSelect: () => {
      focus(deployment.id);
      jumpTo("deployments");
    }
  })));
  const current = createMemo(() => history()?.deployments.find(deployment => deployment.id === selected()));
  const stale = () => {
    const state = comparisonState();
    return state?.kind === "ok" && (state.value.deploymentId !== selected() || state.value.window !== window());
  };
  const listed = () => (history()?.deployments.length ?? 0) > 0;

  return { history, listed, selected, select, focus, window, comparison, stale, historyError, comparisonError, name, title, events, current };
}

const SOURCE_LABELS: Record<SourceName, string> = { hosts: "Hosts", cgroup: "Service cgroup", probe: "Health probe", application: "Application" };

function sourceLabel(source: { readonly source: SourceName; readonly status: "available" | "unavailable"; readonly detail: string }): string {
  if (source.status === "available") return "Ready";
  const detail = source.detail;
  if (detail.includes("runs no health probes")) return "Not probed";
  if (detail.includes("no health URL")) return "Not set";
  if (detail.includes("after window is open") || detail.includes("reported before") || detail.includes("reported in neither") || detail.includes("reported after")) return "Collecting";
  if (detail.includes("No application events")) return "No data yet";
  return "Unavailable";
}

function ComparisonTable(props: { readonly comparison: ServiceComparison }): JSX.Element {
  const caveats = () => props.comparison.warnings.length;
  const waiting = () => props.comparison.reasonCodes.length > 0 && props.comparison.reasonCodes.every(code => code === "not-ready" || code === "unsettled");
  const { sort, sortBy } = createSort<"none" | "metric" | "value">({ key: "none", direction: 1 });
  const rows = () => {
    const metrics = props.comparison.metrics.filter(metric => metric.supersededBy === undefined);
    const key = sort().key;
    if (key === "none") return metrics;
    const direction = sort().direction;
    return [...metrics].sort((left, right) => {
      const leftValue = key === "metric" ? left.label : left.after ?? left.before;
      const rightValue = key === "metric" ? right.label : right.after ?? right.before;
      if (leftValue === null || rightValue === null) {
        if (leftValue === null && rightValue === null) return left.label.localeCompare(right.label);
        return leftValue === null ? 1 : -1;
      }
      return compareSortValues(leftValue, rightValue) * direction || left.label.localeCompare(right.label);
    });
  };
  return (
    <>
      <dl class="deployment-periods" aria-label="Comparison windows">
        <div><dt>Before</dt><dd>{span(props.comparison.before)}</dd></div>
        <div><dt>After</dt><dd>{span(props.comparison.after)}</dd></div>
      </dl>
      <p class="deployment-windows sources-line">
        <span>{`${props.comparison.window} each side`}</span>
        <For each={props.comparison.sources}>{source => <span class={`deployment-source-pill ${source.status}`} title={source.detail}>{SOURCE_LABELS[source.source]}: {sourceLabel(source)}</span>}</For>
      </p>
      <p class="deployment-excluded">Time between the windows is excluded around the deployment.</p>
        <details class="deployment-coverage">
          <summary>Data coverage</summary>
          <dl><For each={props.comparison.sources}>{source => <div><dt>{SOURCE_LABELS[source.source]}</dt><dd>{source.detail}</dd></div>}</For></dl>
        </details>
      <Show when={props.comparison.reasons.length > 0}>
        <div class="notice notice-warn deployment-reasons" role="status">
          <span><b>{waiting() ? "No verdict yet" : "No overall verdict"}</b><span>{waiting() ? "Waiting for comparison data to settle." : "The comparison has limitations."}</span>
            <details class="deployment-reason-details"><summary>Why</summary><ul><For each={props.comparison.reasons}>{reason => <li>{reason}</li>}</For></ul></details>
          </span>
        </div>
      </Show>
      <div class="table-scroll" role="region" aria-label="Deployment metric comparison">
        <table class="data-table compact deployment-table">
          <thead><tr><SortHeader label="Metric" sortKey="metric" sort={sort()} onSort={sortBy} /><SortHeader label="Before → after" sortKey="value" sort={sort()} onSort={sortBy} class="numeric" /></tr></thead>
          <tbody>
            <For each={rows()}>{metric => (
              <tr>
                <th scope="row">{metric.label}</th>
                <td class="numeric" title={metric.verdict.replaceAll("-", " ")}>
                  {metric.before === null && metric.after === null ? "unavailable" : movement(metric)}
                  <Show when={delta(metric)}>{text => <span class={`deployment-delta ${VERDICT_CLASS[metric.verdict]}`}>({text()})</span>}</Show>
                  <span class="ui-sr-only">, {metric.verdict.replaceAll("-", " ")}</span>
                </td>
              </tr>
            )}</For>
          </tbody>
        </table>
      </div>
      <Show when={caveats() > 0}>
        <details class="deployment-warnings">
          <summary>{caveats()} {caveats() === 1 ? "caveat" : "caveats"}</summary>
          <ul><For each={props.comparison.warnings}>{warning => <li>{warning}</li>}</For></ul>
        </details>
      </Show>
    </>
  );
}

export function DeploymentRail(props: { readonly deployments: ServiceDeployments }): JSX.Element {
  const { now } = useTelemetry();
  const { history, selected, select, focus, title } = props.deployments;
  const paged = createPagedList(() => history()?.deployments ?? [], DEPLOYMENT_PAGE);
  createEffect(() => (history()?.deployments ?? []).findIndex(deployment => deployment.id === selected()), index => { if (index >= 0) paged.reveal(index); });
  const moveSelection = (event: KeyboardEvent & { currentTarget: HTMLDivElement }) => {
    const items = history()?.deployments ?? [];
    const index = items.findIndex(deployment => deployment.id === selected());
    const target = event.key === "ArrowDown" ? index + 1 : event.key === "ArrowUp" ? index - 1 : event.key === "Home" ? 0 : event.key === "End" ? items.length - 1 : null;
    const next = target === null ? undefined : items[Math.min(items.length - 1, Math.max(0, target))];
    if (next === undefined) return;
    event.preventDefault();
    select(next.id);
    const row = items.indexOf(next);
    paged.reveal(row);
    const rows = event.currentTarget;
    requestAnimationFrame(() => rows.querySelectorAll<HTMLButtonElement>(".deployment-item")[row]?.focus());
  };
  return (
    <aside class="deployment-rail" aria-label="Deployments">
      <div class="deployment-rail-head"><h2>Deployments</h2></div>
      <div class="deployment-list" role="listbox" tabindex="-1" aria-label="Deployment" onKeyDown={moveSelection}>
        <For each={paged.visible()}>{deployment => (
          <button type="button" role="option" class="deployment-item" tabindex={selected() === deployment.id ? 0 : -1} aria-selected={selected() === deployment.id ? "true" : "false"} onClick={() => focus(deployment.id)}>
            <span class="deployment-item-head"><b>{title(deployment)}</b><span title={MOMENT.format(deployment.atMs)}>{age(deployment.atMs, now())}</span></span>
          </button>
        )}</For>
        <ShowMore hidden={paged.hidden()} noun="deployments" onMore={paged.more} />
      </div>
    </aside>
  );
}

export function DeploymentsWidget(props: { readonly deployments: ServiceDeployments }): JSX.Element {
  const { view, resetZoom } = useTelemetry();
  const { history, listed, focus, comparison, stale, historyError, comparisonError, title, current } = props.deployments;
  return (
    <Widget id="deployments" class="wide" title="Deployment" expandable>
      <Show when={historyError()}>{text => <div class="notice notice-warn" role="status"><span>{text()}</span></div>}</Show>
      <Show when={history() === null && historyError() === null}><Skeleton rows={4} /></Show>
      <Show when={history()?.enabled === true && history()?.deployments.length === 0 && historyError() === null}>
        <p class="panel-label">No deployments have been recorded for this service yet.</p>
      </Show>
      <Show when={listed()}>
        <div class="deployment-detail" aria-busy={stale() ? "true" : "false"}>
          <div class="deployment-head">
            <Show when={current()}>{deployment => (
              <div class="deployment-title">
                <b>{title(deployment())}</b>
                <span class="cell-note">{RANGE.format(deployment().atMs)} · {deployment().source}</span>
                <Info title="Deployment details">
                  <dl class="fact-list">
                    <dt>Deployed</dt><dd>{MOMENT.format(deployment().atMs)}</dd>
                    <dt>Source</dt><dd>{deployment().source}</dd>
                    <dt>Message</dt><dd>{deployment().message ?? "None recorded"}</dd>
                    <dt>ID</dt><dd class="mono">{deployment().id}</dd>
                  </dl>
                </Info>
                <Show
                  when={view() === null}
                  fallback={<button class="btn btn-small deployment-scope" type="button" onClick={resetZoom}>Show full range</button>}
                >
                  <button class="btn btn-small deployment-scope" type="button" onClick={() => focus(deployment().id)}>Zoom charts to this rollout</button>
                </Show>
              </div>
            )}</Show>
          </div>
          <div class="deployment-panels">
            <div class="deployment-panel">
              <Show when={comparisonError()}>{message => <div class="notice notice-warn" role="alert"><span>{message()}</span></div>}</Show>
              <Show when={stale() && comparison() !== null}><p class="panel-label" role="status">Updating comparison; showing the previous window.</p></Show>
              <Show when={comparison()} fallback={comparisonError() === null ? <Skeleton rows={6} /> : <p class="panel-label">Comparison unavailable.</p>}>{value => (
                <div class={stale() ? "deployment-comparison pending" : "deployment-comparison"}><ComparisonTable comparison={value()} /></div>
              )}</Show>
            </div>
          </div>
        </div>
      </Show>
    </Widget>
  );
}
