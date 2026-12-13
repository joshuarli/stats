import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { test } from "node:test";

const root = fileURLToPath(new URL("../..", import.meta.url)).replace(/\/$/u, "");

test("native deploy check reads the receiver status from IaC without building a release", t => {
  const directory = mkdtempSync(join(tmpdir(), "native-deploy-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const bin = join(directory, "bin");
  const calls = join(directory, "calls");
  mkdirSync(bin);
  writeFileSync(join(bin, "iac"), '#!/bin/sh\nprintf "%s\\n" "$@" > "$CALLS"\n', { mode: 0o755 });
  const result = spawnSync("sh", ["deploy/native/deploy.sh", "--check"], {
    cwd: root,
    encoding: "utf8",
    env: { ...process.env, IAC_ROOT: directory, CALLS: calls },
  });
  assert.equal(result.status, 0, result.stderr);
  assert.equal(readFileSync(calls, "utf8"), "status\nstats:production\n");
});

test("the IaC guest transport receives the command and stdin unchanged", t => {
  const scratch = join(root, ".work/tmp");
  mkdirSync(scratch, { recursive: true });
  const directory = mkdtempSync(join(scratch, "guest-ssh-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  mkdirSync(join(directory, "bin"));
  writeFileSync(join(directory, "bin/iac"), [
    "#!/bin/sh",
    '[ "$1" = stats-guest ] || exit 1',
    'exec sh -c "${2#--guest-command=}"',
    "",
  ].join("\n"), { mode: 0o755 });
  const result = spawnSync("sh", ["deploy/native/guest-ssh.sh", "printf '<%s>\\n' \"$(cat)\""], {
    cwd: root,
    encoding: "utf8",
    env: { ...process.env, IAC_ROOT: directory },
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
