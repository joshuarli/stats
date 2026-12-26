import { INFRA_METRICS_INGEST_PATH, INFRA_METRICS_MEDIA_TYPE, INFRA_SERVICE } from "../../../packages/infra-collector/src/contract.ts";
import { MAX_METRIC_BATCH_BYTES } from "../metrics/codec.ts";
import type { RuntimeCapabilities } from "./capabilities.ts";
import { bearerToken } from "../auth.ts";
import { HISTORY_CONTENT_TYPE, HISTORY_TAIL_TYPE } from "../binary/history.ts";
import { readLimitedText } from "../body.ts";
import { INGEST_PATH, RETIRED_INGEST_PATHS, mediaProblem } from "../ingest/http.ts";
import { MAX_BODY_BYTES } from "../limits.ts";
import { MAX_ARTIFACT_BYTES } from "../observe/core/limits.ts";
import { MAX_BATCH_BYTES } from "../observe/ingest/model.ts";
import { isObservedService, OBSERVED_SERVICES } from "../observe/services.ts";
import { MAX_MARKER_BODY_BYTES } from "./installation/services.ts";
import { APPLICATION_SUMMARY_PATH } from "../observe/application/timing.ts";
import { decodeBrowserJourney, MAX_UI_JOURNEY_BYTES, UI_JOURNEY_HEADER, UI_JOURNEY_PATH, type BrowserJourney } from "../observe/application/journey.ts";

export type AuthDecision =
  | { readonly ok: true }
  | { readonly ok: false; readonly status: 401 | 503; readonly message: string };

export type ObserveService = (target: string, init?: RequestInit) => Promise<Response>;

export interface StatsTarget {
  readonly health?: () => Promise<Response>;
  readonly capabilities: RuntimeCapabilities;
  readonly authorize: (request: Request) => Promise<AuthDecision>;
  /** `unavailable` when the credential could not be checked, which a producer must retry rather than read as a refusal. */
  readonly authorizeIngest: (service: string, token: string) => Promise<boolean | "unavailable">;
  readonly serviceExists: (service: string) => Promise<boolean>;
  readonly metricsAvailable?: boolean;
  readonly metrics?: (request: Request) => Promise<Response>;
  readonly installation: (request: Request) => Promise<Response>;
  readonly assets: (request: Request) => Promise<Response>;
  readonly observe: ObserveService | null;
  readonly observeExports: boolean;
  readonly runtime?: () => unknown;
  readonly recordBrowserJourney?: (journey: BrowserJourney) => void;
}

const SECURITY: Record<string, string> = {
  "Content-Security-Policy": "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'; font-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'",
  "X-Content-Type-Options": "nosniff",
  "X-Frame-Options": "DENY",
  "Referrer-Policy": "no-referrer",
  "Permissions-Policy": "camera=(), microphone=(), geolocation=(), payment=()"
};

const ASSET_CACHE = "private, max-age=31536000, immutable";
const COMPRESSED_TYPES: ReadonlySet<string | undefined> = new Set([HISTORY_CONTENT_TYPE, HISTORY_TAIL_TYPE, "application/json"]);
const OBSERVE_PREFIX = "/api/observe";
const MAX_OBSERVE_BODY_BYTES = 256;
const SERVICE_MARKER_PATH = /^\/ingest\/services\/[^/]+\/deployments$/u;
const HOST_RETIRE_SUFFIX = /^\/admin\/hosts\/[^/]+\/retire$/u;
const SERVICE_DEPLOYMENTS_SUFFIX = /^\/services\/[^/]+\/deployments$/u;

function secure(response: Response, cacheControl = "no-store"): Response {
  const headers = new Headers(response.headers);
  for (const [name, value] of Object.entries(SECURITY)) headers.set(name, value);
  headers.set("Cache-Control", cacheControl);
  return new Response(response.body, { status: response.status, statusText: response.statusText, headers });
}

export function acceptedCoding(header: string | null): "br" | "gzip" | null {
  if (header === null) return null;
  const weights = new Map<string, number>();
  for (const part of header.split(",")) {
    const [coding = "", ...parameters] = part.trim().toLowerCase().split(";");
    const quality = parameters.map(parameter => parameter.trim()).find(parameter => parameter.startsWith("q="));
    weights.set(coding.trim(), quality === undefined ? 1 : Number(quality.slice(2)));
  }
  const allows = (coding: string) => (weights.get(coding) ?? weights.get("*") ?? 0) > 0;
  return allows("br") ? "br" : allows("gzip") ? "gzip" : null;
}

/** Only reads are compressed, so a response that issues a token never is. */
function negotiated(request: Request, response: Response): Response {
  if (request.method !== "GET" || (response.status !== 200 && response.status !== 304)) return response;
  const headers = new Headers(response.headers);
  if (response.status === 200 && !COMPRESSED_TYPES.has(headers.get("Content-Type")?.split(";", 1)[0])) return response;
  headers.append("Vary", "Accept-Encoding");
  const coding = response.status === 200 ? acceptedCoding(request.headers.get("Accept-Encoding")) : null;
  if (coding !== null) headers.set("Content-Encoding", coding);
  return new Response(response.status === 304 ? null : response.body, { status: response.status, statusText: response.statusText, headers });
}

function error(status: number, code: string, message: string): Response {
  return secure(Response.json({ error: { code, message } }, { status }));
}

async function installationResponse(response: Response): Promise<Response> {
  if (response.status !== 400) return response;
  let value: unknown;
  try { value = await response.clone().json(); } catch { return response; }
  type StorageError = { group?: unknown; code?: unknown };
  const document = value as (StorageError & { error?: StorageError }) | null;
  const upstream = document?.error ?? document;
  if (upstream?.code !== "depot.request_deadline_exceeded" &&
      !(upstream?.group === "depot" && upstream.code === "request_deadline_exceeded")) return response;
  void response.body?.cancel();
  return Response.json({ error: { code: "storage_unavailable", message: "telemetry storage missed an upstream deadline" } },
    { status: 503, headers: { "Retry-After": "5" } });
}

function denied(decision: Extract<AuthDecision, { ok: false }>): Response {
  return error(decision.status, decision.status === 503 ? "unavailable" : "unauthorized", decision.message);
}

function logIngestRejection(code: string): void {
  console.error(JSON.stringify({ event: "ingest_rejected", code }));
}

function internal(request: Request, path: string): Request {
  const url = new URL(request.url);
  return new Request(`https://installation${path}${url.search}`, request);
}

function crossSiteWrite(request: Request): boolean {
  if (request.method === "GET" || request.method === "HEAD" || request.method === "OPTIONS") return false;
  const origin = request.headers.get("Origin");
  if (origin !== null && origin !== new URL(request.url).origin) return true;
  return request.headers.get("Sec-Fetch-Site") === "cross-site";
}

function isJson(request: Request): boolean {
  return (request.headers.get("Content-Type") ?? "").split(";")[0]!.trim().toLowerCase() === "application/json";
}

function logMarkerRejection(code: string): void {
  console.error(JSON.stringify({ event: "deploy_mark_rejected", code }));
}

async function markDeployment(request: Request, target: StatsTarget, path: string): Promise<Response> {
  if (bearerToken(request.headers.get("authorization")) === null) {
    logMarkerRejection("unauthorized");
    return error(401, "unauthorized", "a service deploy token is required");
  }
  if (crossSiteWrite(request)) {
    logMarkerRejection("forbidden");
    return error(403, "forbidden", "cross-origin request");
  }
  if (!isJson(request)) {
    logMarkerRejection("unsupported_media_type");
    return error(415, "unsupported_media_type", "application/json required");
  }
  const declared = request.headers.get("content-length");
  if (declared !== null && Number(declared) > MAX_MARKER_BODY_BYTES) {
    logMarkerRejection("too_large");
    return error(413, "too_large", "marker exceeds the body cap");
  }
  return secure(await installationResponse(await target.installation(internal(request, path.slice("/ingest".length)))));
}

async function observe(request: Request, target: StatsTarget, path: string): Promise<Response> {
  const decision = await target.authorize(request);
  if (!decision.ok) return denied(decision);
  const serviceName = /^\/api\/observe\/([a-z][a-z0-9-]{0,31})(?:\/|$)/u.exec(path)?.[1];
  if (serviceName !== undefined && !isObservedService(serviceName) && !await target.serviceExists(serviceName)) return error(404, "not_found", "unknown observed service");
  if (target.observe === null) return error(503, "unavailable", "observability is not available on this target");
  const url = new URL(request.url);
  const service = `https://observe${path.slice(OBSERVE_PREFIX.length)}${url.search}`;
  if (request.method === "GET") {
    if (!APPLICATION_SUMMARY_PATH.test(path)) return secure(negotiated(request, await target.observe(service)));
    const started = performance.now();
    const response = await target.observe(service);
    const headers = new Headers(response.headers);
    if (target.recordBrowserJourney !== undefined) headers.set(UI_JOURNEY_HEADER, "1");
    headers.append("Server-Timing", `app-dispatch;dur=${Math.max(0, performance.now() - started).toFixed(3)}`);
    return secure(negotiated(request, new Response(response.body, { status: response.status, statusText: response.statusText, headers })));
  }
  const write = request.method === "POST" && /^\/api\/observe\/[a-z][a-z0-9-]{0,31}\/issues\/[0-9a-f]{64}\/state$/u.test(path) ? MAX_OBSERVE_BODY_BYTES
    : request.method === "PUT" && /^\/api\/observe\/[a-z][a-z0-9-]{0,31}\/artifacts\/[^/]+\/[^/]+$/u.test(path) ? MAX_ARTIFACT_BYTES
    : null;
  if (write === null) return error(405, "invalid_request", "method not allowed");
  if (request.headers.get("Origin") !== url.origin) return error(403, "forbidden", "cross-origin request");
  const body = await readLimitedText(request, write);
  if (body === null) return error(413, "too_large", "body exceeds the cap");
  return secure(await target.observe(service, { method: request.method, headers: { "Content-Type": request.headers.get("Content-Type") ?? "" }, body }));
}

const OBJECT_ROUTE = /^\/admin\/objects\/(installation|observe:([a-z][a-z0-9-]{0,31}))(\/[a-z/]+)$/u;

async function maintainObject(request: Request, target: StatsTarget, suffix: string): Promise<Response> {
  if (suffix === "/admin/objects") {
    if (request.method !== "GET") return error(405, "invalid_request", "GET required");
    if (!target.observeExports) return Response.json({ objects: ["installation"] });
    const listed = await target.installation(internal(request, "/services"));
    if (!listed.ok) return error(503, "unavailable", "the service list is unavailable");
    const registered = ((await listed.json()) as { services: readonly { name: string }[] }).services.map(service => service.name);
    const services = [...new Set([...OBSERVED_SERVICES, ...registered])].sort();
    return Response.json({ objects: ["installation", ...(target.observe === null ? [] : services.map(service => `observe:${service}`))] });
  }
  const match = OBJECT_ROUTE.exec(suffix);
  if (match === null) return error(404, "not_found", "unknown object route");
  if (request.method === "POST" && !isJson(request)) return error(415, "unsupported_media_type", "application/json required");
  const rest = match[3]!;
  if (match[2] === undefined) return target.installation(internal(request, `/admin${rest}`));
  if (target.observe === null) return error(503, "unavailable", "observability is not available on this target");
  if (!target.observeExports) return error(404, "not_found", "observation stores are not part of the logical backup on this target; back up the stopped data directory");
  const search = new URL(request.url).search;
  return target.observe(`https://observe/${match[2]}/admin${rest}${search}`, {
    method: request.method,
    headers: { "content-type": request.headers.get("content-type") ?? "application/json" },
    ...(request.method === "GET" ? {} : { body: request.body, duplex: "half" })
  } as RequestInit);
}

export async function handleStatsRequest(request: Request, target: StatsTarget): Promise<Response> {
  const path = new URL(request.url).pathname;
  if (path === "/health" && request.method === "GET") return secure(await (target.health?.() ?? Promise.resolve(Response.json({ status: "down", service: "stats", checks: { installation: { status: "down" } } }, { status: 503 }))));
  if (path === INFRA_METRICS_INGEST_PATH) {
    if (request.method !== "POST") return error(405, "invalid_request", "POST required");
    if (!target.metricsAvailable || target.metrics === undefined) return error(503, "unavailable", "infrastructure metrics unavailable");
    const token = bearerToken(request.headers.get("authorization"));
    const authorized = token !== null && await target.authorizeIngest(INFRA_SERVICE, token);
    if (authorized === "unavailable") return error(503, "unavailable", "the ingest credential cannot be checked now");
    if (!authorized) return error(401, "unauthorized", "ingest credential rejected");
    if ((request.headers.get("content-type") ?? "").split(";")[0]?.trim().toLowerCase() !== INFRA_METRICS_MEDIA_TYPE) return error(415, "unsupported_media_type", "metrics content type required");
    const body = await readLimitedText(request, MAX_METRIC_BATCH_BYTES);
    if (body === null) return error(413, "too_large", "batch exceeds the body cap");
    return secure(await target.metrics(new Request("https://metrics/batches", { method: "POST", body })));
  }
  if (path === `/api/observe/${INFRA_SERVICE}/metrics/sources`) {
    if (request.method !== "GET") return error(405, "invalid_request", "GET required");
    const decision = await target.authorize(request);
    if (!decision.ok) return denied(decision);
    if (!target.metricsAvailable || target.metrics === undefined) return error(503, "unavailable", "infrastructure metrics unavailable");
    return secure(await target.metrics(new Request(`https://metrics/sources${new URL(request.url).search}`)));
  }
  if (path === `/api/observe/${INFRA_SERVICE}/metrics/native`) {
    if (request.method !== "GET") return error(405, "invalid_request", "GET required");
    const decision = await target.authorize(request);
    if (!decision.ok) return denied(decision);
    if (!target.metricsAvailable || target.metrics === undefined) return error(503, "unavailable", "infrastructure metrics unavailable");
    return secure(await target.metrics(new Request(`https://metrics/native${new URL(request.url).search}`)));
  }
  if (path.startsWith(`${OBSERVE_PREFIX}/`)) return observe(request, target, path);
  if (RETIRED_INGEST_PATHS.has(path)) {
    logIngestRejection("gone");
    return error(410, "gone", "this ingest protocol was removed; upgrade the agent to one that posts to /ingest/v2/batches");
  }
  if (path === INGEST_PATH) {
    if (request.method !== "POST") return error(405, "invalid_request", "POST required");
    if (bearerToken(request.headers.get("authorization")) === null) {
      logIngestRejection("unauthorized");
      return error(401, "unauthorized", "a host bearer token is required");
    }
    const media = mediaProblem(request.headers);
    if (media !== null) {
      logIngestRejection("invalid_request");
      return error(415, "invalid_request", media);
    }
    const declared = request.headers.get("content-length");
    if (declared !== null && Number(declared) > MAX_BODY_BYTES) {
      logIngestRejection("too_large");
      return error(413, "too_large", "batch exceeds the body cap");
    }
    return secure(await installationResponse(await target.installation(internal(request, "/ingest"))));
  }
  if (request.method === "POST" && SERVICE_MARKER_PATH.test(path)) return markDeployment(request, target, path);
  if (path.startsWith("/ingest/observe/")) {
    const match = /^\/ingest\/observe\/v1\/([a-z][a-z0-9-]{0,31})\/batches$/u.exec(path);
    if (match === null) return error(404, "not_found", "unknown ingest route");
    if (request.method !== "POST") return error(405, "invalid_request", "POST required");
    const token = bearerToken(request.headers.get("authorization"));
    if (token === null) return error(401, "unauthorized", "a service ingest token is required");
    const authorized = await target.authorizeIngest(match[1]!, token);
    if (authorized === "unavailable") return error(503, "unavailable", "the ingest credential cannot be checked now");
    if (!authorized) return error(401, "unauthorized", "ingest credential rejected");
    if (!isJson(request)) return error(415, "unsupported_media_type", "application/json required");
    const declared = request.headers.get("content-length");
    if (declared !== null && Number(declared) > MAX_BATCH_BYTES) return error(413, "too_large", "batch exceeds the body cap");
    if (target.observe === null) return error(503, "unavailable", "observability is not available on this target");
    return secure(await target.observe(`https://observe/${match[1]}/ingest/observe/v1/batches`, {
      method: "POST",
      headers: { "content-type": request.headers.get("content-type") ?? "application/json" },
      body: request.body,
      duplex: "half"
    } as RequestInit));
  }
  if (path.startsWith("/api/v1/")) {
    const decision = await target.authorize(request);
    if (!decision.ok) return denied(decision);
    if (crossSiteWrite(request)) return error(403, "forbidden", "cross-origin request");
    const suffix = path.slice("/api/v1".length);
    if (path === "/api/v1/runtime" && target.runtime !== undefined) return request.method === "GET" ? secure(Response.json(target.runtime())) : error(405, "invalid_request", "GET required");
    if (path === UI_JOURNEY_PATH) {
      if (request.method !== "POST") return error(405, "invalid_request", "POST required");
      if (target.recordBrowserJourney === undefined) return error(503, "unavailable", "browser observations are unavailable");
      if (!isJson(request)) return error(415, "unsupported_media_type", "application/json required");
      const body = await readLimitedText(request, MAX_UI_JOURNEY_BYTES);
      if (body === null) return error(413, "too_large", "observation exceeds the body cap");
      let parsed: unknown;
      try { parsed = JSON.parse(body); } catch { return error(400, "invalid_request", "invalid observation"); }
      const journey = decodeBrowserJourney(parsed, Date.now());
      if (journey === null) return error(400, "invalid_request", "invalid observation");
      target.recordBrowserJourney(journey);
      return secure(Response.json({ admitted: true }, { status: 202 }));
    }
    if (suffix === "/capabilities") return request.method === "GET" ? secure(Response.json(target.capabilities)) : error(405, "invalid_request", "GET required");
    if (suffix === "/admin/objects" || suffix.startsWith("/admin/objects/")) return secure(await maintainObject(request, target, suffix));
    if (!/^\/(hosts|admin\/hosts|projects|services|admin\/services)(\/[A-Za-z0-9:_-]+)*$/u.test(suffix)) return error(404, "not_found", "unknown API route");
    if (request.method === "POST" && SERVICE_DEPLOYMENTS_SUFFIX.test(suffix)) return error(405, "invalid_request", "post deploy markers to /ingest/services/NAME/deployments");
    if (request.method === "POST" && (suffix === "/admin/hosts" || suffix === "/admin/services" || HOST_RETIRE_SUFFIX.test(suffix)) && !isJson(request)) return error(415, "unsupported_media_type", "application/json required");
    if (request.method === "PATCH" && (suffix.startsWith("/admin/services/") || suffix.startsWith("/admin/hosts/")) && !isJson(request)) return error(415, "unsupported_media_type", "application/json required");
    const response = await installationResponse(await target.installation(internal(request, suffix)));
    return secure(negotiated(request, response));
  }
  if (request.method !== "GET" && request.method !== "HEAD") return error(405, "invalid_request", "method not allowed");
  const decision = await target.authorize(request);
  if (!decision.ok) return denied(decision);
  const asset = await target.assets(request);
  return secure(asset, path.startsWith("/assets/") && asset.status < 400 ? ASSET_CACHE : "no-store");
}
