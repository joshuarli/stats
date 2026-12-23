import assert from "node:assert/strict";
import type { IncomingMessage } from "node:http";
import { test } from "node:test";
import { INCIDENT_BLIND_SPOT } from "../../src/observe/application/incident-model.ts";
import { INCIDENT_RULE } from "../../src/observe/core/limits.ts";
import { fakeOrigin, runCli, sendJson, type Handler } from "./support.ts";

const HOST_A = `h_${"a".repeat(32)}`;
const HOST_B = `h_${"b".repeat(32)}`;

interface Seen {
  readonly method: string;
  readonly url: string;
  readonly headers: IncomingMessage["headers"];
}

interface Fixture {
  readonly origin: string;
  readonly seen: Seen[];
  service: Record<string, unknown>;
  probeStatus: number;
  history: Record<string, unknown>;
  transitions: Record<string, unknown> | null;
  incident: Record<string, unknown> | null;
  close(): Promise<void>;
}

async function fixture(): Promise<Fixture> {
  let service: Record<string, unknown> = {};
  let probeStatus = 200;
  let history: Record<string, unknown> = { projectId: "web", worker: "web", enabled: true, sync: null, versions: [], deployments: [], markers: [] };
  let transitions: Record<string, unknown> | null = null;
  let incident: Record<string, unknown> | null = null;
  const seen: Seen[] = [];
  const handler: Handler = (request, response) => {
    seen.push({ method: request.method ?? "", url: request.url ?? "", headers: request.headers });
    if (request.method === "GET" && request.url === "/health") {
      response.writeHead(probeStatus, { "content-type": "text/plain" });
      response.end(probeStatus >= 200 && probeStatus < 300 ? "ok" : "bad");
      return;
    }
    if (request.method === "GET" && request.url === "/api/v1/services/web") return sendJson(response, service);
    if (request.method === "GET" && request.url === "/api/v1/services/web/deployments") return sendJson(response, history);
    if (request.method === "GET" && request.url === "/api/v1/services/web/health/transitions" && transitions !== null) return sendJson(response, transitions);
    if (request.method === "GET" && request.url === "/api/observe/web/external/incident" && incident !== null) return sendJson(response, incident);
    sendJson(response, { error: { code: "not_found", message: "missing" } }, 404);
  };
  const server = await fakeOrigin(handler);
  return {
    origin: server.origin,
    seen,
    get service() { return service; },
    set service(value) { service = value; },
    get probeStatus() { return probeStatus; },
    set probeStatus(value) { probeStatus = value; },
    get history() { return history; },
    set history(value) { history = value; },
    get transitions() { return transitions; },
    set transitions(value) { transitions = value; },
    get incident() { return incident; },
    set incident(value) { incident = value; },
    close: () => server.close()
  };
}

const deployment = {
  id: "11111111-1111-4111-8111-111111111111",
  atMs: 1_700_000_100_000,
  source: "marker",
  message: "release",
  versions: [{ id: "1.2.3", percentage: 100 }],
  deferred: false
};

const marked = {
  projectId: "web",
  worker: "web",
  enabled: true,
  sync: null,
  versions: [],
  deployments: [deployment],
  markers: [{ deploymentId: deployment.id, markerId: "v-1.2.3", hostIds: [HOST_A] }]
};

await test("service check reports an up probe, the latest marker, and sends no credential", async () => {
  const target = await fixture();
  target.service = { name: "web", hostIds: [HOST_A, HOST_B], healthUrl: `${target.origin}/health`, unit: "web.service", createdAtMs: 1_700_000_000_000, health: { status: "ok", atMs: 1_700_000_000_000, httpStatus: 200, ms: 2, checks: [], reason: null } };
  target.history = marked;
  try {
    const run = await runCli(["service", "check", "--service", "web", "--origin", target.origin, "--json"], {});
    assert.equal(run.code, 0, run.stdout + run.stderr);
    const payload = (JSON.parse(run.stdout) as { payload: { probe: { state: string; status: number }; latest: { version: string; markerId: string }; healthUrl: string; hostIds: string[] } }).payload;
    assert.equal(payload.probe.state, "up");
    assert.equal(payload.probe.status, 200);
    assert.equal(payload.latest.version, "1.2.3");
    assert.equal(payload.latest.markerId, "v-1.2.3");
    assert.equal(payload.healthUrl, `${target.origin}/health`);
    assert.deepEqual(payload.hostIds, [HOST_A, HOST_B]);

    const api = target.seen.filter(item => item.url.startsWith("/api/v1/"));
    const probe = target.seen.filter(item => item.url === "/health");
    assert.equal(api.length, 3);
    assert.ok(api.every(item => item.headers["cf-access-token"] === undefined && item.headers["authorization"] === undefined));
    assert.equal(probe.length, 0);

    const text = await runCli(["service", "check", "--service", "web", "--origin", target.origin], {});
    assert.equal(text.code, 0, text.stdout + text.stderr);
    assert.match(text.stdout, /probe: up, status 200/u);
    assert.match(text.stdout, /latest marker: 1\.2\.3/u);
  } finally {
    await target.close();
  }
});

await test("service check lists the probe's state changes newest first, and says so when the origin cannot", async () => {
  const target = await fixture();
  target.service = { name: "web", hostIds: [HOST_A], healthUrl: `${target.origin}/health`, unit: null, createdAtMs: 1_700_000_000_000, health: { status: "ok", atMs: 1_700_000_300_000, httpStatus: 200, ms: 2, checks: [], reason: null } };
  target.history = marked;
  const row = (atMs: number, status: string, httpStatus: number | null, reason: string | null) => ({ atMs, status, httpStatus, reason });
  target.transitions = { service: "web", retentionMs: 604_800_000, limit: 200, transitions: [row(1_700_000_300_000, "ok", 200, null), row(1_700_000_100_000, "down", 503, "http 503"), row(1_700_000_000_000, "ok", 200, null)] };
  try {
    const run = await runCli(["service", "check", "--service", "web", "--origin", target.origin, "--json"], {});
    assert.equal(run.code, 0, run.stdout + run.stderr);
    const { transitions } = (JSON.parse(run.stdout) as { payload: { transitions: { transitions: { atMs: number; status: string; httpStatus: number | null; reason: string | null }[] } } }).payload;
    assert.deepEqual(transitions.transitions.map(item => [item.status, item.httpStatus, item.reason]), [["ok", 200, null], ["down", 503, "http 503"], ["ok", 200, null]]);

    const text = await runCli(["service", "check", "--service", "web", "--origin", target.origin], {});
    assert.match(text.stdout, /probe history, newest first/u);
    assert.match(text.stdout, /2023-11-14T22:15:00\.000Z\s+down\s+503\s+http 503/u);
    assert.match(text.stdout, /2023-11-14T22:13:20\.000Z\s+ok\s+200\s+-\s+oldest kept/u);

    target.transitions = { service: "web", retentionMs: 604_800_000, limit: 200, transitions: [] };
    assert.match((await runCli(["service", "check", "--service", "web", "--origin", target.origin], {})).stdout, /probe history: no state recorded yet/u);
    target.transitions = null;
    const older = await runCli(["service", "check", "--service", "web", "--origin", target.origin, "--json"], {});
    assert.equal(older.code, 0, older.stdout + older.stderr);
    assert.equal((JSON.parse(older.stdout) as { payload: { transitions: unknown } }).payload.transitions, null);
    assert.match((await runCli(["service", "check", "--service", "web", "--origin", target.origin], {})).stdout, /probe history: the origin could not provide it/u);
  } finally {
    await target.close();
  }
});

await test("service check exits 7 for an ongoing incident and 5 for a silent producer, with the evidence", async () => {
  const target = await fixture();
  target.service = { name: "web", hostIds: [HOST_A], healthUrl: `${target.origin}/health`, unit: null, createdAtMs: 1_700_000_000_000, health: { status: "ok", atMs: 1_700_000_000_000, httpStatus: 200, ms: 2, checks: [], reason: null } };
  target.history = marked;
  const toMs = Date.UTC(2026, 11, 19, 20, 19);
  const producers = { state: "reporting", reporting: 1, stopped: 0, silentCount: 0, expected: null, silent: [] };
  const calm = { state: "ok", reason: "no operation meets the incident rule", atMs: toMs, fromMs: toMs - 86_400_000, toMs, rule: INCIDENT_RULE, operations: [], moreOperations: false, producers, coverage: null, gaps: [], notDetected: INCIDENT_BLIND_SPOT };
  const check = async (incident: Record<string, unknown> | null, ...flags: string[]) => {
    target.incident = incident;
    return await runCli(["service", "check", "--service", "web", "--origin", target.origin, ...flags], {});
  };
  const incident = {
    ...calm, state: "incident", reason: "registry.request: 92.0% fail now against a baseline of 0.0%",
    operations: [{
      operation: "registry.request", state: "failing", reason: "92.0% fail now against a baseline of 0.0%", source: "frames",
      current: { fromMs: toMs - 300_000, toMs, events: 1126, failed: 1036, cancelled: 0, share: 0.92, cancelledShare: 0 }, threshold: 0.1,
      baseline: { fromMs: toMs - 86_400_000, toMs: toMs - 180_000, events: 197_000, failed: 2, cancelled: 0, share: 0, cancelledShare: 0, hours: 12 },
      sinceOnset: { onsetMs: toMs - 180_000, durationMs: 180_000, badMinutes: 3, events: 1126, failed: 1036, cancelled: 0, share: 0.92, cancelledShare: 0 },
      cancellationRise: false, cancellationBaseline: null, cancellationThreshold: null
    }]
  };
  const silent = { ...calm, state: "silent", reason: "1 producer(s) stopped", producers: { ...producers, state: "silent", reporting: 0, silentCount: 1, silent: [{ id: "reader-a", startedAtMs: toMs - 7_200_000, lastReportedMs: toMs - 720_000, silentMs: 720_000 }] } };
  try {
    const failing = await check(incident, "--json");
    assert.equal(failing.code, 7, failing.stdout + failing.stderr);
    assert.deepEqual((JSON.parse(failing.stdout) as { payload: { incident: unknown } }).payload.incident, incident);
    const text = (await check(incident)).stdout;
    assert.match(text, /registry\.request: failing since 2026-12-19T20:16:00\.000Z, for 3 min/u);
    assert.match(text, /now: 92\.0% \(1036 of 1126\) in the last 5 min/u);
    assert.match(text, /baseline: median hour 0\.0%, over 2 failed of 197000 events .*threshold 10\.0%/u);
    assert.match(text, /not detected: .*edge/u);

    const quiet = await check(silent);
    assert.equal(quiet.code, 5, quiet.stdout + quiet.stderr);
    assert.match(quiet.stdout, /reader-a: silent for 12 min, last reported 2026-12-19T20:07:00\.000Z/u);

    const coverage = { state: "insufficient", reason: "2 of 3 expected producers reported", fromMs: toMs - 420_000, toMs, expected: 3, basis: "declared", reported: 2, unframed: 0, missing: { count: 1, unidentified: 1, producers: [] } };
    const uncovered = { ...calm, state: "insufficient-coverage", reason: coverage.reason, coverage };
    const short = await check(uncovered, "--json");
    assert.equal(short.code, 5, short.stdout + short.stderr);
    assert.deepEqual((JSON.parse(short.stdout) as { payload: { incident: unknown } }).payload.incident, uncovered);
    assert.match((await check(uncovered)).stdout, /producer coverage: insufficient \(2 of 3 expected producers reported\); missing: 1 not identified/u);
    assert.equal((await check({ ...incident, coverage })).code, 7, "an incident wins over missing producers");

    for (const state of ["ok", "idle", "stopped", "unknown"]) assert.equal((await check({ ...calm, state })).code, 0, state);
    const older = await check(null);
    assert.equal(older.code, 0);
    assert.match(older.stdout, /incident: the origin could not provide it/u);
  } finally {
    await target.close();
  }
});

await test("service check prints when incidents were not checked, and exits 5 for an unproven operation", async () => {
  const target = await fixture();
  target.service = { name: "web", hostIds: [HOST_A], healthUrl: `${target.origin}/health`, unit: null, createdAtMs: 1_700_000_000_000, health: { status: "ok", atMs: 1_700_000_000_000, httpStatus: 200, ms: 2, checks: [], reason: null } };
  target.history = marked;
  const toMs = Date.UTC(2026, 11, 19, 20, 19);
  const producers = { state: "unknown", reporting: 0, stopped: 0, silentCount: 0, expected: null, silent: [] };
  const calm = { state: "unknown", reason: "no event in the last 5 minutes and no producer sends interval frames, so idle and dead look the same", atMs: toMs, fromMs: toMs - 86_400_000, toMs, rule: INCIDENT_RULE, operations: [], moreOperations: false, producers, coverage: null, gaps: [], notDetected: INCIDENT_BLIND_SPOT };
  try {
    target.incident = calm;
    const unchecked = await runCli(["service", "check", "--service", "web", "--origin", target.origin], {});
    assert.equal(unchecked.code, 0, unchecked.stdout + unchecked.stderr);
    assert.match(unchecked.stdout, /incidents were not checked/u);

    const unproven = {
      ...calm, state: "unknown", reason: "registry.request: 90.0% fail, but fewer than 100 events came before it, so there is no baseline",
      operations: [{
        operation: "registry.request", state: "unproven", reason: "90.0% fail, but fewer than 100 events came before it, so there is no baseline", source: "frames",
        current: { fromMs: toMs - 300_000, toMs, events: 100, failed: 90, cancelled: 0, share: 0.9, cancelledShare: 0 }, threshold: null,
        baseline: null,
        sinceOnset: { onsetMs: toMs - 180_000, durationMs: 180_000, badMinutes: 3, events: 100, failed: 90, cancelled: 0, share: 0.9, cancelledShare: 0 },
        cancellationRise: false, cancellationBaseline: null, cancellationThreshold: null
      }]
    };
    target.incident = unproven;
    const failed = await runCli(["service", "check", "--service", "web", "--origin", target.origin], {});
    assert.equal(failed.code, 5, failed.stdout + failed.stderr);
    assert.doesNotMatch(failed.stdout, /incidents were not checked/u);
    assert.match(failed.stdout, /registry\.request: unproven/u);
  } finally {
    await target.close();
  }
});

await test("service check reports a failing probe as regressed", async () => {
  const target = await fixture();
  target.service = { name: "web", hostIds: [HOST_A], healthUrl: `${target.origin}/health`, unit: null, createdAtMs: 1_700_000_000_000, health: { status: "down", atMs: 1_700_000_000_000, httpStatus: 503, ms: 2, checks: [], reason: "http 503" } };
  target.history = marked;
  try {
    const run = await runCli(["service", "check", "--service", "web", "--origin", target.origin, "--json"], {});
    assert.equal(run.code, 7, run.stdout + run.stderr);
    const payload = (JSON.parse(run.stdout) as { payload: { probe: { state: string; status: number; detail: string } } }).payload;
    assert.equal(payload.probe.state, "down");
    assert.equal(payload.probe.status, 503);
    assert.match(payload.probe.detail, /http 503/u);
  } finally {
    await target.close();
  }
});

await test("service check fails missing health and reports pending markers or unprobed services", async () => {
  const unconfigured = await fixture();
  unconfigured.service = { name: "web", hostIds: [HOST_A], healthUrl: null, unit: null, createdAtMs: 1_700_000_000_000 };
  unconfigured.history = marked;
  try {
    const run = await runCli(["service", "check", "--service", "web", "--origin", unconfigured.origin, "--json"], {});
    assert.equal(run.code, 7, run.stdout + run.stderr);
    const payload = (JSON.parse(run.stdout) as { payload: { probe: { state: string; detail: string } } }).payload;
    assert.equal(payload.probe.state, "down");
    assert.match(payload.probe.detail, /missing/u);
    assert.equal(unconfigured.seen.some(item => item.url === "/health"), false);
  } finally {
    await unconfigured.close();
  }

  const unmarked = await fixture();
  unmarked.service = { name: "web", hostIds: [HOST_A], healthUrl: `${unmarked.origin}/health`, unit: null, createdAtMs: 1_700_000_000_000, health: { status: "degraded", atMs: 1_700_000_000_000, httpStatus: 200, ms: 2, checks: [], reason: null } };
  try {
    const run = await runCli(["service", "check", "--service", "web", "--origin", unmarked.origin, "--json"], {});
    assert.equal(run.code, 5, run.stdout + run.stderr);
    const payload = (JSON.parse(run.stdout) as { payload: { latest: unknown; probe: { state: string } } }).payload;
    assert.equal(payload.latest, null);
    assert.equal(payload.probe.state, "up");
  } finally {
    await unmarked.close();
  }

  const unreachable = await fixture();
  unreachable.service = { name: "web", hostIds: [HOST_A], healthUrl: "http://127.0.0.1:1/health", unit: null, createdAtMs: 1_700_000_000_000 };
  unreachable.history = marked;
  try {
    const run = await runCli(["service", "check", "--service", "web", "--origin", unreachable.origin, "--json"], {});
    assert.equal(run.code, 5, run.stdout + run.stderr);
    const payload = (JSON.parse(run.stdout) as { payload: { probe: { state: string; status: number | null } } }).payload;
    assert.equal(payload.probe.state, "unavailable");
    assert.equal(payload.probe.status, null);
  } finally {
    await unreachable.close();
  }
});

await test("service check answers for a finite service without a probe or a marker, says what it cannot judge, and still fails an incident", async () => {
  const target = await fixture();
  target.service = { name: "web", hostIds: [HOST_A], healthUrl: null, unit: null, lifecycle: "finite", createdAtMs: 1_700_000_000_000, health: { status: "unprobed" } };
  const toMs = Date.UTC(2026, 11, 19, 20, 19);
  const producers = { state: "stopped", reporting: 0, stopped: 1, silentCount: 0, expected: null, silent: [] };
  const calm = { state: "idle", reason: "no operation in the last 5 minutes", atMs: toMs, fromMs: toMs - 86_400_000, toMs, rule: INCIDENT_RULE, operations: [], moreOperations: false, producers, coverage: null, gaps: [], notDetected: INCIDENT_BLIND_SPOT };
  const check = (...options: string[]) => runCli(["service", "check", "--service", "web", "--origin", target.origin, ...options], {});
  try {
    target.incident = calm;
    const run = await check("--json");
    assert.equal(run.code, 0, run.stdout + run.stderr);
    const { payload } = JSON.parse(run.stdout) as { payload: { lifecycle: string; completeness: string; probe: { state: string }; latest: unknown } };
    assert.deepEqual([payload.lifecycle, payload.probe.state, payload.latest], ["finite", "unavailable", null]);
    assert.match(payload.completeness, /cannot say whether every run finished/u);
    assert.match((await check()).stdout, /completeness: .*judge completeness from the run's own receipts/u);

    for (const state of ["silent", "insufficient-coverage"]) {
      target.incident = { ...calm, state };
      assert.equal((await check()).code, 0, state);
    }
    target.incident = { ...calm, state: "incident" };
    assert.equal((await check()).code, 7);

    target.incident = calm;
    target.service = { ...target.service, healthUrl: `${target.origin}/health` };
    assert.equal((await check()).code, 5, "a finite service that has a health URL waits for its first probe");
  } finally {
    await target.close();
  }
});
