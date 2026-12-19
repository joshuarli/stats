import { mkdirSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";
import assert from "node:assert/strict";
import { ARTIFACT, LOG_CALL, WATCHDOG, withWorkspace, type Outcome, type Script, type Workspace } from "./harness.ts";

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

function deploy<T>(script: Script, args: readonly string[], setup: Setup, check: (outcome: Outcome, head: string, workspace: Workspace) => T): Promise<T> {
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

await test("deploy-host.sh packages the agent for every inventory host and deploys the packaged artifact", async () => {
  assert.ok(hostKeys.length > 0);
  for (const key of hostKeys) {
    await deploy("deploy-host.sh", [key], {}, (outcome, head, workspace) => {
      assertDeployed(outcome, `stats:agent-${key}`, "stats", head);
      assert.deepEqual(readdirSync(packaged(workspace)).sort(), ["REVISION", "stats"]);
      assert.equal(readFileSync(packaged(workspace, "stats"), "utf8"), ARTIFACT);
      assert.equal(mode(packaged(workspace, "stats")), 0o755);
      assert.equal(readFileSync(packaged(workspace, "REVISION"), "utf8"), `${head}\n`);
    });
  }
});

await test("deploy-host.sh --rollback only calls iac rollback, with no tree or artifact needed", async () => {
  await withWorkspace(async workspace => {
    workspace.installIac(IAC);
    rmSync(join(treeOf(workspace), "agent", "dist"), { recursive: true, force: true });
    const outcome = await workspace.run("deploy-host.sh", ["threadripper", "--rollback"], { IAC_ROOT: workspace.iacRoot });
    assert.equal(outcome.code, 0, outcome.stderr);
    assert.deepEqual(outcome.log.map(line => line.trim()), ["iac rollback stats:agent-threadripper --yes"]);
  });
});

await test("deploy-host.sh refuses a dirty tracked tree, a missing artifact, an unknown host and a missing iac", async () => {
  await deploy("deploy-host.sh", ["threadripper"], { afterCommit: workspace => writeFileSync(join(treeOf(workspace), "agent", "Cargo.toml"), 'version = "9.9.10"\n') }, outcome => assertRefused(outcome, /Commit tracked changes/u));
  await deploy("deploy-host.sh", ["threadripper"], { beforeCommit: workspace => rmSync(join(treeOf(workspace), "agent", "dist"), { recursive: true }) }, outcome => assertRefused(outcome, /missing .*stats-9\.9\.9-x86_64-unknown-linux-musl; run make agent-build/u));
  await deploy("deploy-host.sh", ["nosuch"], {}, outcome => assertRefused(outcome, /nosuch is not a host in deploy\/hosts\.json/u));
  await deploy("deploy-host.sh", ["threadripper"], { env: { IAC_ROOT: "" } }, outcome => assertRefused(outcome, /IAC_ROOT/u));
});

await test("deploy-host.sh does not deploy when packaging fails and still removes its stage", async () => {
  await deploy("deploy-host.sh", ["threadripper"], { env: { STUB_FAIL: "package" } }, outcome => {
    assert.notEqual(outcome.code, 0);
    assert.deepEqual(outcome.log.map(line => argv(line)[1]), ["package"]);
    assert.deepEqual(outcome.leftovers, []);
  });
});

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

await test("native/recovery-deploy.sh stages the watchdog and deploys stats:recovery", async () => {
  await deploy("native/recovery-deploy.sh", [], {}, (outcome, head, workspace) => {
    assertDeployed(outcome, "stats:recovery", "stats-recovery-vm-watchdog", head);
    assert.deepEqual(readdirSync(packaged(workspace)).sort(), ["REVISION", "stats-recovery-vm-watchdog"]);
    assert.equal(readFileSync(packaged(workspace, "stats-recovery-vm-watchdog"), "utf8"), WATCHDOG);
    assert.equal(mode(packaged(workspace, "stats-recovery-vm-watchdog")), 0o755);
    assert.equal(readFileSync(packaged(workspace, "REVISION"), "utf8"), `${head}\n`);
  });
});

await test("native/recovery-deploy.sh refuses a dirty tree", async () => {
  await deploy("native/recovery-deploy.sh", [], { afterCommit: workspace => writeFileSync(join(treeOf(workspace), "deploy", "native", "stats-recovery-vm-watchdog"), "#!/bin/sh\nexit 1\n") }, outcome => assertRefused(outcome, /Commit tracked changes/u));
});

await test("add-host.sh refuses a host that iac deploys", async () => {
  await withWorkspace(async workspace => {
    const outcome = await workspace.run("add-host.sh", [hostKeys[0] ?? "", "root@lab"], {});
    assert.equal(outcome.code, 1);
    assert.match(outcome.stderr, /deployed by iac; run make deploy-host-/u);
    assert.equal(outcome.log.length, 0);
  });
});
