##! Checks for the agent supervisor loop and signal handling.
use supervise

test restart_delay_helpers_match_the_shell_contract {
  assert supervise.next_delay(0, 5) == 5
  assert supervise.next_delay(60, 7) == 7
  assert supervise.next_delay(61, 7) == 5
  assert supervise.doubled_delay(5) == 10
  assert supervise.doubled_delay(40) == 60
  assert supervise.exit_message(1, 3, 5) == "stats exited with 1 after 3s; restarting in 5s"
}

test missing_config_is_a_usage_error {
  let result = run.capture --text xsh agent/contrib/supervise.xsh
  assert result.status.exit_code()? == 1
  assert result.stdout == ""
  assert result.stderr == "usage: supervise.xsh <config> [binary]\n"
}

test supervisor_restarts_a_failing_binary_and_stops_on_term {
  let root = p".work/tmp/supervise-test"
  root.remove()?
  root.mkdir(parents: true)?
  let err_file = root / "supervisor.err"
  let plan = process.command_argv("xsh", ["xsh", "agent/contrib/supervise.xsh", "--", (root / "config.json").display(), "/usr/bin/false"], stdout: Path("/dev/null"), stderr: err_file)
  let child = spawn plan?
  var reaped = false
  defer {
    if !reaped { let _ = child.cancel(signal: "KILL", kill_after: 0ms) }
    let _ = root.remove()
  }
  let started = time.monotonic()?
  let deadline = started + 5000000000
  var text = ""
  while time.monotonic()? < deadline {
    if err_file.exists()? {
      text = err_file.read_text()?
      if "restarting in 5s" in text { break }
    }
    time.sleep(20ms)?
  }
  assert "stats exited with 1 after 0s; restarting in 5s\n" in text, text
  process.kill(child.pid, signal: "TERM")?
  guard let done = process.wait_timeout([child], 5s)? else { fail "supervisor did not stop on SIGTERM" }
  reaped = true
  assert done.status.exit_code()? == 0
}

test supervisor_stops_a_running_child_on_term {
  let root = p".work/tmp/supervise-child-test"
  root.remove()?
  root.mkdir(parents: true)?
  let fake = root / "fake-agent"
  let marker = root / "started"
  fake.write(f"#!/bin/sh\ntrap 'exit 0' TERM\ntouch {marker.display()}\nwhile :; do sleep 1; done\n", mode: 0o755)?
  let err_file = root / "supervisor.err"
  let plan = process.command_argv("xsh", ["xsh", "agent/contrib/supervise.xsh", "--", (root / "config.json").display(), fake.display()], stdout: Path("/dev/null"), stderr: err_file)
  let child = spawn plan?
  var reaped = false
  defer {
    if !reaped { let _ = child.cancel(signal: "KILL", kill_after: 0ms) }
    let _ = root.remove()
  }
  let started = time.monotonic()?
  let deadline = started + 5000000000
  while !marker.exists()? and time.monotonic()? < deadline {
    time.sleep(20ms)?
  }
  assert marker.exists()?, "fake agent did not start"
  process.kill(child.pid, signal: "TERM")?
  guard let done = process.wait_timeout([child], 5s)? else { fail "supervisor did not stop its child on SIGTERM" }
  reaped = true
  assert done.status.exit_code()? == 0
  let text = if err_file.exists()? { err_file.read_text()? } else { "" }
  assert !("ended" in text) and !("stats exited" in text), text
}
