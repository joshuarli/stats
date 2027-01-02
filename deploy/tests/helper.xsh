##! Helpers shared by the XSH deploy tests. They run ported scripts with scaffold
##! binaries in a temporary tree and never run Node.

## Captured outcome of one nested script run.
export type Outcome = {code: Int, signaled: Bool, signal: Int, stdout: Str, stderr: Str}

## Runs one repository script with the given XSH runtime, arguments, environment and cwd.
export proc run_script(
  xsh_bin: Path,
  script: Path,
  script_args: List[Str],
  env_overlay: Record,
  cwd: Path,
  input: Bytes,
) -> Result[Outcome, Error] {
  let candidate = if xsh_bin.display().starts_with("/") { xsh_bin } else { process.which(xsh_bin.display())? }
  let candidate_ok = match candidate.executable() {
    Ok(ok) => ok
    Err(_) => false
  }
  let resolved_xsh = if candidate_ok { candidate } else { process.which("xsh")? }
  var argv: List[Str] = [resolved_xsh.display(), script.display()]
  argv += script_args
  let plan = process.command_argv(resolved_xsh, argv, cwd: cwd, env: env_overlay, stdin: input)
  let out = process.capture(plan)?
  var code = 127
  var signaled = false
  var sig = 0
  if out.status.signaled() {
    signaled = true
    sig = out.status.signal_number()?
    code = 128 + sig
  } else if out.status.exited() {
    code = out.status.exit_code()?
  }
  return Ok(Outcome(
    code: code,
    signaled: signaled,
    signal: sig,
    stdout: out.stdout.utf8() ?? "",
    stderr: out.stderr.utf8() ?? "",
  ))
}

## Writes an executable POSIX sh stub into a scaffold bin directory.
export proc install_stub(bin: Path, name: Str, body: Str) {
  let path = bin / name
  path.write("#!/bin/sh\n" + body)
  path.chmod(0o755)
}

## Writes an executable Python stub for scaffolding not worth writing in sh.
export proc install_python_stub(bin: Path, name: Str, body: Str) {
  let path = bin / name
  path.write("#!/usr/bin/env python3\n" + body)
  path.chmod(0o755)
}

## Symlinks a real tool from the test host PATH into a scaffold bin directory.
export proc link_tool(bin: Path, name: Str) {
  let tool = process.which(name)?
  let target = bin / name
  if !target.exists()? {
    target.symlink(to: tool)?
  }
}

proc run_git(git: Path, tree: Path, env: Record, args: List[Str]) -> Result[Str, Error] {
  var argv = [git.display()]
  argv += args
  let out = process.capture(process.command_argv(git, argv, cwd: tree, env: env))?
  if !out.status.ok {
    let out_text = out.stdout.utf8() ?? ""
    let err_text = out.stderr.utf8() ?? ""
    fail f"git failed: {out_text} {err_text}"
  }
  return Ok((out.stdout.utf8() ?? "").trim())
}

## Commits a scratch tree and returns its HEAD commit.
export proc commit_tree(tree: Path) -> Result[Str, Error] {
  let git = process.which("git")?
  let env: Record = {
    GIT_AUTHOR_NAME: "t",
    GIT_AUTHOR_EMAIL: "t@example.test",
    GIT_COMMITTER_NAME: "t",
    GIT_COMMITTER_EMAIL: "t@example.test",
    GIT_CONFIG_GLOBAL: "/dev/null",
    GIT_CONFIG_SYSTEM: "/dev/null",
  }
  let _ = run_git(git, tree, env, ["init", "-q"])?
  let _ = run_git(git, tree, env, ["add", "-A"])?
  let _ = run_git(git, tree, env, ["commit", "-q", "-m", "fixture"])?
  return run_git(git, tree, env, ["rev-parse", "HEAD"])
}

## Builds a restricted PATH for scaffolded scripts plus the XSH runtime.
export proc tool_path(bin: Path) -> Str {
  let xsh_path = process.which("xsh")?
  let bin_text = bin.display()
  let xsh_text = xsh_path.parent().display()
  return f"{bin_text}:/usr/bin:/bin:/sbin:/usr/sbin:{xsh_text}"
}

## Copies one file into a scratch tree, creating parent directories.
export proc copy_file(source: Path, dest: Path) {
  dest.parent().mkdir()?
  source.copy(to: dest, overwrite: true)?
}
