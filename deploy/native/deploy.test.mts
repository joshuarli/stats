import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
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

const COMMIT = "0123456789abcdef0123456789abcdef01234567";
const SHA12 = COMMIT.slice(0, 12);
const SHA8 = COMMIT.slice(0, 8);
const TOKEN_FILE = "/tmp/stats-service-credential.json";
const LOG_FUNCTION = `
log() { name=$1; shift; { printf '%s' "$name"; for arg; do printf ' [%s]' "$arg"; done; printf '\\n'; } >> "$STUB_LOG"; }
`;

function productionDeploy(extra: Record<string, string> = {}) {
  const scratch = join(root, ".work/tmp");
  mkdirSync(scratch, { recursive: true });
  const directory = mkdtempSync(join(scratch, "native-production-"));
  const tree = join(directory, "tree");
  const bin = join(directory, "bin");
  const iacRoot = join(directory, "iac");
  const log = join(directory, "calls");
  const stub = (path: string, body: string): void => {
    writeFileSync(path, `#!/bin/sh\n${LOG_FUNCTION}${body}\n`, { mode: 0o755 });
  };
  try {
    for (const path of [join(tree, "deploy/native"), join(tree, "cloudflare/.cloudflare/native-assets/assets"), join(tree, ".work/tmp"), bin, join(iacRoot, "bin")]) mkdirSync(path, { recursive: true });
    writeFileSync(join(tree, "cloudflare/.cloudflare/native-assets/index.html"), "index\n");
    writeFileSync(join(tree, "cloudflare/.cloudflare/native-assets/assets/app.js"), "app\n");
    writeFileSync(join(tree, "deploy/native/deploy.sh"), readFileSync(join(root, "deploy/native/deploy.sh"), "utf8"));
    writeFileSync(log, "");
    stub(join(bin, "git"), [
      'case "$*" in',
      '  "rev-parse --show-toplevel") printf \'%s\\n\' "$STUB_ROOT" ;;',
      '  "rev-parse HEAD") printf \'%s\\n\' "$STUB_COMMIT" ;;',
      '  "status --porcelain --untracked-files=no") ;;',
      '  *) echo "unexpected git $*" >&2; exit 1 ;;',
      'esac',
    ].join("\n"));
    stub(join(bin, "date"), 'printf \'%s\\n\' "$STUB_DATE"');
    stub(join(bin, "pnpm"), [
      'log pnpm "$@"',
      'case "$*" in',
      '  *build:native*)',
      '    mkdir -p "$STUB_ROOT/.work/tmp/node-bundle"',
      '    printf \'bundle\\n\' > "$STUB_ROOT/.work/tmp/node-bundle/main.mjs" ;;',
      '  *"statsctl deploy mark"*)',
      '    if [ -n "${STUB_FAIL_MARKER:-}" ]; then echo "simulated marker failure" >&2; exit "$STUB_FAIL_MARKER"; fi ;;',
      'esac',
    ].join("\n"));
    stub(join(iacRoot, "bin/iac"), [
      'log iac "$@"',
      'case "$1" in',
      '  package)',
      '    out=; prev=',
      '    tree=; for arg; do [ "$prev" = --out ] && out=$arg; [ "$prev" = --tree ] && tree=$arg; prev=$arg; done',
      '    (cd "$tree" && find . -type f | sort) > "$STUB_LOG.tree"',
      '    mkdir -p "$out" ;;',
      '  deploy)',
      '    if [ -n "${STUB_FAIL_DEPLOY:-}" ]; then echo "simulated deploy failure" >&2; exit "$STUB_FAIL_DEPLOY"; fi ;;',
      'esac',
    ].join("\n"));
    const result = spawnSync("sh", [join(tree, "deploy/native/deploy.sh")], {
      cwd: tree,
      encoding: "utf8",
      env: {
        ...process.env,
        PATH: `${bin}:/usr/bin:/bin`,
        IAC_ROOT: iacRoot,
        STUB_ROOT: tree,
        STUB_COMMIT: COMMIT,
        STUB_DATE: "2026-12-20T12:34:56Z",
        STUB_LOG: log,
        STATS_DEPLOY_TOKEN_FILE: TOKEN_FILE,
        ...extra,
      },
    });
    const calls = readFileSync(log, "utf8").trim().split("\n").filter(Boolean);
    const leftovers = readdirSync(join(tree, ".work/tmp")).filter(name => name.startsWith("native-release"));
    const packaged = existsSync(`${log}.tree`) ? readFileSync(`${log}.tree`, "utf8").trim().split("\n") : [];
    return { result, calls, leftovers, packaged };
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
}

test("production deploy records one deployment marker for the activated release after iac deploy", () => {
  const { result, calls, leftovers, packaged } = productionDeploy();
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(packaged, [
    "./REVISION",
    "./cloudflare/.cloudflare/output/v0/workers/default/assets/assets/app.js",
    "./cloudflare/.cloudflare/output/v0/workers/default/assets/index.html",
    "./cloudflare/src/node/main.mjs",
  ]);
  assert.equal(result.stderr, "");
  assert.deepEqual(leftovers, []);
  assert.equal(calls[0], "pnpm [--dir] [cloudflare] [build:native]");
  assert.match(calls[1]!, /^iac \[package\] \[stats:production\] \[--tree\] .* \[--revision\] \[0123456789abcdef0123456789abcdef01234567\] \[--executable\] \[cloudflare\/src\/node\/main\.mjs\]$/u);
  assert.match(calls[2]!, /^iac \[deploy\] \[stats:production\] \[--artifact\] .* \[--yes\]$/u);
  assert.equal(calls.filter(line => line.includes("statsctl] [deploy] [mark]")).length, 1);
  assert.ok(calls.findIndex(line => line.includes("iac [deploy] [stats:production]")) < calls.findIndex(line => line.includes("statsctl] [deploy] [mark]")));
  assert.equal(calls[3], `pnpm [--dir] [cloudflare] [-s] [statsctl] [deploy] [mark] [--service] [stats] [--version] [stats-node-${SHA12}] [--message] [iac deploy ${SHA12}] [--marker-id] [production:threadripper:2026-12-20T12:34:56Z-${SHA8}] [--token-file] [${TOKEN_FILE}]`);
});

test("a marker failure is loud and leaves the healthy activation in place", () => {
  const { result, calls, leftovers } = productionDeploy({ STUB_FAIL_MARKER: "3" });
  assert.equal(result.status, 3, result.stderr);
  assert.deepEqual(leftovers, []);
  assert.equal(calls.filter(line => line.includes("iac [deploy] [stats:production]")).length, 1);
  assert.equal(calls.filter(line => line.includes("statsctl] [deploy] [mark]")).length, 1);
  assert.equal(calls.some(line => line.includes("iac [rollback]")), false);
  assert.match(result.stderr, new RegExp(`deploy: ERROR: marker for release stats-node-${SHA12} failed \\(exit 3\\); the healthy activation was left in place and was not rolled back`, "u"));
  assert.match(result.stderr, /simulated marker failure/u);
});

test("a failed activation records no deployment marker", () => {
  const { result, calls, leftovers } = productionDeploy({ STUB_FAIL_DEPLOY: "1" });
  assert.notEqual(result.status, 0);
  assert.deepEqual(leftovers, []);
  assert.equal(calls.filter(line => line.includes("iac [deploy] [stats:production]")).length, 1);
  assert.equal(calls.some(line => line.includes("statsctl] [deploy] [mark]")), false);
  assert.match(result.stderr, /simulated deploy failure/u);
});
