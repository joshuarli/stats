import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import test from "node:test";
import { RETENTION_MS } from "../../src/observe/core/limits.ts";
import { createObserveService } from "../../src/observe/core/service.ts";
import { decodeBatch, encodeBatch } from "../../src/observe/ingest/codec.ts";
import { decodeExternalProducers } from "../../src/observe/client/decode.ts";
import { handleApi } from "../../src/observe/http/api.ts";
import { database } from "./support.ts";

const FIXTURES = resolve(import.meta.dirname, "../../../fixtures/observe-ingest");
const BATCH_PATH = "/ingest/observe/v1/batches";
const SERVICE = "tansu";
const NOW_MS = (JSON.parse(readFileSync(join(FIXTURES, "manifest.json"), "utf8")) as { nowMs: number }).nowMs;
const OPTIONS = { service: SERVICE, nowMs: NOW_MS };
const plain = readFileSync(join(FIXTURES, "golden.json"), "utf8").trim();
const named = readFileSync(join(FIXTURES, "golden-producer.json"), "utf8").trim();
const events = (JSON.parse(plain) as { events: Record<string, unknown>[] }).events;

function body(producer: unknown, eventId: string): string {
  return JSON.stringify({ events: [{ ...events[0], eventId }], ...(producer === undefined ? {} : { producer }) });
}

function post(text: string): Request {
  return new Request(`https://observe.test${BATCH_PATH}`, { method: "POST", headers: { "content-type": "application/json" }, body: text });
}

await test("a batch's producer package decodes to its canonical encoding and is optional", () => {
  const decoded = decodeBatch(named, OPTIONS);
  assert.ok(decoded.ok);
  assert.deepEqual(decoded.batch.producer, { name: "stats-producer", version: "0.4.0" });
  assert.equal(encodeBatch(decoded.batch), named);
  const older = decodeBatch(plain, OPTIONS);
  assert.ok(older.ok);
  assert.equal(older.batch.producer, undefined);
  assert.equal(encodeBatch(older.batch), plain);
  const scoped = decodeBatch(body({ name: "@stats/producer", version: "0.4.0-rc.1+build.5" }, "scoped-1"), OPTIONS);
  assert.ok(scoped.ok);
  assert.deepEqual(scoped.batch.producer, { name: "@stats/producer", version: "0.4.0-rc.1+build.5" });
});

await test("a malformed producer package rejects the whole batch as invalid_producer", () => {
  const bad: [string, unknown][] = [
    ["not an object", "stats-producer"],
    ["an array", []],
    ["null", null],
    ["missing version", { name: "stats-producer" }],
    ["missing name", { version: "0.4.0" }],
    ["an extra field", { name: "stats-producer", version: "0.4.0", build: "x" }],
    ["a name with a space", { name: "stats producer", version: "0.4.0" }],
    ["an empty name", { name: "", version: "0.4.0" }],
    ["a version that starts with a letter", { name: "stats-producer", version: "v0.4.0" }],
    ["a numeric version", { name: "stats-producer", version: 4 }],
    ["an overlong version", { name: "stats-producer", version: `1.${"0".repeat(64)}` }]
  ];
  for (const [name, producer] of bad) {
    const decoded = decodeBatch(body(producer, "bad-1"), OPTIONS);
    assert.deepEqual(decoded.ok ? null : decoded.code, "invalid_producer", name);
  }
  const unknown = decodeBatch(JSON.stringify({ events: [{ ...events[0] }], extra: true }), OPTIONS);
  assert.deepEqual(unknown.ok ? null : unknown.code, "invalid_batch");
});

await test("a batch with events, producer and intervals decodes and re-encodes to the shared bytes", () => {
  const text = readFileSync(join(FIXTURES, "golden-producer-intervals.json"), "utf8").trim();
  const decoded = decodeBatch(text, OPTIONS);
  assert.ok(decoded.ok, decoded.ok ? "" : decoded.message);
  assert.deepEqual(decoded.batch.producer, { name: "stats-producer", version: "0.4.0" });
  assert.equal(decoded.batch.intervals?.length, 3);
  assert.equal(encodeBatch(decoded.batch), text);
});

await test("the receiver stores each producer package once per service and reads it back, unknown for older producers", async () => {
  let now = NOW_MS;
  const db = database();
  const store = createObserveService(db, { now: () => now, databaseBytes: () => 0 });
  const read = async (service: string) => decodeExternalProducers(await (await handleApi(new Request("https://observe.test/external/producers"), "/external/producers", store, service, now)).json());
  assert.deepEqual(await read(SERVICE), { producers: [] });

  const older = await handleApi(post(body(undefined, "older-1")), BATCH_PATH, store, SERVICE, now);
  assert.equal(older.status, 202);
  assert.deepEqual(await read(SERVICE), { producers: [] });

  const first = await handleApi(post(body({ name: "stats-producer", version: "0.3.0" }, "first-1")), BATCH_PATH, store, SERVICE, now);
  assert.equal(first.status, 202, await first.clone().text());
  assert.deepEqual(await read(SERVICE), { producers: [{ name: "stats-producer", version: "0.3.0", lastSeenAtMs: NOW_MS }] });

  now += 60_000;
  await handleApi(post(body({ name: "stats-producer", version: "0.3.0" }, "first-2")), BATCH_PATH, store, SERVICE, now);
  assert.equal((await read(SERVICE)).producers[0]!.lastSeenAtMs, NOW_MS, "a steady producer does not rewrite its row within five minutes");

  now += 5 * 60_000;
  await handleApi(post(body({ name: "stats-producer", version: "0.3.0" }, "first-3")), BATCH_PATH, store, SERVICE, now);
  assert.deepEqual((await read(SERVICE)).producers, [{ name: "stats-producer", version: "0.3.0", lastSeenAtMs: now }]);

  now += 1000;
  await handleApi(post(body({ name: "stats-producer", version: "0.4.0" }, "second-1")), BATCH_PATH, store, SERVICE, now);
  assert.deepEqual((await read(SERVICE)).producers.map(item => item.version), ["0.4.0", "0.3.0"]);
  assert.deepEqual(await read("other"), { producers: [] });

  const rejected = await handleApi(post(body({ name: "stats-producer" }, "bad-1")), BATCH_PATH, store, SERVICE, now);
  assert.equal(rejected.status, 400);
  assert.equal((await rejected.json() as { error: { code: string } }).error.code, "invalid_producer");

  const extra = await handleApi(new Request("https://observe.test/external/producers?x=1"), "/external/producers", store, SERVICE, now);
  assert.equal(extra.status, 400);
});

await test("versions last seen in the same window order the higher version first", async () => {
  const store = createObserveService(database(), { now: () => NOW_MS, databaseBytes: () => 0 });
  for (const version of ["0.10.0", "0.9.0", "0.10.0-rc.1", "0.9.10"]) {
    const response = await handleApi(post(body({ name: "stats-producer", version }, `tie-${version}`)), BATCH_PATH, store, SERVICE, NOW_MS);
    assert.equal(response.status, 202);
  }
  assert.deepEqual((await store.externalProducers(SERVICE)).producers.map(item => item.version), ["0.10.0", "0.10.0-rc.1", "0.9.10", "0.9.0"]);
});

await test("producer packages expire with retention and one service keeps at most sixteen", async () => {
  let now = NOW_MS;
  const db = database();
  const store = createObserveService(db, { now: () => now, databaseBytes: () => 0 });
  for (let index = 0; index < 20; index += 1) {
    now = NOW_MS + index * 1000;
    const response = await handleApi(post(body({ name: "stats-producer", version: `1.0.${index}` }, `cap-${index}`)), BATCH_PATH, store, SERVICE, now);
    assert.equal(response.status, 202);
  }
  const kept = (await store.externalProducers(SERVICE)).producers.map(item => item.version);
  assert.equal(kept.length, 16);
  assert.equal(kept[0], "1.0.19");
  assert.equal(kept.at(-1), "1.0.4");
  now = NOW_MS + 19_000 + RETENTION_MS + 1000;
  assert.deepEqual(await store.externalProducers(SERVICE), { producers: [] });
  store.cleanup();
  assert.deepEqual(db.rows("SELECT * FROM observe_external_producers"), []);
});
