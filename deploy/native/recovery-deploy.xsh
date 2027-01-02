#!/usr/bin/env xsh
##! Stage the recovery VM watchdog and deploy it through iac.

proc die_signal(signal: Str) {
  let d = env.get_or("STATS_SCRATCH_DIR", "")?
  let parent = env.get_or("STATS_SCRATCH_PARENT", "")?
  if d != "" and parent != "" and d.starts_with(parent + "/") and d.count_chars() > parent.count_chars() + 1 {
    let _ = Path(d).remove()
  }
  let _ = process.set_signal_action(signal, "default")
  let _ = process.kill(process.current_pid()?, signal)
}

on SIGHUP [env, fs, process, error] { die_signal("HUP") }
on SIGINT [env, fs, process, error] { die_signal("INT") }
on SIGTERM [env, fs, process, error] { die_signal("TERM") }
e"STATS_SCRATCH_DIR" = ""
e"STATS_SCRATCH_PARENT" = ""

proc exit_code(status: Status) -> Int {
  match status.shell_code() {
    Ok(code) => code
    Err(_) => 127
  }
}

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

if args.len() != 0 {
  eprint "usage: deploy/native/recovery-deploy.xsh"
  exit 2
}

let script = module.path() ?? process.script_path()?
let root = script.parent().parent().parent().resolve()?

cd (root) {
  let status_output = run.capture --text git status --porcelain --untracked-files=no
  if !status_output.status.ok {
    exit exit_code(status_output.status)
  }
  if status_output.stdout.trim() != "" {
    eprint "Commit tracked changes before deploying the recovery watchdog."
    exit 1
  }
  let head_output = run.capture --text git rev-parse HEAD
  if !head_output.status.ok {
    exit exit_code(head_output.status)
  }
  let source_commit = head_output.stdout.trim()

  let scratch_parent = root / ".work/tmp"
  scratch_parent.mkdir()?
  e"STATS_SCRATCH_PARENT" = scratch_parent.resolve()?.display()
  let work_root = fs.open_root(scratch_parent)?
  with stage = work_root.tempdir(prefix: "recovery-release.")? {
    let stage_path = stage.host_path()?
    e"STATS_SCRATCH_DIR" = stage_path.display()
    let tree = stage_path / "tree"
    tree.mkdir()?
    let source = root / "deploy/native/stats-recovery-vm-watchdog.xsh"
    match source.copy(to: tree / "stats-recovery-vm-watchdog") {
      Ok(_) => {}
      Err(error) => {
        eprint f"cp: {error.message}"
        exit 1
      }
    }
    (tree / "stats-recovery-vm-watchdog").chmod(0o755)?
    (tree / "REVISION").write(source_commit + "\n")?
    let out_dir = stage_path / "artifact"
    let package = run.status $iac package stats:recovery --tree $tree --out $out_dir --revision $source_commit --executable stats-recovery-vm-watchdog
    if !package.ok {
      exit exit_code(package)
    }
    let deploy = run.status $iac deploy stats:recovery --artifact $out_dir --yes
    if !deploy.ok {
      exit exit_code(deploy)
    }
  }?
}
