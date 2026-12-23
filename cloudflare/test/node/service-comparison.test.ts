import assert from "node:assert/strict";
import { mock, test } from "node:test";
import { DatabaseSync } from "node:sqlite";
import { rmSync } from "node:fs";
import { comparisonBounds, DEPLOYMENT_BUCKET_MS } from "../../src/deployments/compare.ts";
import type { ServiceComparison } from "../../src/deployments/service-compare.ts";
import { SERVICE_COMPARISON_CAVEAT } from "../../src/deployments/service-metrics.ts";
import { openNodeInstallation } from "../../src/node/installation.ts";
import { nextProbeAtMs } from "../../src/node/probes.ts";
import type { ProbeFetch } from "../../src/projects/probes.ts";
import { HostSeries, SAMPLE_STEP_MS, SAMPLES_PER_BUCKET, type HostLevels } from "../support/service-data.ts";
import { ingestRequest, NOW_MS, openHarness, scratchDirectory, type Harness } from "./support.ts";

const HOUR = 3_600_000;
const BEFORE: HostLevels = { cpuPercent: 20, memoryUsedPercent: 40, netBytesPerSec: 1_000_000, diskBytesPerSec: 500_000, cpuPressure: 1 };
const AFTER: HostLevels = { ...BEFORE, cpuPercent: 50, netBytesPerSec: 2_000_000 };
const JSON_HEADERS = { "Content-Type": "application/json" };

async function createHost(harness: Harness, name: string): Promise<{ hostId: string; token: string }> {
  const created = await harness.core.createHost(name);
  assert.ok(created.ok);
  return created.value;
}

async function createService(harness: Harness, body: Record<string, unknown>): Promise<string> {
  const response = await harness.core.fetch(new Request("https://installation/admin/services", { method: "POST", headers: JSON_HEADERS, body: JSON.stringify({ healthUrl: "https://fixture.example/health", ...body }) }));
  assert.equal(response.status, 201);
  if (!("healthUrl" in body)) harness.db.prepare("UPDATE services SET health_url = NULL WHERE name = ?").run(String(body["name"]));
  return (await response.json() as { deployToken: string }).deployToken;
}

async function mark(harness: Harness, service: string, token: string, markerId: string, version: string, hostIds: readonly string[], atMs: number): Promise<string> {
  harness.setNow(atMs);
  const response = await harness.core.fetch(new Request(`https://installation/services/${service}/deployments`, { method: "POST", headers: { ...JSON_HEADERS, Authorization: `Bearer ${token}` }, body: JSON.stringify({ markerId, version, hostIds }) }));
  assert.equal(response.status, 201);
  return (await response.json() as { deployment: { id: string } }).deployment.id;
}

async function ingestWindow(harness: Harness, host: { hostId: string; token: string }, bounds: { fromMs: number; toMs: number }, levelsAt: (bucketMs: number) => HostLevels, series = new HostSeries(host.hostId)): Promise<void> {
  for (let bucketMs = bounds.fromMs; bucketMs < bounds.toMs; bucketMs += DEPLOYMENT_BUCKET_MS) {
    harness.setNow(bucketMs + SAMPLES_PER_BUCKET * SAMPLE_STEP_MS);
    const response = await harness.core.fetch(ingestRequest(host.token, series.bucketFrame(bucketMs, levelsAt(bucketMs))));
    assert.equal(response.status, 200);
  }
}

async function comparison(harness: Harness, service: string, deploymentId: string, search = "window=1h"): Promise<ServiceComparison> {
  const response = await harness.core.fetch(new Request(`https://installation/services/${service}/deployments/${deploymentId}/comparison?${search}`));
  assert.equal(response.status, 200);
  return await response.json() as ServiceComparison;
}

function metric(result: ServiceComparison, name: string) {
  const found = result.metrics.find(entry => entry.metric === name);
  assert.ok(found !== undefined, name);
  return found;
}

const SECOND_MARKER_AT_MS = NOW_MS - 2 * HOUR;
const FIRST_MARKER_AT_MS = NOW_MS - 4 * HOUR;

await test("a service comparison reports host level changes around a marker and marks absent sources unavailable, never zero", async () => {
  const harness = openHarness();
  try {
    const host = await createHost(harness, "web-1");
    const token = await createService(harness, { name: "web", hostIds: [host.hostId] });
    await mark(harness, "web", token, "v1", "1.0.0", [host.hostId], FIRST_MARKER_AT_MS);
    const deploymentId = await mark(harness, "web", token, "v2", "1.1.0", [host.hostId], SECOND_MARKER_AT_MS);
    const { before, after } = comparisonBounds(SECOND_MARKER_AT_MS, "1h");
    const series = new HostSeries(host.hostId);
    await ingestWindow(harness, host, before, () => BEFORE, series);
    await ingestWindow(harness, host, after, () => AFTER, series);
    harness.setNow(NOW_MS);

    const result = await comparison(harness, "web", deploymentId);
    assert.deepEqual(result.reasonCodes, []);
    assert.equal(result.beforeInvocations, null);
    assert.equal(metric(result, "host.cpu").verdict, "regressed");
    assert.ok(Math.abs(metric(result, "host.cpu").before! - 20) < 1);
    assert.ok(Math.abs(metric(result, "host.cpu").after! - 50) < 1);
    assert.equal(metric(result, "host.memory").verdict, "unchanged");
    assert.equal(metric(result, "host.net").verdict, "regressed");
    assert.equal(metric(result, "host.pressure.memory").before, null);
    assert.equal(metric(result, "host.pressure.memory").verdict, "insufficient-data");
    assert.equal(metric(result, "probe.health.ms").before, null);
    assert.deepEqual(result.sources.map(source => [source.source, source.status]), [["hosts", "available"], ["cgroup", "unavailable"], ["probe", "unavailable"], ["application", "unavailable"]]);
    assert.match(result.sources[3]!.detail, /no application telemetry reader/u);
    assert.ok(result.metrics.every(entry => !entry.metric.startsWith("service.")));
    assert.match(result.sources[2]!.detail, /no health URL/u);
    assert.ok(result.warnings.includes(SERVICE_COMPARISON_CAVEAT));
    assert.deepEqual(result.hostIds, [host.hostId]);
  } finally {
    harness.close();
  }
});

await test("a service's cgroup series replaces the host series it covers when both windows have it, and the sources say which was used", async () => {
  const harness = openHarness();
  try {
    const host = await createHost(harness, "api-1");
    const token = await createService(harness, { name: "api", hostIds: [host.hostId], unit: "api.service" });
    await mark(harness, "api", token, "v1", "1.0.0", [host.hostId], FIRST_MARKER_AT_MS);
    const deploymentId = await mark(harness, "api", token, "v2", "1.1.0", [host.hostId], SECOND_MARKER_AT_MS);
    const { before, after } = comparisonBounds(SECOND_MARKER_AT_MS, "1h");
    const cgroup = { name: "api", cpuCores: 0.5, memoryBytes: 100_000_000, ioBytesPerSec: 0 };
    const series = new HostSeries(host.hostId);
    await ingestWindow(harness, host, before, () => ({ ...BEFORE, service: cgroup }), series);
    await ingestWindow(harness, host, after, () => ({ ...AFTER, service: { ...cgroup, cpuCores: 0.25, memoryBytes: 200_000_000 } }), series);
    harness.setNow(NOW_MS);

    const result = await comparison(harness, "api", deploymentId);
    assert.deepEqual(result.reasonCodes, []);
    assert.deepEqual(result.metrics.map(entry => entry.metric), ["service.cpu", "service.memory", "host.pressure.cpu", "host.pressure.memory", "host.pressure.io", "host.net", "service.io", "probe.health.ms", "probe.health.failure", "host.cpu", "host.memory", "host.disk"]);
    assert.deepEqual(result.metrics.filter(entry => entry.supersededBy !== undefined).map(entry => [entry.metric, entry.supersededBy]), [["host.cpu", "service.cpu"], ["host.memory", "service.memory"], ["host.disk", "service.io"]]);
    assert.equal(metric(result, "host.cpu").verdict, "regressed");
    assert.ok(Math.abs(metric(result, "host.cpu").after! - 50) < 1);
    assert.ok(Math.abs(metric(result, "service.cpu").before! - 0.5) < 0.01);
    assert.ok(Math.abs(metric(result, "service.cpu").after! - 0.25) < 0.01);
    assert.equal(metric(result, "service.cpu").verdict, "improved");
    assert.equal(metric(result, "service.memory").verdict, "regressed");
    assert.equal(metric(result, "service.io").before, 0);
    assert.equal(metric(result, "service.io").verdict, "unchanged");
    assert.deepEqual(result.sources.map(source => [source.source, source.status]), [["hosts", "available"], ["cgroup", "available"], ["probe", "unavailable"], ["application", "unavailable"]]);
    assert.match(result.sources[1]!.detail, /^api cgroup on 1 host, used for service\.cpu, service\.memory, service\.io$/u);
    assert.ok(result.warnings.some(warning => /cgroup metrics cover only the processes in the service's unit/u.test(warning)));

    const other = await createService(harness, { name: "other", hostIds: [host.hostId] });
    await mark(harness, "other", other, "v1", "1.0.0", [host.hostId], FIRST_MARKER_AT_MS);
    const otherId = await mark(harness, "other", other, "v2", "1.1.0", [host.hostId], SECOND_MARKER_AT_MS);
    harness.setNow(NOW_MS);
    const hostOnly = await comparison(harness, "other", otherId);
    assert.equal(metric(hostOnly, "host.cpu").verdict, "regressed");
    assert.equal(hostOnly.sources[1]!.status, "unavailable");
  } finally {
    harness.close();
  }
});

await test("a cgroup that reports in only one window leaves the host series in place, never a zero baseline", async () => {
  const harness = openHarness();
  try {
    const host = await createHost(harness, "rollout-1");
    const token = await createService(harness, { name: "rollout", hostIds: [host.hostId] });
    await mark(harness, "rollout", token, "v1", "1.0.0", [host.hostId], FIRST_MARKER_AT_MS);
    const deploymentId = await mark(harness, "rollout", token, "v2", "1.1.0", [host.hostId], SECOND_MARKER_AT_MS);
    const { before, after } = comparisonBounds(SECOND_MARKER_AT_MS, "1h");
    const series = new HostSeries(host.hostId);
    await ingestWindow(harness, host, before, () => BEFORE, series);
    await ingestWindow(harness, host, after, () => ({ ...AFTER, service: { name: "rollout", cpuCores: 0.25, memoryBytes: 1, ioBytesPerSec: 0 } }), series);
    harness.setNow(NOW_MS);
    const result = await comparison(harness, "rollout", deploymentId);
    assert.equal(metric(result, "host.cpu").verdict, "regressed");
    assert.ok(result.metrics.every(entry => !entry.metric.startsWith("service.")));
    assert.equal(result.sources[1]!.status, "unavailable");
    assert.equal(result.sources[1]!.detail, "The service's cgroup reported after the marker but not before it, so it has no baseline; host metrics are used.");
  } finally {
    harness.close();
  }
});

await test("while the after window is still open, a source measured before the marker says it is waiting for that window, not that nothing reported", async () => {
  const harness = openHarness("[]", { probesServices: true });
  try {
    const host = await createHost(harness, "open-1");
    const token = await createService(harness, { name: "open", hostIds: [host.hostId], healthUrl: "https://open.example.com/health" });
    const markerAtMs = NOW_MS - 20 * 60_000;
    await mark(harness, "open", token, "v1", "1.0.0", [host.hostId], FIRST_MARKER_AT_MS);
    const deploymentId = await mark(harness, "open", token, "v2", "1.1.0", [host.hostId], markerAtMs);
    const { before, after } = comparisonBounds(markerAtMs, "1h");
    const series = new HostSeries(host.hostId);
    await ingestWindow(harness, host, before, () => BEFORE, series);
    await ingestWindow(harness, host, { fromMs: after.fromMs, toMs: NOW_MS - DEPLOYMENT_BUCKET_MS }, () => AFTER, series);
    harness.setNow(NOW_MS);

    const result = await comparison(harness, "open", deploymentId);
    assert.ok(result.reasonCodes.includes("not-ready"));
    assert.ok(metric(result, "host.cpu").before !== null);
    assert.equal(metric(result, "host.cpu").after, null);
    const closes = new Date(after.toMs).toISOString();
    assert.deepEqual(result.sources.slice(0, 3).map(source => [source.source, source.status, source.detail]), [
      ["hosts", "unavailable", `Host rollups reported before the marker; the after window is open until ${closes} and needs 75% of its five-minute buckets.`],
      ["cgroup", "unavailable", `The service's cgroup reported in neither window yet; the after window is open until ${closes}; host metrics are used.`],
      ["probe", "unavailable", `Probe results reported in neither window yet; the after window is open until ${closes}.`]
    ]);
  } finally {
    harness.close();
  }
});

await test("a target that runs no health probes says so instead of reporting missing probe results", async () => {
  const harness = openHarness();
  try {
    const host = await createHost(harness, "unprobed-1");
    const token = await createService(harness, { name: "unprobed", hostIds: [host.hostId], healthUrl: "https://unprobed.example.com/health" });
    await mark(harness, "unprobed", token, "v1", "1.0.0", [host.hostId], FIRST_MARKER_AT_MS);
    const deploymentId = await mark(harness, "unprobed", token, "v2", "1.1.0", [host.hostId], SECOND_MARKER_AT_MS);
    harness.setNow(NOW_MS);
    const result = await comparison(harness, "unprobed", deploymentId);
    assert.deepEqual(result.sources[2], { source: "probe", status: "unavailable", detail: "This target runs no health probes; only the Node server records probe results." });
  } finally {
    harness.close();
  }
});

await test("a service comparison with no host data says so and invents no values", async () => {
  const harness = openHarness();
  try {
    const host = await createHost(harness, "silent");
    const token = await createService(harness, { name: "quiet", hostIds: [host.hostId] });
    await mark(harness, "quiet", token, "v1", "1.0.0", [host.hostId], FIRST_MARKER_AT_MS);
    const deploymentId = await mark(harness, "quiet", token, "v2", "1.1.0", [host.hostId], SECOND_MARKER_AT_MS);
    harness.setNow(NOW_MS);
    const result = await comparison(harness, "quiet", deploymentId);
    assert.ok(result.reasonCodes.includes("no-data"));
    assert.ok(result.metrics.every(entry => entry.before === null && entry.after === null && entry.verdict === "insufficient-data"));
    assert.deepEqual(result.sources.map(source => source.status), ["unavailable", "unavailable", "unavailable", "unavailable"]);
  } finally {
    harness.close();
  }
});

await test("a service comparison withholds a verdict before the after window settles and for a first marker with no baseline", async () => {
  const harness = openHarness();
  try {
    const host = await createHost(harness, "fresh");
    const token = await createService(harness, { name: "fresh", hostIds: [host.hostId] });
    const first = await mark(harness, "fresh", token, "v1", "1.0.0", [host.hostId], NOW_MS - 10 * 60_000);
    harness.setNow(NOW_MS);
    const early = await comparison(harness, "fresh", first);
    assert.ok(early.reasonCodes.includes("not-ready"));
    assert.ok(early.reasonCodes.includes("baseline-missing"));
    assert.ok(early.metrics.every(entry => entry.verdict === "insufficient-data" || entry.verdict === "confounded"));
  } finally {
    harness.close();
  }
});

await test("probe results land in the comparison, and a failing probe after the marker regresses the failure share", async () => {
  const harness = openHarness("[]", { probesServices: true });
  try {
    const host = await createHost(harness, "probed");
    const token = await createService(harness, { name: "probed", hostIds: [host.hostId], healthUrl: "https://probed.example.com/health" });
    await mark(harness, "probed", token, "v1", "1.0.0", [host.hostId], FIRST_MARKER_AT_MS);
    const deploymentId = await mark(harness, "probed", token, "v2", "1.1.0", [host.hostId], SECOND_MARKER_AT_MS);
    const { before, after } = comparisonBounds(SECOND_MARKER_AT_MS, "1h");
    let latencyMs = 0;
    let status = 200;
    const fetched: string[] = [];
    let currentNow = 0;
    const probeFetch: ProbeFetch = async (url) => {
      fetched.push(url);
      harness.setNow(currentNow + latencyMs);
      return status === 200 ? Response.json({ status: "ok", service: "probed", checks: {} }) : new Response(null, { status });
    };
    for (const [window, probeStatus, probeLatency] of [[before, 200, 40], [after, 503, 400]] as const) {
      status = probeStatus;
      latencyMs = probeLatency;
      for (let bucketMs = window.fromMs; bucketMs < window.toMs; bucketMs += DEPLOYMENT_BUCKET_MS) {
        currentNow = bucketMs + 1000;
        harness.setNow(currentNow);
        await harness.core.collectServiceProbes(probeFetch);
      }
    }
    harness.setNow(NOW_MS);
    assert.ok(fetched.every(url => url === "https://probed.example.com/health"));
    const result = await comparison(harness, "probed", deploymentId);
    assert.equal(metric(result, "probe.health.ms").before, 40);
    assert.equal(metric(result, "probe.health.ms").after, 400);
    assert.equal(metric(result, "probe.health.ms").verdict, "regressed");
    assert.equal(metric(result, "probe.health.failure").before, 0);
    assert.equal(metric(result, "probe.health.failure").after, 100);
    assert.equal(metric(result, "probe.health.failure").verdict, "regressed");
    assert.deepEqual(result.sources.map(source => [source.source, source.status]), [["hosts", "unavailable"], ["cgroup", "unavailable"], ["probe", "available"], ["application", "unavailable"]]);
  } finally {
    harness.close();
  }
});

await test("the service comparison route rejects a bad id, window, method, and unknown service or deployment", async () => {
  const harness = openHarness();
  try {
    const host = await createHost(harness, "routes");
    const token = await createService(harness, { name: "routes", hostIds: [host.hostId] });
    const id = await mark(harness, "routes", token, "v1", "1.0.0", [host.hostId], FIRST_MARKER_AT_MS);
    const status = async (path: string, method = "GET") => (await harness.core.fetch(new Request(`https://installation${path}`, { method }))).status;
    assert.equal(await status(`/services/routes/deployments/${id}/comparison`), 200);
    assert.equal(await status(`/services/routes/deployments/${id}/comparison?window=2h`), 400);
    assert.equal(await status(`/services/routes/deployments/${id}/comparison?window=1h&window=6h`), 400);
    assert.equal(await status(`/services/routes/deployments/${id}/comparison?other=1`), 400);
    assert.equal(await status("/services/routes/deployments/not-a-uuid/comparison"), 400);
    assert.equal(await status("/services/routes/deployments/00000000-0000-4000-8000-000000000000/comparison"), 404);
    assert.equal(await status(`/services/absent/deployments/${id}/comparison`), 404);
    assert.equal(await status(`/services/routes/deployments/${id}/comparison`, "POST"), 405);
  } finally {
    harness.close();
  }
});

await test("the Node server probes services on the one-minute boundary with the injected clock and fetch, and stops on close", async () => {
  const start = Math.floor(NOW_MS / DEPLOYMENT_BUCKET_MS) * DEPLOYMENT_BUCKET_MS + 60_000;
  mock.timers.enable({ apis: ["setTimeout", "Date"], now: start });
  const directory = scratchDirectory("probe-schedule");
  const calls: number[] = [];
  const installation = openNodeInstallation({
    path: `${directory}/stats.sqlite`,
    projects: "[]",
    clock: { now: () => Date.now() },
    probeFetch: async () => {
      calls.push(Date.now());
      return Response.json({ status: "ok", service: "probe-me", checks: {} });
    }
  });
  try {
    const host = await installation.core.createHost("node-probe");
    assert.ok(host.ok);
    const created = await installation.core.fetch(new Request("https://installation/admin/services", { method: "POST", headers: JSON_HEADERS, body: JSON.stringify({ name: "probe-me", hostIds: [host.value.hostId], healthUrl: "https://probe-me.example.com/up" }) }));
    assert.equal(created.status, 201);
    assert.equal(nextProbeAtMs(start), start + 60_000);
    mock.timers.tick(60_000 - 1);
    await new Promise<void>(resolve => setImmediate(resolve));
    assert.deepEqual(calls, []);
    mock.timers.tick(1);
    await new Promise<void>(resolve => setImmediate(resolve));
    assert.deepEqual(calls, [start + 60_000]);
    mock.timers.tick(60_000);
    await new Promise<void>(resolve => setImmediate(resolve));
    assert.equal(calls.length, 2);
    installation.close();
    mock.timers.tick(DEPLOYMENT_BUCKET_MS * 2);
    await new Promise<void>(resolve => setImmediate(resolve));
    assert.equal(calls.length, 2);
  } finally {
    mock.timers.reset();
  }
});

await test("a comparison that reaches removed application events is truncated without a verdict, and a window after the removal floor is compared", async () => {
  const directory = scratchDirectory("evicted-comparison");
  const start = NOW_MS - 12 * HOUR;
  let now = start;
  const open = () => openNodeInstallation({ path: `${directory}/stats.sqlite`, projects: "[]", clock: { now: () => now } });
  let installation = open();
  try {
    const host = await installation.core.createHost("evicted");
    assert.ok(host.ok);
    const created = await installation.core.fetch(new Request("https://installation/admin/services", { method: "POST", headers: JSON_HEADERS, body: JSON.stringify({ name: "busy", hostIds: [host.value.hostId], healthUrl: "https://busy.example.com/health" }) }));
    assert.equal(created.status, 201);
    const { deployToken } = await created.json() as { deployToken: string };
    const markAt = async (markerId: string, atMs: number): Promise<string> => {
      now = atMs;
      const response = await installation.core.fetch(new Request("https://installation/services/busy/deployments", { method: "POST", headers: { ...JSON_HEADERS, Authorization: `Bearer ${deployToken}` }, body: JSON.stringify({ markerId, version: markerId, hostIds: [host.value.hostId] }) }));
      assert.equal(response.status, 201);
      return (await response.json() as { deployment: { id: string } }).deployment.id;
    };
    const store = installation.observe.forService("busy");
    const report = async (bounds: { fromMs: number; toMs: number }): Promise<void> => {
      for (let atMs = bounds.fromMs + 1000; atMs < bounds.toMs; atMs += 60_000) {
        now = atMs;
        const failed = (atMs - bounds.fromMs) % 600_000 === 1000;
        const result = await store.ingestExternal("busy", [{ schemaVersion: 1, eventId: `e-${atMs}`, atMs, operation: "save", outcome: failed ? "error" : "ok", durationMs: 10, work: {}, release: "r1", service: "busy" }]);
        assert.ok(result.ok);
      }
    };
    await markAt("v1", start);
    const evictedAtMs = start + 2 * HOUR, keptAtMs = start + 8 * HOUR;
    const evicted = comparisonBounds(evictedAtMs, "1h"), kept = comparisonBounds(keptAtMs, "1h");
    await report(evicted.before);
    const evictedId = await markAt("v2", evictedAtMs);
    await report(evicted.after);
    await report(kept.before);
    const keptId = await markAt("v3", keptAtMs);
    await report(kept.after);
    now = NOW_MS;
    const compare = async (id: string): Promise<ServiceComparison> => {
      const response = await installation.core.fetch(new Request(`https://installation/services/busy/deployments/${id}/comparison?window=1h`));
      assert.equal(response.status, 200);
      return await response.json() as ServiceComparison;
    };
    assert.equal(metric(await compare(evictedId), "application.save.failure").verdict, "unchanged");

    await installation.shutdown();
    const observed = new DatabaseSync(`${directory}/stats.sqlite.observe/busy.sqlite`);
    try { observed.prepare("DELETE FROM observe_external_events WHERE event_at < ? AND json_extract(payload, '$.outcome') = 'ok'").run(evicted.before.toMs); }
    finally { observed.close(); }
    installation = open();
    const truncated = await compare(evictedId);
    assert.equal(truncated.applicationSuppression?.code, "application-truncated");
    assert.deepEqual(truncated.metrics.filter(entry => entry.metric.startsWith("application.")), []);
    assert.deepEqual(truncated.work, []);
    const whole = await compare(keptId);
    assert.equal(whole.applicationSuppression, null);
    assert.equal(metric(whole, "application.save.failure").verdict, "unchanged");
  } finally {
    await installation.shutdown();
    rmSync(directory, { recursive: true, force: true });
  }
});

await test("shutdown cancels and joins an active service probe before closing its database", async () => {
  const start = Math.floor(NOW_MS / DEPLOYMENT_BUCKET_MS) * DEPLOYMENT_BUCKET_MS + 60_000;
  mock.timers.enable({ apis: ["setTimeout", "Date"], now: start });
  const directory = scratchDirectory("probe-shutdown");
  let signal: AbortSignal | undefined;
  let rejectProbe: ((reason?: unknown) => void) | undefined;
  const installation = openNodeInstallation({
    path: `${directory}/stats.sqlite`, projects: "[]", clock: { now: () => Date.now() },
    probeFetch: (_url, init) => new Promise((_resolve, reject) => {
      signal = init.signal;
      rejectProbe = reject;
      init.signal.addEventListener("abort", () => reject(new Error("cancelled")), { once: true });
    })
  });
  let closed = false;
  try {
    const host = await installation.core.createHost("node-probe");
    assert.ok(host.ok);
    const created = await installation.core.fetch(new Request("https://installation/admin/services", { method: "POST", headers: JSON_HEADERS, body: JSON.stringify({ name: "probe-me", hostIds: [host.value.hostId], healthUrl: "https://probe-me.example.com/up" }) }));
    assert.equal(created.status, 201);
    mock.timers.tick(60_000);
    await new Promise<void>(resolve => setImmediate(resolve));
    assert.ok(signal);
    await installation.shutdown();
    closed = true;
    assert.equal(signal.aborted, true);
    const database = new DatabaseSync(`${directory}/stats.sqlite`, { readOnly: true });
    try { assert.equal(database.prepare("SELECT COUNT(*) AS count FROM project_samples WHERE project = ?").get("service:probe-me")!["count"], 0); }
    finally { database.close(); }
  } finally {
    rejectProbe?.(new Error("cleanup"));
    if (!closed) await installation.shutdown();
    mock.timers.reset();
    rmSync(directory, { recursive: true, force: true });
  }
});

await test("a service comparison reads interval frames from the service store over the full window without an event limit", async () => {
  const directory = scratchDirectory("frames-comparison");
  const start = NOW_MS - 12 * HOUR;
  let now = start;
  const installation = openNodeInstallation({ path: `${directory}/stats.sqlite`, projects: "[]", clock: { now: () => now } });
  try {
    const host = await installation.core.createHost("framed");
    assert.ok(host.ok);
    const created = await installation.core.fetch(new Request("https://installation/admin/services", { method: "POST", headers: JSON_HEADERS, body: JSON.stringify({ name: "framed", hostIds: [host.value.hostId], healthUrl: "https://framed.example.com/health" }) }));
    assert.equal(created.status, 201);
    const { deployToken } = await created.json() as { deployToken: string };
    const markAt = async (markerId: string, atMs: number): Promise<string> => {
      now = atMs;
      const response = await installation.core.fetch(new Request("https://installation/services/framed/deployments", { method: "POST", headers: { ...JSON_HEADERS, Authorization: `Bearer ${deployToken}` }, body: JSON.stringify({ markerId, version: markerId, hostIds: [host.value.hostId] }) }));
      assert.equal(response.status, 201);
      return (await response.json() as { deployment: { id: string } }).deployment.id;
    };
    const store = installation.observe.forService("framed");
    const report = async (bounds: { fromMs: number; toMs: number }, producerId: string, durationMs: number): Promise<void> => {
      let recorded = 0;
      let failed = 0;
      for (let minute = 0; minute < 60; minute++) {
        const fromMs = bounds.fromMs + minute * 60_000;
        const toMs = fromMs + 60_000;
        const failure = minute % 10 === 0;
        recorded += 2 + (failure ? 1 : 0);
        failed += failure ? 1 : 0;
        const series = [
          ...(failure ? [{ release: "r1", operation: "save", outcome: "error", count: 1, kept: 1, durationMsSum: 5, durationMsMax: 5, buckets: [[5 as number, 1 as number]], work: {} }] : []),
          { release: "r1", operation: "save", outcome: "ok", count: 2, kept: 2, durationMsSum: 2 * durationMs, durationMsMax: durationMs, buckets: [[10, 2]] as [number, number][], work: { saves: [2, 2] } }
        ];
        now = toMs;
        const result = await store.ingestExternal("framed", [], [{
          schemaVersion: 1,
          producer: { id: producerId, startedAtMs: bounds.fromMs },
          sequence: minute + 1,
          fromMs,
          toMs,
          final: minute === 59,
          totals: { recorded, failed, invalid: 0, sampledOut: 0, eventsDropped: 0 },
          series,
          overflow: { series: 0, count: 0, failed: 0 }
        }]);
        assert.ok(result.ok);
      }
    };
    const startAt = NOW_MS - 12 * HOUR;
    await markAt("v1", startAt);
    const evictedAtMs = startAt + 2 * HOUR, keptAtMs = startAt + 8 * HOUR;
    const evicted = comparisonBounds(evictedAtMs, "1h"), kept = comparisonBounds(keptAtMs, "1h");
    await report(evicted.before, "producer-before", 20);
    const evictedId = await markAt("v2", evictedAtMs);
    await report(evicted.after, "producer-after", 10);
    await report(kept.before, "producer-kept-before", 20);
    const keptId = await markAt("v3", keptAtMs);
    await report(kept.after, "producer-kept-after", 10);
    now = NOW_MS;
    const compare = async (id: string): Promise<ServiceComparison> => {
      const response = await installation.core.fetch(new Request(`https://installation/services/framed/deployments/${id}/comparison?window=1h`));
      assert.equal(response.status, 200);
      return await response.json() as ServiceComparison;
    };
    for (const id of [evictedId, keptId]) {
      const result = await compare(id);
      assert.equal(result.applicationSuppression, null);
      assert.equal(result.applicationCoverage?.before.completeness, "complete");
      assert.equal(result.applicationCoverage?.after.completeness, "complete");
      assert.equal(result.work[0]?.before.successes, 120);
      assert.equal(result.work[0]?.after.successes, 120);
      assert.equal(result.work[0]?.after.meanDurationMs, 10);
      assert.equal(metric(result, "application.save.saves.duration").verdict, "improved");
      assert.equal(metric(result, "application.save.failure").verdict, "unchanged");
      assert.equal(result.sources.find(source => source.source === "application")?.status, "available");
      assert.match(result.sources.find(source => source.source === "application")?.detail ?? "", /interval frame coverage complete/u);
      assert.ok(result.warnings.some(warning => /interval-frame sides/u.test(warning)));
      assert.equal(result.producerCoverage?.after.state, "sufficient");
      assert.equal(result.producerCoverage?.after.basis, "previous-window");
    }
    const declared = await installation.core.fetch(new Request("https://installation/admin/services/framed", { method: "PATCH", headers: JSON_HEADERS, body: JSON.stringify({ expectedProducers: 2 }) }));
    assert.equal(declared.status, 200);
    const short = await compare(keptId);
    assert.equal(short.producerCoverage?.after.state, "insufficient");
    assert.deepEqual([short.producerCoverage?.after.expected, short.producerCoverage?.after.reported, short.producerCoverage?.after.basis], [2, 1, "declared"]);
    assert.ok(short.warnings.some(warning => /Insufficient producer coverage after the deployment/u.test(warning)));
  } finally {
    await installation.shutdown();
    rmSync(directory, { recursive: true, force: true });
  }
});
