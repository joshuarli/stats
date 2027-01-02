import { decodeApplicationBuckets, decodeExternalOperations, decodeWorkloads } from "../../observe/client/decode.ts";
import { SERVICE_NAME } from "../../protocol.ts";
import type { ApplicationBuckets } from "../../observe/client/decode.ts";
import type { ExternalOperationTotals } from "../../observe/core/store.ts";
import { FINITE_COMPLETENESS, RETENTION_MS } from "../../observe/core/limits.ts";
import { MINUTE_MS } from "../../limits.ts";
import type { FrameCoverageSummary } from "../../observe/ingest/frames.ts";
import type { CommandResult, Unknowable, ValueKind, Warning, Window } from "../envelope.ts";
import { transportError, usageError } from "../exit.ts";
import { defineCommand, type CommandContext } from "../registry.ts";
import { cannotKnowText, TEXT_ROWS, table, timeText } from "../text.ts";
import { readHostsById, type ListedHost } from "./hosts.ts";
import type { WorkloadMeasures, WorkloadRead } from "../../observe/application/workloads.ts";
import { HOST_ID, type ServiceLifecycle } from "../../core/installation/services.ts";
import { decodeService } from "../../deployments/service-decode.ts";
import { ANY_BACKEND, OPERATION, OUTCOME, RELEASE, WORKLOAD_BACKENDS, WORKLOAD_GROUPINGS, type WorkloadGrouping } from "../../observe/ingest/model.ts";

const WINDOWS: Readonly<Record<string, number>> = { "1h": 3_600_000, "6h": 21_600_000, "24h": 86_400_000, "7d": 604_800_000 };


function trailingWindow(context: CommandContext): Window & { readonly span: string } {
  const span = context.option("window") ?? "24h";
  const length = WINDOWS[span];
  if (length === undefined) throw usageError("--window must be 1h, 6h, 24h, or 7d");
  const toMs = context.now();
  return { fromMs: toMs - length, toMs, span };
}

const EXACT_TIME = /^(?:[0-9]{1,15}|[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}(?::[0-9]{2}(?:\.[0-9]{1,3})?)?Z)$/u;

function exactTime(value: string, flag: string): number {
  const atMs = EXACT_TIME.test(value) ? (/^[0-9]+$/u.test(value) ? Number(value) : isoTime(value)) : Number.NaN;
  if (!Number.isSafeInteger(atMs)) throw usageError(`--${flag} must be epoch milliseconds or an ISO 8601 UTC time ending in Z`);
  return atMs;
}

function isoTime(value: string): number {
  const parts = /^(.{16})(?::([0-9]{2})(?:\.([0-9]{1,3}))?)?Z$/u.exec(value);
  const atMs = Date.parse(value);
  const canonical = `${parts?.[1]}:${parts?.[2] ?? "00"}.${(parts?.[3] ?? "").padEnd(3, "0")}Z`;
  return Number.isNaN(atMs) || new Date(atMs).toISOString() !== canonical ? Number.NaN : atMs;
}

/**
 * An exact window inside observe retention, or the trailing window when neither bound is given.
 * An exact window is narrowed to whole minutes (--from rounds up, --to rounds down), so the operation totals and
 * the buckets cover the same minutes; the payload reports the narrowed window.
 */
function applicationWindow(context: CommandContext): Window & { readonly span: string | null } {
  const from = context.option("from");
  const to = context.option("to");
  if (from === undefined || to === undefined) return trailingWindow(context);
  const fromMs = exactTime(from, "from");
  const toMs = exactTime(to, "to");
  const nowMs = context.now();
  if (fromMs >= toMs) throw usageError("--from must be before --to");
  if (toMs > nowMs) throw usageError(`--to is in the future; events with a future time are rejected at ingest (now is ${new Date(nowMs).toISOString()})`);
  const earliestMs = nowMs - RETENTION_MS;
  if (fromMs < earliestMs) throw usageError(`--from is beyond the 7-day observe retention; the earliest start is ${new Date(earliestMs).toISOString()}`);
  const wholeFromMs = Math.ceil(fromMs / MINUTE_MS) * MINUTE_MS;
  const wholeToMs = Math.floor(toMs / MINUTE_MS) * MINUTE_MS;
  if (wholeFromMs >= wholeToMs) throw usageError("--from and --to must span at least one whole minute");
  return { fromMs: wholeFromMs, toMs: wholeToMs, span: null };
}

export async function read<T>(context: CommandContext, service: string, path: string, decode: (value: unknown) => T): Promise<T> {
  const fetched = await context.http.getJson(`/api/observe/${service}${path}`, decode);
  if (fetched.kind !== "ok") throw transportError("contract", `${path} answered not-modified to an unconditional request`);
  return fetched.value;
}

function ms(value: number): string {
  return value >= 1000 ? `${(value / 1000).toFixed(2)} s` : `${value} ms`;
}

function omitted(total: number): string[] {
  return total > TEXT_ROWS ? [`${total - TEXT_ROWS} more rows omitted; use --json`] : [];
}

function renderFrameApplication(lines: string[], frames: FrameCoverageSummary): string[] {
  const span = frames.firstAtMs === null || frames.lastToMs === null ? "no frame time span" : `${timeText(frames.firstAtMs)}..${timeText(frames.lastToMs)}`;
  const rendered = [...lines, `interval frames: ${frames.status} (${frames.frames} frames from ${frames.lifetimes} lifetimes; ${span})`];
  if (frames.gaps.length > 0) {
    rendered.push("frame coverage gaps:");
    for (const gap of frames.gaps.slice(0, 20)) rendered.push(`- ${gap}`);
    if (frames.gaps.length > 20) rendered.push(`${frames.gaps.length - 20} more gaps; use --json`);
  }
  if (frames.totals !== null) rendered.push(`frame total: ${frames.totals.operations} operations, ${frames.totals.failures} failed (${frames.totals.successes} successful)`);
  if (frames.status === "sampled-unframed") return [...rendered, "frame-derived metrics are insufficient data: sampledOut events have no frames covering this window"];
  if (frames.status === "overflow") {
    const overflow = frames.overflow === null ? "" : ` (${frames.overflow.series} series, ${frames.overflow.count} operations, ${frames.overflow.failed} failed overflowed)`;
    return [...rendered, `per-operation metrics withheld because frames overflowed${overflow}; the exact total is kept above`];
  }
  if (frames.operations.length === 0) {
    return [...rendered, frames.complete ? "no operations were recorded in the covered frames" : "no operations were observed in the available frames; coverage is incomplete, so this is not a zero total for the window"];
  }
  rendered.push(...table([
    [frames.complete ? "operation" : "operation (observed)", "events", "failed", "failed %", "mean", "max", "last"],
    ...frames.operations.slice(0, TEXT_ROWS).map(row => [
      row.operation, String(row.events), String(row.failed), row.events === 0 ? "-" : `${((row.failed / row.events) * 100).toFixed(1)}%`,
      ms(Math.round(row.durationMsSum / Math.max(1, row.events))), ms(Math.round(row.durationMsMax)), timeText(row.lastAtMs)
    ])
  ]), ...omitted(frames.operations.length));
  if (!frames.complete) rendered.push("frame coverage is incomplete; these are observed frame counts only and do not prove the full window");
  return rendered;
}

export interface ApplicationPayload {
  /** The trailing window's name, or null for an exact --from/--to window. */
  readonly span: string | null;
  readonly fromMs: number;
  readonly toMs: number;
  readonly source: "application";
  /** Non-empty buckets of the window (at most 120, so wider windows get wider buckets); empty ones are not listed. */
  readonly buckets: ApplicationBuckets;
  readonly operations: readonly ExternalOperationTotals[];
  readonly frames?: FrameCoverageSummary;
}

interface WorkloadHost {
  /** The service lists this host. Only then is the producer's claim joined with a registration. */
  readonly listed: boolean;
  readonly name: string | null;
  readonly state: ListedHost["state"] | "unknown";
  readonly profile: string | null;
}

interface ReleaseComparison {
  readonly current: string | null;
  readonly previous: string | null;
  readonly basis: string;
}

type WorkloadGroup = WorkloadRead["groups"][number] & { readonly okShare: number; readonly host?: WorkloadHost | null };

export interface WorkloadsPayload extends Omit<WorkloadRead, "totals" | "groups"> {
  readonly span: string | null;
  readonly source: "application";
  readonly population: string;
  /** Work that ended but did not arrive. Always null: Stats cannot count it, and it is in no figure here. */
  readonly undelivered: null;
  readonly lifecycle: ServiceLifecycle;
  readonly filter: Readonly<Record<string, string>>;
  readonly totals: (WorkloadMeasures & { readonly okShare: number }) | null;
  readonly groups: readonly WorkloadGroup[];
  readonly truncated: boolean;
  /** Hosts the service lists that sent no matching event, which does not prove that nothing ran there. Present with --by host when every group is listed. */
  readonly hostsWithoutEvents?: readonly (Omit<WorkloadHost, "listed"> & { readonly hostId: string })[];
  /** Present with --by release. */
  readonly releaseComparison?: ReleaseComparison;
  readonly values: Readonly<Record<string, ValueKind>>;
  readonly cannotKnow: readonly Unknowable[];
}

const WORKLOAD_FILTERS = {
  host: [HOST_ID, "a host id, h_ and 32 hex digits; see `statsctl hosts`"],
  release: [RELEASE, "a release as the service reports it"],
  backend: [new RegExp(`^(?:${[...WORKLOAD_BACKENDS, ANY_BACKEND].join("|")})$`, "u"), `${WORKLOAD_BACKENDS.join(", ")} or ${ANY_BACKEND}`],
  operation: [OPERATION, "an exact operation name"],
  outcome: [OUTCOME, "an outcome such as ok, failed, cancelled, timed_out or lost"]
} as const satisfies Readonly<Record<string, readonly [RegExp, string]>>;
const WORKLOAD_FILTER_NAMES = Object.keys(WORKLOAD_FILTERS) as (keyof typeof WORKLOAD_FILTERS)[];

const RECEIVED_ONLY = "only finished operations that Stats received, by the time each reports; undelivered work is not included, so more may have run";

const WORKLOAD_LIMITS: readonly Unknowable[] = [
  { question: "CPU, memory or I/O per workload, and so work per CPU-second or which backend is more efficient", because: "no job is accounted for on its own; compare finished jobs, durations and success, and read the machines' use with `statsctl hosts --window`, which is correlated with the machine and never the workload's own" },
  { question: "whether the work was useful or the workloads equivalent", because: "an event says that something finished, how, and after how long, not what it was" }
];

function registration(host: ListedHost | undefined): Omit<WorkloadHost, "listed"> {
  return { name: host?.name ?? null, state: host?.state ?? "unknown", profile: host?.profile.name ?? null };
}

function compareReleases({ groups }: WorkloadRead): ReleaseComparison {
  const [current, previous] = groups;
  if (current === undefined) return { current: null, previous: null, basis: "no release sent a matching event in this window" };
  const basis = "inferred from the time of each release's newest event; descriptive, because the releases may have run different work";
  return { current: current.key, previous: previous?.key ?? null, basis: previous === undefined ? "a comparison cannot be made, because only one release sent a matching event in this window, and events are kept for 7 days" : basis };
}

async function readWorkloads(context: CommandContext, service: string, by: WorkloadGrouping, span: Window & { readonly span: string | null }): Promise<CommandResult<WorkloadsPayload>> {
  const filter: Record<string, string> = {};
  for (const name of WORKLOAD_FILTER_NAMES) {
    const value = context.option(name);
    if (value === undefined) continue;
    const [pattern, expected] = WORKLOAD_FILTERS[name];
    if (!pattern.test(value)) throw usageError(`--${name} must be ${expected}`);
    filter[name] = value;
  }
  const query = new URLSearchParams({ from: String(span.fromMs), to: String(span.toMs), by, ...filter });
  const [workloads, registered] = await Promise.all([
    read(context, service, `/external/workloads?${query}`, value => decodeWorkloads(value, by)),
    context.http.getJson(`/api/v1/services/${service}`, decodeService)
  ]);
  if (registered.kind !== "ok") throw transportError("contract", "the service answered not-modified to an unconditional request");
  const { hostIds, lifecycle = "continuous" } = registered.value;
  const hosts = by === "host" ? await readHostsById(context, hostIds) : new Map<string, ListedHost>();
  const { groups, totals, ...rest } = workloads;
  const truncated = workloads.groupCount > groups.length;
  const narrowed = workloads.fromMs > workloads.requestedFromMs;
  const joined = (measures: WorkloadRead["groups"][number]): WorkloadGroup => ({
    ...measures, okShare: measures.ok / measures.events,
    ...(by === "host" ? { host: measures.key === null ? null : { listed: hostIds.includes(measures.key), ...registration(hostIds.includes(measures.key) ? hosts.get(measures.key) : undefined) } } : {})
  });
  const silent = hostIds.filter(hostId => (filter["host"] === undefined || filter["host"] === hostId) && !groups.some(group => group.key === hostId));
  const unlisted = by === "host" ? groups.filter(group => group.key !== null && !hostIds.includes(group.key)).length : 0;
  const warnings: Warning[] = [
    ...(narrowed ? [{ code: "window_narrowed", message: `events before ${timeText(workloads.fromMs)} are no longer complete, so the counts start there and not at ${timeText(workloads.requestedFromMs)}` }] : []),
    ...(truncated ? [{ code: "groups_truncated", message: `${groups.length} of ${workloads.groupCount} groups are listed; totals cover all of them` }] : []),
    ...(workloads.sampled ? [{ code: "sampled_events", message: "a producer sent only part of its events in this window, so every count is a lower bound; read the exact counts without --by" }] : []),
    ...(unlisted > 0 ? [{ code: "unlisted_host", message: `${unlisted} host ids are not among the service's hosts, so they are not joined with a registration` }] : [])
  ];
  return {
    project: service, windows: [{ fromMs: workloads.fromMs, toMs: workloads.toMs }], identities: { versionIds: workloads.releases.map(({ release }) => release) },
    units: { events: "finished operations that Stats received", "*Ms": "milliseconds", okShare: "ok events divided by received events" },
    coverage: { events: workloads.sampled ? "sampled" : narrowed ? "narrowed" : "every stored event", delivery: "not proven" },
    ...(warnings.length === 0 ? {} : { warnings }),
    payload: {
      span: span.span, source: "application", population: RECEIVED_ONLY, undelivered: null, lifecycle, filter, ...rest,
      totals: totals === null ? null : { ...totals, okShare: totals.ok / totals.events }, groups: groups.map(joined), truncated,
      ...(by === "host" && !truncated ? { hostsWithoutEvents: silent.map(hostId => ({ hostId, ...registration(hosts.get(hostId)) })) } : {}),
      ...(by === "release" ? { releaseComparison: compareReleases(workloads) } : {}),
      values: {
        events: workloads.sampled ? "truncated" : "measured", durations: "measured", groups: truncated ? "truncated" : "measured", host: "claimed", backend: "inferred", release: "claimed",
        ...(by === "release" ? { releaseComparison: "inferred" as const } : {}), undelivered: "unavailable", perWorkloadUse: "unavailable"
      },
      cannotKnow: [...WORKLOAD_LIMITS, { question: "how much work ran, or how much was not delivered, on a host or for the service", because: lifecycle === "finite" ? FINITE_COMPLETENESS : "an event that never arrived leaves no trace here" }]
    }
  };
}

const optionalMs = (value: number | null): string => value === null ? "-" : ms(value);

function workloadRow(label: string, { events, okShare, outcomes, durations, lastAtMs, lastReceivedAtMs }: WorkloadMeasures & { readonly okShare: number }): string[] {
  return [label, String(events), `${(okShare * 100).toFixed(1)}%`, outcomes.map(({ outcome, events: count }) => `${outcome} ${count}`).join(", "), optionalMs(durations.medianMs), optionalMs(durations.p95Ms), optionalMs(durations.maxMs), String(durations.unknown), timeText(lastAtMs), timeText(lastReceivedAtMs)];
}

function groupLabel({ key, host }: WorkloadGroup, by: WorkloadGrouping): string {
  if (key === null) return by === "host" ? "(no host named)" : "(not a job)";
  if (host === undefined || host === null) return key;
  return `${key} ${host.listed ? `${host.name ?? "?"}, ${host.state}` : "not a host of this service"}`;
}

function renderWorkloads(payload: WorkloadsPayload): string[] {
  const { by, filter, groups, totals, hostsWithoutEvents, releaseComparison } = payload;
  const filters = Object.entries(filter).map(([name, value]) => `${name} ${value}`).join(", ");
  const lines = [`observe application by ${by}${filters === "" ? "" : ` (${filters})`}: [${timeText(payload.fromMs)}, ${timeText(payload.toMs)})`, RECEIVED_ONLY];
  if (totals === null) lines.push("no matching event arrived in this window, which does not prove that nothing ran");
  else {
    lines.push(...table([
      [by, "received", "ok", "outcomes", "median", "p95", "max", "unknown duration", "last event", "last received"],
      ...groups.slice(0, TEXT_ROWS).map(group => workloadRow(groupLabel(group, by), group)),
      workloadRow("all", totals)
    ]), ...omitted(groups.length), ...(payload.truncated ? [`${groups.length} of ${payload.groupCount} groups listed; "all" covers every one`] : []));
  }
  if (releaseComparison !== undefined) lines.push(`current ${releaseComparison.current ?? "-"}, previous ${releaseComparison.previous ?? "-"}: ${releaseComparison.basis}`);
  for (const { hostId, name, state } of hostsWithoutEvents ?? []) lines.push(`no event from ${hostId} ${name ?? "?"}, ${state}; this does not prove that nothing ran there`);
  if (by === "host") lines.push("a host id is the producer's claim; the ingest token belongs to the service, not to one host");
  return [...lines, ...cannotKnowText(payload.cannotKnow)];
}

export const observeApplicationCommand = defineCommand<ApplicationPayload | WorkloadsPayload>({
  name: "observe application",
  summary: "total a service's application telemetry by operation, host, release, backend or outcome",
  description: [
    "Reads the application events a service reported to the external-events ingest and totals them by operation, in the store. Read-only.",
    "This is the service's own telemetry: any service with an ingest credential has it. failed counts events whose outcome is not ok. Durations are the service's own reported durationMs.",
    "With --by it groups the finished workloads of the window instead: events, outcomes, and the median, p95 and longest duration of each group. Stats groups every stored event of the window, so totals also cover groups that a long list leaves out. Work of unknown duration, such as a lost job, is counted apart and is in no duration figure. Every count is of received events, not of work that ran: undelivered work is not included, and only the producer's own record can say how much there is.",
    `--by host joins a host id with its registration only when the service lists that host. --by release names the current and the previous release. The backend is read from operations named NAME.job.${WORKLOAD_BACKENDS.join(" or NAME.job.")}; --backend ${ANY_BACKEND} keeps every job and leaves out other operations.`
  ],
  access: "read",
  options: {
    service: { type: "string", placeholder: "NAME", required: true, description: "the service that reports application telemetry, for example tansu or niceforge-forge" },
    window: { type: "string", placeholder: "SPAN", description: "trailing window ending now, one of 1h, 6h, 24h, 7d (default 24h); UTC, half-open [from, to)" },
    from: { type: "string", placeholder: "TIME", description: "exact window start, epoch milliseconds or ISO 8601 UTC ending in Z (inclusive); needs --to" },
    to: { type: "string", placeholder: "TIME", description: "exact window end, epoch milliseconds or ISO 8601 UTC ending in Z (exclusive); needs --from" },
    by: { type: "string", placeholder: "GROUP", description: `group finished workloads by one of ${WORKLOAD_GROUPINGS.join(", ")}; the filters below need it` },
    host: { type: "string", placeholder: "ID", description: "with --by, only events that claim this host id" },
    release: { type: "string", placeholder: "RELEASE", description: "with --by, only this release" },
    backend: { type: "string", placeholder: "NAME", description: `with --by, only jobs of this backend: ${WORKLOAD_BACKENDS.join(", ")}, or ${ANY_BACKEND} for every job` },
    operation: { type: "string", placeholder: "NAME", description: "with --by, only this exact operation" },
    outcome: { type: "string", placeholder: "NAME", description: "with --by, only this outcome" }
  },
  exclusive: [["window", "from"]],
  together: [["from", "to"]],
  examples: ["statsctl observe application --service tansu --window 24h --json", "statsctl observe application --service stuff --from 2026-12-19T20:00:00Z --to 2026-12-19T22:00:00Z --json", "statsctl observe application --service boxes --by host --backend any --window 24h --json"],
  limitations: [
    "Observe retention is 7 days; --from earlier than that, or --to in the future, is refused.",
    "The window is half-open [from, to). Without --from and --to it ends now; events with a future time are rejected at ingest.",
    "--from rounds up and --to rounds down to whole minutes, and the payload reports that window; a window with no whole minute is refused.",
    "buckets lists the non-empty buckets of the window, at most 120: a window of up to two hours gives one-minute buckets, a longer one wider buckets, and stepMs says which.",
    `Text shows the top ${TEXT_ROWS} operations by event count.`,
    "With --by: a group list holds at most 100 groups and payload.truncated says when it is cut. An outcome that is not listed was not received; the service may have no such outcome. A percentile is a measured duration (nearest rank), so with fewer than 20 the p95 is the longest."
  ],
  async run(context) {
    const name = context.option("service");
    if (name === undefined) throw usageError("missing required option --service");
    if (!SERVICE_NAME.test(name)) throw usageError("--service must be 1-32 lowercase letters, digits, or hyphens, starting with a letter");
    const span = applicationWindow(context);
    const by = context.option("by");
    const grouping = WORKLOAD_GROUPINGS.find(candidate => candidate === by);
    if (grouping !== undefined) return await readWorkloads(context, name, grouping, span);
    if (by !== undefined) throw usageError(`--by must be one of ${WORKLOAD_GROUPINGS.join(", ")}`);
    for (const filter of WORKLOAD_FILTER_NAMES) if (context.option(filter) !== undefined) throw usageError(`--${filter} needs --by`);
    const query = new URLSearchParams({ from: String(span.fromMs), to: String(span.toMs) });
    const [totals, buckets] = await Promise.all([
      read(context, name, `/external/operations?${query}`, decodeExternalOperations),
      read(context, name, `/external/telemetry/summary?${query}`, decodeApplicationBuckets)
    ]);
    if (span.span === null && (buckets.fromMs !== totals.fromMs || buckets.toMs !== totals.toMs)) throw transportError("contract", `the totals cover [${totals.fromMs}, ${totals.toMs}) but the buckets cover [${buckets.fromMs}, ${buckets.toMs})`);
    return { project: name, windows: [{ fromMs: totals.fromMs, toMs: totals.toMs }], payload: { span: span.span, fromMs: totals.fromMs, toMs: totals.toMs, source: "application", buckets, operations: totals.operations, ...(totals.frames === undefined ? {} : { frames: totals.frames }) } };
  },
  render(payload) {
    if ("by" in payload) return renderWorkloads(payload);
    const lines = [`observe application, ${payload.span === null ? "window" : `last ${payload.span}`}: [${timeText(payload.fromMs)}, ${timeText(payload.toMs)})`];
    if (payload.frames !== undefined) return [...renderFrameApplication(lines, payload.frames), ...bucketLines(payload.buckets)];
    if (payload.operations.length === 0) return [...lines, "no application events in this window"];
    return [...lines, ...table([
      ["operation", "events", "failed", "failed %", "mean", "max", "last"],
      ...payload.operations.slice(0, TEXT_ROWS).map(row => [
        row.operation, String(row.events), String(row.failed), `${((row.failed / row.events) * 100).toFixed(1)}%`,
        ms(Math.round(row.durationMsSum / row.events)), ms(Math.round(row.durationMsMax)), timeText(row.lastAtMs)
      ])
    ]), ...omitted(payload.operations.length), ...bucketLines(payload.buckets)];
  }
});

function stepText(stepMs: number): string {
  return stepMs % 60_000 === 0 ? `${stepMs / 60_000} min` : `${stepMs / 1000} s`;
}

function bucketLines({ stepMs, items }: ApplicationBuckets): string[] {
  const failing = items.filter(bucket => bucket.failed > 0);
  const lines = [`buckets of ${stepText(stepMs)}: ${items.length} with events, ${failing.length} with failures`];
  const first = failing[0];
  const last = failing.at(-1);
  if (first === undefined || last === undefined) return lines;
  lines.push(`first failing bucket ${timeText(first.atMs)}, last ${timeText(last.atMs)}`);
  lines.push(...table([
    ["bucket", "events", "failed", "cancelled", "5xx"],
    ...failing.slice(0, TEXT_ROWS).map(bucket => [timeText(bucket.atMs), String(bucket.events), String(bucket.failed), String(bucket.cancelled), String(bucket.status5xx)])
  ]), ...(failing.length > TEXT_ROWS ? [`${failing.length - TEXT_ROWS} more failing buckets; use --json`] : []));
  return lines;
}
