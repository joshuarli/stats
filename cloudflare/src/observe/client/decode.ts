import { HEALTH_COUNTERS, type HealthReason } from "../core/store.ts";
import type { ExternalOperationsWindow, InvocationWindowRow, LagTotals, OperationWindowRow, OperationWorkField, OperationWorkTotals, OutcomeWindowRow, StatsWindow, Exploration, Health, Heatmap, ImpactState, ObjectMethods, ObjectMethodStats, RouteComparison, RouteStats, RouteVersionStats, InvocationSummary, IssueRef, IssueState, IssueSummary, Occurrence, Page, RolloutImpact, TraceDetail, TracePage, TraceSpan, VersionStats } from "../core/store.ts";
import type { CountedRoute, SamplingHealth, SamplingSummary } from "../core/counts.ts";
import type { OriginalPosition, SymbolicatedFrame } from "../core/stack.ts";
import { INCIDENT_RULE, MAX_INCIDENT_OPERATIONS, MAX_LABEL_BYTES, MAX_SILENT_PRODUCERS, MAX_SUMMARY_BUCKETS } from "../core/limits.ts";
import { OCCURRENCE_SOURCES, OPERATION, OUTCOME_CLASSES, type InvocationKind, type Stage, type SummaryTotals } from "../core/model.ts";
import { OPERATION_IDS } from "../producer/channel.ts";
import type { FailureShare, IncidentRead, IncidentSource, IncidentState, OperationIncidentState, ProducersState, SilentProducer } from "../application/incident-model.ts";
import type { ProducerCoverage, ProducerCoverageBasis, ProducerCoverageState } from "../application/producer-coverage.ts";
import { MAX_WORKLOAD_GROUPS, MAX_WORKLOAD_OUTCOMES, MAX_WORKLOAD_RELEASES, PRODUCER_PACKAGE_NAME, PRODUCER_PACKAGE_VERSION, PROVENANCE, type ExternalProducers, type WorkloadGrouping } from "../ingest/model.ts";
import type { WorkloadMeasures, WorkloadRead } from "../application/workloads.ts";

export interface ObserveHealth extends Health {
  readonly databaseBytes: number;
}

type Fields = Record<string, unknown>;

export class ServerOlderError extends Error {
  constructor(what: string) {
    super(`server older than client: the response has no ${what}; deploy the server this client was built with`);
    this.name = "ServerOlderError";
  }
}

function fail(what: string): never {
  throw new Error(`invalid observability response: ${what}`);
}

function refuse(value: unknown, what: string): never {
  if (value === undefined) throw new ServerOlderError(what);
  fail(what);
}

function record(value: unknown, what: string): Fields {
  if (typeof value !== "object" || value === null || Array.isArray(value)) refuse(value, what);
  return value as Fields;
}

function text(value: unknown, what: string, limit = 4096): string {
  if (typeof value !== "string" || value.length > limit) refuse(value, what);
  return value;
}

function nullableText(value: unknown, what: string, limit = 4096): string | null {
  return value === null ? null : text(value, what, limit);
}

function integer(value: unknown, what: string): number {
  if (typeof value !== "number" || !Number.isSafeInteger(value) || value < 0) refuse(value, what);
  return value;
}

function nullableInteger(value: unknown, what: string): number | null {
  return value === null ? null : integer(value, what);
}

function nullableMeasure(value: unknown, what: string): number | null {
  if (value === null) return null;
  if (typeof value !== "number" || !Number.isFinite(value) || value < 0) refuse(value, what);
  return value;
}

function bool(value: unknown, what: string): boolean {
  if (typeof value !== "boolean") refuse(value, what);
  return value;
}

function oneOf<T extends string>(value: unknown, options: readonly T[], what: string): T {
  if (typeof value !== "string" || !(options as readonly string[]).includes(value)) refuse(value, what);
  return value as T;
}

function list<T>(value: unknown, limit: number, decode: (item: unknown) => T, what: string): T[] {
  if (!Array.isArray(value) || value.length > limit) refuse(value, what);
  return value.map(decode);
}

function withSampling(value: unknown): { readonly sampling?: SamplingSummary } {
  const fields = record(value, "response");
  if (fields["sampling"] === undefined) return {};
  const sampling = record(fields["sampling"], "sampling");
  const keepPerMillion = integer(sampling["keepPerMillion"], "sampling keep rate");
  if (keepPerMillion > 1_000_000) fail("sampling keep rate");
  return { sampling: { keepPerMillion, kept: integer(sampling["kept"], "sampling kept"), observed: integer(sampling["observed"], "sampling observed") } };
}

function samplingHealth(value: unknown): { readonly sampling?: SamplingHealth } {
  const fields = record(value, "health");
  if (fields["sampling"] === undefined) return {};
  const sampling = record(fields["sampling"], "sampling health");
  const policy = record(sampling["policy"], "sampling policy");
  if (policy["kind"] !== "sampled") fail("sampling policy kind");
  const keepPerMillion = integer(policy["keepPerMillion"], "sampling keep rate");
  if (keepPerMillion > 1_000_000) fail("sampling keep rate");
  return {
    sampling: {
      policy: { kind: "sampled", keepPerMillion, slowWallMs: integer(policy["slowWallMs"], "slow wall"), slowCpuMs: integer(policy["slowCpuMs"], "slow cpu") },
      kept: integer(sampling["kept"], "sampling kept"), sampledOut: integer(sampling["sampledOut"], "sampled out"), excluded: integer(sampling["excluded"], "sampling excluded"),
      untraced: integer(sampling["untraced"], "untraced"), flushes: integer(sampling["flushes"], "flushes"), capped: integer(sampling["capped"], "capped")
    }
  };
}

function page<T>(value: unknown, decode: (item: unknown) => T, what: string): Page<T> {
  const fields = record(value, what);
  return { items: list(fields["items"], 100, decode, `${what} items`), next: nullableText(fields["next"], `${what} cursor`, 128) };
}

const STAGES: readonly Stage[] = ["worker", "object"];
const KINDS: readonly InvocationKind[] = ["fetch", "rpc", "alarm", "scheduled"];
const STATES: readonly IssueState[] = ["open", "resolved"];

function original(value: unknown): OriginalPosition | null {
  if (value === null) return null;
  const fields = record(value, "original position");
  return { fn: nullableText(fields["fn"], "original function", 512), file: text(fields["file"], "original file", 512), line: integer(fields["line"], "original line"), column: integer(fields["column"], "original column") };
}

function frame(value: unknown): SymbolicatedFrame {
  const fields = record(value, "frame");
  return {
    fn: nullableText(fields["fn"], "frame function", 512), file: text(fields["file"], "frame file", 512), line: integer(fields["line"], "frame line"), column: integer(fields["column"], "frame column"),
    original: original(fields["original"] ?? null)
  };
}

function invocation(value: unknown): InvocationSummary {
  const fields = record(value, "invocation");
  return {
    key: text(fields["key"], "invocation key", 64),
    traceId: nullableText(fields["traceId"], "trace id", 32),
    stage: oneOf(fields["stage"], STAGES, "stage"),
    kind: oneOf(fields["kind"], KINDS, "kind"),
    label: text(fields["label"], "label", 128),
    objectId: nullableText(fields["objectId"], "object id", 64),
    status: nullableInteger(fields["status"], "status"),
    outcome: text(fields["outcome"], "outcome", 32),
    failed: bool(fields["failed"], "failed"),
    cpuMs: integer(fields["cpuMs"], "cpu"),
    wallMs: integer(fields["wallMs"], "wall"),
    atMs: integer(fields["atMs"], "time"),
    version: nullableText(fields["version"], "version", 64),
    errorCount: integer(fields["errorCount"], "error count")
  };
}

function occurrence(value: unknown): Occurrence {
  const fields = record(value, "occurrence");
  return {
    id: integer(fields["id"], "occurrence id"),
    invocationKey: text(fields["invocationKey"], "occurrence invocation", 64),
    traceId: nullableText(fields["traceId"], "occurrence trace", 32),
    atMs: integer(fields["atMs"], "occurrence time"),
    version: nullableText(fields["version"], "occurrence version", 64),
    source: oneOf(fields["source"], OCCURRENCE_SOURCES, "occurrence source"),
    operation: nullableText(fields["operation"], "occurrence operation", 64),
    name: text(fields["name"], "occurrence name", 128),
    message: nullableText(fields["message"], "occurrence message", 512),
    frames: list(fields["frames"], 32, frame, "frames")
  };
}

export function decodeTraces(value: unknown): TracePage {
  return {
    ...page(value, item => {
      const fields = record(item, "trace");
      return { ...invocation(item), objectInvocations: integer(fields["objectInvocations"], "object invocations"), objectCpuMs: integer(fields["objectCpuMs"], "object cpu") };
    }, "traces"),
    ...withSampling(value)
  };
}

function traceSpan(value: unknown): TraceSpan {
  const fields = record(value, "trace span");
  return {
    eventId: text(fields["eventId"], "span event id", 64),
    service: text(fields["service"], "span service", 32),
    release: text(fields["release"], "span release", 64),
    operation: text(fields["operation"], "span operation", 64),
    outcome: text(fields["outcome"], "span outcome", 32),
    durationMs: integer(fields["durationMs"], "span duration"),
    atMs: integer(fields["atMs"], "span time"),
    traceId: text(fields["traceId"], "span trace id", 32),
    spanId: text(fields["spanId"], "span id", 16),
    parentSpanId: nullableText(fields["parentSpanId"], "span parent id", 16),
    missingParent: bool(fields["missingParent"], "span missing parent")
  };
}

export function decodeTrace(value: unknown, traceId: string): TraceDetail {
  const fields = record(value, "trace detail");
  if (fields["traceId"] !== traceId) fail("trace id mismatch");
  return {
    traceId,
    rootPresent: bool(fields["rootPresent"], "root present"),
    truncated: bool(fields["truncated"], "truncated"),
    invocations: list(fields["invocations"], 16, invocation, "invocations"),
    spans: fields["spans"] === undefined ? [] : list(fields["spans"], 4096, traceSpan, "spans"),
    occurrences: list(fields["occurrences"], 64, occurrence, "occurrences"),
    ...withSampling(value)
  };
}

export function decodeIssue(value: unknown): IssueSummary {
  return issueSummary(value);
}

export function decodeIssues(value: unknown): Page<IssueSummary> {
  return page(value, issueSummary, "issues");
}

function issueSummary(item: unknown): IssueSummary {
  const fields = record(item, "issue");
  const occurrences = integer(fields["occurrences"], "occurrences");
  return {
    fingerprint: text(fields["fingerprint"], "fingerprint", 64),
    name: text(fields["name"], "issue name", 128),
    operation: nullableText(fields["operation"], "issue operation", 64),
    frame: nullableText(fields["frame"], "issue frame", 1024),
    state: oneOf(fields["state"], STATES, "issue state"),
    occurrences,
    retainedOccurrences: fields["retainedOccurrences"] === undefined ? occurrences : integer(fields["retainedOccurrences"], "retained occurrences"),
    countExact: fields["countExact"] === undefined ? false : bool(fields["countExact"], "count exact"),
    firstAtMs: integer(fields["firstAtMs"], "first seen"),
    lastAtMs: integer(fields["lastAtMs"], "last seen"),
    lastVersion: nullableText(fields["lastVersion"], "last version", 64),
    versions: integer(fields["versions"], "versions"),
    firstVersion: nullableText(fields["firstVersion"], "first version", 64),
    firstVersionLabel: nullableText(fields["firstVersionLabel"], "first version label", 128)
  };
}

export function decodeOccurrences(value: unknown): Page<Occurrence> {
  return page(value, occurrence, "occurrences");
}

export function decodeHealth(value: unknown): ObserveHealth {
  const fields = record(value, "health");
  const counter = (key: string) => integer(fields[key], key);
  return {
    newestAtMs: nullableInteger(fields["newestAtMs"], "newest"),
    oldestAtMs: nullableInteger(fields["oldestAtMs"], "oldest"),
    liveInvocations: counter("liveInvocations"),
    cleanupBacklog: counter("cleanupBacklog"),
    cleanupLagMs: counter("cleanupLagMs"),
    openIssues: counter("openIssues"),
    duplicate: counter("duplicate"),
    conflict: counter("conflict"),
    expired: counter("expired"),
    future: counter("future"),
    rejected: counter("rejected"),
    issueCapacity: counter("issueCapacity"),
    evicted: counter("evicted"),
    reasons: list(fields["reasons"], 20, healthReason, "health reasons"),
    writes: writeCost(fields["writes"]),
    databaseBytes: counter("databaseBytes"),
    ...samplingHealth(value)
  };
}

function healthReason(value: unknown): HealthReason {
  const fields = record(value, "health reason");
  return {
    counter: oneOf(fields["counter"], HEALTH_COUNTERS, "health counter"),
    reason: text(fields["reason"], "health reason", 64),
    count: integer(fields["count"], "health reason count"),
    example: nullableText(fields["example"], "health example", 512)
  };
}

function writeCost(value: unknown): Health["writes"] {
  const fields = record(value, "write cost");
  return {
    ingestBatches: integer(fields["ingestBatches"], "ingest batches"),
    accepted: integer(fields["accepted"], "accepted invocations"),
    ingestRows: integer(fields["ingestRows"], "ingest rows written"),
    cleanupRows: integer(fields["cleanupRows"], "cleanup rows written")
  };
}

const IMPACT_STATES: readonly ImpactState[] = ["measured", "expired"];

function issueRef(value: unknown): IssueRef {
  const fields = record(value, "issue reference");
  return {
    fingerprint: text(fields["fingerprint"], "fingerprint", 64),
    name: text(fields["name"], "issue name", 128),
    operation: nullableText(fields["operation"], "issue operation", 64),
    frame: nullableText(fields["frame"], "issue frame", 1024),
    occurrences: integer(fields["occurrences"], "occurrences"),
    firstAtMs: integer(fields["firstAtMs"], "first seen")
  };
}

function versionStats(value: unknown): VersionStats {
  const fields = record(value, "version stats");
  return {
    version: text(fields["version"], "version", 64),
    label: nullableText(fields["label"], "version label", 128),
    introduced: bool(fields["introduced"], "introduced"),
    requests: integer(fields["requests"], "requests"),
    failed: integer(fields["failed"], "failed")
  };
}

export function decodeImpact(value: unknown, rolloutId: string): RolloutImpact {
  const fields = record(value, "rollout impact");
  if (fields["rolloutId"] !== rolloutId) fail("rollout id mismatch");
  return {
    rolloutId,
    atMs: integer(fields["atMs"], "rollout time"),
    previousRolloutId: nullableText(fields["previousRolloutId"], "previous rollout", 64),
    introduced: list(fields["introduced"], 4, item => text(item, "introduced version", 64), "introduced"),
    state: oneOf(fields["state"], IMPACT_STATES, "impact state"),
    baselineMs: integer(fields["baselineMs"], "baseline"),
    newIssues: list(fields["newIssues"], 50, issueRef, "new issues"),
    regressions: list(fields["regressions"], 50, issueRef, "regressions"),
    versions: list(fields["versions"], 8, versionStats, "versions"),
    routes: list(fields["routes"], 20, routeComparison, "route comparisons"),
    ...withSampling(value)
  };
}

function routeComparison(value: unknown): RouteComparison {
  const fields = record(value, "route comparison");
  return {
    stage: oneOf(fields["stage"], STAGES, "route stage"),
    label: text(fields["label"], "route label", 128),
    versions: list(fields["versions"], 8, routeVersionStats, "route versions")
  };
}

function routeVersionStats(value: unknown): RouteVersionStats {
  const fields = record(value, "route version");
  const measure = (key: string) => nullableMeasure(fields[key], key);
  return {
    version: text(fields["version"], "version", 64),
    requests: integer(fields["requests"], "requests"),
    cpuMeanMs: measure("cpuMeanMs"), cpuStdErrMs: measure("cpuStdErrMs"), p50CpuMs: measure("p50CpuMs"), p95CpuMs: measure("p95CpuMs"),
    p50WallMs: measure("p50WallMs"), p95WallMs: measure("p95WallMs")
  };
}

function routeStats(value: unknown): RouteStats {
  const fields = record(value, "route stats");
  const ms = (key: string) => integer(fields[key], key);
  const nullableMs = (key: string) => fields[key] === null ? null : ms(key);
  if (fields["unmeasured"] !== undefined && fields["unmeasured"] !== "sampled-out") fail("route stats unmeasured is not a known reason");
  return {
    label: text(fields["label"], "route label", 128),
    requests: ms("requests"), failed: ms("failed"), cpuMs: ms("cpuMs"),
    p50WallMs: nullableMs("p50WallMs"), p95WallMs: nullableMs("p95WallMs"), p99WallMs: nullableMs("p99WallMs"), p50CpuMs: nullableMs("p50CpuMs"), p95CpuMs: nullableMs("p95CpuMs"),
    ...(fields["observed"] === undefined ? {} : { observed: ms("observed") }),
    ...(fields["unmeasured"] === "sampled-out" ? { unmeasured: "sampled-out" as const } : {})
  };
}

function objectMethodStats(value: unknown): ObjectMethodStats {
  const fields = record(value, "object method stats");
  const ms = (key: string) => integer(fields[key], key);
  return {
    label: text(fields["label"], "object method label", 128),
    requests: ms("requests"), failed: ms("failed"), cpuMs: ms("cpuMs"), wallMs: ms("wallMs"), p50WallMs: ms("p50WallMs"), p95WallMs: ms("p95WallMs")
  };
}

function heatmap(value: unknown): Heatmap {
  const fields = record(value, "heatmap");
  const edges = list(fields["edges"], 16, item => integer(item, "edge"), "edges");
  return {
    fromMs: integer(fields["fromMs"], "heatmap start"),
    bucketMs: integer(fields["bucketMs"], "bucket"),
    edges,
    cells: list(fields["cells"], 120, row => list(row, edges.length + 1, item => integer(item, "cell"), "cell row"), "cells"),
    failed: list(fields["failed"], 120, item => integer(item, "failed"), "failed"),
    p95WallMs: list(fields["p95WallMs"], 120, item => nullableInteger(item, "p95"), "p95")
  };
}

export function decodeObjectMethods(value: unknown): ObjectMethods {
  const fields = record(value, "object methods");
  return {
    fromMs: integer(fields["fromMs"], "from"),
    toMs: integer(fields["toMs"], "to"),
    methods: list(fields["methods"], 64, objectMethodStats, "object methods"),
    ...withSampling(value)
  };
}

export function decodeExploration(value: unknown): Exploration {
  const fields = record(value, "exploration");
  return {
    fromMs: integer(fields["fromMs"], "from"),
    toMs: integer(fields["toMs"], "to"),
    route: nullableText(fields["route"], "route", 128),
    routes: list(fields["routes"], 64, routeStats, "routes"),
    heatmap: heatmap(fields["heatmap"]),
    ...withSampling(value)
  };
}

const WORK_FIELD_NAMES: readonly OperationWorkField[] = [
  "received", "persisted", "duplicate", "rejectedInvalidSample", "rejectedTooOld", "rejectedConflict", "inputBytes",
  "points", "cells", "outputBytes", "cacheHit304", "cacheRebuilt",
  "runs", "metricRows", "hourRollups", "upstreamQueries", "expired", "backlogRemaining"
];

const MAX_WINDOW_ROWS = 200_000;

function operationWindowRow(value: unknown): OperationWindowRow {
  const fields = record(value, "operation row");
  const work = record(fields["work"], "operation work");
  const count = (key: string) => integer(fields[key], key);
  return {
    bucketAt: count("bucketAt"), version: text(fields["version"], "version", 36), operation: oneOf(fields["operation"], OPERATION_IDS, "operation"),
    workloadClass: text(fields["workloadClass"], "workload class", 128),
    count: count("count"), failed: count("failed"), cpuMsSum: count("cpuMsSum"), wallMsSum: count("wallMsSum"),
    rowsRead: count("rowsRead"), rowsWritten: count("rowsWritten"), statements: count("statements"),
    lagCount: count("lagCount"), lagMsMax: count("lagMsMax"), lagMsSum: count("lagMsSum"),
    work: Object.fromEntries(WORK_FIELD_NAMES.map(name => [name, integer(work[name], name)])) as OperationWorkTotals
  };
}

function outcomeWindowRow(value: unknown): OutcomeWindowRow {
  const fields = record(value, "outcome row");
  const count = (key: string) => integer(fields[key], key);
  return {
    bucketAt: count("bucketAt"), version: text(fields["version"], "version", 36), stage: oneOf(fields["stage"], ["worker", "object", "unknown"] as const, "stage"),
    outcome: oneOf(fields["outcome"], OUTCOME_CLASSES, "outcome"), count: count("count"),
    lagCount: count("lagCount"), lagMsMax: count("lagMsMax"), lagMsSum: count("lagMsSum"), filterRevision: count("filterRevision")
  };
}

function invocationWindowRow(value: unknown): InvocationWindowRow {
  const fields = record(value, "invocation row");
  return { bucketAt: integer(fields["bucketAt"], "bucketAt"), version: text(fields["version"], "version", 36), stage: oneOf(fields["stage"], ["worker", "object"] as const, "stage"), count: integer(fields["count"], "count") };
}

function countedRoute(value: unknown): CountedRoute {
  const fields = record(value, "counted route");
  const operation = text(fields["operation"], "counted operation", 64);
  if (operation !== "" && !OPERATION.test(operation)) fail("counted operation");
  const count = integer(fields["count"], "counted count");
  const failed = integer(fields["failed"], "counted failed");
  if (failed > count) fail("counted failed");
  const summary = (key: keyof SummaryTotals) => integer(fields[key], `counted ${key}`);
  const rowAccounts = summary("rowAccounts");
  const workLagCount = summary("workLagCount");
  if (rowAccounts > count) fail("counted rowAccounts");
  if (workLagCount > count) fail("counted workLagCount");
  return {
    version: text(fields["version"], "version", 36), stage: oneOf(fields["stage"], ["worker", "object"] as const, "stage"), route: text(fields["route"], "counted route label", MAX_LABEL_BYTES),
    operation, count, failed, cpuMsSum: integer(fields["cpuMsSum"], "counted cpu"), wallMsSum: integer(fields["wallMsSum"], "counted wall"),
    rowAccounts, rowsRead: summary("rowsRead"), rowsWritten: summary("rowsWritten"), statements: summary("statements"),
    workLagCount, workLagMsMax: summary("workLagMsMax"), workLagMsSum: summary("workLagMsSum")
  };
}

function lagTotals(value: unknown): LagTotals {
  const fields = record(value, "lag");
  return { count: integer(fields["count"], "lag count"), maxMs: integer(fields["maxMs"], "lag max"), sumMs: integer(fields["sumMs"], "lag sum") };
}

export function decodeStatsWindow(value: unknown): StatsWindow {
  const fields = record(value, "stats window");
  const lag = record(fields["lag"], "lag");
  const fromMs = integer(fields["fromMs"], "from");
  const toMs = integer(fields["toMs"], "to");
  if (toMs <= fromMs) fail("window bounds");
  return {
    fromMs, toMs, bucketMs: integer(fields["bucketMs"], "bucket"),
    operation: fields["operation"] === null ? null : oneOf(fields["operation"], OPERATION_IDS, "operation"),
    workloadClass: nullableText(fields["workloadClass"], "workload class", 128),
    filterRevision: integer(fields["filterRevision"], "filter revision"),
    operations: list(fields["operations"], MAX_WINDOW_ROWS, operationWindowRow, "operations"),
    outcomes: list(fields["outcomes"], MAX_WINDOW_ROWS, outcomeWindowRow, "outcomes"),
    invocations: list(fields["invocations"], MAX_WINDOW_ROWS, invocationWindowRow, "invocations"),
    lag: { operations: lagTotals(lag["operations"]), outcomes: lagTotals(lag["outcomes"]) },
    ...(fields["counts"] === undefined ? {} : { counts: list(fields["counts"], MAX_WINDOW_ROWS, countedRoute, "counts") }),
    ...withSampling(value)
  };
}

function measure(value: unknown, what: string): number {
  if (typeof value !== "number" || !Number.isFinite(value) || value < 0) refuse(value, what);
  return value;
}

export const MAX_EXTERNAL_OPERATIONS = 1000;

function frameCoverage(value: unknown): NonNullable<ExternalOperationsWindow["frames"]> {
  const fields = record(value, "external frame coverage");
  const status = oneOf(fields["status"], ["legacy", "complete", "incomplete", "overflow", "sampled-unframed", "mixed"] as const, "external frame coverage status");
  const overflow = fields["overflow"];
  const totals = fields["totals"];
  return {
    status,
    complete: bool(fields["complete"], "external frame coverage complete"),
    gaps: list(fields["gaps"], 256, gap => text(gap, "external frame coverage gap", 1024), "external frame coverage gaps"),
    frames: integer(fields["frames"], "external frame count"),
    lifetimes: integer(fields["lifetimes"], "external frame lifetimes"),
    totals: totals === null ? null : (() => {
      const row = record(totals, "external frame totals");
      return { operations: integer(row["operations"], "external frame operations"), successes: integer(row["successes"], "external frame successes"), failures: integer(row["failures"], "external frame failures") };
    })(),
    overflow: overflow === null ? null : (() => {
      const row = record(overflow, "external frame overflow");
      return { series: integer(row["series"], "external frame overflow series"), count: integer(row["count"], "external frame overflow count"), failed: integer(row["failed"], "external frame overflow failed") };
    })(),
    operations: list(fields["operations"], MAX_EXTERNAL_OPERATIONS, item => {
      const row = record(item, "external frame operation");
      return {
        operation: text(row["operation"], "external frame operation name", 64),
        events: integer(row["events"], "external frame operation events"),
        failed: integer(row["failed"], "external frame operation failures"),
        durationMsSum: measure(row["durationMsSum"], "external frame operation duration sum"),
        durationMsMax: measure(row["durationMsMax"], "external frame operation duration max"),
        firstAtMs: integer(row["firstAtMs"], "external frame operation first event"),
        lastAtMs: integer(row["lastAtMs"], "external frame operation last event")
      };
    }, "external frame operations"),
    firstAtMs: nullableInteger(fields["firstAtMs"], "external frame first"),
    lastToMs: nullableInteger(fields["lastToMs"], "external frame last")
  };
}

const MAX_PRODUCER_RECORDS = 16;

export function decodeExternalProducers(value: unknown): ExternalProducers {
  const fields = record(value, "external producers");
  return {
    producers: list(fields["producers"], MAX_PRODUCER_RECORDS, item => {
      const row = record(item, "external producer");
      const name = text(row["name"], "external producer name", 64);
      const version = text(row["version"], "external producer version", 64);
      if (!PRODUCER_PACKAGE_NAME.test(name) || !PRODUCER_PACKAGE_VERSION.test(version)) fail("external producer identity");
      return { name, version, lastSeenAtMs: integer(row["lastSeenAtMs"], "external producer last seen") };
    }, "external producers")
  };
}

const INCIDENT_STATES: readonly IncidentState[] = ["incident", "silent", "insufficient-coverage", "cancelling", "unknown", "stopped", "idle", "ok"];
const OPERATION_INCIDENT_STATES: readonly OperationIncidentState[] = ["failing", "unproven", "cancelling", "insufficient", "clear"];
const PRODUCERS_STATES: readonly ProducersState[] = ["reporting", "silent", "stopped", "unknown"];
const INCIDENT_SOURCES: readonly IncidentSource[] = ["frames", "rollups", "mixed"];

function failureShare(fields: Fields, what: string): FailureShare {
  return { events: integer(fields["events"], `${what} events`), failed: integer(fields["failed"], `${what} failed`), cancelled: integer(fields["cancelled"], `${what} cancelled`), share: measure(fields["share"], `${what} share`), cancelledShare: measure(fields["cancelledShare"], `${what} cancelled share`) };
}

const COVERAGE_STATES: readonly ProducerCoverageState[] = ["sufficient", "insufficient", "unknown"];
const COVERAGE_BASES: readonly ProducerCoverageBasis[] = ["declared", "previous-window", "recent-lifetimes"];

function silentProducers(value: unknown): SilentProducer[] {
  return list(value, MAX_SILENT_PRODUCERS, item => {
    const row = record(item, "silent producer");
    return { id: text(row["id"], "silent producer id", 64), startedAtMs: integer(row["startedAtMs"], "silent producer start"), lastReportedMs: integer(row["lastReportedMs"], "silent producer last report"), silentMs: integer(row["silentMs"], "silent producer time") };
  }, "silent producers");
}

export function decodeProducerCoverage(value: unknown): ProducerCoverage {
  const fields = record(value, "producer coverage");
  const missing = record(fields["missing"], "missing producers");
  return {
    state: oneOf(fields["state"], COVERAGE_STATES, "producer coverage state"),
    reason: text(fields["reason"], "producer coverage reason"),
    fromMs: integer(fields["fromMs"], "producer coverage from"),
    toMs: integer(fields["toMs"], "producer coverage to"),
    expected: nullableInteger(fields["expected"], "expected producers"),
    basis: fields["basis"] === null ? null : oneOf(fields["basis"], COVERAGE_BASES, "producer coverage basis"),
    reported: integer(fields["reported"], "reported producers"),
    unframed: integer(fields["unframed"], "unframed producers"),
    missing: { count: integer(missing["count"], "missing producer count"), unidentified: integer(missing["unidentified"], "unidentified producers"), producers: silentProducers(missing["producers"]) }
  };
}

export function decodeIncident(value: unknown): IncidentRead {
  const fields = record(value, "incident");
  const rule = record(fields["rule"], "incident rule");
  const producers = record(fields["producers"], "incident producers");
  const span = (item: Fields, what: string) => ({ fromMs: integer(item["fromMs"], `${what} from`), toMs: integer(item["toMs"], `${what} to`) });
  return {
    state: oneOf(fields["state"], INCIDENT_STATES, "incident state"),
    reason: text(fields["reason"], "incident reason"),
    atMs: integer(fields["atMs"], "incident time"),
    ...span(fields, "incident"),
    rule: Object.fromEntries(Object.keys(INCIDENT_RULE).map(key => [key, measure(rule[key], `incident rule ${key}`)])) as IncidentRead["rule"],
    operations: list(fields["operations"], MAX_INCIDENT_OPERATIONS, item => {
      const row = record(item, "incident operation");
      const current = record(row["current"], "incident current window");
      const baseline = row["baseline"] === null ? null : record(row["baseline"], "incident baseline");
      const cancellationBaseline = row["cancellationBaseline"] === null ? null : record(row["cancellationBaseline"], "incident cancellation baseline");
      const since = row["sinceOnset"] === null ? null : record(row["sinceOnset"], "incident onset");
      return {
        operation: text(row["operation"], "incident operation name", 64),
        state: oneOf(row["state"], OPERATION_INCIDENT_STATES, "incident operation state"),
        reason: text(row["reason"], "incident operation reason"),
        source: oneOf(row["source"], INCIDENT_SOURCES, "incident source"),
        current: { ...span(current, "incident current window"), ...failureShare(current, "incident current window") },
        baseline: baseline === null ? null : { ...span(baseline, "incident baseline"), ...failureShare(baseline, "incident baseline"), hours: integer(baseline["hours"], "incident baseline hours") },
        threshold: nullableMeasure(row["threshold"], "incident threshold"),
        sinceOnset: since === null ? null : {
          ...failureShare(since, "incident onset"), onsetMs: integer(since["onsetMs"], "incident onset time"),
          durationMs: integer(since["durationMs"], "incident duration"), badMinutes: integer(since["badMinutes"], "incident bad minutes")
        },
        cancellationRise: bool(row["cancellationRise"], "incident cancellation rise"),
        cancellationBaseline: cancellationBaseline === null ? null : { ...span(cancellationBaseline, "incident cancellation baseline"), ...failureShare(cancellationBaseline, "incident cancellation baseline"), hours: integer(cancellationBaseline["hours"], "incident cancellation baseline hours") },
        cancellationThreshold: nullableMeasure(row["cancellationThreshold"], "incident cancellation threshold")
      };
    }, "incident operations"),
    moreOperations: bool(fields["moreOperations"], "incident more operations"),
    producers: {
      state: oneOf(producers["state"], PRODUCERS_STATES, "incident producers state"),
      reporting: integer(producers["reporting"], "reporting producers"),
      stopped: integer(producers["stopped"], "stopped producers"),
      silentCount: integer(producers["silentCount"], "silent producer count"),
      expected: nullableInteger(producers["expected"], "incident producers expected"),
      silent: silentProducers(producers["silent"])
    },
    coverage: fields["coverage"] == null ? null : decodeProducerCoverage(fields["coverage"]),
    gaps: list(fields["gaps"], 8, item => text(item, "incident gap"), "incident gaps"),
    notDetected: text(fields["notDetected"], "incident blind spot")
  };
}

/** One non-empty bucket of an application summary; empty buckets are not sent. */
export interface ApplicationBucket {
  readonly atMs: number;
  readonly events: number;
  readonly failed: number;
  readonly cancelled: number;
  readonly status5xx: number;
}

export interface ApplicationBuckets {
  readonly fromMs: number;
  readonly toMs: number;
  readonly stepMs: number;
  readonly items: readonly ApplicationBucket[];
}

export function decodeApplicationBuckets(value: unknown): ApplicationBuckets {
  const fields = record(value, "application summary");
  const fromMs = integer(fields["fromMs"], "application summary from");
  const toMs = integer(fields["toMs"], "application summary to");
  const stepMs = integer(fields["stepMs"], "application summary step");
  if (fromMs >= toMs || stepMs === 0) fail("application summary window");
  const items = list(fields["buckets"], MAX_SUMMARY_BUCKETS, item => {
    const row = record(item, "application bucket");
    const atMs = integer(row["atMs"], "application bucket time");
    if (atMs < fromMs || atMs >= toMs) fail("application bucket outside its window");
    return { atMs, events: integer(row["events"], "application bucket events"), failed: integer(row["failed"], "application bucket failed"), cancelled: integer(row["cancelled"], "application bucket cancelled"), status5xx: integer(row["status5xx"], "application bucket 5xx") };
  }, "application buckets");
  return { fromMs, toMs, stepMs, items };
}

export function decodeExternalOperations(value: unknown): ExternalOperationsWindow {
  const fields = record(value, "external operations");
  return {
    fromMs: integer(fields["fromMs"], "external operations from"),
    toMs: integer(fields["toMs"], "external operations to"),
    operations: list(fields["operations"], MAX_EXTERNAL_OPERATIONS, item => {
      const row = record(item, "external operation");
      return {
        operation: text(row["operation"], "external operation name", 64),
        events: integer(row["events"], "external operation events"),
        failed: integer(row["failed"], "external operation failures"),
        durationMsSum: measure(row["durationMsSum"], "external operation duration sum"),
        durationMsMax: measure(row["durationMsMax"], "external operation duration max"),
        firstAtMs: integer(row["firstAtMs"], "external operation first event"),
        lastAtMs: integer(row["lastAtMs"], "external operation last event")
      };
    }, "external operations"),
    ...(fields["frames"] === undefined ? {} : { frames: frameCoverage(fields["frames"]) })
  };
}

function workloadMeasures(value: unknown): WorkloadMeasures {
  const fields = record(value, "workload measures");
  const durations = record(fields["durations"], "workload durations");
  return {
    events: integer(fields["events"], "workload events"),
    ok: integer(fields["ok"], "workload successes"),
    outcomes: list(fields["outcomes"], MAX_WORKLOAD_OUTCOMES, item => {
      const row = record(item, "workload outcome");
      return { outcome: text(row["outcome"], "workload outcome", 32), events: integer(row["events"], "workload outcome events") };
    }, "workload outcomes"),
    moreOutcomes: fields["moreOutcomes"] === true,
    durations: {
      known: integer(durations["known"], "known durations"), unknown: integer(durations["unknown"], "unknown durations"),
      medianMs: nullableInteger(durations["medianMs"], "median duration"), p95Ms: nullableInteger(durations["p95Ms"], "p95 duration"), maxMs: nullableInteger(durations["maxMs"], "longest duration")
    },
    firstAtMs: integer(fields["firstAtMs"], "first workload"),
    lastAtMs: integer(fields["lastAtMs"], "last workload"),
    lastReceivedAtMs: integer(fields["lastReceivedAtMs"], "last workload receipt")
  };
}

export function decodeWorkloads(value: unknown, by: WorkloadGrouping): WorkloadRead {
  const fields = record(value, "workloads");
  if (fields["by"] !== by || fields["provenance"] !== PROVENANCE) fail("workload grouping");
  return {
    provenance: PROVENANCE, by,
    fromMs: integer(fields["fromMs"], "workloads from"),
    toMs: integer(fields["toMs"], "workloads to"),
    requestedFromMs: integer(fields["requestedFromMs"], "workloads requested from"),
    sampled: fields["sampled"] === true,
    totals: fields["totals"] === null ? null : workloadMeasures(fields["totals"]),
    groups: list(fields["groups"], MAX_WORKLOAD_GROUPS, item => ({ key: nullableText(record(item, "workload group")["key"], "workload group key", 128), ...workloadMeasures(item) }), "workload groups"),
    groupCount: integer(fields["groupCount"], "workload group count"),
    releases: list(fields["releases"], MAX_WORKLOAD_RELEASES, item => {
      const row = record(item, "workload release");
      return { release: text(row["release"], "workload release", 64), events: integer(row["events"], "workload release events") };
    }, "workload releases"),
    releaseCount: integer(fields["releaseCount"], "workload release count")
  };
}
