import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { test } from "node:test";

test("native activation restores the previous release when health serves the wrong release", t => {
  const scratch = new URL("../../.work/tmp/", import.meta.url);
  mkdirSync(scratch, { recursive: true });
  const directory = mkdtempSync(new URL("stats-activate-", scratch));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const bin = join(directory, "bin");
  const releases = join(directory, "releases");
  const config = join(directory, "stats-node.main");
  const activator = join(directory, "activate.mjs");
  const restarts = join(directory, "restarts");
  const oldRelease = "a".repeat(12);
  const nextRelease = "b".repeat(12);
  const sourceCommit = "b".repeat(40);
  const previousConfig = [
    "stats_release=" + oldRelease,
    "stats_source_commit=" + "a".repeat(40),
    "stats_data=/var/lib/custom",
    "stats_listen=127.0.0.1:8080",
    "",
  ].join("\n");
  mkdirSync(bin);
  for (const release of [oldRelease, nextRelease]) {
    const path = join(releases, release);
    mkdirSync(path, { recursive: true });
    writeFileSync(join(path, "payload"), release);
    const digest = createHash("sha256").update(release).digest("hex");
    writeFileSync(join(path, "MANIFEST.sha256"), digest + "  payload\n");
  }
  writeFileSync(activator, readFileSync(new URL("./activate.mjs", import.meta.url), "utf8")
    .replace("/etc/conf.d/stats-node.main", config)
    .replace("/opt/stats-node/releases", releases)
    .replace("[1000, 1000, 1000, 1000, 0]", "[0, 0, 0, 0, 0]"));
  writeFileSync(join(bin, "rc-service"), [
    "#!/bin/sh",
    "set -eu",
    '. "$CONFIG"',
    "printf '%s\\n' \"$stats_release\" >> \"$RESTARTS\"",
    "",
  ].join("\n"), { mode: 0o755 });
  writeFileSync(join(bin, "wget"), [
    "#!/bin/sh",
    "set -eu",
    '. "$CONFIG"',
    'if [ "$stats_release" = "$FAIL_RELEASE" ]; then stats_release="$OLD_RELEASE"; fi',
    "printf '{\"status\":\"ok\",\"service\":\"stats\",\"release\":\"stats-node-%s\"}\\n' \"$stats_release\"",
    "",
  ].join("\n"), { mode: 0o755 });
  writeFileSync(config, previousConfig);
  const activate = (failRelease: string) => spawnSync(process.execPath, [activator, nextRelease, sourceCommit], {
    encoding: "utf8",
    env: {
      ...process.env,
      PATH: bin + ":" + process.env.PATH,
      CONFIG: config,
      RESTARTS: restarts,
      FAIL_RELEASE: failRelease,
      OLD_RELEASE: oldRelease,
    },
  });
  const failed = activate(nextRelease);
  assert.equal(failed.status, 1, failed.stderr);
  assert.equal(readFileSync(config, "utf8"), previousConfig);
  assert.deepEqual(readFileSync(restarts, "utf8").trim().split("\n"), [nextRelease, oldRelease]);
  assert.match(failed.stderr, /Restored Stats release a{12}/u);

  const succeeded = activate("");
  assert.equal(succeeded.status, 0, succeeded.stderr);
  const selectedConfig = readFileSync(config, "utf8");
  assert.match(selectedConfig, /^stats_release=b{12}$/mu);
  assert.match(selectedConfig, /^stats_data=\/var\/lib\/custom$/mu);
});
