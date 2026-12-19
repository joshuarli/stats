import assert from "node:assert/strict";
import { test } from "node:test";
import { nativeSeriesCommand, type NativeSeriesPayload } from "../../src/cli/commands/native-series.ts";
import { createHttpClient, HISTORY_BODY_LIMIT, JSON_BODY_LIMIT } from "../../src/cli/http.ts";
import { handleStatsRequest, type StatsTarget } from "../../src/core/http.ts";
import { handleMetricRequest } from "../../src/metrics/http.ts";
import { MetricStore } from "../../src/metrics/store.ts";

const DAY_MS = 86_400_000;
const TICK_MS = 10_000;
const SAMPLES = DAY_MS / TICK_MS;
const NOW = 1_766_180_000_000;

const identity = (release: string, processStartMs: number) => ({
  release, sourceCommit: "9bde23d832d5a2ee18ff63a3a1b85267b7403595", node: "v26.14.0",
  schemas: { installation: 12, applicationEvents: 1, metrics: "stats-infra-metrics/2", metricsCatalog: 1, observations: null }, processStartMs
});

interface Wire { readonly bytes: number; readonly body: Record<string, unknown> }

/** Seeds a store with one 24 h window of samples, then reads it through the real route and the real CLI command. */
async function readThroughCli(family: string, families: (index: number) => Record<string, unknown>, identityAt: (index: number) => unknown) {
  const store = new MetricStore();
  const target: StatsTarget = {
    observeExports: false,
    capabilities: { projectSource: "services", analyticsCollection: false, cloudflareDeployments: false, tailEvents: false, applicationEvents: true, infraMetrics: true },
    authorize: () => Promise.resolve({ ok: true }),
    authorizeIngest: () => Promise.resolve(false),
    serviceExists: () => Promise.resolve(false),
    metricsAvailable: true,
    metrics: request => handleMetricRequest(request, store),
    installation: () => Promise.resolve(new Response(null, { status: 404 })),
    assets: () => Promise.resolve(new Response(null, { status: 404 })),
    observe: null
  };
  const wire: Wire[] = [];
  try {
    const first = NOW - (SAMPLES - 1) * TICK_MS;
    for (let index = 0; index < SAMPLES; index += 1) store.recordNativeRuntime(first + index * TICK_MS, JSON.stringify({ identity: identityAt(index), families: families(index) }));
    const signal = new AbortController().signal;
    const http = createHttpClient({
      origin: "https://stats", signal, backoffMs: 1,
      fetch: async (input, init) => {
        const response = await handleStatsRequest(new Request(input, { ...init, signal }), target);
        const text = await response.clone().text();
        wire.push({ bytes: new TextEncoder().encode(text).byteLength, body: JSON.parse(text) as Record<string, unknown> });
        return response;
      }
    });
    const options: Record<string, string> = { family, window: "24h" };
    const { result } = await nativeSeriesCommand.execute({ origin: "https://stats", target: "node", http, signal, now: () => NOW, option: name => options[name], flag: () => false });
    return { payload: result.payload as NativeSeriesPayload, wire: wire[0]!, first };
  } finally {
    store.close();
  }
}

await test("the native series route answers the window the CLI asked for, and the CLI decodes it", async () => {
  const { payload, wire, first } = await readThroughCli("rss_bytes", index => ({ rss_bytes: 100_000_000 + index }), () => identity("release-a", 1_766_000_000_000));
  assert.equal(wire.body["fromMs"], NOW - DAY_MS);
  assert.equal(wire.body["toMs"], NOW);
  assert.equal(payload.family, "rss_bytes");
  assert.equal(payload.fromMs, NOW - DAY_MS);
  assert.equal(payload.toMs, NOW);
  assert.equal(payload.points.length, SAMPLES);
  assert.deepEqual(payload.points[0], { atMs: first, identity: identity("release-a", 1_766_000_000_000), value: 100_000_000 });
  assert.equal(payload.points.at(-1)!.value, 100_000_000 + SAMPLES - 1);
});

await test("a 24 h window of 8,640 samples fits the CLI body limit because each identity travels once", async () => {
  const restart = SAMPLES / 2;
  const { payload, wire } = await readThroughCli("rss_bytes", index => ({ rss_bytes: 100_000_000 + index }), index => index < restart ? identity("release-a", 1_766_000_000_000) : identity("release-b", 1_766_090_000_000));
  assert.ok(wire.bytes < JSON_BODY_LIMIT / 2, `${wire.bytes} B on the wire`);
  assert.equal((wire.body["identities"] as unknown[]).length, 2);
  assert.equal(payload.points.length, SAMPLES);
  assert.deepEqual(payload.points[restart - 1]!.identity, identity("release-a", 1_766_000_000_000));
  assert.deepEqual(payload.points[restart]!.identity, identity("release-b", 1_766_090_000_000));
});

await test("a database-keyed family over seventeen databases reads in full within the history body limit", async () => {
  const databases = ["installation", "metrics:infra", ...Array.from({ length: 15 }, (_, index) => `observe:service-name-${index}`)];
  const { payload, wire } = await readThroughCli("sqlite_main_bytes", index => ({ sqlite_main_bytes: Object.fromEntries(databases.map(name => [name, 123_456_789 + index])) }), () => identity("release-a", 1_766_000_000_000));
  assert.ok(wire.bytes > JSON_BODY_LIMIT && wire.bytes < HISTORY_BODY_LIMIT, `${wire.bytes} B on the wire`);
  assert.equal(payload.points.length, SAMPLES);
  assert.deepEqual(Object.keys(payload.points[0]!.value as object), databases);
});

await test("a sample without an identity decodes as a null identity", async () => {
  const { payload } = await readThroughCli("rss_bytes", index => ({ rss_bytes: index }), () => null);
  assert.equal(payload.points.length, SAMPLES);
  assert.ok(payload.points.every(point => point.identity === null));
});
