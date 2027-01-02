use helper as h

const LOG_FUNCTION = r"""log() { name=$1; shift; { printf '%s' "$name"; for arg; do printf ' [%s]' "$arg"; done; printf '\n'; } >> "$STUB_LOG"; }
"""
const IAC_BODY = r"""log iac "$@"
[ "$1" != "$STUB_FAIL" ] || exit 1
case "$1" in
  package)
    tree=; exe=; out=; rev=; prev=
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
    rm -rf "$STUB_STATE/packaged"
    cp -R "$tree" "$STUB_STATE/packaged"
    mkdir -p "$out" ;;
  deploy)
    found=; prev=
    for arg; do
      if [ "$prev" = --artifact ] && [ -d "$arg" ]; then found=1; fi
      prev=$arg
    done
    [ -n "$found" ] || { echo "no packaged artifact" >&2; exit 1; } ;;
esac
"""

type Workspace = {tree: Path, bin: Path, state: Path, iac_root: Path, log: Path}

proc lines_or_empty(path: Path) -> List[Str] {
  match path.read_lines() {
    Ok(lines) => lines
    Err(_) => []
  }
}

proc sorted_names(dir: Path) -> List[Str] {
  let names: List[Str] = collect {
    for entry in fs.children(dir)? {
      yield entry.name
    }
  }
  return names |> sort()
}

proc deploy_host_workspace(ctx, name: Str) -> Workspace {
  let directory = test.temp_dir(ctx, name: name)?
  let tree = directory / "tree"
  let bin = directory / "bin"
  let state = directory / "state"
  let iac_root = directory / "iac"
  for path in [tree / "deploy", bin, state, tree / "agent/dist"] {
    path.mkdir()?
  }
  (iac_root / "bin").mkdir()?
  h.copy_file(p"deploy/hosts.json", tree / "deploy/hosts.json")
  h.copy_file(p"deploy/deploy-host.xsh", tree / "deploy/deploy-host.xsh")
  (tree / "agent/Cargo.toml").write("version = \"9.9.9\"\n")?
  (tree / "agent/dist/stats-9.9.9-x86_64-unknown-linux-musl").write("binary")?
  let log = directory / "calls"
  log.write("")?
  h.install_stub(iac_root / "bin", "iac", LOG_FUNCTION + IAC_BODY)
  return Workspace(tree: tree, bin: bin, state: state, iac_root: iac_root, log: log)
}

test deploy_host_packages_agent_for_inventory_hosts { |ctx|
  let workspace = deploy_host_workspace(ctx, "deploy-host")
  let head = h.commit_tree(workspace.tree)?
  let env: Record = {
    PATH: h.tool_path(workspace.bin),
    IAC_ROOT: workspace.iac_root.display(),
    STUB_STATE: workspace.state.display(),
    STUB_LOG: workspace.log.display(),
    STUB_FAIL: "",
  }
  let result = h.run_script(ctx.xsh_bin, workspace.tree / "deploy/deploy-host.xsh", ["threadripper"], env, p".", b"")?
  assert result.code == 0, result.stderr
  let calls = lines_or_empty(workspace.log)
  assert calls.len() == 2, calls.join("\n")
  assert calls[0].starts_with("iac [package] [stats:agent-threadripper] [--tree] ")
  assert f"[--revision] [{head}]" in calls[0]
  assert calls[0].ends_with(" [--executable] [stats]")
  assert calls[1].starts_with("iac [deploy] [stats:agent-threadripper] [--artifact] ")
  assert calls[1].ends_with(" [--yes]")
  let package_out = calls[0].split(" [--out] [")[1].split("] [--revision]")[0]
  assert f"[--artifact] [{package_out}]" in calls[1]
  assert tree_entries(workspace.tree / ".work/tmp").is_empty()
  let packaged = workspace.state / "packaged"
  assert sorted_names(packaged) == ["REVISION", "stats"]
  assert (packaged / "stats").read_text()? == "binary"
  assert ((packaged / "stats").metadata()?.mode.bit_and(0o777)) == 0o755
  assert (packaged / "REVISION").read_text()? == head + "\n"
}

test deploy_host_rollback_calls_iac_only { |ctx|
  let workspace = deploy_host_workspace(ctx, "deploy-host-rollback")
  (workspace.tree / "agent/dist").remove()?
  let env: Record = {
    PATH: h.tool_path(workspace.bin),
    IAC_ROOT: workspace.iac_root.display(),
    STUB_STATE: workspace.state.display(),
    STUB_LOG: workspace.log.display(),
    STUB_FAIL: "",
  }
  let result = h.run_script(ctx.xsh_bin, workspace.tree / "deploy/deploy-host.xsh", ["threadripper", "--rollback"], env, p".", b"")?
  assert result.code == 0, result.stderr
  assert lines_or_empty(workspace.log) == ["iac [rollback] [stats:agent-threadripper] [--yes]"]
}

test deploy_host_refusals_leave_no_state { |ctx|
  for scenario in ["dirty", "missing", "unknown", "iac"] {
    let workspace = deploy_host_workspace(ctx, f"deploy-host-{scenario}")?
    if scenario == "missing" {
      (workspace.tree / "agent/dist").remove()?
    }
    let _ = h.commit_tree(workspace.tree)?
    if scenario == "dirty" {
      (workspace.tree / "agent/Cargo.toml").write("version = \"9.9.10\"\n")?
    }
    var iac_env = workspace.iac_root.display()
    if scenario == "iac" {
      iac_env = ""
    }
    let env: Record = {
      PATH: h.tool_path(workspace.bin),
      IAC_ROOT: iac_env,
      STUB_STATE: workspace.state.display(),
      STUB_LOG: workspace.log.display(),
      STUB_FAIL: "",
    }
    let host = if scenario == "unknown" { "nosuch" } else { "threadripper" }
    let result = h.run_script(ctx.xsh_bin, workspace.tree / "deploy/deploy-host.xsh", [host], env, p".", b"")?
    assert result.code != 0
    if scenario == "dirty" {
      assert rx"Commit tracked changes".matches(result.stderr)
    } else if scenario == "missing" {
      assert rx"missing .*stats-9\.9\.9-x86_64-unknown-linux-musl; run xsh tasks.xsh -- agent-build".matches(result.stderr)
    } else if scenario == "unknown" {
      assert rx"nosuch is not a host in deploy/hosts\.json".matches(result.stderr)
    } else {
      assert rx"IAC_ROOT".matches(result.stderr)
    }
    assert lines_or_empty(workspace.log).is_empty()
    assert tree_entries(workspace.tree / ".work/tmp").is_empty()
  }
}

test deploy_host_package_failure_removes_stage { |ctx|
  let workspace = deploy_host_workspace(ctx, "deploy-host-package-fail")
  let _ = h.commit_tree(workspace.tree)?
  let env: Record = {
    PATH: h.tool_path(workspace.bin),
    IAC_ROOT: workspace.iac_root.display(),
    STUB_STATE: workspace.state.display(),
    STUB_LOG: workspace.log.display(),
    STUB_FAIL: "package",
  }
  let result = h.run_script(ctx.xsh_bin, workspace.tree / "deploy/deploy-host.xsh", ["threadripper"], env, p".", b"")?
  assert result.code != 0
  let calls = lines_or_empty(workspace.log)
  assert calls.len() == 1 and calls[0].starts_with("iac [package] ")
  assert tree_entries(workspace.tree / ".work/tmp").is_empty()
}

test recovery_deploy_stages_watchdog_and_refuses_dirty_tree { |ctx|
  let directory = test.temp_dir(ctx, name: "recovery-deploy")?
  let tree = directory / "tree"
  let bin = directory / "bin"
  let state = directory / "state"
  let iac_root = directory / "iac"
  for path in [tree / "deploy/native", bin, state, tree / ".work/tmp"] {
    path.mkdir()?
  }
  (iac_root / "bin").mkdir()?
  h.copy_file(p"deploy/native/recovery-deploy.xsh", tree / "deploy/native/recovery-deploy.xsh")
  (tree / "deploy/native/stats-recovery-vm-watchdog.xsh").write("#!/bin/sh\nexit 0\n")?
  let log = directory / "calls"
  log.write("")?
  h.install_stub(iac_root / "bin", "iac", LOG_FUNCTION + IAC_BODY)
  let head = h.commit_tree(tree)?
  let env: Record = {
    PATH: h.tool_path(bin),
    IAC_ROOT: iac_root.display(),
    STUB_STATE: state.display(),
    STUB_LOG: log.display(),
    STUB_FAIL: "",
  }
  let result = h.run_script(ctx.xsh_bin, tree / "deploy/native/recovery-deploy.xsh", [], env, p".", b"")?
  assert result.code == 0, result.stderr
  let calls = lines_or_empty(log)
  assert calls.len() == 2
  assert calls[0].starts_with("iac [package] [stats:recovery] [--tree] ")
  assert f"[--revision] [{head}]" in calls[0]
  assert calls[0].ends_with(" [--executable] [stats-recovery-vm-watchdog]")
  assert calls[1].starts_with("iac [deploy] [stats:recovery] [--artifact] ")
  assert calls[1].ends_with(" [--yes]")
  let packaged = state / "packaged"
  assert sorted_names(packaged) == ["REVISION", "stats-recovery-vm-watchdog"]
  assert (packaged / "stats-recovery-vm-watchdog").read_text()? == "#!/bin/sh\nexit 0\n"
  assert ((packaged / "stats-recovery-vm-watchdog").metadata()?.mode.bit_and(0o777)) == 0o755
  assert (packaged / "REVISION").read_text()? == head + "\n"
  assert tree_entries(tree / ".work/tmp").is_empty()

  (tree / "deploy/native/stats-recovery-vm-watchdog.xsh").write("#!/bin/sh\nexit 1\n")?
  (log).write("")?
  let refused = h.run_script(ctx.xsh_bin, tree / "deploy/native/recovery-deploy.xsh", [], env, p".", b"")?
  assert refused.code != 0
  assert rx"Commit tracked changes".matches(refused.stderr)
  assert lines_or_empty(log).is_empty()
  assert tree_entries(tree / ".work/tmp").is_empty()
}

proc tree_entries(dir: Path) -> List[Str] {
  match dir.kind() {
    Ok(kind) => {
      if kind != "dir" {
        return []
      }
    }
    Err(_) => { return [] }
  }
  return sorted_names(dir)
}
