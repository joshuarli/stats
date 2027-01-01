import { createEffect, createMemo, createSignal, Errored, For, Loading, refresh, Show } from "solid-js";
import type { JSX } from "@solidjs/web";
import { useParams } from "@solidjs/router";
import type { HostHistories } from "../history";
import { getHost, getHostHistories, getSummary, getSystem, type Host } from "../api";
import { createServiceResources, ServiceResourcesView } from "../components/ServiceResources";
import { lastCell } from "../metrics";
import { bytes, dateTime, errorMessage } from "../format";
import { duration } from "../health";
import { createUpdateEffect } from "../effect";
import { createListQuery, createRefreshRetention, loadQuery, loadServices } from "../queries";
import { windowParams } from "../history-path";
import { statusFor } from "../status";
import { firstWiderRange, useTelemetry, type Range } from "../state";
import { routeWithRange } from "../urlState";
import { OsLogo } from "../components/OsLogo";
import { Badge, EmptyState, PageHeader, Skeleton } from "@laputa-systems/ui-dashboard";
import { ChartFrame } from "../components/TimeChart";
import { ErrorState, Notice, Widget } from "../components/ui";
import { BlockCompletionsWidget, BlockWidget } from "./host/Block";
import { CpuWidget, GpuWidget, LoadWidget, reportsGpu, reportsPressure } from "./host/Compute";
import { DiskWidget } from "./host/Disk";
import { FilesystemsWidget } from "./host/Filesystems";
import { MemoryWidget } from "./host/Memory";
import { buildCells } from "./host/monitors";
import { NetworkWidget } from "./host/Network";
import { PowerWidget, reportsPower } from "./host/Power";
import { PsiWindowBar } from "./host/Psi";
import type { PsiWindow } from "../psi";
import { rebootEvents } from "./host/shared";
import { StatusStrip } from "./host/Status";
import { SystemInfo } from "./host/System";
import "./host/host-page.css";

export function HostPage(): JSX.Element {
  const params = useParams();
  return (
    <Errored fallback={(error, reset) => <ErrorState error={error()} retry={reset} />}>
      <Loading fallback={<HostSkeleton />}>
        <Show when={params.hostId} keyed>
          {id => <HostLoader hostId={id} />}
        </Show>
      </Loading>
    </Errored>
  );
}

function createHostQueries(hostId: string) {
  const { query } = useTelemetry();
  const [refreshError, setRefreshError] = createSignal<string | null>(null);
  const system = createMemo(() => loadQuery(signal => getSystem(hostId, signal)));
  const retention = createRefreshRetention();
  const histories = createMemo<HostHistories>(previous =>
    loadQuery(
      signal => getHostHistories(hostId, query(), signal),
      { key: `${hostId}|${windowParams(query())}`, previous, retention, onError: error => setRefreshError(error === null ? null : errorMessage(error)) }
    )
  );
  return { system, histories, refreshError, setRefreshError };
}

function HostLoader(props: { readonly hostId: string }): JSX.Element {
  const { hosts, range } = useTelemetry();
  const hostId = props.hostId;
  const queries = createHostQueries(hostId);
  const listed = createMemo(() => hosts().find(candidate => candidate.hostId === hostId));
  const isListed = createMemo(() => listed() !== undefined);
  const unlisted = createMemo(() => isListed() ? null : loadQuery(signal => getHost(hostId, signal)));
  const host = createMemo(() => listed() ?? unlisted() ?? undefined);
  return (
    <Show
      when={host()?.hostId}
      keyed
      fallback={
        <EmptyState
          icon="host"
          title="Host not found"
          detail="The host id is not in this installation, or the directory changed."
          action={<a class="btn" href={routeWithRange("#/", range())}>Back to hosts</a>}
        />
      }
    >
      {_id => <HostView host={host()!} queries={queries} />}
    </Show>
  );
}

function HostView(props: { readonly host: Host; readonly queries: ReturnType<typeof createHostQueries> }): JSX.Element {
  const hostId = () => props.host.hostId;
  const { view, range, chooseRange, refreshHosts, hostsError, tick } = useTelemetry();
  const { system, histories, refreshError, setRefreshError } = props.queries;
  const [sampleRange, setSampleRange] = createSignal<Range | null>(null);
  const [psiWindow, setPsiWindow] = createSignal<PsiWindow>("300");
  const summary = () => histories().summary;
  const volume = () => histories().volume;
  const uptimeLabel = () => {
    const ms = volume()?.uptimeMs;
    return ms === undefined ? undefined : `Uptime ${duration(Number(ms))}`;
  };
  const disks = () => histories().disks;
  const nets = () => histories().nets;
  const filesystems = () => histories().filesystems;
  const block = () => histories().block;

  const status = createMemo(() => statusFor(props.host, props.host.lastReceivedAtMs));
  const table = () => summary().table;
  const events = createMemo(() => rebootEvents(table()));
  const reportsBlock = createMemo(() => block().series.some(entry => entry.table.rows > 0));

  const doRefresh = async () => {
    setRefreshError(null);
    try {
      await Promise.all([refreshHosts(), refresh(histories)]);
    } catch (error) {
      setRefreshError(errorMessage(error));
    }
  };
  createUpdateEffect(() => tick(), () => { void doRefresh(); });
  createEffect(
    () => ({ id: hostId(), current: range(), rows: table().rows }),
    probe => {
      if (probe.rows > 0) {
        setSampleRange(null);
        return;
      }
      const controller = new AbortController();
      void firstWiderRange(probe.current, async (candidate, signal) => (await getSummary(probe.id, { range: candidate }, signal)).table.rows > 0, controller.signal).then(
        found => { if (!controller.signal.aborted) setSampleRange(found); },
        () => { if (!controller.signal.aborted) setSampleRange(null); }
      );
      return () => controller.abort();
    }
  );

  const moved = (inField: "netRxBytes" | "diskReadBytes", inLabel: string, outField: "netTxBytes" | "diskWriteBytes", outLabel: string) => {
    const data = volume();
    if (data === undefined) return undefined;
    const size = (value: string | undefined) => bytes(value === undefined ? undefined : Number(value));
    return <span class="cell-note" title={`Since boot: ${size(data.sinceBoot[inField])} ${inLabel}, ${size(data.sinceBoot[outField])} ${outLabel}`}>{size(data.window[inField])} {inLabel}, {size(data.window[outField])} {outLabel}</span>;
  };
  const cells = createMemo(() => buildCells({ summary: summary(), disks: disks(), nets: nets(), filesystems: filesystems() }, view(), psiWindow()));

  return (
    <>
      <PageHeader
        title={props.host.name}
        mark={
          <Errored fallback={null}>
            <Loading fallback={<span class="os-logo-tile" aria-hidden="true" />}>
              <Show when={system()?.system.os}>
                {(os) => <OsLogo os={os()} size={17} tile labelled />}
              </Show>
            </Loading>
          </Errored>
        }
        titleExtra={
          <>
            <Badge tone={status().tone} dot>{status().label}</Badge>
            <Errored fallback={null}>
              <Loading fallback={null}>
                <Show when={uptimeLabel()}>{label => <Badge tone="neutral">{label()}</Badge>}</Show>
              </Loading>
              <Loading fallback={null}>
                <SystemInfo system={system()} memoryBytes={() => lastCell(table().cells("mem.total"))} />
              </Loading>
            </Errored>
          </>
        }
      >
      </PageHeader>
      <Show when={props.host.retired}>
        {retired => <Notice>Retired {dateTime(retired().atMs)}: {retired().reason}. Its history stays here until it expires.</Notice>}
      </Show>
      <Show when={hostsError() === null ? refreshError() : errorMessage(hostsError())}>
        {(message) => <Notice tone="warn">{message()}</Notice>}
      </Show>

      <Errored fallback={(error) => <ErrorState error={error()} compact />}>
        <Loading fallback={<SummarySkeleton />}>
          <Show
            when={table().rows > 0}
            fallback={
              <Widget title="Samples">
                <EmptyState title="No samples were accepted in this range." detail="Gaps are not interpolated and missing values never become zero." icon="activity" action={sampleRange() === null ? undefined : <button class="btn" type="button" onClick={() => chooseRange(sampleRange()!)}>Show {sampleRange()}</button>} />
              </Widget>
            }
          >
            <ChartFrame frame={{ fromMs: summary().fromMs, toMs: summary().toMs }}>
            <StatusStrip cells={cells()} window={view() ?? { fromMs: summary().fromMs, toMs: summary().toMs }} compact />
            <Show when={table().cells("partial").some(value => value === 1)}>
              <Notice tone="warn">Some buckets are partial; gaps are not interpolated.</Notice>
            </Show>
            <Show when={reportsPressure(table())}>
              <PsiWindowBar value={psiWindow()} onChange={setPsiWindow} />
            </Show>
            <section class="charts host host-rows" aria-label="Charts">
              <CpuWidget table={table()} stepMs={summary().stepMs} events={events()} psiWindow={psiWindow()} />
              <Show when={reportsGpu(table())}>
                <GpuWidget table={table()} stepMs={summary().stepMs} events={events()} />
              </Show>
              <LoadWidget table={table()} stepMs={summary().stepMs} events={events()} />
              <MemoryWidget table={table()} stepMs={summary().stepMs} events={events()} psiWindow={psiWindow()} />
              <Show when={reportsPower(table())}>
                <PowerWidget table={table()} stepMs={summary().stepMs} events={events()} />
              </Show>
              <FilesystemsWidget series={filesystems().series} stepMs={filesystems().stepMs} events={events()} />
              <NetworkWidget meta={moved("netRxBytes", "in", "netTxBytes", "out")} series={nets().series} stepMs={nets().stepMs} events={events()} />
              <DiskWidget meta={moved("diskReadBytes", "read", "diskWriteBytes", "written")} series={disks().series} stepMs={disks().stepMs} summary={table()} summaryStepMs={summary().stepMs} events={events()} psiWindow={psiWindow()} />
              <Show when={reportsBlock()}>
                <BlockWidget series={block().series} stepMs={block().stepMs} events={events()} />
                <BlockCompletionsWidget series={block().series} stepMs={block().stepMs} events={events()} />
              </Show>
            </section>
            <HostGuests hostId={hostId()} />
            <HostServices hostId={hostId()} hostName={props.host.name} />
            <Show when={!reportsGpu(table()) || !reportsPressure(table()) || !reportsBlock()}>
              <p class="host-foot"><Show when={!reportsGpu(table())}><span id="gpu">GPU utilization is not reported by this host.</span></Show><Show when={!reportsPressure(table())}><span id="pressure">Pressure stalls are not reported by this host's kernel.</span></Show><Show when={!reportsBlock()}><span>Block latency is not reported: this agent runs without the optional eBPF probe.</span></Show></p>
            </Show>
            </ChartFrame>
          </Show>
        </Loading>
      </Errored>
    </>
  );
}

function HostGuests(props: { readonly hostId: string }): JSX.Element {
  const { hosts, range } = useTelemetry();
  const guests = () => hosts().filter(host => host.guestOf === props.hostId);
  return (
    <Show when={guests().length > 0}>
      <Widget title="Guests"><div class="strip-absent-links"><For each={guests()}>{guest => <a class="link" href={routeWithRange(`#/host/${guest.hostId}`, range())}>{guest.name}</a>}</For></div></Widget>
    </Show>
  );
}

function HostServices(props: { readonly hostId: string; readonly hostName: string }): JSX.Element {
  const { range } = useTelemetry();
  const resources = createServiceResources(() => [props.hostId]);
  const { data: registered } = createListQuery(loadServices);
  const names = createMemo(() => new Set(registered().map(service => service.name)));
  return (
    <Show when={(resources.results()?.[0]?.services.length ?? 0) > 0}>
      <Errored fallback={null}><Loading fallback={null}>
        <ServiceResourcesView results={resources.results()} error={resources.error()} hostName={() => props.hostName} serviceHref={name => names().has(name) ? routeWithRange(`#/service/${name}`, range()) : null} empty={null} />
      </Loading></Errored>
    </Show>
  );
}

function HostSkeleton(): JSX.Element {
  return (
    <>
      <div class="page-skeleton">
        <Skeleton rows={2} />
      </div>
      <SummarySkeleton />
    </>
  );
}

function SummarySkeleton(): JSX.Element {
  return (
    <>
      <section class="status-strip" aria-hidden="true">
        <For each={[0, 1, 2, 3, 4, 5, 6, 7]}>{() => <div class="strip-cell"><Skeleton rows={2} /></div>}</For>
      </section>
      <section class="chart-grid" aria-hidden="true">
        <Widget title="CPU"><Skeleton rows={2} chart /></Widget>
        <Widget title="Load"><Skeleton rows={2} chart /></Widget>
        <Widget title="Memory"><Skeleton rows={2} chart /></Widget>
        <Widget title="Pressure"><Skeleton rows={2} chart /></Widget>
      </section>
    </>
  );
}
