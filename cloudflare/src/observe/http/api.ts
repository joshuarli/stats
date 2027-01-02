import type { IssueState } from "../core/store.ts";
import type { ObserveService } from "../core/service.ts";
import { MAX_PAGE_SIZE } from "../core/limits.ts";
import { VERSION } from "../core/model.ts";
import { decodeBatch } from "../ingest/codec.ts";
import { ANY_BACKEND, HOST, MAX_BATCH_BYTES, OPERATION, OUTCOME, RELEASE, WORKLOAD_BACKENDS, WORKLOAD_GROUPINGS, type ExternalFilter } from "../ingest/model.ts";
import type { WorkloadFilter, WorkloadQuery } from "../application/workloads.ts";
import { readLimitedText } from "../../body.ts";

const FINGERPRINT = /^[0-9a-f]{64}$/u;
const CURSOR = /^\d{1,16}\.[0-9a-f]{1,64}$/u;
const MAX_BODY_BYTES = 256;

class BadRequest extends Error {}

function json(value: unknown, status = 200): Response {
  return Response.json(value, { status, headers: { "Cache-Control": "no-store" } });
}

function failure(status: number, code: string, message: string): Response {
  return json({ error: { code, message } }, status);
}

function params(url: URL, allowed: readonly string[]): Map<string, string> {
  const values = new Map<string, string>();
  for (const [key, value] of url.searchParams) {
    if (!allowed.includes(key) || values.has(key)) throw new BadRequest(`unexpected query parameter ${key}`);
    values.set(key, value);
  }
  return values;
}

function page(values: Map<string, string>): { cursor?: string; limit?: number } {
  const result: { cursor?: string; limit?: number } = {};
  const cursor = values.get("cursor");
  if (cursor !== undefined) {
    if (!CURSOR.test(cursor)) throw new BadRequest("invalid cursor");
    result.cursor = cursor;
  }
  const limit = values.get("limit");
  if (limit !== undefined) {
    const value = Number(limit);
    if (!/^\d{1,3}$/u.test(limit) || value < 1 || value > MAX_PAGE_SIZE) throw new BadRequest("invalid limit");
    result.limit = value;
  }
  return result;
}

function issueState(value: unknown): IssueState {
  if (value === "open" || value === "resolved") return value;
  throw new BadRequest("state must be open or resolved");
}

function milliseconds(values: Map<string, string>, key: string): number | undefined {
  const value = values.get(key);
  if (value === undefined) return undefined;
  if (!/^\d{1,16}$/u.test(value)) throw new BadRequest(`invalid ${key}`);
  return Number(value);
}

const WORKLOAD_FILTERS: Readonly<Record<keyof WorkloadFilter, (value: string) => boolean>> = {
  host: value => HOST.test(value),
  release: value => RELEASE.test(value),
  backend: value => value === ANY_BACKEND || (WORKLOAD_BACKENDS as readonly string[]).includes(value),
  operation: value => OPERATION.test(value),
  outcome: value => OUTCOME.test(value)
};

function workloadQuery(url: URL): WorkloadQuery {
  const names = Object.keys(WORKLOAD_FILTERS) as (keyof WorkloadFilter)[];
  const values = params(url, ["from", "to", "by", ...names]);
  const by = WORKLOAD_GROUPINGS.find(grouping => grouping === values.get("by"));
  if (by === undefined) throw new BadRequest(`by must be one of ${WORKLOAD_GROUPINGS.join(", ")}`);
  const filter: { -readonly [K in keyof WorkloadFilter]: WorkloadFilter[K] } = {};
  for (const name of names) {
    const value = values.get(name);
    if (value === undefined) continue;
    if (!WORKLOAD_FILTERS[name](value)) throw new BadRequest(`invalid ${name}`);
    filter[name] = value;
  }
  const fromMs = milliseconds(values, "from");
  const toMs = milliseconds(values, "to");
  return { by, filter, ...(fromMs === undefined ? {} : { fromMs }), ...(toMs === undefined ? {} : { toMs }) };
}

async function readState(request: Request): Promise<IssueState> {
  if (!(request.headers.get("content-type") ?? "").toLowerCase().startsWith("application/json")) throw new BadRequest("application/json required");
  const text = await request.text();
  if (new TextEncoder().encode(text).length > MAX_BODY_BYTES) throw new BadRequest("body too large");
  let body: unknown;
  try {
    body = JSON.parse(text);
  } catch {
    throw new BadRequest("body must be valid JSON");
  }
  if (typeof body !== "object" || body === null || Object.keys(body).some(key => key !== "state")) throw new BadRequest("body must be {\"state\": ...}");
  return issueState((body as { state?: unknown }).state);
}

export async function handleApi(request: Request, path: string, store: ObserveService, service: string, nowMs: number = Date.now()): Promise<Response> {
  const url = new URL(request.url);
  try {
    if (path === "/ingest/observe/v1/batches") {
      if (request.method !== "POST") return failure(405, "invalid_request", "method not allowed");
      params(url, []);
      if (!(request.headers.get("content-type") ?? "").toLowerCase().startsWith("application/json")) return failure(415, "unsupported_media_type", "application/json required");
      const declared = request.headers.get("content-length");
      if (declared !== null && Number(declared) > MAX_BATCH_BYTES) return failure(413, "too_large", `batch exceeds ${MAX_BATCH_BYTES} bytes`);
      const body = await readLimitedText(request, MAX_BATCH_BYTES);
      if (body === null) return failure(413, "too_large", `batch exceeds ${MAX_BATCH_BYTES} bytes`);
      const decoded = decodeBatch(body, { service, nowMs });
      if (!decoded.ok) return failure(400, decoded.code, decoded.message);
      const result = await store.ingestExternal(service, decoded.batch.events, decoded.batch.intervals, decoded.batch.producer);
      if (!result.ok) {
        switch (result.code) {
          case "rate_limited": return failure(429, result.code, "too many batches in this minute");
          case "event_conflict": return failure(409, result.code, "an event id or interval frame was already stored with different content");
          case "expired_event": return failure(400, result.code, "an unknown event is no newer than events already removed from this service");
        }
      }
      return json({ accepted: result.accepted, duplicate: result.duplicate }, result.accepted > 0 ? 202 : 200);
    }
    if (request.method === "POST") {
      const state = /^\/issues\/([0-9a-f]{64})\/state$/u.exec(path);
      if (state === null) return failure(405, "invalid_request", "method not allowed");
      params(url, []);
      return await store.setIssueState(state[1]!, await readState(request)) ? new Response(null, { status: 204 }) : failure(404, "not_found", "issue not found");
    }
    if (request.method !== "GET") return failure(405, "invalid_request", "method not allowed");
    if (path === "/issues") {
      const values = params(url, ["state", "introducedIn", "cursor", "limit"]);
      const state = values.get("state");
      const introducedIn = values.get("introducedIn");
      if (introducedIn !== undefined && !VERSION.test(introducedIn)) throw new BadRequest("invalid version");
      return json(await store.issues({ ...page(values), ...(state === undefined ? {} : { state: issueState(state) }), ...(introducedIn === undefined ? {} : { introducedIn }) }));
    }
    const issue = /^\/issues\/([^/]+)$/u.exec(path);
    if (issue !== null) {
      if (!FINGERPRINT.test(issue[1]!)) throw new BadRequest("invalid issue id");
      params(url, []);
      const value = await store.issue(issue[1]!);
      return value === null ? failure(404, "not_found", "issue not found or expired") : json(value);
    }
    const occurrences = /^\/issues\/([^/]+)\/occurrences$/u.exec(path);
    if (occurrences !== null) {
      if (!FINGERPRINT.test(occurrences[1]!)) throw new BadRequest("invalid issue id");
      return json(await store.occurrences(occurrences[1]!, page(params(url, ["cursor", "limit"]))));
    }
    if (path === "/external/telemetry" || path === "/external/telemetry/summary") {
      const values = params(url, ["from", "to"]);
      const fromMs = milliseconds(values, "from");
      const toMs = milliseconds(values, "to");
      const filter = { ...(fromMs === undefined ? {} : { fromMs }), ...(toMs === undefined ? {} : { toMs }) };
      if (path !== "/external/telemetry/summary") return json(await store.applicationTelemetry(service, filter));
      const started = performance.now();
      const result = await store.applicationSummary(service, filter);
      const storeMs = performance.now() - started;
      const encoding = performance.now();
      const response = json(result.data);
      response.headers.set("Server-Timing", `app-store;dur=${storeMs.toFixed(3)}, app-query;dur=${result.queryMs.toFixed(3)}, app-issues;dur=${result.issuesMs.toFixed(3)}, app-read;dur=${result.readMs.toFixed(3)}, app-encode;dur=${(performance.now() - encoding).toFixed(3)}`);
      return response;
    }
    if (path === "/external/producers") {
      params(url, []);
      return json(await store.externalProducers(service));
    }
    if (path === "/external/incident") {
      params(url, []);
      return json(await store.incident(service));
    }
    if (path === "/external/operations") {
      const values = params(url, ["from", "to"]);
      const fromMs = milliseconds(values, "from");
      const toMs = milliseconds(values, "to");
      return json(await store.externalOperations(service, { ...(fromMs === undefined ? {} : { fromMs }), ...(toMs === undefined ? {} : { toMs }) }));
    }
    if (path === "/external/workloads") return json(await store.workloads(service, workloadQuery(url)));
    if (path === "/external") {
      const values = params(url, ["from", "to", "limit", "frames"]);
      const filter: { -readonly [K in keyof ExternalFilter]: ExternalFilter[K] } = {};
      const fromMs = milliseconds(values, "from");
      const toMs = milliseconds(values, "to");
      if (fromMs !== undefined) filter.fromMs = fromMs;
      if (toMs !== undefined) filter.toMs = toMs;
      const limit = values.get("limit");
      if (limit !== undefined) {
        const value = Number(limit);
        if (!/^\d{1,4}$/u.test(limit) || value < 1 || value > 5000) throw new BadRequest("invalid limit");
        filter.limit = value;
      }
      const frames = values.get("frames");
      if (frames !== undefined) {
        if (frames !== "0") throw new BadRequest("invalid frames");
        filter.frames = false;
      }
      return json(await store.external(service, filter));
    }
    return failure(404, "not_found", "unknown observe route");
  } catch (error) {
    if (error instanceof BadRequest) return failure(400, "invalid_request", error.message);
    if (error instanceof RangeError) return failure(400, "invalid_request", error.message);
    throw error;
  }
}
