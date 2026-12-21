import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { DatabaseSync } from "node:sqlite";
import { test } from "node:test";
import { ingestExternal, initializeStore } from "../../cloudflare/src/observe/core/store.ts";
import { receiveEvents } from "../../cloudflare/src/observe/ingest/failures.ts";
import type { IntervalFrame } from "../../cloudflare/src/observe/ingest/model.ts";
import { wrap } from "../../cloudflare/test/observe/support.ts";

const root = fileURLToPath(new URL("../..", import.meta.url)).replace(/\/$/u, "");
const drop = join(root, "deploy/native/drop-frame-digests.mjs");
const AT = Date.UTC(2026, 11, 20, 12);
const DIGEST_OBJECTS = ["observe_frame_digest_delete", "observe_frame_digest_insert", "observe_frame_digests"];

const frame = (sequence: number): IntervalFrame => ({
  schemaVersion: 1, producer: { id: "p", startedAtMs: AT }, sequence, fromMs: AT + sequence * 60_000, toMs: AT + (sequence + 1) * 60_000, final: false,
  totals: { recorded: 4, failed: 1, invalid: 0, sampledOut: 0, eventsDropped: 0 },
  series: [{ release: "r", operation: "registry.request", outcome: "ok", count: 4, kept: 1, durationMsSum: 40, durationMsMax: 20, buckets: [[10, 4]], work: {} }],
  overflow: { series: 0, count: 0, failed: 0 }
});

async function createStore(path: string): Promise<void> {
  const db = new DatabaseSync(path);
  const store = wrap(db);
  initializeStore(store);
  const service = "svc";
  assert.equal(ingestExternal(store, service, await receiveEvents(service, []), AT + 3_600_000, [frame(1), frame(2)]).ok, true);
  db.close();
}

function objects(path: string): string[] {
  const db = new DatabaseSync(path, { readOnly: true });
  try {
    return (db.prepare("SELECT name FROM sqlite_master WHERE name LIKE 'observe_frame_digest%' ORDER BY name").all() as { name: string }[]).map(row => row.name);
  } finally { db.close(); }
}

function count(path: string, table: string): number {
  const db = new DatabaseSync(path, { readOnly: true });
  try { return Number((db.prepare(`SELECT count(*) AS n FROM ${table}`).get() as { n: number | bigint }).n); } finally { db.close(); }
}

async function fixture(t: { after(fn: () => void): void }): Promise<{ directory: string; data: string; stores: string[] }> {
  const scratch = join(root, ".work/tmp");
  mkdirSync(scratch, { recursive: true });
  const directory = mkdtempSync(join(scratch, "rollback-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const data = join(directory, "data");
  mkdirSync(join(data, "stats.sqlite.observe"), { recursive: true });
  const stores = ["stuff", "stats"].map(name => join(data, "stats.sqlite.observe", `${name}.sqlite`));
  for (const store of stores) await createStore(store);
  const installation = new DatabaseSync(join(data, "stats.sqlite"));
  installation.exec("CREATE TABLE hosts (host_id TEXT PRIMARY KEY)");
  installation.close();
  return { directory, data, stores };
}

const runDrop = (data: string) => spawnSync(process.execPath, [drop], { encoding: "utf8", env: { ...process.env, STATS_DATA_DIR: data } });

test("drops both digest triggers and the table from every observation store and keeps the frames", async t => {
  const { data, stores } = await fixture(t);
  for (const store of stores) { assert.deepEqual(objects(store), DIGEST_OBJECTS); assert.equal(count(store, "observe_frame_digests"), 2); }
  const result = runDrop(data);
  assert.equal(result.status, 0, result.stderr);
  const reports = result.stdout.trim().split("\n").map(line => JSON.parse(line) as { store: string; dropped: string[] });
  assert.deepEqual(reports.map(report => report.store.slice(data.length + 1)), ["stats.sqlite", "stats.sqlite.observe/stats.sqlite", "stats.sqlite.observe/stuff.sqlite"]);
  assert.deepEqual(reports.map(report => report.dropped), [[], DIGEST_OBJECTS, DIGEST_OBJECTS]);
  for (const store of stores) { assert.deepEqual(objects(store), []); assert.equal(count(store, "observe_interval_frames"), 2); }
  const again = runDrop(data);
  assert.equal(again.status, 0, again.stderr);
  assert.deepEqual(again.stdout.trim().split("\n").map(line => (JSON.parse(line) as { dropped: string[] }).dropped), [[], [], []]);
});

test("the current release rebuilds the digests from the stored frames at its first open", async t => {
  const { data, stores } = await fixture(t);
  assert.equal(runDrop(data).status, 0);
  const db = new DatabaseSync(stores[0]!);
  initializeStore(wrap(db));
  db.close();
  assert.deepEqual(objects(stores[0]!), DIGEST_OBJECTS);
  assert.equal(count(stores[0]!, "observe_frame_digests"), 2);
});

test("refuses while a store is in use and drops nothing from any store", async t => {
  const { data, stores } = await fixture(t);
  const holder = new DatabaseSync(stores[1]!);
  holder.exec("PRAGMA locking_mode = EXCLUSIVE; BEGIN IMMEDIATE");
  t.after(() => holder.close());
  const result = runDrop(data);
  assert.equal(result.status, 2);
  assert.match(result.stderr, /observe\/stats\.sqlite is in use; stop the server first/u);
  assert.deepEqual(objects(stores[0]!), DIGEST_OBJECTS);
});

const jaq = spawnSync("sh", ["-c", "command -v jaq"], { encoding: "utf8" }).stdout.trim();
const COMMIT = "0123456789abcdef0123456789abcdef01234567";
const LOG_FUNCTION = `log() { name=$1; shift; { printf '%s' "$name"; for arg; do printf ' [%s]' "$arg"; done; printf '\\n'; } >> "$STUB_LOG"; }\n`;

const live = "cafe00000001";
const previous = "b55d8838237c";
const status = (fields: Record<string, unknown> = {}): string => JSON.stringify({
  release: live, healthy: true, rollback_to: previous, recorded_releases: [previous, live, "3121f2890777"], in_progress: null, ...fields
});

interface RollbackOptions {
  readonly args?: readonly string[];
  readonly status?: string;
  readonly statusStopped?: string;
  readonly statusAfter?: string;
  readonly failRollback?: number;
  readonly ancestor?: boolean;
  readonly known?: boolean;
  readonly hold?: boolean;
}

async function rollback(t: { after(fn: () => void): void }, options: RollbackOptions = {}) {
  const { directory, data, stores } = await fixture(t);
  const tree = join(directory, "tree");
  const bin = join(directory, "bin");
  const iacRoot = join(directory, "iac");
  const log = join(directory, "calls");
  for (const path of [join(tree, "deploy/native"), bin, join(iacRoot, "bin")]) mkdirSync(path, { recursive: true });
  for (const name of ["deploy.sh", "guest-ssh.sh", "drop-frame-digests.mjs"]) copyFileSync(join(root, "deploy/native", name), join(tree, "deploy/native", name));
  writeFileSync(log, "");
  const stub = (path: string, body: string): void => writeFileSync(path, `#!/bin/sh\n${LOG_FUNCTION}${body}\n`, { mode: 0o755 });
  stub(join(bin, "git"), [
    'case "$*" in',
    '  "rev-parse --show-toplevel") printf \'%s\\n\' "$STUB_ROOT" ;;',
    '  "rev-parse --verify --quiet "*) log git "$@"; [ -n "${STUB_KNOWN:-}" ] || exit 1; printf \'%s\\n\' "$STUB_COMMIT" ;;',
    '  "merge-base --is-ancestor "*) log git "$@"; [ -n "${STUB_ANCESTOR:-}" ] ;;',
    '  *) echo "unexpected git $*" >&2; exit 1 ;;',
    'esac',
  ].join("\n"));
  stub(join(bin, "rc-service"), 'log rc-service "$@"\n[ "$2" != stop ] || : > "$STUB_LOG.stopped"');
  stub(join(bin, "doas"), 'shift 2; exec "$@"');
  stub(join(iacRoot, "bin/iac"), [
    'log iac "$@"',
    'case "$1" in',
    '  status)',
    '    if [ -f "$STUB_LOG.rolled" ]; then printf \'%s\\n\' "${STUB_STATUS_AFTER:-$STUB_STATUS}"',
    '    elif [ -f "$STUB_LOG.stopped" ]; then printf \'%s\\n\' "${STUB_STATUS_STOPPED:-$STUB_STATUS}"',
    '    else printf \'%s\\n\' "$STUB_STATUS"; fi ;;',
    '  rollback)',
    '    : > "$STUB_LOG.rolled"',
    '    if [ -n "${STUB_FAIL_ROLLBACK:-}" ]; then echo "simulated iac refusal" >&2; exit "$STUB_FAIL_ROLLBACK"; fi ;;',
    '  stats-guest) sh -c "${2#--guest-command=}" ;;',
    'esac',
  ].join("\n"));
  const holder = options.hold === true ? new DatabaseSync(stores[0]!) : undefined;
  holder?.exec("PRAGMA locking_mode = EXCLUSIVE; BEGIN IMMEDIATE");
  const result = spawnSync("sh", [join(tree, "deploy/native/deploy.sh"), ...(options.args ?? ["--rollback"])], {
    cwd: tree,
    encoding: "utf8",
    env: {
      ...process.env,
      PATH: `${bin}:${dirname(process.execPath)}:/usr/bin:/bin:${dirname(jaq)}`,
      IAC_ROOT: iacRoot,
      STUB_ROOT: tree,
      STUB_COMMIT: COMMIT,
      STUB_LOG: log,
      STUB_STATUS: options.status ?? status(),
      STUB_STATUS_STOPPED: options.statusStopped ?? status({ healthy: false }),
      STATS_GUEST_DATA_DIR: data,
      ...(options.statusAfter === undefined ? {} : { STUB_STATUS_AFTER: options.statusAfter }),
      ...(options.failRollback === undefined ? {} : { STUB_FAIL_ROLLBACK: String(options.failRollback) }),
      ...(options.ancestor === true ? { STUB_ANCESTOR: "1" } : {}),
      ...(options.known === false ? {} : { STUB_KNOWN: "1" }),
    },
  });
  holder?.close();
  const calls = readFileSync(log, "utf8").trim().split("\n").filter(Boolean).map(line => line.replace(/^iac \[stats-guest\] \[--guest-command=.*\]$/u, match => match.includes("rc-service") ? "guest rc-service" : "guest drop"));
  return { result, calls, stores };
}

const STATUS_CALL = "iac [status] [stats:production] [--json]";
const ROLLBACK_CALL = `iac [rollback] [stats:production] [${previous}] [--yes]`;

test("rollback to a release that predates digests stops the receiver, drops them, then runs iac rollback", async t => {
  const { result, calls, stores } = await rollback(t);
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(calls, [
    STATUS_CALL,
    `git [rev-parse] [--verify] [--quiet] [${previous}^{commit}]`,
    "git [merge-base] [--is-ancestor] [722d6e1b25f12d2dad63d82f063c55a1358efe68] [" + COMMIT + "]",
    "guest rc-service",
    "rc-service [stats-node.main] [stop]",
    "guest drop",
    ROLLBACK_CALL,
  ]);
  for (const store of stores) assert.deepEqual(objects(store), []);
});

test("rollback to a release that keeps digests changes no store", async t => {
  const { result, calls, stores } = await rollback(t, { ancestor: true });
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(calls.filter(line => line.startsWith("guest") || line.startsWith("rc-service")), []);
  assert.equal(calls.at(-1), ROLLBACK_CALL);
  for (const store of stores) assert.deepEqual(objects(store), DIGEST_OBJECTS);
});

test("a named release is read from the status, normalized to the bare id iac uses, and one the repository does not know counts as older", async t => {
  const { result, calls, stores } = await rollback(t, { args: ["--rollback", "stats-node-3121f2890777"], known: false });
  assert.equal(result.status, 0, result.stderr);
  assert.equal(calls[0], STATUS_CALL);
  assert.equal(calls.filter(line => line.startsWith("iac [status]")).length, 1);
  assert.equal(calls.some(line => line.includes("merge-base")), false);
  assert.equal(calls.at(-1), "iac [rollback] [stats:production] [3121f2890777] [--yes]");
  for (const store of stores) assert.deepEqual(objects(store), []);
});

const refusals: readonly { name: string; options: RollbackOptions; message: RegExp; code: number }[] = [
  { name: "iac reports no previous release", options: { status: status({ rollback_to: null }) }, message: /no verified previous release/u, code: 1 },
  { name: "the named release has no verified record", options: { args: ["--rollback", "aaaaaaaaaaaa"] }, message: /no verified record of release aaaaaaaaaaaa/u, code: 1 },
  { name: "the target is the live release", options: { args: ["--rollback", live] }, message: /already the live release/u, code: 1 },
  { name: "the live release is named with its health prefix", options: { args: ["--rollback", `stats-node-${live}`] }, message: /already the live release/u, code: 1 },
  { name: "iac reports an interrupted run", options: { status: status({ in_progress: { run: "r1", steps: ["locked"] } }) }, message: /interrupted run/u, code: 1 },
  { name: "the release is not 12 hex characters", options: { args: ["--rollback", "b55d88"] }, message: /invalid release/u, code: 2 },
  { name: "the release has capitals", options: { args: ["--rollback", "B55D8838237C"] }, message: /invalid release/u, code: 2 },
  { name: "the release starts with a dash", options: { args: ["--rollback", "-b55d8838237"] }, message: /invalid release/u, code: 2 },
  { name: "the release has shell syntax", options: { args: ["--rollback", "a b;c"] }, message: /invalid release/u, code: 2 },
];
for (const { name, options, message, code } of refusals) {
  test(`a refused precondition stops nothing and drops nothing: ${name}`, async t => {
    const { result, calls, stores } = await rollback(t, options);
    assert.equal(result.status, code, result.stderr);
    assert.match(result.stderr, message);
    assert.deepEqual(calls, [STATUS_CALL]);
    for (const store of stores) assert.deepEqual(objects(store), DIGEST_OBJECTS);
  });
}

test("an unreadable iac status stops nothing", async t => {
  const { result, calls, stores } = await rollback(t, { status: "not json" });
  assert.notEqual(result.status, 0);
  assert.deepEqual(calls, [STATUS_CALL]);
  for (const store of stores) assert.deepEqual(objects(store), DIGEST_OBJECTS);
});

test("a refusal by iac after the digests were dropped restarts the receiver and exits with iac's status", async t => {
  const { result, calls, stores } = await rollback(t, { failRollback: 4, statusAfter: status({ healthy: false }) });
  assert.equal(result.status, 4);
  assert.deepEqual(calls.slice(-4), [ROLLBACK_CALL, STATUS_CALL, "guest rc-service", "rc-service [stats-node.main] [start]"]);
  assert.match(result.stderr, /iac rollback exited 4/u);
  assert.match(result.stderr, /checking iac status \(up to ~5 min\)/u);
  assert.match(result.stderr, /started again/u);
  for (const store of stores) assert.deepEqual(objects(store), []);
});

test("after a refusal by iac the receiver is checked first and restarted even when iac calls it healthy, but not with an interrupted run", async t => {
  const interrupted = await rollback(t, { failRollback: 4, statusAfter: status({ healthy: false, in_progress: { run: "r1", steps: ["stopped"] } }) });
  assert.equal(interrupted.result.status, 4);
  assert.equal(interrupted.calls.some(line => line === "rc-service [stats-node.main] [start]"), false);
  assert.match(interrupted.result.stderr, /checking iac status \(up to ~5 min\)/u);
  assert.match(interrupted.result.stderr, /interrupted run/u);
  assert.match(interrupted.result.stderr, /iac settle stats:production/u);
  const healthy = await rollback(t, { failRollback: 4, statusAfter: status() });
  assert.equal(healthy.result.status, 4);
  assert.equal(healthy.calls.at(-1), "rc-service [stats-node.main] [start]");
});

test("a refusal by iac for a release that keeps digests never touches the receiver", async t => {
  const { result, calls, stores } = await rollback(t, { ancestor: true, failRollback: 4 });
  assert.equal(result.status, 4);
  assert.deepEqual(calls.filter(line => line.startsWith("guest") || line.startsWith("rc-service")), []);
  assert.match(result.stderr, /stores were not changed/u);
  for (const store of stores) assert.deepEqual(objects(store), DIGEST_OBJECTS);
});

test("a store that stays in use stops the rollback before iac rolls back and starts the receiver again without reading iac status", async t => {
  const { result, calls, stores } = await rollback(t, { hold: true });
  assert.equal(result.status, 1);
  assert.match(result.stderr, /is in use; stop the server first/u);
  assert.match(result.stderr, /iac rollback did not run/u);
  assert.equal(calls.some(line => line.startsWith("iac [rollback]")), false);
  assert.deepEqual(calls.slice(-3), ["guest drop", "guest rc-service", "rc-service [stats-node.main] [start]"]);
  for (const store of stores) assert.deepEqual(objects(store), DIGEST_OBJECTS);
});
