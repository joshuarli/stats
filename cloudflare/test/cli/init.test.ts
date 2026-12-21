import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { test } from "node:test";
import { PRODUCER_VERSION, type InitPayload } from "../../src/cli/commands/init.ts";
import { route } from "../../src/cli/run.ts";
import { CLOUDFLARE_DIR, fakeOrigin, runCli } from "./support.ts";

const REPOSITORY_DIR = join(CLOUDFLARE_DIR, "..");

async function init(args: readonly string[]): Promise<InitPayload> {
  const run = await runCli(["init", ...args, "--json"]);
  assert.equal(run.code, 0, run.stdout + run.stderr);
  return (JSON.parse(run.stdout) as { payload: InitPayload }).payload;
}

await test("init prints the six onboarding steps for a named service and language, and makes no request", async () => {
  const origin = await fakeOrigin((_request, response) => { response.end("{}"); });
  try {
    const run = await runCli(["init", "--service", "shop", "--language", "typescript"], { STATS_URL: origin.origin });
    assert.equal(run.code, 0, run.stderr);
    for (const needle of ["service create --name shop", "pnpm add @stats/producer@0.4.0", "frames: true", "local-node.ts", "deploy mark --service shop", "verify --service shop"]) assert.ok(run.stdout.includes(needle), needle);
    assert.equal(origin.connections(), 0, "init opened a socket");
    assert.deepEqual(origin.seen, []);
  } finally {
    await origin.close();
  }
});

await test("init follows the workload: frames and sampling advice, no Worker form for Rust", async () => {
  const long = await init(["--service", "shop", "--language", "rust"]);
  assert.equal(long.frames, true);
  assert.deepEqual(long.steps.map(step => step.id), ["register", "install", "configure", "verify-locally", "deploy", "verify"]);
  assert.match(long.steps[1]!.commands[0]!, /^cargo add stats-producer@0\.4\.0 --registry mycrates$/u);
  assert.match(long.steps[2]!.snippet ?? "", /config\.frames = true/u);
  const worker = await init(["--service", "shop", "--language", "typescript", "--workload", "worker"]);
  assert.equal(worker.frames, false);
  assert.doesNotMatch(worker.steps[2]!.snippet ?? "", /frames: true|sample/u);
  assert.match(worker.steps[2]!.note, /isolate/u);
  const rejected = await runCli(["init", "--service", "shop", "--language", "rust", "--workload", "worker", "--json"]);
  assert.equal(rejected.code, 2);
  assert.equal((JSON.parse(rejected.stdout) as { error: { code: string } }).error.code, "usage");
});

await test("init rejects a bad service name, language or workload before printing anything", async () => {
  for (const args of [["--service", "Shop", "--language", "rust"], ["--service", "shop", "--language", "go"], ["--service", "shop", "--language", "rust", "--workload", "cron"], ["--language", "rust"]]) {
    const run = await runCli(["init", ...args]);
    assert.equal(run.code, 2, args.join(" "));
    assert.equal(run.stdout, "");
  }
});

await test("every statsctl command init prints parses, and the producer version matches both packages", async () => {
  const payload = await init(["--service", "shop", "--language", "typescript"]);
  const commands = payload.steps.flatMap(step => step.commands).filter(command => command.startsWith("statsctl "));
  assert.ok(commands.length >= 6);
  for (const command of commands) {
    const words = (command.split(/\s#/u)[0] ?? "").split(/\s+/u).slice(1).filter(word => word !== "");
    assert.doesNotThrow(() => route(words), command);
  }
  assert.equal(PRODUCER_VERSION, (JSON.parse(readFileSync(join(REPOSITORY_DIR, "packages/producer/package.json"), "utf8")) as { version: string }).version);
  assert.match(readFileSync(join(REPOSITORY_DIR, "packages/stats-producer/Cargo.toml"), "utf8"), new RegExp(`^version = "${PRODUCER_VERSION.replaceAll(".", "\\.")}"`, "mu"));
});
