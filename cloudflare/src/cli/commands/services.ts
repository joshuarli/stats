import { HOST_ID, MARKER_ID, MARKER_VERSION, MAX_EXPECTED_PRODUCERS, type Service, type ServiceDeploymentHistory, type ServiceLifecycle, type ServiceMarker } from "../../core/installation/services.ts";
import { decodeService, decodeServiceDeploymentHistory, decodeServiceMarker, decodeServices } from "../../deployments/service-decode.ts";
import type { Deployment } from "../../deployments/model.ts";
import { credentialFileExists, credentialToken, prepareCredentialWrite, readCredentialJson, writeCredentialJson } from "../credential-file.ts";
import { authError, CommandError, EXIT, transportError, usageError } from "../exit.ts";
import { REQUEST_TIMEOUT_MS } from "../http.ts";
import { CGROUP_LABEL, cgroupStatus, decodeHostCgroupReport, type CgroupStatus, type HostCgroupReport } from "../../core/installation/service-cgroup.ts";
import { decodeHostServiceResources } from "../../core/installation/service-resources-model.ts";
import { decodeProbeTransitions, type ServiceProbeTransitions } from "../../core/installation/service-probe-history.ts";
import { RANGE_MS } from "../../limits.ts";
import { FINITE_COMPLETENESS } from "../../observe/core/limits.ts";
import type { IncidentRead, OperationIncident } from "../../observe/application/incident-model.ts";
import { decodeExternalProducers, decodeIncident } from "../../observe/client/decode.ts";
import type { ProducerPackageRecord } from "../../observe/ingest/model.ts";
import { defineCommand, type CommandContext } from "../registry.ts";
import { producerCoverageText, table, timeText } from "../text.ts";
import { newestFirst, PROJECT_ID, TEXT_ROWS } from "./deployments.ts";

const MARKER_MEDIA_TYPE = "application/json";
const MARKER_ID_PREFIX = "v-";
const MAX_MARKER_REPLY_BYTES = 64 * 1024;
const MAX_MESSAGE_CHARS = 1000;
const SERVICE_TOKEN = /^nft_[A-Za-z0-9_-]{43}$/u;
const AT_MS = /^[0-9]{1,15}$/u;
const UNIT = /^[A-Za-z0-9][A-Za-z0-9._@-]{0,127}$/u;

export interface DeployMarkPayload {
  readonly created: boolean;
  readonly marker: ServiceMarker;
}

export interface ServicesPayload {
  readonly services: readonly Service[];
}

export interface ServiceDeploymentsPayload {
  readonly service: string;
  readonly deployments: readonly { readonly deployment: Deployment; readonly markerId: string; readonly hostIds: readonly string[] }[];
}

interface ServiceCredential {
  readonly deployToken: string;
  readonly hostIds: readonly string[] | null;
}

export function readServiceCredential(file: string, service: string): ServiceCredential {
  const credential = readCredentialJson(file, "name and deployToken");
  if (credential.fields["name"] !== service) throw authError("credential_file_service", `${credential.path} is the credential for service ${JSON.stringify(credential.fields["name"] ?? null)}, not ${service}`);
  const deployToken = credentialToken(credential, "deployToken");
  const hosts = credential.fields["hostIds"];
  if (hosts === undefined) return { deployToken, hostIds: null };
  if (!Array.isArray(hosts) || !hosts.every((id): id is string => typeof id === "string" && HOST_ID.test(id))) throw authError("credential_file_invalid", `${credential.path} has invalid hostIds`);
  return { deployToken, hostIds: hosts };
}

export function defaultMarkerId(version: string): string {
  const markerId = `${MARKER_ID_PREFIX}${version}`;
  if (!MARKER_ID.test(markerId)) throw usageError(`--version ${version} cannot be turned into a marker id (no "+", at most 126 characters); pass --marker-id`);
  return markerId;
}

function requireService(context: CommandContext): string {
  const service = context.option("service");
  if (service === undefined || !PROJECT_ID.test(service)) throw usageError("--service must be a service name such as stats-node");
  return service;
}

function hostList(raw: string): string[] {
  const hosts = raw.split(",");
  if (!hosts.every(host => HOST_ID.test(host)) || new Set(hosts).size !== hosts.length) throw usageError("--host must be distinct host ids (h_ and 32 hex digits), comma-separated");
  return hosts.sort();
}

function expectedProducersOption(raw: string): number | null {
  if (raw === "none") return null;
  if (!/^[0-9]{1,3}$/u.test(raw)) throw usageError(`--expected-producers must be an integer from 1 to ${MAX_EXPECTED_PRODUCERS}, or none`);
  const value = Number(raw);
  if (!Number.isSafeInteger(value) || value < 1 || value > MAX_EXPECTED_PRODUCERS) throw usageError(`--expected-producers must be an integer from 1 to ${MAX_EXPECTED_PRODUCERS}, or none`);
  return value;
}

function lifecycleOption(raw: string | undefined): ServiceLifecycle | undefined {
  if (raw === undefined || raw === "continuous" || raw === "finite") return raw;
  throw usageError("--lifecycle must be continuous or finite");
}

const lifecycleLines = (service: Service): string[] => service.lifecycle === undefined ? [] : [`lifecycle: ${service.lifecycle}`];

/** Health in a list or an inspection: a finite service without a URL has none by design, which is not the same as a missing one. */
function healthText(service: Service): string {
  if (service.healthUrl === null && service.lifecycle === "finite") return "finite, no probe";
  if (service.health?.status === "down") return `down: ${service.health.reason ?? "health check failed"}`;
  return service.health?.status ?? (service.healthUrl === null ? "missing" : "unprobed");
}

function requiredFile(context: CommandContext, option: string): string {
  const file = context.option(option);
  if (file === undefined) throw usageError(`missing required option --${option}`);
  return file;
}

type TokenKind = "deploy" | "ingest";

function tokenKind(value: string | undefined): TokenKind {
  if (value === undefined) return "deploy";
  if (value !== "deploy" && value !== "ingest") throw usageError("--kind must be deploy or ingest");
  return value;
}

export interface LatestServiceMarker {
  readonly markerId: string;
  readonly deploymentId: string;
  readonly version: string;
  readonly atMs: number;
  readonly message: string | null;
  readonly hostIds: readonly string[];
}

export interface ServiceProbe {
  readonly state: "up" | "down" | "unavailable";
  readonly status: number | null;
  readonly ms: number | null;
  readonly detail: string;
}

export interface ServiceCreatePayload extends Service {
  readonly credentialFile: string;
}

export interface ServiceHostCgroup extends CgroupStatus {
  readonly hostId: string | null;
}

/** The producer package a service's telemetry came from. Unknown when no batch within retention named one, as older producers never do, or when the read failed. */
export interface ServiceProducer {
  readonly state: "reported" | "unknown";
  readonly name: string | null;
  readonly version: string | null;
  readonly lastSeenAtMs: number | null;
  readonly versions: readonly ProducerPackageRecord[];
  readonly detail: string;
}

export interface ServiceInspectPayload {
  readonly service: Service;
  readonly latest: LatestServiceMarker | null;
  readonly markers: number;
  readonly cgroup: readonly ServiceHostCgroup[];
  readonly producer: ServiceProducer;
}

export interface ServiceRotatePayload {
  readonly name: string;
  readonly kind: TokenKind;
  readonly credentialFile: string;
}

export interface ServiceRevokePayload {
  readonly name: string;
  readonly credentialFile: string | null;
}

export interface ServiceCheckPayload {
  readonly name: string;
  readonly healthUrl: string | null;
  readonly unit: string | null;
  readonly hostIds: readonly string[];
  /** Present only for a finite service, with what Stats can say about whether its runs finished. */
  readonly lifecycle?: "finite";
  readonly completeness?: string;
  readonly latest: LatestServiceMarker | null;
  readonly probe: ServiceProbe;
  readonly health: Service["health"];
  /** Probe state changes kept for 7 days, newest first; null when the origin could not provide them. */
  readonly transitions: ServiceProbeTransitions | null;
  /** Whether an operation is failing far above its baseline now or a producer has gone silent; null when the origin could not say. */
  readonly incident: IncidentRead | null;
}

function recordObject(value: unknown): Record<string, unknown> {
  if (typeof value !== "object" || value === null || Array.isArray(value)) throw new Error("expected a JSON object");
  return value as Record<string, unknown>;
}

function serviceToken(value: unknown): string {
  if (typeof value !== "string" || !SERVICE_TOKEN.test(value)) throw new Error("invalid service token");
  return value;
}

function decodeCreatedService(value: unknown): { readonly service: Service; readonly deployToken: string; readonly ingestToken: string } {
  const item = recordObject(value);
  return { service: decodeService(value), deployToken: serviceToken(item["deployToken"]), ingestToken: serviceToken(item["ingestToken"]) };
}

function decodeRotatedToken(value: unknown, service: string, kind: TokenKind): string {
  const item = recordObject(value);
  if (item["name"] !== service) throw new Error("service name mismatch");
  return serviceToken(item[kind === "deploy" ? "deployToken" : "ingestToken"]);
}

function servicePath(name: string): string {
  return `/api/v1/services/${encodeURIComponent(name)}`;
}

async function readProbeHistory(context: CommandContext, name: string): Promise<ServiceProbeTransitions | null> {
  const fetched = await bestEffort(context, context.http.getJson(`${servicePath(name)}/health/transitions`, value => decodeProbeTransitions(value, name)));
  return fetched?.kind === "ok" ? fetched.value : null;
}

async function readServiceIncident(context: CommandContext, name: string): Promise<IncidentRead | null> {
  const fetched = await bestEffort(context, context.http.getJson(`/api/observe/${name}/external/incident`, decodeIncident));
  return fetched?.kind === "ok" ? fetched.value : null;
}

async function readServiceConfig(context: CommandContext, name: string): Promise<Service> {
  const path = servicePath(name);
  const fetched = await context.http.getJson(path, decodeService);
  if (fetched.kind !== "ok") throw transportError("contract", `${path} answered not-modified to an unconditional request`);
  if (fetched.value.name !== name) throw transportError("contract", `${path} described service ${fetched.value.name}`);
  return fetched.value;
}

/** A diagnostic read: a failed one reads as null so the command still answers, but an interrupt still stops it. */
async function bestEffort<T>(context: CommandContext, read: Promise<T>): Promise<T | null> {
  try {
    return await read;
  } catch (error) {
    if (context.signal.aborted) throw error;
    return null;
  }
}

/** The host agent's newest sample, or null when it cannot be read: a reason for a missing cgroup is diagnosis, not a reason to fail the command. */
export async function readHostCgroupReport(context: CommandContext, hostId: string): Promise<HostCgroupReport | null> {
  const latest = await bestEffort(context, context.http.getJson(`/api/v1/hosts/${hostId}/latest`, decodeHostCgroupReport));
  return latest?.kind === "ok" ? latest.value : null;
}

async function readServiceCgroups(context: CommandContext, service: Service): Promise<ServiceHostCgroup[]> {
  const toMs = context.now();
  const fromMs = toMs - RANGE_MS["7d"];
  if (service.hostIds.length === 0) return [{ hostId: null, ...cgroupStatus({ service: service.name, unit: service.unit, reported: false, host: null, nowMs: toMs }) }];
  return await Promise.all(service.hostIds.map(async hostId => {
    const [report, resources] = await Promise.all([
      readHostCgroupReport(context, hostId),
      bestEffort(context, context.http.getJson(`/api/v1/hosts/${hostId}/services?fromMs=${fromMs}&toMs=${toMs}`, decodeHostServiceResources))
    ]);
    const reported = resources?.kind === "ok" ? resources.value.services.some(item => item.name === service.name) : null;
    return { hostId, ...cgroupStatus({ service: service.name, unit: service.unit, reported, host: { report }, nowMs: toMs }) };
  }));
}

async function readServiceProducer(context: CommandContext, name: string): Promise<ServiceProducer> {
  const unknown = (detail: string): ServiceProducer => ({ state: "unknown", name: null, version: null, lastSeenAtMs: null, versions: [], detail });
  const fetched = await bestEffort(context, context.http.getJson(`/api/observe/${name}/external/producers`, decodeExternalProducers));
  if (fetched === null || fetched.kind !== "ok") return unknown("the origin did not answer the producer read, so the version is unknown");
  const [newest] = fetched.value.producers;
  if (newest === undefined) return unknown("no batch in the last 7 days named its producer; the producer predates producer versions or sent nothing");
  return { state: "reported", name: newest.name, version: newest.version, lastSeenAtMs: newest.lastSeenAtMs, versions: fetched.value.producers, detail: "the newest producer package seen in a batch" };
}

async function readServiceHistory(context: CommandContext, name: string): Promise<ServiceDeploymentHistory> {
  const path = `${servicePath(name)}/deployments`;
  const fetched = await context.http.getJson(path, value => decodeServiceDeploymentHistory(value, name));
  if (fetched.kind !== "ok") throw transportError("contract", `${path} answered not-modified to an unconditional request`);
  return fetched.value;
}

function latestServiceMarker(history: ServiceDeploymentHistory): LatestServiceMarker | null {
  const deployment = newestFirst(history.deployments)[0];
  if (deployment === undefined) return null;
  const marker = history.markers.find(item => item.deploymentId === deployment.id);
  if (marker === undefined) throw transportError("contract", `service ${history.projectId} has a deployment without a marker`);
  return {
    markerId: marker.markerId,
    deploymentId: deployment.id,
    version: deployment.versions[0]?.id ?? "",
    atMs: deployment.atMs,
    message: deployment.message,
    hostIds: marker.hostIds
  };
}

function isHtml(response: Response, body: Uint8Array): boolean {
  if ((response.headers.get("content-type") ?? "").toLowerCase().includes("text/html")) return true;
  const head = new TextDecoder().decode(body.subarray(0, 256)).trimStart().toLowerCase();
  return head.startsWith("<!doctype html") || head.startsWith("<html");
}

function serverError(body: Uint8Array): string {
  try {
    type Problem = { code?: unknown; message?: unknown };
    const parsed = JSON.parse(new TextDecoder().decode(body)) as Problem & { error?: Problem };
    const problem = parsed.error ?? parsed;
    const code = typeof problem.code === "string" && /^[a-z0-9_.]{1,64}$/u.test(problem.code) ? `: ${problem.code}` : "";
    const message = typeof problem.message === "string" && /^[\x20-\x7e]{1,200}$/u.test(problem.message) ? `: ${problem.message}` : "";
    return code + message;
  } catch {
    return "";
  }
}

async function postMarker(context: CommandContext, service: string, token: string, body: string): Promise<{ readonly status: number; readonly value: DeployMarkPayload }> {
  const path = `/ingest/services/${service}/deployments`;
  const target = new URL(path, context.origin);
  if (target.origin !== context.origin) throw new TypeError("request would leave the configured origin");
  const timeout = AbortSignal.timeout(REQUEST_TIMEOUT_MS);
  let response: Response;
  let bytes: Uint8Array;
  try {
    response = await fetch(target, {
      method: "POST",
      headers: { authorization: `Bearer ${token}`, "content-type": MARKER_MEDIA_TYPE, accept: "application/json" },
      body,
      redirect: "manual",
      cache: "no-store",
      signal: AbortSignal.any([context.signal, timeout])
    });
    bytes = new Uint8Array(await response.arrayBuffer());
  } catch {
    if (context.signal.aborted) throw transportError("cancelled", "request cancelled");
    if (timeout.aborted) throw transportError("timeout", `marker request exceeded ${REQUEST_TIMEOUT_MS} ms`);
    throw transportError("network", "marker request failed before a response");
  }
  const { status } = response;
  const challenged = (status >= 300 && status < 400) || ((status === 200 || status === 401 || status === 403) && isHtml(response, bytes));
  if (challenged) throw authError("access_challenge", `${path} answered ${status}, a redirect or login page, so the request never reached Stats at ${context.origin}`);
  if (status === 401 || status === 403) throw authError("marker_unauthorized", `${path} answered ${status}${serverError(bytes)}; the deploy token was refused`);
  if (status === 409) throw new CommandError(EXIT.usage, "marker_conflict", `${path} answered 409${serverError(bytes)}; this marker id was recorded with a different version, message, host set, or at-ms; use a new --marker-id`);
  if (status === 400 || status === 413 || status === 415) throw usageError(`${path} answered ${status}${serverError(bytes)}`);
  if (status === 404) throw transportError("not_found", `${path} answered 404`);
  if (status !== 200 && status !== 201) throw transportError(`http_${status}`, `${path} answered ${status}${serverError(bytes)}`);
  if (bytes.length > MAX_MARKER_REPLY_BYTES) throw transportError("body_too_large", `${path} reply is larger than ${MAX_MARKER_REPLY_BYTES} bytes`);
  try {
    return { status, value: { created: status === 201, marker: decodeServiceMarker(JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes)), service) } };
  } catch (error) {
    throw transportError("contract", `${path} did not return a marker: ${error instanceof Error ? error.message : "invalid response"}`);
  }
}

export const deployMarkCommand = defineCommand<DeployMarkPayload>({
  name: "deploy mark",
  summary: "record a deployment marker for a service",
  description: [
    "MUTATION: writes one deployment marker for the named service. POSTs {markerId, version, message, hostIds, atMs} to /ingest/services/NAME/deployments and prints the stored marker.",
    "The service deploy token comes from the token file, the JSON returned once when the service was created, and is sent only to the configured origin in the Authorization header. No other credential is sent, on either target.",
    "The marker id defaults to v-VERSION, so repeating a deploy is idempotent. Exit 0 when the marker was recorded (201) and when an identical marker already existed (200, created false). A marker id already recorded with a different version, message, host set, or at-ms exits 2 with marker_conflict. Use a new --marker-id to record another deploy of the same version, such as a rollback to it; with the default, that rollback records nothing and the newer marker stays latest.",
    "Exit 3 when the token file or the token is refused, or when a redirect or login page intercepts the request (access_challenge). Exit 4 on transport failure."
  ],
  access: "mutation",
  targets: ["orange", "node"],
  options: {
    service: { type: "string", placeholder: "NAME", required: true, description: "service name, as created through POST /api/v1/admin/services" },
    version: { type: "string", placeholder: "V", required: true, description: "what was deployed: a commit, tag, or semver (1-128 of A-Za-z0-9._:+-, starting with a letter or digit)" },
    message: { type: "string", placeholder: "TEXT", description: `free text shown on the timeline, at most ${MAX_MESSAGE_CHARS} characters` },
    host: { type: "string", placeholder: "ID[,ID...]", description: "host ids the deploy reached, comma-separated (default: every host of the service, from the token file)" },
    "marker-id": { type: "string", placeholder: "ID", description: "idempotency key (default: v-VERSION)" },
    "at-ms": { type: "string", placeholder: "MS", description: "activation time, epoch milliseconds (default: the server receive time; part of the repeat-comparison for the 409 rule)" },
    "token-file": { type: "string", placeholder: "FILE", required: true, description: "service creation response JSON {name, hostIds, deployToken, ingestToken}, mode 0600; never passed in argv" }
  },
  examples: ["statsctl deploy mark --service stats-node --version 9df651c1a2b3 --message release --token-file .work/credentials/stats-node-deploy.json --origin http://threadripper.tailcf741.ts.net:18790"],
  limitations: [
    "Markers older than 30 days are dropped by the server."
  ],
  async run(context) {
    const service = requireService(context);
    const version = context.option("version");
    if (version === undefined || !MARKER_VERSION.test(version)) throw usageError("--version must be 1-128 letters, digits, or ._:+- starting with a letter or digit");
    const message = context.option("message");
    if (message !== undefined && message.length > MAX_MESSAGE_CHARS) throw usageError(`--message must be at most ${MAX_MESSAGE_CHARS} characters`);
    const explicitMarker = context.option("marker-id");
    if (explicitMarker !== undefined && !MARKER_ID.test(explicitMarker)) throw usageError("--marker-id must be 1-128 letters, digits, or ._:- starting with a letter or digit");
    const atMs = context.option("at-ms");
    if (atMs !== undefined && !AT_MS.test(atMs)) throw usageError("--at-ms must be epoch milliseconds, digits only");
    const markerId = explicitMarker ?? defaultMarkerId(version);
    const explicitHosts = context.option("host");
    const credential = readServiceCredential(context.option("token-file") ?? "", service);
    const hostIds = explicitHosts === undefined ? credential.hostIds : hostList(explicitHosts);
    if (hostIds === null) throw usageError("the token file has no hostIds; pass --host");
    const body = JSON.stringify({ markerId, version, ...(message === undefined ? {} : { message }), hostIds, ...(atMs === undefined ? {} : { atMs: Number(atMs) }) });
    const { value } = await postMarker(context, service, credential.deployToken, body);
    return { payload: value, identities: { deploymentIds: [value.marker.deployment.id], versionIds: [version] } };
  },
  render({ created, marker }) {
    const version = marker.deployment.versions[0]?.id ?? "";
    return [
      `${created ? "recorded" : "already recorded"} ${marker.service} ${version} (marker ${marker.markerId}, deployment ${marker.deployment.id}) at ${timeText(marker.deployment.atMs)}`,
      `hosts: ${marker.hostIds.join(" ")}`
    ];
  }
});

export const servicesCommand = defineCommand<ServicesPayload>({
  name: "services",
  summary: "list the services that report deployment markers",
  description: ["Lists every service with its hosts, health URL, and unit. Deploy tokens are never listed."],
  access: "read",
  targets: ["orange", "node"],
  options: {},
  examples: ["statsctl services", "statsctl services --json --origin http://threadripper.tailcf741.ts.net:18790"],
  limitations: ["Services are created through POST /api/v1/admin/services; see docs/operations.md."],
  async run(context) {
    const fetched = await context.http.getJson("/api/v1/services", decodeServices);
    if (fetched.kind !== "ok") throw transportError("contract", "/api/v1/services answered not-modified to an unconditional request");
    return { payload: { services: fetched.value } };
  },
  render({ services }) {
    if (services.length === 0) return ["no services configured"];
    return table([["service", "hosts", "unit", "health", "health url"], ...services.map(item => [item.name, String(item.hostIds.length), item.unit ?? "-", healthText(item), item.healthUrl ?? "-"])]);
  }
});

export const serviceDeploymentsCommand = defineCommand<ServiceDeploymentsPayload>({
  name: "service deployments",
  summary: "list a service's deployment markers",
  description: ["Lists the service's markers newest first with version, message, and hosts. Markers are kept for 30 days."],
  access: "read",
  targets: ["orange", "node"],
  options: { service: { type: "string", placeholder: "NAME", required: true, description: "service name from `statsctl services`" } },
  examples: ["statsctl service deployments --service stats-node", "statsctl service deployments --service stats-node --json"],
  limitations: [`Text output shows the newest ${TEXT_ROWS} markers; --json carries all of them.`],
  async run(context) {
    const service = requireService(context);
    const history = await readServiceHistory(context, service);
    const markers = new Map(history.markers.map(marker => [marker.deploymentId, marker]));
    const deployments = newestFirst(history.deployments).map(deployment => {
      const marker = markers.get(deployment.id)!;
      return { deployment, markerId: marker.markerId, hostIds: marker.hostIds };
    });
    return {
      payload: { service, deployments },
      identities: { deploymentIds: deployments.map(item => item.deployment.id), versionIds: [...new Set(deployments.map(item => item.deployment.versions[0]?.id ?? ""))] }
    };
  },
  render({ service, deployments }) {
    if (deployments.length === 0) return [`no deployment markers recorded for ${service}`];
    const shown = deployments.slice(0, TEXT_ROWS);
    const lines = [`deployment markers for ${service}`, ...table([
      ["deployment", "time", "version", "marker", "hosts", "message"],
      ...shown.map(item => [item.deployment.id, timeText(item.deployment.atMs), item.deployment.versions[0]?.id ?? "", item.markerId, String(item.hostIds.length), item.deployment.message ?? ""])
    ])];
    if (deployments.length > shown.length) lines.push(`${deployments.length - shown.length} older markers omitted; use --json for all`);
    return lines;
  }
});

export const serviceCreateCommand = defineCommand<ServiceCreatePayload>({
  name: "service create",
  summary: "create a service and write its two credentials to an owner-only file",
  description: [
    "MUTATION: creates one service through POST /api/v1/admin/services and writes the response to a new JSON file with mode 0600.",
    "The file holds the deploy token used by `statsctl deploy mark` and the ingest token reserved for application telemetry. Neither token is printed in text or JSON output; the file is the only copy.",
    "The command refuses to overwrite an existing file and refuses a symbolic link or a file readable by group or others.",
    "Management routes use the tailnet identity the target's gateway or tailscale serve asserts; statsctl sends no credential."
  ],
  access: "mutation",
  targets: ["orange", "node"],
  options: {
    name: { type: "string", placeholder: "NAME", required: true, description: "service name: 1-32 lowercase letters, digits, or hyphens, starting with a letter" },
    host: { type: "string", placeholder: "ID[,ID...]", required: true, description: "host ids the service runs on, comma-separated" },
    "health-url": { type: "string", placeholder: "URL", description: "https URL, or an http URL on the tailnet or loopback, probed for health; required unless --lifecycle finite" },
    lifecycle: { type: "string", placeholder: "KIND", default: "continuous", description: "continuous for a service that keeps running, finite for a command or batch job that ends; a finite service needs no health URL and never reads as silent" },
    unit: { type: "string", placeholder: "UNIT", description: "service manager unit or cgroup name shown on the service page" },
    "expected-producers": { type: "string", placeholder: "N|none", description: "producer instances that should be reporting; fewer is insufficient coverage in service check and verify, and at least this many suppresses silence" },
    "credential-file": { type: "string", placeholder: "FILE", required: true, description: "new file to hold {name, hostIds, deployToken, ingestToken}, created mode 0600; never passed in argv" }
  },
  examples: ["statsctl service create --name stats-node --host h_0123456789abcdef0123456789abcdef --health-url https://stats.example/health --credential-file .work/credentials/stats-node.json", "statsctl service create --name nightly-build --lifecycle finite --host h_0123456789abcdef0123456789abcdef --credential-file .work/credentials/nightly-build.json"],
  limitations: [
    "The server returns both credentials once; they cannot be read back from the service.",
    "If the file is lost, rotate both credentials with `statsctl service token rotate`; the service itself is not recreated."
  ],
  async run(context) {
    const name = context.option("name");
    if (name === undefined || !PROJECT_ID.test(name)) throw usageError("--name must be 1-32 lowercase letters, digits, or hyphens, starting with a letter");
    const hostIds = hostList(context.option("host") ?? "");
    const lifecycle = lifecycleOption(context.option("lifecycle"));
    const healthUrl = context.option("health-url");
    if (healthUrl === undefined ? lifecycle !== "finite" : healthUrl.length === 0 || healthUrl.length > 2048) throw usageError("--health-url is required unless --lifecycle is finite, and must be at most 2048 characters");
    const unit = context.option("unit");
    if (unit !== undefined && !UNIT.test(unit)) throw usageError("--unit must be 1-128 letters, digits, or ._@- starting with a letter or digit");
    const expectedRaw = context.option("expected-producers");
    const expected = expectedRaw === undefined ? undefined : expectedProducersOption(expectedRaw);
    const prepared = prepareCredentialWrite(requiredFile(context, "credential-file"), { replace: false });
    const created = await context.http.postJson("/api/v1/admin/services", {
      name,
      hostIds,
      ...(healthUrl === undefined ? {} : { healthUrl }),
      ...(lifecycle === "finite" ? { lifecycle } : {}),
      ...(unit === undefined ? {} : { unit }),
      ...(expected === undefined ? {} : { expectedProducers: expected })
    }, decodeCreatedService);
    let credentialFile: string;
    try {
      credentialFile = writeCredentialJson(prepared, { ...created.service, deployToken: created.deployToken, ingestToken: created.ingestToken }, { replace: false });
    } catch (error) {
      if (error instanceof CommandError) {
        throw new CommandError(error.exit, error.code, `${error.message}; service ${created.service.name} exists, so recover with statsctl service token rotate --service ${created.service.name} --kind deploy --credential-file ${prepared} then --kind ingest`);
      }
      throw error;
    }
    return { payload: { ...created.service, credentialFile } };
  },
  render(payload) {
    return [
      `created ${payload.name} with ${payload.hostIds.length} host${payload.hostIds.length === 1 ? "" : "s"}`,
      `credentials written to ${payload.credentialFile} (mode 0600); tokens are not printed`,
      `health url: ${payload.healthUrl ?? "none"}`,
      ...lifecycleLines(payload),
      `unit: ${payload.unit ?? "none"}`,
      `expected producers: ${payload.expectedProducers ?? "unset"}`
    ];
  }
});

export const serviceUpdateCommand = defineCommand<Service>({
  name: "service update",
  summary: "change a service's hosts, health URL, lifecycle, unit, or expected producer instances",
  description: [
    "MUTATION: changes one service through PATCH /api/v1/admin/services/NAME. Options that are not given keep their stored value.",
    "Credentials and deployment markers are unchanged. The Node server and the OpenOrange target probe the health URL."
  ],
  access: "mutation",
  targets: ["orange", "node"],
  options: {
    service: { type: "string", placeholder: "NAME", required: true, description: "service name from `statsctl services`" },
    host: { type: "string", placeholder: "ID[,ID...]", description: "replace the host ids the service runs on, comma-separated" },
    "health-url": { type: "string", placeholder: "URL|none", description: "https URL, or an http URL on the tailnet or loopback, probed for health; none clears it on a finite service" },
    lifecycle: { type: "string", placeholder: "KIND", description: "continuous or finite; a finite service needs no health URL and never reads as silent, and a continuous one needs a health URL" },
    unit: { type: "string", placeholder: "UNIT", description: "service manager unit or cgroup name shown on the service page" },
    "expected-producers": { type: "string", placeholder: "N|none", description: "producer instances that should be reporting; fewer is insufficient coverage in service check and verify, and at least this many suppresses silence; none clears it" }
  },
  examples: ["statsctl service update --service discover --health-url https://hq.17166969.xyz/healthz"],
  limitations: ["A host that is unknown or revoked is rejected and nothing changes. A retired host can stay in the list it is already in, but cannot be added."],
  async run(context) {
    const name = requireService(context);
    const healthUrl = context.option("health-url");
    if (healthUrl !== undefined && healthUrl.length > 2048) throw usageError("--health-url must be at most 2048 characters");
    const unit = context.option("unit");
    if (unit !== undefined && !UNIT.test(unit)) throw usageError("--unit must be 1-128 letters, digits, or ._@- starting with a letter or digit");
    const lifecycle = lifecycleOption(context.option("lifecycle"));
    const host = context.option("host");
    const expectedRaw = context.option("expected-producers");
    const expected = expectedRaw === undefined ? undefined : expectedProducersOption(expectedRaw);
    const body = {
      ...(host === undefined ? {} : { hostIds: hostList(host) }),
      ...(healthUrl === undefined ? {} : { healthUrl: healthUrl === "none" ? null : healthUrl }),
      ...(lifecycle === undefined ? {} : { lifecycle }),
      ...(unit === undefined ? {} : { unit }),
      ...(expected === undefined ? {} : { expectedProducers: expected })
    };
    if (Object.keys(body).length === 0) throw usageError("give at least one of --host, --health-url, --lifecycle, --unit, or --expected-producers");
    const updated = await context.http.patchJson(`/api/v1/admin/services/${encodeURIComponent(name)}`, body, decodeService);
    if (updated.name !== name) throw transportError("contract", `the update answered for service ${updated.name}`);
    return { payload: updated };
  },
  render(payload) {
    return [
      `updated ${payload.name}`,
      `hosts: ${payload.hostIds.join(", ")}`,
      `health url: ${payload.healthUrl ?? "none"}`,
      ...lifecycleLines(payload),
      `unit: ${payload.unit ?? "none"}`,
      `expected producers: ${payload.expectedProducers ?? "unset"}`
    ];
  }
});

export const serviceInspectCommand = defineCommand<ServiceInspectPayload>({
  name: "service inspect",
  summary: "show one service's configuration and latest deployment marker",
  description: [
    "Reads the service and its marker history, then prints the hosts, health URL, unit, creation time, and the newest marker with its version and deployment id.",
    "Also names the producer package and version that sent the service's newest telemetry batch, or says it is unknown for a producer that predates producer versions.",
    "Also says, for each host, whether the service reported cgroup usage in the last 7 days and, when it did not, why: not listed by the host agent, listed but unreadable, an invalid registered unit, no host assigned, a host sample that is stale or unreadable, or not applicable because the host has no cgroup hierarchy."
  ],
  access: "read",
  targets: ["orange", "node"],
  options: { service: { type: "string", placeholder: "NAME", required: true, description: "service name from `statsctl services`" } },
  examples: ["statsctl service inspect --service stats-node", "statsctl service inspect --service stats-node --json"],
  limitations: ["Marker history is kept for 30 days; a service whose last deploy is older shows no latest marker.", "The cgroup reason comes from each host's newest sample as of its arrival time; a sample older than the online window, or one that cannot be read, gives no reason and says so."],
  async run(context) {
    const name = requireService(context);
    const [service, history] = await Promise.all([readServiceConfig(context, name), readServiceHistory(context, name)]);
    const [cgroup, producer] = await Promise.all([readServiceCgroups(context, service), readServiceProducer(context, name)]);
    return { payload: { service, latest: latestServiceMarker(history), markers: history.markers.length, cgroup, producer }, exit: service.health?.status === "down" || service.health?.status === "missing" || (service.healthUrl === null && service.lifecycle !== "finite") ? EXIT.regressed : EXIT.ok };
  },
  render({ service, latest, markers, cgroup, producer }) {
    const lines = [
      `service ${service.name}`,
      ...table([
        ["hosts", service.hostIds.join(" ")],
        ["unit", service.unit ?? "-"],
        ["expected producers", service.expectedProducers === undefined ? "unset" : String(service.expectedProducers)],
        ...cgroup.map(host => [`cgroup ${host.hostId ?? "(no host)"}`, `${CGROUP_LABEL[host.state]}: ${host.detail}`]),
        ["health url", service.healthUrl ?? "-"],
        ...(service.lifecycle === undefined ? [] : [["lifecycle", service.lifecycle]]),
        ["health", healthText(service)],
        ["producer", producer.state === "reported" ? `${producer.name} ${producer.version}, last batch ${timeText(producer.lastSeenAtMs ?? 0)}${producer.versions.length > 1 ? `; also seen: ${producer.versions.slice(1).map(item => `${item.name} ${item.version}`).join(", ")}` : ""}` : `unknown: ${producer.detail}`],
        ["created", timeText(service.createdAtMs)],
        ["markers", String(markers)]
      ])
    ];
    if (latest === null) lines.push("latest marker: none recorded");
    else lines.push(
      `latest marker: ${latest.version} (${latest.markerId}) at ${timeText(latest.atMs)}`,
      `deployment: ${latest.deploymentId}`,
      `marker hosts: ${latest.hostIds.join(" ")}`
    );
    return lines;
  }
});

export const serviceTokenRotateCommand = defineCommand<ServiceRotatePayload>({
  name: "service token rotate",
  summary: "replace one service credential and save it to the credential file",
  description: [
    "MUTATION: rotates the deploy or ingest token for one service. The old token stops working immediately.",
    "The new token is written to the credential file and is never printed. When the file exists it must belong to the service, and the other token is preserved; when it does not exist the service configuration is read first and a new file is written with the rotated token.",
    "Use --kind deploy for the marker token read by `statsctl deploy mark`, or --kind ingest for the application telemetry token."
  ],
  access: "mutation",
  targets: ["orange", "node"],
  options: {
    service: { type: "string", placeholder: "NAME", required: true, description: "service name from `statsctl services`" },
    kind: { type: "string", placeholder: "deploy|ingest", description: "which credential to rotate (default: deploy)" },
    "credential-file": { type: "string", placeholder: "FILE", required: true, description: "credential file to update, or create when it does not exist; mode 0600" }
  },
  examples: [
    "statsctl service token rotate --service stats-node --kind deploy --credential-file .work/credentials/stats-node.json",
    "statsctl service token rotate --service stats-node --kind ingest --credential-file .work/credentials/stats-node.json"
  ],
  limitations: ["The old token is invalid before the new one is written; if the file cannot be written, run the command again to rotate and save another token."],
  async run(context) {
    const name = requireService(context);
    const kind = tokenKind(context.option("kind"));
    const file = requiredFile(context, "credential-file");
    let fields: Record<string, unknown>;
    if (credentialFileExists(file)) {
      const credential = readCredentialJson(file, "name and tokens");
      if (credential.fields["name"] !== name) throw authError("credential_file_service", `${credential.path} is the credential for service ${JSON.stringify(credential.fields["name"] ?? null)}, not ${name}`);
      fields = { ...credential.fields };
    } else {
      fields = { ...await readServiceConfig(context, name) };
    }
    const path = kind === "deploy"
      ? `/api/v1/admin/services/${encodeURIComponent(name)}/rotate`
      : `/api/v1/admin/services/${encodeURIComponent(name)}/token/rotate`;
    const token = await context.http.postJson(path, {}, value => decodeRotatedToken(value, name, kind));
    const field = kind === "deploy" ? "deployToken" : "ingestToken";
    let credentialFile: string;
    try {
      credentialFile = writeCredentialJson(file, { ...fields, [field]: token }, { replace: true });
    } catch (error) {
      if (error instanceof CommandError) throw new CommandError(error.exit, error.code, `${error.message}; the ${kind} token for ${name} was rotated but not saved, so run the command again to rotate and save a new token`);
      throw error;
    }
    return { payload: { name, kind, credentialFile } };
  },
  render({ name, kind, credentialFile }) {
    return [
      `rotated the ${kind} token for ${name}`,
      `credentials saved to ${credentialFile} (mode 0600); the new token is not printed`
    ];
  }
});

export const serviceTokenRevokeCommand = defineCommand<ServiceRevokePayload>({
  name: "service token revoke",
  summary: "revoke both service credentials and delete the service",
  description: [
    "MUTATION: deletes the service, both of its credentials, and its deployment markers. Both tokens stop working immediately.",
    "Pass --credential-file to verify that the file belongs to the service before deleting. The file is not removed and becomes stale.",
    "Use `service token rotate` to invalidate one token without deleting the service."
  ],
  access: "mutation",
  targets: ["orange", "node"],
  options: {
    service: { type: "string", placeholder: "NAME", required: true, description: "service name from `statsctl services`" },
    "credential-file": { type: "string", placeholder: "FILE", description: "optional credential file to verify the service name before revoking" }
  },
  examples: ["statsctl service token revoke --service stats-node --credential-file .work/credentials/stats-node.json"],
  limitations: ["Deleting a service also deletes its deployment markers; there is no undo."],
  async run(context) {
    const name = requireService(context);
    const file = context.option("credential-file");
    if (file !== undefined) {
      const credential = readCredentialJson(file, "name");
      if (credential.fields["name"] !== name) throw authError("credential_file_service", `${credential.path} is the credential for service ${JSON.stringify(credential.fields["name"] ?? null)}, not ${name}`);
    }
    await context.http.delete(`/api/v1/admin/services/${encodeURIComponent(name)}`);
    return {
      payload: { name, credentialFile: file ?? null },
      ...(file === undefined ? {} : { warnings: [{ code: "credential_file_stale", message: `${file} still holds the revoked credentials; delete it` }] })
    };
  },
  render({ name, credentialFile }) {
    return [
      `revoked ${name}; both credentials and its deployment markers are deleted`,
      ...(credentialFile === null ? [] : [`the local credential file ${credentialFile} is stale and can be deleted`])
    ];
  }
});

function probeHistoryLines(history: ServiceProbeTransitions | null): string[] {
  if (history === null) return ["probe history: the origin could not provide it"];
  if (history.transitions.length === 0) return ["probe history: no state recorded yet"];
  const oldest = history.transitions.at(-1)!;
  const shown = history.transitions.slice(0, TEXT_ROWS);
  return [
    "probe history, newest first (a row is written when the status, HTTP status or reason changes):",
    ...table(shown.map(item => [timeText(item.atMs), item.status, item.httpStatus === null ? "-" : String(item.httpStatus), item.reason ?? "-", item === oldest ? "oldest kept" : ""])).map(line => `  ${line.trimEnd()}`),
    ...(history.transitions.length > shown.length ? [`  ${history.transitions.length - shown.length} older rows omitted; use --json`] : [])
  ];
}

const shareText = ({ events, failed, cancelled, share, cancelledShare }: OperationIncident["current"]): string =>
  `${(share * 100).toFixed(1)}% (${failed} of ${events - cancelled}) failed, ${cancelled} cancelled (${(cancelledShare * 100).toFixed(1)}%)`;
const minutesText = (ms: number): string => `${Math.floor(ms / 60_000)} min`;

function operationIncidentLines({ operation, state, reason, source, current, baseline, threshold, sinceOnset, cancellationBaseline, cancellationThreshold }: OperationIncident): string[] {
  if (state === "cancelling" && sinceOnset === null) {
    return [
      `  ${operation}: ${state} (${reason})`,
      `    now: ${(current.share * 100).toFixed(1)}% (${current.failed} of ${current.events - current.cancelled}) failed, ${current.cancelled} cancelled (${(current.cancelledShare * 100).toFixed(1)}%) in the last ${minutesText(current.toMs - current.fromMs)}; from ${source}`,
      cancellationBaseline === null ? "    cancellation baseline: none"
        : `    cancellation baseline: median hour ${(cancellationBaseline.cancelledShare * 100).toFixed(1)}%, threshold ${((cancellationThreshold ?? 0) * 100).toFixed(1)}%`
    ];
  }
  if (state === "clear" || state === "insufficient" || sinceOnset === null) return [`  ${operation}: ${state} (${reason})`];
  return [
    `  ${operation}: ${state} since ${timeText(sinceOnset.onsetMs)}, for ${minutesText(sinceOnset.durationMs)}`,
    `    now: ${(current.share * 100).toFixed(1)}% (${current.failed} of ${current.events - current.cancelled}) in the last ${minutesText(current.toMs - current.fromMs)}, ${current.cancelled} cancelled (${(current.cancelledShare * 100).toFixed(1)}%); since onset: ${shareText({ ...sinceOnset, fromMs: 0, toMs: 0 })}, ${sinceOnset.badMinutes} bad minutes; from ${source}`,
    baseline === null ? "    baseline: none, too few events before the onset"
      : `    baseline: median hour ${(baseline.share * 100).toFixed(1)}%, over ${baseline.failed} failed of ${baseline.events} events from ${timeText(baseline.fromMs)}; threshold ${((threshold ?? 0) * 100).toFixed(1)}%`,
    ...(cancellationBaseline === null ? [] : [`    cancellation baseline: median hour ${(cancellationBaseline.cancelledShare * 100).toFixed(1)}%, threshold ${((cancellationThreshold ?? 0) * 100).toFixed(1)}%`])
  ];
}

function incidentLines(incident: IncidentRead | null): string[] {
  if (incident === null) return ["incident: the origin could not provide it; incidents were not checked"];
  const { producers, coverage } = incident;
  const unproven = incident.operations.some(operation => operation.state === "unproven");
  const notChecked = incident.state === "unknown" && !unproven;
  return [
    `incident: ${incident.state} (${incident.reason})`,
    ...(notChecked ? [`incidents were not checked: ${incident.reason}`] : []),
    ...incident.operations.slice(0, TEXT_ROWS).flatMap(operationIncidentLines),
    ...(incident.moreOperations || incident.operations.length > TEXT_ROWS ? ["  more operations failed; use --json"] : []),
    `producers: ${producers.state}, ${producers.reporting} reporting, ${producers.silentCount} silent, ${producers.stopped} stopped${producers.expected === null ? "" : `, expected ${producers.expected}`}`,
    ...producers.silent.slice(0, TEXT_ROWS).map(item => `  ${item.id}: silent for ${minutesText(item.silentMs)}, last reported ${timeText(item.lastReportedMs)}`),
    ...(coverage === null ? [] : [`producer coverage: ${producerCoverageText(coverage)}`]),
    ...incident.gaps.map(gap => `  not covered: ${gap}`),
    `  not detected: ${incident.notDetected}`
  ];
}

export const serviceCheckCommand = defineCommand<ServiceCheckPayload>({
  name: "service check",
  summary: "check a service's health, latest marker, and whether an incident is happening now",
  description: [
    "Reads the service, its latest recorded health probe, its deployment history, and the probe's state changes of the last 7 days (time, status, HTTP status, reason).",
    "Also says whether an incident is happening now. incident.state is incident when an operation's failure share is far above its baseline and has stayed there for at least 3 minutes, with the onset, duration, current share, baseline, threshold and sample sizes; cancelling when cancellations jumped above their baseline without an incident; silent when a producer stopped sending interval frames without a final one and nothing replaced it; insufficient-coverage when fewer producers report than the service expects and none is known to have gone silent, so ok cannot be claimed; unknown when coverage cannot tell; stopped after a clean shutdown; idle when producers send only heartbeats; ok otherwise. A service with expected producer instances configured does not read silent while at least that many lifetimes report. incident.coverage gives the expected, reported and missing producers and the window, whatever the state.",
    "Exit 7 when health is down or missing or an incident is happening, 5 when the probe or marker is pending, a producer is silent, producer coverage is insufficient, or the incident state is unknown because an operation is failing at 50% or more with no baseline (unproven), and 0 otherwise. A finite service is one registered as ending by design: it never reads as silent, a missing health URL or marker is not pending, and completeness says that Stats alone cannot judge whether its runs finished. Exit 0 does not mean the incident state is known: read incident.state and the printed coverage note."
  ],
  access: "read",
  targets: ["orange", "node"],
  options: { service: { type: "string", placeholder: "NAME", required: true, description: "service name from `statsctl services`" } },
  examples: ["statsctl service check --service stats-node", "statsctl service check --service stats-node --json"],
  limitations: ["The health result is the latest probe recorded by the server.", "A failure before the producer, such as at the edge, never reaches Stats and is not detected.", "The failure share divides non-cancelled failures by completed events (events minus cancelled); the cancelled share divides cancelled by all events. Rollups carry an exact cancelled count, so they separate cancellations the same way; rollup rows without one count every non-ok event as a failure.", "Only a producer that sends interval frames can read as silent, after 7 minutes without one; a killed instance that cannot be told from a replacement reads as silent unless the service's expected producer instances are configured and at least that many report.", "Probe history starts when the server first records a probe after it gained this table, keeps at most 200 changes per service for 7 days, and keeps each service's newest row however old; a changed health URL clears it."],
  async run(context) {
    const name = requireService(context);
    const [service, history, transitions, incident] = await Promise.all([readServiceConfig(context, name), readServiceHistory(context, name), readProbeHistory(context, name), readServiceIncident(context, name)]);
    const health: NonNullable<Service["health"]> = service.health ?? (service.healthUrl === null ? { status: "missing" } : { status: "unprobed" });
    const probe: ServiceProbe = health.status === "unprobed" || health.status === "missing"
      ? { state: health.status === "missing" ? "down" : "unavailable", status: null, ms: null, detail: service.lifecycle === "finite" && service.healthUrl === null ? "a finite service without a health URL is not probed" : health.status }
      : { state: health.status === "down" ? "down" : "up", status: health.httpStatus, ms: health.ms, detail: health.reason ?? health.status };
    const latest = latestServiceMarker(history);
    const finite = service.lifecycle === "finite";
    const unwatched = finite && service.healthUrl === null;
    const unproven = incident?.state === "unknown" && incident.operations.some(operation => operation.state === "unproven");
    const exit = probe.state === "down" || incident?.state === "incident" ? EXIT.regressed : unproven || (probe.state === "unavailable" && !unwatched) || (!finite && (latest === null || incident?.state === "silent" || incident?.state === "insufficient-coverage")) ? EXIT.pending : EXIT.ok;
    return {
      payload: { name: service.name, healthUrl: service.healthUrl, unit: service.unit, hostIds: service.hostIds, ...(finite ? { lifecycle: "finite" as const, completeness: FINITE_COMPLETENESS } : {}), latest, probe, health, transitions, incident },
      exit
    };
  },
  render({ name, healthUrl, unit, hostIds, completeness, latest, probe, transitions, incident }) {
    const lines = [
      `service check ${name}`,
      ...(completeness === undefined ? [] : [`completeness: ${completeness}`]),
      `health url: ${healthUrl ?? "none"}`,
      `probe: ${probe.state}${probe.status === null ? "" : `, status ${probe.status}`}${probe.ms === null ? "" : `, ${probe.ms} ms`} (${probe.detail})`,
      ...incidentLines(incident),
      ...probeHistoryLines(transitions)
    ];
    if (latest === null) lines.push("latest marker: none recorded");
    else lines.push(`latest marker: ${latest.version} (${latest.markerId}) at ${timeText(latest.atMs)}`, `deployment: ${latest.deploymentId}`);
    lines.push(`unit: ${unit ?? "none"}`, `hosts: ${hostIds.join(" ") || "none"}`);
    return lines;
  }
});
