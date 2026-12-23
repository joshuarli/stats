import { join } from "node:path";
import { readFileSync } from "node:fs";
import { LOGIN } from "../cli/node-server.ts";
import { runCli } from "../cli/support.ts";
import type { LocalNode } from "./local-node.ts";
import { HostSeries, SAMPLE_STEP_MS, SAMPLES_PER_BUCKET, type HostLevels } from "./service-data.ts";

const MINUTE_MS = 60_000;
const BUCKET_MS = SAMPLES_PER_BUCKET * SAMPLE_STEP_MS;
/** The host ingest takes 6 requests a minute. */
const BUCKETS = 6;
const QUIET: HostLevels = { cpuPercent: 15, memoryUsedPercent: 40, netBytesPerSec: 1_000_000, diskBytesPerSec: 500_000, cpuPressure: 1 };
const LOADED: HostLevels = { ...QUIET, cpuPercent: 95, cpuPressure: 40 };

export interface BoxesFleet {
  /** Registered without a profile, reporting, ran the previous release. */
  readonly permanent: string;
  /** Economical and short of CPU, ran both releases. */
  readonly economical: string;
  /** Ephemeral, ran containers, then retired. */
  readonly ephemeral: string;
  /** Registered for the service, never sent a sample or an event. */
  readonly silent: string;
}

interface Receipt {
  readonly host: string;
  readonly operation: string;
  readonly release: string;
  readonly outcome: "ok" | "failed" | "cancelled" | "lost";
  readonly durationMs: number | null;
  readonly minutesAgo: number;
}

/** Receipts as Boxes sends them: `lost` has no known duration, and every outcome but `ok` carries a code. */
function receipts({ permanent, economical, ephemeral }: BoxesFleet): Receipt[] {
  const native = { operation: "boxes.job.native" }, container = { operation: "boxes.job.container" };
  const jobs = (count: number, firstMinutesAgo: number, receipt: Omit<Receipt, "outcome" | "durationMs" | "minutesAgo">, durationMs: number): Receipt[] =>
    Array.from({ length: count }, (_, index) => ({ ...receipt, outcome: "ok", durationMs: durationMs + index * 1_000, minutesAgo: firstMinutesAgo - index }));
  return [
    ...jobs(8, 55, { ...native, host: permanent, release: "0.4.0" }, 60_000),
    ...jobs(4, 45, { ...native, host: economical, release: "0.4.0" }, 90_000),
    ...jobs(6, 30, { ...native, host: economical, release: "0.5.0" }, 40_000),
    ...jobs(5, 30, { ...container, host: ephemeral, release: "0.5.0" }, 120_000),
    { ...native, host: permanent, release: "0.4.0", outcome: "failed", durationMs: 5_000, minutesAgo: 40 },
    { ...native, host: economical, release: "0.5.0", outcome: "cancelled", durationMs: 7_000, minutesAgo: 20 },
    { ...container, host: ephemeral, release: "0.5.0", outcome: "lost", durationMs: null, minutesAgo: 15 },
    { operation: "boxes.env.create", host: economical, release: "0.5.0", outcome: "ok", durationMs: 900, minutesAgo: 31 },
    { operation: "boxes.job.detach", host: economical, release: "0.5.0", outcome: "ok", durationMs: 30, minutesAgo: 31 }
  ];
}

const CODES = { failed: "exit_nonzero", cancelled: "killed", lost: "lost" } as const;

async function post(url: string, body: BodyInit, headers: Readonly<Record<string, string>>): Promise<Response> {
  const response = await fetch(url, { method: "POST", headers, body });
  if (!response.ok) throw new Error(`${new URL(url).pathname} answered ${response.status}: ${await response.text()}`);
  return response;
}

/** Four hosts and an hour of Boxes work on a local node, sent through the same routes production uses. */
export async function seedBoxesFleet(local: LocalNode, scratch: string): Promise<BoxesFleet> {
  const { ingestOrigin, statsUrl, hostId: permanent } = local;
  const admin = { "content-type": "application/json", "tailscale-user-login": LOGIN };
  const register = async (name: string, profile: string) => await (await post(`${ingestOrigin}/api/v1/admin/hosts`, JSON.stringify({ name, collection: { profile } }), admin)).json() as { hostId: string; token: string };
  const [economical, ephemeral, silent] = [await register("boxes", "economical"), await register("worker-1", "ephemeral"), await register("worker-2", "ephemeral")];
  const firstBucketMs = Date.now() - BUCKETS * BUCKET_MS;
  for (const [host, levels] of [[economical, LOADED], [ephemeral, QUIET]] as const) {
    const series = new HostSeries(host.hostId);
    for (let index = 0; index < BUCKETS; index += 1) await post(`${ingestOrigin}/ingest/v2/batches`, series.bucketFrame(firstBucketMs + index * BUCKET_MS, levels), { authorization: `Bearer ${host.token}`, "content-type": "application/vnd.stats.ingest.v2" });
  }
  const fleet = { permanent, economical: economical.hostId, ephemeral: ephemeral.hostId, silent: silent.hostId };
  const env = { STATS_URL: statsUrl, STATSCTL_TARGET: "node" };
  const credentialFile = join(scratch, "boxes.json");
  const created = await runCli(["service", "create", "--name", "boxes", "--lifecycle", "finite", "--host", Object.values(fleet).join(","), "--credential-file", credentialFile], env);
  if (created.code !== 0) throw new Error(created.stdout + created.stderr);
  const { ingestToken } = JSON.parse(readFileSync(credentialFile, "utf8")) as { ingestToken: string };
  const now = Date.now();
  const events = receipts(fleet).map(({ minutesAgo, durationMs, outcome, ...receipt }, index) => ({
    schemaVersion: 1, eventId: `xsh1:${String(index).padStart(40, "0")}`, atMs: now - minutesAgo * MINUTE_MS, ...receipt, service: "boxes", outcome,
    durationMs: durationMs ?? 0, work: durationMs === null ? { duration_unknown: 1 } : { copies: 1 }, ...(outcome === "ok" ? {} : { error: { code: CODES[outcome] } })
  }));
  await post(`${ingestOrigin}/ingest/observe/v1/boxes/batches`, JSON.stringify({ events, producer: { name: "stats-xsh", version: "0.1.0" } }), { authorization: `Bearer ${ingestToken}`, "content-type": "application/json" });
  const retired = await runCli(["host", "retire", "--host", fleet.ephemeral, "--reason", "worker destroyed after its jobs"], env);
  if (retired.code !== 0) throw new Error(retired.stdout + retired.stderr);
  return fleet;
}
