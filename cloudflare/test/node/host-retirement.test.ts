import assert from "node:assert/strict";
import { test } from "node:test";
import { handleStatsRequest, type StatsTarget } from "../../src/core/http.ts";
import type { HostSummary } from "../../src/core/installation/installation.ts";
import type { Service } from "../../src/core/installation/services.ts";
import { decodeService } from "../../src/deployments/service-decode.ts";
import { INGEST_MEDIA_TYPE } from "../../src/ingest/http.ts";
import { readHistory } from "../support/history.ts";
import { frame, HOUR_MS, MINUTE_MS, sampleTimes } from "./cadence.ts";
import { DAY_MS, historyRequest, ingestRequest, NOW_MS, openHarness, type Harness } from "./support.ts";

const BOOT = "3f2a9c1e-8b7d-4c6a-9e5f-1a2b3c4d5e6f";
const ABSENT = `h_${"0".repeat(32)}`;
const START = Math.floor(NOW_MS / HOUR_MS) * HOUR_MS;

interface Registered { readonly hostId: string; readonly token: string }
interface Roster { readonly hosts: HostSummary[]; readonly retiredHosts?: number }
interface RetiredPage { readonly hosts: HostSummary[]; readonly next: string | null }

async function send<T>(harness: Harness, method: string, path: string, body?: unknown): Promise<{ status: number; body: T }> {
  const response = await harness.core.fetch(new Request(`https://installation${path}`, { method, ...(body === undefined ? {} : { headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) }) }));
  return { status: response.status, body: (response.status === 204 ? null : await response.json()) as T };
}

async function register(harness: Harness, name: string, collection?: object): Promise<Registered> {
  const { status, body } = await send<Registered>(harness, "POST", "/admin/hosts", { name, ...(collection === undefined ? {} : { collection }) });
  assert.equal(status, 201);
  return body;
}

async function upload(harness: Harness, host: Registered, atMs: number, count = 4): Promise<number> {
  harness.setNow(atMs);
  return (await harness.core.fetch(ingestRequest(host.token, frame(host.hostId, BOOT, sampleTimes(atMs, 15_000, count))))).status;
}

const retire = (harness: Harness, host: Registered, reason: string) => send<HostSummary>(harness, "POST", `/admin/hosts/${host.hostId}/retire`, { reason });
const roster = async (harness: Harness): Promise<Roster> => (await send<Roster>(harness, "GET", "/hosts")).body;
const rowCount = (harness: Harness, table: string): number => harness.db.prepare(`SELECT count(*) AS n FROM ${table}`).get()!["n"] as number;

async function points(harness: Harness, host: Registered, range: string): Promise<number> {
  const response = await harness.core.fetch(historyRequest(host.hostId, `range=${range}`));
  assert.equal(response.status, 200);
  return (readHistory(new Uint8Array(await response.arrayBuffer())) as unknown as { points: unknown[] }).points.length;
}

async function retiredHosts(harness: Harness, search = ""): Promise<HostSummary[]> {
  const found: HostSummary[] = [];
  for (let before = ""; ;) {
    const { status, body } = await send<RetiredPage>(harness, "GET", `/hosts/retired?limit=70${search}${before}`);
    assert.equal(status, 200);
    found.push(...body.hosts);
    if (body.next === null) return found;
    before = `&before=${body.next}`;
  }
}

/** Runs the retention pass until it has nothing left to delete. */
async function expireAt(harness: Harness, atMs: number): Promise<void> {
  harness.setNow(atMs);
  for (let left = -1; ;) {
    await harness.core.alarm();
    const rows = rowCount(harness, "samples") + rowCount(harness, "rollups");
    if (rows === left) return;
    left = rows;
  }
}

await test("retiring a host refuses its token, ends its expectations and leaves its history as it was", async () => {
  const harness = openHarness();
  try {
    const box = await register(harness, "box", { profile: "economical" });
    const kept = await register(harness, "kept");
    assert.equal(await upload(harness, box, START), 200);
    assert.equal(await upload(harness, kept, START), 200);
    assert.ok(!Object.hasOwn(await roster(harness), "retiredHosts"));
    const window = `from=${START - HOUR_MS}&to=${START}&kinds=summary,disks,nets&volume=1`;
    const read = async () => new Uint8Array(await (await harness.core.fetch(historyRequest(box.hostId, window))).arrayBuffer());
    const before = await read();

    harness.setNow(START + MINUTE_MS);
    const { status, body: retired } = await retire(harness, box, " job finished ");
    assert.equal(status, 200);
    assert.deepEqual([retired.retired, retired.revoked, retired.online, retired.freshness], [{ atMs: START + MINUTE_MS, reason: "job finished" }, true, false, undefined]);
    assert.equal(await upload(harness, box, START + 2 * MINUTE_MS), 401);
    assert.deepEqual(await read(), before);

    harness.setNow(START + 3 * HOUR_MS);
    const live = await roster(harness);
    assert.deepEqual([live.hosts.map(host => host.name), live.retiredHosts], [["kept"], 1]);
    assert.deepEqual((await send<HostSummary>(harness, "GET", `/hosts/${box.hostId}`)).body, retired);
    assert.deepEqual((await send<{ retired: unknown }>(harness, "GET", `/hosts/${box.hostId}/latest`)).body.retired, retired.retired);
    assert.equal((await send(harness, "GET", `/hosts/${ABSENT}`)).status, 404);
  } finally { harness.close(); }
});

await test("retirement is final and a repeat keeps the first time and reason", async () => {
  const harness = openHarness();
  try {
    const box = await register(harness, "box");
    for (const body of [undefined, {}, { reason: "" }, { reason: "  " }, { reason: "a\nb" }, { reason: "x".repeat(201) }, { reason: "gone", atMs: 1 }]) assert.equal((await send(harness, "POST", `/admin/hosts/${box.hostId}/retire`, body)).status, 400, JSON.stringify(body));
    assert.equal((await send(harness, "POST", `/admin/hosts/${ABSENT}/retire`, { reason: "gone" })).status, 404);
    const first = (await retire(harness, box, "destroyed")).body;
    harness.setNow(NOW_MS + HOUR_MS);
    assert.deepEqual((await retire(harness, box, "again")).body, first);

    assert.equal((await send(harness, "POST", `/admin/hosts/${box.hostId}/rotate`)).status, 409);
    assert.equal((await send(harness, "PATCH", `/admin/hosts/${box.hostId}`, { collection: null })).status, 409);
    assert.equal((await send(harness, "DELETE", `/admin/hosts/${box.hostId}`)).status, 204);
    assert.deepEqual((await send(harness, "GET", `/hosts/${box.hostId}`)).body, first);

    harness.db.exec("UPDATE hosts SET revoked_at_ms = NULL");
    assert.equal(await upload(harness, box, NOW_MS + 2 * HOUR_MS), 401, "a token an older release re-enabled stays refused");
    assert.equal((await send(harness, "DELETE", `/admin/hosts/${box.hostId}/purge`)).status, 204);
    assert.equal((await send(harness, "GET", `/hosts/${box.hostId}`)).status, 404);
  } finally { harness.close(); }
});

await test("only an authorized caller retires: a host's own token, a missed heartbeat and a revocation do not", async () => {
  const harness = openHarness();
  try {
    const box = await register(harness, "box", { profile: "ephemeral" });
    assert.equal(await upload(harness, box, START), 200);
    const target = {
      authorize: async (request: Request) => request.headers.get("x-test-identity") === "controller" ? { ok: true } : { ok: false, status: 401, message: "identity required" },
      installation: (request: Request) => harness.core.fetch(request)
    } as unknown as StatsTarget;
    const attempt = async (headers: Record<string, string>) => (await handleStatsRequest(new Request(`https://stats.example/api/v1/admin/hosts/${box.hostId}/retire`, { method: "POST", headers, body: '{"reason":"gone"}' }), target)).status;
    const json = { "Content-Type": "application/json" };
    assert.equal(await attempt({ ...json, Authorization: `Bearer ${box.token}` }), 401);
    assert.equal(await attempt({ "x-test-identity": "controller" }), 415);
    await expireAt(harness, START + 40 * DAY_MS);
    assert.equal((await roster(harness)).hosts[0]!.freshness!.state, "offline");
    await send(harness, "DELETE", `/admin/hosts/${box.hostId}`);
    assert.deepEqual((await roster(harness)).hosts.map(host => [host.revoked, host.retired]), [[true, undefined]]);
    assert.equal(await attempt({ ...json, "x-test-identity": "controller" }), 200);
    assert.deepEqual((await roster(harness)).hosts, []);
    const agent = await handleStatsRequest(new Request("https://stats.example/ingest/v2/batches", { method: "POST", headers: { Authorization: `Bearer ${box.token}`, "Content-Type": INGEST_MEDIA_TYPE }, body: frame(box.hostId, BOOT, sampleTimes(START, 15_000, 1)) }), target);
    assert.equal(agent.status, 401);
  } finally { harness.close(); }
});

await test("three hundred short lives, in sequence and together, stay separate and readable, and only their registrations outlive retention", async () => {
  const harness = openHarness();
  try {
    const permanent = await register(harness, "permanent");
    assert.equal(await upload(harness, permanent, START), 200);
    const lives: Registered[] = [];
    let now = START;
    for (let index = 0; index < 100; index += 1) {
      now += 2 * MINUTE_MS;
      harness.setNow(now);
      const worker = await register(harness, "worker", { profile: "ephemeral" });
      assert.equal(await upload(harness, worker, now + MINUTE_MS), 200);
      assert.equal((await retire(harness, worker, "sequence")).status, 200);
      assert.equal((await roster(harness)).hosts.length, 1);
      lives.push(worker);
    }
    now += HOUR_MS;
    harness.setNow(now);
    const together = await Promise.all(Array.from({ length: 200 }, (_, index) => register(harness, `batch-${index % 20}`, { profile: "ephemeral" })));
    for (const worker of together) assert.equal(await upload(harness, worker, now + MINUTE_MS), 200);
    assert.equal((await roster(harness)).hosts.filter(host => host.freshness?.state === "reporting").length, 200);
    await Promise.all(together.map(worker => retire(harness, worker, "batch")));
    lives.push(...together);

    const listed = await retiredHosts(harness);
    assert.deepEqual(listed.map(host => host.hostId).sort(), lives.map(host => host.hostId).sort());
    assert.ok(listed.every((host, index) => index === 0 || host.retired!.atMs <= listed[index - 1]!.retired!.atMs));
    assert.deepEqual([(await retiredHosts(harness, "&name=worker")).length, (await retiredHosts(harness, "&name=batch-3")).length, (await retiredHosts(harness, "&name=nobody")).length], [100, 10, 0]);
    for (const search of ["limit=0", "limit=501", "limit=x", "before=1", "name=", "page=2"]) assert.equal((await send(harness, "GET", `/hosts/retired?${search}`)).status, 400, search);
    for (const worker of lives) assert.equal(await points(harness, worker, "24h"), 2, worker.hostId);

    await expireAt(harness, now + 3 * DAY_MS);
    assert.equal(rowCount(harness, "samples"), 0);
    assert.ok(await points(harness, lives[0]!, "7d") > 0);
    await expireAt(harness, now + 8 * DAY_MS);
    assert.equal(rowCount(harness, "rollups WHERE resolution = '1m'"), 0);
    assert.ok(await points(harness, lives[0]!, "30d") > 0);
    await expireAt(harness, now + 31 * DAY_MS);
    assert.deepEqual(["samples", "rollups", "rollup_pending_hours"].map(table => rowCount(harness, table)), [0, 0, 0]);
    assert.deepEqual([rowCount(harness, "hosts"), (await retiredHosts(harness)).length], [301, 300]);
  } finally { harness.close(); }
});

await test("a retention pass changes the history version only of hosts that lost rows", async () => {
  const harness = openHarness();
  try {
    const old = await register(harness, "old");
    const recent = await register(harness, "recent");
    assert.equal(await upload(harness, old, START), 200);
    await retire(harness, old, "gone");
    assert.equal(await upload(harness, recent, START + 2 * DAY_MS), 200);
    const window = `from=${START - HOUR_MS}&to=${START}`;
    const etag = async (host: Registered) => (await harness.core.fetch(historyRequest(host.hostId, window))).headers.get("etag");
    harness.setNow(START + 2 * DAY_MS + HOUR_MS);
    const [oldTag, recentTag] = [await etag(old), await etag(recent)];
    await harness.core.alarm();
    assert.equal(rowCount(harness, "samples"), 4);
    assert.notEqual(await etag(old), oldTag);
    assert.equal(await etag(recent), recentTag);
  } finally { harness.close(); }
});

await test("a controller that lost an answer or stopped halfway reconciles from the host list, and repeating it changes nothing", async () => {
  const harness = openHarness();
  try {
    const running = await register(harness, "worker");
    const destroyed = await register(harness, "worker");
    const answered = await register(harness, "worker");
    await register(harness, "worker");
    await retire(harness, answered, "finished");
    const owned = new Set([running.hostId]);
    const reconcile = async (): Promise<number> => {
      const gone = (await roster(harness)).hosts.filter(host => host.name === "worker" && !owned.has(host.hostId));
      for (const host of gone) assert.equal((await retire(harness, { hostId: host.hostId, token: "" }, "not in the controller's records")).status, 200);
      return gone.length;
    };
    assert.deepEqual([await reconcile(), await reconcile()], [2, 0]);
    assert.deepEqual((await roster(harness)).hosts.map(host => host.hostId), [running.hostId]);
    assert.equal((await send<HostSummary>(harness, "GET", `/hosts/${answered.hostId}`)).body.retired!.reason, "finished");
    assert.equal((await send<HostSummary>(harness, "GET", `/hosts/${destroyed.hostId}`)).body.retired!.reason, "not in the controller's records");
  } finally { harness.close(); }
});

await test("a service lists up to 64 hosts that are not retired, and up to 200 in all", async () => {
  const harness = openHarness();
  try {
    const hosts: Registered[] = [];
    for (let index = 0; index < 202; index += 1) hosts.push(await register(harness, `worker-${index}`));
    const ids = hosts.map(host => host.hostId);
    const update = (hostIds: readonly string[]) => send<Service>(harness, "PATCH", "/admin/services/job", { hostIds });
    assert.equal((await send(harness, "POST", "/admin/services", { name: "job", hostIds: ids.slice(0, 65), lifecycle: "finite" })).status, 400);
    assert.equal((await send(harness, "POST", "/admin/services", { name: "job", hostIds: ids.slice(0, 64), lifecycle: "finite" })).status, 201);
    assert.equal((await update(ids.slice(0, 65))).status, 400);
    for (let end = 64; end < 200; end += 1) {
      await retire(harness, hosts[end - 64]!, "finished");
      assert.equal((await update(ids.slice(0, end + 1))).status, 200, `${end + 1} hosts, 64 of them not retired`);
    }
    await retire(harness, hosts[136]!, "finished");
    assert.equal((await update(ids.slice(0, 201))).status, 400);
    assert.equal((await update(ids.slice(1, 201))).status, 200, "dropping the oldest retired host makes room");
    const { body } = await send<Service>(harness, "GET", "/services/job");
    assert.deepEqual(decodeService(body).hostIds, ids.slice(1, 201).sort());
  } finally { harness.close(); }
});

await test("a service keeps the retired hosts it lists while it gains new ones, but none can be added", async () => {
  const harness = openHarness();
  try {
    const [first, second, stray, revoked] = [await register(harness, "worker"), await register(harness, "worker"), await register(harness, "worker"), await register(harness, "worker")];
    const created = await send<Service>(harness, "POST", "/admin/services", { name: "job", hostIds: [first.hostId, revoked.hostId], lifecycle: "finite" });
    assert.equal(created.status, 201);
    await retire(harness, first, "finished");
    await retire(harness, stray, "finished");
    await send(harness, "DELETE", `/admin/hosts/${revoked.hostId}`);
    const update = (...hosts: Registered[]) => send<Service>(harness, "PATCH", "/admin/services/job", { hostIds: hosts.map(host => host.hostId) });
    assert.equal((await update(first, second, stray)).status, 400);
    assert.equal((await update(first, second, revoked)).status, 400);
    assert.deepEqual((await update(first, second)).body.hostIds, [first.hostId, second.hostId].sort());
    assert.equal((await send(harness, "DELETE", `/admin/hosts/${first.hostId}/purge`)).status, 409);
    assert.equal((await send(harness, "POST", "/admin/services", { name: "other", hostIds: [first.hostId], lifecycle: "finite" })).status, 400);
  } finally { harness.close(); }
});
