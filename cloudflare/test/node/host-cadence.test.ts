import assert from "node:assert/strict";
import { readFileSync, rmSync } from "node:fs";
import { join, resolve } from "node:path";
import { test } from "node:test";
import { tokenHash } from "../../src/auth.ts";
import { COLLECTION_FAMILIES, COLLECTION_PROFILES, parseCollection } from "../../src/collection.ts";
import type { HostSummary } from "../../src/core/installation/installation.ts";
import type { HostServiceResources } from "../../src/core/installation/service-resources-model.ts";
import { openNodeInstallation } from "../../src/node/installation.ts";
import { readHistory } from "../support/history.ts";
import { frame, HOUR_MS, MINUTE_MS, sampleTimes, type SampleTime } from "./cadence.ts";
import { ingestRequest, NOW_MS, openHarness, ROOT, scratchDirectory, type Harness } from "./support.ts";

const BOOT = "3f2a9c1e-8b7d-4c6a-9e5f-1a2b3c4d5e6f";
const START = Math.floor(NOW_MS / HOUR_MS) * HOUR_MS;

interface Host { readonly hostId: string; readonly token: string }

async function admin(harness: Harness, method: string, path: string, body: unknown): Promise<{ status: number; body: Record<string, unknown> }> {
  const response = await harness.core.fetch(new Request(`https://installation/admin${path}`, { method, headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) }));
  return { status: response.status, body: await response.json() as Record<string, unknown> };
}

async function register(harness: Harness, name: string, collection?: unknown): Promise<Host> {
  const created = await admin(harness, "POST", "/hosts", { name, ...(collection === undefined ? {} : { collection }) });
  assert.equal(created.status, 201, JSON.stringify(created.body));
  return created.body as unknown as Host;
}

async function upload(harness: Harness, host: Host, receivedAtMs: number, times: readonly SampleTime[]): Promise<number> {
  harness.setNow(receivedAtMs);
  return (await harness.core.fetch(ingestRequest(host.token, frame(host.hostId, BOOT, times)))).status;
}

async function hostAt(harness: Harness, host: Host, atMs: number): Promise<HostSummary> {
  harness.setNow(atMs);
  return (await harness.core.listHosts()).find(entry => entry.hostId === host.hostId)!;
}

interface Summary { stepMs: number; points: { atMs: number; coverageMs: number; partial: boolean }[] }

async function summary(harness: Harness, host: Host, window: string): Promise<Summary> {
  const response = await harness.core.fetch(new Request(`https://installation/hosts/${host.hostId}/history?${window}`));
  assert.equal(response.status, 200);
  return readHistory(new Uint8Array(await response.arrayBuffer())) as unknown as Summary;
}

const offsets = (read: Summary): number[] => read.points.map(point => (point.atMs - START) / 1000);

await test("the profiles and bounds match the fixture the agent's configuration is tested against", () => {
  const fixture = JSON.parse(readFileSync(resolve(ROOT, "../fixtures/collection/settings.json"), "utf8")) as { profiles: Record<string, unknown>; agent: { settings: Record<string, unknown>; accepted: boolean }[] };
  assert.deepEqual(Object.fromEntries(Object.entries(COLLECTION_PROFILES).map(([name, { families, ...settings }]) => { assert.deepEqual(families, COLLECTION_FAMILIES); return [name, settings]; })), fixture.profiles);
  for (const { settings, accepted } of fixture.agent) assert.equal(parseCollection({ profile: "persistent", ...settings, ...(typeof settings["sampleIntervalMs"] === "number" && settings["uploadIntervalMs"] === undefined ? { uploadIntervalMs: HOUR_MS, maxQueueSamples: 256 } : {}) }).ok, accepted, JSON.stringify(settings));
});

await test("a profile resolves with bounded overrides, and one that could upload nothing is refused", () => {
  const economical = parseCollection({ profile: "economical", uploadIntervalMs: 600_000, families: ["disks", "cpu"] });
  assert.deepEqual(economical, { ok: true, collection: { profile: "economical", sampleIntervalMs: 60_000, uploadIntervalMs: 600_000, requestTimeoutMs: 10_000, maxQueueSamples: 120, families: ["cpu", "disks"] } });
  for (const [settings, message] of [
    [null, /must be an object/u], [[], /must be an object/u], [{}, /profile must be one of/u], [{ profile: "toString" }, /profile must be one of/u],
    [{ profile: "persistent", retention: 1 }, /does not take "retention"/u],
    [{ profile: "persistent", sampleIntervalMs: 30_000 }, /at least 5000 ms more/u],
    [{ profile: "economical", maxQueueSamples: 4 }, /hold the samples of one upload interval/u]
  ] as const) {
    const parsed = parseCollection(settings);
    assert.ok(!parsed.ok, JSON.stringify(settings));
    assert.match(parsed.message, message);
  }
});

await test("hosts on 15/30 s and 60/300 s are judged side by side by their own upload interval, and a host without a profile as before", async () => {
  const harness = openHarness();
  try {
    const plain = await register(harness, "plain");
    const persistent = await register(harness, "persistent", { profile: "persistent" });
    const economical = await register(harness, "economical", { profile: "economical" });
    for (const host of [plain, persistent]) assert.equal(await upload(harness, host, START, sampleTimes(START, 15_000, 2)), 200);
    assert.equal(await upload(harness, economical, START, sampleTimes(START, 60_000, 5)), 200);

    const states = async (ageMs: number) => [(await hostAt(harness, plain, START + ageMs)).online, (await hostAt(harness, persistent, START + ageMs)).freshness?.state, (await hostAt(harness, economical, START + ageMs)).freshness?.state];
    assert.deepEqual(await states(0), [true, "reporting", "reporting"]);
    assert.deepEqual(await states(45_000), [true, "reporting", "reporting"]);
    assert.deepEqual(await states(45_001), [false, "stale", "reporting"]);
    assert.deepEqual(await states(105_001), [false, "offline", "reporting"]);
    assert.deepEqual(await states(450_000), [false, "offline", "reporting"]);
    assert.deepEqual(await states(450_001), [false, "offline", "stale"]);
    assert.deepEqual(await states(1_050_001), [false, "offline", "offline"]);

    assert.deepEqual(Object.keys(await hostAt(harness, plain, START)), ["hostId", "name", "createdAtMs", "revoked", "lastReceivedAtMs", "online"]);
    const read = await hostAt(harness, economical, START + 450_001);
    assert.equal(read.online, false);
    assert.deepEqual({ ...read.freshness, reason: undefined }, { state: "stale", reason: undefined, staleAfterMs: 450_000, offlineAfterMs: 1_050_000 });
    assert.equal(read.observedSampleIntervalMs, 60_000);
    assert.equal((await harness.core.latest(economical.hostId))?.staleAfterMs, 450_000);
    assert.ok(!Object.hasOwn((await harness.core.latest(plain.hostId))!, "staleAfterMs"));
  } finally { harness.close(); }
});

await test("a slower host's history has its own step and coverage, and a missed sample stays a gap at every resolution", async () => {
  const harness = openHarness();
  try {
    const plain = await register(harness, "plain");
    const economical = await register(harness, "economical", { profile: "economical" });
    const times = sampleTimes(START + 20 * MINUTE_MS, MINUTE_MS, 21).filter((_, index) => index < 8 || index > 10);
    for (const host of [plain, economical]) {
      for (let index = 0; index < times.length; index += 16) assert.equal(await upload(harness, host, START + 20 * MINUTE_MS + index, times.slice(index, index + 16)), 200);
    }
    harness.setNow(START + 21 * MINUTE_MS);
    const window = `from=${START}&to=${START + 21 * MINUTE_MS}`;
    const raw = await summary(harness, economical, window);
    assert.equal(raw.stepMs, 60_000);
    assert.deepEqual(offsets(raw), times.map(time => (time.atMs - START) / 1000));
    assert.equal(Math.max(...raw.points.map(point => point.coverageMs)), 60_000);
    const unregistered = await summary(harness, plain, window);
    assert.equal(unregistered.stepMs, 15_000);
    assert.equal(Math.max(...unregistered.points.map(point => point.coverageMs)), 4 * MINUTE_MS);

    const day = await summary(harness, economical, "range=24h");
    assert.equal(day.stepMs, 60_000);
    assert.deepEqual(offsets(day), offsets(raw));
    assert.deepEqual(day.points.slice(1).map(point => [point.coverageMs, point.partial]), times.slice(1).map(() => [60_000, false]));

    const month = await summary(harness, economical, "range=30d");
    assert.deepEqual(month.points.map(point => [point.coverageMs, point.partial]), [[17 * MINUTE_MS, true]]);

    const resources = await (await harness.core.fetch(new Request(`https://installation/hosts/${economical.hostId}/services?fromMs=${START}&toMs=${START + 12 * MINUTE_MS}`))).json() as HostServiceResources;
    assert.deepEqual(resources.services[0]!.points.map(point => point.cpuCores === null), [true, false, false, false, false, false, false, false, true, true, true, false]);
  } finally { harness.close(); }
});

await test("a host slower than a minute gets a whole-minute step, and its hours are complete", async () => {
  const harness = openHarness();
  try {
    const host = await register(harness, "hourly", { profile: "economical", sampleIntervalMs: 150_000, uploadIntervalMs: 600_000 });
    const times = sampleTimes(START + HOUR_MS, 150_000, 25);
    for (let index = 0; index < times.length; index += 16) assert.equal(await upload(harness, host, START + HOUR_MS + index, times.slice(index, index + 16)), 200);
    assert.equal((await summary(harness, host, `from=${START}&to=${START + HOUR_MS}`)).stepMs, 150_000);
    const day = await summary(harness, host, "range=24h");
    assert.equal(day.stepMs, 180_000);
    assert.ok(day.points.slice(1).every(point => !point.partial));
    const [hour] = (await summary(harness, host, "range=30d")).points;
    assert.deepEqual([hour!.coverageMs, hour!.partial], [23 * 150_000, false]);
    const resources = await (await harness.core.fetch(new Request(`https://installation/hosts/${host.hostId}/services?fromMs=${START}&toMs=${START + HOUR_MS}`))).json() as HostServiceResources;
    assert.equal(resources.stepMs, 180_000);
  } finally { harness.close(); }
});

await test("a delayed upload and a queue drained after an outage restore the host without inventing samples", async () => {
  const harness = openHarness();
  try {
    const host = await register(harness, "economical", { profile: "economical" });
    const times = sampleTimes(START + 40 * MINUTE_MS, MINUTE_MS, 41);
    assert.equal(await upload(harness, host, START + 5 * MINUTE_MS, times.slice(0, 6)), 200);
    const delayedMs = START + 5 * MINUTE_MS + 440_000;
    assert.equal((await hostAt(harness, host, delayedMs)).freshness?.state, "reporting");
    assert.equal(await upload(harness, host, delayedMs, times.slice(6, 12)), 200);

    assert.equal((await hostAt(harness, host, START + 38 * MINUTE_MS)).freshness?.state, "offline");
    assert.equal(await upload(harness, host, START + 40 * MINUTE_MS, times.slice(12, 28)), 200);
    assert.equal(await upload(harness, host, START + 40 * MINUTE_MS + 1000, times.slice(30, 41)), 200);
    assert.equal((await hostAt(harness, host, START + 40 * MINUTE_MS + 1000)).freshness?.state, "reporting");
    const read = await summary(harness, host, `from=${START}&to=${START + 41 * MINUTE_MS}`);
    assert.deepEqual(offsets(read), [...times.slice(0, 28), ...times.slice(30)].map(time => (time.atMs - START) / 1000));
  } finally { harness.close(); }
});

await test("a sender's clock an hour wrong changes no freshness state except by having its samples refused", async () => {
  const harness = openHarness();
  try {
    const behind = await register(harness, "behind", { profile: "persistent" });
    assert.equal(await upload(harness, behind, START, sampleTimes(START - HOUR_MS, 15_000, 2)), 200);
    assert.equal((await hostAt(harness, behind, START + 45_000)).freshness?.state, "reporting");
    assert.equal((await hostAt(harness, behind, START + 45_001)).freshness?.state, "stale");

    const ahead = await register(harness, "ahead", { profile: "persistent" });
    assert.equal(await upload(harness, ahead, START, sampleTimes(START + HOUR_MS, 15_000, 2)), 400);
    const refused = await hostAt(harness, ahead, START + 1000);
    assert.equal(refused.freshness?.state, "unknown");
    assert.match(refused.freshness.reason, /refused.*clock/u);
    assert.equal(refused.lastReceivedAtMs, null);
    assert.equal((await hostAt(harness, ahead, START + 45_001)).freshness?.state, "awaiting-first-observation");
    assert.equal(await upload(harness, ahead, START + MINUTE_MS, sampleTimes(START + MINUTE_MS, 15_000, 2, 2_000_000)), 200);
    assert.equal((await hostAt(harness, ahead, START + MINUTE_MS)).freshness?.state, "reporting");
    assert.equal((await hostAt(harness, ahead, START)).freshness?.state, "unknown");
  } finally { harness.close(); }
});

await test("a host that never reported is awaiting its first observation, and a revoked one is unknown", async () => {
  const harness = openHarness();
  try {
    const host = await register(harness, "never", { profile: "ephemeral" });
    const read = await hostAt(harness, host, NOW_MS + 30 * 24 * HOUR_MS);
    assert.deepEqual([read.online, read.freshness?.state, read.observedSampleIntervalMs, read.lastReceivedAtMs], [false, "awaiting-first-observation", null, null]);
    assert.equal(await harness.core.revokeHost(host.hostId), true);
    assert.equal((await hostAt(harness, host, NOW_MS)).freshness?.state, "unknown");
  } finally { harness.close(); }
});

await test("the registration decides when the agent runs at another pace, and the read shows the pace seen", async () => {
  const harness = openHarness();
  try {
    const slowAgent = await register(harness, "slow-agent", { profile: "persistent" });
    assert.equal(await upload(harness, slowAgent, START, sampleTimes(START, MINUTE_MS, 5)), 200);
    const slow = await hostAt(harness, slowAgent, START + 120_000);
    assert.deepEqual([slow.freshness?.state, slow.observedSampleIntervalMs, slow.collection?.sampleIntervalMs], ["offline", 60_000, 15_000]);
    harness.setNow(START);
    assert.ok((await summary(harness, slowAgent, "range=24h")).points.every(point => point.partial && point.coverageMs <= 15_000));

    const fastAgent = await register(harness, "fast-agent", { profile: "economical" });
    assert.equal(await upload(harness, fastAgent, START, sampleTimes(START, 15_000, 8)), 200);
    assert.equal((await hostAt(harness, fastAgent, START + 120_000)).observedSampleIntervalMs, 15_000);
    assert.equal(harness.db.prepare("SELECT count(*) AS total FROM samples WHERE host_id = ?").get(fastAgent.hostId)!["total"], 8);
  } finally { harness.close(); }
});

await test("only the admin route changes a registration, a bad one writes nothing, and null restores the unprofiled reads", async () => {
  const harness = openHarness();
  try {
    const host = await register(harness, "changing");
    assert.equal(await upload(harness, host, START, sampleTimes(START, MINUTE_MS, 5)), 200);
    const before = await hostAt(harness, host, START);
    const window = `from=${START - 10 * MINUTE_MS}&to=${START}`;
    assert.equal((await summary(harness, host, window)).stepMs, 15_000);

    for (const body of [{}, { collection: { profile: "fast" } }, { collection: { profile: "persistent" }, name: "x" }, "x", null]) assert.equal((await admin(harness, "PATCH", `/hosts/${host.hostId}`, body)).status, 400, JSON.stringify(body));
    assert.equal((await admin(harness, "POST", "/hosts", { name: "bad", collection: { profile: "persistent", sampleIntervalMs: 1 } })).status, 400);
    assert.deepEqual(await harness.core.listHosts(), [before]);
    assert.equal((await admin(harness, "PATCH", `/hosts/h_${"0".repeat(32)}`, { collection: null })).status, 404);

    const changed = await admin(harness, "PATCH", `/hosts/${host.hostId}`, { collection: { profile: "economical" } });
    assert.deepEqual([changed.status, (changed.body["collection"] as { profile: string }).profile], [200, "economical"]);
    assert.equal((await summary(harness, host, window)).stepMs, 60_000);
    assert.equal((await admin(harness, "PATCH", `/hosts/${host.hostId}`, { collection: null })).status, 200);
    assert.deepEqual(await hostAt(harness, host, START), before);
    assert.equal((await summary(harness, host, window)).stepMs, 15_000);
  } finally { harness.close(); }
});

await test("a receiver restart keeps the registration and judges by the last receipt", async () => {
  const directory = scratchDirectory("host-cadence");
  const path = join(directory, "stats.sqlite");
  let nowMs = START;
  const open = () => openNodeInstallation({ path, projects: "[]", clock: { now: () => nowMs } });
  try {
    let node = open();
    const created = await node.core.createHost("box", { profile: "economical" });
    assert.ok(created.ok);
    const { hostId, token } = created.value;
    const send = async (times: readonly SampleTime[]) => (await node.core.fetch(ingestRequest(token, frame(hostId, BOOT, times)))).status;
    const state = async () => (await node.core.listHosts())[0]?.freshness?.state;
    const times = sampleTimes(START + 20 * MINUTE_MS, MINUTE_MS, 25);
    assert.equal(await send(times.slice(0, 5)), 200);
    node.close();
    nowMs = START + 5 * MINUTE_MS;
    node = open();
    assert.equal(await state(), "reporting");
    node.close();
    nowMs = START + 20 * MINUTE_MS;
    node = open();
    assert.equal(await state(), "offline");
    assert.equal(await send(times.slice(5, 21)), 200);
    assert.equal(await state(), "reporting");
    node.close();
  } finally { rmSync(directory, { recursive: true, force: true }); }
});

await test("purging a profiled host removes it, and a token rotation keeps its registration", async () => {
  const harness = openHarness();
  try {
    const host = await register(harness, "gone", { profile: "ephemeral" });
    const rotated = await harness.core.rotateHost(host.hostId);
    assert.ok(rotated.ok);
    assert.equal(harness.db.prepare("SELECT token_hash FROM hosts").get()!["token_hash"], await tokenHash(rotated.value.token));
    assert.equal((await hostAt(harness, host, START)).collection?.profile, "ephemeral");
    assert.ok((await harness.core.purgeHost(host.hostId)).ok);
    assert.deepEqual(await harness.core.listHosts(), []);
  } finally { harness.close(); }
});
