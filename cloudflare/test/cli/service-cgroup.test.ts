import assert from "node:assert/strict";
import { test } from "node:test";
import { cgroupStatus, decodeHostCgroupReport, unitNamesCgroup } from "../../src/core/installation/service-cgroup.ts";
import { ONLINE_WINDOW_MS } from "../../src/limits.ts";
import { fakeOrigin, runCli, sendJson } from "./support.ts";

const LINUX = `h_${"a".repeat(32)}`;
const MAC = `h_${"b".repeat(32)}`;
const SILENT = `h_${"c".repeat(32)}`;
const OLD = `h_${"d".repeat(32)}`;
const registered = (name: string, unit: string | null, hostIds: string[]) => ({ name, hostIds, healthUrl: null, unit, createdAtMs: 1_700_000_000_000 });
const SERVICES = [
  registered("stats", "openrc.stats", [LINUX]),
  registered("tansu", "openrc.tansu", [LINUX]),
  registered("observer", "smolrunners-macos", [LINUX]),
  registered("gone", "openrc.gone", [LINUX]),
  registered("runner", "runner.service", [MAC]),
  registered("quiet", null, [SILENT]),
  registered("late", "openrc.late", [OLD]),
  registered("orphan", "openrc.orphan", [])
];
const SAMPLES: Record<string, unknown> = {
  [LINUX]: { services: [{ name: "stats", cpuUsec: "1" }, { name: "gone", unavailable: true }] },
  [MAC]: { unavailable: ["psi", "services"] },
  [SILENT]: {},
  [OLD]: { services: [{ name: "late", cpuUsec: "1" }] }
};
const POINT = { atMs: 1_700_000_000_000, cpuCores: 0.1, memoryBytes: 1, ioBytesPerSec: 0 };

function origin(failing: "services" | "latest" | null = null) {
  return fakeOrigin((request, response) => {
    const url = new URL(request.url ?? "/", "http://origin");
    if (url.pathname === "/api/v1/services") return sendJson(response, { services: SERVICES });
    const found = /^\/api\/v1\/services\/([a-z0-9-]+)$/u.exec(url.pathname);
    if (found !== null) return sendJson(response, SERVICES.find(item => item.name === found[1]) ?? { error: { code: "not_found", message: "no" } }, SERVICES.some(item => item.name === found[1]) ? 200 : 404);
    if (/^\/api\/v1\/services\/[a-z0-9-]+\/deployments$/u.test(url.pathname)) return sendJson(response, { projectId: url.pathname.split("/")[4], worker: "w", enabled: true, sync: null, versions: [], deployments: [], markers: [] });
    if (url.pathname === "/api/v1/hosts") return sendJson(response, { hosts: [{ hostId: LINUX, name: "linux" }, { hostId: MAC, name: "mac" }, { hostId: SILENT, name: "silent" }, { hostId: OLD, name: "old" }] });
    const host = /^\/api\/v1\/hosts\/(h_[0-9a-f]{32})\/(latest|services)$/u.exec(url.pathname);
    if (host === null) return sendJson(response, { error: { code: "not_found", message: url.pathname } }, 404);
    if (host[2] === failing) return sendJson(response, { error: { code: "internal", message: "no" } }, 500);
    if (host[2] === "latest") return sendJson(response, { hostId: host[1], receivedAtMs: Date.now() - (host[1] === OLD ? 3_600_000 : 1000), sample: SAMPLES[host[1]!] });
    const toMs = Number(url.searchParams.get("toMs"));
    return sendJson(response, { hostId: host[1], fromMs: Number(url.searchParams.get("fromMs")), toMs, stepMs: 60_000, resolution: "1h", services: host[1] === LINUX ? [{ name: "stats", points: [POINT] }] : [] });
  });
}

await test("a host agent's newest sample says why a service has no cgroup data", () => {
  const NOW = 1_700_000_000_000;
  const at = (sample: unknown, ageMs = 1000) => decodeHostCgroupReport({ receivedAtMs: NOW - ageMs, sample });
  const report = at(SAMPLES[LINUX]);
  const state = (service: string, unit: string | null, reported: boolean | null = false, host: { report: typeof report | null } | null = { report }) => cgroupStatus({ service, unit, reported, host, nowMs: NOW }).state;
  assert.equal(state("stats", "openrc.stats", true), "reported");
  assert.equal(state("stats", "openrc.stats"), "not_in_window");
  assert.equal(state("tansu", "openrc.tansu"), "not_listed");
  assert.equal(state("tansu", null), "not_listed");
  assert.equal(state("observer", "smolrunners-macos"), "invalid_unit");
  assert.equal(state("gone", "openrc.gone"), "unavailable");
  assert.equal(state("runner", "runner.service", false, { report: at(SAMPLES[MAC]) }), "not_applicable");
  assert.equal(state("x", "x.service", false, { report: null }), "no_sample");
  assert.equal(state("x", "x.service", false, null), "no_host");
  assert.equal(state("stats", "openrc.stats", null), "no_usage_read");
  assert.equal(state("stats", "openrc.stats", false, { report: at(SAMPLES[LINUX], ONLINE_WINDOW_MS + 1) }), "stale");
  assert.equal(state("stats", "openrc.stats", false, { report: at(SAMPLES[LINUX], ONLINE_WINDOW_MS) }), "not_in_window");
  assert.equal(state("stats", "openrc.stats", true, { report: at(SAMPLES[LINUX], 86_400_000) }), "reported");
  assert.match(cgroupStatus({ service: "stats", unit: "openrc.stats", reported: false, host: { report: at(SAMPLES[LINUX], 3 * 3_600_000) }, nowMs: NOW }).detail, /newest sample is 3h old \(2023-11-14T19:13:20\.000Z\)/u);
  assert.match(cgroupStatus({ service: "tansu", unit: "openrc.tansu", reported: false, host: { report }, nowMs: NOW }).detail, /lists only gone, stats; add \{"name":"tansu","unit":"openrc.tansu"\}/u);
  assert.throws(() => decodeHostCgroupReport({ sample: {} }), /invalid latest host receivedAtMs/u);
  const slower = (ageMs: number) => state("stats", "openrc.stats", false, { report: decodeHostCgroupReport({ receivedAtMs: NOW - ageMs, staleAfterMs: 450_000, sample: SAMPLES[LINUX] }) });
  assert.deepEqual([slower(450_000), slower(450_001)], ["not_in_window", "stale"]);
  assert.throws(() => decodeHostCgroupReport({ receivedAtMs: 1, staleAfterMs: "45s", sample: {} }), /invalid latest host staleAfterMs/u);
  const gone = cgroupStatus({ service: "stats", unit: "openrc.stats", reported: false, host: { report: decodeHostCgroupReport({ receivedAtMs: NOW, retired: { atMs: NOW, reason: "gone" }, sample: SAMPLES[LINUX] }) }, nowMs: NOW });
  assert.equal(gone.state, "stale");
  assert.match(gone.detail, /the host was retired at/u);
  assert.throws(() => decodeHostCgroupReport({ receivedAtMs: 1 }), /invalid latest host sample/u);
});

await test("a registered unit names a cgroup only when the host agent can map it", () => {
  const valid = ["openrc.tansu", "openrc.a.b", "web.service", "web@1.service", "a-b@c.service", "web@.service", "docker-1.scope", "libpod-1.scope", "a-b.slice", "a.slice", "A1_b.service"];
  const invalid = ["", "nginx", "nginx.socket", ".service", "../x.service", "a/b.service", "@x.service", "a@b@c.service", "x@y.scope", ".scope", ".slice", "-.slice", "-a.slice", "a-.slice", "a--b.slice", "a@b.slice", "foo@bar.scope", "openrc.", "tansu", "smolrunners-macos", `${"a".repeat(123)}.service`];
  assert.deepEqual(valid.filter(unit => !unitNamesCgroup(unit)), []);
  assert.deepEqual(invalid.filter(unit => unitNamesCgroup(unit)), []);
});

await test("services usage and service inspect name the reason a service has no cgroup data", async () => {
  const fake = await origin();
  try {
    const usage = await runCli(["services", "usage", "--window", "7d", "--origin", fake.origin, "--json"]);
    assert.equal(usage.code, 0, usage.stdout + usage.stderr);
    const { payload } = JSON.parse(usage.stdout) as { payload: { hosts: { name: string; services: { service: string; cgroup: { state: string } }[] }[] } };
    const states = Object.fromEntries(payload.hosts.flatMap(host => host.services.map(row => [row.service, row.cgroup.state])));
    assert.deepEqual(states, { stats: "reported", tansu: "not_listed", observer: "invalid_unit", gone: "unavailable", runner: "not_applicable", quiet: "not_listed", late: "stale", orphan: "no_host" });

    const text = await runCli(["services", "usage", "--window", "7d", "--origin", fake.origin]);
    assert.equal(text.code, 0, text.stderr);
    assert.match(text.stdout, /tansu\s+no cgroup: not listed by the host agent/u);
    assert.match(text.stdout, /runner\s+no cgroup: not applicable, host has no cgroups/u);
    assert.match(text.stdout, /late\s+no cgroup: host sample is stale/u);
    assert.match(text.stdout, /orphan\s+no cgroup: no host assigned/u);

    const inspect = await runCli(["service", "inspect", "--service", "tansu", "--origin", fake.origin, "--json"]);
    const read = JSON.parse(inspect.stdout) as { payload: { cgroup: { hostId: string; state: string; detail: string }[] } };
    assert.equal(read.payload.cgroup.length, 1);
    assert.equal(read.payload.cgroup[0]!.hostId, LINUX);
    assert.equal(read.payload.cgroup[0]!.state, "not_listed");
    const stale = await runCli(["service", "inspect", "--service", "late", "--origin", fake.origin]);
    assert.match(stale.stdout, /cgroup h_d+\s+host sample is stale: the host's newest sample is 60m old/u);
    const orphan = await runCli(["service", "inspect", "--service", "orphan", "--origin", fake.origin]);
    assert.match(orphan.stdout, /cgroup \(no host\)\s+no host assigned: the service is not assigned to a host/u);
    const readable = await runCli(["service", "inspect", "--service", "runner", "--origin", fake.origin]);
    assert.match(readable.stdout, /cgroup h_b+\s+not applicable, host has no cgroups: the host agent has no cgroup v2 hierarchy/u);
  } finally {
    await fake.close();
  }
});

await test("a failed read says which read failed instead of blaming the host sample", async () => {
  for (const [failing, expected] of [["services", "usage could not be read"], ["latest", "host sample unreadable"]] as const) {
    const fake = await origin(failing);
    try {
      const inspect = await runCli(["service", "inspect", "--service", "tansu", "--origin", fake.origin, "--json"]);
      const read = JSON.parse(inspect.stdout) as { payload: { cgroup: { state: string }[] } };
      assert.equal(read.payload.cgroup[0]!.state, failing === "services" ? "no_usage_read" : "no_sample");
      const text = await runCli(["service", "inspect", "--service", "tansu", "--origin", fake.origin]);
      assert.match(text.stdout, new RegExp(`cgroup h_a+\\s+${expected}`, "u"));
    } finally {
      await fake.close();
    }
  }
});
