import { ISSUE_COUNT_NOTE, issueCountText } from "../../observe/client/impact.ts";
import { decodeApplicationBuckets, decodeExploration, decodeExternalOperations, decodeImpact, decodeIssues, decodeStatsWindow, decodeTraces, decodeWorkloads } from "../../observe/client/decode.ts";
import { SERVICE_NAME } from "../../protocol.ts";
import type { ApplicationBuckets } from "../../observe/client/decode.ts";
import type { Exploration, ExternalOperationTotals, IssueSummary, LagTotals, Page, RolloutImpact, RouteStats, StatsWindow, TracePage } from "../../observe/core/store.ts";
import { FINITE_COMPLETENESS, OPERATION_BUCKET_MS, RETENTION_MS } from "../../observe/core/limits.ts";
import { MINUTE_MS } from "../../limits.ts";
import { POLICIES } from "../../observe/core/policies.ts";
import { observeWindowPath } from "../verify/gather.ts";
import { VERSION, type Stage } from "../../observe/core/model.ts";
import type { SamplingSummary } from "../../observe/core/counts.ts";
import type { FrameCoverageSummary } from "../../observe/ingest/frames.ts";
import { isObservedService, OBSERVED_SERVICES, type ObservedService } from "../../observe/services.ts";
import type { CommandResult, Unknowable, ValueKind, Warning, Window } from "../envelope.ts";
import { CommandError, EXIT, transportError, usageError } from "../exit.ts";
import { defineCommand, type CommandContext, type OptionSpec } from "../registry.ts";
import { cannotKnowText, table, timeText } from "../text.ts";
import { TEXT_ROWS } from "./deployments.ts";
import { readHostsById, type ListedHost } from "./hosts.ts";
import type { WorkloadMeasures, WorkloadRead } from "../../observe/application/workloads.ts";
import { HOST_ID, type ServiceLifecycle } from "../../core/installation/services.ts";
import { decodeService } from "../../deployments/service-decode.ts";
import { ANY_BACKEND, OPERATION, OUTCOME, RELEASE, WORKLOAD_BACKENDS, WORKLOAD_GROUPINGS, type WorkloadGrouping } from "../../observe/ingest/model.ts";

const WINDOWS: Readonly<Record<string, number>> = { "1h": 3_600_000, "6h": 21_600_000, "24h": 86_400_000, "7d": 604_800_000 };
const ISSUE_STATES = ["open", "resolved"];

const project: OptionSpec = { type: "string", placeholder: "ID", required: true, description: `an observed service: ${OBSERVED_SERVICES.join(", ")}` };
const window: OptionSpec = { type: "string", placeholder: "SPAN", default: "24h", description: "trailing window, one of 1h, 6h, 24h, 7d; UTC, half-open [from, to)" };

function observedProject(context: CommandContext): ObservedService {
  const value = context.option("project");
  if (value === undefined) throw usageError("missing required option --project");
  if (!isObservedService(value)) throw new CommandError(EXIT.usage, "not_observed", `only ${OBSERVED_SERVICES.join(", ")} are observed, not ${value}`);
  return value;
}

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

function sampledMs(value: number | null): string {
  return value === null ? "sampled out" : ms(value);
}

function ms(value: number): string {
  return value >= 1000 ? `${(value / 1000).toFixed(2)} s` : `${value} ms`;
}

function samplingNote(sampling: SamplingSummary | undefined, what: string): string[] {
  if (sampling === undefined) return [];
  const share = sampling.observed === 0 ? "none" : `${((sampling.kept / sampling.observed) * 100).toFixed(2)}%`;
  return [`sampled: ${what} come from ${sampling.kept} kept of ${sampling.observed} observed invocations (${share}; keep rate ${sampling.keepPerMillion} per million). Counts of observed invocations are exact.`];
}

function omitted(total: number): string[] {
  return total > TEXT_ROWS ? [`${total - TEXT_ROWS} more rows omitted; use --json`] : [];
}

export interface RoutesPayload {
  readonly span: string;
  readonly fromMs: number;
  readonly toMs: number;
  readonly routes: readonly RouteStats[];
  readonly sampling?: SamplingSummary;
}

export const observeRoutesCommand = defineCommand<RoutesPayload>({
  name: "observe routes",
  summary: "rank routes by CPU with latency percentiles over a window",
  description: ["Reads the observe service for the stats project. Read-only."],
  access: "read",
  options: { project, window },
  examples: ["statsctl observe routes --project stats --window 1h --json"],
  limitations: [
    "Observe retention is 7 days.",
    `Text shows the top ${TEXT_ROWS} routes by CPU.`,
    "For a sampled service the payload carries `sampling`; its percentiles, requests, failed and cpu come from the kept invocations only, and `observed` is the exact count."
  ],
  async run(context) {
    const name = observedProject(context);
    const { fromMs, toMs, span } = trailingWindow(context);
    const exploration: Exploration = await read(context, name, `/explore?${new URLSearchParams({ from: String(fromMs), to: String(toMs) })}`, decodeExploration);
    const routes = [...exploration.routes].sort((a, b) => b.cpuMs - a.cpuMs);
    return { project: name, windows: [{ fromMs, toMs }], payload: { span, fromMs, toMs, routes, ...(exploration.sampling === undefined ? {} : { sampling: exploration.sampling }) } };
  },
  render({ span, fromMs, toMs, routes, sampling }) {
    const lines = [`observe routes, last ${span}: [${timeText(fromMs)}, ${timeText(toMs)})`];
    if (routes.length === 0) return [...lines, "no routes retained in this window", ...samplingNote(sampling, "kept counts")];
    const total = Math.max(1, routes.reduce((sum, route) => sum + route.cpuMs, 0));
    const percentiles = sampling === undefined ? ["p50", "p95", "p99", "p95 cpu"] : ["p50 (sampled)", "p95 (sampled)", "p99 (sampled)", "p95 cpu (sampled)"];
    const head = sampling === undefined ? ["route", "requests", "failed", "cpu", ...percentiles] : ["route", "kept", "observed", "failed", "cpu", ...percentiles];
    const row = (route: RouteStats) => [
      route.label, String(route.requests), ...(sampling === undefined ? [] : [String(route.observed ?? 0)]), String(route.failed), `${Math.round((route.cpuMs / total) * 100)}%`,
      sampledMs(route.p50WallMs), sampledMs(route.p95WallMs), sampledMs(route.p99WallMs), sampledMs(route.p95CpuMs)
    ];
    return [...lines, ...samplingNote(sampling, "the kept, failed, cpu and percentile columns"), ...table([head, ...routes.slice(0, TEXT_ROWS).map(row)]), ...omitted(routes.length)];
  }
});

export interface TracesPayload {
  readonly span: string;
  readonly fromMs: number;
  readonly toMs: number;
  readonly traces: TracePage;
}

export const observeTracesCommand = defineCommand<TracesPayload>({
  name: "observe traces",
  summary: "list recent traces, slowest or failed first",
  description: ["Reads trace summaries from the observe service. Read-only."],
  access: "read",
  options: {
    project,
    window,
    route: { type: "string", placeholder: "LABEL", description: "only this route label" },
    failed: { type: "boolean", description: "only failed invocations" }
  },
  examples: ["statsctl observe traces --project stats --window 1h --failed --json"],
  limitations: [
    "Resolving, reopening, and source-map registration are not exposed; use `pnpm observe`.",
    `Reads one page of at most ${TEXT_ROWS} traces; --json carries the next cursor.`,
    "For a sampled service only kept invocations are listed, and `traces.sampling` says how many were observed."
  ],
  async run(context) {
    const name = observedProject(context);
    const { fromMs, toMs, span } = trailingWindow(context);
    const query = new URLSearchParams({ from: String(fromMs), to: String(toMs), limit: String(TEXT_ROWS), order: "slowest" });
    const route = context.option("route");
    if (route !== undefined) query.set("label", route);
    if (context.flag("failed")) query.set("failed", "true");
    const traces = await read(context, name, `/traces?${query}`, decodeTraces);
    return { project: name, windows: [{ fromMs, toMs }], identities: { versionIds: [...new Set(traces.items.flatMap(item => item.version === null ? [] : [item.version]))] }, payload: { span, fromMs, toMs, traces } };
  },
  render({ span, fromMs, toMs, traces }) {
    const lines = [`observe traces, last ${span}: [${timeText(fromMs)}, ${timeText(toMs)}), slowest first`, ...samplingNote(traces.sampling, "the listed traces")];
    if (traces.items.length === 0) return [...lines, "no traces match"];
    return [...lines, ...table([
      ["trace", "route", "status", "wall", "cpu", "at"],
      ...traces.items.slice(0, TEXT_ROWS).map(trace => [trace.traceId ?? "-", trace.label, trace.status === null ? trace.outcome : String(trace.status), ms(trace.wallMs), ms(trace.cpuMs + trace.objectCpuMs), timeText(trace.atMs)])
    ]), ...(traces.next === null ? [] : ["more traces exist; use --json for the cursor"])];
  }
});

export interface IssuesPayload {
  readonly issues: Page<IssueSummary>;
}

export const observeIssuesCommand = defineCommand<IssuesPayload>({
  name: "observe issues",
  summary: "list observed error groups",
  description: ["Reads issue groups from the observe service. Read-only.", "count and first seen cover every occurrence received since the issue began; retained is how many are still stored (the cap is 20,000 per service).", "A sampling producer sends each operation and error code's first 5 failures a minute and then 1 in 100, so count can be far below the number of failures. For the number of failures, read failed in observe application."],
  access: "read",
  options: {
    project,
    state: { type: "string", placeholder: "STATE", default: "open", description: "open or resolved" },
    "introduced-in": { type: "string", placeholder: "VERSION", description: "only issues first seen in this version" }
  },
  examples: ["statsctl observe issues --project stats --state open --json"],
  limitations: ["Stack frames are never written to snapshots.", `Reads one page of at most ${TEXT_ROWS} issues; --json carries the next cursor.`],
  async run(context) {
    const name = observedProject(context);
    const state = context.option("state") ?? "open";
    if (!ISSUE_STATES.includes(state)) throw usageError("--state must be open or resolved");
    const query = new URLSearchParams({ state, limit: String(TEXT_ROWS) });
    const introducedIn = context.option("introduced-in");
    if (introducedIn !== undefined) {
      if (!VERSION.test(introducedIn)) throw usageError("--introduced-in must be a version id");
      query.set("introducedIn", introducedIn);
    }
    const issues = await read(context, name, `/issues?${query}`, decodeIssues);
    return { project: name, payload: { issues } };
  },
  render({ issues }) {
    if (issues.items.length === 0) return ["no issues match"];
    return [...table([
      ["fingerprint", "issue", "count", "retained", "first seen", "last seen", "since"],
      ...issues.items.slice(0, TEXT_ROWS).map(issue => [issue.fingerprint, `${issue.name}${issue.operation === null ? "" : ` [${issue.operation}]`} ${issue.frame ?? ""}`.trimEnd(), issueCountText(issue), String(issue.retainedOccurrences), timeText(issue.firstAtMs), timeText(issue.lastAtMs), issue.firstVersionLabel ?? issue.firstVersion?.slice(0, 8) ?? "-"])
    ]), ...(issues.items.some(issue => !issue.countExact) ? [ISSUE_COUNT_NOTE] : []), ...(issues.next === null ? [] : ["more issues exist; use --json for the cursor"])];
  }
});

export interface DeploymentImpactPayload {
  readonly impact: RolloutImpact;
}

function failureRate(impact: RolloutImpact, introduced: boolean): string {
  const rows = impact.versions.filter(version => version.introduced === introduced);
  const requests = rows.reduce((sum, row) => sum + row.requests, 0);
  return requests === 0 ? "no requests" : `${((rows.reduce((sum, row) => sum + row.failed, 0) / requests) * 100).toFixed(2)}% of ${requests}`;
}

export const observeDeploymentCommand = defineCommand<DeploymentImpactPayload>({
  name: "observe deployment",
  summary: "show new issues and failure rates for one rollout",
  description: ["Reads the observe impact report for one rollout. Read-only."],
  access: "read",
  options: { project, deployment: { type: "string", placeholder: "ID", required: true, description: "rollout or deployment id" } },
  examples: ["statsctl observe deployment --project stats --deployment DEPLOYMENT_ID --json"],
  limitations: [
    "Exploratory: whole-retention scan by version; `verify` does not use it.",
    "For a sampled service request and failed counts are exact, and the per-route CPU comparisons in --json come from kept invocations (`impact.sampling`)."
  ],
  async run(context) {
    const name = observedProject(context);
    const id = context.option("deployment") ?? "";
    if (!VERSION.test(id)) throw usageError("--deployment must be a rollout or deployment id");
    const impact = await read(context, name, `/rollouts/${encodeURIComponent(id)}/impact`, value => decodeImpact(value, id));
    return { project: name, identities: { deploymentIds: [impact.rolloutId], versionIds: impact.introduced }, payload: { impact } };
  },
  render({ impact }) {
    if (impact.state === "expired") return [`rollout ${impact.rolloutId} is older than retained data`];
    const issueLine = (kind: string, issue: RolloutImpact["newIssues"][number]) => `${kind} ${issue.name}${issue.operation === null ? "" : ` [${issue.operation}]`} ${issue.frame ?? ""} (${issue.occurrences})`.trimEnd();
    const changed = [...impact.newIssues.map(issue => issueLine("new       ", issue)), ...impact.regressions.map(issue => issueLine("regressed ", issue))];
    return [
      `rollout ${impact.rolloutId} at ${timeText(impact.atMs)}`,
      `failed requests ${failureRate(impact, false)} -> ${failureRate(impact, true)}`,
      ...samplingNote(impact.sampling, "per-route CPU comparisons"),
      ...(changed.length === 0 ? ["no new or regressed issues"] : changed.slice(0, TEXT_ROWS)),
      ...omitted(changed.length)
    ];
  }
});

export interface SummarizedOperation {
  readonly operation: string;
  readonly workloadClass: string;
  readonly count: number;
  readonly failed: number;
  readonly cpuMsSum: number;
  readonly wallMsSum: number;
  readonly rowsRead: number;
  readonly rowsWritten: number;
  readonly statements: number;
  readonly lag: LagTotals;
}

export interface CountedRows {
  readonly accounted: number;
  readonly read: number;
  readonly written: number;
  readonly statements: number;
}

export interface CountedOperation {
  readonly operation: string | null;
  readonly stage: Stage;
  readonly route: string;
  readonly count: number;
  readonly failed: number;
  readonly cpuMsSum: number;
  readonly wallMsSum: number;
  readonly rows: CountedRows | null;
  readonly workLag: LagTotals | null;
}

interface OperationsWindow {
  readonly span: string;
  readonly fromMs: number;
  readonly toMs: number;
}

export type OperationsPayload = OperationsWindow & (
  | { readonly source: "summaries"; readonly operations: readonly SummarizedOperation[] }
  | { readonly source: "counts"; readonly operations: readonly CountedOperation[] }
);

function byCost<T extends { readonly cpuMsSum: number; readonly count: number }>(key: (row: T) => string) {
  return (a: T, b: T) => b.cpuMsSum - a.cpuMsSum || b.count - a.count || (key(a) < key(b) ? -1 : key(a) > key(b) ? 1 : 0);
}

function summarized(window: StatsWindow): SummarizedOperation[] {
  const totals = new Map<string, { -readonly [K in keyof SummarizedOperation]: SummarizedOperation[K] } & { lag: { count: number; maxMs: number; sumMs: number } }>();
  for (const row of window.operations) {
    const key = [row.operation, row.workloadClass].join("\u0000");
    const total = totals.get(key) ?? { operation: row.operation, workloadClass: row.workloadClass, count: 0, failed: 0, cpuMsSum: 0, wallMsSum: 0, rowsRead: 0, rowsWritten: 0, statements: 0, lag: { count: 0, maxMs: 0, sumMs: 0 } };
    total.count += row.count;
    total.failed += row.failed;
    total.cpuMsSum += row.cpuMsSum;
    total.wallMsSum += row.wallMsSum;
    total.rowsRead += row.rowsRead;
    total.rowsWritten += row.rowsWritten;
    total.statements += row.statements;
    total.lag.count += row.lagCount;
    total.lag.maxMs = Math.max(total.lag.maxMs, row.lagMsMax);
    total.lag.sumMs += row.lagMsSum;
    totals.set(key, total);
  }
  return [...totals.values()].sort(byCost(row => `${row.operation}\u0000${row.workloadClass}`));
}

function counted(service: ObservedService, counts: NonNullable<StatsWindow["counts"]>): CountedOperation[] {
  const totals = new Map<string, { operation: string | null; stage: Stage; route: string; count: number; failed: number; cpuMsSum: number; wallMsSum: number; rows: { accounted: number; read: number; written: number; statements: number }; workLag: { count: number; maxMs: number; sumMs: number } }>();
  for (const row of counts) {
    const operation = row.operation === "" ? POLICIES[service].labelOperation(row.stage, row.route) : row.operation;
    const key = [row.stage, row.route, operation ?? ""].join("\u0000");
    const total = totals.get(key) ?? { operation, stage: row.stage, route: row.route, count: 0, failed: 0, cpuMsSum: 0, wallMsSum: 0, rows: { accounted: 0, read: 0, written: 0, statements: 0 }, workLag: { count: 0, maxMs: 0, sumMs: 0 } };
    total.count += row.count;
    total.failed += row.failed;
    total.cpuMsSum += row.cpuMsSum;
    total.wallMsSum += row.wallMsSum;
    total.rows.accounted += row.rowAccounts;
    total.rows.read += row.rowsRead;
    total.rows.written += row.rowsWritten;
    total.rows.statements += row.statements;
    total.workLag.count += row.workLagCount;
    total.workLag.maxMs = Math.max(total.workLag.maxMs, row.workLagMsMax);
    total.workLag.sumMs += row.workLagMsSum;
    totals.set(key, total);
  }
  return [...totals.values()]
    .map(({ rows, workLag, ...total }): CountedOperation => ({ ...total, rows: rows.accounted === 0 ? null : rows, workLag: workLag.count === 0 ? null : workLag }))
    .sort(byCost(row => `${row.stage}\u0000${row.route}`));
}

function bucketWindow(context: CommandContext): OperationsWindow {
  const { span, fromMs: trailingFromMs, toMs: nowMs } = trailingWindow(context);
  const toMs = nowMs - (nowMs % OPERATION_BUCKET_MS) + OPERATION_BUCKET_MS;
  return { span, fromMs: toMs - (nowMs - trailingFromMs), toMs };
}

export const observeOperationsCommand = defineCommand<OperationsPayload>({
  name: "observe operations",
  summary: "total each operation's invocations, failures, CPU, wall time, SQLite rows and lag over a window",
  description: [
    "Reads one exact observe window for an observed service and totals it by operation. Read-only.",
    "The window ends at the end of the current five-minute bucket and spans --window before that, so it includes the bucket in progress.",
    "source \"summaries\" (a service that keeps every invocation, such as stats): rows come from the operation summaries each invocation published, by operation, and workload class, with SQLite rows read and written, statements, and ingest lag.",
    "source \"counts\" (a sampled service such as nanoshop-storied): rows come from the exact counts of every kept and sampled-out invocation, by stage and route. operation is the name the invocation's operation summary published, or else the service policy's name for that route (request.<route>, store.rpc.<method>, store.alarm), or null.",
    "rows totals the SQLite rows read and written and the statements of the invocations whose summary carried a row account (rows.accounted of count); null when none did, as for an invocation that has no SQLite storage of its own. workLag totals the work lag the summaries reported (how late the work the invocation ran was, by the producer's own definition): count, maxMs and sumMs; null when none reported one. Neither is ingest lag."
  ],
  access: "read",
  options: { project, window },
  examples: ["statsctl observe operations --project stats --window 1h --json", "statsctl observe operations --project nanoshop-storied --window 1h --json"],
  limitations: [
    "Observe retention is 7 days.",
    "Rows sum every version seen in the window.",
    "A sampled service's counts reach the store when the collector flushes them, within about 20 s of its last event or five minutes on a busy isolate.",
    `Text shows the top ${TEXT_ROWS} rows by CPU.`
  ],
  async run(context) {
    const name = observedProject(context);
    const span = bucketWindow(context);
    const fetched = await context.http.getJson(observeWindowPath(name, span.fromMs, span.toMs), decodeStatsWindow);
    if (fetched.kind !== "ok") throw transportError("contract", "the observe window answered not-modified to an unconditional request");
    const window = fetched.value;
    const versionIds = [...new Set([...window.invocations.map(row => row.version), ...window.operations.map(row => row.version)].filter(version => version !== ""))];
    const meta = { project: name, windows: [{ fromMs: span.fromMs, toMs: span.toMs }], identities: { versionIds } };
    if (window.counts !== undefined) return { ...meta, payload: { ...span, source: "counts", operations: counted(name, window.counts) } };
    const operations = summarized(window);
    const invocations = window.invocations.reduce((sum, row) => sum + row.count, 0);
    const warnings = operations.length === 0 && invocations > 0 ? [{ code: "no_operation_summaries", message: `${invocations} invocations in the window published no operation summary, so ${name} has no per-operation rows` }] : [];
    return { ...meta, warnings, payload: { ...span, source: "summaries", operations } };
  },
  render(payload) {
    const lines = [`observe operations, last ${payload.span}: [${timeText(payload.fromMs)}, ${timeText(payload.toMs)})`];
    if (payload.operations.length === 0) return [...lines, "no operations in this window"];
    if (payload.source === "counts") {
      const rowsText = (row: CountedOperation, value: (rows: CountedRows) => number) => row.rows === null ? "-" : String(value(row.rows));
      return [...lines, "exact counts of every observed invocation; rows and statements sum the invocations that published a row account, - where none did", ...table([
        ["operation", "stage", "route", "count", "failed", "cpu", "wall", "rows read", "rows written", "statements", "work lag max"],
        ...payload.operations.slice(0, TEXT_ROWS).map(row => [
          row.operation ?? "-", row.stage, row.route, String(row.count), String(row.failed), ms(row.cpuMsSum), ms(row.wallMsSum),
          rowsText(row, rows => rows.read), rowsText(row, rows => rows.written), rowsText(row, rows => rows.statements), row.workLag === null ? "-" : ms(row.workLag.maxMs)
        ])
      ]), ...omitted(payload.operations.length)];
    }
    return [...lines, ...table([
      ["operation", "class", "count", "failed", "cpu", "wall", "rows read", "rows written", "statements", "lag max"],
      ...payload.operations.slice(0, TEXT_ROWS).map(row => [row.operation, row.workloadClass || "-", String(row.count), String(row.failed), ms(row.cpuMsSum), ms(row.wallMsSum), String(row.rowsRead), String(row.rowsWritten), String(row.statements), ms(row.lag.maxMs)])
    ]), ...omitted(payload.operations.length)];
  }
});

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
    "This is the service's own telemetry, not Cloudflare tail observation: any service with an ingest credential has it, including services observe routes and observe operations do not accept. failed counts events whose outcome is not ok. Durations are the service's own reported durationMs.",
    "With --by it groups the finished workloads of the window instead: events, outcomes, and the median, p95 and longest duration of each group. Stats groups every stored event of the window, so totals also cover groups that a long list leaves out. Work of unknown duration, such as a lost job, is counted apart and is in no duration figure. Every count is of received events, not of work that ran: undelivered work is not included, and only the producer's own record can say how much there is.",
    `--by host joins a host id with its registration only when the service lists that host. --by release names the current and the previous release. The backend is read from operations named NAME.job.${WORKLOAD_BACKENDS.join(" or NAME.job.")}; --backend ${ANY_BACKEND} keeps every job and leaves out other operations.`
  ],
  access: "read",
  targets: ["orange", "node"],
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
