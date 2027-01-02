import assert from "node:assert/strict";
import { test } from "node:test";
import { EXIT } from "../../src/cli/exit.ts";
import { authorized, fakeOrigin, runCli, sendJson, type FakeOrigin, type Handler } from "./support.ts";

const ROLLOUT = "rollout-1";
const heatmap = { fromMs: 0, bucketMs: 60_000, edges: [], cells: [], failed: [], p95WallMs: [] };
const route = (n: number) => ({ label: `GET /r${n}`, requests: 10, failed: 1, cpuMs: n, p50WallMs: 1, p95WallMs: 2, p99WallMs: 3, p50CpuMs: 1, p95CpuMs: 2 });
const trace = { key: "k", traceId: "a".repeat(32), stage: "worker", kind: "fetch", label: "GET /x", objectId: null, status: 200, outcome: "ok", failed: false, cpuMs: 1, wallMs: 5, atMs: 1_700_000_000_000, version: "v1", errorCount: 0, objectInvocations: 0, objectCpuMs: 0 };
const issue = { fingerprint: "b".repeat(64), name: "Error", operation: null, frame: null, state: "open", occurrences: 3, firstAtMs: 1, lastAtMs: 2, lastVersion: null, versions: 1, firstVersion: null, firstVersionLabel: null };
const impact = { rolloutId: ROLLOUT, atMs: 1_700_000_000_000, previousRolloutId: null, introduced: ["v2"], state: "measured", baselineMs: 1, newIssues: [], regressions: [], versions: [{ version: "v2", label: null, introduced: true, requests: 10, failed: 1 }], routes: [] };

const sampling = { keepPerMillion: 10_000, kept: 12, observed: 1_000 };
const shopRoute = { ...route(1), label: "GET /products/:handle", requests: 12, observed: 1_000 };

function handler(overrides: { routes?: unknown } = {}): Handler {
  return (request, response) => {
    if (!authorized(request)) return void response.writeHead(401).end();
    const path = (request.url ?? "").split("?")[0] ?? "";
    switch (path) {
      case "/api/observe/stats/explore": return sendJson(response, { fromMs: 0, toMs: 1, route: null, routes: overrides.routes ?? [route(1), route(2)], heatmap });
      case "/api/observe/stats/traces": return sendJson(response, { items: [trace], next: "5.ab" });
      case "/api/observe/stats/issues": return sendJson(response, { items: [issue], next: null });
      case "/api/observe/nanoshop-storied/explore": return sendJson(response, { fromMs: 0, toMs: 1, route: null, routes: [shopRoute], heatmap, sampling });
      case "/api/observe/nanoshop-storied/traces": return sendJson(response, { items: [trace], next: null, sampling });
      case `/api/observe/nanoshop-storied/rollouts/${ROLLOUT}/impact`: return sendJson(response, { ...impact, sampling });
      case "/api/observe/usr-memories/explore": return sendJson(response, { fromMs: 0, toMs: 1, route: null, routes: [route(1)], heatmap });
      case `/api/observe/stats/rollouts/${ROLLOUT}/impact`: return sendJson(response, impact);
      default: return void response.writeHead(404).end();
    }
  };
}

async function withOrigin(handle: Handler, body: (origin: FakeOrigin) => Promise<void>): Promise<void> {
  const origin = await fakeOrigin(handle);
  try {
    await body(origin);
  } finally {
    await origin.close();
  }
}

const run = (origin: FakeOrigin, args: readonly string[], json = true) => runCli([...args, ...(json ? ["--json"] : []), "--origin", origin.origin], {});

await test("observe has no mutating subcommands", async () => {
  await withOrigin(handler(), async origin => {
    for (const word of ["resolve", "reopen", "sourcemap"]) {
      const result = await run(origin, ["observe", word, "--project", "stats"]);
      assert.equal(result.code, EXIT.usage, word);
    }
    assert.equal(origin.seen.length, 0);
  });
});

await test("window and state are validated before any request", async () => {
  await withOrigin(handler(), async origin => {
    for (const args of [["routes", "--window", "30d"], ["traces", "--window", "2h"], ["issues", "--state", "closed"], ["issues", "--introduced-in", "bad id"], ["deployment", "--deployment", "bad id"]]) {
      const result = await run(origin, ["observe", ...args.slice(0, 1), "--project", "stats", ...args.slice(1)]);
      assert.equal(result.code, EXIT.usage, args.join(" "));
    }
    assert.equal(origin.seen.length, 0);
  });
});

await test("observe application totals a non-tail service's application events and refuses a malformed service name", async () => {
  const totals = { fromMs: 1_000, toMs: 2_000, operations: [{ operation: "note.save", events: 40, failed: 2, durationMsSum: 800, durationMsMax: 90, firstAtMs: 1_100, lastAtMs: 1_900 }] };
  const handle: Handler = (request, response) => {
    if (!authorized(request)) return void response.writeHead(401).end();
    const url = new URL(request.url ?? "/", "http://x");
    if (url.pathname === "/api/observe/tansu/external/operations") return sendJson(response, totals);
    if (url.pathname === "/api/observe/tansu/external/telemetry/summary") return sendJson(response, { fromMs: 1_000, toMs: 2_000, stepMs: 60_000, buckets: [] });
    return void response.writeHead(404).end();
  };
  await withOrigin(handle, async origin => {
    const result = await run(origin, ["observe", "application", "--service", "tansu", "--window", "6h"]);
    assert.equal(result.code, EXIT.ok, result.stdout + result.stderr);
    const body = JSON.parse(result.stdout) as { project: string; windows: unknown; payload: { source: string; span: string; operations: unknown } };
    assert.equal(body.project, "tansu");
    assert.deepEqual(body.windows, [{ fromMs: 1_000, toMs: 2_000 }]);
    assert.deepEqual(body.payload, { span: "6h", fromMs: 1_000, toMs: 2_000, source: "application", buckets: { fromMs: 1_000, toMs: 2_000, stepMs: 60_000, items: [] }, operations: totals.operations });
    for (const seen of origin.seen) {
      const query = new URL(seen.url, origin.origin).searchParams;
      assert.equal(Number(query.get("to")) - Number(query.get("from")), 21_600_000);
      assert.equal(seen.method, "GET");
    }
    assert.equal(origin.seen.length, 2);

    const text = await run(origin, ["observe", "application", "--service", "tansu"], false);
    assert.match(text.stdout, /note\.save\s+40\s+2\s+5\.0%\s+20 ms\s+90 ms/u);

    const seen = origin.seen.length;
    const refused = await run(origin, ["observe", "application", "--service", "../stats"]);
    assert.equal(refused.code, EXIT.usage);
    assert.equal(origin.seen.length, seen);
  });
});

await test("observe application renders frame-derived totals, gaps, overflow, sampling without frames, and covered zeros explicitly", async () => {
  const base = { fromMs: 1_000, toMs: 2_000, operations: [] };
  const operation = { operation: "note.save", events: 4, failed: 1, durationMsSum: 54, durationMsMax: 30, firstAtMs: 1_100, lastAtMs: 1_900 };
  const renderFor = async (frames: Record<string, unknown>) => {
    const handle: Handler = (request, response) => {
      if (!authorized(request)) return void response.writeHead(401).end();
      const url = new URL(request.url ?? "/", "http://x");
      if (url.pathname === "/api/observe/tansu/external/operations") return sendJson(response, { ...base, frames });
      if (url.pathname === "/api/observe/tansu/external/telemetry/summary") return sendJson(response, { fromMs: 1_000, toMs: 2_000, stepMs: 60_000, buckets: [] });
      return void response.writeHead(404).end();
    };
    const origin = await fakeOrigin(handle);
    try {
      return {
        json: await run(origin, ["observe", "application", "--service", "tansu", "--window", "6h"]),
        text: await run(origin, ["observe", "application", "--service", "tansu", "--window", "6h"], false)
      };
    } finally {
      await origin.close();
    }
  };

  const complete = await renderFor({ status: "complete", complete: true, gaps: [], frames: 3, lifetimes: 1, totals: { operations: 4, successes: 3, failures: 1 }, overflow: null, operations: [operation], firstAtMs: 1_100, lastToMs: 1_900 });
  assert.equal(complete.json.code, EXIT.ok, complete.json.stdout + complete.json.stderr);
  assert.equal(complete.text.code, EXIT.ok, complete.text.stderr);
  assert.equal((JSON.parse(complete.json.stdout) as { payload: { frames: { status: string; operations: unknown[] } } }).payload.frames.status, "complete");
  assert.match(complete.text.stdout, /interval frames: complete \(3 frames from 1 lifetimes; /u);
  assert.match(complete.text.stdout, /frame total: 4 operations, 1 failed \(3 successful\)/u);
  assert.match(complete.text.stdout, /note\.save\s+4\s+1\s+25\.0%\s+14 ms\s+30 ms/u);
  assert.doesNotMatch(complete.text.stdout, /incomplete|withheld|insufficient data/u);

  const incomplete = await renderFor({ status: "incomplete", complete: false, gaps: ["producer p1 is missing sequence 2", "no interval frame covers a gap"], frames: 2, lifetimes: 1, totals: { operations: 2, successes: 2, failures: 0 }, overflow: null, operations: [{ ...operation, events: 2, failed: 0, durationMsSum: 30, durationMsMax: 20 }], firstAtMs: 1_100, lastToMs: 1_900 });
  assert.equal(incomplete.text.code, EXIT.ok, incomplete.text.stderr);
  assert.match(incomplete.text.stdout, /interval frames: incomplete \(2 frames from 1 lifetimes; /u);
  assert.match(incomplete.text.stdout, /frame coverage gaps:\n- producer p1 is missing sequence 2\n- no interval frame covers a gap/u);
  assert.match(incomplete.text.stdout, /operation \(observed\)/u);
  assert.match(incomplete.text.stdout, /frame total: 2 operations, 0 failed \(2 successful\)/u);
  assert.match(incomplete.text.stdout, /frame coverage is incomplete; these are observed frame counts only and do not prove the full window/u);

  const overflow = await renderFor({ status: "overflow", complete: false, gaps: ["producer p1 sequence 3 overflowed 2 series, 9 operations, 1 failed"], frames: 1, lifetimes: 1, totals: { operations: 10, successes: 9, failures: 1 }, overflow: { series: 2, count: 9, failed: 1 }, operations: [], firstAtMs: 1_100, lastToMs: 1_900 });
  assert.equal(overflow.text.code, EXIT.ok, overflow.text.stderr);
  assert.match(overflow.text.stdout, /interval frames: overflow \(1 frames from 1 lifetimes; /u);
  assert.match(overflow.text.stdout, /frame total: 10 operations, 1 failed \(9 successful\)/u);
  assert.match(overflow.text.stdout, /per-operation metrics withheld because frames overflowed \(2 series, 9 operations, 1 failed overflowed\); the exact total is kept above/u);
  assert.doesNotMatch(overflow.text.stdout, /\bno operations\b|\b0 operations\b/u);

  const idle = await renderFor({ status: "complete", complete: true, gaps: [], frames: 1, lifetimes: 1, totals: { operations: 0, successes: 0, failures: 0 }, overflow: null, operations: [], firstAtMs: 1_100, lastToMs: 1_900 });
  assert.equal(idle.text.code, EXIT.ok, idle.text.stderr);
  assert.match(idle.text.stdout, /no operations were recorded in the covered frames/u);
  assert.doesNotMatch(idle.text.stdout, /incomplete|not a zero/u);

  const sampled = await renderFor({ status: "sampled-unframed", complete: false, gaps: ["sampledOut events have no interval frames in this window"], frames: 0, lifetimes: 0, totals: null, overflow: null, operations: [], firstAtMs: null, lastToMs: null });
  assert.equal(sampled.text.code, EXIT.ok, sampled.text.stderr);
  assert.match(sampled.text.stdout, /interval frames: sampled-unframed \(0 frames from 0 lifetimes; no frame time span\)/u);
  assert.match(sampled.text.stdout, /frame coverage gaps:\n- sampledOut events have no interval frames in this window/u);
  assert.match(sampled.text.stdout, /frame-derived metrics are insufficient data: sampledOut events have no frames covering this window/u);
  assert.doesNotMatch(sampled.text.stdout, /\bno operations\b|\b0 operations\b|frame total/u);
});

await test("observe application reads an exact --from/--to window with minute buckets and refuses windows it cannot serve", async () => {
  const toMs = Math.floor(Date.now() / 60_000) * 60_000 - 60_000;
  const fromMs = toMs - 7_200_000;
  const iso = (atMs: number) => new Date(atMs).toISOString();
  const buckets = [
    { atMs: fromMs + 60_000, events: 10, failed: 0, cancelled: 0, status5xx: 0 },
    { atMs: fromMs + 3_600_000, events: 8, failed: 3, cancelled: 1, status5xx: 2 },
    { atMs: fromMs + 3_660_000, events: 9, failed: 1, cancelled: 0, status5xx: 1 }
  ];
  const handle: Handler = (request, response) => {
    if (!authorized(request)) return void response.writeHead(401).end();
    const url = new URL(request.url ?? "/", "http://x");
    const from = Number(url.searchParams.get("from"));
    const to = Number(url.searchParams.get("to"));
    if (url.pathname === "/api/observe/stuff/external/operations") return sendJson(response, { fromMs: from, toMs: to, operations: [{ operation: "publish", events: 27, failed: 4, durationMsSum: 270, durationMsMax: 30, firstAtMs: fromMs + 60_000, lastAtMs: fromMs + 3_660_000 }] });
    if (url.pathname === "/api/observe/stuff/external/telemetry/summary") return sendJson(response, { fromMs: from, toMs: to, stepMs: 60_000, buckets });
    return void response.writeHead(404).end();
  };
  await withOrigin(handle, async origin => {
    const exact = ["observe", "application", "--service", "stuff", "--from", iso(fromMs), "--to", iso(toMs)];
    const json = await run(origin, exact);
    assert.equal(json.code, EXIT.ok, json.stdout + json.stderr);
    const body = JSON.parse(json.stdout) as { windows: unknown; payload: { span: unknown; buckets: { stepMs: number; items: unknown[] } } };
    assert.deepEqual(body.windows, [{ fromMs, toMs }]);
    assert.equal(body.payload.span, null);
    assert.equal(body.payload.buckets.stepMs, 60_000);
    assert.deepEqual(body.payload.buckets.items, buckets);
    assert.equal(origin.seen.length, 2);
    for (const seen of origin.seen) {
      const query = new URL(seen.url, origin.origin).searchParams;
      assert.equal(query.get("from"), String(fromMs));
      assert.equal(query.get("to"), String(toMs));
    }

    const text = await run(origin, exact, false);
    assert.equal(text.code, EXIT.ok, text.stderr);
    assert.ok(text.stdout.includes(`observe application, window: [${iso(fromMs)}, ${iso(toMs)})`), text.stdout);
    assert.match(text.stdout, /buckets of 1 min: 3 with events, 2 with failures/u);
    assert.ok(text.stdout.includes(`first failing bucket ${iso(fromMs + 3_600_000)}, last ${iso(fromMs + 3_660_000)}`), text.stdout);

    const epoch = await run(origin, ["observe", "application", "--service", "stuff", "--from", String(fromMs), "--to", String(toMs)]);
    assert.equal(epoch.code, EXIT.ok, epoch.stdout + epoch.stderr);
    assert.deepEqual((JSON.parse(epoch.stdout) as { windows: unknown }).windows, [{ fromMs, toMs }]);

    const seen = origin.seen.length;
    const refuse = async (args: readonly string[], message: RegExp) => {
      const result = await run(origin, ["observe", "application", "--service", "stuff", ...args]);
      assert.equal(result.code, EXIT.usage, args.join(" ") + result.stdout);
      assert.match((JSON.parse(result.stdout) as { error: { message: string } }).error.message, message);
    };
    const nowMs = Date.now();
    await refuse(["--from", iso(nowMs - 8 * 86_400_000), "--to", iso(toMs)], /beyond the 7-day observe retention; the earliest start is/u);
    await refuse(["--from", iso(fromMs), "--to", iso(nowMs + 3_600_000)], /--to is in the future/u);
    await refuse(["--from", iso(toMs), "--to", iso(fromMs)], /--from must be before --to/u);
    await refuse(["--from", iso(fromMs)], /--from.*--to/u);
    await refuse(["--to", iso(toMs)], /--from.*--to/u);
    await refuse(["--from", iso(fromMs), "--to", iso(toMs), "--window", "1h"], /--window.*--from|--from.*--window/u);
    await refuse(["--from", "yesterday", "--to", iso(toMs)], /epoch milliseconds or an ISO 8601 UTC time/u);
    await refuse(["--from", "2026-02-30T10:00:00Z", "--to", iso(toMs)], /epoch milliseconds or an ISO 8601 UTC time/u);
    await refuse(["--from", "2026-12-20T24:00:00Z", "--to", iso(toMs)], /epoch milliseconds or an ISO 8601 UTC time/u);
    await refuse(["--from", String(toMs - 59_000), "--to", String(toMs - 1_000)], /at least one whole minute/u);
    assert.equal(origin.seen.length, seen);

    const unaligned = await run(origin, ["observe", "application", "--service", "stuff", "--from", String(fromMs - 59_000), "--to", String(toMs + 59_000 - 60_000)]);
    assert.equal(unaligned.code, EXIT.ok, unaligned.stdout + unaligned.stderr);
    const narrowed = JSON.parse(unaligned.stdout) as { windows: unknown; payload: { buckets: { fromMs: number; toMs: number } } };
    assert.deepEqual(narrowed.windows, [{ fromMs, toMs: toMs - 60_000 }]);
    assert.deepEqual([narrowed.payload.buckets.fromMs, narrowed.payload.buckets.toMs], [fromMs, toMs - 60_000]);

    const withSeconds = await run(origin, ["observe", "application", "--service", "stuff", "--from", iso(fromMs).replace(".000Z", "Z"), "--to", iso(toMs).replace(":00.000Z", "Z")]);
    assert.equal(withSeconds.code, EXIT.ok, withSeconds.stdout + withSeconds.stderr);
  });
});
