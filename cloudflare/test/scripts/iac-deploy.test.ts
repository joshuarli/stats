import { mkdirSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";
import assert from "node:assert/strict";
import { LOG_CALL, withWorkspace, type Outcome, type Workspace } from "./harness.ts";

const repo = join(dirname(fileURLToPath(import.meta.url)), "..", "..", "..");
const hostKeys = Object.keys((JSON.parse(readFileSync(join(repo, "deploy", "hosts.json"), "utf8")) as { hosts: Record<string, unknown> }).hosts);

await test("observer direct reads and mandatory agent deployments use the retained fleet", () => {
  assert.deepEqual(hostKeys.sort(), ["stats-recovery-vm", "stuff-primary", "threadripper"]);
  const probes: unknown = JSON.parse(readFileSync(join(repo, "deploy/observer/stuff-content.json"), "utf8"));
  assert.ok(Array.isArray(probes));
  let direct = 0;
  for (const probe of probes as unknown[]) {
    assert.ok(typeof probe === "object" && probe !== null && "path" in probe);
    if (probe.path !== "direct") continue;
    assert.ok("resolve" in probe);
    assert.equal(probe.resolve, "100.98.145.91");
    direct++;
  }
  assert.ok(direct > 0);
});

const IAC = `${LOG_CALL}[ "$1" != "$STUB_FAIL" ] || exit 1
case "$1" in
  package)
    tree=
    exe=
    out=
    rev=
    prev=
    for arg; do
      case "$prev" in
        --tree) tree=$arg ;;
        --executable) exe=$arg ;;
        --out) out=$arg ;;
        --revision) rev=$arg ;;
      esac
      prev=$arg
    done
    [ -x "$tree/$exe" ] || { echo "entry $exe is not executable" >&2; exit 1; }
    [ "$(cat "$tree/REVISION")" = "$rev" ] || { echo "REVISION differs from --revision" >&2; exit 1; }
    cp -R "$tree" "$STUB_STATE/packaged"
    mkdir -p "$out"
    ;;
  deploy)
    found=
    prev=
    for arg; do
      if [ "$prev" = --artifact ] && [ -d "$arg" ]; then found=1; fi
      prev=$arg
    done
    [ -n "$found" ] || { echo "no packaged artifact" >&2; exit 1; }
    ;;
esac
`;

const MAKE = `${LOG_CALL}[ -z "$STUB_FAIL_MAKE" ] || exit 1
mkdir -p dist
printf 'bundle\n' > dist/statsctl.mjs
`;

const argv = (line: string): string[] => line.trim().split(" ");
const flag = (line: string, name: string): string | undefined => argv(line)[argv(line).indexOf(name) + 1];
const treeOf = (workspace: Workspace): string => join(workspace.tmp, "..", "..");
const packaged = (workspace: Workspace, ...path: string[]): string => join(workspace.state, "packaged", ...path);
const mode = (path: string): number => statSync(path).mode & 0o777;

interface Setup {
  readonly env?: Record<string, string>;
  readonly beforeCommit?: (workspace: Workspace) => void;
  readonly afterCommit?: (workspace: Workspace) => void;
}

function deploy<T>(script: "observer/deploy.sh", args: readonly string[], setup: Setup, check: (outcome: Outcome, head: string, workspace: Workspace) => T): Promise<T> {
  return withWorkspace(async workspace => {
    workspace.installIac(IAC);
    workspace.install("make", MAKE);
    setup.beforeCommit?.(workspace);
    const head = await workspace.commit();
    setup.afterCommit?.(workspace);
    const outcome = await workspace.run(script, args, { IAC_ROOT: workspace.iacRoot, ...setup.env });
    return check(outcome, head, workspace);
  });
}

function assertDeployed(outcome: Outcome, workload: string, executable: string, head: string, before: readonly string[] = []): void {
  assert.equal(outcome.code, 0, outcome.stderr);
  assert.equal(outcome.log.length, before.length + 2, outcome.log.join("\n"));
  assert.deepEqual(outcome.log.slice(0, before.length).map(line => line.trim()), before);
  const [pack = "", release = ""] = outcome.log.slice(before.length);
  assert.deepEqual(argv(pack).slice(0, 3), ["iac", "package", workload]);
  assert.equal(flag(pack, "--executable"), executable);
  assert.equal(flag(pack, "--revision"), head);
  assert.deepEqual(argv(release).slice(0, 3), ["iac", "deploy", workload]);
  assert.equal(flag(release, "--artifact"), flag(pack, "--out"));
  assert.ok(argv(release).includes("--yes"));
  assert.deepEqual(outcome.leftovers, []);
}

function assertRefused(outcome: Outcome, message: RegExp): void {
  assert.notEqual(outcome.code, 0);
  assert.match(outcome.stderr, message);
  assert.equal(outcome.log.filter(line => line.startsWith("iac")).length, 0);
  assert.deepEqual(outcome.leftovers, []);
}

await test("observer/deploy.sh builds statsctl, stages the release tree and deploys stats:observer", async () => {
  await deploy("observer/deploy.sh", [], {}, (outcome, head, workspace) => {
    assertDeployed(outcome, "stats:observer", "statsctl", head, ["make --no-print-directory build-statsctl"]);
    assert.deepEqual(readdirSync(packaged(workspace)).sort(), ["REVISION", "observer.mjs", "runners.mjs", "statsctl", "statsctl.mjs", "stuff-content.json"]);
    assert.equal(readFileSync(packaged(workspace, "observer.mjs"), "utf8"), readFileSync(join(repo, "deploy", "observer", "observer.mjs"), "utf8"));
    assert.equal(readFileSync(packaged(workspace, "runners.mjs"), "utf8"), readFileSync(join(repo, "deploy", "observer", "runners.mjs"), "utf8"));
    assert.equal(readFileSync(packaged(workspace, "stuff-content.json"), "utf8"), readFileSync(join(repo, "deploy", "observer", "stuff-content.json"), "utf8"));
    assert.equal(readFileSync(packaged(workspace, "statsctl.mjs"), "utf8"), "bundle\n");
    assert.equal(readFileSync(packaged(workspace, "REVISION"), "utf8"), `${head}\n`);
    assert.equal(readFileSync(packaged(workspace, "statsctl"), "utf8"), '#!/bin/sh\nexec /opt/stats-observer/node-v26.13.1-linux-x64-musl/bin/node "$(dirname "$0")/statsctl.mjs" "$@"\n');
    assert.equal(mode(packaged(workspace, "statsctl")), 0o755);
  });
});

await test("observer/deploy.sh refuses a dirty tree and never ships a stale or failed build", async () => {
  await deploy("observer/deploy.sh", [], { afterCommit: workspace => writeFileSync(join(treeOf(workspace), "deploy", "observer", "stuff-content.json"), "[]\n") }, outcome => {
    assertRefused(outcome, /Commit tracked changes/u);
    assert.equal(outcome.log.length, 0);
  });
  await deploy("observer/deploy.sh", [], {
    env: { STUB_FAIL_MAKE: "1" },
    afterCommit: workspace => {
      mkdirSync(join(treeOf(workspace), "dist"), { recursive: true });
      writeFileSync(join(treeOf(workspace), "dist", "statsctl.mjs"), "stale\n");
    },
  }, outcome => {
    assert.notEqual(outcome.code, 0);
    assert.deepEqual(outcome.log.map(line => argv(line)[0]), ["make"]);
    assert.deepEqual(outcome.leftovers, []);
  });
});
