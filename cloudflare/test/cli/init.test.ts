import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { test } from "node:test";
import { PRODUCER_VERSION, XSH_PRODUCER_VERSION, type InitPayload } from "../../src/cli/commands/init.ts";
import { route } from "../../src/cli/run.ts";
import { xshRuntimes } from "../support/xsh-runtime.ts";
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

await test("init for XSH copies and pins the producer, registers a finite service, and has no deploy step", async () => {
  const payload = await init(["--service", "nightly", "--language", "xsh"]);
  assert.deepEqual([payload.workload, payload.frames, payload.producerVersion], ["short-lived", false, XSH_PRODUCER_VERSION]);
  assert.deepEqual(payload.steps.map(step => step.id), ["register", "install", "configure", "verify-locally", "verify"]);
  const creates = payload.steps.flatMap(step => step.commands).filter(command => command.includes("service create"));
  assert.equal(creates.length, 2);
  for (const command of creates) {
    assert.match(command, / --lifecycle finite /u);
    assert.doesNotMatch(command, /--health-url/u);
  }
  const readme = readFileSync(join(REPOSITORY_DIR, "packages/xsh-producer/README.md"), "utf8");
  assert.equal(payload.steps[1]!.commands.join("\n"), /^`{3}sh\n([\s\S]*?)\n`{3}$/mu.exec(readme)![1], "init and the README give different copy steps");
});

await test("init refuses a workload that the XSH producer does not fit, and says why", async () => {
  for (const workload of ["long-lived", "worker"]) {
    const run = await runCli(["init", "--service", "nightly", "--language", "xsh", "--workload", workload, "--json"]);
    assert.equal(run.code, 2);
    const { error } = JSON.parse(run.stdout) as { error: { code: string; message: string } };
    assert.equal(error.code, "usage");
    assert.match(error.message, new RegExp(`${workload} does not fit the XSH producer.*--workload short-lived`, "u"));
  }
});

await test("the XSH program init prints checks against the producer, and its configuration commands make files the producer accepts", async () => {
  const { steps } = await init(["--service", "nightly", "--language", "xsh"]);
  const configure = steps.find(step => step.id === "configure")!;
  mkdirSync(join(REPOSITORY_DIR, ".work/tmp"), { recursive: true });
  const home = mkdtempSync(join(REPOSITORY_DIR, ".work/tmp/init-xsh-"));
  const env = { PATH: process.env["PATH"] ?? "", HOME: home, TMPDIR: home };
  try {
    mkdirSync(join(home, ".work/credentials"), { recursive: true });
    writeFileSync(join(home, ".work/credentials/nightly.json"), JSON.stringify({ ingestToken: "tok-1" }), { mode: 0o600 });
    const host = "h_0123456789abcdef0123456789abcdef";
    const wrote = spawnSync("sh", ["-euc", configure.commands.join("\n").replaceAll("HOST_ID", host)], { cwd: home, env, encoding: "utf8" });
    assert.equal(wrote.status, 0, wrote.stderr);
    copyFileSync(join(REPOSITORY_DIR, "packages/xsh-producer/stats_producer.xsh"), join(home, "stats_producer.xsh"));
    writeFileSync(join(home, "main.xsh"), configure.snippet!);
    writeFileSync(join(home, "load.xsh"), 'use stats_producer\nlet config = stats_producer.load(fp"{env.get("HOME")?}/.config/nightly/stats.json")?\nif config != null { print f"{config.service} {config.host}" }\n');
    for (const runtime of await xshRuntimes()) {
      const checked = spawnSync(runtime.xsht, ["check", "main.xsh"], { cwd: home, env, encoding: "utf8" });
      assert.equal(checked.status, 0, checked.stdout + checked.stderr);
      const loaded = spawnSync(runtime.xsh, ["load.xsh"], { cwd: home, env, encoding: "utf8" });
      assert.equal(loaded.stdout, `nightly ${host}\n`, loaded.stderr);
    }
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

await test("init rejects a bad service name, language or workload before printing anything", async () => {
  for (const args of [["--service", "Shop", "--language", "rust"], ["--service", "shop", "--language", "go"], ["--service", "shop", "--language", "rust", "--workload", "cron"], ["--language", "rust"]]) {
    const run = await runCli(["init", ...args]);
    assert.equal(run.code, 2, args.join(" "));
    assert.equal(run.stdout, "");
  }
});

await test("every statsctl command init prints parses, and the producer versions match the packages", async () => {
  const payloads = await Promise.all(["typescript", "xsh"].map(language => init(["--service", "shop", "--language", language])));
  const commands = payloads.flatMap(payload => payload.steps).flatMap(step => step.commands).filter(command => command.startsWith("statsctl "));
  assert.ok(commands.length >= 12);
  for (const command of commands) {
    const words = (command.split(/\s#/u)[0] ?? "").split(/\s+/u).slice(1).filter(word => word !== "");
    assert.doesNotThrow(() => route(words), command);
  }
  assert.equal(PRODUCER_VERSION, (JSON.parse(readFileSync(join(REPOSITORY_DIR, "packages/producer/package.json"), "utf8")) as { version: string }).version);
  assert.match(readFileSync(join(REPOSITORY_DIR, "packages/stats-producer/Cargo.toml"), "utf8"), new RegExp(`^version = "${PRODUCER_VERSION.replaceAll(".", "\\.")}"`, "mu"));
  assert.match(readFileSync(join(REPOSITORY_DIR, "packages/xsh-producer/stats_producer.xsh"), "utf8"), new RegExp(`name: "stats-xsh", version: "${XSH_PRODUCER_VERSION.replaceAll(".", "\\.")}"`, "u"));
});
