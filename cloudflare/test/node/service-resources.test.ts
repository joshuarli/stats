import assert from "node:assert/strict";
import { test } from "node:test";
import { DEPLOYMENT_BUCKET_MS } from "../../src/deployments/compare.ts";
import type { HostServiceResources } from "../../src/core/installation/service-resources-model.ts";
import type { ServiceHealthHistory } from "../../src/core/installation/service-health-model.ts";
import type { Service } from "../../src/core/installation/services.ts";
import { openNodeInstallation } from "../../src/node/installation.ts";
import { HostSeries, SAMPLE_STEP_MS, SAMPLES_PER_BUCKET, type HostLevels } from "../support/service-data.ts";
import { ingestRequest, NOW_MS, openHarness, scratchDirectory } from "./support.ts";

const HOUR = 3_600_000;
const LEVELS: HostLevels = { cpuPercent: 20, memoryUsedPercent: 40, netBytesPerSec: 1_000_000, diskBytesPerSec: 500_000, cpuPressure: 1 };
const JSON_HEADERS = { "Content-Type": "application/json" };

await test("service registration requires a health URL and updates cannot clear it", async () => {
  const harness = openHarness();
  try {
    const host = await harness.core.createHost("lisa");
    assert.ok(host.ok);
    const create = (health: object) => harness.core.fetch(new Request("https://installation/admin/services", { method: "POST", headers: JSON_HEADERS, body: JSON.stringify({ name: "web", hostIds: [host.value.hostId], ...health }) }));
    assert.equal((await create({})).status, 400);
    assert.equal((await create({ healthUrl: null })).status, 400);
    assert.equal((await create({ healthUrl: "https://web.example.com/health" })).status, 201);
    const response = await harness.core.fetch(new Request("https://installation/admin/services/web", { method: "PATCH", headers: JSON_HEADERS, body: JSON.stringify({ healthUrl: null }) }));
    assert.equal(response.status, 400);
  } finally { harness.close(); }
});

await test("a service records, lists and clears expected producer instances", async () => {
  const harness = openHarness();
  try {
    const created = await harness.core.createHost("lisa");
    assert.ok(created.ok);
    const hostId = created.value.hostId;
    const definition = { name: "web", hostIds: [hostId], healthUrl: "https://web.example/health", expectedProducers: 3 };
    const create = await harness.core.fetch(new Request("https://installation/admin/services", { method: "POST", headers: JSON_HEADERS, body: JSON.stringify(definition) }));
    assert.equal(create.status, 201);
    assert.equal((await create.json() as Service).expectedProducers, 3);
    const listed = await (await harness.core.fetch(new Request("https://installation/services"))).json() as { services: Service[] };
    assert.equal(listed.services.find(service => service.name === "web")?.expectedProducers, 3);
    const read = await (await harness.core.fetch(new Request("https://installation/services/web"))).json() as Service;
    assert.equal(read.expectedProducers, 3);
    const patch = (body: unknown) => harness.core.fetch(new Request("https://installation/admin/services/web", { method: "PATCH", headers: JSON_HEADERS, body: JSON.stringify(body) }));
    const changed = await patch({ expectedProducers: 1 });
    assert.equal(changed.status, 200);
    assert.equal((await changed.json() as Service).expectedProducers, 1);
    for (const invalid of [0, -1, 1.5, "2", 257]) assert.equal((await patch({ expectedProducers: invalid })).status, 400, String(invalid));
    const cleared = await patch({ expectedProducers: null });
    assert.equal(cleared.status, 200);
    assert.equal(Object.hasOwn(await cleared.json() as object, "expectedProducers"), false);
    const missing = await harness.core.fetch(new Request("https://installation/admin/services", { method: "POST", headers: JSON_HEADERS, body: JSON.stringify({ ...definition, name: "bad", expectedProducers: 0 }) }));
    assert.equal(missing.status, 400);
  } finally { harness.close(); }
});

await test("host service resources report each cgroup's CPU cores, memory and I/O per step, leaving unreported steps null", async () => {
  const harness = openHarness();
  try {
    const created = await harness.core.createHost("lisa");
    assert.ok(created.ok);
    const host = created.value;
    const series = new HostSeries(host.hostId);
    const fromMs = NOW_MS - 2 * HOUR;
    const reportedUntil = NOW_MS - HOUR;
    for (let bucketMs = fromMs; bucketMs < reportedUntil; bucketMs += DEPLOYMENT_BUCKET_MS) {
      harness.setNow(bucketMs + SAMPLES_PER_BUCKET * SAMPLE_STEP_MS);
      const response = await harness.core.fetch(ingestRequest(host.token, series.bucketFrame(bucketMs, { ...LEVELS, service: { name: "oo-engine", cpuCores: 1.5, memoryBytes: 2_000_000_000, ioBytesPerSec: 400_000 } })));
      assert.equal(response.status, 200);
    }
    harness.setNow(NOW_MS);

    const response = await harness.core.fetch(new Request(`https://installation/hosts/${host.hostId}/services?fromMs=${fromMs}&toMs=${NOW_MS}`));
    assert.equal(response.status, 200);
    const body = await response.json() as HostServiceResources;
    assert.equal(body.resolution, "1m");
    assert.deepEqual(body.services.map(service => service.name), ["oo-engine"]);
    const points = body.services[0]!.points;
    const reported = points.filter(point => point.atMs >= fromMs + DEPLOYMENT_BUCKET_MS && point.atMs < reportedUntil - DEPLOYMENT_BUCKET_MS);
    assert.ok(reported.length > 0);
    for (const point of reported) {
      assert.ok(Math.abs(point.cpuCores! - 1.5) < 0.01, `cpu ${point.cpuCores}`);
      assert.ok(Math.abs(point.memoryBytes! - 2_000_000_000) < 1);
      assert.ok(Math.abs(point.ioBytesPerSec! - 400_000) < 1_000, `io ${point.ioBytesPerSec}`);
    }
    const silent = points.filter(point => point.atMs >= reportedUntil + DEPLOYMENT_BUCKET_MS);
    assert.ok(silent.length > 0);
    assert.ok(silent.every(point => point.cpuCores === null && point.memoryBytes === null && point.ioBytesPerSec === null));

    assert.equal((await harness.core.fetch(new Request(`https://installation/hosts/${host.hostId}/services?fromMs=${NOW_MS}&toMs=${fromMs}`))).status, 400);
    assert.equal((await harness.core.fetch(new Request(`https://installation/hosts/${host.hostId}/services?fromMs=${fromMs}&toMs=${NOW_MS}&extra=1`))).status, 400);
    assert.equal((await harness.core.fetch(new Request(`https://installation/hosts/h_${"0".repeat(32)}/services?fromMs=${fromMs}&toMs=${NOW_MS}`))).status, 404);
  } finally {
    harness.close();
  }
});

await test("a service update changes only the given fields and rejects unknown hosts without writing", async () => {
  const harness = openHarness();
  try {
    const created = await harness.core.createHost("lisa");
    assert.ok(created.ok);
    const hostId = created.value.hostId;
    const service = await harness.core.fetch(new Request("https://installation/admin/services", { method: "POST", headers: JSON_HEADERS, body: JSON.stringify({ name: "discover", hostIds: [hostId], unit: "oo-app.discover", healthUrl: "https://discover.example.com/health" }) }));
    assert.equal(service.status, 201);
    const patch = (body: unknown, name = "discover") => harness.core.fetch(new Request(`https://installation/admin/services/${name}`, { method: "PATCH", headers: JSON_HEADERS, body: JSON.stringify(body) }));

    const set = await patch({ healthUrl: "https://hq.example.com/healthz" });
    assert.equal(set.status, 200);
    assert.deepEqual(await set.json(), { name: "discover", hostIds: [hostId], healthUrl: "https://hq.example.com/healthz", unit: "oo-app.discover", createdAtMs: NOW_MS });

    assert.equal((await patch({ hostIds: [`h_${"1".repeat(32)}`] })).status, 400);
    assert.equal((await patch({ healthUrl: "http://plain.example.com/" })).status, 400);
    assert.equal((await patch({})).status, 400);
    assert.equal((await patch({ name: "renamed" })).status, 400);
    assert.equal((await patch({ unit: null }, "missing")).status, 404);

    const cleared = await patch({ healthUrl: null });
    assert.equal(cleared.status, 400);
    const read = await (await harness.core.fetch(new Request("https://installation/services/discover"))).json() as Service;
    assert.equal(read.healthUrl, "https://hq.example.com/healthz");
    assert.deepEqual(read.hostIds, [hostId]);
    assert.equal(read.unit, "oo-app.discover");
  } finally {
    harness.close();
  }
});

await test("the service list reports latest health and missing legacy URLs", async () => {
  const harness = openHarness("[]", { probesServices: true });
  let now = NOW_MS;
  let status = 200;
  try {
    const host = await harness.core.createHost("lisa");
    assert.ok(host.ok);
    for (const body of [{ name: "probed", hostIds: [host.value.hostId], healthUrl: "https://probed.example.com/up" }, { name: "silent", hostIds: [host.value.hostId], healthUrl: "https://silent.example.com/up" }]) {
      assert.equal((await harness.core.fetch(new Request("https://installation/admin/services", { method: "POST", headers: JSON_HEADERS, body: JSON.stringify(body) }))).status, 201);
    }
    harness.db.prepare("UPDATE services SET health_url = NULL WHERE name = ?").run("silent");
    const health = async () => Object.fromEntries((await (await harness.core.fetch(new Request("https://installation/services"))).json() as { services: Service[] }).services.map(service => [service.name, service.health?.status]));

    assert.deepEqual(await health(), { probed: "unprobed", silent: "missing" });
    await harness.core.collectServiceProbes(async () => status === 200 ? Response.json({ status: "ok", service: "probed", checks: {} }) : new Response(null, { status }));
    assert.deepEqual(await health(), { probed: "ok", silent: "missing" });
    status = 503;
    now += DEPLOYMENT_BUCKET_MS;
    harness.setNow(now);
    await harness.core.collectServiceProbes(async () => status === 200 ? Response.json({ status: "ok", service: "probed", checks: {} }) : new Response(null, { status }));
    assert.deepEqual(await health(), { probed: "down", silent: "missing" });
    now += HOUR;
    harness.setNow(now);
    assert.deepEqual(await health(), { probed: "down", silent: "missing" });
  } finally {
    harness.close();
  }
});

await test("service health history buckets probe results into bars, counting failures and leaving unprobed bars empty", async () => {
  const directory = scratchDirectory("service-health-bars");
  let now = NOW_MS;
  let status = 200;
  const installation = openNodeInstallation({ path: `${directory}/stats.sqlite`, projects: "[]", clock: { now: () => now }, probeFetch: async () => ({ status, body: null }) });
  try {
    const host = await installation.core.createHost("lisa");
    assert.ok(host.ok);
    assert.equal((await installation.core.fetch(new Request("https://installation/admin/services", { method: "POST", headers: JSON_HEADERS, body: JSON.stringify({ name: "web", hostIds: [host.value.hostId], healthUrl: "https://web.example.com/up" }) }))).status, 201);
    const fromMs = now;
    for (const code of [200, 200, 503, 200]) {
      status = code;
      await installation.core.collectServiceProbes(async () => status === 200 ? Response.json({ status: "ok", service: "web", checks: {} }) : new Response(null, { status }));
      now += DEPLOYMENT_BUCKET_MS;
    }
    const read = async (search: string) => installation.core.fetch(new Request(`https://installation/services/web/health?${search}`));
    const response = await read(`fromMs=${fromMs}&toMs=${now + HOUR}`);
    assert.equal(response.status, 200);
    const history = await response.json() as ServiceHealthHistory;
    assert.equal(history.stepMs, DEPLOYMENT_BUCKET_MS);
    const probed = history.bars.filter(bar => bar.probes > 0);
    assert.deepEqual(probed.map(bar => bar.up), [1, 1, 0, 1]);
    assert.ok(probed.every(bar => bar.meanMs !== null));
    assert.ok(history.bars.some(bar => bar.probes === 0 && bar.meanMs === null), "bars after the last probe stay empty");

    const wide = await (await read(`fromMs=${now - 20 * 24 * HOUR}&toMs=${now}`)).json() as ServiceHealthHistory;
    assert.equal(wide.stepMs % HOUR, 0, "windows beyond sample retention read hourly rollups");
    assert.ok(wide.bars.length <= 60);
    assert.equal((await read(`fromMs=${now}&toMs=${fromMs}`)).status, 400);
    assert.equal((await installation.core.fetch(new Request(`https://installation/services/missing/health?fromMs=${fromMs}&toMs=${now}`))).status, 404);
  } finally {
    installation.close();
  }
});

await test("a finite service needs no health URL, is never missing, and keeps its lifecycle through updates", async () => {
  const harness = openHarness("[]", { probesServices: true });
  try {
    const host = await harness.core.createHost("box");
    assert.ok(host.ok);
    const send = async (method: string, path: string, body?: object): Promise<[number, Service]> => {
      const response = await harness.core.fetch(new Request(`https://installation${path}`, { method, ...(body === undefined ? {} : { headers: JSON_HEADERS, body: JSON.stringify(body) }) }));
      return [response.status, await response.json() as Service];
    };
    const create = (name: string, fields: object) => send("POST", "/admin/services", { name, hostIds: [host.value.hostId], ...fields });
    const patch = (name: string, fields: object) => send("PATCH", `/admin/services/${name}`, fields);
    assert.equal((await create("bad", { lifecycle: "sometimes" }))[0], 400);
    assert.equal((await create("bad", { lifecycle: "finite", expectedProducers: 1 }))[0], 400);
    assert.equal((await create("bad", { lifecycle: "continuous" }))[0], 400);

    const [status, created] = await create("job", { lifecycle: "finite" });
    assert.deepEqual([status, created.lifecycle, created.healthUrl], [201, "finite", null]);
    const [, continuous] = await create("web", { healthUrl: "https://web.example/health", lifecycle: "continuous" });
    assert.ok(!Object.hasOwn(continuous, "lifecycle"));
    await harness.core.collectServiceProbes(async () => new Response(JSON.stringify({ service: "web", status: "ok", checks: {} }), { headers: JSON_HEADERS }));
    const listed = (await harness.core.fetch(new Request("https://installation/services")).then(response => response.json()) as { services: Service[] }).services;
    assert.deepEqual(listed.map(service => [service.name, service.lifecycle, service.health?.status]), [["job", "finite", "unprobed"], ["web", undefined, "ok"]]);

    assert.equal((await patch("job", { unit: "job.service" }))[1].lifecycle, "finite");
    assert.equal((await patch("job", { expectedProducers: 2 }))[0], 400);
    assert.equal((await patch("job", { lifecycle: "continuous" }))[0], 400);
    const [, probed] = await patch("job", { lifecycle: "continuous", healthUrl: "https://job.example/health" });
    assert.deepEqual([probed.lifecycle, probed.healthUrl], [undefined, "https://job.example/health"]);
    assert.equal((await patch("job", { expectedProducers: 2 }))[0], 200);
    assert.equal((await patch("job", { lifecycle: "finite" }))[0], 400);
    const [, finite] = await patch("job", { lifecycle: "finite", expectedProducers: null, healthUrl: null });
    assert.deepEqual([finite.lifecycle, finite.healthUrl, finite.expectedProducers], ["finite", null, undefined]);

    harness.db.exec("UPDATE services SET health_url = NULL WHERE name = 'web'");
    assert.equal((await patch("web", { unit: "web.service" }))[0], 200);
    assert.equal((await patch("web", { lifecycle: "continuous" }))[0], 400);
  } finally { harness.close(); }
});
