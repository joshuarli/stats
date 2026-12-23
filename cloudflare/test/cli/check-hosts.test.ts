import assert from "node:assert/strict";
import { test } from "node:test";
import { fakeOrigin, runCli, sendJson } from "./support.ts";

await test("check hosts distinguishes real receipts from a successful stale snapshot", async () => {
  const fresh = Date.now() - 1000;
  const stale = fresh - 600_000;
  const hosts = [
    { name: "lisa", revoked: false, lastReceivedAtMs: fresh },
    { name: "threadripper", revoked: false, lastReceivedAtMs: stale },
    { name: "revoked", revoked: true, lastReceivedAtMs: fresh },
    { name: "ambiguous", revoked: false, lastReceivedAtMs: fresh },
    { name: "ambiguous", revoked: false, lastReceivedAtMs: stale }
  ];
  const origin = await fakeOrigin((_, response) => sendJson(response, { hosts }));
  try {
    const check = (expected: string) => runCli(["check", "hosts", "--origin", origin.origin, "--hosts", expected, "--json"]);
    const pass = await check("lisa");
    assert.equal(pass.code, 0, pass.stderr);
    const readHosts = (stdout: string) => (JSON.parse(stdout) as { payload: { hosts: unknown } }).payload.hosts;
    assert.deepEqual(readHosts(pass.stdout), [{ name: "lisa", state: "reporting", lastReceivedAtMs: fresh }]);
    const fail = await check("threadripper,revoked,ambiguous,missing");
    assert.equal(fail.code, 7, fail.stderr);
    assert.deepEqual(readHosts(fail.stdout), [
      { name: "threadripper", state: "stale", lastReceivedAtMs: stale },
      { name: "revoked", state: "revoked", lastReceivedAtMs: fresh },
      { name: "ambiguous", state: "ambiguous", lastReceivedAtMs: null },
      { name: "missing", state: "missing", lastReceivedAtMs: null }
    ]);
    assert.equal((await check("lisa,lisa")).code, 2);
    assert.deepEqual(origin.seen.map(request => [request.method, request.url]), [["GET", "/api/v1/hosts"], ["GET", "/api/v1/hosts"]]);
  } finally {
    await origin.close();
  }
});

await test("check hosts judges a host with a collection profile by the server's freshness, and an explicit age overrides it", async () => {
  const received = Date.now() - 400_000;
  const economical = (name: string, state: string, observedSampleIntervalMs: number | null = 60_000) => ({
    name, revoked: false, lastReceivedAtMs: state === "awaiting-first-observation" ? null : received, collection: { profile: "economical", sampleIntervalMs: 60_000 },
    freshness: { state, reason: "", staleAfterMs: 450_000, offlineAfterMs: 1_050_000 }, observedSampleIntervalMs
  });
  let hosts: object[] = [economical("box", "reporting"), economical("quick", "reporting", 15_000), economical("late", "stale"), economical("gone", "offline"), economical("new", "awaiting-first-observation", null), economical("skewed", "unknown"), { name: "plain", revoked: false, lastReceivedAtMs: received }];
  const origin = await fakeOrigin((_, response) => sendJson(response, { hosts }));
  try {
    const check = async (...args: string[]) => {
      const run = await runCli(["check", "hosts", "--origin", origin.origin, "--json", ...args]);
      return { code: run.code, document: JSON.parse(run.stdout) as { payload: { maxAgeMs: number; hosts: { name: string; state: string }[] }; warnings?: { code: string; message: string }[] } };
    };
    const pass = await check("--hosts", "box");
    assert.equal(pass.code, 0);
    assert.deepEqual(pass.document.payload, { maxAgeMs: 120_000, hosts: [{ name: "box", state: "reporting", lastReceivedAtMs: received, maxAgeMs: 450_000 }] });
    const all = await check("--hosts", "box,quick,late,gone,new,skewed,plain");
    assert.equal(all.code, 7);
    assert.deepEqual(all.document.payload.hosts.map(host => host.state), ["reporting", "reporting", "stale", "offline", "awaiting-first-observation", "unknown", "stale"]);
    assert.deepEqual(all.document.warnings?.map(warning => warning.code), ["cadence_mismatch"]);
    assert.match(all.document.warnings[0]!.message, /quick is registered to sample every 60s but samples about every 15s/u);
    const strict = await check("--hosts", "box", "--max-age", "2m");
    assert.deepEqual([strict.code, strict.document.payload.hosts], [7, [{ name: "box", state: "stale", lastReceivedAtMs: received }]]);
    hosts = [{ ...economical("box", "reporting"), freshness: { state: "fine", staleAfterMs: 1 } }];
    assert.equal((await runCli(["check", "hosts", "--origin", origin.origin, "--hosts", "box"])).code, 4);
  } finally {
    await origin.close();
  }
});

await test("check hosts reads the retired list only for a name the roster lacks, and a live host wins over a retired namesake", async () => {
  const now = Date.now();
  const live = { hostId: `h_${"1".repeat(32)}`, name: "worker", createdAtMs: 1, revoked: false, online: true, lastReceivedAtMs: now - 1000 };
  const gone = { ...live, hostId: `h_${"2".repeat(32)}`, name: "box", revoked: true, online: false, lastReceivedAtMs: 5, retired: { atMs: 9, reason: "destroyed" } };
  const origin = await fakeOrigin((request, response) => {
    const url = new URL(request.url ?? "", "http://origin");
    if (url.pathname === "/api/v1/hosts") return sendJson(response, { hosts: [live], retiredHosts: 2 });
    sendJson(response, { hosts: url.searchParams.get("name") === "box" ? [gone] : [], next: null });
  });
  try {
    const check = (expected: string) => runCli(["check", "hosts", "--origin", origin.origin, "--hosts", expected, "--json"]);
    assert.equal((await check("worker")).code, 0);
    assert.equal(origin.seen.length, 1);
    const run = await check("worker,box,lost");
    assert.equal(run.code, 7);
    assert.deepEqual((JSON.parse(run.stdout) as { payload: { hosts: unknown } }).payload.hosts, [
      { name: "worker", state: "reporting", lastReceivedAtMs: live.lastReceivedAtMs }, { name: "box", state: "retired", lastReceivedAtMs: 5 }, { name: "lost", state: "missing", lastReceivedAtMs: null }
    ]);
  } finally { await origin.close(); }
});

await test("hosts lists live hosts by id, pages the retired ones, and host retire takes an id and a reason", async () => {
  const id = `h_${"3".repeat(32)}`;
  const base = { hostId: id, name: "worker", createdAtMs: 1, revoked: false, online: false, lastReceivedAtMs: null };
  const retired = { ...base, revoked: true, lastReceivedAtMs: 5, retired: { atMs: 9, reason: "job finished" } };
  let posted = "";
  const origin = await fakeOrigin((request, response) => {
    if (request.method === "POST") {
      request.setEncoding("utf8").on("data", (chunk: string) => { posted += chunk; }).on("end", () => { sendJson(response, retired); });
      return;
    }
    if (request.url?.startsWith("/api/v1/hosts/retired")) return sendJson(response, { hosts: [retired], next: `9_${id}` });
    sendJson(response, { retiredHosts: 1, hosts: [base, { ...base, name: "seen", lastReceivedAtMs: 7 }, { ...base, name: "on", online: true, lastReceivedAtMs: 7 }, { ...base, name: "eco", freshness: { state: "offline" } }, { ...base, name: "cut", revoked: true }] });
  });
  const run = (...args: string[]) => runCli([...args, "--origin", origin.origin], {});
  const payload = (text: string) => (JSON.parse(text) as { payload: { hosts: { state: string }[]; retiredHosts: number | null; next: string | null } }).payload;
  try {
    const live = payload((await run("hosts", "--json")).stdout);
    assert.deepEqual([live.hosts.map(host => host.state), live.retiredHosts, live.next], [["awaiting-first-observation", "stale", "reporting", "offline", "revoked"], 1, null]);
    assert.equal(payload((await run("hosts", "--name", "eco", "--json")).stdout).hosts.length, 1);
    assert.match((await run("hosts")).stdout, /1 retired, not listed/u);
    const page = await run("hosts", "--retired", "--name", "worker", "--limit", "1");
    assert.match(page.stdout, new RegExp(`job finished[^]*more: --before 9_${id}`, "u"));
    assert.equal(origin.seen.at(-1)!.url, "/api/v1/hosts/retired?name=worker&limit=1");

    const done = await run("host", "retire", "--host", id, "--reason", "job finished");
    assert.equal(done.code, 0, done.stdout + done.stderr);
    const last = origin.seen.at(-1)!;
    assert.deepEqual([last.method, last.url, posted], ["POST", `/api/v1/admin/hosts/${id}/retire`, '{"reason":"job finished"}']);
    const asked = origin.seen.length;
    for (const args of [["host", "retire", "--host", "worker", "--reason", "x"], ["host", "retire", "--host", id], ["host", "retire", "--host", id, "--reason", " "], ["hosts", "--limit", "5"], ["hosts", "--retired", "--limit", "501"]]) assert.equal((await run(...args)).code, 2, args.join(" "));
    assert.equal(origin.seen.length, asked);
  } finally { await origin.close(); }
});
