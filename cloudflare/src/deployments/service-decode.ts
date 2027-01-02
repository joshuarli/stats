import { HOST_ID, MARKER_ID, MARKER_VERSION, MAX_EXPECTED_PRODUCERS, MAX_LISTED_HOSTS, type Service, type ServiceHealth, type ServiceDeploymentHistory, type ServiceMarker } from "../core/installation/services.ts";
import { decodeProducerCoverage } from "../observe/client/decode.ts";
import { decodeDeploymentComparison, decodeMetric } from "./decode.ts";
import type { ComparisonWindow } from "./compare.ts";
import { SERVICE_LEVEL_METRICS, SERVICE_WORK_METRICS, SOURCE_NAMES, UNRECORDED_COVERAGE_EVIDENCE } from "./service-metrics.ts";
import type { ApplicationCoverage, ApplicationSuppression, ProducerCoverageComparison, ServiceComparison, SourceStatus, WorkBucket, WorkMeasurement, WorkSide, WindowCoverage, WorkSummary } from "./service-compare.ts";
import { UUID, annotation, record, type Deployment, type LatestDeployment } from "./model.ts";

function string(value: unknown, limit: number): string {
  if (typeof value !== "string" || value.length > limit) throw new Error("invalid service string");
  return value;
}

function nullableString(value: unknown, limit: number): string | null {
  return value === null ? null : string(value, limit);
}

function time(value: unknown): number {
  if (typeof value !== "number" || !Number.isSafeInteger(value) || value < 0 || value > 8.64e15) throw new Error("invalid service time");
  return value;
}

function list<T>(value: unknown, limit: number, decode: (item: unknown) => T): T[] {
  if (!Array.isArray(value) || value.length > limit) throw new Error("invalid service array");
  return value.map(decode);
}

function hostIds(value: unknown): string[] {
  return list(value, MAX_LISTED_HOSTS, item => {
    const id = string(item, 34);
    if (!HOST_ID.test(id)) throw new Error("invalid service host id");
    return id;
  });
}

function decodeMarkerDeployment(value: unknown): Deployment {
  const item = record(value);
  const id = string(item["id"], 36);
  if (!UUID.test(id)) throw new Error("invalid marker deployment id");
  const versions = list(item["versions"], 1, raw => {
    const version = record(raw);
    const versionId = string(version["id"], 128);
    if (!MARKER_VERSION.test(versionId) || version["percentage"] !== 100) throw new Error("invalid marker version");
    return { id: versionId, percentage: 100 };
  });
  if (versions.length !== 1 || item["source"] !== "marker" || item["deferred"] !== false) throw new Error("invalid marker deployment");
  return { id, atMs: time(item["atMs"]), source: "marker", message: annotation(nullableString(item["message"], 1000), 1000), versions, deferred: false };
}

export function decodeServiceMarker(value: unknown, service: string): ServiceMarker {
  const item = record(value);
  const markerId = string(item["markerId"], 128);
  if (item["service"] !== service || !MARKER_ID.test(markerId)) throw new Error("service marker mismatch");
  return { service, markerId, hostIds: hostIds(item["hostIds"]), deployment: decodeMarkerDeployment(item["deployment"]) };
}

function decodeLatestServiceDeployment(value: unknown): LatestDeployment | undefined {
  if (value === undefined) return undefined;
  try {
    const item = record(value);
    if (item["status"] === "none" || item["status"] === "unavailable") return { status: item["status"] };
    if (item["status"] !== "available" || !Array.isArray(item["versions"]) || item["versions"].length !== 0) throw new Error("invalid service deployment summary");
    return { status: "available", deployment: decodeMarkerDeployment(item["deployment"]), versions: [] };
  } catch { return { status: "unavailable" }; }
}

function decodeServiceHealth(value: unknown): ServiceHealth {
  const item = record(value);
  if (item["status"] === "unprobed" || item["status"] === "missing") return { status: item["status"] };
  if (item["status"] !== "ok" && item["status"] !== "degraded" && item["status"] !== "down") throw new Error("invalid service health");
  const ms = time(item["ms"]);
  const httpStatus = item["httpStatus"] === null ? null : time(item["httpStatus"]);
  const reason = nullableString(item["reason"], 256);
  const checks = list<{ name: string; status: "degraded" | "down" }>(item["checks"], 512, raw => {
    const check = record(raw);
    if (check["status"] !== "degraded" && check["status"] !== "down") throw new Error("invalid check status");
    return { name: string(check["name"], 4096), status: check["status"] };
  });
  return { status: item["status"], atMs: time(item["atMs"]), ms, httpStatus, reason, checks };
}

function expectedProducers(value: unknown): number {
  if (typeof value !== "number" || !Number.isSafeInteger(value) || value < 1 || value > MAX_EXPECTED_PRODUCERS) throw new Error("invalid service expected producers");
  return value;
}

export function decodeService(value: unknown): Service {
  const item = record(value);
  return {
    name: string(item["name"], 32),
    hostIds: hostIds(item["hostIds"]),
    healthUrl: nullableString(item["healthUrl"], 2048),
    unit: nullableString(item["unit"], 128),
    ...(item["expectedProducers"] === undefined ? {} : { expectedProducers: expectedProducers(item["expectedProducers"]) }),
    ...(item["lifecycle"] === "finite" ? { lifecycle: "finite" } : {}),
    createdAtMs: time(item["createdAtMs"]),
    ...(item["latestDeployment"] === undefined ? {} : { latestDeployment: decodeLatestServiceDeployment(item["latestDeployment"])! }),
    ...(item["health"] === undefined ? {} : { health: decodeServiceHealth(item["health"]) })
  };
}

export function decodeServices(value: unknown): Service[] {
  return list(record(value)["services"], 1000, decodeService);
}

export function decodeServiceDeploymentHistory(value: unknown, service: string): ServiceDeploymentHistory {
  const item = record(value);
  if (item["projectId"] !== service) throw new Error("service history mismatch");
  const deployments = list(item["deployments"], 1000, decodeMarkerDeployment);
  if (new Set(deployments.map(deployment => deployment.id)).size !== deployments.length) throw new Error("duplicate deployment");
  const markers = list(item["markers"], 1000, raw => {
    const marker = record(raw);
    const markerId = string(marker["markerId"], 128);
    if (!MARKER_ID.test(markerId)) throw new Error("invalid marker id");
    return { deploymentId: string(marker["deploymentId"], 36), markerId, hostIds: hostIds(marker["hostIds"]) };
  });
  const known = new Set(deployments.map(deployment => deployment.id));
  if (markers.length !== deployments.length || !markers.every(marker => known.has(marker.deploymentId))) throw new Error("service markers do not match deployments");
  return { projectId: service, worker: string(item["worker"], 63), enabled: true, sync: null, versions: [], deployments, markers };
}

function nullableNumber(value: unknown): number | null {
  return value === null ? null : numberValue(value);
}

function numberValue(value: unknown): number {
  if (typeof value !== "number" || !Number.isFinite(value)) throw new Error("invalid service number");
  return value;
}

function booleanValue(value: unknown): boolean {
  if (typeof value !== "boolean") throw new Error("invalid service boolean");
  return value;
}

function workBucket(value: unknown): WorkBucket {
  const item = record(value);
  return { atMs: time(item["atMs"]), successes: numberValue(item["successes"]), failures: numberValue(item["failures"]) };
}

function workMeasurement(value: unknown): WorkMeasurement {
  const item = record(value);
  return {
    key: string(item["key"], 32),
    total: numberValue(item["total"]),
    complete: booleanValue(item["complete"]),
    durationPerUnitMs: nullableNumber(item["durationPerUnitMs"]),
    cpuPerUnit: nullableNumber(item["cpuPerUnit"]),
    ioPerUnit: nullableNumber(item["ioPerUnit"]),
    reason: nullableString(item["reason"], 1000)
  };
}

function workSide(value: unknown): WorkSide {
  const item = record(value);
  return {
    successes: numberValue(item["successes"]),
    failures: numberValue(item["failures"]),
    failureRate: nullableNumber(item["failureRate"]),
    meanDurationMs: nullableNumber(item["meanDurationMs"]),
    throughputPerMinute: nullableNumber(item["throughputPerMinute"]),
    work: list(item["work"], MAX_WORK_KEYS, workMeasurement),
    buckets: list(item["buckets"], 10_000, workBucket)
  };
}

function workSummary(value: unknown): WorkSummary {
  const item = record(value);
  return { operation: string(item["operation"], 64), before: workSide(item["before"]), after: workSide(item["after"]) };
}

function windowCoverage(value: unknown): WindowCoverage {
  const item = record(value);
  const completeness = item["completeness"];
  if (completeness !== "unproven" && completeness !== "gaps-observed" && completeness !== "complete") throw new Error("invalid application completeness");
  const unrecorded = list(item["unrecorded"], UNRECORDED_COVERAGE_EVIDENCE.length, raw => {
    const known = UNRECORDED_COVERAGE_EVIDENCE.find(entry => entry === raw);
    if (known === undefined) throw new Error("invalid unrecorded coverage evidence");
    return known;
  });
  return { buckets: numberValue(item["buckets"]), bucketsWithEvents: numberValue(item["bucketsWithEvents"]), emptyBucketsWhileUp: numberValue(item["emptyBucketsWhileUp"]), completeness, unrecorded };
}

function applicationCoverage(value: unknown): ApplicationCoverage | null {
  if (value === null) return null;
  const item = record(value);
  return { before: windowCoverage(item["before"]), after: windowCoverage(item["after"]) };
}

function applicationSuppression(value: unknown): ApplicationSuppression | null {
  if (value === null) return null;
  const item = record(value);
  const code = item["code"];
  if (code !== "application-truncated" && code !== "application-unavailable") throw new Error("invalid application suppression");
  return { code, detail: string(item["detail"], 200) };
}

const MAX_OPERATIONS = 64;
const MAX_WORK_KEYS = 16;

function producerCoverage(value: unknown): ProducerCoverageComparison | null {
  if (value == null) return null;
  const item = record(value);
  const limit = MAX_OPERATIONS * SERVICE_WORK_METRICS.reduce((total, metric) => total + (metric.needsWork ? 2 * MAX_WORK_KEYS : 1), 0);
  return { before: decodeProducerCoverage(item["before"]), after: decodeProducerCoverage(item["after"]), observed: list(item["observed"], limit, raw => decodeMetric(raw, 64)) };
}

export function decodeServiceComparison(value: unknown, deploymentId: string, window: ComparisonWindow): ServiceComparison {
  const item = record(value);
  const sources = list(item["sources"], SOURCE_NAMES.length, (raw): SourceStatus => {
    const source = record(raw);
    const name = SOURCE_NAMES.find(known => known === source["source"]);
    const status = source["status"];
    if (name === undefined || (status !== "available" && status !== "unavailable")) throw new Error("invalid service source");
    return { source: name, status, detail: string(source["detail"], 200) };
  });
  const work = item["work"] === undefined ? [] : list(item["work"], MAX_OPERATIONS, workSummary);
  const fixedMetrics = SERVICE_WORK_METRICS.filter(metric => !metric.needsWork).length;
  const perWorkMetrics = SERVICE_WORK_METRICS.filter(metric => metric.needsWork).length;
  const metricLimit = SERVICE_LEVEL_METRICS.length + work.reduce((total, operation) => total + fixedMetrics + new Set([...operation.before.work, ...operation.after.work].map(measurement => measurement.key)).size * perWorkMetrics, 0);
  const unitLimit = Math.max(32, ...work.flatMap(operation => [...operation.before.work, ...operation.after.work].map(measurement => `CPU-s/${measurement.key}`.length)));
  return { ...decodeDeploymentComparison(value, deploymentId, window, { metricLimit, unitLimit }), hostIds: hostIds(item["hostIds"]), sources, work, applicationSuppression: applicationSuppression(item["applicationSuppression"]), applicationCoverage: applicationCoverage(item["applicationCoverage"]), producerCoverage: producerCoverage(item["producerCoverage"]) };
}
