import { execFile } from "node:child_process";
import { open, mkdtemp, readFile, rename, rm, stat, writeFile } from "node:fs/promises";
import { dirname, join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { promisify } from "node:util";

const run = promisify(execFile);
const configPath = "/etc/conf.d/stats-node.main";
const releases = "/opt/stats-node/releases";
const service = "stats-node.main";
const [release, sourceCommit] = process.argv.slice(2);
if (!/^[0-9a-f]{40}$/u.test(sourceCommit ?? "") || release !== sourceCommit.slice(0, 12)) {
  process.stderr.write("Activation requires a full Git hash and its 12-character release prefix.\n");
  process.exitCode = 2;
} else {
  await activate().catch(error => {
    process.stderr.write(error.message + "\n");
    process.exitCode = 1;
  });
}

async function syncPath(path) {
  const file = await open(path, "r");
  try {
    await file.sync();
  } finally {
    await file.close();
  }
}

async function activate() {
  const original = await readFile(configPath, "utf8");
  const releaseLines = [...original.matchAll(/^stats_release=(.*)$/gmu)];
  const listenLines = [...original.matchAll(/^stats_listen=(.*)$/gmu)];
  const previous = releaseLines[0]?.[1];
  const listen = listenLines[0]?.[1];
  if (releaseLines.length !== 1 || listenLines.length !== 1 ||
      !/^[0-9a-f]{12}$/u.test(previous ?? "") || !/^127\.0\.0\.1:\d+$/u.test(listen ?? "")) {
    throw new Error("Invalid receiver release configuration");
  }

  async function ready(expected) {
    for (const pause of [1000, 1000, 1000, 1000, 0]) {
      try {
        const { stdout } = await run("wget", ["-q", "-T", "2", "-O", "-", `http://${listen}/health`], {
          timeout: 3000,
        });
        const health = JSON.parse(stdout);
        if (health.service === "stats" && health.release === `stats-node-${expected}` &&
            ["ok", "degraded"].includes(health.status)) return;
      } catch (error) {
        if (!(error instanceof SyntaxError) && error.code === "ENOENT") throw error;
      }
      await delay(pause);
    }
    throw new Error(`Stats release ${expected} failed readiness`);
  }

  async function restart(expected) {
    await run("rc-service", [service, "restart"], { timeout: 80_000 });
    await ready(expected);
  }

  for (const revision of new Set([previous, release])) {
    await run("sha256sum", ["-c", "MANIFEST.sha256"], {
      cwd: join(releases, revision),
      timeout: 30_000,
    });
  }
  await ready(previous);
  const mode = (await stat(configPath)).mode & 0o777;
  const current = original.split("\n")
    .filter(line => !line.startsWith("stats_release=") && !line.startsWith("stats_source_commit="))
    .join("\n");
  const next = `stats_release=${release}\nstats_source_commit=${sourceCommit}\n${current}`;
  const transaction = await mkdtemp(configPath + ".activate.");
  const rollbackFile = join(transaction, "previous");
  const candidate = join(transaction, "candidate");
  const signals = ["SIGHUP", "SIGINT", "SIGTERM", "SIGQUIT"];
  let interrupted;
  const interrupt = signal => { interrupted = signal; };
  for (const signal of signals) process.on(signal, interrupt);
  let keepTransaction = false;

  try {
    for (const [path, content] of [[rollbackFile, original], [candidate, next]]) {
      await writeFile(path, content, { mode, flag: "wx" });
      await syncPath(path);
    }
    await syncPath(transaction);
    await syncPath(dirname(configPath));
    if (interrupted !== undefined) return;
    await rename(candidate, configPath);
    try {
      await syncPath(dirname(configPath));
      if (interrupted !== undefined) throw new Error("Stats activation interrupted");
      await restart(release);
      if (interrupted !== undefined) throw new Error("Stats activation interrupted");
    } catch (error) {
      try {
        await rename(rollbackFile, configPath);
        await syncPath(dirname(configPath));
        await restart(previous);
        process.stderr.write(`Restored Stats release ${previous}\n`);
      } catch (rollbackError) {
        keepTransaction = true;
        throw new AggregateError([error, rollbackError], `Stats rollback failed. Inspect ${configPath} and ${transaction}. ${rollbackError.message}`);
      }
      if (interrupted !== undefined) return;
      throw error;
    }
    process.stdout.write(`Stats release ${release} is ready\n`);
  } finally {
    try {
      if (!keepTransaction) await rm(transaction, { recursive: true });
    } finally {
      for (const signal of signals) process.off(signal, interrupt);
      if (interrupted !== undefined) {
        process.stderr.write("Stats activation interrupted.\n");
        process.kill(process.pid, interrupted);
      }
    }
  }
}
