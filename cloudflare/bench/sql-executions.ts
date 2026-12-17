import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { InstallationCore } from "../src/core/installation/installation.ts";
import { encodeFrame, type SourceBatch } from "../src/ingest/encode.ts";
import { nodeSqlScopes } from "../src/node/sql.ts";
import type { OperationSummary } from "../src/observe/producer/channel.ts";
import { arrivalMs, sampleAt } from "../local/samples.ts";

/**
 * Deterministic SQLite execution counts and sql_rows_written for the Node adapter: in-memory database,
 * fixed clock, fixture frames. Counts are exact and repeatable; compare two revisions with
 * `node --experimental-strip-types bench/sql-executions.ts` and diff the output (`digest` covers every operation summary).
 */
const BATCH = JSON.parse(readFileSync(join(import.meta.dirname, "../../fixtures/v2/sources/linux-normal.json"), "utf8")) as SourceBatch;
const TEMPLATE = BATCH.samples[0]!;
const WARMUP = 20;
const FRAMES = Number(process.env["BENCH_FRAMES"] ?? "200");
const DAY_MS = 86_400_000;

let executions = { statements: 0, meter: 0, control: 0 };
let prepares = 0;
const countStatement = (sql: string): void => { if (/total_changes/u.test(sql)) executions.meter += 1; else executions.statements += 1; };
const prototype = DatabaseSync.prototype as unknown as Record<"prepare" | "exec", unknown>;
const prepare = Reflect.get(prototype, "prepare") as (this: DatabaseSync, sql: string) => Record<string, unknown>;
prototype.prepare = function (this: DatabaseSync, sql: string) {
  prepares += 1;
  const statement = prepare.call(this, sql);
  for (const method of ["get", "all", "run", "iterate"] as const) {
    const original = (statement[method] as (...params: unknown[]) => unknown).bind(statement);
    statement[method] = (...params: unknown[]) => { countStatement(sql); return original(...params); };
  }
  return statement;
};
const exec = Reflect.get(prototype, "exec") as (this: DatabaseSync, sql: string) => unknown;
prototype.exec = function (this: DatabaseSync, sql: string) { executions.control += 1; return exec.call(this, sql); };

let nowMs = arrivalMs(1);
const clock = { now: () => nowMs };
const summaries: OperationSummary[] = [];
const core = new InstallationCore(
  { sql: nodeSqlScopes(new DatabaseSync(":memory:")), clock, scheduler: { pending: async () => null, at: async () => {} }, operations: { invocation: () => {}, operation: summary => { summaries.push(summary); } }, probesServices: false },
  { projects: () => "[]", deploymentsEnabled: () => false }
);
core.initialize();
const created = await core.createHost("bench");
if (!created.ok) throw new Error(created.message);
const { hostId, token } = created.value;

async function ingest(batch: number): Promise<void> {
  nowMs = arrivalMs(batch * 2 + 1);
  const body = encodeFrame({ ...BATCH, hostId, samples: [sampleAt(TEMPLATE, batch * 2), sampleAt(TEMPLATE, batch * 2 + 1)] });
  const response = await core.fetch(new Request("https://stats.local/ingest", { method: "POST", headers: { authorization: `Bearer ${token}`, "content-type": "application/vnd.stats.ingest.v2" }, body }));
  await response.arrayBuffer();
  if (response.status !== 200) throw new Error(`frame ${batch} answered ${response.status}`);
}

for (let batch = 0; batch < WARMUP; batch += 1) await ingest(batch);
const measuredFrom = summaries.length;
executions = { statements: 0, meter: 0, control: 0 };
prepares = 0;
for (let batch = WARMUP; batch < WARMUP + FRAMES; batch += 1) await ingest(batch);
const perFrame = (count: number): number => Number((count / FRAMES).toFixed(2));
const frames = { frames: FRAMES, prepares: perFrame(prepares), executions: perFrame(executions.statements + executions.meter + executions.control), statements: perFrame(executions.statements), totalChangesReads: perFrame(executions.meter), transactionControl: perFrame(executions.control) };
const ingested = summaries.slice(measuredFrom);

const retention: OperationSummary[] = [];
for (const days of [3, 8, 31]) {
  nowMs = arrivalMs(1) + days * DAY_MS;
  const before = summaries.length;
  await core.alarm();
  retention.push(...summaries.slice(before).filter(summary => summary.operation === "cleanup.retention"));
}
const digest = createHash("sha256").update(JSON.stringify(summaries)).digest("hex");
process.stdout.write(`${JSON.stringify({ frames, ingestFrameRows: ingested[0]?.rows, ingestRowsDistinct: [...new Set(ingested.map(summary => JSON.stringify(summary.rows)))], cleanupRetention: retention.map(summary => ({ rows: summary.rows, work: (summary as { work?: unknown }).work })), operations: summaries.length, digest })}\n`);
