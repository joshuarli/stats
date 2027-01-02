import assert from "node:assert/strict";
import { test } from "node:test";
import type { ObjectManifest, Page } from "../../src/core/export/snapshot.ts";
import { INGEST_MEDIA_TYPE } from "../../src/ingest/http.ts";
import { frame, HOUR_MS, sampleTimes } from "./cadence.ts";
import { historyRequest, ingestRequest, NOW_MS, openHarness, type Harness } from "./support.ts";

const HOST = `h_${"4".repeat(32)}`;
const TOKEN = `nft_${"M".repeat(43)}`;
const BOOT = "3f2a9c1e-8b7d-4c6a-9e5f-1a2b3c4d5e6f";
const healthy = (): Promise<Response> => Promise.resolve(Response.json({ status: "ok", checks: {} }));

async function call<T>(harness: Harness, path: string, body?: unknown): Promise<T> {
  const response = await harness.core.fetch(new Request(`https://installation/admin/${path}`, body === undefined ? {} : { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) }));
  assert.equal(response.status, 200, `${path}: ${response.status === 200 ? "" : await response.clone().text()}`);
  return await response.json() as T;
}

async function measured(): Promise<Harness> {
  const harness = openHarness("[]", { probesServices: true });
  await harness.adoptHost(HOST, TOKEN, "web");
  harness.db.prepare("INSERT INTO services (name, host_ids, token_hash, created_at_ms, health_url) VALUES ('web', ?, 'verifier', ?, 'https://web.example/health')").run(JSON.stringify([HOST]), NOW_MS);
  const uploaded = await harness.core.fetch(ingestRequest(TOKEN, frame(HOST, BOOT, sampleTimes(NOW_MS, 15_000, 8))));
  assert.equal(uploaded.status, 200);
  await harness.core.collectServiceProbes(healthy);
  return harness;
}

await test("nothing changes an installation while its writes are paused", async () => {
  const harness = await measured();
  try {
    await call(harness, "maintenance", { fenced: true });
    const before = await call<ObjectManifest>(harness, "export/manifest");
    harness.setNow(NOW_MS + 5 * 60_000);
    await harness.core.collectServiceProbes(healthy);
    assert.equal((await harness.core.fetch(historyRequest(HOST, "range=30d&kind=summary"))).status, 200);
    assert.equal((await harness.core.fetch(new Request(`https://installation/hosts/${HOST}/usage?fromMs=${NOW_MS - 72 * HOUR_MS}&toMs=${NOW_MS}`))).status, 200);
    await harness.core.alarm();
    assert.deepEqual((await call<ObjectManifest>(harness, "export/manifest")).tables, before.tables);
    assert.equal(harness.db.prepare("SELECT count(*) AS n FROM rollups WHERE resolution = '1h'").get()!["n"], 1, "the hour is stored before the pause, so a paused read shows it");

    await call(harness, "maintenance", { fenced: false });
    await harness.core.collectServiceProbes(healthy);
    assert.equal(harness.db.prepare("SELECT completed_at_ms AS at FROM service_probe_round").get()!["at"], NOW_MS + 5 * 60_000);
  } finally {
    harness.close();
  }
});

await test("a batch still arriving when writes are paused is refused for a retry", async () => {
  const harness = await measured();
  try {
    const body = frame(HOST, BOOT, sampleTimes(NOW_MS + 60_000, 15_000, 4, 2_000_000));
    let finish = (): void => {};
    const stream = new ReadableStream<Uint8Array>({ start(controller) { controller.enqueue(body.slice(0, 40)); finish = () => { controller.enqueue(body.slice(40)); controller.close(); }; } });
    const upload = harness.core.fetch(new Request("https://installation/ingest", { method: "POST", headers: { Authorization: `Bearer ${TOKEN}`, "Content-Type": INGEST_MEDIA_TYPE }, body: stream, duplex: "half" } as RequestInit));
    await call(harness, "maintenance", { fenced: true });
    finish();
    assert.equal((await upload).status, 503);
    assert.equal(harness.db.prepare("SELECT count(*) AS n FROM samples").get()!["n"], 8);
  } finally {
    harness.close();
  }
});

await test("a backup restores into a server that has already probed, and probes wait for the restore to end", async () => {
  const source = await measured();
  const target = openHarness("[]", { probesServices: true });
  try {
    await target.core.collectServiceProbes(healthy);
    await call(source, "maintenance", { fenced: true });
    const manifest = await call<ObjectManifest>(source, "export/manifest");
    await call(target, "import/begin", manifest);
    for (const table of manifest.tables) {
      await target.core.collectServiceProbes(healthy);
      const page = await call<Page>(source, `export/rows?table=${table.name}`);
      if (page.rows.length > 0) await call(target, "import/rows", { table: table.name, offset: 0, rows: page.rows });
    }
    await call(target, "import/finish", {});
    await call(target, "maintenance", { fenced: true });
    assert.deepEqual((await call<ObjectManifest>(target, "export/manifest")).tables, manifest.tables);
  } finally {
    source.close();
    target.close();
  }
});
