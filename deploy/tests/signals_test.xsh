use helper as h

const BLOCKING = r"""printf '%s\n' "CALL_TAG" >> "$STUB_LOG"
touch "$STUB_BLOCKED"
turns=0
while [ ! -e "$STUB_BLOCKED.signalled" ] && [ "$turns" -lt 300 ]; do sleep 0.1; turns=$((turns + 1)); done
"""

# An iac that needs a second to stop, and still reads the stage while it does.
const STOPPING_IAC = r"""trap 'sleep 1; [ -d "$4" ] && echo "stage kept until iac ended" >> "$STUB_LOG"; exit 1' HUP INT TERM
echo "iac package" >> "$STUB_LOG"
touch "$STUB_BLOCKED"
turns=0
while [ "$turns" -lt 300 ]; do sleep 0.1; turns=$((turns + 1)); done
"""

proc copy_sources(from: Path, to: Path) {
  for entry in fs.children(from)? { if entry.kind == "file" { h.copy_file(entry.path, to / entry.name) } }
}

proc blocking_stub(bin: Path, name: Str, tag: Str) {
  h.install_stub(bin, name, BLOCKING.replace("CALL_TAG", with: tag))
}

proc signal_run(ctx, kind: Str, script: Path, script_args: List[Str], iac_needed: Bool, signal_name: Str, signal_number: Int) {
  let directory = test.temp_dir(ctx, name: f"signal-{kind}-{signal_name}")?
  let tree = directory / "tree"
  let bin = directory / "bin"
  let state = directory / "state"
  let tmp = tree / ".work/tmp"
  for path in [tree / "deploy", tree / "deploy/native", tree / "agent/dist", tree / "fixtures/v2/frames", bin, state, tmp] {
    path.mkdir()?
  }
  blocking_stub(bin, "ssh", "ssh")
  blocking_stub(bin, "curl", "curl")
  let iac_root = directory / "iac"
  if iac_needed {
    (iac_root / "bin").mkdir()?
    h.install_stub(iac_root / "bin", "iac", STOPPING_IAC)
  }
  if kind == "deploy-host" {
    h.copy_file(p"deploy/hosts.json", tree / "deploy/hosts.json")
    h.copy_file(p"deploy/deploy-host.xsh", tree / "deploy/deploy-host.xsh")
    (tree / "agent/Cargo.toml").write("version = \"9.9.9\"\n")?
    (tree / "agent/dist/stats-9.9.9-x86_64-unknown-linux-musl").write("binary")?
    let _ = h.commit_tree(tree)?
  } else if kind == "recovery" {
    h.copy_file(p"deploy/native/recovery-deploy.xsh", tree / "deploy/native/recovery-deploy.xsh")
    (tree / "deploy/native/stats-recovery-vm-watchdog.xsh").write("#!/bin/sh\nexit 0\n")?
    let _ = h.commit_tree(tree)?
  } else if kind == "production" {
    h.copy_file(p"deploy/native/deploy.xsh", tree / "deploy/native/deploy.xsh")
    h.copy_file(p"xsht-config.ini", tree / "xsht-config.ini")
    for name in ["xsh-server", "xsh-receiver", "xsh-observe", "xsh-dashboard", "xsh-statsctl"] {
      let source = tree / "packages" / name / "source.xsh"
      source.parent().mkdir()?
      source.write("# content\n")?
    }
    let _ = h.commit_tree(tree)?
  } else if kind == "observer" {
    copy_sources(p"deploy/observer", tree / "deploy/observer")
    copy_sources(p"packages/xsh-statsctl", tree / "packages/xsh-statsctl")
    let _ = h.commit_tree(tree)?
  } else if kind == "smoke" {
    h.copy_file(p"deploy/deployed-smoke.xsh", tree / "deploy/deployed-smoke.xsh")
    h.copy_file(p"fixtures/v2/frames/minimal.stb2", tree / "fixtures/v2/frames/minimal.stb2")
  } else {
    h.copy_file(p"deploy/hosts.json", tree / "deploy/hosts.json")
    h.copy_file(p"deploy/add-host.xsh", tree / "deploy/add-host.xsh")
    (tree / "agent/Cargo.toml").write("version = \"9.9.9\"\n")?
    (tree / "agent/target/release").mkdir()?
    (tree / "agent/target/release/stats").write("binary")?
  }
  let log = state / "log"
  log.write("")?
  let env: Record = {
    PATH: h.tool_path(bin),
    TMPDIR: tmp.display(),
    STUB_BLOCKED: (state / "blocked").display(),
    STUB_LOG: log.display(),
    IAC_ROOT: if iac_needed { iac_root.display() } else { "" },
    STATS_URL: "http://127.0.0.1:1",
    STATS_GUEST_DATA_DIR: (directory / "data").display(),
  }
  let xsh = process.which("xsh")?
  let actual_script = tree / script
  var argv: List[Str] = [xsh.display(), actual_script.display()]
  argv += script_args
  let plan = process.command_argv(xsh, argv, cwd: if kind == "production" { tree } else { p"." }, env: env, stdin: b"")
  let child = spawn plan?
  var reaped = false
  defer { if !reaped { child.cancel(signal: "KILL", kill_after: 0ms) } }
  let blocked = state / "blocked"
  var waited = 0
  while !blocked.exists()? and waited < 1500 {
    time.sleep(10ms)?
    waited += 1
  }
  if !blocked.exists()? {
    fail f"{kind}: never blocked"
  }
  process.kill(child.pid, signal: signal_name)
  (state / "blocked.signalled").write("")?
  guard let result = process.wait_timeout([child], 15s)? else { fail f"{kind}: did not stop" }
  reaped = true
  assert result.status.signaled(), f"{kind} exited instead of dying by signal"
  assert result.status.signal_number()? == signal_number
  let leftovers: List[Str] = collect { for entry in fs.children(tmp)? { yield entry.name } }
  let left_text = leftovers.join(", ")
  assert leftovers.is_empty(), f"{kind}: left {left_text}"
  let lines = match log.read_lines() { Ok(value) => value, Err(_) => [] }
  let line_text = lines.join("|")
  let expected = if iac_needed { ["iac package", "stage kept until iac ended"] } else if kind == "smoke" { ["curl"] } else { ["ssh"] }
  assert lines == expected, f"{kind}: {line_text}"
}

test signals_clean_scratch_and_reraises { |ctx|
  for item in [
    {kind: "smoke", script: p"deploy/deployed-smoke.xsh", args: []},
    {kind: "add-host", script: p"deploy/add-host.xsh", args: ["lab", "root@lab"]},
    {kind: "deploy-host", script: p"deploy/deploy-host.xsh", args: ["threadripper"]},
    {kind: "recovery", script: p"deploy/native/recovery-deploy.xsh", args: []},
    {kind: "production", script: p"deploy/native/deploy.xsh", args: []},
    {kind: "observer", script: p"deploy/observer/deploy.xsh", args: []},
  ] {
    for sig in [{name: "HUP", number: 1}, {name: "INT", number: 2}, {name: "TERM", number: 15}] {
      signal_run(ctx, item.kind, item.script, item.args, item.kind in ["deploy-host", "recovery", "production", "observer"], sig.name, sig.number)
    }
  }
}

test signal_before_scratch_exists_removes_nothing { |ctx|
  let directory = test.temp_dir(ctx, name: "signal-before-scratch")?
  let tree = directory / "tree"
  let bin = directory / "bin"
  let state = directory / "state"
  let sentinel = directory / "sentinel"
  for path in [tree / "deploy", bin, state, sentinel] { path.mkdir()? }
  (sentinel / "keep").write("keep\n")?
  h.copy_file(p"deploy/hosts.json", tree / "deploy/hosts.json")
  h.copy_file(p"deploy/deploy-host.xsh", tree / "deploy/deploy-host.xsh")
  h.install_stub(bin, "iac", "exit 0\n")
  blocking_stub(bin, "git", "git")
  (state / "log").write("")?
  let env: Record = {
    PATH: h.tool_path(bin),
    STUB_BLOCKED: (state / "blocked").display(),
    STUB_LOG: (state / "log").display(),
    IAC_ROOT: "",
    STATS_SCRATCH_DIR: sentinel.display(),
    STATS_SCRATCH_PARENT: directory.display(),
  }
  let xsh = process.which("xsh")?
  let plan = process.command_argv(xsh, [xsh.display(), (tree / "deploy/deploy-host.xsh").display(), "threadripper"], cwd: p".", env: env, stdin: b"")
  let child = spawn plan?
  var reaped = false
  defer { if !reaped { child.cancel(signal: "KILL", kill_after: 0ms) } }
  let blocked = state / "blocked"
  var waited = 0
  while !blocked.exists()? and waited < 1500 { time.sleep(10ms)?; waited += 1 }
  assert blocked.exists()?, "deploy-host never reached git"
  process.kill(child.pid, signal: "TERM")
  (state / "blocked.signalled").write("")?
  guard let result = process.wait_timeout([child], 15s)? else { fail "deploy-host did not stop" }
  reaped = true
  assert result.status.signaled() and result.status.signal_number()? == 15
  assert (sentinel / "keep").exists()?
  assert (sentinel / "keep").read_text()? == "keep\n"
}
