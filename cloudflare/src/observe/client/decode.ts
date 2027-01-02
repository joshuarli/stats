import type { ExternalOperationsWindow, IssueState, IssueSummary, Occurrence, Page } from "../core/store.ts";
import type { StackFrame } from "../core/stack.ts";
import { INCIDENT_RULE, MAX_INCIDENT_OPERATIONS, MAX_SILENT_PRODUCERS, MAX_SUMMARY_BUCKETS } from "../core/limits.ts";
import { OCCURRENCE_SOURCES } from "../core/model.ts";
import type { FailureShare, IncidentRead, IncidentSource, IncidentState, OperationIncidentState, ProducersState, SilentProducer } from "../application/incident-model.ts";
import type { ProducerCoverage, ProducerCoverageBasis, ProducerCoverageState } from "../application/producer-coverage.ts";
import { MAX_WORKLOAD_GROUPS, MAX_WORKLOAD_OUTCOMES, MAX_WORKLOAD_RELEASES, PRODUCER_PACKAGE_NAME, PRODUCER_PACKAGE_VERSION, PROVENANCE, type ExternalProducers, type WorkloadGrouping } from "../ingest/model.ts";
import type { WorkloadMeasures, WorkloadRead } from "../application/workloads.ts";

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

function page<T>(value: unknown, decode: (item: unknown) => T, what: string): Page<T> {
  const fields = record(value, what);
  return { items: list(fields["items"], 100, decode, `${what} items`), next: nullableText(fields["next"], `${what} cursor`, 128) };
}

const STATES: readonly IssueState[] = ["open", "resolved"];

function frame(value: unknown): StackFrame {
  const fields = record(value, "frame");
  return {
    fn: nullableText(fields["fn"], "frame function", 512), file: text(fields["file"], "frame file", 512), line: integer(fields["line"], "frame line"), column: integer(fields["column"], "frame column")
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
  };
}

export function decodeOccurrences(value: unknown): Page<Occurrence> {
  return page(value, occurrence, "occurrences");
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
