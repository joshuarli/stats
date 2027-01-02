import { readFileSync, readdirSync, statSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = dirname(dirname(fileURLToPath(import.meta.url)));
const fixtureDir = join(root, "fixtures", "v2");
const failures = [];
const fail = message => failures.push(message);

function source(relative) {
  return readFileSync(join(root, relative), "utf8");
}

function quotedList(text, pattern, label) {
  const match = pattern.exec(text);
  if (match === null) throw new Error(`${label}: declaration not found`);
  return [...match[1].matchAll(/"([^"]+)"/gu)].map(entry => entry[1]);
}

function numberList(text, pattern, label) {
  const match = pattern.exec(text);
  if (match === null) throw new Error(`${label}: declaration not found`);
  return match[1].split(",").map(value => Number(value.trim().replaceAll("_", "")));
}

function json(relative) {
  return JSON.parse(readFileSync(join(fixtureDir, relative), "utf8"));
}

function size(relative) {
  return statSync(join(fixtureDir, relative)).size;
}

const errorCodes = new Set(quotedList(source("cloudflare/src/codes.ts"), /export const ERROR_CODES = \[([\s\S]*?)\] as const;/u, "ERROR_CODES"));
const serverFilesystems = quotedList(source("cloudflare/src/protocol.ts"), /export const FS_TYPES = \[([^\]]+)\] as const;/u, "protocol FS_TYPES");
const agentFilesystems = quotedList(source("agent/src/model.rs"), /pub const FILESYSTEM_TYPES: \[&str; [0-9]+\] = \[([^\]]+)\];/u, "agent FILESYSTEM_TYPES");
const serverBounds = numberList(source("cloudflare/src/limits.ts"), /export const BLOCK_BOUNDS_US = \[([^\]]+)\] as const;/u, "BLOCK_BOUNDS_US");
const probeBounds = [...source("agent/bpf/block_latency.bpf.c").matchAll(/#define BOUND\d+ ([0-9]+)ULL/gu)].map(entry => Number(entry[1]));
const blockBuckets = Number(/export const BLOCK_BUCKETS = ([0-9]+);/u.exec(source("cloudflare/src/limits.ts"))?.[1]);
const agentBuckets = Number(/pub const BLOCK_BUCKETS: usize = ([0-9]+);/u.exec(source("agent/src/model.rs"))?.[1]);
const serverCap = Number(/export const MAX_BODY_BYTES = ([0-9_]+);/u.exec(source("cloudflare/src/limits.ts"))?.[1].replaceAll("_", ""));
const agentCap = Number(/pub const MAX_BODY: usize = ([0-9_]+);/u.exec(source("agent/src/wire.rs"))?.[1].replaceAll("_", ""));
for (const [label, server, agent] of [["request media type", /INGEST_MEDIA_TYPE = "([^"]+)"/u.exec(source("cloudflare/src/ingest/http.ts"))?.[1], /REQUEST_MEDIA_TYPE: &str = "([^"]+)"/u.exec(source("agent/src/wire.rs"))?.[1]], ["ack media type", /ACK_MEDIA_TYPE = "([^"]+)"/u.exec(source("cloudflare/src/ingest/ack.ts"))?.[1], /ACK_MEDIA_TYPE: &str = "([^"]+)"/u.exec(source("agent/src/wire.rs"))?.[1]], ["ingest path", /INGEST_PATH = "([^"]+)"/u.exec(source("cloudflare/src/ingest/http.ts"))?.[1], /INGEST_PATH: &str = "([^"]+)"/u.exec(source("agent/src/transport.rs"))?.[1]]]) {
  if (server === undefined || server !== agent) fail(`${label} differs: server ${server}; agent ${agent}`);
}

if (JSON.stringify(serverFilesystems) !== JSON.stringify(agentFilesystems)) fail(`filesystem type list differs: server ${serverFilesystems.join(",")}; agent ${agentFilesystems.join(",")}`);
if (JSON.stringify(serverBounds) !== JSON.stringify(probeBounds)) fail(`block bucket bounds differ: server ${serverBounds.join(",")}; probe ${probeBounds.join(",")}`);
if (blockBuckets !== serverBounds.length + 1 || blockBuckets !== agentBuckets) fail(`block bucket count differs: limits ${blockBuckets}; bounds ${serverBounds.length + 1}; agent ${agentBuckets}`);
if (serverCap !== agentCap) fail(`body cap differs: server ${serverCap}; agent ${agentCap}`);

const manifest = json("manifest.json");
const expectedFrames = new Set();
for (const entry of manifest.batches) {
  const batch = json(entry.source);
  if (!Array.isArray(batch.samples) || batch.samples.length < 1 || batch.samples.length > 16) fail(`${entry.name}: sample count`);
  if (entry.samples.length !== batch.samples.length || !entry.samples.every(outcome => outcome === "accept" || outcome === "invalid_sample")) fail(`${entry.name}: per-sample outcomes`);
  for (const frame of [entry.frame, entry.frame.replace(/\.stb2$/u, ".absolute.stb2")]) {
    expectedFrames.add(frame.slice("frames/".length));
    try { if (size(frame) > serverCap) fail(`${frame}: exceeds the body cap`); } catch { fail(`${frame}: missing; run make fixtures-write`); }
  }
  if (entry.budget !== undefined && size(entry.frame) > entry.budget) fail(`${entry.name}: ${size(entry.frame)} bytes exceeds its ${entry.budget} byte budget`);
}
for (const name of readdirSync(join(fixtureDir, "frames"))) {
  if (name.endsWith(".stb2") && !expectedFrames.has(name)) fail(`frames/${name}: not listed in the manifest`);
}
const acks = json("acks.json").cases;
const ackFrames = new Set(acks.filter(entry => entry.frame !== undefined).map(entry => entry.frame.slice("frames/acks/".length)));
for (const name of readdirSync(join(fixtureDir, "frames", "acks"))) if (!ackFrames.has(name)) fail(`frames/acks/${name}: not listed in acks.json`);
for (const entry of json("malformed.json").cases) {
  if (!errorCodes.has(entry.code)) fail(`${entry.name}: unknown expected code ${entry.code}`);
  if (entry.hex.length / 2 > serverCap) fail(`${entry.name}: larger than the body cap`);
}
for (const vector of json("annotated.json").vectors) if (!manifest.batches.some(entry => entry.name === vector.batch)) fail(`${vector.name}: unknown batch ${vector.batch}`);

if (failures.length > 0) {
  for (const failure of failures) console.error(failure);
  process.exit(1);
}

console.log(`fixtures: ${manifest.batches.length} batches, ${json("malformed.json").cases.length} malformed frames, ${acks.length} acknowledgments, ${json("annotated.json").vectors.length} annotated vectors checked`);
