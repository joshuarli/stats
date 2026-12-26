import { createEffect, createMemo, createSignal, Errored, For, Loading, refresh, Show, untrack } from "solid-js";
import type { JSX } from "@solidjs/web";
import { EmptyState, Skeleton } from "@laputa-systems/ui-dashboard";
import { getApplicationSummary, type Service } from "../../api";
import type { ApplicationSummary } from "../../../observe/application/telemetry";
import { sumTracks } from "../../chart-data";
import type { Track } from "../../columns";
import { createServiceHealth, HealthLine, meanLatency } from "../../components/HealthBars";
import { ResultBar } from "../../components/ResultBar";
import { Sparkline } from "../../components/Sparkline";
import { SummaryStrip } from "../../components/SummaryStrip";
import { ErrorState, Notice, Widget } from "../../components/ui";
import { createUpdateEffect } from "../../effect";
import { age, count, elapsed, errorMessage, percent } from "../../format";
import { createListQuery, loadServices } from "../../queries";
import { selectedWindow, uptime } from "../../service-metrics";
import { PROJECT_REFRESH_TICKS, useTelemetry } from "../../state";
import { routeWithRange } from "../../urlState";
import { applicationOverview } from "./native-overview";
import { failingHealth, serviceState, summaryShares, type ServiceState } from "./service-state";
import "../../styles/trend-table.css";
import "./native-services.css";

type Summaries = ReadonlyMap<string, ApplicationSummary>;

interface Entry {
  readonly service: Service;
  readonly data: ApplicationSummary | undefined;
  readonly work: ReturnType<typeof applicationOverview> | undefined;
  readonly state: ServiceState;
}

/** Every service with its work in the selected window, worst first. A failed refresh keeps what the same window last showed. */
function createServiceEntries() {
  const { range, view, now, tick, manualTick } = useTelemetry();
  const { data: services, error: listError } = createListQuery(loadServices);
  const refreshKey = createMemo(() => `${Math.floor(tick() / PROJECT_REFRESH_TICKS)}:${manualTick()}`);
  createUpdateEffect(refreshKey, () => { void refresh(services); });
  const [summaries, setSummaries] = createSignal<Summaries>(new Map());
  const [settled, setSettled] = createSignal(false);
  const [error, setError] = createSignal<string | null>(null);
  const names = createMemo(() => services().map(service => service.name).sort().join(" "));
  let loadedWindow: string | null = null;
  createEffect(() => ({ names: names(), range: range(), view: view(), key: refreshKey() }), query => {
    const controller = new AbortController();
    const { fromMs, toMs } = selectedWindow(query.range, query.view, untrack(now));
    const selection = `${query.range}:${query.view?.fromMs ?? ""}:${query.view?.toMs ?? ""}`;
    const listed = query.names === "" ? [] : query.names.split(" ");
    void Promise.allSettled(listed.map(name => getApplicationSummary(name, fromMs, toMs, controller.signal))).then(results => {
      if (controller.signal.aborted) return;
      const kept: Summaries = loadedWindow === selection ? untrack(summaries) : new Map();
      setSummaries(new Map(results.flatMap((result, index) => {
        const name = listed[index]!;
        const value = result.status === "fulfilled" ? result.value : kept.get(name);
        return value === undefined ? [] : [[name, value] as const];
      })));
      const failed = results.find(result => result.status === "rejected");
      setError(failed === undefined ? null : errorMessage(failed.reason));
      setSettled(true);
      loadedWindow = selection;
    });
    return () => controller.abort();
  });
  const entries = createMemo((): readonly Entry[] => services().map(service => {
    const data = summaries().get(service.name);
    const work = data?.totals == null ? undefined : applicationOverview(data);
    return { service, data, work, state: serviceState(service, work) };
  }).sort((left, right) => left.state.rank - right.state.rank || (right.work?.events ?? 0) - (left.work?.events ?? 0) || left.service.name.localeCompare(right.service.name)));
  const listed = createMemo(() => services().length > 0);
  return { entries, listed, settled, error, listError };
}

export function NativeServicesPage(): JSX.Element {
  const { entries, listed, settled, error, listError } = createServiceEntries();
  return (
    <Errored fallback={(failure, reset) => <ErrorState error={failure()} retry={reset} />}>
      <Show when={listError() !== null}><Notice tone="warn">{errorMessage(listError())}</Notice></Show>
      <Show when={error()}>{message => <Notice tone="warn">Some work could not be read: {message()}</Notice>}</Show>
      <Loading fallback={<Widget title="Services"><Skeleton rows={6} /></Widget>}>
        <Show when={listed()} fallback={<Widget title="Services"><EmptyState title="No services are configured." detail="Create one with statsctl service create; see docs/operations.md." /></Widget>}>
          <ServicesStrip entries={entries()} />
          <Widget title="Services" bodyClass="flush">
            <div class="table-scroll trend-table services-trends" role="region" aria-label="Services table">
              <table class="data-table" aria-label="Services">
                <thead><tr><th>Service</th><th>Health check</th><th>Work</th><th>Results</th><th>Time</th><th>Deployed</th></tr></thead>
                <tbody><For each={entries()} keyed={entry => entry.service.name}>{entry => <ServiceRow entry={entry()} settled={settled()} />}</For></tbody>
              </table>
            </div>
          </Widget>
        </Show>
      </Loading>
    </Errored>
  );
}

function ServicesStrip(props: { readonly entries: readonly Entry[] }): JSX.Element {
  const working = () => props.entries.flatMap(entry => entry.work === undefined ? [] : [entry.work]);
  const probed = () => props.entries.filter(entry => entry.service.healthUrl !== null);
  const withStatus = (status: "ok" | "degraded" | "down") => probed().filter(entry => entry.service.health?.status === status).length;
  const total = () => working().reduce((sum, work) => sum + work.count, 0);
  const failures = () => working().reduce((sum, work) => sum + work.failures, 0);
  const issues = () => props.entries.reduce((sum, entry) => sum + (entry.data?.openIssues ?? 0), 0);
  const trend = (pick: (work: NonNullable<Entry["work"]>) => Track, label: string, tone?: "viz-critical") => () => {
    const track = sumTracks(working().map(pick));
    return <Sparkline series={[{ values: track.values, class: tone }]} times={track.times} zeroBased label={label} />;
  };
  const answering = () => {
    const quiet = probed().length - withStatus("ok") - withStatus("degraded") - withStatus("down");
    return [[withStatus("down"), "down"], [withStatus("degraded"), "degraded"], [quiet, "not probed yet"]].filter(([services]) => services !== 0).map(part => part.join(" ")).join(", ") || "all answering";
  };
  return <SummaryStrip label="All services" cells={[
    { label: "Up", value: `${withStatus("ok")} of ${probed().length}`, detail: answering(), health: withStatus("down") > 0 ? "critical" : withStatus("degraded") > 0 ? "elevated" : withStatus("ok") > 0 ? "ok" : undefined },
    { label: "Work", value: count(total()), detail: "requests and events", trend: trend(work => work.traffic, "All work") },
    { label: "Failing", value: percent(total() === 0 ? undefined : failures() / total() * 100), detail: `${count(failures())} of ${count(total())}`, health: failingHealth(failures(), total()), trend: failures() === 0 ? undefined : trend(work => work.failureTrack, "All failures", "viz-critical") },
    { label: "Open issues", value: count(issues()), detail: `in ${props.entries.filter(entry => (entry.data?.openIssues ?? 0) > 0).length} services` }
  ]} />;
}

function ServiceRow(props: { readonly entry: Entry; readonly settled: boolean }): JSX.Element {
  const { range, now } = useTelemetry();
  const service = () => props.entry.service;
  const state = () => props.entry.state;
  const href = () => routeWithRange(`#/service/${encodeURIComponent(service().name)}`, range());
  const health = createServiceHealth(() => service().healthUrl === null ? null : service().name);
  const deployed = () => { const latest = service().latestDeployment; return latest?.status === "available" ? latest.deployment.atMs : undefined; };
  const tone = () => state().health === "critical" ? "bad" : state().health === "elevated" ? "warn" : state().health === "ok" ? "ok" : "neutral";
  return (
    <tr>
      <td>
        <div class="service-cell">
          <span class={`status-dot tone-${tone()}`} aria-hidden="true" />
          <div>
            <a class="entity-name" href={href()}>{service().name}</a>
            <span class={`cell-note trend-line${state().health === "critical" ? " text-critical" : state().health === "elevated" ? " text-elevated" : ""}`}>{state().note}</span>
          </div>
        </div>
      </td>
      <td>
        <Show when={health.history()} fallback={<span class="trend-none">{service().healthUrl === null ? "Not probed" : health.error() ?? ""}</span>}>
          {history => {
            const up = () => uptime(history().bars);
            return <>
              <HealthLine history={history()} label={service().name} />
              <div class="trend-read"><b>{up() === null ? "—" : `${Number(up()!.toFixed(2))}%`}</b><span class="cell-note">up</span><span class="trend-end">{elapsed(meanLatency(history().bars))}</span></div>
            </>;
          }}
        </Show>
      </td>
      <Show when={props.entry.work} fallback={<td colspan="3"><span class="trend-none">{props.entry.data !== undefined ? "No work reported" : props.settled ? "Work could not be read" : ""}</span></td>}>
        {work => <>
          <td>
            <span class="trend-plot"><Sparkline series={[{ values: work().traffic.values }, ...(work().failures > 0 ? [{ values: failuresPerMinute(work(), props.entry.data!.stepMs), class: "viz-critical" }] : [])]} times={work().traffic.times} zeroBased label={`${service().name} work`} /></span>
            <div class="trend-read"><b>{count(work().count)}</b><span class="cell-note">{work().http ? "requests" : "events"}</span></div>
          </td>
          <td>
            <span class="trend-track"><ResultBar shares={summaryShares(props.entry.data!.totals!)} /></span>
            <div class="trend-read"><b class={state().health !== "ok" && failingHealth(work().failures, work().count) !== "ok" ? "text-critical" : ""}>{percent(work().count === 0 ? undefined : work().failures / work().count * 100)}</b><span class="cell-note">{work().failures === 0 ? "failed" : `failed, ${count(work().failures)}`}</span></div>
          </td>
          <td>
            <span class="trend-plot"><Sparkline series={[{ values: work().mean.values }]} times={work().mean.times} zeroBased label={`${service().name} mean time`} /></span>
            <div class="trend-read"><b>{elapsed(work().meanMs)}</b><span class="cell-note">longest {elapsed(work().maxMs)}</span></div>
          </td>
        </>}
      </Show>
      <td><span class="trend-track service-deployed">{deployed() === undefined ? "—" : age(deployed(), now())}</span></td>
    </tr>
  );
}

/** Failures on the scale of the work line, which is a rate. */
function failuresPerMinute(work: NonNullable<Entry["work"]>, stepMs: number): readonly (number | null)[] {
  return work.failureTrack.values.map(value => value === null ? null : value * 60_000 / stepMs);
}
