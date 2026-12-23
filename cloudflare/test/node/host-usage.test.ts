import assert from "node:assert/strict";
import { test } from "node:test";
import type { HostUsage, UsageLevel } from "../../src/core/installation/host-usage-model.ts";
import { HostSeries, SAMPLE_STEP_MS, SAMPLES_PER_BUCKET, type HostLevels } from "../support/service-data.ts";
import { DAY_MS, ingestRequest, NOW_MS, openHarness, type Harness } from "./support.ts";

const BUCKET_MS = SAMPLES_PER_BUCKET * SAMPLE_STEP_MS;
const HOUR_MS = 3_600_000;
const QUIET: HostLevels = { cpuPercent: 10, memoryUsedPercent: 40, netBytesPerSec: 1_000_000, diskBytesPerSec: 500_000, cpuPressure: 1 };
const BUSY: HostLevels = { ...QUIET, cpuPercent: 90, memoryUsedPercent: 95, cpuPressure: 60 };

async function usage(harness: Harness, hostId: string, fromMs: number, toMs = NOW_MS): Promise<HostUsage> {
  const response = await harness.core.fetch(new Request(`https://installation/hosts/${hostId}/usage?fromMs=${fromMs}&toMs=${toMs}`));
  assert.equal(response.status, 200);
  return await response.json() as HostUsage;
}

function near(level: UsageLevel | null, mean: number, peak: number): void {
  assert.ok(level !== null && Math.abs(level.mean - mean) < 2 && Math.abs(level.peak - peak) < 2, `${JSON.stringify(level)} is not near ${mean}/${peak}`);
}

await test("host usage covers every stored rollup, keeps a short peak, and names what no sample carried", async () => {
  const harness = openHarness();
  try {
    const startMs = NOW_MS - NOW_MS % HOUR_MS - 2 * HOUR_MS;
    harness.setNow(startMs);
    const created = await harness.core.createHost("box");
    assert.ok(created.ok);
    const { hostId, token } = created.value;
    const series = new HostSeries(hostId);
    for (let index = 0; index < 12; index += 1) {
      const bucketMs = startMs + index * BUCKET_MS;
      harness.setNow(bucketMs + BUCKET_MS);
      assert.equal((await harness.core.fetch(ingestRequest(token, series.bucketFrame(bucketMs, index === 5 ? BUSY : QUIET)))).status, 200);
    }
    harness.setNow(NOW_MS);

    const day = await usage(harness, hostId, NOW_MS - DAY_MS);
    assert.deepEqual([day.bucketMs, day.expectedMs], [60_000, day.toMs - startMs], "a host is expected only since its registration");
    assert.ok(day.coveredMs > 0.95 * HOUR_MS && day.coveredMs <= HOUR_MS, `covered ${day.coveredMs}`);
    near(day.cpuUsedPct, 10 + 80 / 12, 90);
    near(day.memoryUsedPct, 40 + 55 / 12, 95);
    assert.ok(day.network !== null && Math.abs(day.network.bytesPerSec.mean - 1_000_000) < 20_000);
    assert.equal(day.memoryWaitingPct, null);
    assert.ok(day.unavailable.includes("memoryWaitingPct") && day.unavailable.includes("ioWaitingPct"));

    const week = await usage(harness, hostId, NOW_MS - 7 * DAY_MS);
    assert.equal(week.bucketMs, HOUR_MS);
    near(week.cpuUsedPct, 10 + 80 / 12, week.cpuUsedPct!.peak);

    const quiet = await usage(harness, hostId, NOW_MS - 30 * 60_000);
    assert.deepEqual([quiet.buckets, quiet.coveredMs, quiet.cpuUsedPct, quiet.disk, quiet.filesystem, quiet.network], [0, 0, null, null, null, null], "no sample is null, never zero");

    const retiredAtMs = NOW_MS;
    const retired = await harness.core.fetch(new Request(`https://installation/admin/hosts/${hostId}/retire`, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ reason: "destroyed" }) }));
    assert.equal(retired.status, 200);
    harness.setNow(NOW_MS + HOUR_MS);
    const after = await usage(harness, hostId, startMs, NOW_MS + HOUR_MS);
    assert.equal(after.expectedMs, retiredAtMs - startMs, "a retired host is not expected after its retirement");
    near(after.cpuUsedPct, 10 + 80 / 12, 90);
  } finally { harness.close(); }
});

await test("host usage refuses an unknown host and a window it cannot read", async () => {
  const harness = openHarness();
  try {
    const created = await harness.core.createHost("box");
    assert.ok(created.ok);
    const status = async (path: string) => (await harness.core.fetch(new Request(`https://installation/hosts/${path}`))).status;
    assert.equal(await status(`h_${"0".repeat(32)}/usage?fromMs=${NOW_MS - HOUR_MS}&toMs=${NOW_MS}`), 404);
    for (const search of ["", `fromMs=${NOW_MS}&toMs=${NOW_MS - HOUR_MS}`, `fromMs=-1&toMs=${NOW_MS}`, `fromMs=1&toMs=${NOW_MS}&range=1h`, `fromMs=1&fromMs=2&toMs=${NOW_MS}`]) assert.equal(await status(`${created.value.hostId}/usage?${search}`), 400, search);
  } finally { harness.close(); }
});
