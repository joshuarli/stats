import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { test } from "node:test";

const root = fileURLToPath(new URL("../..", import.meta.url)).replace(/\/$/u, "");

test("native deploy check is read-only and reaches the guest through the pinned forward", () => {
  const directory = mkdtempSync(join(tmpdir(), "native-deploy-"));
  const bin = join(directory, "bin");
  const calls = join(directory, "calls");
  mkdirSync(bin);
  writeFileSync(join(bin, "ssh"), `#!/bin/sh
printf '%s\\n' "$*" >> "${calls}"
case "$*" in
  *'cat /etc/conf.d/stats-node.main'*)
    echo 'stats_release=abc123456789'
    echo '* status: started'
    echo '{"status":"ok","service":"stats","release":"stats-node-abc123456789"}'
    ;;
esac
`, { mode: 0o755 });
  const result = spawnSync("sh", ["deploy/native/deploy.sh", "--check"], {
    cwd: root,
    encoding: "utf8",
    env: { ...process.env, PATH: `${bin}:${process.env.PATH}`, NATIVE_DEPLOY_HOST: "fake-host" }
  });
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, /stats_release=abc123456789/u);
  assert.match(result.stdout, /"status":"ok"/u);
  const recorded = readFileSync(calls, "utf8");
  assert.match(recorded, /fake-host/u);
  assert.match(recorded, /stats-native-rehearsal/u);
  assert.match(recorded, /49177/u);
  assert.doesNotMatch(recorded, /restart/u);
  assert.doesNotMatch(recorded, /tar -x/u);
});
