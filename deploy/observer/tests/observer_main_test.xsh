const SERVER = r"""
let log_path = fp"{args[0]}"
let listener = net.listen("127.0.0.1", 0)?
print $listener.port
io.flush_stdout()?
let hosts_body = "{\"hosts\":[{\"name\":\"alpha\",\"revoked\":false,\"lastReceivedAtMs\":1,\"freshness\":{\"state\":\"stale\",\"staleAfterMs\":120000},\"collection\":{\"sampleIntervalMs\":10000}}],\"retiredHosts\":0}"
let health_body = "{\"service\":\"stats\",\"status\":\"ok\",\"checks\":{}}"
let config_body = "{\"name\":\"stuff\",\"hostIds\":[\"h_0123456789abcdef0123456789abcdef\"],\"healthUrl\":\"https://example.invalid/health\",\"unit\":\"stuff.service\",\"createdAtMs\":1,\"health\":{\"status\":\"ok\",\"atMs\":1000,\"ms\":5,\"httpStatus\":200,\"reason\":null,\"checks\":[]}}"
let history_body = "{\"projectId\":\"stuff\",\"worker\":\"stuff\",\"deployments\":[{\"id\":\"00000000-0000-4000-8000-000000000001\",\"atMs\":1000,\"source\":\"marker\",\"message\":\"release\",\"versions\":[{\"id\":\"v1\",\"percentage\":100}],\"deferred\":false}],\"markers\":[{\"deploymentId\":\"00000000-0000-4000-8000-000000000001\",\"markerId\":\"m-v1\",\"hostIds\":[]}]}"
let changes_body = "{\"service\":\"stuff\",\"retentionMs\":604800000,\"limit\":200,\"transitions\":[{\"atMs\":1000,\"status\":\"ok\",\"httpStatus\":200,\"reason\":null}]}"
let incident_body = "{\"state\":\"silent\",\"reason\":\"test\",\"atMs\":1000,\"fromMs\":0,\"toMs\":1000,\"rule\":{\"lookbackMinutes\":1440,\"maxHistoryFrames\":15000,\"currentMinutes\":5,\"maxCurrentMinutes\":30,\"minEvents\":20,\"minFailed\":10,\"minBadMinutes\":3,\"minBaselineEvents\":100,\"minRise\":0.1,\"unprovenShare\":0.5,\"recoveryMinutes\":15,\"silentAfterMs\":420000},\"operations\":[],\"moreOperations\":false,\"producers\":{\"state\":\"reporting\",\"reporting\":1,\"stopped\":0,\"silentCount\":0,\"expected\":1,\"silent\":[]},\"coverage\":null,\"gaps\":[],\"notDetected\":\"edge failures\"}"
loop {
  let connection = match listener.accept(timeout: 60s) {
    Ok(value) => value,
    Err(_) => { break },
  }
  var buffer = b""
  var head_value = net.parse_request_head(buffer)?
  while head_value == null {
    let part = connection.recv(4096, timeout: 5s)?
    if part.is_empty() { break }
    buffer = bytes.concat([buffer, part])
    head_value = net.parse_request_head(buffer)?
  }
  guard let head = head_value else { let _ = connection.close(); continue }
  let target = head.target
  let previous = if log_path.exists()? { log_path.read_text()? } else { "" }
  log_path.write(previous + target + "\n")
  var body = "{}"
  if target == "/api/v1/hosts" { body = hosts_body } else if target == "/health" { body = health_body } else if target == "/api/v1/services/stuff" { body = config_body } else if target == "/api/v1/services/stuff/deployments" { body = history_body } else if target == "/api/v1/services/stuff/health/transitions" { body = changes_body } else if target == "/api/observe/stuff/external/incident" { body = incident_body } else if target == "/large" { body = "x".repeat(300000)? } else if target == "/overcap" { body = "x".repeat(16777217)? } else if target == "/small" or target == "/custom" { body = "ok" } else if target == "/health-runners" { body = "{}" }
  let response = f"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
  let _ = connection.send(bytes.from_text(response), timeout: 10s)
  let _ = connection.close()
}
"""

pure has_incident(text: Str) -> Bool { "/api/observe/stuff/external/incident" in text }

pure content_complete(text: Str) -> Bool {
  let lines = text.split("\n")
  let smalls = [line for line in lines if line == "/small"].len()
  smalls >= 3 and "/large" in lines and "/custom" in lines
}

proc wait_log(file: Path, content_mode: Bool, timeout_ms: Int) -> Result[Str, Error] {
  let started = time.monotonic()?
  loop {
    if file.exists()? {
      let text = file.read_text()?
      if (if content_mode { content_complete(text) } else { has_incident(text) }) { return Ok(text) }
    }
    if (time.monotonic()? - started) / 1000000 > timeout_ms { fail "timed out waiting for server log" }
    time.sleep(25ms)
  }
  Ok("")
}

test observer_records_main_loop_and_continues_existing_journal [fs, process, env, net, time, error] { |ctx|
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  let server_script = dir / "server.xsh"
  server_script.write(SERVER)
  let log = dir / "requests.log"
  let runtime = process.which("xsh")?
  let server = process.spawn_duplex(process.command_argv(runtime, [runtime, server_script, log]), lifetime: 60s)?
  defer { server.cancel(signal: "TERM", kill_after: 1s) }
  guard let port_line = server.read_stdout_line(128, timeout: 20s)? else { fail "server did not start" }
  let port = port_line as Str as Int
  let origin = f"http://127.0.0.1:{port}"
  let state = dir / "state"
  let candidate = dir / "candidate"
  candidate.mkdir()
  state.mkdir()
  (state / "alerts.jsonl").write("{\"at\":\"2024-01-01T00:00:00.123Z\",\"condition\":\"health\",\"transition\":\"open\",\"delivery\":\"unconfigured\"}\n")
  (state / "runner-delivered.jsonl").write("")
  let command = process.command_argv(runtime, [runtime, p"deploy/observer/observer.xsh", "--state-dir", state, "--candidate-dir", candidate,
    "--hosts", "alpha", "--health", f"{origin}/health", "--interval-s", "60", "--incident-services", "stuff"],
    env: {STATS_URL: origin})
  let observer = process.spawn_duplex(command, lifetime: 60s)?
  defer { observer.cancel(signal: "TERM", kill_after: 1s) }
  let _ = wait_log(log, false, 20000)?
  let deadline = time.monotonic()? + 20000000000
  while time.monotonic()? < deadline {
    let evidence = state / "evidence.jsonl"
    let alerts_file = state / "alerts.jsonl"
    if evidence.exists()? and alerts_file.exists()? {
      let conditions: List[Str] = [json.decode(line)?.require(Map[Any])?.get("condition")?.require(Str)? for line in evidence.read_lines()?]
      if "hosts" in conditions and "health" in conditions and "incident:stuff" in conditions and "silent:stuff" in alerts_file.read_text()? { break }
    }
    time.sleep(25ms)
  }
  let evidence = state / "evidence.jsonl"
  assert evidence.exists()?
  let conditions = [json.decode(line)?.require(Map[Any])?.get("condition")?.require(Str)? for line in evidence.read_lines()?]
  assert "hosts" in conditions and "health" in conditions and "incident:stuff" in conditions
  let alerts = (state / "alerts.jsonl").read_text()?
  let alert_rows = [json.decode(line)?.require(Map[Any])? for line in alerts.split("\n") if line != ""]
  let pairs = [[row.get("condition")?.require(Str)?, row.get("transition")?.require(Str)?] for row in alert_rows]
  assert pairs == [["health", "open"], ["hosts", "open"], ["health", "resolve"], ["silent:stuff", "open"]]
  observer.cancel(signal: "TERM", kill_after: 1s)
}

test content_scheduling_slows_large_and_respects_intervals [fs, process, env, net, time, error] { |ctx|
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  let server_script = dir / "server.xsh"
  server_script.write(SERVER)
  let log = dir / "requests.log"
  let runtime = process.which("xsh")?
  let server = process.spawn_duplex(process.command_argv(runtime, [runtime, server_script, log]), lifetime: 60s)?
  defer { server.cancel(signal: "TERM", kill_after: 1s) }
  guard let port_line = server.read_stdout_line(128, timeout: 20s)? else { fail "server did not start" }
  let port = port_line as Str as Int
  let origin = f"http://127.0.0.1:{port}"
  let state = dir / "state"
  let candidate = dir / "candidate"
  candidate.mkdir()
  let targets = dir / "targets.json"
  let small = f"{{\"name\":\"small\",\"path\":\"direct\",\"resolve\":\"127.0.0.1\",\"url\":\"http://origin.test:{port}/small\"}}"
  let large = f"{{\"name\":\"large\",\"path\":\"direct\",\"resolve\":\"127.0.0.1\",\"url\":\"http://origin.test:{port}/large\"}}"
  let custom = f"{{\"name\":\"custom\",\"path\":\"direct\",\"resolve\":\"127.0.0.1\",\"url\":\"http://origin.test:{port}/custom\",\"intervalS\":300}}"
  targets.write(f"[{small},{large},{custom}]")
  let command = process.command_argv(runtime, [runtime, p"deploy/observer/observer.xsh", "--state-dir", state, "--candidate-dir", candidate,
    "--hosts", "alpha", "--health", f"{origin}/health", "--interval-s", "60", "--content-file", targets, "--content-interval-s", "0.05"],
    env: {STATS_URL: origin})
  let observer = process.spawn_duplex(command, lifetime: 60s)?
  defer { observer.cancel(signal: "TERM", kill_after: 1s) }
  let _ = wait_log(log, true, 20000)?
  let text = log.read_text()?
  let lines = text.split("\n")
  assert [line for line in lines if line == "/small"].len() >= 3
  assert [line for line in lines if line == "/large"].len() == 1
  assert [line for line in lines if line == "/custom"].len() == 1
  observer.cancel(signal: "TERM", kill_after: 1s)
}

test content_over_cap_counts_as_large_and_is_not_refetched [fs, process, env, net, time, error] { |ctx|
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  let server_script = dir / "server.xsh"
  server_script.write(SERVER)
  let log = dir / "requests.log"
  let runtime = process.which("xsh")?
  let server = process.spawn_duplex(process.command_argv(runtime, [runtime, server_script, log]), lifetime: 60s)?
  defer { server.cancel(signal: "TERM", kill_after: 1s) }
  guard let port_line = server.read_stdout_line(128, timeout: 20s)? else { fail "server did not start" }
  let port = port_line as Str as Int
  let origin = f"http://127.0.0.1:{port}"
  let state = dir / "state"
  let candidate = dir / "candidate"
  candidate.mkdir()
  let targets = dir / "targets.json"
  targets.write(f"[{{\"name\":\"overcap\",\"path\":\"direct\",\"resolve\":\"127.0.0.1\",\"url\":\"http://origin.test:{port}/overcap\"}}]")
  let command = process.command_argv(runtime, [runtime, p"deploy/observer/observer.xsh", "--state-dir", state, "--candidate-dir", candidate,
    "--hosts", "alpha", "--health", f"{origin}/health", "--interval-s", "60", "--content-file", targets, "--content-interval-s", "0.2"],
    env: {STATS_URL: origin})
  let observer = process.spawn_duplex(command, lifetime: 60s)?
  defer { observer.cancel(signal: "TERM", kill_after: 1s) }
  let started = time.now()
  var done = false
  while time.now() - started < 15000 and !done {
    time.sleep(25ms)
    let file = state / "content.jsonl"
    if file.exists()? and "\"condition\":\"overcap\"" in file.read_text()? { done = true }
  }
  assert done, "over-cap content check did not finish"
  let lines = (state / "content.jsonl").read_lines()?
  let row = json.decode(lines[lines.len() - 1])?.require(Map[Any])?
  assert row.get("ok")?.require(Bool)? == false
  assert row.get("error")?.require(Str)? == "ERR_BODY_TOO_LARGE"
  assert row.get("status")?.require(Int)? == 200
  assert row.get("ttfbMs")?.require(Int)? >= 0
  assert row.get("bytes")?.require(Int)? > 262144
  assert row.get("bytes")?.require(Int)? <= 16777216
  time.sleep(1500ms)
  let request_log = log.read_text()?
  let fetches = [line for line in request_log.split("\n") if line == "/overcap"].len()
  assert fetches == 1, f"over-cap target fetched {fetches} times"
  observer.cancel(signal: "TERM", kill_after: 1s)
}

test observer_rejects_bad_configuration_and_symlink_entry [fs, process, env, net, time, error] { |ctx|
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  let xsh = process.which("xsh")?
  let no_args = process.capture(process.command_argv(xsh, [xsh, p"deploy/observer/observer.xsh"], timeout: 20s))?
  assert !no_args.status.ok and no_args.status.exit_code()? == 1
  assert "all paths and options are required" in no_args.stderr.decode_lossy()
  let current = dir / "current"
  current.symlink(to: path.absolute(p"deploy/observer")?)
  let via_link = process.capture(process.command_argv(xsh, [xsh, current / "observer.xsh"], timeout: 20s))?
  assert !via_link.status.ok and via_link.status.exit_code()? == 1
  assert "all paths and options are required" in via_link.stderr.decode_lossy()

  let candidate = dir / "candidate"
  candidate.mkdir()
  let nested = candidate / "state"
  let bad = process.capture(process.command_argv(xsh, [xsh, p"deploy/observer/observer.xsh", "--state-dir", nested, "--candidate-dir", candidate,
    "--hosts", "h", "--health", "http://127.0.0.1:1/health", "--interval-s", "1"], timeout: 20s))?
  assert !bad.status.ok and bad.status.exit_code()? == 1
  assert "state directory must be outside candidate stack" in bad.stderr.decode_lossy()

  let state = dir / "state"
  state.mkdir()
  let webhook = dir / "url"
  webhook.write("http://example.invalid/private")
  let bad_webhook = process.capture(process.command_argv(xsh, [xsh, p"deploy/observer/observer.xsh", "--state-dir", state, "--candidate-dir", candidate,
    "--hosts", "h", "--health", "http://127.0.0.1:1/health", "--interval-s", "1", "--runner-webhook-file", webhook], timeout: 20s))?
  assert !bad_webhook.status.ok and bad_webhook.status.exit_code()? == 1
  assert "invalid runner webhook file" in bad_webhook.stderr.decode_lossy()
}

test main_failure_exits_while_content_loop_runs [fs, process, env, net, time, error] { |ctx|
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  let state = dir / "state"
  let candidate = dir / "candidate"
  candidate.mkdir()
  state.mkdir()
  (state / "evidence.jsonl").mkdir()
  let targets = dir / "targets.json"
  targets.write("[{\"name\":\"x\",\"path\":\"direct\",\"resolve\":\"127.0.0.1\",\"url\":\"http://origin.test:1/x\"}]")
  let xsh = process.which("xsh")?
  let command = process.command_argv(xsh, [xsh, p"deploy/observer/observer.xsh", "--state-dir", state, "--candidate-dir", candidate,
    "--hosts", "h", "--health", "http://127.0.0.1:1/health", "--interval-s", "1", "--content-file", targets],
    env: {STATS_URL: "http://127.0.0.1:1"}, timeout: 10s)
  let result = process.capture(command)?
  assert !result.status.ok and result.status.exit_code()? == 1
}

test runner_health_port_serves_redacted_health [fs, process, env, net, time, error] { |ctx|
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  let controller_script = dir / "controller.xsh"
  controller_script.write(r"""let listener = net.listen("127.0.0.1", 0)?
print $listener.port
io.flush_stdout()?
loop {
  let connection = match listener.accept(timeout: 30s) { Ok(value)=>value, Err(_)=>{ break } }
  var buffer = b""
  var head = net.parse_request_head(buffer)?
  while head == null {
    let part = connection.recv(4096, timeout: 5s)?
    if part.is_empty() { break }
    buffer = bytes.concat([buffer, part])
    head = net.parse_request_head(buffer)?
  }
  let now = time.now()
  let body = f"{{\"ok\":true,\"policy\":{{\"labels\":[\"mac\"],\"lanes\":[{{\"name\":\"pilot\",\"trusted_refs\":[\"refs/heads/main\"],\"trusted_repositories\":[\"owner/pilot\"],\"trusted_events\":[\"push\"],\"trusted_workflows\":[\"build.yml\"]}}]}},\"scheduler\":{{\"assigned\":{{\"pilot\":0}},\"active\":[],\"max_concurrency\":1,\"sampled_at_ms\":{now},\"unconfirmed_removals\":0}},\"github_session\":{{\"connected\":true,\"lanes\":{{\"pilot\":{{\"connected\":true}}}}}},\"vm_execution\":{{\"verified\":true}}}}"
  let response = f"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
  let _ = connection.send(bytes.from_text(response), timeout: 5s)
  let _ = connection.close()
}
""")
  let runtime = process.which("xsh")?
  let controller = process.spawn_duplex(process.command_argv(runtime, [runtime, controller_script]), lifetime: 60s)?
  defer { controller.cancel(signal: "TERM", kill_after: 1s) }
  guard let port_line = controller.read_stdout_line(128, timeout: 20s)? else { fail "controller did not start" }
  let controller_port = port_line as Str as Int
  let probe = net.listen("127.0.0.1", 0)?
  let health_port = probe.port
  probe.close()
  let state = dir / "state"
  let candidate = dir / "candidate"
  candidate.mkdir()
  let apps = dir / "apps.json"
  apps.write("{}")
  let command = process.command_argv(runtime, [runtime, p"deploy/observer/observer.xsh", "--state-dir", state, "--candidate-dir", candidate,
    "--hosts", "alpha", "--health", "http://127.0.0.1:1/health", "--interval-s", "60",
    "--smolrunners", f"http://127.0.0.1:{controller_port}/operationalz", "--runner-apps", apps, "--runner-health-port", f"{health_port}"],
    env: {STATS_URL: "http://127.0.0.1:1"})
  let observer = process.spawn_duplex(command, lifetime: 60s)?
  defer { observer.cancel(signal: "TERM", kill_after: 1s) }
  let url = f"http://127.0.0.1:{health_port}/health"
  let started = time.monotonic()?
  var ready = false
  var response_body = b""
  while !ready and (time.monotonic()? - started) / 1000000 < 15000 {
    time.sleep(50ms)
    match net.request({url: url, method: "GET", timeout: 15s, redirects: 0, redirect_limit: "return", max_body_bytes: 65536}) {
      Ok(value) => {
        if value.status == 200 {
          ready = true
          response_body = value.body
        }
      },
      Err(_) => (),
    }
  }
  assert ready
  let body = json.decode(response_body.utf8() ?? "")?.require(Map[Any])?
  assert body.get("service")?.require(Str)? == "smolrunners-macos"
  assert body.get("status")?.require(Str)? == "degraded"
  let checks = body.get("checks")?.require(Map[Any])?
  assert checks.get("github")?.require(Map[Any])?.get("detail")?.require(Str)? == "demand unknown for pilot"
  let missing = net.request({url: f"http://127.0.0.1:{health_port}/other", method: "GET", timeout: 15s, redirects: 0, redirect_limit: "return", max_body_bytes: 1024})?
  assert missing.status == 404
  let evidence = state / "evidence.jsonl"
  let evidence_deadline = time.monotonic()? + 5000000000
  while !evidence.exists()? and time.monotonic()? < evidence_deadline { time.sleep(20ms) }
  assert evidence.read_lines()?.len() >= 1
  assert "demand unknown" not in ((state / "evidence.jsonl").read_text()?)
  var idle: List[TcpConnection] = []
  for _ in range(100) {
    idle += [net.connect("127.0.0.1", health_port, timeout: 2s)?]
  }
  let health_started = time.monotonic()?
  let quick = net.request({url: url, method: "GET", timeout: 3s, redirects: 0, redirect_limit: "return", max_body_bytes: 65536})?
  let health_elapsed = (time.monotonic()? - health_started) / 1000000
  assert quick.status == 200
  assert health_elapsed < 1000, f"health took {health_elapsed} ms with 100 idle connections"
  for connection in idle { let _ = connection.close() }
  observer.cancel(signal: "TERM", kill_after: 1s)
}

test empty_http_and_tcp_options_fail_and_trailing_options_use_defaults {
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  let candidate = dir / "candidate"
  candidate.mkdir()
  let xsh = process.which("xsh")?
  for option in ["--http", "--tcp"] {
    let state = dir / ("state-" + option[2..])
    state.mkdir()
    let result = process.capture(process.command_argv(xsh, [xsh, p"deploy/observer/observer.xsh", "--state-dir", state, "--candidate-dir", candidate,
      "--hosts", "alpha", "--health", "http://127.0.0.1:1/health", "--interval-s", "60", option, ""], timeout: 10s))?
    assert !result.status.ok and result.status.exit_code()? == 1
    assert f"invalid {option} check name in \"\"" in result.stderr.decode_lossy()
  }
  let trailing_options: List[List[Str]] = [
    ["--http"],
    ["--tcp"],
    ["--content-interval-s"],
    ["--retained-count"],
    ["--incident-services"],
    ["--content-file"],
  ]
  for index in range(trailing_options.len()) {
    let extra = trailing_options[index]
    let state = dir / f"trailing-{index}"
    state.mkdir()
    let argv: List[Str] = [xsh.display(), p"deploy/observer/observer.xsh".display(), "--state-dir", state.display(), "--candidate-dir", candidate.display(),
      "--hosts", "alpha", "--health", "http://127.0.0.1:1/health", "--interval-s", "60", @extra]
    let handle = process.spawn_duplex(process.command_argv(xsh, argv), lifetime: 10s)?
    var running = false
    match handle.read_stderr(4096, timeout: 600ms) {
      Err(_) => running = true,
      else => (),
    }
    if running {
      handle.cancel(signal: "TERM", kill_after: 1s)
    } else {
      let _ = wait handle?
    }
    assert running, f"trailing option {extra[0]} did not run"
  }
  let state = dir / "hook"
  state.mkdir()
  let hook = process.capture(process.command_argv(xsh, [xsh, p"deploy/observer/observer.xsh", "--state-dir", state, "--candidate-dir", candidate,
    "--hosts", "alpha", "--health", "http://127.0.0.1:1/health", "--interval-s", "60", "--runner-webhook-file"], timeout: 10s))?
  assert !hook.status.ok and hook.status.exit_code()? == 1
  assert "invalid runner webhook file" in hook.stderr.decode_lossy()
}
