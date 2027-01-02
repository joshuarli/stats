import { readFileSync } from "node:fs";
import { join } from "node:path";
import type { SQLInputValue } from "node:sqlite";
import { handleStatsRequest, type StatsTarget } from "../../src/core/http.ts";
import type { SqlDatabase } from "../../src/core/sql.ts";
import { nodeSqlScopes } from "../../src/node/sql.ts";
import { encodeFrame, type SourceBatch } from "../../src/ingest/encode.ts";
import { INGEST_MEDIA_TYPE } from "../../src/ingest/http.ts";
import type { OperationSink } from "../../src/operations.ts";
import { FIXTURES, openHarness, type Harness } from "../node/support.ts";

export const ORIGIN = "https://example.com";
export const INGEST_URL = `${ORIGIN}/ingest/v2/batches`;
export const ACK_TYPE = "application/vnd.stats.ingest-ack.v2";
const IDENTITY = "x-test-identity";

export interface Receiver extends Harness {
  readonly sql: SqlDatabase;
  fetch(target: string, init?: RequestInit): Promise<Response>;
  /** A request with a trusted identity. */
  admin(path: string, init?: RequestInit): Promise<Response>;
  exec<Row = Record<string, unknown>>(query: string, ...bindings: SQLInputValue[]): Row[];
  createHost(name?: string): Promise<{ hostId: string; token: string }>;
  post(token: string | null, body: BodyInit, headers?: Record<string, string>): Promise<Response>;
}

/** The public routes over an in-memory installation, without a listening socket. */
export function openReceiver(observe?: StatsTarget["observe"], operations?: OperationSink): Receiver {
  const harness = openHarness({ probesServices: false, ...(operations === undefined ? {} : { operations }) });
  const installation = (request: Request) => harness.core.fetch(request);
  const target: StatsTarget = {
    health: () => installation(new Request("https://installation/health")),
    authorize: request => Promise.resolve(request.headers.has(IDENTITY) ? { ok: true } : { ok: false, status: 401, message: "a trusted identity is required" }),
    authorizeIngest: async (service, token) => {
      const response = await installation(new Request("https://installation/ingest/observe-auth", { method: "POST", headers: { "x-observe-service": service, authorization: `Bearer ${token}` } }));
      return response.status >= 500 ? "unavailable" : response.status === 204;
    },
    serviceExists: async service => (await installation(new Request(`https://installation/services/${service}`))).status === 200,
    metrics: () => Promise.resolve(new Response(null, { status: 503 })),
    installation,
    assets: () => Promise.resolve(new Response(null, { status: 404 })),
    observe: observe ?? (() => Promise.resolve(new Response(null, { status: 503 })))
  };
  const fetch = (url: string, init?: RequestInit) => handleStatsRequest(new Request(url, init), target);
  return {
    ...harness,
    sql: nodeSqlScopes(harness.db).open(),
    fetch,
    admin(path, init = {}) {
      const headers = new Headers(init.headers);
      headers.set(IDENTITY, "tester");
      return fetch(`${ORIGIN}/api/v1${path}`, { ...init, headers });
    },
    exec: <Row>(query: string, ...bindings: SQLInputValue[]) => harness.db.prepare(query).all(...bindings).map(row => ({ ...row })) as Row[],
    async createHost(name = "test") {
      const result = await harness.core.createHost(name);
      if (!result.ok) throw new Error(result.message);
      return result.value;
    },
    post: (token, body, headers = {}) => fetch(INGEST_URL, { method: "POST", headers: { ...(token === null ? {} : { Authorization: `Bearer ${token}` }), "Content-Type": INGEST_MEDIA_TYPE, ...headers }, body })
  };
}

export function fixtureText(relative: string): string {
  return readFileSync(join(FIXTURES, relative), "utf8");
}

export function source(name: string): SourceBatch {
  return JSON.parse(fixtureText(`sources/${name}.json`)) as SourceBatch;
}

export function frameFor(name: string, hostId: string, options: { readonly delta?: boolean } = {}): Uint8Array<ArrayBuffer> {
  return encodeFrame({ ...source(name), hostId }, options);
}

export interface DecodedAck { readonly accepted: number; readonly duplicates: number; readonly rejected: readonly { readonly seq: string; readonly code: "invalid_sample" | "too_old" | "conflict" }[] }

export async function readAck(response: Response): Promise<DecodedAck> {
  if (response.status !== 200 || response.headers.get("content-type") !== ACK_TYPE) throw new Error(`expected an acknowledgment, got ${response.status} ${response.headers.get("content-type")}: ${await response.text()}`);
  const bytes = new Uint8Array(await response.arrayBuffer());
  if (String.fromCharCode(...bytes.subarray(0, 4)) !== "STA2" || bytes[4] !== 2) throw new Error("not an STA2 body");
  let offset = 5;
  const varint = (): bigint => {
    let value = 0n;
    for (let shift = 0n; ; shift += 7n) {
      const byte = bytes[offset++]!;
      value |= BigInt(byte & 0x7f) << shift;
      if ((byte & 0x80) === 0) return value;
    }
  };
  const accepted = Number(varint());
  const duplicates = Number(varint());
  const count = Number(varint());
  const codes = ["", "invalid_sample", "too_old", "conflict"] as const;
  const rejected = Array.from({ length: count }, () => {
    const seq = varint().toString();
    const code = codes[bytes[offset++]!];
    if (code === undefined || code === "") throw new Error("unknown rejection code");
    return { seq, code };
  });
  if (offset !== bytes.length) throw new Error("trailing acknowledgment bytes");
  return { accepted, duplicates, rejected };
}
