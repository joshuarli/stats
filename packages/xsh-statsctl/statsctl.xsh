#!/usr/bin/env xsh
##! Query, price, and verify the Stats telemetry origin.
use app

on SIGINT [process, io, error] { interrupted("INT")? }
on SIGTERM [process, io, error] { interrupted("TERM")? }

proc interrupted(signal: Str) [process, io, error] {
  eprint "interrupted"
  process.set_signal_action(signal, "default")
  process.kill(process.current_pid()?, signal)
}

let code = app.run_cli(args)?
exit code
