#!/usr/bin/env xsh
##! Run one command in the recovery guest through iac, bounded by NATIVE_GUEST_TIMEOUT seconds.

if args.len() != 1 {
  eprint "usage: guest-ssh.xsh <command>"
  exit 2
}

let root = env.get_or("IAC_ROOT", "")?
var iac = ""
if root != "" {
  iac = f"{root}/bin/iac"
} else {
  iac = match process.which("iac") {
    Ok(path) => path.display()
    Err(_) => ""
  }
}
let iac_executable = iac != "" and (match Path(iac).executable() {
  Ok(ok) => ok
  Err(_) => false
})
if !iac_executable {
  eprint "Set IAC_ROOT to an IaC checkout with bin/iac, or put iac on PATH."
  exit 1
}

var timeout_value = env.get_or("NATIVE_GUEST_TIMEOUT", "120")?
if timeout_value == "" {
  timeout_value = "120"
}
let command = process.command_argv(
  "timeout",
  ["timeout", timeout_value, iac, "stats-guest", f"--guest-command={args[0]}"],
)
unix.exec(command)?
