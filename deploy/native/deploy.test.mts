import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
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

test("the guest transport preserves shell quoting and forwards stdin", t => {
  const scratch = join(root, ".work/tmp");
  mkdirSync(scratch, { recursive: true });
  const directory = mkdtempSync(join(scratch, "guest-ssh-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  writeFileSync(join(directory, "ssh"), `#!/bin/sh
for command do :; done
exec sh -c "$command"
`, { mode: 0o755 });
  const result = spawnSync("sh", ["deploy/native/guest-ssh.sh", "printf '<%s>\\n' \"$(cat)\""], {
    cwd: root,
    encoding: "utf8",
    env: { ...process.env, PATH: `${directory}:${process.env.PATH}` },
    input: "agent's configuration $HOME",
  });
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.stdout, "<agent's configuration $HOME>\n");
});

test("the Node startup hook enables read-only agent access to the new OpenRC cgroup", t => {
  const scratch = join(root, ".work/tmp");
  mkdirSync(scratch, { recursive: true });
  const directory = mkdtempSync(join(scratch, "stats-node-cgroup-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const cgroup = join(directory, "openrc.stats-node.main");
  mkdirSync(cgroup, { mode: 0o700 });
  const unit = readFileSync(join(root, "deploy/node/stats-node.openrc"), "utf8")
    .replace("/sys/fs/cgroup/", `${directory}/`);
  const localUnit = join(directory, "unit.sh");
  writeFileSync(localUnit, unit);
  const result = spawnSync("sh", ["-c", `
    id() { test "$1" = stats; }
    chgrp() { printf 'group <%s> <%s>\n' "$1" "$2"; }
    chmod() { printf 'mode <%s> <%s>\n' "$1" "$2"; }
    wget() { return 0; }
    RC_SVCNAME=stats-node.main
    . "$1"
    start_post
  `, "test", localUnit], { encoding: "utf8" });
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.stdout, `group <stats> <${cgroup}>\nmode <0750> <${cgroup}>\n`);
});
