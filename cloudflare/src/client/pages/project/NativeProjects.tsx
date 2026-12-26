import { createEffect, createMemo, createSignal, Errored, For, lazy, Loading, refresh, Show } from "solid-js";
import type { JSX } from "@solidjs/web";
import { useParams } from "@solidjs/router";
import { Badge, EmptyState, PageHeader, Skeleton } from "@laputa-systems/ui-dashboard";
import { createListQuery, loadServices } from "../../queries";
import { ErrorState, Notice, Widget } from "../../components/ui";
import { DeploymentEvents } from "../../components/DeploymentEvents";
import { createServiceDeployments, deploymentTitle } from "./Deployments";
import { createObservability } from "./Observe";
import { PanelChart } from "../host/shared";
import { PROJECT_REFRESH_TICKS, rangeMs, useTelemetry } from "../../state";
import { routeWithRange, readParam, writeParam } from "../../urlState";
import { age, count, errorMessage, milliseconds } from "../../format";
import { createServiceResources, NoServiceResources, ServiceResourcesView } from "../../components/ServiceResources";
import { createServiceHealth, HealthBars } from "../../components/HealthBars";
import { createUpdateEffect } from "../../effect";
import { RETENTION_MS } from "../../../observe/core/limits";
import { getApplicationSummary, type Service } from "../../api";
import type { ApplicationSummary } from "../../../observe/application/telemetry";
import { applicationTrack } from "./native-series";
import { ServiceDeploySummary } from "../ServicePage";
import "./project.css";
import { startProjectJourney } from "../../project-journey";

const Platform = lazy(() => import("./Platform"));
const IssuesWidget = lazy(() => import("./ObserveSection").then(module => ({ default: module.IssuesWidget })));
const ObserveModal = lazy(() => import("./ObserveSection").then(module => ({ default: module.ObserveModal })));
const ServiceOverview = lazy(() => import("./ServiceOverview").then(module => ({ default: module.ServiceOverview })));
const SUMMARY_WINDOW_LIMIT = 5;

function healthLabel(service: Service): string {
  if (service.healthUrl === null) return service.lifecycle === "finite" ? "finite, no probe" : "missing";
  const health = service.health;
  if (health === undefined || health.status === "unprobed") return "health not probed yet";
  return health.status === "down" ? `down: ${health.reason ?? "health check failed"}` : health.status;
}

function ServiceResourcesSection(props: { readonly service: Service }): JSX.Element {
  const { hosts } = useTelemetry();
  const resources = createServiceResources(() => props.service.hostIds);
  const hostName = (hostId: string) => hosts().find(host => host.hostId === hostId)?.name ?? hostId;
  const health = createServiceHealth(() => props.service.healthUrl === null ? null : props.service.name);
  return <>
    <Widget id="service-health" title="Health" meta={<span class="cell-note mono">{props.service.healthUrl ?? "no health URL"}</span>}>
      <Show when={props.service.healthUrl !== null} fallback={<p class="cell-note">{props.service.lifecycle === "finite" ? "This service is finite, so it is not probed. Its receipts say whether a run finished." : "This service has no health URL. Set one with statsctl service update --health-url."}</p>}>
        <Show when={health.error()}>{message => <Notice tone="warn">{message()}</Notice>}</Show>
        <Show when={health.history()} fallback={<Skeleton rows={1} />}>{history => <HealthBars history={history()} label={`${props.service.name} health`} />}</Show>
      </Show>
    </Widget>
    <ServiceResourcesView results={resources.results()} error={resources.error()} only={props.service.name} hostName={hostName}
      empty={<NoServiceResources detail={`No host agent reports a cgroup service named ${props.service.name}. Add {"name": "${props.service.name}", "unit": ...} to the services list in the agent configuration on its hosts.`} />} />
  </>;
}

function healthTone(health: Service["health"]): "ok" | "bad" | "neutral" {
  return health?.status === "ok" ? "ok" : health?.status === "down" || health?.status === "missing" ? "bad" : "neutral";
}

export function NativeServicePage(): JSX.Element {
  const params = useParams();
  const { data: services, error: listError } = createListQuery(loadServices);
  const { range, tick, manualTick } = useTelemetry();
  createUpdateEffect(() => `${Math.floor(tick() / PROJECT_REFRESH_TICKS)}:${manualTick()}`, () => { void refresh(services); });
  return <Errored fallback={(error, reset) => <ErrorState error={error()} retry={reset} />}><Loading fallback={<Skeleton rows={2} />}>
      <Show when={listError() !== null}><Notice tone="warn">{errorMessage(listError())}</Notice></Show>
    <Show when={services().find(service => service.name === (params.serviceName ?? params.projectId))?.name} keyed fallback={<EmptyState title="Service not found" detail="This service is not registered." action={<a href={routeWithRange("#/services", range())}>Back to services</a>} />}>
      {name => <NativeProject service={services().find(service => service.name === name)!} />}
    </Show>
  </Loading></Errored>;
}

type Section = "overview" | "resources" | "deploys" | "errors" | "signals" | "platform";
const SECTION_LABELS: readonly (readonly [Section, string])[] = [["overview", "Overview"], ["resources", "Resources"], ["deploys", "Deployments"], ["errors", "Errors"], ["signals", "Signals"], ["platform", "Platform"]];
function initialSection(): Section {
  return SECTION_LABELS.find(([item]) => item === readParam("section"))?.[0] ?? (readParam("deployment") !== null ? "deploys" : readParam("issue") !== null ? "errors" : "overview");
}

function NativeProject(props: { readonly service: Service }): JSX.Element {
  const serviceName = props.service.name;
  const { range, view, now, tick, manualTick } = useTelemetry();
  const refreshKey = createMemo(() => `${Math.floor(tick() / PROJECT_REFRESH_TICKS)}:${manualTick()}`);
  const [section, setSection] = createSignal<Section>(serviceName === "stats" || initialSection() !== "platform" ? initialSection() : "overview");
  const deployments = createServiceDeployments(() => serviceName, range, refreshKey, { active: () => section() === "deploys" });
  const [data, setData] = createSignal<ApplicationSummary | null>(null);
  const [error, setError] = createSignal<string | null>(null);
  const [refreshing, setRefreshing] = createSignal(false);
  let loadedWindow: string | null = null;
  let loadedKey: string | null = null;
  let revalidateCached = false;
  let journey: ReturnType<typeof startProjectJourney> | undefined;
  let entered = false;
  const summaries = new Map<string, ApplicationSummary>();
  const windowAt = () => {
    const end = Math.min(view()?.toMs ?? now(), now());
    return { fromMs: Math.max(view()?.fromMs ?? end - rangeMs[range()], now() - RETENTION_MS), toMs: end };
  };
  const observe = createObservability(serviceName, refreshKey, () => `${range()}:${view()?.fromMs ?? ""}:${view()?.toMs ?? ""}`, windowAt, () => false, () => section() === "errors", { enabled: () => section() === "errors" });
  createEffect(() => true, () => {
    const sync = () => setSection(serviceName === "stats" || initialSection() !== "platform" ? initialSection() : "overview");
    window.addEventListener("hashchange", sync);
    return () => window.removeEventListener("hashchange", sync);
  });
  createEffect(() => ({ service: serviceName, range: range(), view: view(), refresh: refreshKey(), active: section() === "overview" || section() === "signals" }), query => {
    if (!query.active) return;
    const selection = `${query.service}:${query.range}:${query.view?.fromMs ?? ""}:${query.view?.toMs ?? ""}`;
    const key = `${selection}:${query.refresh}`;
    if (!revalidateCached && data() !== null && loadedKey === key) { setRefreshing(false); setError(null); return; }
    journey?.cancel();
    const measured = section() === "overview" ? startProjectJourney(query.range, { navigation: !entered }) : undefined;
    if (measured !== undefined) entered = true;
    journey = measured;
    const cached = summaries.get(key);
    if (cached !== undefined) {
      summaries.delete(key); summaries.set(key, cached);
      if (!revalidateCached) measured?.dataReady(cached, true);
      setData(cached); loadedWindow = selection; loadedKey = key;
      setRefreshing(false); setError(null);
      if (!revalidateCached) return () => measured?.cancel();
    }
    const window = windowAt();
    const controller = new AbortController();
    let completed = false;
    if (loadedWindow !== selection) setData(null);
    setError(null);
    setRefreshing(true);
    if (window.fromMs >= window.toMs) { setError("The selected window is outside application telemetry retention."); setRefreshing(false); measured?.fail(); return; }
    void getApplicationSummary(query.service, window.fromMs, window.toMs, controller.signal, measured).then(value => {
      if (controller.signal.aborted) return;
      completed = true; revalidateCached = false;
      measured?.dataReady(value, false);
      setData(value);
      loadedWindow = selection;
      loadedKey = key;
      summaries.delete(key); summaries.set(key, value);
      while (summaries.size > SUMMARY_WINDOW_LIMIT) summaries.delete(summaries.keys().next().value!);
      setRefreshing(false);
    }).catch((failure: unknown) => { if (!controller.signal.aborted) { completed = true; setError(errorMessage(failure)); setRefreshing(false); measured?.fail(); } });
    return () => { if (!completed) revalidateCached = true; controller.abort(); measured?.cancel(); };
  });
  const latest = () => { const value = props.service.latestDeployment; return value?.status === "available" ? value : null; };
  const showSection = (next: Section) => { setSection(next); writeParam("section", next); };
  const events = createMemo(() => deployments.events().map(event => ({ ...event, onSelect: () => { showSection("deploys"); event.onSelect(); } })));
  return <DeploymentEvents value={events}>
    <PageHeader title={props.service.name} titleExtra={<Badge tone={healthTone(props.service.health) === "ok" ? "ok" : healthTone(props.service.health) === "bad" ? "bad" : "neutral"} dot>{healthLabel(props.service)}</Badge>}>
      <div class="project-pills" aria-label="Project health">
        <Show when={latest()}>{value => <button class="project-pill tone-neutral" onClick={() => showSection("deploys")}>{deploymentTitle(value(), value().deployment, "service")} · {age(value().deployment.atMs, now())}</button>}</Show>
      </div>
    </PageHeader>
    <nav class="section-tabs" aria-label="Service sections"><For each={SECTION_LABELS.filter(([item]) => item !== "platform" || serviceName === "stats")}>{([item, label]) => <button type="button" aria-current={section() === item ? "page" : undefined} onClick={() => showSection(item)}>{label}</button>}</For></nav>
      <div class="project-content">
        <Show when={section() === "deploys"}><ServiceDeploySummary service={props.service} deployments={deployments} /></Show>
        <Show when={section() === "errors"}><Loading fallback={<Skeleton rows={4} />}><IssuesWidget observe={observe} /></Loading></Show>
        <Show when={section() === "resources"}><ServiceResourcesSection service={props.service} /></Show>
        <Show when={section() === "platform" && serviceName === "stats"}><Loading fallback={<Skeleton rows={3} />}><Platform windowAt={windowAt} refreshKey={refreshKey} selection={() => `${range()}:${view()?.fromMs ?? ""}:${view()?.toMs ?? ""}`} now={now} /></Loading></Show>
        <Show when={section() === "overview" || section() === "signals"}>
          <Show when={error()}>{message => <Notice tone="warn">{message()}</Notice>}</Show><Show when={data()} fallback={error() === null ? <Skeleton rows={3} /> : <EmptyState title="Telemetry could not be read" detail="Use Refresh to retry." />}>{telemetry => <>
            <Show when={section() === "overview"}><Loading fallback={<Skeleton rows={3} chart />}><ServiceOverview service={serviceName} probed={props.service.healthUrl !== null} data={telemetry()} refreshing={refreshing()} onErrors={() => showSection("errors")} onReady={value => journey?.chartsReady(value)} /></Loading></Show>
            <Show when={section() === "signals"}><ApplicationSignals data={telemetry()} /></Show>
          </>}</Show>
        </Show>
      </div>
    <Show when={observe.modals().length > 0}><Loading fallback={null}><ObserveModal observe={observe} refreshKey={refreshKey()} /></Loading></Show>
  </DeploymentEvents>;
}

function ApplicationSignals(props: { readonly data: ApplicationSummary }): JSX.Element {
  const track = (measure: Parameters<typeof applicationTrack>[1]) => applicationTrack(props.data, measure);
  return <section class="charts" aria-label="Application signals">
    <Widget title="Events" expandable><PanelChart label="Application event counts" series={[{ label: "events", color: "blue", track: track(bucket => bucket.events) }, { label: "failed", color: "critical", track: track(bucket => bucket.failed) }]} format={count} min={0} stepMs={props.data.stepMs} /></Widget>
    <Widget title="Response status" expandable><PanelChart label="HTTP response status" series={([
      ["2xx", "status2xx", "blue"], ["3xx", "status3xx", "aqua"], ["4xx", "status4xx", "violet"], ["5xx", "status5xx", "critical"]
    ] as const).map(([label, key, color]) => ({ label, color, track: track(bucket => bucket.requests === 0 ? null : bucket[key]) }))} format={count} min={0} stepMs={props.data.stepMs} /></Widget>
    <Widget title="Wall time" expandable><PanelChart label="Application event mean wall time" series={[{ label: "mean", color: "blue", track: track(bucket => bucket.durationMsSum / bucket.events) }, { label: "maximum", color: "violet", track: track(bucket => bucket.durationMsMax) }]} format={milliseconds} min={0} stepMs={props.data.stepMs} /></Widget>
    <p class="cell-note">Missing intervals remain gaps. Wall time measures elapsed application work, including waits.</p>
  </section>;
}