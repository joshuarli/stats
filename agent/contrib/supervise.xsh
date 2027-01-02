##! Keep the agent binary running with bounded restart backoff.
use supervise

if args.is_empty() {
  eprint "usage: supervise.xsh <config> [binary]"
  exit 1
}
let config = args[0]
let binary = if args.len() >= 2 { args[1] } else { "stats" }

var active: ProcessHandle? = null
var delay = 5

proc stop() [process, error] {
  if let handle = active {
    let _ = handle.cancel(signal: "TERM", kill_after: 3600s)
    active = null
  }
}
on SIGTERM [process, error] { stop(); exit 0 }
on SIGINT [process, error] { stop(); exit 0 }

while true {
  let started = time.now() / 1000
  let plan = process.command_argv(binary, [binary, "--config", config])
  var status = 0
  match spawn plan {
    Ok(handle) => {
      active = handle
      match wait handle {
        Ok(done) => { status = done.shell_code()? }
        Err(_) => { status = 1 }
      }
      active = null
    }
    Err(error) => {
      status = 127
      eprint $error.message
    }
  }
  let elapsed = time.now() / 1000 - started
  delay = supervise.next_delay(elapsed, delay)
  eprint supervise.exit_message(status, elapsed, delay)
  io.flush_stderr()?
  time.sleep(time.seconds(delay))?
  delay = supervise.doubled_delay(delay)
}
