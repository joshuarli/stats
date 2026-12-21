import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, rmSync, statSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { test } from "node:test";
import { runExampleProducer } from "../support/example-producer.ts";
import { startLocalNode } from "../support/local-node.ts";
import { runCli } from "./support.ts";

const SCRATCH = resolve(import.meta.dirname, "../../../.work/tmp");

interface Envelope<P> {
  readonly project: string | null;
  readonly windows: readonly { readonly fromMs: number; readonly toMs: number }[];
  readonly payload: P;
  readonly error?: { readonly code: string };
}
interface Application {
  readonly source: string;
  readonly buckets: { readonly fromMs: number; readonly toMs: number; readonly stepMs: number; readonly items: readonly { readonly atMs: number; readonly events: number; readonly failed: number }[] };
  readonly operations: readonly { readonly operation: string; readonly events: number; readonly failed: number }[];
  readonly frames?: { readonly complete: boolean; readonly gaps: readonly string[]; readonly totals: { readonly operations: number; readonly successes: number; readonly failures: number }; readonly operations: readonly { readonly operation: string; readonly events: number; readonly failed: number }[] };
}

const PROBE_PERIOD_MS = 60_000;
const PROBE_MARGIN_MS = 10_000;

// The node probes every service at each minute boundary, so a service created just before one is already probed when it is first checked.
async function beforeNextProbe(): Promise<void> {
  const untilBoundary = PROBE_PERIOD_MS - (Date.now() % PROBE_PERIOD_MS);
  if (untilBoundary < PROBE_MARGIN_MS) await new Promise(done => setTimeout(done, untilBoundary + 500));
}

await test("a fresh service is registered, instrumented and read back through bounded statsctl JSON on the local stack", async () => {
  mkdirSync(SCRATCH, { recursive: true });
  const scratch = mkdtempSync(join(SCRATCH, "onboarding-"));
  const local = await startLocalNode(join(scratch, "state"));
  try {
    const env = { STATS_URL: local.statsUrl, STATSCTL_TARGET: "node" };
    const credentialFile = join(scratch, "shop.json");
    await beforeNextProbe();
    const created = await runCli(["service", "create", "--name", "shop", "--host", local.hostId, "--health-url", `${local.healthUrl}?service=shop`, "--credential-file", credentialFile], env);
    assert.equal(created.code, 0, created.stdout + created.stderr);
    assert.equal(statSync(credentialFile).mode & 0o777, 0o600);
    assert.doesNotMatch(created.stdout + created.stderr, /nft_|ingest_/u, "a token was printed");

    const unprobed = await runCli(["service", "check", "--service", "shop", "--json"], env);
    assert.equal(unprobed.code, 5, "no probe and no marker is pending, not healthy");
    assert.equal((JSON.parse(unprobed.stdout) as Envelope<{ probe: { state: string } }>).payload.probe.state, "unavailable");

    // Written three minutes ago, so the whole-minute read below already covers it.
    const stats = await runExampleProducer({ service: "shop", credentialFile, endpoint: local.ingestOrigin, release: "local1", ok: 50, fail: 3, clockOffsetMs: 180_000 });
    assert.equal(stats.lastError, null);
    assert.equal(stats.dropped, 0);
    assert.ok(stats.sent > 0);

    const read = await runCli(["observe", "application", "--service", "shop", "--window", "1h", "--json"], env);
    assert.equal(read.code, 0, read.stdout + read.stderr);
    const application = JSON.parse(read.stdout) as Envelope<Application>;
    assert.equal(application.project, "shop");
    assert.equal(application.payload.source, "application");
    const detail = application.payload.operations.find(row => row.operation === "cart.view");
    assert.ok(detail !== undefined && detail.events > 0 && detail.events < 50, "sampled detail is a subset");
    const frames = application.payload.frames;
    assert.ok(frames !== undefined, "frame coverage is reported");
    assert.deepEqual(frames.totals, { operations: 58, successes: 55, failures: 3 });
    assert.deepEqual(frames.operations.map(row => [row.operation, row.events, row.failed]), [["cart.view", 50, 0], ["checkout", 8, 3]]);
    assert.equal(frames.complete, false, "a one-hour window longer than the producer's lifetime is not fully covered");
    assert.ok(frames.gaps.length > 0);
    assert.ok(application.payload.buckets.items.length > 0);

    const toMs = Math.floor(Date.now() / 60_000) * 60_000;
    const exact = await runCli(["observe", "application", "--service", "shop", "--from", String(toMs - 7_200_000), "--to", String(toMs), "--json"], env);
    assert.equal(exact.code, 0, exact.stdout + exact.stderr);
    const exactBody = JSON.parse(exact.stdout) as Envelope<Application>;
    assert.deepEqual(exactBody.windows, [{ fromMs: toMs - 7_200_000, toMs }]);
    assert.equal(exactBody.payload.buckets.stepMs, 60_000);
    assert.ok(exactBody.payload.buckets.items.length > 0 && exactBody.payload.buckets.items.every(bucket => bucket.atMs % 60_000 === 0));

    const marked = await runCli(["deploy", "mark", "--service", "shop", "--version", "local1", "--token-file", credentialFile, "--json"], env);
    assert.equal(marked.code, 0, marked.stdout + marked.stderr);
    const inspected = await runCli(["service", "inspect", "--service", "shop", "--json"], env);
    assert.equal((JSON.parse(inspected.stdout) as Envelope<{ latest: { version: string } }>).payload.latest.version, "local1");

    const usage = await runCli(["services", "usage", "--window", "1h", "--json"], env);
    assert.equal(usage.code, 0, usage.stderr);
    const rows = (JSON.parse(usage.stdout) as Envelope<{ hosts: { services: { service: string; reported: boolean; cgroup: { state: string; detail: string } }[] }[] }>).payload.hosts.flatMap(host => host.services);
    assert.deepEqual(rows, [{ service: "shop", reported: false, cgroup: { state: "not_listed", detail: "the host agent lists no services; register a unit and add {\"name\":\"shop\",\"unit\":UNIT} to the agent's services" }, cpuMeanCores: null, cpuPeakCores: null, memoryBytes: null, cpuShareOfBusiest: null }], "no cgroup data stays null, never zero, and says why");

    const policy = join(scratch, "policy.json");
    writeFileSync(policy, JSON.stringify({ schema: "statsctl-policy/1", id: "shop-cpu", hypothesis: "The release uses at least 10% less host CPU.", service: "shop", metric: "host.cpu", direction: "decrease", minChangePercent: 10, floor: 2, window: "1h" }));
    const second = await runCli(["deploy", "mark", "--service", "shop", "--version", "local2", "--token-file", credentialFile], env);
    assert.equal(second.code, 0, second.stdout + second.stderr);
    const verdict = await runCli(["verify", "--service", "shop", "--deployment", "latest", "--policy", policy, "--json"], env);
    assert.equal(verdict.code, 5, "an unsettled window is pending, not a pass");
    assert.equal((JSON.parse(verdict.stdout) as Envelope<{ verdict: string }>).payload.verdict, "pending");

    const ghost = await runCli(["observe", "application", "--service", "ghost", "--window", "1h", "--json"], env);
    assert.equal(ghost.code, 4);
    assert.equal((JSON.parse(ghost.stdout) as Envelope<never>).error?.code, "not_found");
  } finally {
    await local.close();
    rmSync(scratch, { recursive: true, force: true });
  }
});
