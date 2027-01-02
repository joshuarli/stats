import assert from "node:assert/strict";
import { mkdirSync, rmSync, writeFileSync } from "node:fs";
import type { AddressInfo } from "node:net";
import { join } from "node:path";
import { mock, test } from "node:test";
import { installSqlCounter } from "../support/sql-count.ts";
import { arrivalMs, sampleAt } from "../support/samples.ts";
import { encodeFrame } from "../../src/ingest/encode.ts";
import { MetricStore } from "../../src/metrics/store.ts";
import { openAssets } from "../../src/node/assets.ts";
import { openNodeInstallation } from "../../src/node/installation.ts";
import { NodeRuntime } from "../../src/node/runtime.ts";
import { createStatsServer, observeHandler } from "../../src/node/server.ts";
import { FULL_DETAIL, fixtureSource, scratchDirectory } from "./support.ts";

/**
 * The self-observation budget of docs/roadmap.md#self-observation-cost-budget, per unit of work. Counts, not timings:
 * every figure is exact and repeats. Raising a cap changes what Stats spends observing itself and needs the roadmap table changed with it.
 * The 10 s tick cap is the measured steady-state cost (BEGIN, one insert, COMMIT); the roadmap's 5 would admit two regressions.
 */
const BUDGET = {
  ingestFrame: { events: 0, rows: 0, executions: 0 },
  runtimeTick: { transactions: 1, rows: 2, executions: 3, payloadBytes: 2000 },
  apiRead: { events: 1, rows: 3, transactions: 1 },
  failedRead: { events: 2 },
  cancelledRead: { events: 2 },
  /** The shipped SELF_TELEMETRY policy over 100 polled reads and a shutdown: detail events and frames written to the observation stores. Measured 3; the unsampled polls cost 100. */
  sampledPolls: { reads: 100, rows: 10 }
} as const;

const counter = installSqlCounter();
const observeFile = (file: string): boolean => file.includes(".observe/");
const metricsFile = (file: string): boolean => file.endsWith("/metrics.sqlite");

interface Work { readonly events: number; readonly rows: number; readonly executions: number; readonly transactions: number }

await test("self-observation stays within its budget per unit of work", async () => {
  const directory = scratchDirectory("node-self-observation-budget");
  const assets = join(directory, "assets");
  mkdirSync(assets);
  writeFileSync(join(assets, "index.html"), "stats");
  const batch = fixtureSource("sources/linux-normal.json");
  const template = (batch.samples as Record<string, unknown>[])[0]!;
  let nowMs = arrivalMs(1);
  let metrics: MetricStore | undefined;
  const runtime = new NodeRuntime(() => metrics!, 3_600_000);
  const installation = openNodeInstallation({ path: join(directory, "stats.sqlite"), release: "release-123", telemetry: FULL_DETAIL, runtime, clock: { now: () => nowMs } });
  metrics = new MetricStore(join(directory, "metrics.sqlite"), runtime.database("metrics:infra", join(directory, "metrics.sqlite")));
  const application = installation.application!;
  const server = createStatsServer({ metrics: async () => Response.json({}), installation: request => installation.core.fetch(request), observe: observeHandler(installation), assets: await openAssets(assets), transport: "tcp", application, runtime });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  const origin = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
  const settle = async (): Promise<void> => { await new Promise<void>(resolve => setImmediate(resolve)); await application.flush(); };

  /** What the observed files did while `act` ran: events admitted, rows the statements changed, executions and transactions. */
  async function measure(accept: (file: string) => boolean, act: () => unknown): Promise<Work> {
    await settle();
    const before = { counts: counter.counts(accept), events: application.stats().admitted };
    await act();
    await settle();
    const after = { counts: counter.counts(accept), events: application.stats().admitted };
    const executions = (counts: ReturnType<typeof counter.counts>): number => counts.statements + counts.meter + counts.control;
    return { events: after.events - before.events, rows: after.counts.rows - before.counts.rows, executions: executions(after.counts) - executions(before.counts), transactions: after.counts.transactions - before.counts.transactions };
  }

  try {
    const created = await installation.core.createHost("budget");
    assert.ok(created.ok);
    const { hostId, token } = created.value;
    let index = 0;
    const ingest = async (): Promise<void> => {
      nowMs = arrivalMs(index * 2 + 1);
      const body = encodeFrame({ ...batch, hostId, samples: [sampleAt(template, index * 2), sampleAt(template, index * 2 + 1)] });
      index += 1;
      const response = await fetch(`${origin}/ingest/v2/batches`, { method: "POST", headers: { authorization: `Bearer ${token}`, "content-type": "application/vnd.stats.ingest.v2" }, body });
      await response.arrayBuffer();
      assert.equal(response.status, 200);
    };
    const hosts = async (): Promise<void> => {
      const response = await fetch(`${origin}/api/v1/hosts`, { headers: { "tailscale-user-login": "owner@example.com" } });
      await response.arrayBuffer();
      assert.equal(response.status, 200);
    };
    for (let warm = 0; warm < 3; warm += 1) { await ingest(); await hosts(); runtime.sample(); }

    // A host ingest frame is not observed: no event, no row, no execution in any observation store.
    const installationWork = await measure(file => !observeFile(file) && !metricsFile(file), ingest);
    assert.ok(installationWork.executions > 0 && installationWork.rows > 0, "the frame did no installation work, so the measurement proves nothing");
    for (let frame = 0; frame < 3; frame += 1) {
      const work = await measure(observeFile, ingest);
      assert.deepEqual({ events: work.events, rows: work.rows, executions: work.executions }, BUDGET.ingestFrame, `ingest frame ${frame}`);
    }

    // One 10 s runtime sample: one transaction, one stored row.
    const record = mock.method(metrics, "recordNativeRuntime");
    const tick = await measure(metricsFile, () => runtime.sample());
    const payloadBytes = new TextEncoder().encode(record.mock.calls.at(-1)!.arguments[1] as string).byteLength;
    assert.ok(tick.transactions >= 1 && tick.rows >= 1, "the tick stored nothing, so the measurement proves nothing");
    assert.ok(tick.transactions <= BUDGET.runtimeTick.transactions, `tick transactions ${tick.transactions}`);
    assert.ok(tick.rows <= BUDGET.runtimeTick.rows, `tick rows ${tick.rows}`);
    assert.ok(tick.executions <= BUDGET.runtimeTick.executions, `tick executions ${tick.executions}`);
    assert.ok(payloadBytes <= BUDGET.runtimeTick.payloadBytes, `tick payload ${payloadBytes} B`);

    // One dashboard read of the host list: the events it makes and the observation rows and transaction they cost.
    const read = await measure(observeFile, hosts);
    assert.ok(read.events >= 1 && read.rows >= 1, "the read recorded nothing, so the measurement proves nothing");
    assert.ok(read.events <= BUDGET.apiRead.events, `read events ${read.events}`);
    assert.ok(read.rows <= BUDGET.apiRead.rows, `read rows ${read.rows}`);
    assert.ok(read.transactions <= BUDGET.apiRead.transactions, `read observe transactions ${read.transactions}`);

    // Failures and cancellations keep their detail: the request event plus the failed invocation or the cancelled body.
    const failed = await measure(observeFile, () => assert.rejects(application.capture(new Request(`${origin}/api/v1/hosts`), async () => { application.operations.invocation(); throw new Error("failed read"); })));
    assert.equal(failed.events, BUDGET.failedRead.events, `failed read events ${failed.events}`);
    const cancelled = await measure(observeFile, async () => {
      const response = await application.capture(new Request(`${origin}/api/v1/hosts`), async () => { application.operations.invocation(); return new Response("[]"); });
      application.bodyCompletion(response)!(true);
    });
    assert.equal(cancelled.events, BUDGET.cancelledRead.events, `cancelled read events ${cancelled.events}`);
  } finally {
    server.closeAllConnections();
    await new Promise<void>(resolve => server.close(() => resolve()));
    runtime.stop();
    await installation.shutdown();
    metrics?.close();
    rmSync(directory, { recursive: true, force: true });
  }
});

await test("the shipped self-telemetry policy keeps the observation rows of 100 polled reads within its budget", async () => {
  const directory = scratchDirectory("node-self-observation-sampled");
  const installation = openNodeInstallation({ path: join(directory, "stats.sqlite"), release: "release-123" });
  const application = installation.application!;
  try {
    await application.flush();
    const before = counter.counts(observeFile).rows;
    for (let read = 1; read <= BUDGET.sampledPolls.reads; read += 1) {
      const traceparent = `00-${read.toString(16).padStart(32, "0")}-${"b".repeat(16)}-01`;
      const response = await application.capture(new Request("https://stats/api/v1/hosts", { headers: { traceparent } }), async () => new Response("[]"));
      application.bodyCompletion(response)!(false);
    }
    await application.shutdown();
    const rows = counter.counts(observeFile).rows - before;
    assert.ok(rows >= 1, "nothing was stored, so the measurement proves nothing");
    assert.ok(rows <= BUDGET.sampledPolls.rows, `sampled polls rows ${rows}`);
  } finally {
    await installation.shutdown().catch(() => undefined);
    rmSync(directory, { recursive: true, force: true });
  }
});
