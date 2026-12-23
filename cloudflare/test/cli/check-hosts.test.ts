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
