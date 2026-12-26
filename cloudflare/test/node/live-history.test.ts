import assert from "node:assert/strict";
import { test } from "node:test";
import { brotliCompressSync, constants } from "node:zlib";
import { getFleetHistories, getHostHistories, openHistoryFrame, resetHistoryCaches } from "../../src/client/api.ts";
import { decodeFleetHistories, decodeHostHistories } from "../../src/client/history.ts";
import { frame, sampleTimes } from "./cadence.ts";
import { historyRequest, ingestRequest, NOW_MS, openHarness } from "./support.ts";

const boot = "3f2a9c1e-8b7d-4c6a-9e5f-1a2b3c4d5e6f";

await test("a live Fleet minute keeps the exact moving window without resending the overlap", async () => {
  const harness = openHarness();
  const original = globalThis.fetch;
  try {
    const result = await harness.core.createHost("live");
    assert.ok(result.ok);
    const { hostId, token } = result.value;
    const samples = sampleTimes(NOW_MS + 60_000, 30_000, 123);
    async function upload(start: number, end: number) {
      harness.setNow(samples[end - 1]!.atMs);
      const response = await harness.core.fetch(ingestRequest(token, frame(hostId, boot, samples.slice(start, end))));
      assert.equal(response.status, 200);
    }
    for (let i = 0; i < 121; i += 8) await upload(i, Math.min(121, i + 8));
    const size = (bytes: Uint8Array) => bytes.length === 0 ? 0 :
      brotliCompressSync(bytes, { params: { [constants.BROTLI_PARAM_QUALITY]: 5 } }).length;
    let baseline = 0, transferred = 0;
    let tick = 0;
    let expected: ArrayBuffer;
    globalThis.fetch = async (input, init) => {
      const query = new URL(input instanceof Request ? input.url : input, "https://installation").search.slice(1);
      const response = await harness.core.fetch(historyRequest(hostId, query, Object.fromEntries(new Headers(init?.headers))));
      expected = await (await harness.core.fetch(historyRequest(hostId, query))).arrayBuffer();
      const fleet = !query.includes("volume");
      if (tick > 0 && fleet && tick <= 4) {
        const bytes = new Uint8Array(await response.clone().arrayBuffer());
        assert.equal(response.status, tick % 2 === 1 ? 204 : 200);
        if (tick % 2 === 1) assert.equal(bytes.length, 0);
        baseline += size(new Uint8Array(expected));
        transferred += size(bytes);
      }
      return response;
    };
    const signal = new AbortController().signal;
    for (; tick <= 4; tick++) {
      harness.setNow(NOW_MS + tick * 15_000);
      if (tick === 2) await upload(121, 122);
      if (tick === 4) await upload(122, 123);
      const fleet = await getFleetHistories(hostId, { range: "1h" }, signal);
      assert.deepEqual(fleet, openHistoryFrame(expected!, decodeFleetHistories).value);
    }

    for (; tick <= 7; tick++) {
      harness.setNow(NOW_MS + tick * 15_000);
      const host = await getHostHistories(hostId, { range: "1h" }, signal);
      assert.deepEqual(host, openHistoryFrame(expected!, decodeHostHistories).value);
    }
    const late = { atMs: NOW_MS + 15_000, monoMs: samples[120]!.monoMs + 15_000 };
    const repaired = await harness.core.fetch(ingestRequest(token, frame(hostId, boot, [late])));
    assert.equal(repaired.status, 200);
    const corrected = await getHostHistories(hostId, { range: "1h" }, signal);
    assert.ok(corrected.summary.table.times.includes(late.atMs));
    assert.deepEqual(corrected, openHistoryFrame(expected!, decodeHostHistories).value);
    harness.setNow(NOW_MS + 4_000_000);
    const empty = await getHostHistories(hostId, { range: "1h" }, signal);
    assert.equal(empty.summary.table.rows, 0);
    assert.deepEqual(empty, openHistoryFrame(expected!, decodeHostHistories).value);
    const raw = "range=1h&kinds=summary,disks";
    const read = (query: string, etag = "") => harness.core.fetch(historyRequest(hostId, query,
      { "Stats-Refresh": "1", "If-None-Match": etag }));
    const first = await read(raw);
    harness.setNow(NOW_MS + 30_000);
    const backwards = await read(raw, first.headers.get("etag")!);
    assert.equal(backwards.status, 200);
    assert.ok(backwards.headers.has("etag"));
    const rollup = raw.replace("1h", "24h");
    const coarse = await read(rollup);
    await read(raw + ",nets");
    harness.setNow(NOW_MS + 45_000);
    for (const response of [await read(raw, backwards.headers.get("etag")!), await read(rollup, coarse.headers.get("etag")!)]) {
      assert.equal(response.status, 200);
      assert.ok(response.headers.has("etag"));
      assert.equal(response.headers.has("Stats-Validator"), false);
    }
    assert.ok(transferred * 2 <= baseline, `${transferred} transferred vs ${baseline} full`);
  } finally {
    globalThis.fetch = original;
    resetHistoryCaches();
    harness.close();
  }
});
