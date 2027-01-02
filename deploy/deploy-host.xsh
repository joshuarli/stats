#!/usr/bin/env xsh
##! Package the agent binary for one host and deploy it through iac.

proc iac_running(pid: Str) -> Bool {
  let listed = run.capture --text ps -o stat= -p $pid
  let state = listed.stdout.trim()
  state != "" and !state.starts_with("Z")
}

proc die_signal(signal: Str) {
  let iac_pid = env.get_or("STATS_IAC_PID", "")?
  if iac_pid != "" { while iac_running(iac_pid) { time.sleep(100ms) } }
  let d = env.get_or("STATS_SCRATCH_DIR", "")?
  let parent = env.get_or("STATS_SCRATCH_PARENT", "")?
  if d != "" and parent != "" and d.starts_with(parent + "/") and d.count_chars() > parent.count_chars() + 1 {
    let _ = Path(d).remove()
  }
  let _ = process.set_signal_action(signal, "default")
  let _ = process.kill(process.current_pid()?, signal)
}

on SIGHUP [env, fs, process, time, error] { die_signal("HUP") }
on SIGINT [env, fs, process, time, error] { die_signal("INT") }
on SIGTERM [env, fs, process, time, error] { die_signal("TERM") }
e"STATS_IAC_PID" = ""
e"STATS_SCRATCH_DIR" = ""
e"STATS_SCRATCH_PARENT" = ""

proc exit_code(status: Status) -> Int {
  match status.shell_code() {
    Ok(code) => code
    Err(_) => 127
  }
}

# xsh passes the signal on to iac, which may still be reading the stage while it stops.
proc iac_step(iac: Str, argv: List[Str]) -> Result[Status, Error] {
  let child = spawn process.command_argv(iac, [iac, @argv])?
  e"STATS_IAC_PID" = f"{child.pid}"
  let status = wait child?
  e"STATS_IAC_PID" = ""
  Ok(status)
}

proc usage() {
  eprint "usage: deploy/deploy-host.xsh <host> [--rollback]"
  exit 2
}

proc host_target(manifest: Path, name: Str) -> Result[Str, Error] {
  let root = json.read(manifest)?.require(Map[Any])?
  let hosts = root.get("hosts")?.require(Map[Any])?
  let host = hosts.get(name)?.require(Map[Any])?
  return Ok(host.get("target")?.require(Str)?)
}

if args.len() == 0 {
  usage()
}
let name = args[0]
let mode = if args.len() >= 2 { args[1] } else { "deploy" }
if mode != "deploy" and mode != "--rollback" {
  eprint f"deploy: unsupported mode '{mode}'"
  exit 2
}
if args.len() > 2 {
  usage()
}

let script = module.path() ?? process.script_path()?
let repo = script.parent().parent().resolve()?
let manifest = repo / "deploy/hosts.json"

let iac_root = env.get_or("IAC_ROOT", "")?
var iac = ""
if iac_root != "" {
  iac = f"{iac_root}/bin/iac"
} else {
  iac = match process.which("iac") {
    Ok(path) => path.display()
    Err(_) => ""
  }
}
let iac_ok = iac != "" and (match Path(iac).executable() {
  Ok(ok) => ok
  Err(_) => false
})
if !iac_ok {
  eprint "Set IAC_ROOT to an IaC checkout with bin/iac, or put iac on PATH."
  exit 1
}

let rust_target = match host_target(manifest, name) {
  Ok(target) => target
  Err(_) => ""
}
if rust_target == "" {
  eprint f"deploy: {name} is not a host in deploy/hosts.json"
  exit 1
}

if mode == "--rollback" {
  let command = process.command_argv(iac, [iac, "rollback", f"stats:agent-{name}", "--yes"])
  unix.exec(command)?
}

cd (repo) {
  let status_output = run.capture --text git status --porcelain --untracked-files=no
  if !status_output.status.ok {
    exit exit_code(status_output.status)
  }
  if status_output.stdout.trim() != "" {
    eprint "Commit tracked changes before deploying the agent."
    exit 1
  }
  let head_output = run.capture --text git rev-parse HEAD
  if !head_output.status.ok {
    exit exit_code(head_output.status)
  }
  let source_commit = head_output.stdout.trim()

  let cargo_text = match (repo / "agent/Cargo.toml").read_text() {
    Ok(text) => text
    Err(_) => ""
  }
  let version_pattern = regex.compile("^version = \"([^\"]*)\"")?
  var version = ""
  for line in cargo_text.lines() {
    let captures = version_pattern.captures(line)
    if captures.len() > 1 {
      version = captures[1]
      break
    }
  }
  if version == "" {
    eprint "deploy: cannot read the agent version"
    exit 1
  }
  let artifact = repo / "agent/dist" / f"stats-{version}-{rust_target}"
  let artifact_kind = match artifact.kind(follow_symlinks: true) {
    Ok(kind) => kind ?? ""
    Err(_) => ""
  }
  if artifact_kind != "file" {
    eprint f"deploy: missing {artifact.display()}; run xsh tasks.xsh -- agent-build"
    exit 1
  }

  let scratch_parent = repo / ".work/tmp"
  scratch_parent.mkdir()?
  let parent_text = scratch_parent.resolve()?.display()
  e"STATS_SCRATCH_PARENT" = parent_text
  let work_root = fs.open_root(scratch_parent)?
  with stage = work_root.tempdir(prefix: "stats-host.")? {
    let stage_path = stage.host_path()?
    e"STATS_SCRATCH_DIR" = stage_path.display()
    let tree = stage_path / "tree"
    tree.mkdir()?
    let out_dir = stage_path / "artifact"
    artifact.copy(to: tree / "stats")?
    (tree / "stats").chmod(0o755)?
    (tree / "REVISION").write(source_commit + "\n")?
    let package = iac_step(iac, ["package", f"stats:agent-{name}", "--tree", tree.display(), "--out", out_dir.display(), "--revision", source_commit, "--executable", "stats"])?
    if !package.ok {
      exit exit_code(package)
    }
    let deploy = iac_step(iac, ["deploy", f"stats:agent-{name}", "--artifact", out_dir.display(), "--yes"])?
    if !deploy.ok {
      exit exit_code(deploy)
    }
  }?
}
