import assert from "node:assert/strict";
import { test } from "node:test";
import { cgroupStatus, decodeHostCgroupReport, unitNamesCgroup } from "../../src/core/installation/service-cgroup.ts";
import { fakeOrigin, runCli, sendJson } from "./support.ts";

const LINUX = `h_${"a".repeat(32)}`;
const MAC = `h_${"b".repeat(32)}`;
const SILENT = `h_${"c".repeat(32)}`;
const registered = (name: string, unit: string | null, hostIds: string[]) => ({ name, hostIds, healthUrl: null, unit, createdAtMs: 1_700_000_000_000 });
const SERVICES = [
  registered("stats", "openrc.stats", [LINUX]),
  registered("tansu", "openrc.tansu", [LINUX]),
  registered("observer", "smolrunners-macos", [LINUX]),
  registered("gone", "openrc.gone", [LINUX]),
  registered("runner", "runner.service", [MAC]),
  registered("quiet", null, [SILENT])
];
const SAMPLES: Record<string, unknown> = {
  [LINUX]: { services: [{ name: "stats", cpuUsec: "1" }, { name: "gone", unavailable: true }] },
  [MAC]: { unavailable: ["psi", "services"] },
  [SILENT]: {}
};
const POINT = { atMs: 1_700_000_000_000, cpuCores: 0.1, memoryBytes: 1, ioBytesPerSec: 0 };

function origin() {
  return fakeOrigin((request, response) => {
    const url = new URL(request.url ?? "/", "http://origin");
    if (url.pathname === "/api/v1/services") return sendJson(response, { services: SERVICES });
    const found = /^\/api\/v1\/services\/([a-z0-9-]+)$/u.exec(url.pathname);
    if (found !== null) return sendJson(response, SERVICES.find(item => item.name === found[1]) ?? { error: { code: "not_found", message: "no" } }, SERVICES.some(item => item.name === found[1]) ? 200 : 404);
    if (/^\/api\/v1\/services\/[a-z0-9-]+\/deployments$/u.test(url.pathname)) return sendJson(response, { projectId: url.pathname.split("/")[4], worker: "w", enabled: true, sync: null, versions: [], deployments: [], markers: [] });
    if (url.pathname === "/api/v1/hosts") return sendJson(response, { hosts: [{ hostId: LINUX, name: "linux" }, { hostId: MAC, name: "mac" }, { hostId: SILENT, name: "silent" }] });
    const host = /^\/api\/v1\/hosts\/(h_[0-9a-f]{32})\/(latest|services)$/u.exec(url.pathname);
    if (host === null) return sendJson(response, { error: { code: "not_found", message: url.pathname } }, 404);
    if (host[2] === "latest") return sendJson(response, { hostId: host[1], receivedAtMs: 1, sample: SAMPLES[host[1]!] });
    const toMs = Number(url.searchParams.get("toMs"));
    return sendJson(response, { hostId: host[1], fromMs: Number(url.searchParams.get("fromMs")), toMs, stepMs: 60_000, resolution: "1h", services: host[1] === LINUX ? [{ name: "stats", points: [POINT] }] : [] });
  });
}

await test("a host agent's newest sample says why a service has no cgroup data", () => {
  const report = decodeHostCgroupReport({ sample: SAMPLES[LINUX] });
  const state = (service: string, unit: string | null, reported = false) => cgroupStatus({ service, unit, reported, report }).state;
  assert.equal(state("stats", "openrc.stats", true), "reported");
  assert.equal(state("stats", "openrc.stats"), "not_in_window");
  assert.equal(state("tansu", "openrc.tansu"), "not_listed");
  assert.equal(state("tansu", null), "not_listed");
  assert.equal(state("observer", "smolrunners-macos"), "invalid_unit");
  assert.equal(state("gone", "openrc.gone"), "unavailable");
  assert.equal(cgroupStatus({ service: "runner", unit: "runner.service", reported: false, report: decodeHostCgroupReport({ sample: SAMPLES[MAC] }) }).state, "not_applicable");
  assert.equal(cgroupStatus({ service: "x", unit: "x.service", reported: false, report: null }).state, "no_sample");
  assert.match(cgroupStatus({ service: "tansu", unit: "openrc.tansu", reported: false, report }).detail, /lists only gone, stats; add \{"name":"tansu","unit":"openrc.tansu"\}/u);
  assert.deepEqual(["openrc.tansu", "web.service", "docker-1.scope", "a-b.slice", "smolrunners-macos", "openrc.", "tansu"].map(unitNamesCgroup), [true, true, true, true, false, false, false]);
  assert.throws(() => decodeHostCgroupReport({}), /invalid latest host sample/u);
});

await test("services usage and service inspect name the reason a service has no cgroup data", async () => {
  const fake = await origin();
  try {
    const usage = await runCli(["services", "usage", "--window", "7d", "--origin", fake.origin, "--json"]);
    assert.equal(usage.code, 0, usage.stdout + usage.stderr);
    const { payload } = JSON.parse(usage.stdout) as { payload: { hosts: { name: string; services: { service: string; cgroup: { state: string } }[] }[] } };
    const states = Object.fromEntries(payload.hosts.flatMap(host => host.services.map(row => [row.service, row.cgroup.state])));
    assert.deepEqual(states, { stats: "reported", tansu: "not_listed", observer: "invalid_unit", gone: "unavailable", runner: "not_applicable", quiet: "not_listed" });

    const text = await runCli(["services", "usage", "--window", "7d", "--origin", fake.origin]);
    assert.equal(text.code, 0, text.stderr);
    assert.match(text.stdout, /tansu\s+no cgroup: not listed by the host agent/u);
    assert.match(text.stdout, /runner\s+no cgroup: not applicable, host has no cgroups/u);

    const inspect = await runCli(["service", "inspect", "--service", "tansu", "--origin", fake.origin, "--json"]);
    const read = JSON.parse(inspect.stdout) as { payload: { cgroup: { hostId: string; state: string; detail: string }[] } };
    assert.equal(read.payload.cgroup.length, 1);
    assert.equal(read.payload.cgroup[0]!.hostId, LINUX);
    assert.equal(read.payload.cgroup[0]!.state, "not_listed");
    const readable = await runCli(["service", "inspect", "--service", "runner", "--origin", fake.origin]);
    assert.match(readable.stdout, /cgroup h_b+\s+not applicable, host has no cgroups: the host agent has no cgroup v2 hierarchy/u);
  } finally {
    await fake.close();
  }
});
