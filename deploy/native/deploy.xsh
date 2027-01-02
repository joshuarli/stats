#!/usr/bin/env xsh
##! Deploy a receiver release to the Threadripper guest, or roll one back safely.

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
on SIGQUIT [env, fs, process, time, error] { die_signal("QUIT") }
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

proc read_status(iac: Str) -> Result[Map[Any], Error] {
  let out = run.capture --text $iac status stats:production --json
  if out.stderr != "" {
    eprint out.stderr.trim()
  }
  if !out.status.ok {
    fail "iac status failed"
  }
  let value = json.decode(out.stdout)?
  return Ok(value.require(Map[Any])?)
}

proc status_text(map: Map[Any], key: Str) -> Str {
  if !(key in map) {
    return ""
  }
  match map.get(key) {
    Ok(value) => match value.require(Str) {
      Ok(text) => text
      Err(_) => ""
    }
    Err(_) => ""
  }
}

proc in_progress_fields(map: Map[Any]) -> Bool {
  let value = map.get("in_progress") ?? null
  return value == null
}

proc recorded_release(map: Map[Any], target: Str) -> Bool {
  if !("recorded_releases" in map) {
    return false
  }
  match map.get("recorded_releases") {
    Ok(value) => match value.require(List[Any]) {
      Ok(items) => {
        for item in items {
          match item.require(Str) {
            Ok(release) => if release == target { return true }
            Err(_) => {}
          }
        }
        return false
      }
      Err(_) => return false
    }
    Err(_) => return false
  }
}

proc guest(command: Str, input: Bytes) -> Bool {
  let plan = process.command_argv("xsh", ["xsh", "deploy/native/guest-ssh.xsh", command], stdin: input)
  match process.run(plan) {
    Ok(status) => status.ok
    Err(_) => false
  }
}

proc restart_receiver(iac: Str, message: Str, after_iac: Bool) {
  if after_iac {
    eprint "rollback: checking iac status (up to ~5 min); do not interrupt, the receiver is stopped until this finishes."
    let usable = match read_status(iac) {
      Ok(status) => in_progress_fields(status)
      Err(_) => false
    }
    if !usable {
      eprint f"rollback: ERROR: {message}. iac status is unreadable or reports an interrupted run, so the receiver was not restarted: run iac settle stats:production, then rerun this command or start it with: xsh deploy/native/guest-ssh.xsh 'rc-service stats-node.main start'"
      return
    }
  }
  if guest("rc-service stats-node.main start", b"") {
    eprint f"rollback: ERROR: {message}. stats-node.main was started again; rerun this command once the cause is fixed."
  } else {
    eprint f"rollback: ERROR: {message}, and starting stats-node.main failed: run xsh deploy/native/guest-ssh.xsh 'rc-service stats-node.main start'"
  }
}

proc add_read_exec(path: Path) -> Result[Unit, Error] {
  let meta = fs.stat(path)?
  var mode = meta.mode.bit_and(0o7777)
  mode = mode.bit_or(0o444)
  if meta.kind == "dir" or mode.bit_and(0o111) != 0 {
    mode = mode.bit_or(0o111)
  }
  mode = mode.clear_bits(0o022)
  path.chmod(mode)?
  Ok(())
}

const RELEASE_PACKAGES = ["xsh-receiver", "xsh-observe", "xsh-server", "xsh-dashboard"]
const SERVER = "packages/xsh-server/server.xsh"

pure ships(relative: Str) -> Bool {
  let parts = relative.split("/")
  let name = parts[parts.len() - 1]
  !("tests" in parts or "fixtures" in parts or "captures" in parts) and !name.ends_with("_test.xsh") and name != "test_support.xsh" and !name.ends_with(".md")
}

proc copy_package(source: Path, destination: Path) -> Result[Unit, Error] {
  for entry in fs.walk(source, gitignore: false, hidden: true, stat: true)? {
    let relative = entry.path.relative_to(source).display()
    if entry.kind == "file" and ships(relative) {
      let target = destination / relative
      target.parent().mkdir()?
      entry.path.copy(to: target)?
    }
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

if args.len() == 1 and args[0] == "--check" {
  unix.exec(process.command_argv(iac, [iac, "status", "stats:production"]))?
}

let is_rollback = args.len() > 0 and args[0] == "--rollback"
let rollback_ok = args.len() == 0 or (is_rollback and args.len() <= 2)
if !rollback_ok {
  eprint "usage: deploy/native/deploy.xsh [--check | --rollback [RELEASE]]"
  exit 2
}

let top_output = run.capture --text git rev-parse --show-toplevel
if !top_output.status.ok {
  exit exit_code(top_output.status)
}
let root = Path(top_output.stdout.trim())

cd (root) {
  if is_rollback {
    let requested_arg = if args.len() == 2 { args[1] } else { "" }
    var status: Map[Any] = {}
    match read_status(iac) {
      Ok(value) => {
        status = value
      }
      Err(_) => {
        eprint "rollback: iac status failed; nothing was changed."
        exit 1
      }
    }
    var requested = requested_arg
    if requested == "" {
      requested = status_text(status, "rollback_to")
    }
    var target = requested
    if target.starts_with("stats-node-") {
      target = target[11..]
    }
    if target == "" {
      eprint "rollback: iac reports no verified previous release; nothing was changed."
      exit 1
    }
    if !rx"^[0-9a-f]{12}$".matches(target) {
      eprint f"rollback: invalid release {requested}: expected 12 lowercase hex characters"
      exit 2
    }
    var live = status_text(status, "release")
    if live.starts_with("stats-node-") {
      live = live[11..]
    }
    if live == target {
      eprint f"rollback: {target} is already the live release; nothing was changed."
      exit 1
    }
    if !recorded_release(status, target) {
      eprint f"rollback: iac has no verified record of release {target}; nothing was changed."
      exit 1
    }
    if !in_progress_fields(status) {
      eprint "rollback: iac reports an interrupted run; settle it with iac settle stats:production before rolling back. Nothing was changed."
      exit 1
    }

    let digests_commit = "722d6e1b25f12d2dad63d82f063c55a1358efe68"
    var keeps_digests = false
    let commit_ref = target + "^{commit}"
    let resolved = run.capture --text git rev-parse --verify --quiet $commit_ref
    if resolved.status.ok {
      let commit = resolved.stdout.trim()
      let ancestor = run.status git merge-base --is-ancestor $digests_commit $commit
      keeps_digests = ancestor.ok
    }

    var stopped = false
    if keeps_digests {
      print f"rollback: {target} keeps frame digests; the stores are not changed"
    } else {
      let drop_script = match (Path("deploy/native/drop-frame-digests.xsh")).read_bytes() {
        Ok(data) => data
        Err(error) => {
          eprint f"rollback: cannot read drop-frame-digests.xsh: {error.message}; nothing was changed."
          exit 1
        }
      }
      print f"rollback: {target} predates frame digests; stopping stats-node.main and dropping them from every observation store"
      if !guest("rc-service stats-node.main stop", b"") {
        eprint "rollback: ERROR: stats-node.main did not stop; nothing was dropped and iac rollback did not run."
        exit 1
      }
      stopped = true
      let guest_data_raw = env.get_or("STATS_GUEST_DATA_DIR", "")?
      let guest_data_dir = if guest_data_raw == "" { "/var/lib/stats-node/main" } else { guest_data_raw }
      let drop_command = f"doas -u stats-node env STATS_DATA_DIR={guest_data_dir} xsh /dev/stdin"
      if !guest(drop_command, drop_script) {
        restart_receiver(iac, "the digests were not dropped, so iac rollback did not run", false)
        exit 1
      }
    }

    let rollback_status = run.status $iac rollback stats:production $target --yes
    let code = exit_code(rollback_status)
    if code != 0 {
      if stopped {
        restart_receiver(iac, f"iac rollback exited {code}", true)
      } else {
        eprint f"rollback: ERROR: iac rollback exited {code}; the stores were not changed."
      }
      exit code
    }
    exit 0
  }

  let status_output = run.capture --text git status --porcelain --untracked-files=no
  if !status_output.status.ok {
    exit exit_code(status_output.status)
  }
  if status_output.stdout.trim() != "" {
    eprint "Commit tracked changes before deploying a receiver release."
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
  with stage = work_root.tempdir(prefix: "native-release.")? {
    let stage_path = stage.host_path()?
    e"STATS_SCRATCH_DIR" = stage_path.display()
    let tree = stage_path / "tree"
    for name in RELEASE_PACKAGES { copy_package(root / "packages" / name, tree / "packages" / name)? }
    (root / "xsht-config.ini").copy(to: tree / "xsht-config.ini")?
    (tree / "REVISION").write(source_commit + "\n")?
    add_read_exec(tree)?
    for entry in fs.walk(tree, gitignore: false, hidden: true, stat: true)? {
      add_read_exec(entry.path)?
    }
    let out_dir = stage_path / "artifact"
    let package = iac_step(iac, ["package", "stats:production", "--tree", tree.display(), "--out", out_dir.display(), "--revision", source_commit, "--executable", SERVER])?
    if !package.ok {
      exit exit_code(package)
    }
    let deploy = iac_step(iac, ["deploy", "stats:production", "--artifact", out_dir.display(), "--yes"])?
    if !deploy.ok {
      exit exit_code(deploy)
    }
    let sha12 = source_commit[0..12]
    let sha8 = source_commit[0..8]
    let release = f"stats-node-{sha12}"
    let date_output = run.capture --text date -u +%FT%TZ
    if !date_output.status.ok {
      exit exit_code(date_output.status)
    }
    let marker_id = f"production:threadripper:{date_output.stdout.trim()}-{sha8}"
    let marker_message = f"iac deploy {sha12}"
    let configured_token_file = env.get_or("STATS_DEPLOY_TOKEN_FILE", "")?
    var deploy_token_file = configured_token_file
    if deploy_token_file == "" {
      let home = env.get_or("HOME", "")?
      deploy_token_file = f"{home}/.config/stats/services/stats.json"
    }
    let marker = run.status xsh packages/xsh-statsctl/statsctl.xsh -- deploy mark --service stats --version $release --message $marker_message --marker-id $marker_id --token-file $deploy_token_file
    let marker_status = exit_code(marker)
    if marker_status != 0 {
      eprint f"deploy: ERROR: marker for release {release} failed (exit {marker_status}); the healthy activation was left in place and was not rolled back. Record it with: xsh packages/xsh-statsctl/statsctl.xsh -- deploy mark --service stats --version {release} --message '{marker_message}' --marker-id {marker_id} --token-file {deploy_token_file}"
      exit marker_status
    }
  }?
}
