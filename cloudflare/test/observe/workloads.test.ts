import assert from "node:assert/strict";
import test from "node:test";
import { WORKLOAD_SLICE_ROWS, type WorkloadRead } from "../../src/observe/application/workloads.ts";
import { createObserveService } from "../../src/observe/core/service.ts";
import { handleApi } from "../../src/observe/http/api.ts";
import { database, D, H, T0, type TestDatabase } from "./support.ts";

const A = `h_${"a".repeat(32)}`;
const B = `h_${"b".repeat(32)}`;

interface Receipt {
  readonly minutesAgo: number;
  readonly operation?: string;
  readonly outcome?: string;
  readonly durationMs?: number;
  readonly release?: string;
  readonly host?: string | null;
}

let sent = 0;
function store(db: TestDatabase, receipts: readonly Receipt[]): void {
  db.transaction(() => {
    for (const { minutesAgo, operation = "boxes.job.native", outcome = "ok", durationMs, release = "0.5.0", host = A } of receipts) {
      const eventId = `xsh1:${String(sent += 1).padStart(8, "0")}`;
      const atMs = T0 - minutesAgo * 60_000;
      const payload = { schemaVersion: 1, eventId, atMs, operation, outcome, durationMs: durationMs ?? 0, work: durationMs === undefined ? { duration_unknown: 1 } : { copies: 1 }, release, service: "boxes", ...(host === null ? {} : { host }) };
      db.run("INSERT INTO observe_external_events (event_id, service, received_at, event_at, provenance, payload) VALUES (?, 'boxes', ?, ?, 'application', ?)", eventId, atMs + 5_000, atMs, JSON.stringify(payload));
    }
  });
}

async function read(db: TestDatabase, search: string): Promise<{ status: number; body: WorkloadRead }> {
  const service = createObserveService(db, { now: () => T0, databaseBytes: () => 0 });
  const response = await handleApi(new Request(`https://observe/external/workloads?${search}`), "/external/workloads", service, "boxes", T0);
  return { status: response.status, body: await response.json() as WorkloadRead };
}

const counts = ({ groups }: WorkloadRead) => groups.map(({ key, events }) => [key, events]);
const DAY = `from=${T0 - D}&to=${T0}`;

await test("workloads group by every field, and unknown durations are counted apart from the known ones", async () => {
  const db = database();
  try {
    store(db, [
      ...Array.from({ length: 20 }, (_, index) => ({ minutesAgo: 100 - index, durationMs: (index + 1) * 1000 })),
      { minutesAgo: 70, outcome: "failed", durationMs: 500_000, host: B, release: "0.4.0", operation: "boxes.job.container" },
      { minutesAgo: 60, outcome: "lost", host: B, operation: "boxes.job.container" },
      { minutesAgo: 50, outcome: "lost", host: null, operation: "boxes.job.detach" },
      { minutesAgo: 40, durationMs: 0, host: B, operation: "boxes.env.create" }
    ]);
    const { body: byHost } = await read(db, `by=host&${DAY}`);
    assert.deepEqual(counts(byHost), [[A, 20], [B, 3], [null, 1]]);
    assert.deepEqual(byHost.groups[0]!.durations, { known: 20, unknown: 0, medianMs: 10_000, p95Ms: 19_000, maxMs: 20_000 });
    assert.deepEqual(byHost.groups[1]!.durations, { known: 2, unknown: 1, medianMs: 0, p95Ms: 500_000, maxMs: 500_000 });
    assert.deepEqual(byHost.groups[2]!.durations, { known: 0, unknown: 1, medianMs: null, p95Ms: null, maxMs: null });
    assert.deepEqual(byHost.groups.map(group => (T0 - group.lastReceivedAtMs + 5_000) / 60_000), [81, 40, 50]);
    assert.deepEqual(byHost.totals?.outcomes, [{ outcome: "ok", events: 21 }, { outcome: "lost", events: 2 }, { outcome: "failed", events: 1 }]);

    assert.deepEqual(counts((await read(db, `by=backend&${DAY}`)).body), [["native", 20], ["container", 2], [null, 2]], "starting a detached job is not a backend");
    assert.deepEqual(counts((await read(db, `by=release&${DAY}`)).body), [["0.5.0", 23], ["0.4.0", 1]]);
    assert.deepEqual(counts((await read(db, `by=outcome&backend=any&${DAY}`)).body), [["ok", 20], ["failed", 1], ["lost", 1]]);
    assert.deepEqual(counts((await read(db, `by=operation&host=${B}&outcome=lost&${DAY}`)).body), [["boxes.job.container", 1]]);
    assert.deepEqual(counts((await read(db, `by=host&backend=container&release=0.4.0&${DAY}`)).body), [[B, 1]]);

    const empty = (await read(db, `by=host&release=0.3.0&${DAY}`)).body;
    assert.deepEqual([empty.totals, empty.groups, empty.groupCount], [null, [], 0]);
    assert.deepEqual(counts((await read(db, `by=host&from=${T0 - 50 * 60_000}&to=${T0 - 40 * 60_000}`)).body), [[null, 1]], "the window is half-open");
  } finally { db.db.close(); }
});

await test("a cut group list keeps totals over every event, across several slices", async () => {
  const db = database();
  try {
    const total = WORKLOAD_SLICE_ROWS * 2 + 7;
    store(db, Array.from({ length: total }, (_, index) => ({ minutesAgo: 1 + Math.floor(index / 9), durationMs: index, operation: `op${index % 130}` })));
    const { body } = await read(db, `by=operation&${DAY}`);
    assert.deepEqual([body.groups.length, body.groupCount, body.totals?.events], [100, 130, total]);
    assert.equal(body.totals?.durations.maxMs, total - 1);
    assert.equal(body.totals.durations.medianMs, Math.ceil(total / 2) - 1);
    assert.ok(body.groups.reduce((sum, group) => sum + group.events, 0) < total);
  } finally { db.db.close(); }
});

await test("the window starts after the newest removed event, and says what was requested", async () => {
  const db = database();
  try {
    store(db, [{ minutesAgo: 90, durationMs: 1 }, { minutesAgo: 60, durationMs: 2, host: B }, { minutesAgo: 30, durationMs: 3 }]);
    db.run("DELETE FROM observe_external_events WHERE service = 'boxes' AND event_at = ?", T0 - H);
    const { body } = await read(db, `by=host&${DAY}`);
    assert.deepEqual([body.requestedFromMs, body.fromMs, body.toMs], [T0 - D, T0 - H + 1, T0]);
    assert.deepEqual(counts(body), [[A, 1]], "an older event whose neighbours are gone is not counted");
  } finally { db.db.close(); }
});

await test("a workload read refuses an unknown grouping, filter or value", async () => {
  const db = database();
  try {
    for (const search of ["", "by=trace", "by=host&by=host", "by=host&backend=detach", "by=host&outcome=NOT%20OK", "by=host&instance=x", "by=host&from=soon"]) assert.equal((await read(db, search)).status, 400, search);
  } finally { db.db.close(); }
});
