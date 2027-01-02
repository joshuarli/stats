# Live runner-worker timings match the behavior recorded once from observer.mjs
# and runners.mjs under Node 26.13.1 at revision c7a90118. No Node runs here.

const CONTROLLER = r"""
proc send_json(connection: TcpConnection, status: Int, body: Str) {
  let reason = if status == 200 { "OK" } else { "Error" }
  let wire = f"HTTP/1.1 {status} {reason}\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
  let _ = connection.send(bytes.from_text(wire), timeout: 2s)
  let _ = connection.close()
}
let mode = args[0]
let first_delay = if args.len() > 1 { args[1] as Int } else { 0 }
let listener = net.listen("127.0.0.1", 0)?
print $listener.port
io.flush_stdout()?
var first_op = true
loop {
  let accepted = listener.accept(timeout: 60s)
  let connection = match accepted {
    Ok(value) => value,
    Err(_) => { break },
  }
  var buffer = b""
  var head = net.parse_request_head(buffer)?
  while head == null {
    let part = connection.recv(4096, timeout: 5s)?
    if part.is_empty() { break }
    buffer = bytes.concat([buffer, part])
    head = net.parse_request_head(buffer)?
  }
  guard let parsed = head else { let _ = connection.close(); continue }
  let target = parsed.target
  if target == "/api/v1/hosts" {
    let body = "{\"hosts\":[{\"name\":\"alpha\",\"revoked\":false,\"lastReceivedAtMs\":" + f"{time.now()}" + ",\"freshness\":{\"state\":\"reporting\",\"staleAfterMs\":120000},\"collection\":{\"sampleIntervalMs\":10000}}],\"retiredHosts\":0}"
    send_json(connection, 200, body)
  } else if target == "/health" {
    send_json(connection, 200, "{\"service\":\"stats\",\"status\":\"ok\",\"checks\":{}}")
  } else if target == "/op" {
    if first_op and first_delay > 0 { time.sleep(time.millis(first_delay)) }
    first_op = false
    let lane_a = "{\"name\":\"a\",\"trusted_refs\":[\"refs/heads/main\"],\"trusted_repositories\":[\"owner/a\"],\"trusted_events\":[\"push\"],\"trusted_workflows\":[\"b.yml\"]}"
    let lane_b = "{\"name\":\"b\",\"trusted_refs\":[\"refs/heads/main\"],\"trusted_repositories\":[\"owner/b\"],\"trusted_events\":[\"push\"],\"trusted_workflows\":[\"b.yml\"]}"
    let lanes = if mode == "one" or mode == "array" { f"[{lane_a}]" } else { f"[{lane_a},{lane_b}]" }
    let assigned = if mode == "array" { "[]" } else if mode == "one" { "{\"a\":0}" } else { "{\"a\":0,\"b\":0}" }
    let session_lanes = if mode == "one" or mode == "array" { "{\"a\":{\"connected\":true}}" } else { "{\"a\":{\"connected\":true},\"b\":{\"connected\":true}}" }
    let body = "{\"ok\":true,\"policy\":{\"labels\":[\"mac\"],\"lanes\":" + lanes + "},\"scheduler\":{\"assigned\":" + assigned + ",\"active\":[],\"max_concurrency\":1,\"sampled_at_ms\":" + f"{time.now()}" + ",\"unconfirmed_removals\":0},\"github_session\":{\"connected\":true,\"lanes\":" + session_lanes + "},\"vm_execution\":{\"verified\":true}}"
    send_json(connection, 200, body)
  } else {
    send_json(connection, 404, "{}")
  }
}
"""

const GITHUB = r"""
type Held = {conn: TcpConnection, due: Int, body: Str}
proc send_json(connection: TcpConnection, status: Int, body: Str) {
  let wire = f"HTTP/1.1 {status} OK\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
  let _ = connection.send(bytes.from_text(wire), timeout: 2s)
  let _ = connection.close()
}
let mode = args[0]
let slow_ms = if args.len() > 1 { args[1] as Int } else { 0 }
let log_text = if args.len() > 2 { args[2] } else { "" }
let listener = net.listen("127.0.0.1", 0)?
print $listener.port
io.flush_stdout()?
var held: List[Held] = []
loop {
  let accepted = listener.accept(timeout: 50ms)
  match accepted {
    Ok(connection) => {
      var buffer = b""
      var head = net.parse_request_head(buffer)?
      while head == null {
        let part = connection.recv(4096, timeout: 5s)?
        if part.is_empty() { break }
        buffer = bytes.concat([buffer, part])
        head = net.parse_request_head(buffer)?
      }
      if let parsed = head {
        let target = parsed.target
        if log_text != "" {
          let log_path = fp"{log_text}"
          let previous = if log_path.exists()? { log_path.read_text()? } else { "" }
          log_path.write(previous + target + "\n")
        }
        if target.starts_with("/app/installations/") {
          send_json(connection, 200, "{\"token\":\"SECRETTOKEN-abc\",\"permissions\":{\"actions\":\"read\"},\"expires_at\":\"2099-01-01T00:00:00.000Z\"}")
        } else if target.starts_with("/repos/") {
          let body = if "jobs" in target { "{\"total_count\":0,\"jobs\":[]}" } else { "{\"total_count\":0,\"workflow_runs\":[]}" }
          if mode == "hang" {
            held += [Held(conn: connection, due: 0, body: body)]
          } else if mode == "slow" {
            held += [Held(conn: connection, due: time.monotonic()? / 1000000 + slow_ms, body: body)]
          } else if mode == "fail" {
            send_json(connection, 500, "{}")
          } else {
            send_json(connection, 200, body)
          }
        } else {
          send_json(connection, 404, "{}")
        }
      } else {
        let _ = connection.close()
      }
    },
    Err(NetError.Timeout) => (),
    Err(_) => (),
  }
  if mode == "slow" and !held.is_empty() {
    let now = time.monotonic()? / 1000000
    var remaining: List[Held] = []
    for item in held {
      if now >= item.due {
        send_json(item.conn, 200, item.body)
      } else {
        remaining += [item]
      }
    }
    held = remaining
  }
}
"""

proc prepare_app(dir: Path, github_origin: Str) -> Result[Path, Error] {
  let app = dir / "app"
  app.mkdir()
  for entry in fs.children(p"deploy/observer")? {
    if entry.kind == "file" and entry.name.ends_with(".xsh") and entry.name != "deploy.xsh" {
      entry.path.copy(to: app / entry.name)
    }
  }
  for name in ["check_hosts.xsh", "service_check.xsh", "service_incident.xsh", "services.xsh", "display.xsh"] {
    (p"packages/xsh-statsctl" / name).copy(to: app / name)
  }
  let runners_file = app / "runners.xsh"
  runners_file.write(runners_file.read_text()?.replace("https://api.github.com", with: github_origin))
  Ok(app)
}

proc free_port() -> Result[Int, Error] {
  let probe = net.listen("127.0.0.1", 0)?
  let port = probe.port
  let _ = probe.close()
  Ok(port)
}

proc health_get(port: Int, timeout: Duration) -> Map[Any] {
  let started = match time.monotonic() {
    Ok(value) => value,
    Err(_) => 0,
  }
  let result = net.request({url: f"http://127.0.0.1:{port}/health", method: "GET", timeout: timeout, redirects: 0, redirect_limit: "return", max_body_bytes: 65536})
  let now = match time.monotonic() {
    Ok(value) => value,
    Err(_) => started,
  }
  let ms = (now - started) / 1000000
  match result {
    Ok(response) => { let row: Map[Any] = {ok: true, status: response.status, ms: ms, body: response.body.utf8() ?? ""}; row },
    Err(_) => { let row: Map[Any] = {ok: false, status: 0, ms: ms, body: ""}; row },
  }
}

proc first_health(port: Int, timeout_ms: Int) -> Result[Map[Any], Error] {
  let started = time.now()
  loop {
    let response = health_get(port, 150ms)
    if response.get("ok")?.require(Bool)? { return Ok(response) }
    if time.now() - started > timeout_ms { fail "health port did not answer" }
    time.sleep(25ms)
  }
  fail "health port did not answer"
}

proc first_healthy(port: Int, timeout_ms: Int) -> Result[Map[Any], Error] {
  let started = time.now()
  loop {
    let response = health_get(port, 150ms)
    if response.get("ok")?.require(Bool)? and response.get("status")?.require(Int)? == 200 { return Ok(response) }
    if time.now() - started > timeout_ms { fail "health port did not become ready" }
    time.sleep(25ms)
  }
  fail "health port did not become ready"
}

proc evidence_samples(file: Path) -> List[Map[Any]] {
  if !(file.exists()?) { return [] }
  let rows = file.read_lines() ?? { |_| [] }
  var result: List[Map[Any]] = []
  for line in rows {
    if line == "" { continue }
    match json.decode(line) {
      Ok(value) => {
        match value.require(Map[Any]) {
          Ok(fields) => {
            let condition = fields.get("condition") ?? null
            if condition != null and condition.require(Str) is Ok("smolrunners") { result += [fields] }
          },
          Err(_) => (),
        }
      },
      Err(_) => (),
    }
  }
  result
}

proc alert_condition(file: Path, condition: Str, transition: Str) -> Bool {
  if !(file.exists()?) { return false }
  for line in file.read_lines() ?? { |_| [] } {
    if line == "" { continue }
    match json.decode(line) {
      Ok(value) => {
        match value.require(Map[Any]) {
          Ok(fields) => {
            let c = fields.get("condition") ?? null
            let t = fields.get("transition") ?? null
            if c != null and t != null {
              if let Ok(c_text) = c.require(Str) {
                if let Ok(t_text) = t.require(Str) {
                  if c_text == condition and t_text == transition { return true }
                }
              }
            }
          },
          Err(_) => (),
        }
      },
      Err(_) => (),
    }
  }
  false
}

proc contains_secret(root: Path, needle: Str) -> Bool {
  for entry in fs.walk(root, gitignore: false, hidden: true)? {
    if entry.kind != "file" { continue }
    let text = match entry.path.read_text() {
      Ok(value) => value,
      Err(_) => "",
    }
    if needle in text { return true }
  }
  false
}

proc make_key(dir: Path) -> Result[Path, Error] {
  let openssl = process.which("openssl")?
  let key = dir / "app.pem"
  let generated = process.capture(process.command_argv(openssl, [openssl, "genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", key.display()]))?
  assert generated.status.ok
  Ok(key)
}

test hung_github_keeps_health_and_ten_second_sampling_and_writes_no_token {
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  let key = make_key(dir)?
  let controller_script = dir / "controller.xsh"
  controller_script.write(CONTROLLER)
  let github_script = dir / "github.xsh"
  github_script.write(GITHUB)
  let runtime = process.which("xsh")?
  let controller = process.spawn_duplex(process.command_argv(runtime, [runtime, controller_script, "--", "two", "1500"]), lifetime: 70s)?
  defer { controller.cancel(signal: "TERM", kill_after: 1s) }
  guard let controller_line = controller.read_stdout_line(128, timeout: 10s)? else { fail "controller did not start" }
  let controller_origin = f"http://127.0.0.1:{controller_line as Str as Int}"
  let github = process.spawn_duplex(process.command_argv(runtime, [runtime, github_script, "--", "hang", "0", (dir / "github.log").display()]), lifetime: 70s)?
  defer { github.cancel(signal: "TERM", kill_after: 1s) }
  guard let github_line = github.read_stdout_line(128, timeout: 10s)? else { fail "github did not start" }
  let github_origin = f"http://127.0.0.1:{github_line as Str as Int}"
  let app = prepare_app(dir, github_origin)?
  let apps = dir / "apps.json"
  apps.write(f"{{\"owner\":{{\"client\":\"test\",\"installation\":\"5\",\"key\":{json.encode(key.display())?},\"repositories\":[\"owner/a\",\"owner/b\"]}}}}")
  let health_port = free_port()?
  let state = dir / "state"
  let candidate = dir / "candidate"
  candidate.mkdir()
  let tmp = dir / "tmp"
  tmp.mkdir()
  let command = process.command_argv(runtime, [runtime, app / "observer.xsh", "--state-dir", state, "--candidate-dir", candidate,
    "--hosts", "alpha", "--health", f"{controller_origin}/health", "--interval-s", "60",
    "--smolrunners", f"{controller_origin}/op", "--runner-apps", apps, "--runner-health-port", f"{health_port}"],
    env: {STATS_URL: controller_origin, TMPDIR: tmp.display()})
  let observer = process.spawn_duplex(command, lifetime: 60s)?
  defer { observer.cancel(signal: "TERM", kill_after: 1s) }
  let started = time.now()
  let first = first_health(health_port, 5000)?
  assert first.get("status")?.require(Int)? == 503
  assert time.now() - started < 1300, f"first health answered after {time.now() - started} ms"
  let deadline = started + 32000
  var next_health = time.now() + 1000
  var checks = 0
  var sampled_at: List[Int] = []
  var open_at: Int? = null
  var seen_count = 0
  loop {
    let now = time.now()
    if now >= deadline { break }
    let evidence_file = state / "evidence.jsonl"
    let current_count = evidence_samples(evidence_file).len()
    while seen_count < current_count {
      sampled_at += [now - started]
      seen_count += 1
    }
    if open_at == null and alert_condition(state / "alerts.jsonl", "smolrunners", "open") {
      open_at = now - started
    }
    if open_at != null { break }
    if now >= next_health {
      let response = health_get(health_port, 1200ms)
      let status_code = response.get("status")?.require(Int)?
      let elapsed_ms = response.get("ms")?.require(Int)?
      assert response.get("ok")?.require(Bool)? == true, f"health failed at {elapsed_ms} ms"
      if !evidence_samples(state / "evidence.jsonl").is_empty() {
        assert status_code == 200, f"health status {status_code} after a sample"
      } else {
        assert status_code == 503, f"health status {status_code} before a sample"
      }
      assert elapsed_ms < 1000, f"health took {elapsed_ms} ms"
      checks += 1
      next_health = time.now() + 1000
    }
    time.sleep(100ms)
  }
  assert open_at != null, "smolrunners alert did not open"
  let opened = open_at ?? 0
  assert opened >= 16000 and opened <= 27000, f"alert opened at {opened} ms"
  assert checks >= 5, f"only {checks} health checks"
  time.sleep(300ms)
  let rows = evidence_samples(state / "evidence.jsonl")
  assert rows.len() >= 2, f"only {rows.len()} evidence samples"
  let first_sample = sampled_at[0]
  assert first_sample <= 4500, f"first sample published at {first_sample} ms"
  assert sampled_at.len() >= 2
  let gap = sampled_at[1] - sampled_at[0]
  assert gap >= 9000 and gap <= 12500, f"sample gap {gap} ms"
  assert (rows[0].get("warming")?.require(Bool)? ?? false) == true
  assert "SECRETTOKEN" not in json.encode(rows)?
  let log_text = (dir / "github.log").read_text()?
  assert "/app/installations/5/access_tokens" in log_text, log_text
  observer.cancel(signal: "KILL", kill_after: 1s)
  time.sleep(500ms)
  assert !contains_secret(tmp, "SECRETTOKEN")
}

test slow_github_does_not_delay_health_or_sampling {
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  let key = make_key(dir)?
  let controller_script = dir / "controller.xsh"
  controller_script.write(CONTROLLER)
  let github_script = dir / "github.xsh"
  github_script.write(GITHUB)
  let runtime = process.which("xsh")?
  let controller = process.spawn_duplex(process.command_argv(runtime, [runtime, controller_script, "--", "one", "0"]), lifetime: 40s)?
  defer { controller.cancel(signal: "TERM", kill_after: 1s) }
  guard let controller_line = controller.read_stdout_line(128, timeout: 10s)? else { fail "controller did not start" }
  let controller_origin = f"http://127.0.0.1:{controller_line as Str as Int}"
  let github = process.spawn_duplex(process.command_argv(runtime, [runtime, github_script, "--", "slow", "6000"]), lifetime: 40s)?
  defer { github.cancel(signal: "TERM", kill_after: 1s) }
  guard let github_line = github.read_stdout_line(128, timeout: 10s)? else { fail "github did not start" }
  let github_origin = f"http://127.0.0.1:{github_line as Str as Int}"
  let app = prepare_app(dir, github_origin)?
  let apps = dir / "apps.json"
  apps.write(f"{{\"owner\":{{\"client\":\"test\",\"installation\":5,\"key\":{json.encode(key.display())?},\"repositories\":[\"owner/a\"]}}}}")
  let health_port = free_port()?
  let state = dir / "state"
  let candidate = dir / "candidate"
  candidate.mkdir()
  let tmp = dir / "tmp"
  tmp.mkdir()
  let command = process.command_argv(runtime, [runtime, app / "observer.xsh", "--state-dir", state, "--candidate-dir", candidate,
    "--hosts", "alpha", "--health", f"{controller_origin}/health", "--interval-s", "60",
    "--smolrunners", f"{controller_origin}/op", "--runner-apps", apps, "--runner-health-port", f"{health_port}"],
    env: {STATS_URL: controller_origin, TMPDIR: tmp.display()})
  let observer = process.spawn_duplex(command, lifetime: 40s)?
  defer { observer.cancel(signal: "TERM", kill_after: 1s) }
  let started = time.now()
  let first = first_healthy(health_port, 5000)?
  assert first.get("status")?.require(Int)? == 200
  let deadline = started + 13000
  var seen = 0
  var sample_at: List[Int] = []
  var next_health = time.now()
  loop {
    let now = time.now()
    if now >= deadline or sample_at.len() >= 2 { break }
    let count = evidence_samples(state / "evidence.jsonl").len()
    while seen < count {
      sample_at += [now - started]
      seen += 1
    }
    if now >= next_health {
      let response = health_get(health_port, 800ms)
      let status_code = response.get("status")?.require(Int)?
      let elapsed_ms = response.get("ms")?.require(Int)?
      assert response.get("ok")?.require(Bool)? == true and status_code == 200, f"health status {status_code}"
      assert elapsed_ms < 700, f"health took {elapsed_ms} ms"
      next_health = time.now() + 1000
    }
    time.sleep(100ms)
  }
  assert sample_at.len() >= 2, f"only {sample_at.len()} samples"
  assert sample_at[0] <= 3500, f"first sample at {sample_at[0]} ms while GitHub took 6s"
  let gap = sample_at[1] - sample_at[0]
  assert gap >= 9000 and gap <= 12500, f"sample gap {gap} ms"
  let rows = evidence_samples(state / "evidence.jsonl")
  assert rows[0].get("warming")?.require(Bool)? == true
  assert rows[1].get("warming")?.require(Bool)? == true
  assert rows[1].get("ok")?.require(Bool)? == false
}

test assigned_array_is_scheduler_failure_not_an_exit {
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  let key = make_key(dir)?
  let controller_script = dir / "controller.xsh"
  controller_script.write(CONTROLLER)
  let runtime = process.which("xsh")?
  let controller = process.spawn_duplex(process.command_argv(runtime, [runtime, controller_script, "--", "array", "0"]), lifetime: 30s)?
  defer { controller.cancel(signal: "TERM", kill_after: 1s) }
  guard let controller_line = controller.read_stdout_line(128, timeout: 10s)? else { fail "controller did not start" }
  let controller_origin = f"http://127.0.0.1:{controller_line as Str as Int}"
  let app = prepare_app(dir, "http://127.0.0.1:1")?
  let apps = dir / "apps.json"
  apps.write(f"{{\"owner\":{{\"client\":\"test\",\"installation\":5,\"key\":{json.encode(key.display())?},\"repositories\":[\"other/x\"]}}}}")
  let state = dir / "state"
  let candidate = dir / "candidate"
  candidate.mkdir()
  let command = process.command_argv(runtime, [runtime, app / "observer.xsh", "--state-dir", state, "--candidate-dir", candidate,
    "--hosts", "alpha", "--health", f"{controller_origin}/health", "--interval-s", "60",
    "--smolrunners", f"{controller_origin}/op", "--runner-apps", apps],
    env: {STATS_URL: controller_origin})
  let observer = process.spawn_duplex(command, lifetime: 20s)?
  defer { observer.cancel(signal: "TERM", kill_after: 1s) }
  let started = time.now()
  while time.now() - started < 4000 and evidence_samples(state / "evidence.jsonl").is_empty() {
    time.sleep(50ms)
  }
  assert !evidence_samples(state / "evidence.jsonl").is_empty()
  let rows = evidence_samples(state / "evidence.jsonl")
  assert rows[0].get("ok")?.require(Bool)? == false
  assert rows[0].get("reason")?.require(Str)? == "scheduler"
  assert observer.read_stderr(4096, timeout: 100ms) is Err(_)
}

test delivery_diagnostics_reach_stderr_while_observer_runs {
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  let state = dir / "state"
  state.mkdir()
  let candidate = dir / "candidate"
  candidate.mkdir()
  let pending = json.encode({at: "2024-01-01T00:00:00.123Z", condition: "smolrunners", transition: "open", delivery: "pending", id: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"})?
  (state / "alerts.jsonl").write(pending + "\n")
  let webhook = dir / "webhook"
  webhook.write("https://127.0.0.1:1/hook\n")
  let xsh = process.which("xsh")?
  let command = process.command_argv(xsh, [xsh, p"deploy/observer/observer.xsh", "--state-dir", state, "--candidate-dir", candidate,
    "--hosts", "alpha", "--health", "http://127.0.0.1:1/health", "--interval-s", "60", "--runner-webhook-file", webhook],
    env: {STATS_URL: "http://127.0.0.1:1"})
  let observer = process.spawn_duplex(command, lifetime: 20s)?
  defer { observer.cancel(signal: "TERM", kill_after: 1s) }
  var found = false
  let started = time.now()
  while time.now() - started < 6000 and !found {
    let part = observer.read_stderr(4096, timeout: 500ms)
    match part {
      Ok(bytes) => {
        let raw = bytes ?? b""
        if "runner alert delivery failed, retrying" in (raw.utf8() ?? "") { found = true }
      },
      Err(_) => (),
    }
  }
  assert found, "delivery diagnostic stayed buffered while observer was running"
}

test slow_health_client_has_total_deadline_and_does_not_block_health {
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  let key = make_key(dir)?
  let controller_script = dir / "controller.xsh"
  controller_script.write(CONTROLLER)
  let github_script = dir / "github.xsh"
  github_script.write(GITHUB)
  let runtime = process.which("xsh")?
  let controller = process.spawn_duplex(process.command_argv(runtime, [runtime, controller_script, "--", "one", "0"]), lifetime: 30s)?
  defer { controller.cancel(signal: "TERM", kill_after: 1s) }
  guard let controller_line = controller.read_stdout_line(128, timeout: 10s)? else { fail "controller did not start" }
  let controller_origin = f"http://127.0.0.1:{controller_line as Str as Int}"
  let github = process.spawn_duplex(process.command_argv(runtime, [runtime, github_script, "--", "fast", "0"]), lifetime: 30s)?
  defer { github.cancel(signal: "TERM", kill_after: 1s) }
  guard let github_line = github.read_stdout_line(128, timeout: 10s)? else { fail "github did not start" }
  let github_origin = f"http://127.0.0.1:{github_line as Str as Int}"
  let app = prepare_app(dir, github_origin)?
  let apps = dir / "apps.json"
  apps.write(f"{{\"owner\":{{\"client\":\"test\",\"installation\":5,\"key\":{json.encode(key.display())?},\"repositories\":[\"owner/a\"]}}}}")
  let health_port = free_port()?
  let state = dir / "state"
  let candidate = dir / "candidate"
  candidate.mkdir()
  let tmp = dir / "tmp"
  tmp.mkdir()
  let command = process.command_argv(runtime, [runtime, app / "observer.xsh", "--state-dir", state, "--candidate-dir", candidate,
    "--hosts", "alpha", "--health", f"{controller_origin}/health", "--interval-s", "60",
    "--smolrunners", f"{controller_origin}/op", "--runner-apps", apps, "--runner-health-port", f"{health_port}"],
    env: {STATS_URL: controller_origin, TMPDIR: tmp.display()})
  let observer = process.spawn_duplex(command, lifetime: 30s)?
  defer { observer.cancel(signal: "TERM", kill_after: 1s) }
  let _ = first_healthy(health_port, 5000)?
  let slow = net.connect("127.0.0.1", health_port, timeout: 2s)?
  let slow_start = time.monotonic()?
  var closed_after = -1
  var checked = false
  for _ in range(80) {
    let _ = slow.send(b"G", timeout: 100ms)
    match slow.recv(4096, timeout: 100ms) {
      Ok(part) => {
        if part.is_empty() {
          closed_after = (time.monotonic()? - slow_start) / 1000000
          break
        }
      },
      Err(NetError.Timeout) => (),
      Err(_) => {
        closed_after = (time.monotonic()? - slow_start) / 1000000
        break
      },
    }
    if !checked and closed_after < 0 and (time.monotonic()? - slow_start) > 800000000 {
      let healthy = health_get(health_port, 500ms)
      assert healthy.get("ok")?.require(Bool)? == true and healthy.get("status")?.require(Int)? == 200
      assert healthy.get("ms")?.require(Int)? < 400
      checked = true
    }
    time.sleep(100ms)
  }
  assert checked
  assert closed_after >= 4000 and closed_after <= 6500, f"slow health connection closed after {closed_after} ms"
  let _ = slow.close()
  assert evidence_samples(state / "evidence.jsonl").len() >= 1
}
