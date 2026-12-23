import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer, type AddressInfo, type Socket } from "node:net";
import { join, resolve } from "node:path";
import { test } from "node:test";
import { createProducer } from "../../../packages/producer/src/index.ts";
import { decodeBatch } from "../../src/observe/ingest/codec.ts";
import { LOGIN } from "../cli/node-server.ts";
import { startLocalNode } from "../support/local-node.ts";
import { xshRuntimes, type XshRuntime } from "../support/xsh-runtime.ts";

const ROOT = resolve(import.meta.dirname, "../../..");
const PACKAGE = join(ROOT, "packages/xsh-producer");
const HOST = "h_0123456789abcdef0123456789abcdef";
const TOKEN = "tok-4f9c2e7a-SECRET";
const DAY_MS = 86_400_000;

mkdirSync(join(ROOT, ".work/tmp"), { recursive: true });
const scratch = mkdtempSync(join(ROOT, ".work/tmp/xsh-producer-"));
process.once("exit", () => rmSync(scratch, { recursive: true, force: true }));
const env = { PATH: process.env["PATH"] ?? "", HOME: scratch, TMPDIR: scratch };
const runtimes = await xshRuntimes();

interface Operation {
  readonly id: string;
  readonly ended_ms: number;
  readonly name: string;
  readonly outcome: string;
  readonly duration_ms: number;
  readonly work: Readonly<Record<string, number>>;
  readonly release: string;
  readonly error_code: string | null;
}
interface Event { readonly id: string; readonly json: string; }
interface Told { readonly ids: readonly string[]; readonly answer: string; readonly accepted: number | null; readonly duplicate: number | null; readonly code: string | null; readonly id: string | null; }
interface Output { readonly configured: boolean; readonly made: readonly { readonly event: Event | null; readonly code: string | null }[]; readonly answers: readonly Told[]; }
interface Settings { readonly endpoint: string; readonly service: string; readonly host: string; readonly token: string; }

let files = 0;
function configure(settings: Settings): string {
  const path = join(scratch, `config-${files += 1}.json`);
  writeFileSync(path, JSON.stringify(settings), { mode: 0o600 });
  return path;
}

async function drive(runtime: XshRuntime, config: string, input: { readonly nowMs?: number; readonly deadlineMs?: number; readonly operations?: readonly Operation[]; readonly events?: readonly Event[] }): Promise<Output> {
  const path = join(scratch, `input-${files += 1}.json`);
  writeFileSync(path, JSON.stringify({ now_ms: input.nowMs ?? null, deadline_ms: input.deadlineMs ?? 5000, operations: input.operations ?? [], events: input.events ?? [] }));
  const child = spawn(runtime.xsh, [join(PACKAGE, "e2e/drive.xsh"), "--", config, path], { env, stdio: ["ignore", "pipe", "pipe"] });
  let stdout = "";
  let stderr = "";
  child.stdout.on("data", chunk => { stdout += String(chunk); });
  child.stderr.on("data", chunk => { stderr += String(chunk); });
  const code = await new Promise(done => child.once("close", done));
  assert.equal(code, 0, stderr);
  return JSON.parse(stdout) as Output;
}

function operation(changes: Partial<Operation> = {}): Operation {
  return { id: "e1", ended_ms: Date.now() - 1000, name: "job.run", outcome: "ok", duration_ms: 5, work: { bytes: 1 }, release: "r1", error_code: null, ...changes };
}

async function build(runtime: XshRuntime, config: string, operations: readonly Operation[], nowMs?: number): Promise<Event[]> {
  const { made } = await drive(runtime, config, { operations, ...(nowMs === undefined ? {} : { nowMs }) });
  return made.map(({ event, code }) => { assert.ok(event !== null, `refused: ${code}`); return event; });
}

/** Valid and invalid values of every field, one or two fields away from a valid operation. */
function corpus(nowMs: number): Operation[] {
  const label = (length: number) => "a".repeat(length);
  const choices: { readonly [K in keyof Operation]: readonly Operation[K][] } = {
    id: ["E.1:2_3-4", label(64), label(65), "", "-a", "a b", "a\n", "é"],
    ended_ms: [nowMs, nowMs + 300_000, nowMs + 300_001, nowMs - 7 * DAY_MS, nowMs - 7 * DAY_MS + 1, 0, -1],
    name: ["note.Save_2-x", label(64), label(65), "", "Job", "1job", "job run", "job\n", "jöb"],
    outcome: ["failed", "timed_out", "output_limit", "ok-2", label(32), label(33), "", "OK", "a.b"],
    duration_ms: [0, DAY_MS, DAY_MS + 1, -1],
    work: [{}, { bytes: 0, a_1: 1_000_000_000_000 }, { bytes: 1_000_000_000_001 }, { bytes: -1 }, { Bytes: 1 }, { "a-b": 1 }, { [label(32)]: 1 }, { [label(33)]: 1 },
      Object.fromEntries(Array.from({ length: 16 }, (_, index) => [`k${index}`, index])), Object.fromEntries(Array.from({ length: 17 }, (_, index) => [`k${index}`, index]))],
    release: ["1.0+b:2", label(64), label(65), "", "+1", "r 1", "r\n"],
    error_code: ["exit.nonzero", "a-b_c.9", label(64), label(65), "", "Exit", "9a", "a b", "é"]
  };
  const base = operation({ id: "base", ended_ms: nowMs - 1000 });
  const single = Object.entries(choices).flatMap(([key, values]) => values.map(value => ({ ...base, [key]: value })));
  const failed = single.map(made => ({ ...made, outcome: made.outcome === "ok" ? "failed" : made.outcome, error_code: made.error_code ?? "exit.nonzero" }));
  return [base, ...single, ...failed];
}

/** What the TypeScript producer puts on the wire for one operation, or null when it drops it. */
async function typescript(made: Operation, nowMs: number): Promise<Record<string, unknown> | null> {
  const bodies: string[] = [];
  const producer = createProducer({
    endpoint: "https://stats.test", service: "tansu", token: TOKEN, release: "unused", host: HOST, now: () => nowMs,
    fetch: async (_input, init) => { bodies.push(init!.body as string); return new Response('{"accepted":1,"duplicate":0}'); }
  });
  producer.record({
    eventId: made.id, atMs: made.ended_ms, operation: made.name, outcome: made.outcome, durationMs: made.duration_ms, work: made.work, release: made.release,
    ...(made.error_code === null ? {} : { errorCode: made.error_code })
  });
  await producer.shutdown();
  if (bodies.length === 0) return null;
  const event = (JSON.parse(bodies[0]!) as { events: Record<string, unknown>[] }).events[0]!;
  delete event["delivery"];
  return event;
}

function wire(made: Operation): string {
  return JSON.stringify({ events: [{
    schemaVersion: 1, eventId: made.id, atMs: made.ended_ms, operation: made.name, outcome: made.outcome, durationMs: made.duration_ms, work: made.work, release: made.release,
    service: "tansu", host: HOST, ...(made.error_code === null ? {} : { error: { code: made.error_code } })
  }] });
}

for (const runtime of runtimes) {
  const name = `on the XSH release of ${runtime.consumer}`;
  const offline = configure({ endpoint: "https://stats.test", service: "tansu", host: HOST, token: TOKEN });

  await test(`the XSH producer checks and its own tests pass ${name}`, () => {
    for (const args of [["check", "."], ["fmt", "--check", "."], ["test"]]) {
      const ran = spawnSync(runtime.xsht, args, { cwd: PACKAGE, env, encoding: "utf8" });
      assert.equal(ran.status, 0, ran.stdout + ran.stderr);
      if (args[0] === "test") assert.match(ran.stdout + ran.stderr, /test result: ok\. [1-9]\d* passed; 0 failed; 0 skipped/u);
    }
  });

  await test(`the README's copy and its check work in a consumer ${name}`, () => {
    const consumer = mkdtempSync(join(scratch, "consumer-"));
    mkdirSync(join(consumer, "lib"));
    mkdirSync(join(consumer, "tests"));
    const readme = readFileSync(join(PACKAGE, "README.md"), "utf8");
    const block = (language: string): string => new RegExp(`^\`{3}${language}\\n([\\s\\S]*?)^\`{3}$`, "mu").exec(readme)![1]!;
    writeFileSync(join(consumer, "tests/pin_test.xsh"), block("xsh"));
    const copied = spawnSync("sh", ["-euc", block("sh")], { cwd: consumer, env: { ...env, STATS: ROOT }, encoding: "utf8" });
    assert.equal(copied.status, 0, copied.stderr);
    const check = () => spawnSync(runtime.xsht, ["test"], { cwd: consumer, env, encoding: "utf8" });
    const intact = check();
    assert.equal(intact.status, 0, intact.stdout + intact.stderr);
    writeFileSync(join(consumer, "lib/stats_producer.xsh"), "\n", { flag: "a" });
    const edited = check();
    assert.equal(edited.status, 1);
    assert.match(edited.stdout + edited.stderr, /copy lib\/stats_producer\.xsh from Stats again/u);
  });

  await test(`the XSH producer accepts and refuses what the TypeScript producer and the receiver do ${name}`, async () => {
    const nowMs = 1_793_966_400_000;
    const operations = corpus(nowMs);
    const { made } = await drive(runtime, offline, { nowMs, operations });
    assert.equal(made.length, operations.length);
    let accepted = 0;
    for (const [index, { event, code }] of made.entries()) {
      const input = operations[index]!;
      const received = decodeBatch(wire(input), { service: "tansu", nowMs });
      assert.equal(code, received.ok ? null : received.code, JSON.stringify(input));
      const other = await typescript(input, nowMs);
      // The TypeScript producer leaves the time window to the receiver.
      if (code !== "expired_event" && code !== "future_event") assert.equal(event === null, other === null, JSON.stringify(input));
      if (event === null) continue;
      accepted += 1;
      assert.equal(event.id, input.id);
      assert.deepEqual(JSON.parse(event.json), other);
    }
    assert.ok(accepted > 30 && operations.length - accepted > 60, `${accepted} of ${operations.length} accepted`);
  });

  await test(`a real receiver stores, recognizes and refuses XSH events ${name}`, async () => {
    const local = await startLocalNode(join(scratch, `state-${runtime.revision}`));
    try {
      const admin = { "content-type": "application/json", "tailscale-user-login": LOGIN };
      const created = await fetch(`${local.ingestOrigin}/api/v1/admin/services`, { method: "POST", headers: admin, body: JSON.stringify({ name: "boxes", hostIds: [local.hostId], healthUrl: `${local.healthUrl}?service=boxes` }) });
      assert.equal(created.status, 201);
      const { ingestToken } = await created.json() as { ingestToken: string };
      const settings = { endpoint: local.ingestOrigin, service: "boxes", host: local.hostId, token: ingestToken };
      const config = configure(settings);
      const send = async (events: readonly Event[], from = config) => (await drive(runtime, from, { events })).answers;
      const stored = async () => {
        const response = await fetch(`${local.ingestOrigin}/api/observe/boxes/external/telemetry`, { headers: admin });
        assert.equal(response.status, 200);
        return (await response.json() as { totals: { events: number } | null }).totals?.events ?? 0;
      };
      const told = { accepted: null, duplicate: null, code: null, id: null };

      const [first, second] = await build(runtime, config, [operation({ id: "job-1", work: { b: 2, a: 1 } }), operation({ id: "job-2", outcome: "failed", error_code: "exit.nonzero" })]);
      assert.deepEqual(await send([first!, second!]), [{ ...told, ids: ["job-1", "job-2"], answer: "acknowledged", accepted: 2, duplicate: 0 }]);
      assert.deepEqual(await send([first!, second!]), [{ ...told, ids: ["job-1", "job-2"], answer: "acknowledged", accepted: 0, duplicate: 2 }]);
      assert.equal(await stored(), 2);
      const producers = await fetch(`${local.ingestOrigin}/api/observe/boxes/external/producers`, { headers: admin });
      const version = /name: "stats-xsh", version: "([^"]+)"/u.exec(readFileSync(join(PACKAGE, "stats_producer.xsh"), "utf8"))![1];
      assert.deepEqual((await producers.json() as { producers: { name: string; version: string }[] }).producers.map(seen => [seen.name, seen.version]), [["stats-xsh", version]]);

      const [changed, third] = await build(runtime, config, [operation({ id: "job-1", duration_ms: 6 }), operation({ id: "job-3" })]);
      assert.deepEqual(await send([changed!]), [{ ...told, ids: ["job-1"], answer: "conflict", code: "event_conflict", id: "job-1" }]);
      assert.deepEqual(await send([changed!, third!]), [{ ...told, ids: ["job-1", "job-3"], answer: "conflict", code: "event_conflict" }]);

      // Built in time, sent eight days after the operation ended: it takes the whole batch with it until it is sent alone.
      const eightDaysAgo = Date.now() - 8 * DAY_MS;
      const [old] = await build(runtime, config, [operation({ id: "job-0", ended_ms: eightDaysAgo })], eightDaysAgo);
      assert.deepEqual(await send([old!, third!]), [{ ...told, ids: ["job-0", "job-3"], answer: "refused", code: "expired_event" }]);
      assert.equal(await stored(), 2, "a refused batch stores nothing");
      assert.deepEqual(await send([old!]), [{ ...told, ids: ["job-0"], answer: "refused", code: "expired_event", id: "job-0" }]);
      assert.deepEqual(await send([third!]), [{ ...told, ids: ["job-3"], answer: "acknowledged", accepted: 1, duplicate: 0 }]);

      assert.deepEqual(await send([{ id: "bad", json: third!.json.replace("job.run", "Job Run") }]), [{ ...told, ids: ["bad"], answer: "refused", code: "invalid_operation", id: "bad" }]);
      assert.deepEqual(await send([third!], configure({ ...settings, token: TOKEN })), [{ ...told, ids: ["job-3"], answer: "misconfigured", code: "unauthorized" }]);
      assert.deepEqual(await send([third!], configure({ ...settings, service: "other" })), [{ ...told, ids: ["job-3"], answer: "misconfigured", code: "unauthorized" }]);
      assert.equal(await stored(), 3);
    } finally {
      await local.close();
    }
  });

  await test(`a receiver that is down or never finishes answering is uncertain within the deadline ${name}`, async () => {
    const sockets = new Set<Socket>();
    const timers = new Set<ReturnType<typeof setInterval>>();
    const listen = async (connected: (socket: Socket) => void) => {
      const server = createServer(socket => { sockets.add(socket); socket.on("error", () => {}); connected(socket); });
      await new Promise<void>(done => server.listen(0, "127.0.0.1", done));
      return { server, endpoint: `http://127.0.0.1:${(server.address() as AddressInfo).port}` };
    };
    const silent = await listen(() => {});
    const trickling = await listen(socket => {
      socket.once("data", () => {
        socket.write("HTTP/1.1 200 OK\r\nContent-Length: 4000\r\n\r\n");
        timers.add(setInterval(() => socket.write(" "), 50));
      });
    });
    const down = await listen(() => {});
    await new Promise(done => down.server.close(done));
    try {
      const [event] = await build(runtime, offline, [operation()]);
      for (const [endpoint, code] of [[silent.endpoint, "timeout"], [trickling.endpoint, "timeout"], [down.endpoint, "connect"]] as const) {
        const startedMs = performance.now();
        const { answers } = await drive(runtime, configure({ endpoint, service: "tansu", host: HOST, token: TOKEN }), { events: [event!], deadlineMs: 500 });
        const tookMs = performance.now() - startedMs;
        assert.deepEqual(answers.map(told => [told.answer, told.code]), [["uncertain", code]]);
        assert.ok(tookMs < 5000, `${code} took ${tookMs} ms with a deadline of 500 ms`);
      }
    } finally {
      for (const timer of timers) clearInterval(timer);
      for (const socket of sockets) socket.destroy();
      silent.server.close();
      trickling.server.close();
    }
  });

  await test(`without a configuration file nothing is built or sent ${name}`, async () => {
    assert.deepEqual(await drive(runtime, join(scratch, "absent.json"), { operations: [operation()] }), { configured: false });
  });
}
