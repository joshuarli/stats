const STUB_IAC = r"""#!/usr/bin/env xsh
let log = fp"{env.get("IAC_LOG") ?? ""}"
let previous = if log.exists()? { log.read_text()? } else { "" }
let line = args.join(" ")
log.write(previous + line + "\n")
if args[0] == "package" {
  var tree = ""
  var out = ""
  var exe = ""
  for index in range(args.len()) {
    if index + 1 < args.len() {
      if args[index] == "--tree" { tree = args[index + 1] }
      if args[index] == "--out" { out = args[index + 1] }
      if args[index] == "--executable" { exe = args[index + 1] }
    }
  }
  if !(fp"{tree}/{exe}".metadata()?.executable ?? false) { exit 1 }
  let packaged = fp"{env.get("IAC_PACKAGED") ?? ""}"
  let _ = fs.copy_tree(fp"{tree}", packaged, parents: true, overwrite: true)?
  fp"{out}".mkdir()?
}
"""

proc git_run(git: Path, arguments: List[Str], cwd: Path) -> Result[Str, Error] {
  let result = process.capture(process.command_argv(git, ["git", @arguments], cwd: cwd))?
  if !result.status.ok { fail result.stderr.decode_lossy() }
  Ok((result.stdout.utf8() ?? "").trim())
}

proc setup_repo(dir: Path) -> Result[Map[Any], Error] {
  let git = process.which("git")?
  let repo = dir / "repo"
  repo.mkdir()
  let observer_dir = repo / "deploy/observer"
  observer_dir.mkdir()
  for entry in fs.children(p"deploy/observer")? {
    if entry.kind == "file" and (entry.name.ends_with(".xsh") or entry.name == "stuff-content.json") {
      entry.path.copy(to: observer_dir / entry.name)
    }
  }
  let statsctl_dir = repo / "packages/xsh-statsctl"
  statsctl_dir.mkdir()
  for name in ["check_hosts.xsh", "service_check.xsh", "service_incident.xsh", "services.xsh", "display.xsh"] {
    (p"packages/xsh-statsctl" / name).copy(to: statsctl_dir / name)
  }
  let iac_root = dir / "iac"
  (iac_root / "bin").mkdir()
  let iac = iac_root / "bin/iac"
  iac.write(STUB_IAC, mode: 0o755)
  let _ = git_run(git, ["init", "--quiet"], repo)?
  let _ = git_run(git, ["config", "user.email", "test@example.invalid"], repo)?
  let _ = git_run(git, ["config", "user.name", "Test"], repo)?
  let _ = git_run(git, ["add", "-A"], repo)?
  let _ = git_run(git, ["commit", "--quiet", "-m", "initial"], repo)?
  let head = git_run(git, ["rev-parse", "HEAD"], repo)?
  Ok({repo: repo, iac_root: iac_root, head: head})
}

proc deploy_script(repo: Path) -> Path { repo / "deploy/observer/deploy.xsh" }

test deploy_stages_and_runs_release_tree_from_another_directory [fs, process, env, time, error] {
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  let setup = setup_repo(dir)?
  let repo = setup.get("repo")?.require(Path)?
  let iac_root = setup.get("iac_root")?.require(Path)?
  let head = setup.get("head")?.require(Str)?
  let log = dir / "iac.log"
  let packaged = dir / "packaged"
  let xsh = process.which("xsh")?
  let command = process.command_argv(xsh, [xsh, deploy_script(repo)], env: {IAC_ROOT: iac_root.display(), IAC_LOG: log.display(), IAC_PACKAGED: packaged.display()}, timeout: 30s)
  let result = process.capture(command)?
  assert result.status.ok, result.stderr.decode_lossy()
  let lines = log.read_text()?.split("\n")
  assert lines.len() == 3
  assert lines[0].starts_with("package stats:observer ")
  assert f"--revision {head}" in lines[0]
  assert "--executable observer.xsh" in lines[0]
  assert lines[1].starts_with("deploy stats:observer ")
  assert "--yes" in lines[1]
  let required = ["observer.xsh", "runners.xsh", "probes.xsh", "stats-check.xsh", "cycle.xsh", "evidence.xsh",
    "incident.xsh", "outbox_state.xsh", "targets.xsh", "health.xsh", "runner-check.xsh", "runner-health.xsh",
    "runner-queue.xsh", "hosts-check.xsh", "http-check.xsh", "tcp-check.xsh", "content.xsh", "scan.xsh",
    "run_scan.xsh", "outbox.xsh", "check_hosts.xsh", "service_check.xsh", "service_incident.xsh", "services.xsh",
    "display.xsh", "stuff-content.json", "REVISION"]
  for name in required { assert (packaged / name).exists()?, name }
  assert !(packaged / "deploy.xsh").exists()?
  assert (packaged / "REVISION").read_text()?.trim() == head
  assert (packaged / "observer.xsh").metadata()?.executable ?? false
  for entry in fs.children(packaged)? {
    if entry.kind == "file" {
      assert entry.name.ends_with(".xsh") or entry.name == "stuff-content.json" or entry.name == "REVISION", entry.name
    }
  }
  # Run the staged tree from a directory outside both the repository and the release.
  let elsewhere = dir / "elsewhere"
  elsewhere.mkdir()
  let candidate = dir / "candidate"
  candidate.mkdir()
  let nested = candidate / "state"
  let outcome = cd (elsewhere) {
    process.capture(process.command_argv(xsh, [xsh, packaged / "observer.xsh", "--state-dir", nested, "--candidate-dir", candidate,
      "--hosts", "alpha", "--health", "http://127.0.0.1:1/health", "--interval-s", "1"], timeout: 20s))?
  }?
  assert !outcome.status.ok and outcome.status.exit_code()? == 1
  assert "state directory must be outside candidate stack" in outcome.stderr.decode_lossy()
}

test deploy_refuses_arguments_dirty_tree_and_missing_iac [fs, process, env, time, error] {
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  let setup = setup_repo(dir)?
  let repo = setup.get("repo")?.require(Path)?
  let iac_root = setup.get("iac_root")?.require(Path)?
  let xsh = process.which("xsh")?
  let usage = process.capture(process.command_argv(xsh, [xsh, deploy_script(repo), "unexpected"], timeout: 20s))?
  assert !usage.status.ok and usage.status.exit_code()? == 2
  assert "usage: deploy/observer/deploy.xsh" in usage.stderr.decode_lossy()
  let log = dir / "iac.log"
  let packaged = dir / "packaged"
  let stuff = repo / "deploy/observer/stuff-content.json"
  stuff.write(stuff.read_text()? + " ")
  let dirty = process.capture(process.command_argv(xsh, [xsh, deploy_script(repo)],
    env: {IAC_ROOT: iac_root.display(), IAC_LOG: log.display(), IAC_PACKAGED: packaged.display()}, timeout: 30s))?
  assert !dirty.status.ok and dirty.status.exit_code()? == 1
  assert "Commit tracked changes before deploying the observer." in dirty.stderr.decode_lossy()
  assert !log.exists()?
  let missing = process.capture(process.command_argv(xsh, [xsh, deploy_script(repo)],
    env: {IAC_ROOT: (dir / "missing-iac").display(), IAC_LOG: log.display(), IAC_PACKAGED: packaged.display()}, timeout: 30s))?
  assert !missing.status.ok and missing.status.exit_code()? == 1
  assert "Set IAC_ROOT to an IaC checkout with bin/iac, or put iac on PATH." in missing.stderr.decode_lossy()
}

const STAGE_SERVER = r"""
let listener = net.listen("127.0.0.1", 0)?
print $listener.port
io.flush_stdout()?
loop {
  let connection = match listener.accept(timeout: 60s) { Ok(value)=>value, Err(_)=>{ break } }
  var buffer = b""
  var head = net.parse_request_head(buffer)?
  while head == null {
    let part = connection.recv(4096, timeout: 5s)?
    if part.is_empty() { break }
    buffer = bytes.concat([buffer, part])
    head = net.parse_request_head(buffer)?
  }
  guard let parsed = head else { let _ = connection.close(); continue }
  let body = if parsed.target == "/api/v1/hosts" {
    "{\"hosts\":[{\"name\":\"alpha\",\"revoked\":false,\"lastReceivedAtMs\":1,\"freshness\":{\"state\":\"reporting\",\"staleAfterMs\":120000},\"collection\":{\"sampleIntervalMs\":10000}}],\"retiredHosts\":0}"
  } else {
    "{\"service\":\"stats\",\"status\":\"ok\",\"checks\":{}}"
  }
  let response = f"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
  let _ = connection.send(bytes.from_text(response), timeout: 5s)
  let _ = connection.close()
}
"""

test staged_tree_runs_loopback_observer_from_elsewhere [fs, process, env, time, net, error] {
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  let setup = setup_repo(dir)?
  let repo = setup.get("repo")?.require(Path)?
  let iac_root = setup.get("iac_root")?.require(Path)?
  let log = dir / "iac.log"
  let packaged = dir / "packaged"
  let xsh = process.which("xsh")?
  let deployed = process.capture(process.command_argv(xsh, [xsh, deploy_script(repo)],
    env: {IAC_ROOT: iac_root.display(), IAC_LOG: log.display(), IAC_PACKAGED: packaged.display()}, timeout: 30s))?
  assert deployed.status.ok, deployed.stderr.decode_lossy()
  let server_script = dir / "stage-server.xsh"
  server_script.write(STAGE_SERVER)
  let server = process.spawn_duplex(process.command_argv(xsh, [xsh, server_script]), lifetime: 60s)?
  defer { server.cancel(signal: "TERM", kill_after: 1s) }
  guard let port_line = server.read_stdout_line(128, timeout: 20s)? else { fail "server did not start" }
  let origin = f"http://127.0.0.1:{port_line as Str as Int}"
  let elsewhere = dir / "elsewhere"
  elsewhere.mkdir()
  let state = dir / "state"
  let candidate = dir / "candidate"
  candidate.mkdir()
  let command = process.command_argv(xsh, [xsh, packaged / "observer.xsh", "--state-dir", state, "--candidate-dir", candidate,
    "--hosts", "alpha", "--health", f"{origin}/health", "--interval-s", "60"], cwd: elsewhere, env: {STATS_URL: origin})
  let observer = process.spawn_duplex(command, lifetime: 60s)?
  defer { observer.cancel(signal: "TERM", kill_after: 1s) }
  let started = time.monotonic()?
  var ready = false
  while !ready and (time.monotonic()? - started) / 1000000 < 15000 {
    time.sleep(50ms)
    let evidence = state / "evidence.jsonl"
    if evidence.exists()? {
      let conditions = [json.decode(line)?.require(Map[Any])?.get("condition")?.require(Str)? for line in evidence.read_lines()?]
      if "hosts" in conditions and "health" in conditions { ready = true }
    }
  }
  assert ready
  let conditions = [json.decode(line)?.require(Map[Any])?.get("condition")?.require(Str)? for line in (state / "evidence.jsonl").read_lines()?]
  assert conditions == ["hosts", "health"]
  observer.cancel(signal: "TERM", kill_after: 1s)
}

test deploy_requires_xsh_and_openssl_before_packaging [fs, process, env, time, error] {
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  let setup = setup_repo(dir)?
  let repo = setup.get("repo")?.require(Path)?
  let iac_root = setup.get("iac_root")?.require(Path)?
  let log = dir / "iac.log"
  let packaged = dir / "packaged"
  let xsh = process.which("xsh")?
  let support = ["realpath", "uname", "ls"]
  let missing_xsh = dir / "bin-missing-xsh"
  missing_xsh.mkdir()
  for name in support {
    let target = process.which(name)?
    (missing_xsh / name).symlink(to: target)
  }
  (missing_xsh / "sh").symlink(to: p"/bin/sh")
  let first = process.capture(process.command_argv(xsh, [xsh, deploy_script(repo)],
    env: {IAC_ROOT: iac_root.display(), IAC_LOG: log.display(), IAC_PACKAGED: packaged.display(), PATH: missing_xsh.display()}, timeout: 20s))?
  assert !first.status.ok and first.status.exit_code()? == 1
  assert "xsh must be on PATH to deploy the observer." in first.stderr.decode_lossy()
  let missing_openssl = dir / "bin-missing-openssl"
  missing_openssl.mkdir()
  (missing_openssl / "xsh").symlink(to: xsh)
  for name in support {
    let target = process.which(name)?
    (missing_openssl / name).symlink(to: target)
  }
  (missing_openssl / "sh").symlink(to: p"/bin/sh")
  let second = process.capture(process.command_argv(xsh, [xsh, deploy_script(repo)],
    env: {IAC_ROOT: iac_root.display(), IAC_LOG: log.display(), IAC_PACKAGED: packaged.display(), PATH: missing_openssl.display()}, timeout: 20s))?
  assert !second.status.ok and second.status.exit_code()? == 1
  assert "openssl must be on PATH to deploy the observer." in second.stderr.decode_lossy()
  assert !log.exists()?
}
