import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { join, resolve } from "node:path";
import { test } from "node:test";
import type { WorkloadRead } from "../../src/observe/application/workloads.ts";
import { seedBoxesFleet } from "../support/boxes-fleet.ts";
import { startLocalNode } from "../support/local-node.ts";
import { fakeOrigin, runCli, sendJson } from "./support.ts";

const SCRATCH = resolve(import.meta.dirname, "../../../.work/tmp");

interface Unknowable { readonly question: string; readonly because: string }
interface Durations { readonly known: number; readonly unknown: number; readonly medianMs: number | null; readonly p95Ms: number | null; readonly maxMs: number | null }
interface Group { readonly key: string | null; readonly events: number; readonly okShare: number; readonly outcomes: readonly { outcome: string; events: number }[]; readonly durations: Durations; readonly host?: { listed: boolean; name: string | null; state: string; profile: string | null } | null }
interface Workloads {
  readonly groups: readonly Group[];
  readonly totals: Group | null;
  readonly truncated: boolean;
  readonly undelivered: null;
  readonly hostsWithoutEvents?: readonly { hostId: string; state: string }[];
  readonly releaseComparison?: { current: string | null; previous: string | null; basis: string };
  readonly values: Readonly<Record<string, string>>;
  readonly cannotKnow: readonly Unknowable[];
}
interface Hosts {
  readonly hosts: readonly { hostId: string; state: string; profile: { name: string; source: string }; use?: { cpuUsedPct: { mean: number } | null; buckets: number; unavailable: readonly string[]; constraints: readonly { resource: string }[] } | null }[];
  readonly states: Readonly<Record<string, number>>;
  readonly cannotKnow: readonly Unknowable[];
}
interface Document<P> { readonly windows: readonly { fromMs: number; toMs: number }[]; readonly warnings?: readonly { code: string }[]; readonly payload: P }

const refusal = (limits: readonly Unknowable[], question: RegExp): string => {
  const found = limits.find(limit => question.test(limit.question));
  assert.ok(found !== undefined, `nothing says that ${question} cannot be known`);
  return found.because;
};

await test("statsctl answers what the compute hosts did for a finite service, or says why it cannot be known", async () => {
  mkdirSync(SCRATCH, { recursive: true });
  const scratch = mkdtempSync(join(SCRATCH, "workloads-"));
  const local = await startLocalNode(join(scratch, "state"));
  try {
    const fleet = await seedBoxesFleet(local, scratch);
    const read = async <P>(...args: string[]): Promise<Document<P>> => {
      const run = await runCli([...args, "--json"], { STATS_URL: local.statsUrl, STATSCTL_TARGET: "node" });
      assert.equal(run.code, 0, run.stdout + run.stderr);
      return JSON.parse(run.stdout) as Document<P>;
    };
    const workloads = (...args: string[]) => read<Workloads>("observe", "application", "--service", "boxes", "--window", "24h", ...args);

    const { payload: roster } = await read<Hosts>("hosts");
    const listed = new Map(roster.hosts.map(host => [host.hostId, host]));
    assert.deepEqual([fleet.permanent, fleet.economical, fleet.silent].map(id => [listed.get(id)?.state, listed.get(id)?.profile.name, listed.get(id)?.profile.source]), [
      ["reporting", "persistent", "default"], ["reporting", "economical", "registered"], ["awaiting-first-observation", "ephemeral", "registered"]
    ]);
    assert.equal(listed.has(fleet.ephemeral), false, "a retired host is not available");
    assert.match(refusal(roster.cannotKnow, /accept another workload/u), /does not schedule/u);

    const { payload: byHost } = await workloads("--by", "host", "--backend", "any");
    assert.deepEqual(byHost.groups.map(({ key, events, host }) => [key, events, host?.state]), [[fleet.economical, 11, "reporting"], [fleet.permanent, 9, "reporting"], [fleet.ephemeral, 6, "retired"]]);
    assert.deepEqual(byHost.hostsWithoutEvents?.map(({ hostId, state }) => [hostId, state]), [[fleet.silent, "awaiting-first-observation"]]);
    assert.deepEqual([byHost.values["host"], byHost.values["perWorkloadUse"]], ["claimed", "unavailable"]);
    assert.deepEqual([byHost.undelivered, byHost.values["undelivered"]], [null, "unavailable"], "received is never presented as everything that ran");
    refusal(byHost.cannotKnow, /not delivered/u);

    const { payload: byOutcome } = await workloads("--by", "outcome", "--backend", "any");
    assert.deepEqual(byOutcome.groups.map(({ key, events }) => [key, events]), [["ok", 23], ["cancelled", 1], ["failed", 1], ["lost", 1]]);
    assert.deepEqual(byOutcome.groups.at(-1)?.durations, { known: 0, unknown: 1, medianMs: null, p95Ms: null, maxMs: null }, "a lost job has no duration, not 0 ms");

    const { payload: byBackend } = await workloads("--by", "backend", "--backend", "any");
    assert.deepEqual(byBackend.groups.map(({ key, events, durations }) => [key, events, durations]), [
      ["native", 20, { known: 20, unknown: 0, medianMs: 61_000, p95Ms: 92_000, maxMs: 93_000 }],
      ["container", 6, { known: 5, unknown: 1, medianMs: 122_000, p95Ms: 124_000, maxMs: 124_000 }]
    ]);
    assert.match(refusal(byBackend.cannotKnow, /which backend is more efficient/u), /no job is accounted for on its own/u);
    refusal(byBackend.cannotKnow, /work was useful/u);

    const { payload: byRelease } = await workloads("--by", "release", "--backend", "any");
    assert.deepEqual([byRelease.releaseComparison?.current, byRelease.releaseComparison?.previous], ["0.5.0", "0.4.0"]);
    const { payload: oneRelease } = await workloads("--by", "release", "--release", "0.5.0");
    assert.equal(oneRelease.releaseComparison?.previous, null);
    assert.match(oneRelease.releaseComparison.basis, /cannot be made/u);

    const { payload: use } = await read<Hosts>("hosts", "--window", "24h");
    const usedBy = new Map(use.hosts.map(host => [host.hostId, host]));
    assert.deepEqual(usedBy.get(fleet.economical)?.use?.constraints.map(({ resource }) => resource), ["cpuUsedPct", "cpuWaitingPct"]);
    assert.deepEqual([usedBy.get(fleet.ephemeral)?.state, usedBy.get(fleet.ephemeral)?.use?.constraints], ["retired", []]);
    assert.deepEqual([usedBy.get(fleet.silent)?.use?.buckets, usedBy.get(fleet.silent)?.use?.cpuUsedPct], [0, null], "a host without samples has no CPU figure, not 0%");
    refusal(use.cannotKnow, /network was the bottleneck/u);
    refusal(use.cannotKnow, /a workload used/u);

    const text = await runCli(["observe", "application", "--service", "boxes", "--by", "host", "--window", "24h"], { STATS_URL: local.statsUrl, STATSCTL_TARGET: "node" });
    assert.match(text.stdout, /undelivered work is not included, so more may have run/u);
    assert.match(text.stdout, /a host id is the producer's claim/u);
    assert.match(text.stdout, new RegExp(`no event from ${fleet.silent}`, "u"));
  } finally {
    await local.close();
    rmSync(scratch, { recursive: true, force: true });
  }
});

await test("a workload read joins only the service's hosts and reports a cut list and a narrowed window", async () => {
  const [ours, foreign] = [`h_${"1".repeat(32)}`, `h_${"2".repeat(32)}`];
  const measures = { events: 3, ok: 3, outcomes: [{ outcome: "ok", events: 3 }], moreOutcomes: false, durations: { known: 3, unknown: 0, medianMs: 1, p95Ms: 2, maxMs: 2 }, firstAtMs: 1, lastAtMs: 2, lastReceivedAtMs: 3 };
  const read: WorkloadRead = { provenance: "application", by: "host", fromMs: 500, toMs: 1000, requestedFromMs: 0, sampled: false, totals: { ...measures, events: 9, ok: 9 }, groups: [{ key: foreign, ...measures }], groupCount: 3, releases: [], releaseCount: 0 };
  const origin = await fakeOrigin((request, response) => {
    const path = new URL(request.url ?? "", "http://origin").pathname;
    if (path === "/api/v1/services/boxes") return sendJson(response, { name: "boxes", hostIds: [ours], healthUrl: null, unit: null, createdAtMs: 1, lifecycle: "finite" });
    if (path === "/api/v1/hosts") return sendJson(response, { hosts: [{ hostId: ours, name: "box", createdAtMs: 1, revoked: false, online: true, lastReceivedAtMs: 1 }] });
    sendJson(response, read);
  });
  try {
    const run = await runCli(["observe", "application", "--service", "boxes", "--by", "host", "--origin", origin.origin, "--json"]);
    assert.equal(run.code, 0, run.stdout + run.stderr);
    const { payload, windows, warnings } = JSON.parse(run.stdout) as Document<Workloads>;
    assert.deepEqual(payload.groups[0]?.host, { listed: false, name: null, state: "unknown", profile: null });
    assert.deepEqual([payload.truncated, payload.totals?.events, payload.hostsWithoutEvents], [true, 9, undefined], "a cut list cannot say which hosts are silent");
    assert.deepEqual(windows, [{ fromMs: 500, toMs: 1000 }]);
    assert.deepEqual(warnings?.map(({ code }) => code), ["window_narrowed", "groups_truncated", "unlisted_host"]);
    for (const args of [["--host", ours], ["--by", "trace"], ["--by", "host", "--backend", "detach"], ["--by", "host", "--host", "box"]]) assert.equal((await runCli(["observe", "application", "--service", "boxes", "--origin", origin.origin, ...args])).code, 2, args.join(" "));
  } finally { await origin.close(); }
});
