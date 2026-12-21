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

await test("the receiver samples one rate across the operations of a request and keeps operator requests whole", () => {
  assert.equal(SELF_TELEMETRY.frames, true);
  const rates = new Set(Object.values(SELF_TELEMETRY.sample));
  assert.deepEqual([...rates], [SELF_SAMPLE_RATE]);
  for (const operation of ["http.get.hosts", "http.response.body", "installation.request", "cleanup.retention", "host.history"]) assert.ok(operation in SELF_TELEMETRY.sample, operation);
  for (const operation of ["http.post.admin", "http.get.observe", "http.get.application-events", "http.delete.admin"]) assert.equal(operation in SELF_TELEMETRY.sample, false, operation);
});

await test("the default policy keeps exact counts in frames, a small share of successes and every failure", async () => {
  const directory = scratchDirectory("node-self-frames");
  const installation = openNodeInstallation({ path: join(directory, "stats.sqlite"), projects: "[]", release: "release-123" });
  const application = installation.application!;
  const service = installation.observe.forService("stats");
  let open = true;
  try {
    for (let read = 1; read <= READS; read += 1) {
      const traceparent = `00-${read.toString(16).padStart(32, "0")}-${"b".repeat(16)}-01`;
      await application.capture(new Request("https://stats/api/v1/hosts", { headers: { traceparent } }), async () => new Response("[]"));
    }
    for (let failure = 0; failure < FAILURES; failure += 1) {
      await assert.rejects(application.capture(new Request("https://stats/api/v1/hosts"), async () => { throw new Error("read failed"); }), /read failed/u);
    }
    await application.shutdown();
    const stored = (await service.external("stats", {})).events.map(row => row.event).filter(event => event.operation === "http.get.hosts");
    const kept = stored.filter(event => event.outcome === "ok").length;
    assert.ok(kept > 0 && kept <= READS * SELF_SAMPLE_RATE * 3, `kept ${kept} of ${READS} successes`);
    assert.equal(stored.filter(event => event.outcome === "error").length, FAILURES);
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
      assert.equal(total("error", "count"), FAILURES);
      assert.equal(total("ok", "kept"), kept);
      assert.equal(total("error", "kept"), FAILURES);
    } finally {
      store.close();
    }
  } finally {
    if (open) await installation.shutdown();
    rmSync(directory, { recursive: true, force: true });
  }
});
