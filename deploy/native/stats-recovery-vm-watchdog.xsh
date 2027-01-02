#!/usr/bin/env xsh
##! Watch the recovery VM service and restart a crashed VM within its crash budget.

var service = env.get_or("WATCHDOG_SERVICE", "stats-recovery-vm")?
if service == "" {
  service = "stats-recovery-vm"
}
let recovery_dir_text = env.get_or("WATCHDOG_RECOVERY_DIR", "?")?
if recovery_dir_text == "?" {
  eprint "stats-recovery-vm-watchdog: WATCHDOG_RECOVERY_DIR is required"
  exit 1
}
if recovery_dir_text == "" {
  eprint "stats-recovery-vm-watchdog: WATCHDOG_RECOVERY_DIR is required"
  exit 1
}
let recovery_dir = Path(recovery_dir_text)
let interval = env.get_or("WATCHDOG_INTERVAL", "30")?
let max_restarts = (env.get_or("WATCHDOG_MAX_RESTARTS", "3")?).parse_int() ?? 3
let window = (env.get_or("WATCHDOG_WINDOW", "3600")?).parse_int() ?? 3600
const KEPT_CONSOLES = 5

var restarts: List[Int] = []
var gave_up = false

proc log(message: Str) {
  let status = run.status logger -t stats-recovery-vm-watchdog -- $message
  let _ = status
}

proc keep_console(dir: Path, now: Int) {
  let console = dir / "console.log"
  let size = match console.metadata() {
    Ok(meta) => meta.size
    Err(_) => 0
  }
  if size <= 0 {
    return
  }
  let target = dir / f"console.log.crash-{now}"
  match console.copy(to: target, overwrite: true) {
    Ok(_) => {}
    Err(_) => log("could not keep console.log")
  }
  let pattern = "console.log.crash-*"
  let crashes = match dir.glob(pattern) {
    Ok(paths) => paths
    Err(_) => []
  }
  if crashes.len() > KEPT_CONSOLES {
    for old in crashes[0..crashes.len() - KEPT_CONSOLES] {
      let _ = old.remove()
    }
  }
}

while true {
  let sleep_status = run.status sleep $interval
  if !sleep_status.ok {
    break
  }
  let check = process.capture(process.command_argv("rc-service", ["rc-service", service, "status"]))?
  let output = (check.stdout.utf8() ?? "") + (check.stderr.utf8() ?? "")
  if !("crashed" in output) {
    gave_up = false
    continue
  }
  let now_out = run.capture --text date +%s
  if !now_out.status.ok {
    break
  }
  let now = (now_out.stdout.trim()).parse_int() ?? 0
  var recent: List[Int] = []
  for at in restarts {
    if now - at < window {
      recent += [at]
    }
  }
  restarts = recent
  let count = restarts.len()
  if count >= max_restarts {
    if !gave_up {
      log(f"{service} crashed again after {count} restarts within {window}s; leaving it down")
    }
    gave_up = true
    continue
  }
  log(f"{service} crashed; keeping its console and restarting ({count + 1} of {max_restarts} within {window}s)")
  keep_console(recovery_dir, now)
  restarts += [now]
  let restart_status = run.status rc-service $service restart
  if !restart_status.ok {
    log(f"{service} restart failed")
  }
}
