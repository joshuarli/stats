##! Run one labelled command into a log and report its status.

const TOKEN_FAILURES = ["Unable to find token for provided application", "Please run login command to generate token"]

## Convert a label to its log-file stem as the shell contract did.
export pure slug(label: Str) -> Str {
  var out = ""
  for index in range(label.count_chars()) {
    let character = label[index..index + 1]
    if rx"^[A-Za-z0-9]$".matches(character) {
      out += character
    } else {
      out += "-"
    }
  }
  out
}

## Format the last count lines of a log, each prefixed with six spaces.
export pure tail_prefix(text: Str, count: Int) -> Str {
  let all = text.lines()
  let selected = if all.len() > count { all[all.len() - count..] } else { all }
  var out = ""
  for line in selected {
    out += "      " + line + "\n"
  }
  out
}

## Keep the repository-relative log path as the shell script printed it.
export pure display_log(log_text: Str, repo: Path) -> Str {
  let prefix = repo.display() + "/"
  if log_text.starts_with(prefix) {
    return log_text.byte_slice(prefix.byte_len(), length: log_text.byte_len() - prefix.byte_len())
  }
  log_text
}

## Run one command, returning its shell-style exit status.
export proc execute(repo: Path, argv: List[Str]) -> Result[Int, Error] {
  var show: Str? = null
  var remaining = argv
  if !remaining.is_empty() and remaining[0] == "-s" {
    if remaining.len() < 2 {
      eprint "usage: scripts/step.xsh [-s REGEX] <label> <command> [args...]"
      return Ok(2)
    }
    show = remaining[1]
    remaining = remaining[2..]
  }
  if remaining.len() < 2 {
    eprint "usage: scripts/step.xsh [-s REGEX] <label> <command> [args...]"
    return Ok(2)
  }
  let label = remaining[0]
  let command = remaining[1..]

  let log_base = (env.get("STEP_LOG_DIR") ?? null) ?? f"{repo.display()}/.work/tmp/steps"
  let logs_text = if log_base == "" { f"{repo.display()}/.work/tmp/steps" } else { log_base }
  let logs_path = Path(logs_text)
  logs_path.mkdir(parents: true)?
  let filename = f"{slug(label)}.log"
  let log_text = if logs_text.ends_with("/") { logs_text + filename } else { logs_text + "/" + filename }
  let log_path = Path(log_text)
  log_path.write("")?

  let terminal = unix.isatty(fd: 1)
  if terminal {
    io.write_stdout(f"  \x1b[2m…\x1b[0m {label}")?
    io.flush_stdout()?
  }
  let started = time.now() / 1000
  let plan = process.command_argv(command[0], command, stdout: log_path, stderr: log_path, stdout_append: true, stderr_append: true)
  var status = 0
  match process.run(plan) {
    Ok(done) => { status = done.shell_code()? }
    Err(ProcessError.NotFound {..}) => {
      status = 127
      log_path.write(f"{command[0]}: command not found\n")?
    }
    Err(_) => { status = 126 }
  }
  let elapsed = time.now() / 1000 - started
  if terminal {
    io.write_stdout("\r\x1b[K")?
    io.flush_stdout()?
  }

  let log_content = log_path.read_bytes()?.decode_lossy()
  if status == 0 {
    for marker in TOKEN_FAILURES {
      if marker in log_content { status = 1 }
    }
  }

  if status != 0 {
    print f"  \x1b[31m✗\x1b[0m {label} ({elapsed}s, exit {status})"
    let tail = tail_prefix(log_content, 40)
    if !tail.is_empty() { io.write_stdout(tail)? }
    print f"      full log: {display_log(log_text, repo)}"
    return Ok(status)
  }

  print f"  \x1b[32m✓\x1b[0m {label} ({elapsed}s)"
  if let pattern_text = show {
    if pattern_text != "" {
      let pattern = regex.compile(pattern_text) ?? null
      if pattern != null {
        let matcher = pattern ?? rx"a^"
        for line in log_content.lines() {
          if matcher.matches(line) {
            print (rx"^[│ ]*".replace(line, with: "      "))
          }
        }
      }
    }
  }
  Ok(0)
}
