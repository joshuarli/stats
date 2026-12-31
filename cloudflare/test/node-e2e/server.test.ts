import assert from "node:assert/strict";
import { spawn, type ChildProcess } from "node:child_process";
import { chmodSync, existsSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { request as httpRequest } from "node:http";
import { join, resolve } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { test } from "node:test";
import type { AddressInfo } from "node:net";
import type { SummaryPoint } from "../../src/aggregate.ts";
import { readHistory } from "../support/history.ts";
import { comparisonBounds } from "../../src/deployments/compare.ts";
import { encodeFrame, type SourceBatch } from "../../src/ingest/encode.ts";
import { histogramBucket } from "../../src/observe/ingest/frames.ts";
import type { IntervalFrame } from "../../src/observe/ingest/model.ts";
import { agentDeliversABatch } from "../agent-e2e/flow.ts";
import { identityProxy } from "../cli/node-server.ts";
import { collector, fakeOrigin, projectEntry, runCli, sendJson } from "../cli/support.ts";

const ROOT = resolve(import.meta.dirname, "../..");
const SCRATCH = resolve(ROOT, "../.work/tmp");
const SMOKE = resolve(ROOT, "../deploy/deployed-smoke.sh");
const LOGIN = "node-e2e@example.com";

interface Started {
  readonly child: ChildProcess;
  readonly origin: string;
  output(): string;
  exited(): Promise<number | null>;
}

function launch(env: Record<string, string>): { child: ChildProcess; output: () => string; exited: () => Promise<number | null> } {
  const child = spawn(process.execPath, ["--experimental-strip-types", process.env["STATS_NODE_ENTRYPOINT"] ?? "src/node/main.ts"], { cwd: ROOT, env: { PATH: process.env.PATH ?? "", ...env }, stdio: ["ignore", "pipe", "pipe"] });
  let output = "";
  child.stdout!.on("data", chunk => { output += String(chunk); });
  child.stderr!.on("data", chunk => { output += String(chunk); });
  const exit = new Promise<number | null>(resolve => child.on("exit", code => resolve(code)));
  return { child, output: () => output, exited: () => exit };
}

async function start(dataDir: string, extra: Record<string, string> = {}): Promise<Started> {
  const launched = launch({ STATS_DATA_DIR: dataDir, STATS_LISTEN: "127.0.0.1:0", STATS_AUTH: "tailscale", ...extra });
  const port = await new Promise<number>((resolvePort, reject) => {
    const timer = setTimeout(() => reject(new Error(`server did not report a port: ${launched.output()}`)), 10_000);
    launched.child.stdout!.on("data", () => {
      const match = /"event":"listening","host":"127\.0\.0\.1","port":(\d+)/u.exec(launched.output());
      if (match === null) return;
      clearTimeout(timer);
      resolvePort(Number(match[1]));
    });
    void launched.exited().then(code => reject(new Error(`server exited with ${code}: ${launched.output()}`)));
  });
  return { ...launched, origin: `http://127.0.0.1:${port}` };
}

async function smoke(origin: string): Promise<{ code: number | null; output: string }> {
  const child = spawn("sh", [SMOKE], { env: { ...process.env, STATS_URL: origin, TMPDIR: SCRATCH }, stdio: ["ignore", "pipe", "pipe"] });
  let output = "";
  child.stdout.on("data", chunk => { output += String(chunk); });
  child.stderr.on("data", chunk => { output += String(chunk); });
  const code = await new Promise<number | null>(resolveCode => child.on("exit", resolveCode));
  return { code, output };
}

await test("the Node server passes the deployed smoke, stores the real agent's batch, and keeps it across a graceful SIGTERM", async () => {
  const dataDir = mkdtempSync(join(SCRATCH, "node-e2e-"));
  try {
    const server = await start(dataDir);
    let host: { hostId: string; token: string };
    try {
      const proxy = await identityProxy(Number(new URL(server.origin).port), []);
      let smoked: { code: number | null; output: string };
      try {
        smoked = await smoke(`http://localhost:${(proxy.address() as AddressInfo).port}`);
      } finally {
        proxy.close();
      }
      assert.equal(smoked.code, 0, smoked.output);
      assert.match(smoked.output, /^OK: /mu);
      host = await agentDeliversABatch({ origin: server.origin, credentials: { "Tailscale-User-Login": LOGIN }, request: (url, init) => fetch(url, init) });
    } finally {
      server.child.kill("SIGTERM");
    }
    assert.equal(await server.exited(), 0, server.output());
    assert.match(server.output(), /"event":"stopped"/u);
    assert.ok(!server.output().includes(host.token), "the server log contains a host token");

    const db = new DatabaseSync(join(dataDir, "stats.sqlite"), { readOnly: true });
    try {
      const stored = db.prepare("SELECT COUNT(*) AS samples FROM samples WHERE host_id = ?").get(host.hostId) as { samples: number };
      assert.equal(stored.samples, 1);
    } finally {
      db.close();
    }

    const restarted = await start(dataDir);
    try {
      const latest = await fetch(`${restarted.origin}/api/v1/hosts/${host.hostId}/latest`, { headers: { "Tailscale-User-Login": LOGIN } });
      assert.equal(latest.status, 200);
    } finally {
      restarted.child.kill("SIGINT");
    }
    assert.equal(await restarted.exited(), 0, restarted.output());
  } finally {
    rmSync(dataDir, { recursive: true, force: true });
  }
});

await test("SIGTERM stops new connections but finishes a request already in flight before the server exits", async () => {
  const dataDir = mkdtempSync(join(SCRATCH, "node-e2e-drain-"));
  try {
    const server = await start(dataDir);
    const frame = readFileSync(resolve(ROOT, "../fixtures/v2/frames/minimal.stb2"));
    const { port } = new URL(server.origin);
    const inFlight = httpRequest({ host: "127.0.0.1", port, path: "/ingest/v2/batches", method: "POST", headers: { Authorization: "Bearer nft_drainDRAINdrainDRAINdrainDRAINdrainDRAIN000", "Content-Type": "application/vnd.stats.ingest.v2", "Content-Length": String(frame.byteLength) } });
    const status = new Promise<number>((resolveStatus, reject) => {
      inFlight.on("response", response => {
        response.resume();
        resolveStatus(response.statusCode ?? 0);
      });
      inFlight.on("error", reject);
    });
    inFlight.write(frame.subarray(0, 8));
    await new Promise(resolveWait => setTimeout(resolveWait, 200));
    server.child.kill("SIGTERM");
    await new Promise(resolveWait => setTimeout(resolveWait, 200));
    await assert.rejects(fetch(`${server.origin}/health`), "a new connection was accepted after SIGTERM");
    inFlight.end(frame.subarray(8));
    assert.equal(await status, 401);
    assert.equal(await server.exited(), 0, server.output());
  } finally {
    rmSync(dataDir, { recursive: true, force: true });
  }
});

await test("the Node server refuses to start without its allowlist or data directory", async () => {
  const dataDir = mkdtempSync(join(SCRATCH, "node-e2e-config-"));
  try {
    for (const [env, message] of [
      [{ STATS_AUTH: "tailscale" }, /STATS_DATA_DIR is required/u],
      [{ STATS_DATA_DIR: dataDir }, /STATS_AUTH is required/u]
    ] as const) {
      const launched = launch(env);
      assert.equal(await launched.exited(), 2, launched.output());
      assert.match(launched.output(), message);
    }
  } finally {
    rmSync(dataDir, { recursive: true, force: true });
  }
});

await test("a second Node server on the same data directory exits 2 and leaves the first serving", async () => {
  const dataDir = mkdtempSync(join(SCRATCH, "node-e2e-lock-"));
  try {
    const first = await start(dataDir);
    try {
      const second = launch({ STATS_DATA_DIR: dataDir, STATS_LISTEN: "127.0.0.1:0", STATS_AUTH: "tailscale" });
      assert.equal(await second.exited(), 2, second.output());
      assert.match(second.output(), /stats: STATS_DATA_DIR .* is in use by another server/u);
      assert.equal((await fetch(`${first.origin}/health`)).status, 200);
    } finally {
      first.child.kill("SIGTERM");
    }
    assert.equal(await first.exited(), 0, first.output());
  } finally {
    rmSync(dataDir, { recursive: true, force: true });
  }
});

function socketServer(dataDir: string, socket: string) {
  return launch({ STATS_DATA_DIR: dataDir, STATS_LISTEN: `unix:${socket}`, STATS_AUTH: "tailscale" });
}

function overSocket(socket: string, path: string, headers: Record<string, string> = {}): Promise<number> {
  return new Promise((resolveStatus, reject) => {
    const outgoing = httpRequest({ socketPath: socket, path, headers }, response => {
      response.resume();
      resolveStatus(response.statusCode ?? 0);
    });
    outgoing.on("error", reject);
    outgoing.end();
  });
}

async function listening(launched: ReturnType<typeof launch>): Promise<void> {
  const deadline = Date.now() + 10_000;
  while (!launched.output().includes('"event":"listening"')) {
    if (Date.now() > deadline) throw new Error(`server did not listen: ${launched.output()}`);
    await new Promise(resolveWait => setTimeout(resolveWait, 25));
  }
}

await test("the Node server on a Unix socket serves health and an authorized route, owns the socket 0600, replaces a stale one, refuses a live one, and unlinks it on SIGTERM", async () => {
  const dir = mkdtempSync(join(SCRATCH, "ns-"));
  const socket = join(dir, "s.sock");
  try {
    const first = socketServer(dir, socket);
    await listening(first);
    assert.equal(statSync(socket).mode & 0o777, 0o600);
    assert.equal(await overSocket(socket, "/health"), 200);
    assert.equal(await overSocket(socket, "/api/v1/hosts"), 401);
    assert.equal(await overSocket(socket, "/api/v1/hosts", { "Tailscale-User-Login": LOGIN }), 200);

    const second = socketServer(mkdtempSync(join(dir, "other-")), socket);
    assert.equal(await second.exited(), 2, second.output());
    assert.match(second.output(), /stats: STATS_LISTEN .* is in use by another server/u);
    assert.equal(await overSocket(socket, "/health"), 200);

    first.child.kill("SIGKILL");
    await first.exited();
    assert.ok(existsSync(socket), "a killed server leaves its socket behind");
    const replacement = socketServer(mkdtempSync(join(dir, "again-")), socket);
    await listening(replacement);
    assert.equal(await overSocket(socket, "/health"), 200);
    replacement.child.kill("SIGTERM");
    assert.equal(await replacement.exited(), 0, replacement.output());
    assert.ok(!existsSync(socket), "the socket is removed on shutdown");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

await test("an acknowledged ingest survives SIGKILL with exact readback", async () => {
  const dataDir = mkdtempSync(join(SCRATCH, "node-e2e-kill-"));
  let server: Started | undefined;
  try {
    server = await start(dataDir);
    const headers = { "Tailscale-User-Login": LOGIN, "content-type": "application/json" };
    const created = await fetch(`${server.origin}/api/v1/admin/hosts`, { method: "POST", headers, body: JSON.stringify({ name: "durable" }) });
    assert.equal(created.status, 201);
    const host = await created.json() as { hostId: string; token: string };
    const source = JSON.parse(readFileSync(resolve(ROOT, "../fixtures/v2/sources/minimal.json"), "utf8")) as SourceBatch;
    const frame = encodeFrame({ ...source, hostId: host.hostId, samples: [{ ...source.samples[0]!, atMs: String(Date.now()) }] });
    const ingest = await fetch(`${server.origin}/ingest/v2/batches`, { method: "POST", headers: { authorization: `Bearer ${host.token}`, "content-type": "application/vnd.stats.ingest.v2" }, body: frame });
    assert.equal(ingest.status, 200);
    const latest = () => fetch(`${server!.origin}/api/v1/hosts/${host.hostId}/latest`, { headers: { "Tailscale-User-Login": LOGIN } });
    const before = await latest();
    assert.equal(before.status, 200);
    const expected = await before.text();
    assert.ok(existsSync(join(dataDir, "stats.sqlite-wal")));
    server.child.kill("SIGKILL");
    assert.equal(await server.exited(), null);
    server = await start(dataDir);
    const after = await latest();
    assert.equal(after.status, 200);
    assert.equal(await after.text(), expected);
  } finally {
    if (server !== undefined && server.child.exitCode === null && server.child.signalCode === null) {
      server.child.kill("SIGTERM");
      await server.exited();
    }
    rmSync(dataDir, { recursive: true, force: true });
  }
});

await test("SIGTERM finishes within its deadline when a client never completes a request", async () => {
  const dataDir = mkdtempSync(join(SCRATCH, "node-e2e-stuck-"));
  const server = await start(dataDir);
  const { port } = new URL(server.origin);
  const stuck = httpRequest({ host: "127.0.0.1", port, path: "/ingest/v2/batches", method: "POST", headers: { authorization: "Bearer nft_drainDRAINdrainDRAINdrainDRAINdrainDRAIN000", "content-type": "application/vnd.stats.ingest.v2", "content-length": "100" } });
  stuck.on("error", () => {});
  try {
    stuck.write("x");
    await new Promise<void>(resolve => stuck.once("socket", socket => socket.once("connect", () => resolve())));
    await new Promise<void>(resolve => setTimeout(resolve, 200));
    server.child.kill("SIGTERM");
    let timer: NodeJS.Timeout | undefined;
    const result = await Promise.race([server.exited().then(code => ({ code })), new Promise<null>(resolve => { timer = setTimeout(() => resolve(null), 12_000); })]);
    clearTimeout(timer);
    assert.notEqual(result, null, "server failed to stop with an incomplete request");
    assert.equal(result!.code, 0, server.output());
  } finally {
    stuck.destroy();
    if (server.child.exitCode === null && server.child.signalCode === null) { server.child.kill("SIGKILL"); await server.exited(); }
    rmSync(dataDir, { recursive: true, force: true });
  }
});

await test("ten consecutive restarts preserve exact data and recover health within 15 seconds", async () => {
  const dataDir = mkdtempSync(join(SCRATCH, "node-e2e-cycles-"));
  let server: Started | undefined;
  try {
    server = await start(dataDir);
    const created = await fetch(`${server.origin}/api/v1/admin/hosts`, { method: "POST", headers: { "Tailscale-User-Login": LOGIN, "content-type": "application/json" }, body: JSON.stringify({ name: "restart" }) });
    assert.equal(created.status, 201);
    const host = await created.json() as { hostId: string; token: string };
    const source = JSON.parse(readFileSync(resolve(ROOT, "../fixtures/v2/sources/minimal.json"), "utf8")) as SourceBatch;
    const frame = encodeFrame({ ...source, hostId: host.hostId, samples: [{ ...source.samples[0]!, atMs: String(Date.now()) }] });
    assert.equal((await fetch(`${server.origin}/ingest/v2/batches`, { method: "POST", headers: { authorization: `Bearer ${host.token}`, "content-type": "application/vnd.stats.ingest.v2" }, body: frame })).status, 200);
    const read = () => fetch(`${server!.origin}/api/v1/hosts/${host.hostId}/latest`, { headers: { "Tailscale-User-Login": LOGIN } });
    const expected = await (await read()).text();
    for (let cycle = 0; cycle < 10; cycle++) {
      const started = performance.now();
      server.child.kill("SIGTERM");
      assert.equal(await server.exited(), 0, server.output());
      server = await start(dataDir);
      assert.equal((await fetch(`${server.origin}/health`)).status, 200);
      assert.equal((await fetch(`${server.origin}/api/v1/runtime`, { headers: { "Tailscale-User-Login": LOGIN } })).status, 200);
      assert.equal(await (await read()).text(), expected);
      assert.ok(performance.now() - started < 15_000, `restart ${cycle + 1} exceeded 15 seconds`);
    }
  } finally {
    if (server !== undefined && server.child.exitCode === null && server.child.signalCode === null) { server.child.kill("SIGTERM"); await server.exited(); }
    rmSync(dataDir, { recursive: true, force: true });
  }
});

await test("startup identity exposes its release on health and full details on the authenticated runtime route", async () => {
  const dataDir = mkdtempSync(join(SCRATCH, "node-e2e-identity-"));
  const commit = "abcdef1234567890abcdef1234567890abcdef12";
  const server = await start(dataDir, { APPLICATION_EVENTS_RELEASE: "release-123", STATS_SOURCE_COMMIT: commit });
  try {
    assert.match(server.output(), /"event":"startup_identity"/u);
    assert.match(server.output(), /"sourceCommit":"abcdef1234567890abcdef1234567890abcdef12"/u);
    assert.equal((await fetch(`${server.origin}/api/v1/runtime`)).status, 401);
    const response = await fetch(`${server.origin}/api/v1/runtime`, { headers: { "Tailscale-User-Login": LOGIN } });
    const body = await response.json() as { identity: { release: string; sourceCommit: string; node: string; schemas: { installation: number; applicationEvents: number; metrics: string } } };
    assert.equal(body.identity.release, "release-123");
    assert.equal(body.identity.sourceCommit, commit);
    assert.equal(body.identity.node, process.version);
    assert.ok(body.identity.schemas.installation > 0);
    assert.equal(body.identity.schemas.applicationEvents, 1);
    assert.equal(body.identity.schemas.metrics, "stats-infra-metrics/2");
    const health = await (await fetch(`${server.origin}/health`)).text();
    assert.equal((JSON.parse(health) as { release: string }).release, "release-123");
    assert.doesNotMatch(health, /abcdef1234567890|node|schema/u);
  } finally {
    server.child.kill("SIGTERM");
    await server.exited();
    rmSync(dataDir, { recursive: true, force: true });
  }
});

function minuteFrames(window: { readonly fromMs: number; readonly toMs: number }, id: string, durationMs: number): IntervalFrame[] {
  const frames: IntervalFrame[] = [];
  for (let fromMs = window.fromMs; fromMs < window.toMs; fromMs += 60_000) {
    const sequence = frames.length + 1;
    frames.push({
      schemaVersion: 1, producer: { id, startedAtMs: window.fromMs }, sequence, fromMs, toMs: fromMs + 60_000, final: fromMs + 60_000 === window.toMs,
      totals: { recorded: 2 * sequence, failed: 0, invalid: 0, sampledOut: 0, eventsDropped: 0 },
      series: [{ release: "1.0.0", operation: "note.save", outcome: "ok", count: 2, kept: 2, durationMsSum: 2 * durationMs, durationMsMax: durationMs, buckets: [[histogramBucket(durationMs), 2]], work: {} }],
      overflow: { series: 0, count: 0, failed: 0 }
    });
  }
  return frames;
}

await test("statsctl verify passes a faster release only when every expected producer reported to the server", async () => {
  const dataDir = mkdtempSync(join(SCRATCH, "node-e2e-coverage-"));
  const server = await start(dataDir);
  const proxy = await identityProxy(Number(new URL(server.origin).port), []);
  const origin = `http://localhost:${(proxy.address() as AddressInfo).port}`;
  const post = async (path: string, body: unknown, token?: string): Promise<unknown> => {
    const response = await fetch(`${origin}${path}`, { method: "POST", headers: { "content-type": "application/json", ...(token === undefined ? {} : { authorization: `Bearer ${token}` }) }, body: JSON.stringify(body) });
    const text = await response.text();
    assert.ok(response.ok, `${path}: ${response.status} ${text}`);
    return JSON.parse(text);
  };
  try {
    const { hostId } = await post("/api/v1/admin/hosts", { name: "coverage" }) as { hostId: string };
    const releasedAtMs = Date.now() - 3 * 3_600_000;
    const { before, after } = comparisonBounds(releasedAtMs, "1h");
    for (const [service, reportedAfter, code, verdict] of [["whole", ["c", "d"], 0, "improved"], ["short", ["c"], 5, "insufficient-coverage"]] as const) {
      const tokens = await post("/api/v1/admin/services", { name: service, hostIds: [hostId], healthUrl: `${server.origin}/health` }) as { deployToken: string; ingestToken: string };
      const declared = await runCli(["service", "update", "--service", service, "--expected-producers", "2", "--origin", origin]);
      assert.equal(declared.code, 0, declared.stderr);
      for (const [version, atMs] of [["1.0.0", releasedAtMs - 3 * 3_600_000], ["1.1.0", releasedAtMs]] as const) {
        await post(`/ingest/services/${service}/deployments`, { markerId: version, version, hostIds: [hostId], atMs }, tokens.deployToken);
      }
      for (const [window, ids, durationMs] of [[before, ["a", "b"], 20], [after, reportedAfter, 10]] as const) {
        for (const id of ids) await post(`/ingest/observe/v1/${service}/batches`, { events: [], intervals: minuteFrames(window, id, durationMs) }, tokens.ingestToken);
      }
      const policy = join(dataDir, `${service}.json`);
      writeFileSync(policy, JSON.stringify({ schema: "statsctl-policy/1", id: "coverage", hypothesis: "The new build saves notes faster than the old one.", service, metric: "application.duration", operation: "note.save", direction: "decrease", minChangePercent: 10, floor: 1, window: "1h" }));
      const run = await runCli(["verify", "--service", service, "--deployment", "latest", "--policy", policy, "--origin", origin, "--json"]);
      assert.equal(run.code, code, run.stdout + run.stderr);
      const { payload } = JSON.parse(run.stdout) as { payload: { verdict: string; producerCoverage: { after: { state: string; expected: number; basis: string; reported: number } } } };
      assert.equal(payload.verdict, verdict);
      const coverage = payload.producerCoverage.after;
      assert.deepEqual([coverage.state, coverage.expected, coverage.basis, coverage.reported], [code === 0 ? "sufficient" : "insufficient", 2, "declared", reportedAfter.length]);
    }
  } finally {
    proxy.close();
    server.child.kill("SIGTERM");
    await server.exited();
    rmSync(dataDir, { recursive: true, force: true });
  }
});

await test("XSH projects matches statsctl through a loopback proxy", { skip: !process.env["STATS_XSH"] }, async () => {
  const script = "xsh-statsctl/statsctl.xsh";
  function normalized(value: string) {
    const parsed: unknown = JSON.parse(value);
    assert.ok(parsed && typeof parsed === "object" && "generatedAtMs" in parsed);
    assert.ok(Number.isSafeInteger(parsed.generatedAtMs));
    return { ...parsed, generatedAtMs: 0 };
  }
  const first = projectEntry("alpha", { collector: { ...collector, lastSuccessAtMs: 123 } });
  const second = projectEntry("zz-service", { collector: { ...collector, stale: true, lastSuccessAtMs: null } });
  let body: unknown = [second, first];
  let status = 200;
  let transient = 0;
  const proxy = await fakeOrigin((_, response) => {
    if (transient > 0) {
      transient -= 1;
      sendJson(response, {}, 503);
    } else sendJson(response, body, status);
  });
  try {
    const args = ["projects", "--origin", proxy.origin];
    for (const rows of [[second, first], []]) {
      body = rows;
      for (const options of [args, [...args, "--json"]]) {
        const reference = await runCli(options);
        const actual = await runXsh(script, options);
        assert.equal(reference.code, 0, reference.stderr);
        assert.equal(actual.code, 0, actual.output);
        if (options.includes("--json")) {
          assert.deepEqual(normalized(actual.output), normalized(reference.stdout));
        } else assert.equal(actual.output, reference.stdout);
      }
    }
    for (const [code, data, expected] of [
      [200, [first, first], 4], [200, [projectEntry("x", { workerBilling: "unknown" })], 4],
      [200, [projectEntry("x", { collector: { ...collector, lastRunAtMs: -1 } })], 4],
      [200, [projectEntry("x", { name: "😀".repeat(65) })], 4],
      [200, [projectEntry("x", { collector: { stale: false } })], 4],
      [200, [projectEntry("x", { buckets: Array.from({ length: 257 }, () => "a") })], 4],
      [200, "a".repeat(1048576), 4], [401, {}, 3], [302, {}, 3], [404, {}, 4]
    ] as const) {
      status = code;
      body = data;
      const actual = await runXsh(script, [...args, "--json"]);
      assert.equal(actual.code, expected, actual.output);
      const envelope = normalized(actual.output);
      assert.ok("schema" in envelope && envelope.schema === "statsctl/1");
      assert.ok("error" in envelope && !("payload" in envelope));
    }
    status = 200;
    body = [first];
    transient = 2;
    const before = proxy.seen.length;
    assert.equal((await runXsh(script, args)).code, 0);
    assert.equal(proxy.seen.length - before, 3);
    assert.ok(proxy.seen.every(call => call.method === "GET" && call.url === "/api/v1/projects"));
    assert.equal((await runXsh(script, [...args, "--origin", proxy.origin])).code, 2);
    assert.equal((await runXsh(script, ["projects", "--origin", "http://example.org:80"])).code, 2);

    const live = { hostId: "h_" + "a".repeat(32), name: "shared", createdAtMs: 0, lastReceivedAtMs: 12, revoked: false, online: true };
    body = { retiredHosts: 2, hosts: [
      live,
      { ...live, hostId: "h_" + "b".repeat(32), online: false, freshness: { state: "offline" },
        collection: { profile: "batch", sampleIntervalMs: 2000, uploadIntervalMs: 5000 } },
      { ...live, hostId: "h_" + "c".repeat(32), name: "new", online: false, lastReceivedAtMs: null },
      { ...live, hostId: "h_" + "d".repeat(32), name: "gone", revoked: true }
    ] };
    const hosts = ["hosts", "--origin", proxy.origin];
    for (const filter of [[], ["--name", "shared"], ["--name", "missing"]]) {
      for (const mode of [[], ["--json"]]) {
        const options = [...hosts, ...filter, ...mode];
        const reference = await runCli(options);
        const actual = await runXsh(script, options);
        assert.equal(reference.code, 0, reference.stderr);
        assert.equal(actual.code, 0, actual.output);
        if (mode.length) assert.deepEqual(normalized(actual.output), normalized(reference.stdout));
        else assert.equal(actual.output, reference.stdout);
      }
    }
    for (const invalid of [{ hostId: "host" }, { freshness: { state: "gone" } }, { collection: {} }, { lastReceivedAtMs: -1 }]) {
      body = { hosts: [{ ...live, ...invalid }] };
      assert.equal((await runXsh(script, [...hosts, "--name", "missing"])).code, 4);
    }
  } finally {
    await proxy.close();
  }
});

async function runXsh(script: string, args: string[], stopAfterMs?: number) {
  const child = spawn(process.env["STATS_XSH"]!, [resolve(ROOT, "../packages", script), "--", ...args],
    { stdio: ["ignore", "pipe", "pipe"], timeout: 45000 });
  let output = "";
  child.stdout.on("data", chunk => { output += String(chunk); });
  child.stderr.on("data", chunk => { output += String(chunk); });
  const timer = stopAfterMs === undefined ? undefined : setTimeout(() => child.kill("SIGTERM"), stopAfterMs);
  try {
    return await new Promise<{ code: number | null; signal: NodeJS.Signals | null; output: string }>((done, reject) => {
      child.once("error", reject);
      child.once("close", (code, signal) => done({ code, signal, output }));
    });
  } finally {
    clearTimeout(timer);
  }
}

await test("XSH Linux agent produces readable host history", { skip: !process.env["STATS_XSH"] || process.platform !== "linux" }, async () => {
  const dir = mkdtempSync(join(SCRATCH, "xsh-agent-"));
  try {
    const server = await start(dir);
    try {
      const headers = { "Tailscale-User-Login": LOGIN };
      const created = await fetch(server.origin + "/api/v1/admin/hosts", {
        method: "POST", headers: { ...headers, "Content-Type": "application/json" }, body: JSON.stringify({ name: "xsh-agent" })
      });
      assert.equal(created.status, 201);
      const { hostId, token } = await created.json() as { hostId: string; token: string };
      const file = join(dir, "token");
      writeFileSync(file, token, { mode: 0o600 });
      const port = new URL(server.origin).port;
      const config = join(dir, "agent.json");
      writeFileSync(config, JSON.stringify({ endpoint: "http://127.0.0.1:" + port, hostId, tokenFile: "token", uploadIntervalMs: 10000 }), { mode: 0o600 });
      chmodSync(file, 0o640);
      const denied = await runXsh("xsh-wire/agent.xsh", ["start", config]);
      assert.ok(!denied.output.includes(token));
      assert.notEqual(denied.code, 0);
      assert.match(denied.output, /must be owner-only/u);
      chmodSync(file, 0o600);
      // The first sample goes out at 10 s; the one taken at 15 s only with the final flush.
      const { code, output } = await runXsh("xsh-wire/agent.xsh", ["start", config], 17000);
      assert.ok(!output.includes(token) && !server.output().includes(token));
      assert.equal(code, 0, output);
      assert.equal(output.trim(), "telemetry stopped: sampled=2 sample_failures=0 accepted=2 duplicates=0 rejected_by_server=0 dropped_local=0 upload_failures=0");
      const now = Date.now();
      const history = await fetch(server.origin + "/api/v1/hosts/" + hostId + "/history?kind=summary&from=" + (now - 60000) + "&to=" + now, { headers });
      assert.equal(history.status, 200);
      const report = readHistory(await history.arrayBuffer()) as unknown as { points: SummaryPoint[] };
      assert.equal(report.points.length, 2);
      assert.equal(report.points[0]?.cpu, undefined);
      const point = report.points[1];
      assert.ok(point?.cpu && [point.cpu.user, point.cpu.system, point.cpu.idle].every(Number.isFinite));
      assert.ok(point.coverageMs > 0);
      const proxy = await identityProxy(Number(port), []);
      try {
        const latest = await runXsh("xsh-statsctl/statsctl.xsh", [String((proxy.address() as AddressInfo).port), hostId]);
        assert.equal(latest.code, 0, latest.output);
        assert.ok(latest.output.startsWith(hostId + " at_ms=" + point.atMs + " seq="));
        assert.match(latest.output, /CPU ticks user=\d+ system=\d+ idle=\d+ total=\d+/u);
      } finally {
        proxy.close();
      }
    } finally {
      server.child.kill("SIGTERM");
      await server.exited();
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
