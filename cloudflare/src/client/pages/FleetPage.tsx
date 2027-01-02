import { createEffect, createMemo, createRoot, createSignal, Errored, For, isPending, latest, Loading, onCleanup, refresh, Show } from "solid-js";
import type { JSX } from "@solidjs/web";
import { age, errorMessage } from "../format";
import { createRefreshRetention, loadFleetMetrics, loadFleetRows, type FleetMetrics, type FleetRow, type FleetRowCache } from "../queries";
import { statusFor, type HostStatus } from "../status";
import { useTelemetry } from "../state";
import type { Host } from "../api";
import { EmptyState, Icon, Pagination, Skeleton } from "@laputa-systems/ui-dashboard";
import { ErrorState, Notice, Widget } from "../components/ui";
import { createUpdateEffect } from "../effect";
import { compareSortValues, createSort, PairedSortHeader, SortHeader, type Sort } from "../components/sort";
import { hostStatusFilters as statusLabels, restoreListFocus, type HostSortKey as SortKey, type HostStatusFilter as StatusLabel } from "../list-state";
import { routeWithRange } from "../urlState";
import { FleetStrip } from "./fleet/FleetStrip";
import { HostRow } from "./fleet/HostRow";
import { fleetScale, headline, machine, type Scale } from "./fleet/machine";
import "../styles/trend-table.css";
import "./fleet/fleet.css";

interface HostCounts {
  readonly online: number;
  readonly stale: number;
  readonly offline: number;
  readonly unknown: number;
  readonly noSamples: number;
  readonly revoked: number;
}

const PAGE_SIZE = 10;
const METRIC_KEYS: ReadonlySet<SortKey> = new Set<SortKey>(["cpu", "load", "gpu", "memory", "diskSpace", "diskIO", "network"]);

function isStatusLabel(label: string): label is StatusLabel {
  return (statusLabels as readonly string[]).includes(label);
}

function hostStatus(host: Host): HostStatus {
  return statusFor(host, host.lastReceivedAtMs);
}

function compareHosts(sort: Sort<SortKey>, metricRows: ReadonlyMap<string, FleetMetrics>): (left: Host, right: Host) => number {
  return (left, right) => {
    const byName = left.name.localeCompare(right.name);
    if (sort.key === "size") return byName;
    if (sort.key === "name") return byName * sort.direction;
    const value = (host: Host) => { const row = metricRows.get(host.hostId); return row === undefined ? undefined : headline(machine(row), sort.key); };
    const leftValue = value(left), rightValue = value(right);
    if (leftValue === undefined || rightValue === undefined) return leftValue === rightValue ? byName : leftValue === undefined ? 1 : -1;
    return compareSortValues(leftValue, rightValue) * sort.direction || byName;
  };
}

/** The hosts a filter leaves, split by where the page shows them. A guest is listed under its host while that host is in the table. */
function placeHosts(matching: readonly Host[]) {
  const online = matching.filter(host => hostStatus(host).label === "online");
  const listed = new Set(online.map(host => host.hostId));
  const rows: Host[] = [];
  const guests = new Map<string, Host[]>();
  for (const host of online) {
    if (host.guestOf === undefined || !listed.has(host.guestOf)) rows.push(host);
    else guests.set(host.guestOf, [...guests.get(host.guestOf) ?? [], host]);
  }
  return { rows, guests, away: matching.filter(host => !listed.has(host.hostId)) };
}

export function FleetPage(): JSX.Element {
  const { query, hosts, hostsError, now, refreshHosts, tick, manualTick, lists } = useTelemetry();
  const [search, setSearch] = createSignal(lists.fleet.search);
  const [selected, setSelected] = createSignal(lists.fleet.selected);
  const { sort, sortBy } = createSort(lists.fleet.sort);
  const [page, setPage] = createSignal(lists.fleet.page);
  let returnHost = lists.fleet.returnHost;
  lists.fleet.returnHost = null;
  onCleanup(() => {
    lists.fleet.search = search();
    lists.fleet.selected = selected();
    lists.fleet.sort = sort();
    lists.fleet.page = currentPage();
  });
  const onHostMount = (id: string, link: HTMLAnchorElement) => {
    if (returnHost !== id) return;
    returnHost = null;
    restoreListFocus(link);
  };
  const [rowsError, setRowsError] = createSignal<string | null>(null);
  const [rowsEpoch, setRowsEpoch] = createSignal(0);
  const rowCache: FleetRowCache = {
    systems: new Map(),
    histories: new Map(),
    requests: new Map()
  };

  const matching = createMemo(() => {
    const text = search().trim().toLowerCase();
    const chosen = selected();
    return hosts().filter(host => {
      const label = hostStatus(host).label;
      const matchesStatus = chosen.size === 0 || (isStatusLabel(label) && chosen.has(label));
      return matchesStatus && (text.length === 0 || host.name.toLowerCase().includes(text) || host.hostId.includes(text));
    });
  });

  const placed = createMemo(() => placeHosts(matching()));

  const rowsRetention = createRefreshRetention();
  const metricRetention = createRefreshRetention();
  const [metricRows, setMetricRows] = createSignal<readonly FleetMetrics[]>([]);
  const [sortPending, setSortPending] = createSignal(false);
  const [sortError, setSortError] = createSignal<string | null>(null);
  createEffect(
    () => ({ key: sort().key, hosts: placed().rows, query: query(), epoch: rowsEpoch() }),
    ({ key, hosts, query: queryKey }) => {
      if (!METRIC_KEYS.has(key)) {
        setMetricRows([]);
        setSortPending(false);
        setSortError(null);
        return;
      }
      return createRoot(dispose => {
        let active = true;
        setSortPending(true);
        setSortError(null);
        void loadFleetMetrics(hosts, queryKey, { previous: metricRows(), retention: metricRetention, onError: error => {
          if (!active) return;
          setSortError(error === null ? null : errorMessage(error));
          if (error !== null) dispose();
        } }, rowCache)
          .then(rows => { if (active) setMetricRows(rows); })
          .catch(error => {
            if (!active) return;
            setSortError(errorMessage(error));
            dispose();
          })
          .finally(() => { if (active) setSortPending(false); });
        return () => { active = false; dispose(); };
      });
    }
  );

  const sorted = createMemo(() => {
    const rowsByKey = new Map<string, FleetMetrics>();
    if (METRIC_KEYS.has(sort().key)) for (const row of metricRows()) rowsByKey.set(row.host.hostId, row);
    return [...placed().rows].sort(compareHosts(sort(), rowsByKey));
  });

  const pages = createMemo(() => Math.max(1, Math.ceil(sorted().length / PAGE_SIZE)));
  const currentPage = createMemo(() => Math.min(page(), pages()));
  const pageHosts = createMemo(() => sorted().slice((currentPage() - 1) * PAGE_SIZE, currentPage() * PAGE_SIZE));
  const rows = createMemo<readonly FleetRow[]>(previous =>
    loadFleetRows(
      pageHosts(),
      query(),
      { previous, retention: rowsRetention, onError: error => setRowsError(error === null ? null : errorMessage(error)) },
      rowCache
    )
  );

  let lastManualTick = manualTick();
  const doRefresh = async (includeSystem: boolean) => {
    setRowsError(null);
    rowCache.histories.clear();
    rowCache.requests.clear();
    if (includeSystem) rowCache.systems.clear();
    setRowsEpoch(value => value + 1);
    const [listed, refreshed] = await Promise.allSettled([refreshHosts(), refresh(rows)]);
    if (listed.status === "rejected") setRowsError(errorMessage(listed.reason));
    if (refreshed.status === "rejected") setRowsError(errorMessage(refreshed.reason));
  };
  createUpdateEffect(() => tick(), () => {
    const manual = manualTick();
    const includeSystem = manual !== lastManualTick;
    lastManualTick = manual;
    void doRefresh(includeSystem);
  });

  const counts = createMemo(() => {
    const all = hosts();
    const byLabel = (label: StatusLabel) => all.filter(host => hostStatus(host).label === label).length;
    return { all: all.length, online: byLabel("online"), stale: byLabel("stale"), offline: byLabel("offline"), unknown: byLabel("unknown"), noSamples: byLabel("no samples"), revoked: byLabel("revoked") };
  });

  const refreshErrors = () => [...new Set([hostsError() === null ? null : errorMessage(hostsError()), rowsError()].filter((message): message is string => message !== null))];

  const toggle = (label: StatusLabel) => {
    setSelected(current => {
      const next = new Set(current);
      if (next.has(label)) next.delete(label);
      else next.add(label);
      return next;
    });
    setPage(1);
  };

  return (
    <>
      <Show when={refreshErrors().length > 0}>
        <Notice tone="warn">{refreshErrors().join(" ")}</Notice>
      </Show>
      <Errored fallback={(error, reset) => <ErrorState error={error()} retry={reset} />}>
        <Loading fallback={<FleetSkeleton />}>
          <FleetDashboard
            rows={latest(rows)}
            guests={placed().guests}
            away={placed().away}
            cache={rowCache}
            epoch={rowsEpoch()}
            onRowsError={setRowsError}
            total={sorted().length}
            allTotal={counts().all}
            counts={counts()}
            selected={selected()}
            toggle={toggle}
            search={latest(search)}
            setSearch={value => { setSearch(value); setPage(1); }}
            clearFilters={() => { setSearch(""); setSelected(new Set<StatusLabel>()); setPage(1); }}
            sort={sort()}
            sortBy={sortBy}
            page={Math.min(latest(page), pages())}
            pages={pages()}
            setPage={setPage}
            now={now()}
            pending={isPending(rows)}
            sortPending={sortPending()}
            sortError={sortError()}
            onHostNavigate={id => { lists.fleet.returnHost = id; }}
            onHostMount={onHostMount}
          />
        </Loading>
      </Errored>
    </>
  );
}

function StatusChips(props: {
  readonly counts: HostCounts;
  readonly selected: ReadonlySet<StatusLabel>;
  readonly toggle: (label: StatusLabel) => void;
}): JSX.Element {
  const entries = () => [
    { label: "online" as const, count: props.counts.online, tone: "ok" },
    { label: "stale" as const, count: props.counts.stale, tone: "warn" },
    { label: "offline" as const, count: props.counts.offline, tone: "bad" },
    { label: "unknown" as const, count: props.counts.unknown, tone: "warn" },
    { label: "no samples" as const, count: props.counts.noSamples, tone: "neutral" },
    { label: "revoked" as const, count: props.counts.revoked, tone: "bad" }
  ].filter(entry => entry.count > 0 || entry.label === "online" || entry.label === "revoked" || props.selected.has(entry.label));
  return (
    <div class="chips" role="group" aria-label="Filter by status">
      <For each={entries()}>
        {(entry) => (
          <button class="chip" type="button" aria-pressed={props.selected.has(entry.label) ? "true" : "false"} onClick={() => props.toggle(entry.label)}>
            <span class={`status-dot tone-${entry.tone}`} aria-hidden="true" />
            {entry.label}
            <span class="chip-count">{entry.count}</span>
          </button>
        )}
      </For>
    </div>
  );
}

function FleetDashboard(props: {
  readonly rows: readonly FleetRow[];
  readonly guests: ReadonlyMap<string, readonly Host[]>;
  readonly away: readonly Host[];
  readonly cache: FleetRowCache;
  readonly epoch: number;
  readonly onRowsError: (message: string | null) => void;
  readonly total: number;
  readonly allTotal: number;
  readonly counts: HostCounts;
  readonly selected: ReadonlySet<StatusLabel>;
  readonly toggle: (label: StatusLabel) => void;
  readonly search: string;
  readonly setSearch: (value: string) => void;
  readonly clearFilters: () => void;
  readonly sort: Sort<SortKey>;
  readonly sortBy: (key: SortKey) => void;
  readonly page: number;
  readonly pages: number;
  readonly setPage: (value: number) => void;
  readonly now: number;
  readonly pending: boolean;
  readonly sortPending: boolean;
  readonly sortError: string | null;
  readonly onHostNavigate: (id: string) => void;
  readonly onHostMount: (id: string, link: HTMLAnchorElement) => void;
}): JSX.Element {
  const from = () => props.total === 0 ? 0 : (props.page - 1) * PAGE_SIZE + 1;
  const to = () => Math.min(props.total, props.page * PAGE_SIZE);
  const [open, setOpen] = createSignal<ReadonlySet<string>>(new Set<string>());
  const toggleGuests = (id: string) => setOpen(current => { const next = new Set(current); if (!next.delete(id)) next.add(id); return next; });
  const entries = createMemo(() => {
    const all = props.rows.map(row => ({ row, machine: machine(row) }));
    return props.sort.key === "size" ? all.sort((left, right) => (right.machine.cores ?? 0) - (left.machine.cores ?? 0) || left.machine.name.localeCompare(right.machine.name)) : all;
  });
  const machines = createMemo(() => entries().map(entry => entry.machine));
  const scale = createMemo(() => fleetScale(machines()));
  const filtered = () => props.search.trim().length > 0 || props.selected.size > 0;
  return (
    <>
      <Show when={props.pages === 1 && !filtered() && machines().length > 0}><FleetStrip machines={machines()} /></Show>
      <Widget
        title="Hosts"
        meta={<span class="cell-note">Every column shares one scale. Shading is each host's capacity.</span>}
        class={props.pending ? "widget-pending" : undefined}
        bodyClass="flush"
      >
        <Show when={props.allTotal > PAGE_SIZE || filtered()}>
          <div class="table-toolbar">
            <StatusChips counts={props.counts} selected={props.selected} toggle={props.toggle} />
            <label class="search">
              <span class="ui-sr-only">Search hosts</span>
              <span class="search-icon"><Icon name="search" size={13} /></span>
              <input type="search" placeholder="Filter hosts" value={props.search} onInput={event => props.setSearch(event.currentTarget.value)} />
            </label>
          </div>
        </Show>
        <Show when={props.sortPending}><p class="panel-label fleet-sort-status" role="status">Loading all matching hosts for sorting…</p></Show>
        <Show when={props.sortError}>{message => <div role="alert"><Notice tone="warn">Could not sort all matching hosts: {message()}</Notice></div>}</Show>
        <Show
          when={props.rows.length > 0}
          fallback={props.away.length > 0 ? null :
            <EmptyState
              title={props.allTotal === 0 ? "No telemetry hosts are provisioned." : "No hosts match this view."}
              detail={props.allTotal === 0 ? "Provision a host through the admin API to start collecting counters." : "Clear the search or choose another status filter."}
              icon="host"
              action={props.allTotal === 0 ? undefined : <button class="btn" type="button" onClick={props.clearFilters}>Clear filters</button>}
            />
          }
        >
          <div class="table-scroll trend-table fleet-trends" role="region" aria-label="Fleet hosts table">
            <table class="data-table" aria-label="Fleet hosts" aria-busy={props.sortPending ? "true" : "false"}>
              <thead>
                <tr>
                  <SortHeader label="Host" sortKey="name" sort={props.sort} onSort={props.sortBy} />
                  <PairedSortHeader measures={[{ label: "CPU", sortKey: "cpu" }, { label: "Load", sortKey: "load" }]} sort={props.sort} onSort={props.sortBy} />
                  <SortHeader label="GPU" sortKey="gpu" sort={props.sort} onSort={props.sortBy} />
                  <SortHeader label="Memory" sortKey="memory" sort={props.sort} onSort={props.sortBy} />
                  <SortHeader label="Disk read / write" sortKey="diskIO" sort={props.sort} onSort={props.sortBy} />
                  <SortHeader label="Network in / out" sortKey="network" sort={props.sort} onSort={props.sortBy} />
                  <SortHeader label="Disk space" sortKey="diskSpace" sort={props.sort} onSort={props.sortBy} />
                </tr>
              </thead>
              <tbody>
                <For each={entries()} keyed={entry => entry.machine.id}>{entry => {
                  const guests = () => props.guests.get(entry().machine.id) ?? [];
                  const expanded = () => guests().length > 0 && open().has(entry().machine.id);
                  return <>
                    <HostRow row={entry().row} machine={entry().machine} scale={scale()} guests={guests().length} open={expanded()} onToggle={() => toggleGuests(entry().machine.id)} onNavigate={props.onHostNavigate} onMount={props.onHostMount} />
                    <Show when={expanded()}><GuestRows hosts={guests()} scale={scale()} cache={props.cache} epoch={props.epoch} onError={props.onRowsError} onNavigate={props.onHostNavigate} onMount={props.onHostMount} /></Show>
                  </>;
                }}</For>
              </tbody>
            </table>
          </div>
          <Show when={props.pages > 1}><Pagination page={props.page} pages={props.pages} from={from()} to={to()} total={props.total} onChange={props.setPage} /></Show>
        </Show>
        <AwayHosts hosts={props.away} now={props.now} onNavigate={props.onHostNavigate} onMount={props.onHostMount} />
      </Widget>
    </>
  );
}

function GuestRows(props: { readonly hosts: readonly Host[]; readonly scale: Scale; readonly cache: FleetRowCache; readonly epoch: number; readonly onError: (message: string | null) => void; readonly onNavigate: (id: string) => void; readonly onMount: (id: string, link: HTMLAnchorElement) => void }): JSX.Element {
  const { query } = useTelemetry();
  const retention = createRefreshRetention();
  const rows = createMemo<readonly FleetRow[]>(previous => loadFleetRows(props.hosts, query(), { previous, retention, onError: error => { if (error !== null) props.onError(errorMessage(error)); } }, props.cache));
  createUpdateEffect(() => props.epoch, () => { void refresh(rows); });
  return (
    <Errored fallback={error => <tr><td colspan="7"><span class="trend-none">Guests could not be loaded: {errorMessage(error())}</span></td></tr>}>
      <Loading fallback={<tr><td colspan="7"><Skeleton rows={props.hosts.length} /></td></tr>}>
        <For each={latest(rows)} keyed={row => row.host.hostId}>{row => <HostRow row={row()} machine={machine(row())} scale={props.scale} guest onNavigate={props.onNavigate} onMount={props.onMount} />}</For>
      </Loading>
    </Errored>
  );
}

function AwayHosts(props: { readonly hosts: readonly Host[]; readonly now: number; readonly onNavigate: (id: string) => void; readonly onMount: (id: string, link: HTMLAnchorElement) => void }): JSX.Element {
  const { range } = useTelemetry();
  const sorted = () => [...props.hosts].sort((left, right) => left.name.localeCompare(right.name));
  return (
    <Show when={props.hosts.length > 0}>
      <div class="fleet-away" role="group" aria-label="Hosts not reporting">
        Not reporting
        <For each={sorted()} keyed={host => host.hostId}>{host => {
          const status = () => hostStatus(host());
          return <a ref={element => props.onMount(host().hostId, element)} href={routeWithRange(`#/host/${host().hostId}`, range())} onClick={() => props.onNavigate(host().hostId)}><span class={`status-dot tone-${status().tone}`} aria-hidden="true" />{host().name} <span class="cell-note">{status().label}{host().lastReceivedAtMs === null ? "" : `, ${age(host().lastReceivedAtMs, props.now)}`}</span></a>;
        }}</For>
      </div>
    </Show>
  );
}

function FleetSkeleton(): JSX.Element {
  return (
    <>
      <Widget title="Hosts">
        <Skeleton rows={7} />
      </Widget>
    </>
  );
}
