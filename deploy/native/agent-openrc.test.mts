import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

const unit = fileURLToPath(new URL("../../agent/contrib/openrc/stats", import.meta.url));

function startupArgs(help: string) {
  const directory = mkdtempSync(join(tmpdir(), "stats-setpriv-"));
  const setpriv = join(directory, "setpriv");
  try {
    writeFileSync(setpriv, `#!/bin/sh\nprintf '%s\\n' '${help}'\n`, { mode: 0o700 });
    const run = spawnSync("sh", ["-c", `
      . "$1"
      command="$2"
      id() { printf '42\\n'; }
      mount() { printf 'tracefs\\n'; }
      checkpath() { printf 'checkpath %s\\n' "$*"; }
      start_pre
      printf 'user=%s\\n' "\${command_user:-}"
      printf '%s\\n' "$command_args"
    `, "sh", unit, setpriv], { encoding: "utf8", timeout: 5000 });
    assert.equal(run.status, 0, run.stderr);
    return run.stdout;
  } finally {
    rmSync(directory, { recursive: true });
  }
}

const socketDirectory = "checkpath -d -m 0755 -o stats:stats /run/stats\n";

test("BusyBox setpriv starts stats as an unprivileged OpenRC user", () => {
  assert.equal(startupArgs("--nnp --inh-caps --ambient-caps"),
    `${socketDirectory}user=stats:stats\n--nnp /usr/local/bin/stats --config /etc/stats/agent.json\n`);
});

test("util-linux setpriv retains the optional tracefs capabilities", () => {
  assert.equal(startupArgs("--bounding-set --nnp --reuid --regid"),
    `${socketDirectory}tracefs\nuser=\n--bounding-set=-all,+bpf,+perfmon --inh-caps=+bpf,+perfmon --ambient-caps=+bpf,+perfmon --reuid=stats --regid=stats --clear-groups /usr/local/bin/stats --config /etc/stats/agent.json\n`);
});
