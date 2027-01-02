// Records reference fixtures for the XSH receiver tests. Run from the repository
// root with the pinned Node runtime:
//   node packages/xsh-receiver/oracle/route_fixtures.mts
// The tests only read the generated files; they never run Node.
import { copyFileSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { encodeFrame } from "../../../cloudflare/src/ingest/encode.ts";
import { validateSample } from "../../../cloudflare/src/ingest/sample.ts";
import { InstallationCore } from "../../../cloudflare/src/core/installation/installation.ts";
import { migrate } from "../../../cloudflare/src/core/installation/schema.ts";
import { initializeMaintenance } from "../../../cloudflare/src/core/export/maintenance.ts";
import { nodeSqlScopes } from "../../../cloudflare/src/node/sql.ts";
import { tokenHash } from "../../../cloudflare/src/auth.ts";

const ROOT = process.cwd();
const OUT = join(ROOT, "packages/xsh-receiver/fixtures");
const NOW = 1793510460000;
const TOKEN = "nft_" + "a".repeat(43);
const DEPLOY = "nft_" + "b".repeat(43);
const INGEST = "nft_" + "c".repeat(43);
const H1 = "h_0123456789abcdef0123456789abcdef";
const H2 = "h_11111111111111111111111111111111";
const H3 = "h_22222222222222222222222222222222";
const H4 = "h_33333333333333333333333333333333";
const MARKER1_AT = NOW - 3 * 3_600_000;
const MARKER0_AT = NOW - 6 * 3_600_000;
const JSON_HEADERS = { "Content-Type": "application/json" };

mkdirSync(OUT, { recursive: true });

function openCore(path: string) {
  const db = new DatabaseSync(path);
  let now = NOW;
  const core = new InstallationCore({
    sql: nodeSqlScopes(db),
    clock: { now: () => now },
    monotonic: () => now,
    scheduler: { pending: async () => null, at: async () => {} },
    operations: { invocation: () => {}, operation: () => {} },
    probesServices: true,
  });
  return { db, core, setNow: (value: number) => { now = value; } };
}

function seed(path: string) {
  const { db, core } = openCore(path);
  core.initialize();
  const stmt = (sql: string, ...params: (string | number | null)[]) => db.prepare(sql).run(...params);
  const hash = (text: string) => {
    // tokenHash is async only for WebCrypto; SHA-256 of ASCII matches createHash.
    return tokenHashSync(text);
  };
  stmt("INSERT INTO hosts (host_id, name, token_hash, created_at_ms, collection) VALUES (?, ?, ?, ?, ?)",
    H1, "alpha", hash(TOKEN), NOW - 4 * 3_600_000,
    JSON.stringify({ profile: "persistent", sampleIntervalMs: 15000, uploadIntervalMs: 30000, requestTimeoutMs: 10000, maxQueueSamples: 16, families: ["cpu", "load", "mem", "uptime", "disks", "nets", "psi", "filesystems", "block", "gpu", "power", "services"] }));
  stmt("INSERT INTO hosts (host_id, name, token_hash, created_at_ms) VALUES (?, ?, ?, ?)", H2, "beta", hash("nft_" + "d".repeat(43)), NOW - 3 * 3_600_000);
  stmt("INSERT INTO hosts (host_id, name, token_hash, created_at_ms) VALUES (?, ?, ?, ?)", H3, "gamma", hash("nft_" + "e".repeat(43)), NOW - 2 * 3_600_000);
  stmt("INSERT INTO hosts (host_id, name, token_hash, created_at_ms) VALUES (?, ?, ?, ?)", H4, "delta", hash("nft_" + "f".repeat(43)), NOW - 2 * 3_600_000);
  stmt("INSERT INTO host_history_versions (host_id, version) VALUES (?, 0), (?, 0), (?, 0), (?, 0)", H1, H2, H3, H4);
  stmt("INSERT INTO services (name, token_hash, ingest_token_hash, host_ids, health_url, unit, expected_producers, lifecycle, created_at_ms) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
    "web", hash(DEPLOY), hash(INGEST), JSON.stringify([H1]), "https://web.example/health", "web.service", 2, "continuous", NOW - 3_600_000);
  stmt("INSERT INTO services (name, token_hash, ingest_token_hash, host_ids, health_url, unit, expected_producers, lifecycle, created_at_ms) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
    "job", hash("nft_" + "g".repeat(43)), hash("nft_" + "h".repeat(43)), JSON.stringify([H2]), null, null, null, "finite", NOW - 3_600_000);
  // deterministic synthetic minute rollups and probe rows around the marker windows
  const insertRollup = db.prepare("INSERT INTO rollups (host_id, resolution, bucket_ms, coverage_ms, partial, payload) VALUES (?, '1m', ?, 60000, 0, ?)");
  const bucket = 300000;
  const markerEnd = Math.floor(MARKER1_AT / bucket) * bucket;
  const beforeFrom = markerEnd - 3_600_000, beforeTo = markerEnd;
  const afterFrom = Math.ceil(MARKER1_AT / bucket) * bucket + bucket + 300000;
  const afterTo = afterFrom + 3_600_000;
  const probeSample = db.prepare("INSERT INTO project_samples (project, metric, bucket_ms, value) VALUES ('service:web', ?, ?, ?)");
  const fillWindow = (from: number, to: number, after: boolean) => {
    for (let at = from; at < to; at += bucket) {
      probeSample.run("probe.health.up", at, 1);
      probeSample.run("probe.health.ms", at, after ? 200 : 100);
      for (let minute = 0; minute < 5; minute += 1) {
        const b = at + minute * 60000;
        const cpu = after ? { user: "500", system: "0", idle: "500", total: "1000" } : { user: "200", system: "0", idle: "800", total: "1000" };
        const usec = after ? "15000000" : "30000000";
        const io = after ? "4000000" : "2000000";
        const payload = JSON.stringify({
          v: 1, bucketMs: b, samples: 1, coverageMs: 60000, partial: false,
          cpu,
          gauges: {
            "mem.total": { sum: 1000, count: 1 },
            "mem.available": { sum: after ? 400 : 600, count: 1 },
            "cpuCount": { sum: 4, count: 1 },
            "uptimeMs": { sum: 100000 + b, count: 1 }
          },
          psi: { cpu: { some60: { sum: after ? 50 : 10, count: 1 } }, memory: { some60: { sum: 5, count: 1 } }, io: { some60: { sum: 5, count: 1 } } },
          disks: { sda: { readSectors: "100", writeSectors: "50", coveredMs: "60000" } },
          nets: { eth0: { rxBytes: "1000", txBytes: "500", rxDrops: "0", rxErrors: "0", txErrors: "0", coveredMs: "60000" }, lo: { rxBytes: "100", txBytes: "100", rxDrops: "0", rxErrors: "0", txErrors: "0", coveredMs: "60000" } },
          filesystems: { "/": { total: { sum: 1000, count: 1 }, available: { sum: 500, count: 1 } } },
          services: { web: { cpu: { usec, coveredMs: 60000 }, io: { readBytes: io, writeBytes: "0", coveredMs: 60000 }, memoryCurrent: { sum: after ? 200000000 : 100000000, count: 1 } } }
        });
        insertRollup.run(H1, b, payload);
      }
    }
  };
  fillWindow(beforeFrom, beforeTo, false);
  fillWindow(afterFrom, afterTo, true);
  // service health history rows within the last hour
  for (let at = Math.floor(NOW / bucket) * bucket - 1800000; at < NOW; at += bucket) {
    db.prepare("INSERT OR REPLACE INTO project_samples (project, metric, bucket_ms, value) VALUES ('service:web', 'probe.health.up', ?, 1), ('service:web', 'probe.health.ms', ?, 25)").run(at, at);
  }
  db.close();
}

function tokenHashSync(text: string): string {
  // Node's built-in crypto avoids WebCrypto promise plumbing here.
  const { createHash } = require("node:crypto") as typeof import("node:crypto");
  return createHash("sha256").update(text).digest("hex");
}

// node:sqlite is CommonJS in this script context; use createRequire for sync hash.
import { createRequire } from "node:module";
const require = createRequire(import.meta.url);

function installSeed(path: string) {
  const { db, core } = openCore(path);
  // Use relative script location to find repository root if called from root.
  core.initialize();
  const { createHash } = require("node:crypto") as typeof import("node:crypto");
  const hash = (text: string) => createHash("sha256").update(text).digest("hex");
  const stmt = (sql: string, ...params: (string | number | null)[]) => db.prepare(sql).run(...params);
  stmt("INSERT INTO hosts (host_id, name, token_hash, created_at_ms, collection) VALUES (?, ?, ?, ?, ?)",
    H1, "alpha", hash(TOKEN), NOW - 4 * 3_600_000,
    JSON.stringify({ profile: "persistent", sampleIntervalMs: 15000, uploadIntervalMs: 30000, requestTimeoutMs: 10000, maxQueueSamples: 16, families: ["cpu", "load", "mem", "uptime", "disks", "nets", "psi", "filesystems", "block", "gpu", "power", "services"] }));
  stmt("INSERT INTO hosts (host_id, name, token_hash, created_at_ms) VALUES (?, ?, ?, ?)", H2, "beta", hash("nft_" + "d".repeat(43)), NOW - 3 * 3_600_000);
  stmt("INSERT INTO hosts (host_id, name, token_hash, created_at_ms) VALUES (?, ?, ?, ?)", H3, "gamma", hash("nft_" + "e".repeat(43)), NOW - 2 * 3_600_000);
  stmt("INSERT INTO hosts (host_id, name, token_hash, created_at_ms) VALUES (?, ?, ?, ?)", H4, "delta", hash("nft_" + "f".repeat(43)), NOW - 2 * 3_600_000);
  stmt("INSERT INTO host_history_versions (host_id, version) VALUES (?, 0), (?, 0), (?, 0), (?, 0)", H1, H2, H3, H4);
  stmt("INSERT INTO services (name, token_hash, ingest_token_hash, host_ids, health_url, unit, expected_producers, lifecycle, created_at_ms) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
    "web", hash(DEPLOY), hash(INGEST), JSON.stringify([H1]), "https://web.example/health", "web.service", 2, "continuous", NOW - 3_600_000);
  stmt("INSERT INTO services (name, token_hash, ingest_token_hash, host_ids, health_url, unit, expected_producers, lifecycle, created_at_ms) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
    "job", hash("nft_" + "g".repeat(43)), hash("nft_" + "h".repeat(43)), JSON.stringify([H2]), null, null, null, "finite", NOW - 3_600_000);
  const insertRollup = db.prepare("INSERT INTO rollups (host_id, resolution, bucket_ms, coverage_ms, partial, payload) VALUES (?, '1m', ?, 60000, 0, ?)");
  const bucket = 300000;
  const markerEnd = Math.floor(MARKER1_AT / bucket) * bucket;
  const beforeFrom = markerEnd - 3_600_000, beforeTo = markerEnd;
  const afterFrom = Math.ceil(MARKER1_AT / bucket) * bucket + bucket + 300000;
  const afterTo = afterFrom + 3_600_000;
  const probeSample = db.prepare("INSERT INTO project_samples (project, metric, bucket_ms, value) VALUES ('service:web', ?, ?, ?)");
  const fillWindow = (from: number, to: number, after: boolean) => {
    for (let at = from; at < to; at += bucket) {
      probeSample.run("probe.health.up", at, 1);
      probeSample.run("probe.health.ms", at, after ? 200 : 100);
      for (let minute = 0; minute < 5; minute += 1) {
        const b = at + minute * 60000;
        const cpu = after ? { user: "500", system: "0", idle: "500", total: "1000" } : { user: "200", system: "0", idle: "800", total: "1000" };
        const usec = after ? "15000000" : "30000000";
        const io = after ? "4000000" : "2000000";
        const payload = JSON.stringify({
          v: 1, bucketMs: b, samples: 1, coverageMs: 60000, partial: false,
          cpu,
          gauges: { "mem.total": { sum: 1000, count: 1 }, "mem.available": { sum: after ? 400 : 600, count: 1 }, "cpuCount": { sum: 4, count: 1 }, "uptimeMs": { sum: 100000 + b, count: 1 } },
          psi: { cpu: { some60: { sum: after ? 50 : 10, count: 1 } }, memory: { some60: { sum: 5, count: 1 } }, io: { some60: { sum: 5, count: 1 } } },
          disks: { sda: { readSectors: "100", writeSectors: "50", coveredMs: "60000" } },
          nets: { eth0: { rxBytes: "1000", txBytes: "500", rxDrops: "0", rxErrors: "0", txErrors: "0", coveredMs: "60000" }, lo: { rxBytes: "100", txBytes: "100", rxDrops: "0", rxErrors: "0", txErrors: "0", coveredMs: "60000" } },
          filesystems: { "/": { total: { sum: 1000, count: 1 }, available: { sum: 500, count: 1 } } },
          services: { web: { cpu: { usec, coveredMs: 60000 }, io: { readBytes: io, writeBytes: "0", coveredMs: 60000 }, memoryCurrent: { sum: after ? 200000000 : 100000000, count: 1 } } }
        });
        insertRollup.run(H1, b, payload);
      }
    }
  };
  fillWindow(beforeFrom, beforeTo, false);
  fillWindow(afterFrom, afterTo, true);
  for (let at = Math.floor(NOW / bucket) * bucket - 1800000; at < NOW; at += bucket) {
    db.prepare("INSERT OR REPLACE INTO project_samples (project, metric, bucket_ms, value) VALUES ('service:web', 'probe.health.up', ?, 1), ('service:web', 'probe.health.ms', ?, 25)").run(at, at);
  }
  // Ingest the production Linux frame for H1 at NOW.
  const source = JSON.parse(readFileSync(join(ROOT, "fixtures/v2/sources/linux-normal.json"), "utf8"));
  const frame = encodeFrame(source);
  // sample validation import keeps the production codec in the recording path.
  void validateSample;
  db.close();
  return { frame };
}

async function request(core: InstallationCore, method: string, path: string, headers: Record<string, string> = {}, body?: Uint8Array | string) {
  const response = await core.fetch(new Request(`https://installation${path}`, { method, headers, ...(body === undefined ? {} : { body }) }));
  const raw = Buffer.from(await response.arrayBuffer());
  const media = response.headers.get("content-type") ?? "";
  let payload: unknown;
  if (media.startsWith("application/json")) payload = raw.length === 0 ? null : JSON.parse(raw.toString("utf8"));
  else payload = raw.toString("hex");
  return { method, path, status: response.status, media, body: payload };
}

async function dumpRows(db: DatabaseSync) {
  const tables = db.prepare("SELECT name, sql FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name").all() as { name: string; sql: string }[];
  const result: Record<string, unknown[]> = {};
  for (const { name, sql } of tables) {
    const order = sql.includes("WITHOUT ROWID") ? "" : " ORDER BY rowid";
    result[name] = db.prepare(`SELECT * FROM "${name}"${order}`).all();
  }
  return result;
}

const seedPath = join(OUT, "node-seed.sqlite");
rmSync(seedPath, { force: true });
const { frame } = installSeed(seedPath);
{
  const { db, core } = openCore(seedPath);
  // create two markers through the production route
  await request(core, "POST", "/services/web/deployments", { ...JSON_HEADERS, Authorization: `Bearer ${DEPLOY}` }, JSON.stringify({ markerId: "m0", version: "v0.9.0", hostIds: [H1], atMs: MARKER0_AT }));
  await request(core, "POST", "/services/web/deployments", { ...JSON_HEADERS, Authorization: `Bearer ${DEPLOY}` }, JSON.stringify({ markerId: "m1", version: "v1.0.0", message: "ship\nit", hostIds: [H1], atMs: MARKER1_AT }));
  const ingest = await request(core, "POST", "/ingest", { Authorization: `Bearer ${TOKEN}`, "Content-Type": "application/vnd.stats.ingest.v2" }, frame);
  if (ingest.status !== 200) throw new Error(`ingest failed ${ingest.status}`);
  const markerId = (await (async () => {
    const rows = db.prepare("SELECT id FROM service_deployments WHERE service = 'web' AND marker_id = 'm1'").all() as { id: string }[];
    return rows[0]!.id;
  })());
  const markerEnd = Math.floor(MARKER1_AT / 300000) * 300000;
  const beforeFrom = markerEnd - 3_600_000, beforeTo = markerEnd;
  const routes = [];
  const paths: [string, string][] = [
    ["GET", "/hosts"],
    ["GET", "/hosts/retired"],
    ["GET", `/hosts/${H1}`],
    ["GET", `/hosts/${H1}/latest`],
    ["GET", `/hosts/${H1}/system`],
    ["GET", `/hosts/${H1}/history?range=1h&kind=summary`],
    ["GET", `/hosts/${H1}/history?range=1h&kinds=summary,disks,nets,filesystems&volume=1`],
    ["GET", `/hosts/${H1}/usage?fromMs=${beforeFrom}&toMs=${beforeTo}`],
    ["GET", `/hosts/${H1}/services?fromMs=${beforeFrom}&toMs=${beforeTo}`],
    ["GET", "/services"],
    ["GET", "/services/web"],
    ["GET", "/services/web/deployments"],
    ["GET", `/services/web/health?fromMs=${beforeFrom}&toMs=${beforeTo}`],
    ["GET", "/services/web/health/transitions"],
    ["GET", `/services/web/deployments/${markerId}/comparison?window=1h`],
  ];
  for (const [method, path] of paths) routes.push(await request(core, method, path));
  // Maintenance export and page fixtures
  routes.push(await request(core, "POST", "/admin/maintenance", JSON_HEADERS, JSON.stringify({ fenced: true })));
  routes.push(await request(core, "GET", "/admin/export/manifest"));
  routes.push(await request(core, "GET", "/admin/export/rows?table=hosts&limit=2"));
  routes.push(await request(core, "GET", "/admin/export/rows?table=samples&limit=1"));
  routes.push(await request(core, "POST", "/admin/maintenance", JSON_HEADERS, JSON.stringify({ fenced: false })));
  writeFileSync(join(OUT, "seed-routes.json"), JSON.stringify(routes, null, 2) + "\n");
  writeFileSync(join(OUT, "seed-rows.json"), JSON.stringify(await dumpRows(db), null, 2) + "\n");
  db.close();
}

// Mutation fixture: copy the seed, run deterministic admin and marker routes, compare rows.
const mutatedPath = join(ROOT, ".work/tmp/node-mutated.sqlite");
rmSync(mutatedPath, { force: true });
copyFileSync(seedPath, mutatedPath);
{
  const { db, core } = openCore(mutatedPath);
  const responses = [];
  responses.push(await request(core, "PATCH", `/admin/hosts/${H2}`, JSON_HEADERS, JSON.stringify({ guestOf: H1 })));
  responses.push(await request(core, "PATCH", `/admin/hosts/${H2}`, JSON_HEADERS, JSON.stringify({ collection: { profile: "economical" } })));
  responses.push(await request(core, "POST", `/admin/hosts/${H2}/retire`, JSON_HEADERS, JSON.stringify({ reason: "destroyed" })));
  responses.push(await request(core, "DELETE", `/admin/hosts/${H2}`));
  responses.push(await request(core, "POST", "/services/web/deployments", { ...JSON_HEADERS, Authorization: `Bearer ${DEPLOY}` }, JSON.stringify({ markerId: "m2", version: "v1.1.0", message: "second", hostIds: [H1], atMs: NOW - 2 * 3_600_000 })));
  responses.push(await request(core, "PATCH", "/admin/services/web", JSON_HEADERS, JSON.stringify({ unit: "web2.service", expectedProducers: 3 })));
  responses.push(await request(core, "DELETE", "/admin/services/job"));
  responses.push(await request(core, "DELETE", `/admin/hosts/${H4}/purge`));
  responses.push(await request(core, "GET", "/hosts"));
  responses.push(await request(core, "GET", "/hosts/retired"));
  writeFileSync(join(OUT, "mutation-routes.json"), JSON.stringify(responses, null, 2) + "\n");
  writeFileSync(join(OUT, "mutated-rows.json"), JSON.stringify(await dumpRows(db), null, 2) + "\n");
  db.close();
}

// Fresh schema manifest from Node migrations.
{
  rmSync(join(ROOT, ".work/tmp/fresh.sqlite"), { force: true });
  const db = new DatabaseSync(join(ROOT, ".work/tmp/fresh.sqlite"));
  const sql = nodeSqlScopes(db).open();
  migrate(sql);
  initializeMaintenance(sql);
  const rows = db.prepare("SELECT type, name, sql FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name").all();
  writeFileSync(join(OUT, "schema.json"), JSON.stringify(rows, null, 2) + "\n");
  db.close();
}
// Record Node reads of the database created by XSH schema and import routes.
{
  const createdPath = join(OUT, "xsh-created.sqlite");
  let createdExists = false;
  try {
    readFileSync(createdPath);
    createdExists = true;
  } catch {
    console.log("xsh-created.sqlite absent; skipped reverse fixture");
  }
  if (createdExists) {
    const { db, core } = openCore(createdPath);
    const markerEnd = Math.floor(MARKER1_AT / 300000) * 300000;
    const beforeFrom = markerEnd - 3_600_000, beforeTo = markerEnd;
    const paths: [string, string][] = [
      ["GET", "/hosts"],
      ["GET", "/hosts/retired"],
      ["GET", `/hosts/${H1}`],
      ["GET", `/hosts/${H1}/latest`],
      ["GET", `/hosts/${H1}/system`],
      ["GET", `/hosts/${H1}/history?range=1h&kind=summary`],
      ["GET", `/hosts/${H1}/usage?fromMs=${beforeFrom}&toMs=${beforeTo}`],
      ["GET", `/hosts/${H1}/services?fromMs=${beforeFrom}&toMs=${beforeTo}`],
      ["GET", "/services"],
      ["GET", "/services/web"],
      ["GET", "/services/web/deployments"],
      ["GET", `/services/web/health?fromMs=${beforeFrom}&toMs=${beforeTo}`],
      ["GET", "/services/web/health/transitions"],
      ["GET", "/services/web/deployments/c55722a9-47e7-872e-955c-f57d36e61129/comparison?window=1h"],
    ];
    const routes = [];
    for (const [method, path] of paths) routes.push(await request(core, method, path));
    writeFileSync(join(OUT, "xsh-created-routes.json"), JSON.stringify(routes, null, 2) + "\n");
    db.close();
  }
}
console.log("fixtures written");
