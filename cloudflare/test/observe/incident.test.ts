import assert from "node:assert/strict";
import test from "node:test";
import type { IncidentRead } from "../../src/observe/application/incident-model.ts";
import { decodeIncident } from "../../src/observe/client/decode.ts";
import { ingestExternal } from "../../src/observe/core/store.ts";
import { createObserveService } from "../../src/observe/core/service.ts";
import { handleApi } from "../../src/observe/http/api.ts";
import type { IntervalFrame } from "../../src/observe/ingest/model.ts";
import { database, type TestDatabase } from "./support.ts";

const SERVICE = "stuff";
const REQUEST = "registry.request";
const MINUTE = 60_000;
const HOUR = 60 * MINUTE;
const DAY_START = Date.UTC(2026, 11, 19);
const clock = (hour: number, minute: number): number => DAY_START + hour * HOUR + minute * MINUTE;
const REBOOT = clock(20, 13);
const ONSET = clock(20, 16);
const RECOVERY = clock(24, 11);

interface Count { readonly events: number; readonly failed: number; readonly cancelled?: number }
type Traffic = (atMs: number) => Count;

/** The registry outage of 2026-12-19: reboot at 20:13, 30 of the first minute's 32 requests failed, over 90% until 00:10, 27 of 170 in that minute, none after. */
function outage(atMs: number): Count {
  if (atMs >= REBOOT && atMs < ONSET) return { events: 0, failed: 0 };
  if (atMs === ONSET) return { events: 32, failed: 30 };
  if (atMs === RECOVERY - MINUTE) return { events: 170, failed: 27 };
  if (atMs > ONSET && atMs < RECOVERY) return { events: 547, failed: 503 };
  return { events: 270, failed: 0 };
}

interface Lifetime { readonly id: string; readonly startedAtMs: number; readonly endMs: number; readonly final?: boolean }

/** What a producer sends: one frame for each minute with operations, an empty one after five idle minutes. */
function frames({ id, startedAtMs, endMs, final = false }: Lifetime, traffic: Traffic, operation = REQUEST): IntervalFrame[] {
  const built: IntervalFrame[] = [];
  const totals = { recorded: 0, failed: 0, invalid: 0, sampledOut: 0, eventsDropped: 0 };
  let fromMs = startedAtMs;
  const emit = (toMs: number, { events, failed, cancelled = 0 }: Count): void => {
    totals.recorded += events;
    totals.failed += failed + cancelled;
    const series = ([["error", failed], ["cancelled", cancelled], ["ok", events - failed - cancelled]] as const).filter(([, count]) => count > 0)
      .map(([outcome, count]) => ({ release: "r1", operation, outcome, count, kept: 0, durationMsSum: count, durationMsMax: 1, buckets: [[1, count]], work: {} }));
    built.push({ schemaVersion: 1, producer: { id, startedAtMs }, sequence: built.length + 1, fromMs, toMs, final: final && toMs === endMs, totals: { ...totals }, series, overflow: { series: 0, count: 0, failed: 0 } });
    fromMs = toMs;
  };
  for (let atMs = startedAtMs; atMs < endMs; atMs += MINUTE) {
    const count = traffic(atMs);
    if (count.events > 0) {
      if (fromMs < atMs) emit(atMs, { events: 0, failed: 0 });
      emit(atMs + MINUTE, count);
    } else if (atMs + MINUTE - fromMs === 5 * MINUTE || (final && atMs + MINUTE === endMs)) emit(atMs + MINUTE, count);
  }
  return built;
}

async function store(db: TestDatabase, ...sent: IntervalFrame[][]): Promise<void> {
  const all = sent.flat();
  const result = ingestExternal(db, SERVICE, [], Math.max(...all.map(frame => frame.toMs)), all);
  assert.deepEqual(result, { ok: true, accepted: all.length, duplicate: 0 });
}

function storeRollups(db: TestDatabase, fromMs: number, toMs: number, traffic: Traffic, sender: { readonly id: string; readonly sampled: boolean } = { id: "", sampled: false }, operation = REQUEST): void {
  db.transaction(() => {
    for (let atMs = fromMs; atMs < toMs; atMs += MINUTE) {
      const { events, failed } = traffic(atMs);
      if (events > 0) db.run("INSERT INTO observe_application_rollups (service, resolution, bucket, operation_present, operation, events, failed) VALUES (?, 60000, ?, 1, ?, ?, ?)", SERVICE, atMs, operation, events, failed);
    }
    db.run("INSERT INTO observe_event_evidence (service, producer_id, sampled_out, first_event_at, last_event_at, last_received_at) VALUES (?, ?, ?, ?, ?, ?)", SERVICE, sender.id, sender.sampled ? 1 : 0, fromMs, toMs - 1, toMs);
  });
}

async function readAt(db: TestDatabase, nowMs: number, expectedProducers?: number): Promise<IncidentRead> {
  const service = createObserveService(db, { now: () => nowMs, databaseBytes: () => 0 });
  let body: unknown;
  if (expectedProducers === undefined) {
    const response = await handleApi(new Request("https://observe.test/external/incident"), "/external/incident", service, SERVICE, nowMs);
    assert.equal(response.status, 200);
    body = await response.json();
  } else {
    body = await service.incident(SERVICE, { expectedProducers });
  }
  assert.deepEqual(decodeIncident(body), body);
  return body as IncidentRead;
}

async function withStore(run: (db: TestDatabase) => Promise<void>): Promise<void> {
  const db = database();
  try { await run(db); } finally { db.db.close(); }
}

const LIVE = { id: "reader-a", startedAtMs: clock(12, 0) };
const failing = (read: IncidentRead) => read.operations.filter(operation => operation.state === "failing");

async function assertOutageLifecycle(put: (db: TestDatabase, untilMs: number) => Promise<void>): Promise<void> {
  const seen = async (nowMs: number): Promise<IncidentRead> => {
    let read: IncidentRead | undefined;
    await withStore(async db => { await put(db, nowMs); read = await readAt(db, nowMs); });
    return read!;
  };
  assert.equal((await seen(clock(20, 12))).state, "ok");
  assert.notEqual((await seen(ONSET + 2 * MINUTE)).state, "incident", "two bad minutes are not sustained");

  const early = await seen(ONSET + 3 * MINUTE);
  assert.equal(early.state, "incident", early.reason);
  const [operation] = failing(early);
  assert.equal(operation!.operation, REQUEST);
  assert.deepEqual(operation!.sinceOnset, { onsetMs: ONSET, durationMs: 3 * MINUTE, badMinutes: 3, events: 1126, failed: 1036, cancelled: 0, share: 1036 / 1126, cancelledShare: 0 });
  assert.equal(operation!.baseline!.share, 0);
  assert.ok(operation!.baseline!.events > 100_000);
  assert.equal(operation!.threshold, 0.1);
  assert.equal(operation!.current.events, 1126);

  const late = await seen(clock(23, 59));
  assert.equal(late.state, "incident", late.reason);
  assert.equal(failing(late)[0]!.sinceOnset!.onsetMs, ONSET);
  assert.equal(failing(late)[0]!.sinceOnset!.durationMs, clock(23, 59) - ONSET);
  assert.equal(failing(late)[0]!.baseline!.share, 0);

  const cleared = await seen(RECOVERY + 5 * MINUTE);
  assert.equal(cleared.state, "ok", cleared.reason);
  assert.deepEqual(failing(cleared), []);
}

await test("the registry outage reads as an incident three minutes in, with its onset, and clears after recovery, from unframed rollups", async () => {
  await assertOutageLifecycle(async (db, untilMs) => storeRollups(db, clock(8, 0), untilMs, outage));
});

await test("the same outage reads the same from interval frames, whatever the sampled events show", async () => {
  await assertOutageLifecycle(async (db, untilMs) => {
    await store(db, frames({ ...LIVE, startedAtMs: clock(8, 0), endMs: untilMs }, outage));
    storeRollups(db, clock(8, 0), untilMs, atMs => outage(atMs).failed > 0 ? { events: 10, failed: 5 } : { events: 3, failed: 0 }, { id: LIVE.id, sampled: true });
  });
});

await test("an outage longer than most of the lookback keeps its onset, and one with no healthy period before it is unknown", async () => {
  const nowMs = clock(23, 0);
  const since = (startMs: number): Traffic => atMs => ({ events: 50, failed: atMs >= startMs ? 45 : 0 });
  await withStore(async db => {
    storeRollups(db, nowMs - 24 * HOUR, nowMs, since(nowMs - 22 * HOUR));
    const read = await readAt(db, nowMs);
    assert.equal(read.state, "incident");
    assert.equal(failing(read)[0]!.sinceOnset!.onsetMs, nowMs - 22 * HOUR);
  });
  await withStore(async db => {
    storeRollups(db, nowMs - 24 * HOUR, nowMs, since(0));
    const read = await readAt(db, nowMs);
    assert.equal(read.state, "unknown");
    assert.equal(read.operations[0]!.state, "unproven");
    assert.equal(read.operations[0]!.baseline, null);
  });
});

await test("a second outage has its own onset, and the first does not become its baseline", async () => {
  await withStore(async db => {
    const nowMs = clock(21, 0);
    const bad = (atMs: number): boolean => (atMs >= clock(14, 0) && atMs < clock(18, 0)) || atMs >= clock(20, 30);
    storeRollups(db, nowMs - 24 * HOUR, nowMs, atMs => ({ events: 100, failed: bad(atMs) ? 90 : 1 }));
    const [operation] = failing(await readAt(db, nowMs));
    assert.equal(operation!.sinceOnset!.onsetMs, clock(20, 30));
    assert.equal(operation!.baseline!.share, 0.01);
  });
});

await test("steady failures, a single bad minute and a low-traffic operation are not incidents", async () => {
  const nowMs = clock(20, 0);
  const cases: readonly (readonly [string, Traffic, string])[] = [
    ["steady 4%", () => ({ events: 100, failed: 4 }), "clear"],
    ["steady 30%", () => ({ events: 100, failed: 30 }), "clear"],
    ["one bad minute", atMs => ({ events: 100, failed: atMs === nowMs - 2 * MINUTE ? 100 : 0 }), "clear"],
    ["one large bad minute", atMs => atMs === nowMs - MINUTE ? { events: 5000, failed: 5000 } : { events: 100, failed: 0 }, "clear"],
    ["low traffic, all failing lately", atMs => atMs % (10 * MINUTE) === 0 ? { events: 1, failed: atMs >= nowMs - HOUR ? 1 : 0 } : { events: 0, failed: 0 }, "insufficient"]
  ];
  for (const [name, traffic, state] of cases) {
    await withStore(async db => {
      await store(db, frames({ ...LIVE, endMs: nowMs }, traffic));
      const read = await readAt(db, nowMs);
      assert.ok(read.state === "ok" || read.state === "idle", `${name}: ${read.state} ${read.reason}`);
      assert.deepEqual(read.operations.map(operation => operation.state), [state], `${name}: ${read.operations[0]?.reason}`);
    });
  }
});

await test("a rise above a noisy baseline is judged against that baseline", async () => {
  const nowMs = clock(20, 0);
  const rising = (failed: number): Traffic => atMs => ({ events: 100, failed: atMs >= nowMs - 10 * MINUTE ? failed : 10 });
  for (const [failed, state] of [[25, "ok"], [60, "incident"]] as const) {
    await withStore(async db => {
      await store(db, frames({ ...LIVE, endMs: nowMs }, rising(failed)));
      assert.equal((await readAt(db, nowMs)).state, state, `10% to ${failed}%`);
    });
  }
});

await test("the onset includes the minutes in which failures were still climbing", async () => {
  const nowMs = clock(20, 0);
  await withStore(async db => {
    await store(db, frames({ ...LIVE, endMs: nowMs }, atMs => ({ events: 100, failed: atMs >= nowMs - 6 * MINUTE ? 90 : atMs >= nowMs - 10 * MINUTE ? 15 : 0 })));
    assert.equal(failing(await readAt(db, nowMs))[0]!.sinceOnset!.onsetMs, nowMs - 10 * MINUTE);
  });
});

await test("a store with more frames than the read's budget is read over a shorter history and still dates the onset", async () => {
  const nowMs = clock(23, 0);
  await withStore(async db => {
    const traffic: Traffic = atMs => ({ events: 10, failed: atMs >= nowMs - HOUR ? 9 : 0 });
    await store(db, ...Array.from({ length: 40 }, (_, index) => frames({ id: `worker-${index}`, startedAtMs: clock(15, 0), endMs: nowMs }, traffic)));
    const read = await readAt(db, nowMs);
    assert.equal(read.fromMs, nowMs - 375 * MINUTE);
    assert.equal(failing(read)[0]!.sinceOnset!.onsetMs, nowMs - HOUR);
    assert.equal(read.producers.reporting, 40);
  });
});

const quiet: Traffic = () => ({ events: 0, failed: 0 });
const steady: Traffic = () => ({ events: 100, failed: 0 });

await test("idle, silent and stopped producers read differently", async () => {
  const nowMs = clock(20, 0);
  await withStore(async db => {
    await store(db, frames({ ...LIVE, endMs: nowMs - 4 * MINUTE }, quiet));
    const read = await readAt(db, nowMs);
    assert.equal(read.state, "idle", read.reason);
    assert.equal(read.producers.reporting, 1);
  });
  await withStore(async db => {
    const lastMs = nowMs - 12 * MINUTE;
    await store(db, frames({ ...LIVE, endMs: lastMs }, steady));
    assert.equal((await readAt(db, lastMs + 7 * MINUTE)).producers.state, "reporting", "one heartbeat and its delivery are not overdue yet");
    const read = await readAt(db, nowMs);
    assert.equal(read.state, "silent", read.reason);
    assert.deepEqual(read.producers.silent, [{ id: LIVE.id, startedAtMs: LIVE.startedAtMs, lastReportedMs: lastMs, silentMs: 12 * MINUTE }]);
    assert.deepEqual(read.operations, []);
    assert.equal((await readAt(db, nowMs + 3 * 24 * HOUR)).state, "silent", "a dead service stays silent past the lookback");
  });
  await withStore(async db => {
    await store(db, frames({ ...LIVE, endMs: nowMs - HOUR, final: true }, steady));
    assert.equal((await readAt(db, nowMs)).state, "stopped");
  });
});

await test("a planned restart is neither an incident nor silence, and does not hide an instance that died", async () => {
  const nowMs = clock(20, 0);
  const restartMs = nowMs - 20 * MINUTE;
  const restarting: Traffic = atMs => ({ events: 100, failed: atMs === restartMs - MINUTE || atMs === restartMs ? 60 : 0 });
  const instance = (name: string): IntervalFrame[][] => [
    frames({ id: `${name}-1`, startedAtMs: LIVE.startedAtMs, endMs: restartMs, final: true }, restarting),
    frames({ id: `${name}-2`, startedAtMs: restartMs, endMs: nowMs }, restarting)
  ];
  await withStore(async db => {
    await store(db, ...instance("a"), ...instance("b"));
    for (const at of [restartMs + 2 * MINUTE, nowMs]) assert.equal((await readAt(db, at)).state, "ok");
  });
  await withStore(async db => {
    await store(db, ...instance("a"), ...instance("b"), frames({ id: "c-1", startedAtMs: LIVE.startedAtMs, endMs: restartMs - 5 * MINUTE }, steady));
    const read = await readAt(db, nowMs);
    assert.equal(read.state, "silent");
    assert.deepEqual(read.producers.silent.map(item => item.id), ["c-1"]);
  });
  await withStore(async db => {
    await store(db, frames({ id: "killed", startedAtMs: LIVE.startedAtMs, endMs: restartMs }, steady), frames({ id: "next", startedAtMs: restartMs + MINUTE, endMs: nowMs }, steady));
    assert.equal((await readAt(db, nowMs)).state, "ok", "a killed instance that was replaced is not silent");
  });
});

await test("insufficient coverage is unknown", async () => {
  const nowMs = clock(20, 0);
  await withStore(async db => {
    const read = await readAt(db, nowMs);
    assert.equal(read.state, "unknown", "no data");
    assert.equal(read.producers.state, "unknown");
  });
  await withStore(async db => {
    storeRollups(db, clock(12, 0), nowMs, () => ({ events: 10, failed: 5 }), { id: "sampler", sampled: true });
    const read = await readAt(db, nowMs);
    assert.equal(read.state, "unknown");
    assert.match(read.gaps[0]!, /sampled events and no interval frames/u);
  });
  await withStore(async db => {
    await store(db, frames({ ...LIVE, endMs: nowMs }, steady));
    storeRollups(db, clock(12, 0), nowMs, steady, { id: "", sampled: false }, "legacy.job");
    assert.equal((await readAt(db, nowMs)).state, "unknown");
  });
  await withStore(async db => {
    const sent = frames({ ...LIVE, endMs: nowMs }, steady);
    const last = sent.pop()!;
    await store(db, [...sent, { ...last, overflow: { series: 1, count: 9, failed: 9 } }]);
    assert.match((await readAt(db, nowMs)).reason, /9 operations .* overflowed/u);
  });
});

await test("cancellations are reported beside failures, never count as failures, and a sudden rise is visible without being an incident", async () => {
  const nowMs = clock(20, 0);
  await withStore(async db => {
    await store(db, frames({ id: "stream", startedAtMs: clock(8, 0), endMs: nowMs }, () => ({ events: 100, failed: 0, cancelled: 100 })));
    const read = await readAt(db, nowMs);
    assert.equal(read.state, "ok", read.reason);
    const [operation] = read.operations;
    assert.equal(operation!.state, "clear");
    assert.equal(operation!.current.events, 500);
    assert.equal(operation!.current.failed, 0);
    assert.equal(operation!.current.cancelled, 500);
    assert.equal(operation!.current.share, 0);
    assert.equal(operation!.current.cancelledShare, 1);
    assert.equal(operation!.cancellationRise, false);
  });
  const mixed = (atMs: number): Count => atMs >= ONSET ? { events: 100, failed: 60, cancelled: 30 } : { events: 100, failed: 0 };
  await withStore(async db => {
    await store(db, frames({ ...LIVE, startedAtMs: clock(8, 0), endMs: ONSET + 3 * MINUTE }, mixed));
    const read = await readAt(db, ONSET + 3 * MINUTE);
    assert.equal(read.state, "incident", read.reason);
    const [operation] = failing(read);
    assert.equal(operation!.current.events, 500);
    assert.equal(operation!.current.failed, 180);
    assert.equal(operation!.current.cancelled, 90);
    assert.equal(operation!.current.share, 180 / 410);
    assert.equal(operation!.current.cancelledShare, 90 / 500);
    assert.equal(operation!.cancellationRise, true);
    assert.equal(operation!.cancellationBaseline!.cancelledShare, 0);
  });
  const spike = (atMs: number): Count => atMs >= ONSET ? { events: 100, failed: 0, cancelled: 100 } : { events: 100, failed: 0 };
  await withStore(async db => {
    await store(db, frames({ ...LIVE, startedAtMs: clock(8, 0), endMs: ONSET + 3 * MINUTE }, spike));
    const read = await readAt(db, ONSET + 3 * MINUTE);
    assert.equal(read.state, "cancelling", read.reason);
    const [operation] = read.operations;
    assert.equal(operation!.state, "cancelling");
    assert.equal(operation!.current.cancelled, 300);
    assert.equal(operation!.cancellationRise, true);
  });
});

await test("an expected producer count suppresses silence only while at least that many lifetimes report", async () => {
  const nowMs = clock(20, 0);
  const lastMs = nowMs - 12 * MINUTE;
  await withStore(async db => {
    await store(db,
      frames({ id: "dead", startedAtMs: LIVE.startedAtMs, endMs: lastMs }, steady),
      frames({ id: "live", startedAtMs: LIVE.startedAtMs, endMs: nowMs }, steady));
    const unset = await readAt(db, nowMs);
    assert.equal(unset.state, "silent", unset.reason);
    assert.equal(unset.producers.reporting, 1);
    assert.equal(unset.producers.expected, null);
    const enough = await readAt(db, nowMs, 1);
    assert.equal(enough.state, "ok", enough.reason);
    assert.equal(enough.producers.state, "reporting");
    assert.equal(enough.producers.reporting, 1);
    assert.equal(enough.producers.expected, 1);
    assert.equal(enough.producers.silentCount, 1);
    assert.deepEqual(enough.producers.silent.map(item => item.id), ["dead"]);
    const short = await readAt(db, nowMs, 2);
    assert.equal(short.state, "silent", short.reason);
    assert.equal(short.producers.state, "silent");
    assert.equal(short.producers.expected, 2);
  });
});

await test("missing producers are their own state, and a failure the others saw still wins", async () => {
  const nowMs = clock(20, 0);
  const producer = (id: string, traffic: Traffic = steady, endMs = nowMs): IntervalFrame[] => frames({ id, startedAtMs: LIVE.startedAtMs, endMs }, traffic);
  await withStore(async db => {
    await store(db, producer("reader-a"), producer("reader-b"), producer("publisher", quiet));
    const read = await readAt(db, nowMs, 3);
    assert.equal(read.state, "ok", read.reason);
    assert.deepEqual(read.coverage, { state: "sufficient", reason: "3 of 3 expected producers reported", fromMs: nowMs - 7 * MINUTE, toMs: nowMs, expected: 3, basis: "declared", reported: 3, unframed: 0, missing: { count: 0, unidentified: 0, producers: [] } });
  });
  await withStore(async db => {
    await store(db, producer("reader-a"), producer("reader-b"));
    const read = await readAt(db, nowMs, 3);
    assert.equal(read.state, "insufficient-coverage", "one of the expected producers never reported");
    assert.deepEqual([read.coverage!.state, read.coverage!.reported, read.coverage!.missing], ["insufficient", 2, { count: 1, unidentified: 1, producers: [] }]);
    const undeclared = await readAt(db, nowMs);
    assert.equal(undeclared.state, "ok");
    assert.equal(undeclared.coverage!.basis, "recent-lifetimes");
  });
  await withStore(async db => {
    const lastMs = nowMs - 12 * MINUTE;
    await store(db, producer("reader-a"), producer("reader-b", steady, lastMs));
    const read = await readAt(db, nowMs);
    assert.equal(read.state, "silent");
    assert.equal(read.coverage!.state, "insufficient");
    assert.deepEqual(read.coverage!.missing, { count: 1, unidentified: 0, producers: [{ id: "reader-b", startedAtMs: LIVE.startedAtMs, lastReportedMs: lastMs, silentMs: 12 * MINUTE }] });
  });
  await withStore(async db => {
    await store(db, producer("reader-a", atMs => ({ events: 100, failed: atMs >= nowMs - 10 * MINUTE ? 90 : 0 })));
    const read = await readAt(db, nowMs, 2);
    assert.equal(read.state, "incident", read.reason);
    assert.equal(read.coverage!.state, "insufficient");
  });
  await withStore(async db => {
    await store(db, producer("reader-a", () => ({ events: 100, failed: 90 })));
    const read = await readAt(db, nowMs, 2);
    assert.equal(read.state, "unknown", "an unproven failure is not hidden either");
    assert.equal(read.operations[0]!.state, "unproven");
  });
});

await test("a restart gets time to report before coverage is insufficient, and no producer at all is insufficient", async () => {
  const restartMs = clock(20, 0);
  const old = (id: string): IntervalFrame[] => frames({ id, startedAtMs: LIVE.startedAtMs, endMs: restartMs, final: true }, steady);
  await withStore(async db => {
    await store(db, old("a-1"), old("b-1"));
    const during = await readAt(db, restartMs + 2 * MINUTE, 2);
    assert.equal(during.coverage!.state, "unknown");
    assert.notEqual(during.state, "insufficient-coverage");
    const gone = await readAt(db, restartMs + 8 * MINUTE, 2);
    assert.equal(gone.state, "insufficient-coverage");
    assert.equal(gone.coverage!.reported, 0);
    await store(db, frames({ id: "a-2", startedAtMs: restartMs, endMs: restartMs + 8 * MINUTE }, steady), frames({ id: "b-2", startedAtMs: restartMs, endMs: restartMs + 8 * MINUTE }, steady));
    assert.equal((await readAt(db, restartMs + 8 * MINUTE, 2)).state, "ok");
  });
  await withStore(async db => {
    const read = await readAt(db, restartMs, 2);
    assert.equal(read.state, "insufficient-coverage");
    assert.deepEqual(read.coverage!.missing, { count: 2, unidentified: 2, producers: [] });
  });
});

await test("a producer without interval frames is never called missing", async () => {
  const nowMs = clock(20, 0);
  await withStore(async db => {
    storeRollups(db, clock(8, 0), nowMs, steady, { id: "old-a", sampled: false });
    const read = await readAt(db, nowMs, 2);
    assert.equal(read.state, "ok", read.reason);
    assert.deepEqual([read.coverage!.state, read.coverage!.reported, read.coverage!.unframed], ["unknown", 0, 1]);
    const idle = await readAt(db, nowMs + HOUR, 2);
    assert.equal(idle.state, "unknown");
    assert.equal(idle.coverage!.state, "unknown");
  });
});

await test("the read takes no parameters", async () => {
  await withStore(async db => {
    const service = createObserveService(db, { now: () => ONSET, databaseBytes: () => 0 });
    assert.equal((await handleApi(new Request("https://observe.test/external/incident?from=1"), "/external/incident", service, SERVICE, ONSET)).status, 400);
  });
});

await test("a finite service never reads as silent or short of producers, and an incident in it still does", async () => {
  const nowMs = clock(20, 0);
  const read = async (db: TestDatabase) => {
    const incident = await createObserveService(db, { now: () => nowMs, databaseBytes: () => 0 }).incident(SERVICE, { finite: true });
    assert.deepEqual(decodeIncident(incident), incident);
    return incident;
  };
  await withStore(async db => {
    await store(db, frames({ ...LIVE, endMs: nowMs - 30 * MINUTE }, () => ({ events: 1, failed: 0 })));
    assert.equal((await readAt(db, nowMs)).state, "silent");
    const ended = await read(db);
    assert.equal(ended.state, "idle");
    assert.match(ended.reason, /cannot say whether every run finished/u);
    assert.deepEqual([ended.producers.state, ended.producers.stopped, ended.producers.silentCount, ended.producers.silent], ["stopped", 1, 0, []]);
    assert.deepEqual([ended.coverage?.state, ended.coverage?.missing.count], ["unknown", 0]);
  });
  await withStore(async db => {
    const never = await read(db);
    assert.deepEqual([never.state, never.producers.state], ["idle", "unknown"]);
    storeRollups(db, nowMs - 3 * HOUR, nowMs, atMs => ({ events: 50, failed: atMs >= nowMs - 10 * MINUTE ? 45 : 0 }));
    assert.equal((await read(db)).state, "incident");
  });
});
