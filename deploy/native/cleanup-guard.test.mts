import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { test } from "node:test";

const root = fileURLToPath(new URL("../..", import.meta.url)).replace(/\/$/u, "");
const guard = "deploy/native/cleanup-guard.sh";

function scenario() {
  const directory = mkdtempSync(join(tmpdir(), "cleanup-guard-"));
  const target = join(directory, "recovery");
  const bin = join(directory, "bin");
  const proc = join(directory, "proc");
  mkdirSync(target); mkdirSync(bin); mkdirSync(join(proc, "4242"), { recursive: true });
  writeFileSync(join(bin, "pgrep"), `#!/bin/sh\necho 4242\n`, { mode: 0o755 });
  return { directory, target, bin, proc };
}

function run(target: string, config: string, bin: string, proc: string) {
  return spawnSync("sh", [guard, target, config], {
    cwd: root,
    encoding: "utf8",
    env: { ...process.env, PATH: `${bin}:/usr/bin:/bin`, GUARD_PROC_ROOT: proc }
  });
}

test("cleanup guard allows an unreferenced directory", () => {
  const s = scenario();
  const config = join(s.directory, "conf");
  writeFileSync(config, `recovery_dir=/elsewhere\n`);
  const result = run(s.target, config, s.bin, s.proc);
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, /not referenced/u);
});

test("cleanup guard refuses a configured live recovery directory", () => {
  const s = scenario();
  const config = join(s.directory, "conf");
  writeFileSync(config, `recovery_dir="${s.target}"\n`);
  const result = run(s.target, config, s.bin, s.proc);
  assert.equal(result.status, 1);
  assert.match(result.stderr, /refusing to remove/u);
  assert.match(result.stderr, /recovery_dir/u);
});

test("cleanup guard refuses a qemu process whose cwd is the directory", () => {
  const s = scenario();
  const config = join(s.directory, "conf");
  writeFileSync(config, `recovery_dir=/elsewhere\n`);
  symlinkSync(s.target, join(s.proc, "4242", "cwd"));
  writeFileSync(join(s.proc, "4242", "cmdline"), "qemu-system-x86_64\0-daemonize\0");
  const result = run(s.target, config, s.bin, s.proc);
  assert.equal(result.status, 1);
  assert.match(result.stderr, /cwd/u);
});

test("cleanup guard refuses a qemu command line naming a file in the directory", () => {
  const s = scenario();
  const config = join(s.directory, "conf");
  writeFileSync(config, `recovery_dir=/elsewhere\n`);
  symlinkSync("/tmp", join(s.proc, "4242", "cwd"));
  writeFileSync(join(s.proc, "4242", "cmdline"), `qemu-system-x86_64\0-drive\0file=${join(s.target, "stats.qcow2")}\0`);
  const result = run(s.target, config, s.bin, s.proc);
  assert.equal(result.status, 1);
  assert.match(result.stderr, /references a file/u);
});
