#!/usr/bin/env xsh
##! Refuse to remove a recovery directory while a live VM or its configuration still references it.

proc refuse(target: Path, message: Str) {
  eprint f"cleanup-guard: refusing to remove {target.display()}: {message}"
  exit 1
}

if args.len() < 1 or args.len() > 2 {
  eprint "usage: deploy/native/cleanup-guard.xsh DIR [CONFIG]"
  exit 2
}

let directory = Path(args[0])
let config = Path(if args.len() == 2 { args[1] } else { "/etc/conf.d/stats-recovery-vm" })
let proc_root = Path(env.get_or("GUARD_PROC_ROOT", "/proc")?)
let directory_kind = match directory.kind(follow_symlinks: true) {
  Ok(kind) => kind ?? ""
  Err(_) => ""
}
if directory_kind != "dir" {
  eprint f"cleanup-guard: not a directory: {directory.display()}"
  exit 2
}
let target = directory.resolve()?
let target_text = target.display()

let readable_config = match fs.access(config, read: true) {
  Ok(ok) => ok
  Err(_) => false
}
if readable_config {
  let lines = match config.read_lines() {
    Ok(lines) => lines
    Err(_) => []
  }
  var configured = ""
  for line in lines {
    if rx"^[ \t]*recovery_dir=".matches(line) {
      let rest = rx"^[ \t]*recovery_dir=".replace(line, with: "")
      configured = rest.replace("\"", with: "").replace("'", with: "")
      break
    }
  }
  if configured != "" and (configured == target_text or configured.starts_with(target_text + "/")) {
    refuse(target, f"recovery_dir in {config.display()} points there")
  }
}

if process.which("lsof") is Ok(_) {
  let out = process.capture(process.command_argv("lsof", ["lsof", "+D", target_text]))?
  let text = out.stdout.utf8() ?? ""
  let lines = text.lines()
  if lines.len() >= 2 and lines[1] != "" {
    refuse(target, "open files found by lsof")
  }
}

let proc_kind = match proc_root.kind(follow_symlinks: true) {
  Ok(kind) => kind ?? ""
  Err(_) => ""
}
if proc_kind == "dir" and (process.which("pgrep") is Ok(_)) {
  let out = process.capture(process.command_argv("pgrep", ["pgrep", "-x", "qemu-system-x86_64"]))?
  let pids = (out.stdout.utf8() ?? "").fields()
  for pid in pids {
    if pid == "" or !rx"^[0-9]+$".matches(pid) {
      continue
    }
    let cwd_path = proc_root / pid / "cwd"
    let cwd = match cwd_path.readlink() {
      Ok(link) => link.display()
      Err(_) => ""
    }
    if cwd == target_text or cwd.starts_with(target_text + "/") {
      refuse(target, f"qemu pid {pid} has its cwd there")
    }
    let cmdline_path = proc_root / pid / "cmdline"
    let readable_cmdline = match fs.access(cmdline_path, read: true) {
      Ok(ok) => ok
      Err(_) => false
    }
    if readable_cmdline {
      let cmdline = match cmdline_path.read_bytes() {
        Ok(data) => data
        Err(_) => b""
      }
      if cmdline.find(bytes.from_text(target_text)) != null {
        refuse(target, f"qemu pid {pid} references a file there")
      }
    }
  }
}

print f"cleanup-guard: {target_text} is not referenced by a live VM"
