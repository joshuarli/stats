import { INFRA_SERVICE } from "../../../../packages/infra-collector/src/contract.ts";
import { PLATFORM_SERVICE } from "../../../../packages/platform-bridge/src/contract.ts";
import { constantTimeEqual, generateToken, tokenHash } from "../../auth.ts";
import { annotation, DEPLOYMENT_RETENTION_MS, type Deployment, type DeploymentHistory, type LatestDeployment } from "../../deployments/model.ts";
import { SERVICE_NAME } from "../../protocol.ts";
import type { SqlDatabase } from "../sql.ts";
import type { ServiceProbeResult } from "../../projects/service-probes.ts";

export const MAX_MARKER_BODY_BYTES = 8192;
export const MAX_SERVICE_BODY_BYTES = 8192;
/** Hosts of one service that are not retired. */
const MAX_SERVICE_HOSTS = 64;
/** Every host one service lists, retired ones included: as many as an update of `hostIds` fits in MAX_SERVICE_BODY_BYTES. */
export const MAX_LISTED_HOSTS = 200;
const HOST_LIST_RULE = `hostIds must be 1-${MAX_LISTED_HOSTS} distinct host ids, of which at most ${MAX_SERVICE_HOSTS} are not retired`;
export const MAX_EXPECTED_PRODUCERS = 256;
const MAX_HEALTH_URL_LENGTH = 2048;
const MAX_MARKER_MESSAGE_LENGTH = 1000;
export const MARKERS_LISTED = 1000;
export const HOST_ID = /^h_[0-9a-f]{32}$/u;
const UNIT = /^[A-Za-z0-9][A-Za-z0-9._@-]{0,127}$/u;
export const MARKER_ID = /^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$/u;
export const MARKER_VERSION = /^[A-Za-z0-9][A-Za-z0-9._:+-]{0,127}$/u;
export const serviceProbeOwner = (name: string): string => `service:${name}`;
const TAILNET_SUFFIX = ".ts.net";

export const SERVICE_STATEMENTS: readonly string[] = [
  `CREATE TABLE IF NOT EXISTS services (
  name TEXT PRIMARY KEY,
  token_hash TEXT NOT NULL,
  host_ids TEXT NOT NULL,
  health_url TEXT,
  unit TEXT,
  created_at_ms INTEGER NOT NULL
) STRICT`,
  `CREATE TABLE IF NOT EXISTS service_deployments (
  service TEXT NOT NULL,
  marker_id TEXT NOT NULL,
  id TEXT NOT NULL,
  at_ms INTEGER NOT NULL,
  host_ids TEXT NOT NULL,
  payload TEXT NOT NULL,
  PRIMARY KEY (service, marker_id)
) STRICT`,
  "CREATE INDEX IF NOT EXISTS service_deployments_by_time ON service_deployments (service, at_ms)",
  "CREATE INDEX IF NOT EXISTS service_deployments_by_expiry ON service_deployments (at_ms)"
];

/** A continuous service is expected to keep running. A finite one runs to an end, so silence says nothing about it. */
export const SERVICE_LIFECYCLES = ["continuous", "finite"] as const;
export type ServiceLifecycle = (typeof SERVICE_LIFECYCLES)[number];

export interface Service {
  readonly name: string;
  readonly hostIds: readonly string[];
  readonly healthUrl: string | null;
  readonly unit: string | null;
  readonly expectedProducers?: number;
  /** Omitted for a continuous service. */
  readonly lifecycle?: "finite";
  readonly createdAtMs: number;
  readonly latestDeployment?: LatestDeployment;
  readonly health?: ServiceHealth;
}

export type ServiceHealth =
  | { readonly status: "unprobed" }
  | { readonly status: "missing" }
  | ServiceProbeResult;

export interface ServiceMarker {
  readonly service: string;
  readonly markerId: string;
  readonly hostIds: readonly string[];
  readonly deployment: Deployment;
}

export interface ServiceMarkerHosts {
  readonly deploymentId: string;
  readonly markerId: string;
  readonly hostIds: readonly string[];
}

export interface ServiceDeploymentHistory extends DeploymentHistory {
  readonly markers: readonly ServiceMarkerHosts[];
}

export type ServiceProblem =
  | { readonly status: 400; readonly code: "invalid_request"; readonly message: string }
  | { readonly status: 401; readonly code: "unauthorized"; readonly message: string }
  | { readonly status: 404; readonly code: "not_found"; readonly message: string }
  | { readonly status: 409; readonly code: "conflict"; readonly message: string }
  | { readonly status: 413; readonly code: "too_large"; readonly message: string };

export type ServiceResult<T> = { readonly ok: true; readonly value: T } | ({ readonly ok: false } & ServiceProblem);

type ServiceRow = {
  readonly name: string;
  readonly token_hash: string;
  readonly ingest_token_hash: string | null;
  readonly host_ids: string;
  readonly health_url: string | null;
  readonly unit: string | null;
  readonly expected_producers: number | null;
  readonly lifecycle: ServiceLifecycle;
  readonly created_at_ms: number;
};

type MarkerRow = {
  readonly marker_id: string;
  readonly host_ids: string;
  readonly payload: string;
};

interface ServiceDefinition {
  readonly name: string;
  readonly hostIds: readonly string[];
  readonly healthUrl: string | null;
  readonly unit: string | null;
  readonly expectedProducers: number | null;
  readonly lifecycle: ServiceLifecycle;
}

const MARKER_FUTURE_SKEW_MS = 5 * 60_000;

interface MarkerRequest {
  readonly markerId: string;
  readonly version: string;
  readonly message: string | null;
  readonly hostIds: readonly string[];
  readonly atMs: number | null;
}

const SERVICE_KEYS = new Set(["name", "hostIds", "healthUrl", "unit", "expectedProducers", "lifecycle"]);
const MARKER_KEYS = new Set(["markerId", "version", "message", "hostIds", "atMs"]);

function invalid(message: string): { ok: false } & ServiceProblem {
  return { ok: false, status: 400, code: "invalid_request", message };
}

export function exactObject(value: unknown, keys: ReadonlySet<string>): Record<string, unknown> | null {
  if (typeof value !== "object" || value === null || Array.isArray(value)) return null;
  const record = value as Record<string, unknown>;
  return Object.keys(record).every(key => keys.has(key)) ? record : null;
}

function hostIdList(value: unknown, limit: number): readonly string[] | null {
  if (!Array.isArray(value) || value.length < 1 || value.length > limit) return null;
  if (!value.every((hostId): hostId is string => typeof hostId === "string" && HOST_ID.test(hostId))) return null;
  const sorted = [...value].sort();
  return new Set(sorted).size === sorted.length ? sorted : null;
}

function healthUrl(value: unknown): string | null | undefined {
  if (value === undefined || value === null) return null;
  if (typeof value !== "string" || value.length > MAX_HEALTH_URL_LENGTH) return undefined;
  let url: URL;
  try {
    url = new URL(value);
  } catch {
    return undefined;
  }
  if (url.username !== "" || url.password !== "" || url.hash !== "") return undefined;
  const tailnet = url.protocol === "http:" && (url.hostname.toLowerCase().endsWith(TAILNET_SUFFIX) || url.hostname === "127.0.0.1" || url.hostname === "[::1]" || url.hostname === "localhost");
  return url.protocol === "https:" || tailnet ? value : undefined;
}

function optionalMatch(value: unknown, pattern: RegExp): string | null | undefined {
  if (value === undefined || value === null) return null;
  return typeof value === "string" && pattern.test(value) ? value : undefined;
}

function expectedProducers(value: unknown): number | null | undefined {
  if (value === undefined || value === null) return null;
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 1 && value <= MAX_EXPECTED_PRODUCERS ? value : undefined;
}

const isLifecycle = (value: unknown): value is ServiceLifecycle => (SERVICE_LIFECYCLES as readonly unknown[]).includes(value);

const HEALTH_URL_RULE = "healthUrl must be an https URL, or an http URL on the tailnet or loopback, without credentials or fragment";
const FINITE_PRODUCERS_RULE = "a finite service ends by design, so it cannot have expectedProducers; clear it with null";

function parseDefinition(body: unknown): ServiceResult<ServiceDefinition> {
  const record = exactObject(body, SERVICE_KEYS);
  if (record === null) return invalid("body must be an object with name, hostIds, healthUrl, and optional unit, expectedProducers, and lifecycle");
  const name = record["name"];
  if (typeof name !== "string" || !SERVICE_NAME.test(name)) return invalid("name must be 1-32 lowercase letters, digits, or hyphens, starting with a letter");
  const hostIds = hostIdList(record["hostIds"], MAX_LISTED_HOSTS);
  if (hostIds === null) return invalid(HOST_LIST_RULE);
  const lifecycle = record["lifecycle"] ?? "continuous";
  if (!isLifecycle(lifecycle)) return invalid(`lifecycle must be ${SERVICE_LIFECYCLES.join(" or ")}`);
  const url = healthUrl(record["healthUrl"]);
  if (url === undefined || (url === null && lifecycle === "continuous")) return invalid(HEALTH_URL_RULE);
  const unit = optionalMatch(record["unit"], UNIT);
  if (unit === undefined) return invalid("unit must be 1-128 letters, digits, or ._@- starting with a letter or digit");
  const expected = expectedProducers(record["expectedProducers"]);
  if (expected === undefined) return invalid(`expectedProducers must be an integer from 1 to ${MAX_EXPECTED_PRODUCERS}, or null`);
  if (lifecycle === "finite" && expected !== null) return invalid(FINITE_PRODUCERS_RULE);
  return { ok: true, value: { name, hostIds, healthUrl: url, unit, expectedProducers: expected, lifecycle } };
}

function parseMarker(body: unknown, now: number): ServiceResult<MarkerRequest> {
  const record = exactObject(body, MARKER_KEYS);
  if (record === null) return invalid("body must be an object with markerId, version, hostIds, an optional message, and an optional atMs");
  const markerId = record["markerId"];
  if (typeof markerId !== "string" || !MARKER_ID.test(markerId)) return invalid("markerId must be 1-128 letters, digits, or ._:- starting with a letter or digit");
  const version = record["version"];
  if (typeof version !== "string" || !MARKER_VERSION.test(version)) return invalid("version must be 1-128 letters, digits, or ._:+- starting with a letter or digit");
  const message = record["message"];
  if (message !== undefined && message !== null && (typeof message !== "string" || message.length > MAX_MARKER_MESSAGE_LENGTH)) return invalid(`message must be at most ${MAX_MARKER_MESSAGE_LENGTH} characters`);
  const hostIds = hostIdList(record["hostIds"], MAX_SERVICE_HOSTS);
  if (hostIds === null) return invalid(`hostIds must be 1-${MAX_SERVICE_HOSTS} distinct host ids`);
  const rawAtMs = record["atMs"];
  let atMs: number | null = null;
  if (rawAtMs !== undefined) {
    if (typeof rawAtMs !== "number" || !Number.isSafeInteger(rawAtMs)) return invalid("atMs must be epoch milliseconds as a safe integer");
    if (rawAtMs < now - DEPLOYMENT_RETENTION_MS) return invalid("atMs is older than the 30-day marker retention");
    if (rawAtMs > now + MARKER_FUTURE_SKEW_MS) return invalid("atMs is more than 5 minutes in the future");
    atMs = rawAtMs;
  }
  return { ok: true, value: { markerId, version, message: annotation(message, MAX_MARKER_MESSAGE_LENGTH), hostIds, atMs } };
}

export function parseJson(text: string): unknown {
  try {
    return JSON.parse(text) as unknown;
  } catch {
    return undefined;
  }
}

function serviceOf(row: Pick<ServiceRow, "name" | "host_ids" | "health_url" | "unit" | "expected_producers" | "lifecycle" | "created_at_ms">): Service {
  return {
    name: row.name, hostIds: JSON.parse(row.host_ids) as string[], healthUrl: row.health_url, unit: row.unit,
    ...(row.expected_producers === null ? {} : { expectedProducers: row.expected_producers }), ...(row.lifecycle === "finite" ? { lifecycle: "finite" } : {}), createdAtMs: row.created_at_ms
  };
}

function serviceRow(sql: SqlDatabase, name: string): ServiceRow | undefined {
  return sql.rows<ServiceRow>("SELECT * FROM services WHERE name = ?", name)[0];
}

/** `listed` hosts already belong to the service: a retired one may stay, so its past work still joins its history. */
function hostRefusal(sql: SqlDatabase, hostIds: readonly string[], listed: ReadonlySet<string> = new Set()): string | null {
  let current = 0;
  for (const hostId of hostIds) {
    const host = sql.rows<{ revoked_at_ms: number | null; retired_at_ms: number | null }>("SELECT revoked_at_ms, retired_at_ms FROM hosts WHERE host_id = ?", hostId)[0];
    if (host === undefined || (host.retired_at_ms === null ? host.revoked_at_ms !== null : !listed.has(hostId))) return `host ${hostId} is unknown, revoked, or retired`;
    if (host.retired_at_ms === null) current += 1;
  }
  return current > MAX_SERVICE_HOSTS ? HOST_LIST_RULE : null;
}

async function markerDeploymentId(service: string, markerId: string): Promise<string> {
  const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(`service-marker\n${service}\n${markerId}`)));
  digest[6] = (digest[6]! & 0x0f) | 0x80;
  digest[8] = (digest[8]! & 0x3f) | 0x80;
  const hex = Array.from(digest.subarray(0, 16), byte => byte.toString(16).padStart(2, "0")).join("");
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20, 32)}`;
}

function sameMarker(stored: ServiceMarker, request: MarkerRequest): boolean {
  const version = stored.deployment.versions[0]?.id;
  return version === request.version && stored.deployment.message === request.message && stored.hostIds.join(",") === request.hostIds.join(",") && (request.atMs === null || stored.deployment.atMs === request.atMs);
}

function markerOf(service: string, row: MarkerRow): ServiceMarker {
  return { service, markerId: row.marker_id, hostIds: JSON.parse(row.host_ids) as string[], deployment: JSON.parse(row.payload) as Deployment };
}

export interface CreatedService extends Service {
  readonly deployToken: string;
  readonly ingestToken: string;
}

export async function createService(sql: SqlDatabase, text: string | null, now: number): Promise<ServiceResult<CreatedService>> {
  if (text === null) return { ok: false, status: 413, code: "too_large", message: "body exceeds the cap" };
  const parsed = parseDefinition(parseJson(text));
  if (!parsed.ok) return parsed;
  const definition = parsed.value;
  if (definition.name === PLATFORM_SERVICE || definition.name === INFRA_SERVICE) return invalid("this service name is reserved for runtime telemetry");
  const deployToken = generateToken();
  const ingestToken = generateToken();
  const deployHash = await tokenHash(deployToken);
  const ingestHash = await tokenHash(ingestToken);
  return sql.transaction((): ServiceResult<CreatedService> => {
    if (serviceRow(sql, definition.name) !== undefined) return { ok: false, status: 409, code: "conflict", message: "a service with this name exists" };
    const refusal = hostRefusal(sql, definition.hostIds);
    if (refusal !== null) return invalid(refusal);
    sql.run("INSERT INTO services (name, token_hash, ingest_token_hash, host_ids, health_url, unit, expected_producers, lifecycle, created_at_ms) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)", definition.name, deployHash, ingestHash, JSON.stringify(definition.hostIds), definition.healthUrl, definition.unit, definition.expectedProducers, definition.lifecycle, now);
    const created: Service = {
      name: definition.name, hostIds: definition.hostIds, healthUrl: definition.healthUrl, unit: definition.unit,
      ...(definition.expectedProducers === null ? {} : { expectedProducers: definition.expectedProducers }), ...(definition.lifecycle === "finite" ? { lifecycle: "finite" } : {}), createdAtMs: now
    };
    return { ok: true, value: { ...created, deployToken, ingestToken } };
  });
}

const UPDATE_KEYS = new Set(["hostIds", "healthUrl", "unit", "expectedProducers", "lifecycle"]);

export function updateService(sql: SqlDatabase, name: string, text: string | null): ServiceResult<Service> {
  if (text === null) return { ok: false, status: 413, code: "too_large", message: "body exceeds the cap" };
  const record = exactObject(parseJson(text), UPDATE_KEYS);
  if (record === null || Object.keys(record).length === 0) return invalid("body must be an object with at least one of hostIds, healthUrl, unit, expectedProducers, and lifecycle");
  const hostIds = record["hostIds"] === undefined ? undefined : hostIdList(record["hostIds"], MAX_LISTED_HOSTS);
  if (hostIds === null) return invalid(HOST_LIST_RULE);
  const url = "healthUrl" in record ? healthUrl(record["healthUrl"]) : null;
  if (url === undefined) return invalid(HEALTH_URL_RULE);
  const unit = "unit" in record ? optionalMatch(record["unit"], UNIT) : null;
  if (unit === undefined) return invalid("unit must be 1-128 letters, digits, or ._@- starting with a letter or digit, or null");
  const expected = "expectedProducers" in record ? expectedProducers(record["expectedProducers"]) : undefined;
  if (expected === undefined && "expectedProducers" in record) return invalid(`expectedProducers must be an integer from 1 to ${MAX_EXPECTED_PRODUCERS}, or null`);
  const lifecycle = record["lifecycle"];
  if (lifecycle !== undefined && !isLifecycle(lifecycle)) return invalid(`lifecycle must be ${SERVICE_LIFECYCLES.join(" or ")}`);
  return sql.transaction((): ServiceResult<Service> => {
    const row = serviceRow(sql, name);
    if (row === undefined) return { ok: false, status: 404, code: "not_found", message: "service not found" };
    if (hostIds !== undefined) {
      const refusal = hostRefusal(sql, hostIds, new Set(JSON.parse(row.host_ids) as string[]));
      if (refusal !== null) return invalid(refusal);
    }
    const next = {
      host_ids: hostIds === undefined ? row.host_ids : JSON.stringify(hostIds),
      health_url: "healthUrl" in record ? url : row.health_url,
      unit: "unit" in record ? unit : row.unit,
      expected_producers: expected === undefined ? row.expected_producers : expected,
      lifecycle: lifecycle ?? row.lifecycle
    };
    if (next.lifecycle === "finite" && next.expected_producers !== null) return invalid(FINITE_PRODUCERS_RULE);
    if (next.lifecycle === "continuous" && next.health_url === null && ("healthUrl" in record || lifecycle !== undefined)) return invalid(HEALTH_URL_RULE);
    sql.run("UPDATE services SET host_ids = ?, health_url = ?, unit = ?, expected_producers = ?, lifecycle = ? WHERE name = ?", next.host_ids, next.health_url, next.unit, next.expected_producers, next.lifecycle, name);
    if (next.health_url !== row.health_url) {
      sql.run("DELETE FROM service_probe_results WHERE service = ?", name);
      sql.run("DELETE FROM service_probe_transitions WHERE service = ?", name);
    }
    return { ok: true, value: serviceOf({ ...row, ...next }) };
  });
}

export function listServices(sql: SqlDatabase): Service[] {
  return sql.rows<ServiceRow>("SELECT * FROM services ORDER BY name").map(serviceOf);
}

function serviceHealth(sql: SqlDatabase, service: Service): ServiceHealth {
  if (service.healthUrl === null) return { status: service.lifecycle === "finite" ? "unprobed" : "missing" };
  const row = sql.rows<{ status: ServiceProbeResult["status"]; http_status: number | null; latency_ms: number; at_ms: number; checks: string; reason: string | null }>("SELECT status, http_status, latency_ms, at_ms, checks, reason FROM service_probe_results WHERE service = ?", service.name)[0];
  if (row === undefined) return { status: "unprobed" };
  return { status: row.status, httpStatus: row.http_status, ms: row.latency_ms, atMs: row.at_ms, checks: JSON.parse(row.checks) as ServiceProbeResult["checks"], reason: row.reason };
}

export function listServicesWithDeployments(sql: SqlDatabase, now: number, onError: (error: unknown) => void): Service[] {
  const rows = sql.rows<Pick<ServiceRow, "name" | "host_ids" | "health_url" | "unit" | "expected_producers" | "lifecycle" | "created_at_ms"> & { payload: string | null }>(
    `SELECT name, host_ids, health_url, unit, expected_producers, lifecycle, created_at_ms,
      (SELECT payload FROM service_deployments WHERE service = services.name AND at_ms >= ? ORDER BY at_ms DESC, rowid DESC LIMIT 1) AS payload
    FROM services ORDER BY name`, now - DEPLOYMENT_RETENTION_MS,
  );
  return rows.map(row => {
    const service = serviceOf(row);
    const health = serviceHealth(sql, service);
    try {
      const latestDeployment: LatestDeployment = row.payload === null ? { status: "none" } : { status: "available", deployment: JSON.parse(row.payload) as Deployment, versions: [] };
      return { ...service, latestDeployment, health };
    } catch (error) {
      onError(error);
      return { ...service, latestDeployment: { status: "unavailable" }, health };
    }
  });
}

export function readService(sql: SqlDatabase, name: string): Service | null {
  const row = serviceRow(sql, name);
  if (row === undefined) return null;
  const service = serviceOf(row);
  return { ...service, health: serviceHealth(sql, service) };
}

async function authenticate(sql: SqlDatabase, name: string, token: string | null, column: "token_hash" | "ingest_token_hash"): Promise<boolean> {
  if (token === null) return false;
  const hash = await tokenHash(token);
  const stored = serviceRow(sql, name)?.[column] ?? null;
  return stored !== null && constantTimeEqual(stored, hash);
}

export function authenticateDeployToken(sql: SqlDatabase, name: string, token: string | null): Promise<boolean> {
  return authenticate(sql, name, token, "token_hash");
}

export function authenticateIngestToken(sql: SqlDatabase, name: string, token: string | null): Promise<boolean> {
  return authenticate(sql, name, token, "ingest_token_hash");
}

export async function rotateServiceDeployToken(sql: SqlDatabase, name: string): Promise<ServiceResult<{ readonly name: string; readonly deployToken: string }>> {
  if (serviceRow(sql, name) === undefined) return { ok: false, status: 404, code: "not_found", message: "service not found" };
  const deployToken = generateToken();
  sql.run("UPDATE services SET token_hash = ? WHERE name = ?", await tokenHash(deployToken), name);
  return { ok: true, value: { name, deployToken } };
}

export async function rotateServiceIngestToken(sql: SqlDatabase, name: string): Promise<ServiceResult<{ readonly name: string; readonly ingestToken: string }>> {
  if (serviceRow(sql, name) === undefined) return { ok: false, status: 404, code: "not_found", message: "service not found" };
  const ingestToken = generateToken();
  sql.run("UPDATE services SET ingest_token_hash = ? WHERE name = ?", await tokenHash(ingestToken), name);
  return { ok: true, value: { name, ingestToken } };
}

export function deleteService(sql: SqlDatabase, name: string): boolean {
  return sql.transaction(() => {
    if (serviceRow(sql, name) === undefined) return false;
    sql.run("DELETE FROM service_deployments WHERE service = ?", name);
    sql.run("DELETE FROM service_probe_results WHERE service = ?", name);
    sql.run("DELETE FROM service_probe_transitions WHERE service = ?", name);
    sql.run("DELETE FROM services WHERE name = ?", name);
    return true;
  });
}

export async function recordMarker(sql: SqlDatabase, name: string, text: string | null, now: number): Promise<ServiceResult<{ created: boolean; marker: ServiceMarker }>> {
  if (text === null) return { ok: false, status: 413, code: "too_large", message: "body exceeds the cap" };
  const parsed = parseMarker(parseJson(text), now);
  if (!parsed.ok) return parsed;
  const request = parsed.value;
  const id = await markerDeploymentId(name, request.markerId);
  return sql.transaction((): ServiceResult<{ created: boolean; marker: ServiceMarker }> => {
    const service = serviceRow(sql, name);
    if (service === undefined) return { ok: false, status: 401, code: "unauthorized", message: "deploy credential rejected" };
    const serviceHosts = new Set(JSON.parse(service.host_ids) as string[]);
    const foreign = request.hostIds.find(hostId => !serviceHosts.has(hostId));
    if (foreign !== undefined) return invalid(`host ${foreign} is not a host of this service`);
    const refusal = hostRefusal(sql, request.hostIds);
    if (refusal !== null) return invalid(refusal);
    const existing = sql.rows<MarkerRow>("SELECT marker_id, host_ids, payload FROM service_deployments WHERE service = ? AND marker_id = ?", name, request.markerId)[0];
    if (existing !== undefined) {
      const stored = markerOf(name, existing);
      return sameMarker(stored, request) ? { ok: true, value: { created: false, marker: stored } } : { ok: false, status: 409, code: "conflict", message: "this markerId was recorded with different content" };
    }
    const deployment: Deployment = { id, atMs: request.atMs ?? now, source: "marker", message: request.message, versions: [{ id: request.version, percentage: 100 }], deferred: false };
    sql.run("INSERT INTO service_deployments (service, marker_id, id, at_ms, host_ids, payload) VALUES (?, ?, ?, ?, ?, ?)", name, request.markerId, id, now, JSON.stringify(request.hostIds), JSON.stringify(deployment));
    return { ok: true, value: { created: true, marker: { service: name, markerId: request.markerId, hostIds: request.hostIds, deployment } } };
  });
}

export function readServiceDeployments(sql: SqlDatabase, service: Service, now: number): ServiceDeploymentHistory {
  const markers = sql.rows<MarkerRow>(
    "SELECT marker_id, host_ids, payload FROM service_deployments WHERE service = ? AND at_ms >= ? ORDER BY at_ms DESC, rowid DESC LIMIT ?",
    service.name, now - DEPLOYMENT_RETENTION_MS, MARKERS_LISTED
  ).map(row => markerOf(service.name, row));
  return {
    projectId: service.name, worker: service.name, enabled: true, sync: null, versions: [],
    deployments: markers.map(marker => marker.deployment),
    markers: markers.map(marker => ({ deploymentId: marker.deployment.id, markerId: marker.markerId, hostIds: marker.hostIds }))
  };
}

export function purgeServiceDeployments(sql: SqlDatabase, now: number): void {
  sql.run("DELETE FROM service_deployments WHERE rowid IN (SELECT rowid FROM service_deployments WHERE at_ms < ? LIMIT 1000)", now - DEPLOYMENT_RETENTION_MS);
}
