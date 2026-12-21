import assert from "node:assert/strict";
import { rmSync } from "node:fs";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { test } from "node:test";
import { SELF_SAMPLE_RATE, SELF_TELEMETRY } from "../../src/node/application.ts";
import { openNodeInstallation } from "../../src/node/installation.ts";
import { scratchDirectory } from "./support.ts";

const READS = 500;
const FAILURES = 3;
const traceOf = (n: number): string => n.toString(16).padStart(32, "0");
const requestWith = (path: string, n: number, method = "GET"): Request => new Request(`https://stats${path}`, { method, headers: { traceparent: `00-${traceOf(n)}-${"b".repeat(16)}-01` } });

await test("the receiver samples one rate across the operations of a request and keeps operator requests whole", () => {
  assert.equal(SELF_TELEMETRY.frames, true);
  const rates = new Set(Object.values(SELF_TELEMETRY.sample));
  assert.deepEqual([...rates], [SELF_SAMPLE_RATE]);
  for (const operation of ["http.get.hosts", "installation.request", "cleanup.retention", "host.history"]) assert.ok(operation in SELF_TELEMETRY.sample, operation);
  for (const operation of ["http.response.body", "http.post.admin", "http.get.observe", "http.get.application-events", "http.delete.admin"]) assert.equal(operation in SELF_TELEMETRY.sample, false, operation);
});

await test("the default policy keeps exact counts in frames, a small share of successes, and the details of failures and operator requests", async () => {
  const directory = scratchDirectory("node-self-frames");
  const installation = openNodeInstallation({ path: join(directory, "stats.sqlite"), projects: "[]", release: "release-123" });
  const application = installation.application!;
  const service = installation.observe.forService("stats");
  let open = true;
  try {
    for (let read = 1; read <= READS; read += 1) {
      const response = await application.capture(requestWith("/api/v1/hosts", read), async () => new Response("[]"));
      application.bodyCompletion(response)!(false);
    }
    for (let failure = 0; failure < FAILURES; failure += 1) {
      await assert.rejects(application.capture(requestWith("/api/v1/hosts", 10_000 + failure), async () => { throw new Error("read failed"); }), /read failed/u);
    }
    const rejected = await application.capture(requestWith("/api/v1/hosts", 20_000), async () => new Response("unavailable", { status: 503 }));
    application.bodyCompletion(rejected)!(false);
    const operator = await application.capture(requestWith("/api/v1/admin/services", 30_000, "POST"), async () => new Response("{}"));
    application.bodyCompletion(operator)!(false);
    await application.shutdown();

    const stored = (await service.external("stats", {})).events.map(row => row.event);
    const on = (trace: number) => stored.filter(event => event.trace?.traceId === traceOf(trace)).map(event => `${event.operation}:${event.outcome}`).sort();
    assert.deepEqual(on(20_000), ["http.get.hosts:error", "http.response.body:ok"]);
    assert.deepEqual(on(30_000).filter(item => item.startsWith("http.")), ["http.post.admin:ok", "http.response.body:ok"]);

    const hosts = stored.filter(event => event.operation === "http.get.hosts");
    const kept = hosts.filter(event => event.outcome === "ok");
    assert.ok(kept.length > 0 && kept.length <= READS * SELF_SAMPLE_RATE * 3, `kept ${kept.length} of ${READS} successes`);
    assert.equal(hosts.filter(event => event.outcome === "error").length, FAILURES + 1);
    const bodies = stored.filter(event => event.operation === "http.response.body").map(event => event.trace!.traceId);
    const keptTraces = new Set(kept.map(event => event.trace!.traceId));
    assert.deepEqual(new Set(bodies), new Set([...keptTraces, traceOf(20_000), traceOf(30_000)]));
    assert.ok(stored.every(event => event.delivery?.sampledOut !== undefined));

    await installation.shutdown();
    open = false;
    const store = new DatabaseSync(join(directory, "stats.sqlite.observe", "stats.sqlite"), { readOnly: true });
    try {
      const series = (store.prepare("SELECT payload FROM observe_interval_frames ORDER BY sequence").all() as { payload: string }[])
        .flatMap(row => (JSON.parse(row.payload) as { series: { operation: string; outcome: string; count: number; kept: number }[] }).series)
        .filter(item => item.operation === "http.get.hosts");
      const total = (outcome: string, field: "count" | "kept"): number => series.filter(item => (item.outcome === "ok") === (outcome === "ok")).reduce((sum, item) => sum + item[field], 0);
      assert.equal(total("ok", "count"), READS);
      assert.equal(total("error", "count"), FAILURES + 1);
      assert.equal(total("ok", "kept"), kept.length);
      assert.equal(total("error", "kept"), FAILURES + 1);
    } finally {
      store.close();
    }
  } finally {
    if (open) await installation.shutdown();
    rmSync(directory, { recursive: true, force: true });
  }
});
