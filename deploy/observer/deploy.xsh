#!/usr/bin/env xsh
##! Stage the observer release tree and deploy it through IaC.

if args.len() != 0 {
  eprint "usage: deploy/observer/deploy.xsh"
  exit 2
}

let iac_root = env.get("IAC_ROOT") ?? ""
var iac: Path = p""
if iac_root != "" {
  iac = fp"{iac_root}/bin/iac"
} else {
  let found = process.which("iac")
  if found is Err(_) {
    eprint "Set IAC_ROOT to an IaC checkout with bin/iac, or put iac on PATH."
    exit 1
  }
  iac = found?
}
let iac_info = match iac.metadata() {
  Ok(value) => value,
  Err(_) => {
    eprint "Set IAC_ROOT to an IaC checkout with bin/iac, or put iac on PATH."
    exit 1
  },
}
if iac_info.kind != "file" or !iac_info.executable {
  eprint "Set IAC_ROOT to an IaC checkout with bin/iac, or put iac on PATH."
  exit 1
}
if iac_root != "" {
  let workload = fp"{iac_root}/inventory/workloads/stats.toml"
  if workload.exists()? {
    if "/opt/stats-observer/current/observer.mjs" in workload.read_text()? {
      eprint f"Update {workload.display()} before deploying: the stats-observer unit command must run /opt/stats-observer/current/observer.xsh, its start_pre file check must test observer.xsh instead of observer.mjs, and its pgrep probe must match observer.xsh; start_pre must also check for xsh and openssl on the host."
      exit 1
    }
  }
}

let script = match process.script_path() {
  Ok(value) => value,
  Err(_) => {
    eprint "cannot resolve deploy script path"
    exit 1
  },
}
let root = script.resolve()?.parent().parent().parent()

let git_status = process.capture(process.command_argv("git", ["git", "-C", root.display(), "status", "--porcelain", "--untracked-files=no"], cwd: root, timeout: 15s))?
if !git_status.status.ok {
  eprint "git status failed"
  exit 1
}
if !(git_status.stdout.utf8() ?? "").trim().is_empty() {
  eprint "Commit tracked changes before deploying the observer."
  exit 1
}
let revision_result = process.capture(process.command_argv("git", ["git", "-C", root.display(), "rev-parse", "HEAD"], cwd: root, timeout: 15s))?
if !revision_result.status.ok {
  eprint "git rev-parse failed"
  exit 1
}
let source_commit = (revision_result.stdout.utf8() ?? "").trim()
if source_commit == "" {
  eprint "git rev-parse failed"
  exit 1
}

let temp_root = root / ".work/tmp"
temp_root.mkdir()?
e"STATS_IAC_PID" = ""
let stage_scope = fs.tempdir_in(temp_root)?
defer { let _ = stage_scope.close() }
let stage = stage_scope.host_path()?
let tree = stage / "tree"
tree.mkdir()?
let artifact = stage / "artifact"

proc iac_running(pid: Str) -> Bool {
  let listed = run.capture --text ps -o stat= -p $pid
  let state = listed.stdout.trim()
  state != "" and !state.starts_with("Z")
}

proc cleanup_signal(stage: Path, root: Path, signal: Str) [env, fs, process, time, error] {
  let iac_pid = env.get_or("STATS_IAC_PID", "")?
  if iac_pid != "" { while iac_running(iac_pid) { time.sleep(100ms) } }
  let stage_text = stage.display()
  let root_text = root.display()
  if stage_text != "" and stage_text != root_text and stage_text.starts_with(root_text + "/") {
    let _ = stage.remove()
  }
  process.set_signal_action(signal, "default")
  process.kill(process.current_pid()?, signal)
  Ok(())
}
on SIGHUP [env, fs, process, time, error] { cleanup_signal(stage, temp_root, "HUP")? }
on SIGINT [env, fs, process, time, error] { cleanup_signal(stage, temp_root, "INT")? }
on SIGTERM [env, fs, process, time, error] { cleanup_signal(stage, temp_root, "TERM")? }

# xsh passes the signal on to iac, which may still be reading the stage while it stops.
proc iac_step(iac: Path, root: Path, argv: List[Str]) -> Result[Unit, Error] {
  let child = spawn process.command_argv(iac, [iac.display(), @argv], cwd: root)?
  e"STATS_IAC_PID" = f"{child.pid}"
  let status = wait child?
  e"STATS_IAC_PID" = ""
  if !status.ok { exit if status.exited() { status.exit_code()? } else { 1 } }
}

let source_dir = root / "deploy/observer"
let observer_source = source_dir / "observer.xsh"
let observer_text = match observer_source.read_text() {
  Ok(value) => value,
  Err(_) => {
    eprint "observer.xsh cannot be read."
    exit 1
  },
}
if !observer_text.starts_with("#!/usr/bin/env xsh") {
  eprint "observer.xsh must start with #!/usr/bin/env xsh."
  exit 1
}
for entry in fs.children(source_dir)? {
  if entry.kind != "file" or !entry.name.ends_with(".xsh") or entry.name == "deploy.xsh" { continue }
  entry.path.copy(to: tree / entry.name)
  (tree / entry.name).chmod(if entry.name == "observer.xsh" { 0o755 } else { 0o644 })
}
let statsctl_dir = root / "packages/xsh-statsctl"
for name in ["check_hosts.xsh", "service_check.xsh", "service_incident.xsh", "services.xsh", "display.xsh"] {
  let source = statsctl_dir / name
  source.copy(to: tree / name)
  (tree / name).chmod(0o644)
}
(source_dir / "stuff-content.json").copy(to: tree / "stuff-content.json")
(tree / "stuff-content.json").chmod(0o644)
(tree / "REVISION").write(source_commit + "\n", mode: 0o644)
tree.chmod(0o755)

iac_step(iac, root, ["package", "stats:observer", "--tree", tree.display(), "--out", artifact.display(),
  "--revision", source_commit, "--executable", "observer.xsh"])?
iac_step(iac, root, ["deploy", "stats:observer", "--artifact", artifact.display(), "--yes"])?
