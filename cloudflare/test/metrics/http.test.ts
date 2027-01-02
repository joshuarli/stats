import assert from "node:assert/strict";
import { test } from "node:test";
import { handleStatsRequest, type StatsTarget } from "../../src/core/http.ts";
import { handleMetricRequest } from "../../src/metrics/http.ts";
import { MetricStore } from "../../src/metrics/store.ts";

void test("native metric reads require an identity and a known family", async () => {
  const store = new MetricStore();
  const target: StatsTarget = {
    health: () => Promise.resolve(new Response(null, { status: 404 })),
    authorize: request => Promise.resolve(request.headers.get("x-reader") === "yes" ? { ok: true } : { ok: false, status: 401, message: "denied" }),
    authorizeIngest: () => Promise.resolve(false),
    serviceExists: () => Promise.resolve(false),
    metrics: async request => handleMetricRequest(request, store),
    installation: () => Promise.resolve(new Response(null, { status: 404 })),
    assets: () => Promise.resolve(new Response(null, { status: 404 })),
    observe: () => Promise.resolve(new Response(null, { status: 404 }))
  };
  const read = (family: string, headers: Record<string, string> = { "x-reader": "yes" }) => handleStatsRequest(new Request(`https://stats/api/observe/stats-infra/metrics/native?family=${family}&from=1&to=2`, { headers }), target);
  try {
    assert.equal((await read("rss_bytes", {})).status, 401);
    assert.equal((await read("unknown")).status, 400);
    const response = await read("rss_bytes");
    assert.equal(response.status, 200);
    assert.deepEqual(await response.json(), { family: "rss_bytes", fromMs: 1, toMs: 2, identities: [], points: [] });
  } finally {
    store.close();
  }
});
