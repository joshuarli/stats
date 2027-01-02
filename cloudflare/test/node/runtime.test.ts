import assert from "node:assert/strict";
import { rmSync } from "node:fs";
import type { AddressInfo } from "node:net";
import { join } from "node:path";
import { mock, test } from "node:test";
import { DatabaseSync } from "node:sqlite";
import { MetricStore } from "../../src/metrics/store.ts";
import { MetricStoreCore } from "../../src/metrics/store-core.ts";
import type { SqlDatabase, SqlValue } from "../../src/core/sql.ts";
import { nodeSqlScopes } from "../../src/node/sql.ts";
import { openNodeInstallation } from "../../src/node/installation.ts";
import { NodeRuntime } from "../../src/node/runtime.ts";
import { createStatsServer } from "../../src/node/server.ts";
import { scratchDirectory } from "./support.ts";

await test("runtime samples are stored, expose unavailable data honestly, and require authentication", async () => {
  const directory = scratchDirectory("node-runtime");
  const metrics = new MetricStore(join(directory, "metrics.sqlite"));
  const runtime = new NodeRuntime(() => metrics);
  runtime.setIdentity({ release: "stats-node-test", sourceCommit: "0123456789abcdef", node: process.version,
    schemas: { installation: 1, applicationEvents: 1, observations: null } });
  const installation = openNodeInstallation({ path: join(directory, "stats.sqlite"), runtime });
  const server = createStatsServer({ metrics: async () => Response.json({}), installation: request => installation.core.fetch(request), assets: async () => new Response("ok"), transport: "tcp", runtime });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  const origin = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
  try {
    await installation.core.createHost("runtime");
    runtime.sample();
    const sample = runtime.snapshot();
    assert.ok(sample.process.cpuUserUs >= 0);
    assert.ok(sample.process.rssBytes > 0);
    assert.equal(sample.process.openFds === null, process.platform !== "linux");
    assert.equal(sample.sqlite["installation"]!.rowsRead, null);
    assert.ok(sample.sqlite["installation"]!.statements > 0);
    assert.ok(metrics.connection.prepare("SELECT COUNT(*) AS n FROM native_runtime_samples").get()!.n as number > 0);
    const rss = metrics.nativeSeries("rss_bytes", sample.atMs - 10_000, sample.atMs + 10_000);
    assert.equal(rss.length, 1);
    assert.ok(typeof rss[0]!.value === "number" && rss[0]!.value > 0);
    const identity = rss[0]!.identity as { release: string | null; sourceCommit: string | null; node: string; processStartMs: number };
    assert.equal(typeof identity.node, "string");
    assert.ok(Number.isSafeInteger(identity.processStartMs) && identity.processStartMs > 0);
    assert.ok(Object.hasOwn(identity, "release") && Object.hasOwn(identity, "sourceCommit"));
    const statements = metrics.nativeSeries("sqlite_statements", sample.atMs - 10_000, sample.atMs + 10_000);
    assert.ok((statements[0]!.value as Record<string, number>)["installation"]! > 0);
    assert.throws(() => metrics.nativeSeries("sqlite_rows_read", 0, Date.now()), RangeError);
    assert.equal((await fetch(`${origin}/api/v1/runtime`)).status, 401);
    const response = await fetch(`${origin}/api/v1/runtime`, { headers: { "tailscale-user-login": "owner@example.com" } });
    assert.equal(response.status, 200);
    const data = await response.json() as { process: { rssBytes: number } };
    assert.ok(data.process.rssBytes > 0);
  } finally {
    server.closeAllConnections();
    await new Promise<void>(resolve => server.close(() => resolve()));
    runtime.stop();
    await installation.shutdown();
    metrics.close();
    rmSync(directory, { recursive: true, force: true });
  }
});

await test("runtime samples keep one day, and a store opened over a longer table keeps its newest 8640", () => {
  const directory = scratchDirectory("node-runtime-retention");
  const path = join(directory, "metrics.sqlite");
  const day = 86_400_000;
  const now = 1_793_510_415_000;
  const seeded = new MetricStore(path);
  seeded.recordNativeRuntime(now - 2 * day, "{}");
  const insert = seeded.connection.prepare("INSERT INTO native_runtime_samples VALUES (?, '{}')");
  for (let index = 1; index <= 9000; index += 1) insert.run(now - index * 5000);
  seeded.close();
  const metrics = new MetricStore(path);
  try {
    const span = () => metrics.connection.prepare("SELECT COUNT(*) AS rows, MIN(at_ms) AS oldest, MAX(at_ms) AS newest FROM native_runtime_samples").get();
    metrics.recordNativeRuntime(now, "{}");
    assert.deepEqual({ ...span() }, { rows: 8640, oldest: now - 8639 * 5000, newest: now });
    metrics.recordNativeRuntime(now + 10_000, "{}");
    assert.deepEqual({ ...span() }, { rows: 8641, oldest: now - 8639 * 5000, newest: now + 10_000 });
    metrics.recordNativeRuntime(now + day, "{}");
    assert.deepEqual({ ...span() }, { rows: 2, oldest: now + 10_000, newest: now + day });
  } finally {
    metrics.close();
    rmSync(directory, { recursive: true, force: true });
  }
});

await test("expired runtime samples are deleted once an hour, and readers still see the newest day", () => {
  const hour = 3_600_000;
  const day = 24 * hour;
  const start = 1_793_510_400_000;
  const db = new DatabaseSync(":memory:");
  const deletes: number[] = [];
  const inner = nodeSqlScopes(db).open();
  const counting: SqlDatabase = {
    rows: <T>(query: string, ...params: SqlValue[]) => inner.rows<T>(query, ...params),
    each: <T>(query: string, params: readonly SqlValue[], visit: (row: T) => void) => { inner.each<T>(query, params, visit); },
    run: (query, ...params) => { if (query.startsWith("DELETE FROM native_runtime_samples WHERE at_ms <=")) deletes.push(Number(params[0]) + day); inner.run(query, ...params); },
    transaction: fn => inner.transaction(fn),
    rowsWritten: () => inner.rowsWritten(),
    total: () => inner.total(),
    databaseBytes: () => inner.databaseBytes()
  };
  const store = new MetricStoreCore(counting);
  const record = (index: number): number => {
    const at = start + index * 10_000;
    store.recordNativeRuntime(at, JSON.stringify({ identity: null, families: { rss_bytes: index } }));
    return at;
  };
  try {
    const ticks = 26 * 360 + 180;
    let last = start;
    for (let index = 0; index <= ticks; index += 1) last = record(index);
    // The first sample after opening, then one delete per hour of samples.
    assert.deepEqual(deletes, Array.from({ length: 27 }, (_, hours) => start + hours * hour));
    const rows = Number((db.prepare("SELECT COUNT(*) AS n FROM native_runtime_samples").get() as { n: number }).n);
    const oldest = Number((db.prepare("SELECT MIN(at_ms) AS at FROM native_runtime_samples").get() as { at: number }).at);
    assert.ok(last - oldest <= day + hour && rows <= 8640 + 360, `${rows} rows spanning ${last - oldest} ms`);
    // Rows past a day can linger for an hour; a window of a day or more still returns the newest 8640, oldest first.
    for (const window of [day, 7 * day, 30 * day]) {
      const points = store.nativeSeries("rss_bytes", Math.max(0, last - window), last);
      assert.equal(points.length, 8640);
      assert.equal(points.at(-1)!.atMs, last);
      assert.equal(points[0]!.atMs, last - 8639 * 10_000);
      assert.ok(points.every((point, index) => index === 0 || point.atMs > points[index - 1]!.atMs));
    }
    assert.deepEqual(store.nativeSeries("rss_bytes", last - 60_000, last).map(point => point.value), [ticks - 6, ticks - 5, ticks - 4, ticks - 3, ticks - 2, ticks - 1, ticks]);
  } finally {
    db.close();
  }
});

await test("runtime remains readable when a sample cannot be exported", async () => {
  const runtime = new NodeRuntime(() => { throw new Error("storage unavailable"); });
  const error = mock.method(console, "error", () => {});
  const server = createStatsServer({ metrics: async () => Response.json({}), installation: async () => new Response(null), assets: async () => new Response(null), transport: "tcp", runtime });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  try {
    runtime.sample();
    assert.equal(runtime.snapshot().exportFailures, 1);
    const origin = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
    const response = await fetch(`${origin}/api/v1/runtime`, { headers: { "tailscale-user-login": "owner@example.com" } });
    assert.equal(response.status, 200);
    assert.equal((await response.json() as { exportFailures: number }).exportFailures, 1);
  } finally {
    server.closeAllConnections();
    await new Promise<void>(resolve => server.close(() => resolve()));
    runtime.stop();
    error.mock.restore();
  }
});

await test("runtime counts active requests, streams and delivered response bytes", async () => {
  const runtime = new NodeRuntime(() => { throw new Error("unused"); });
  let finish: (() => void) | undefined;
  const server = createStatsServer({ metrics: async () => Response.json({}), installation: async () => new Response(null), transport: "tcp", runtime, assets: async () => new Response(new ReadableStream<Uint8Array>({
    start(controller) {
      controller.enqueue(new TextEncoder().encode("first"));
      finish = () => { finish = undefined; controller.enqueue(new TextEncoder().encode("last")); controller.close(); };
    }
  })) });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  try {
    const origin = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
    const response = await fetch(`${origin}/`, { headers: { "tailscale-user-login": "owner@example.com" } });
    const active = runtime.snapshot();
    assert.equal(active.activeRequests, 1);
    assert.equal(active.inflightStreams, 1);
    assert.equal(active.responseBytes, 5);
    finish!();
    assert.equal(await response.text(), "firstlast");
    await new Promise<void>(resolve => setImmediate(resolve));
    const complete = runtime.snapshot();
    assert.equal(complete.activeRequests, 0);
    assert.equal(complete.inflightStreams, 0);
    assert.equal(complete.responseBytes, 9);
  } finally {
    finish?.();
    server.closeAllConnections();
    await new Promise<void>(resolve => server.close(() => resolve()));
    runtime.stop();
  }
});
