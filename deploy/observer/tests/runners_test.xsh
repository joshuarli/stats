use outbox_state as outbox
use runners

proc read_queue(state: runners.ActionsState, repo: Str, path: Str, timeout: Duration) [net, process, time, error] -> Result[runners.ActionRead, Error] {
  let _ = timeout
  if repo != "owner/pilot" { fail "unavailable" }
  if path.starts_with("runs/8/jobs") {
    let body = r"""{"total_count":3,"jobs":[{"id":21,"status":"queued","labels":["mac"],"created_at":"2026-12-18T12:00:00Z"},{"id":22,"status":"queued","labels":["linux"],"created_at":"2026-12-18T12:00:00Z"},{"id":23,"status":"in_progress","labels":["mac"],"created_at":"2026-12-18T12:00:00Z"}]}"""
    return Ok(runners.ActionRead(state: state, value: json.decode(body)?))
  }
  if "status=in_progress" in path {
    let body = r"""{"total_count":3,"workflow_runs":[{"id":8,"path":"build.yml","event":"push","head_branch":"main"},{"id":9,"path":"build.yml","event":"push","head_branch":"fork"},{"id":10,"path":"build.yml","event":"pull_request","head_branch":"main"}]}"""
    return Ok(runners.ActionRead(state: state, value: json.decode(body)?))
  }
  Ok(runners.ActionRead(state: state, value: json.decode(r"""{"total_count":0,"workflow_runs":[]}""")?))
}

const PILOT_LANE = r"""{"name":"pilot","trusted_repositories":["owner/pilot"],"trusted_workflows":["build.yml"],"trusted_refs":["refs/heads/main"],"trusted_events":["push"]}"""
const OTHER_LANE = r"""{"name":"other","trusted_repositories":["owner/other"],"trusted_workflows":["build.yml"],"trusted_refs":["refs/heads/main"],"trusted_events":["push"]}"""

pure map_of(text: Str) -> Result[Map[Any], Error] {
  json.decode(text)?.require(Map[Any])
}

pure sample_of(result_map: Map[Any]) -> Map[Any] {
  let sample: Map[Any] = {at: 0, result: result_map}
  sample
}

proc policy_with(lanes: List[Map[Any]], labels: List[Str] = ["mac"]) -> Result[Map[Any], Error] {
  let encoded = json.encode({labels: labels, lanes: lanes})?
  Ok(json.decode(encoded)?.require(Map[Any])?)
}

test webhook_validation_and_transition_flags [fs, process, env, time, error] {
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  let file = dir / "url"
  file.write("http://example.invalid/private")
  assert runners.webhook_url(file) is Err(_)
  file.write("https://example.invalid/private?x=1\n")
  assert runners.webhook_url(file)? == "https://example.invalid/private?x=1"
  let state = dir / "state"
  state.mkdir()
  runners.transition(state, "health", true, "https://example.invalid/private", 1704067200123)?
  let encoded = json.encode(outbox.reconstruct(state)?.pending)?
  assert encoded == "[]"
  runners.transition(state, "smolrunners", true, "https://example.invalid/private", 1704067200123)?
  assert outbox.reconstruct(state)?.pending.len() == 1
}

const FLUSH_SERVER = r"""
let log_path = fp"{args[0]}"
let listener = net.listen("127.0.0.1", 0)?
print $listener.port
io.flush_stdout()?
var entries: List[Map[Any]] = []
for index in range(3) {
  let connection = listener.accept(timeout: 10s)?
  var buffer = b""
  var parsed = net.parse_request_head(buffer)?
  while parsed == null {
    let part = connection.recv(4096, timeout: 5s)?
    if part.is_empty() { break }
    buffer = bytes.concat([buffer, part])
    parsed = net.parse_request_head(buffer)?
  }
  guard let head = parsed else { let _ = connection.close(); continue }
  var length = 0
  var idem = ""
  var media = ""
  for header in head.headers {
    if header.name.lower() == "content-length" { length = header.value.parse_int()? }
    if header.name.lower() == "idempotency-key" { idem = header.value }
    if header.name.lower() == "content-type" { media = header.value }
  }
  var body = buffer[head.consumed..]
  while body.len() < length {
    let part = connection.recv(4096, timeout: 5s)?
    if part.is_empty() { break }
    body = bytes.concat([body, part])
  }
  let record = json.decode(body.utf8() ?? "")?.require(Map[Any])?
  entries += [{method: head.method, target: head.target, key: idem, media: media, body: record}]
  log_path.write(json.encode(entries)?)
  let status = if index == 0 { 503 } else { 204 }
  let response = if status == 204 { "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" } else { "HTTP/1.1 503 Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" }
  let _ = connection.send(bytes.from_text(response), timeout: 5s)
  let _ = connection.close()
}
"""

test webhook_flush_retries_in_order_with_receipts [fs, process, env, time, net, error] { |ctx|
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  let log = dir / "webhook-log.json"
  let server_script = dir / "server.xsh"
  server_script.write(FLUSH_SERVER)
  let runtime = process.which("xsh")?
  let server = process.spawn_duplex(process.command_argv(runtime, [runtime, server_script, log]), lifetime: 20s)?
  defer { server.cancel(signal: "TERM", kill_after: 1s) }
  guard let port_line = server.read_stdout_line(128, timeout: 5s)? else { fail "server did not start" }
  let url = f"http://127.0.0.1:{port_line as Str as Int}/hook"
  let state = dir / "state"
  state.mkdir()
  runners.transition(state, "health", true, url, 1704067200123)?
  runners.transition(state, "smolrunners", true, url, 1704067200123)?
  runners.transition(state, "smolrunners-worker", true, url, 1704067200123)?
  let pending = outbox.reconstruct(state)?.pending
  assert pending.len() == 2
  let first_id = pending[0].id
  let second_id = pending[1].id
  assert !runners.flush(state, url)?
  assert outbox.reconstruct(state)?.pending.len() == 2
  assert runners.flush(state, url)?
  assert outbox.reconstruct(state)?.pending.is_empty()
  let receipts = (state / "runner-delivered.jsonl").read_lines()?
  assert receipts.len() == 2
  let _ = wait server?
  let entries = json.decode(log.read_text()?)?.require(List[Map[Any]])?
  assert entries.len() == 3
  for entry in entries {
    assert entry.get("method")?.require(Str)? == "POST"
    assert entry.get("target")?.require(Str)? == "/hook"
    assert entry.get("media")?.require(Str)? == "application/json"
  }
  let first_body = entries[0].get("body")?.require(Map[Any])?
  let retry_body = entries[1].get("body")?.require(Map[Any])?
  let second_body = entries[2].get("body")?.require(Map[Any])?
  assert entries[0].get("key")?.require(Str)? == first_id
  assert entries[1].get("key")?.require(Str)? == first_id
  assert entries[2].get("key")?.require(Str)? == second_id
  assert first_body == retry_body
  assert first_body.get("id")?.require(Str)? == first_id
  assert first_body.get("condition")?.require(Str)? == "smolrunners"
  assert first_body.get("transition")?.require(Str)? == "open"
  let at_text = first_body.get("at")?.require(Str)?
  assert first_body.get("text")?.require(Str)? == f"smolrunners open at {at_text}"
  assert second_body.get("id")?.require(Str)? == second_id
  assert second_body.get("condition")?.require(Str)? == "smolrunners-worker"
  assert !("private-token" in log.read_text()?)
}

proc missing_page(state: runners.ActionsState, repo: Str, path: Str, timeout: Duration) [net, process, time, error] -> Result[runners.ActionRead, Error] {
  let _ = repo
  let _ = path
  let _ = timeout
  Ok(runners.ActionRead(state: state, value: json.decode(r"""{"total_count":101,"workflow_runs":[]}""")?))
}

proc failing_read(state: runners.ActionsState, repo: Str, path: Str, timeout: Duration) [net, process, time, error] -> Result[runners.ActionRead, Error] {
  let _ = state
  let _ = repo
  let _ = path
  let _ = timeout
  fail "unavailable"
}

proc job_row(id: Int) -> Map[Any] {
  let row: Map[Any] = {id: id, created: "2020-01-01T00:00:00Z"}
  row
}

pure scan_state(key: Str, name: Str, next_ms: Int, has_result: Bool, jobs: List[Map[Any]]?, expires_ms: Int?) -> runners.ScanStatus {
  runners.ScanStatus(key:, lane_name: name, next_ms:, has_result:, jobs:, expires_ms:)
}

test queued_jobs_rejects_incomplete_pages [fs, process, time, net, error] {
  let lane = map_of(r"""{"name":"pilot","trusted_repositories":["owner/pilot"],"trusted_workflows":["build.yml"],"trusted_refs":["refs/heads/main"],"trusted_events":["push"]}""")?
  let initial = runners.actions_new({}, base: "http://stub.invalid")
  let incomplete = runners.queued_jobs(lane, ["mac"], initial, missing_page)?
  assert incomplete.jobs == null
  let failed = runners.queued_jobs(lane, ["mac"], initial, failing_read)?
  assert failed.jobs == null
  let accepted = runners.queued_jobs(lane, ["mac"], initial, read_queue)?
  let accepted_jobs = accepted.jobs ?? []
  assert accepted_jobs.len() == 1 and accepted_jobs[0].get("id")?.require(Int)? == 21
}

test queue_snapshot_warms_tracks_stalls_and_unknown_lanes [fs, process, time, net, error] {
  let pilot = map_of(PILOT_LANE)?
  let other = map_of(OTHER_LANE)?
  let lanes = runners.policy_lanes(policy_with([pilot, other])?)?
  let free = map_of(r"""{"active":0,"capacity":1,"verified":true,"disconnected":[],"assigned":{"pilot":0,"other":0}}""")?
  let busy = map_of(r"""{"active":1,"capacity":1,"verified":true,"disconnected":[],"assigned":{"pilot":0,"other":0}}""")?
  let warming_states = [scan_state(lane.key, lane.name, 40000, false, null, null) for lane in lanes]
  let warming = runners.queue_snapshot(true, free, 0, lanes, warming_states, {})?
  assert warming.sample.get("queued")? == null
  assert warming.sample.get("warming")?.require(Bool)? == true
  let pilot_state = scan_state(lanes[0].key, lanes[0].name, 40000, true, [job_row(21)], 55000)
  let unknown_state = scan_state(lanes[1].key, lanes[1].name, 40000, true, null, null)
  let unknown = runners.queue_snapshot(true, free, 1, lanes, [pilot_state, unknown_state], {})?
  assert unknown.sample.get("queued")? == null
  let counts = unknown.sample.get("queued_by_lane")?.require(Map[Int?])?
  assert counts.get("pilot")? == 1 and counts.get("other")? == null
  assert (unknown.waiting.get("21") ?? -1) == 1
  let known_empty = scan_state(lanes[1].key, lanes[1].name, 40000, true, [], 55000)
  let before_expiry = runners.queue_snapshot(true, free, 54999, lanes, [pilot_state, known_empty], {"21": 1})?
  assert before_expiry.sample.get("queued")?.require(Int)? == 1
  let expired = runners.queue_snapshot(true, free, 55000, lanes, [pilot_state, known_empty], {"21": 1})?
  assert expired.sample.get("queued")? == null
  assert expired.sample.get("warming")?.require(Bool)? == false
  let fresh_pilot = scan_state(lanes[0].key, lanes[0].name, 40000, true, [job_row(21)], 100000)
  let fresh_other = scan_state(lanes[1].key, lanes[1].name, 40000, true, [], 100000)
  let full = runners.queue_snapshot(true, busy, 61000, lanes, [fresh_pilot, fresh_other], {"21": 1})?
  let full_oldest = full.sample.get("oldest")?.require(Map[Any])?
  assert full_oldest.get("reason")?.require(Str)? == "capacity occupied"
  assert full.sample.get("stalled")?.require(List[Any])?.is_empty()
  assert full.waiting.len() == 0
  let before_stall = runners.queue_snapshot(true, free, 60000, lanes, [fresh_pilot, fresh_other], {"21": 1})?
  assert before_stall.sample.get("stalled")?.require(List[Any])?.is_empty()
  let stalled = runners.queue_snapshot(true, free, 60001, lanes, [fresh_pilot, fresh_other], {"21": 1})?
  assert stalled.sample.get("queued")?.require(Int)? == 1
  let stalled_rows = stalled.sample.get("stalled")?.require(List[Map[Any]])?
  assert stalled_rows.len() == 1 and stalled_rows[0].get("reason")?.require(Str)? == "demand unseen"
  assert (stalled.waiting.get("21") ?? -1) == 1
  let admission_status = map_of(r"""{"active":0,"capacity":1,"verified":true,"disconnected":[],"assigned":{"pilot":1,"other":0}}""")?
  let admission = runners.queue_snapshot(true, admission_status, 10, lanes, [fresh_pilot, fresh_other], {})?
  let admission_oldest = admission.sample.get("oldest")?.require(Map[Any])?
  assert admission_oldest.get("reason")?.require(Str)? == "admission pending"
  assert admission.sample.get("stalled")?.require(List[Any])?.is_empty()
  assert (admission.waiting.get("21") ?? -1) == 10
  let failed_states = [scan_state(lanes[0].key, lanes[0].name, 40000, true, null, null), scan_state(lanes[1].key, lanes[1].name, 40000, false, null, null)]
  let failed = runners.queue_snapshot(true, free, 1, lanes, failed_states, {})?
  assert failed.sample.get("warming")?.require(Bool)? == false
  assert failed.sample.get("queued")? == null
}

test queue_snapshot_retired_lanes_and_expiry [fs, process, time, net, error] {
  let pilot = map_of(PILOT_LANE)?
  let policy = policy_with([pilot])?
  let changed = policy_with([pilot], ["other"])?
  let specs = runners.policy_lanes(policy)?
  let changed_specs = runners.policy_lanes(changed)?
  assert specs.len() == 1 and changed_specs.len() == 1
  assert specs[0].key != changed_specs[0].key
  let free = map_of(r"""{"active":0,"capacity":1,"verified":true,"disconnected":[],"assigned":{"pilot":0}}""")?
  let changed_state = scan_state(changed_specs[0].key, changed_specs[0].name, 40001, true, [], 55001)
  let changed_snapshot = runners.queue_snapshot(true, free, 2, changed_specs, [changed_state], {})?
  assert changed_snapshot.sample.get("queued")?.require(Int)? == 0
  assert changed_snapshot.lane_order == ["pilot"]
  let old_state = scan_state(specs[0].key, specs[0].name, 40003, true, [job_row(21)], 55003)
  let without_policy = runners.queue_snapshot(false, free, 4, specs, [old_state], {})?
  assert without_policy.sample.get("queued")?.require(Int)? == 1
  let expired = runners.queue_snapshot(false, free, 61000, specs, [old_state], {})?
  assert expired.sample.get("queued")? == null
  let refreshed = scan_state(specs[0].key, specs[0].name, 101000, true, [job_row(21)], 116000)
  let at_90000 = runners.queue_snapshot(false, free, 90000, specs, [refreshed], {})?
  assert at_90000.sample.get("queued")?.require(Int)? == 1
  let at_116000 = runners.queue_snapshot(false, free, 116000, specs, [refreshed], {})?
  assert at_116000.sample.get("queued")? == null
  let refreshed_again = scan_state(specs[0].key, specs[0].name, 156000, true, [job_row(21)], 171000)
  let at_116001 = runners.queue_snapshot(false, free, 116001, specs, [refreshed_again], {})?
  assert at_116001.sample.get("queued")?.require(Int)? == 1
}

test queue_snapshot_warmup_and_failed_observations [fs, process, time, net, error] {
  let pilot = map_of(PILOT_LANE)?
  let lanes = runners.policy_lanes(policy_with([pilot])?)?
  let free = map_of(r"""{"active":0,"capacity":1,"verified":true,"disconnected":[],"assigned":{"pilot":0}}""")?
  let initial_state = scan_state(lanes[0].key, lanes[0].name, 40000, false, null, null)
  let warm = runners.queue_snapshot(true, free, 0, lanes, [initial_state], {})?
  assert warm.sample.get("warming")?.require(Bool)? == true
  let unknown = runners.queue_snapshot(true, free, 1, lanes, [initial_state], {})?
  assert unknown.sample.get("warming")?.require(Bool)? == true
  let failed_state = scan_state(lanes[0].key, lanes[0].name, 40000, true, null, null)
  let failed = runners.queue_snapshot(true, free, 1, lanes, [failed_state], {})?
  assert failed.sample.get("warming")?.require(Bool)? == false
  let completed_state = scan_state(lanes[0].key, lanes[0].name, 40000, true, [], 95000)
  let done = runners.queue_snapshot(true, free, 55000, lanes, [completed_state], {})?
  assert done.sample.get("warming")?.require(Bool)? == false
}

test health_response_redacts_and_degrades [fs, process, time, error] {
  let base = map_of(r"""{"ok":true,"reason":"","pending":0,"verified":true,"disconnected":[],"queued":0,"queued_by_lane":{},"stalled":[],"secret":"private-token","oldest":{"id":12345}}""")?
  let ok_sample: Map[Any] = {at: 0, result: base}
  let reply = runners.health_response(0, ok_sample, ["pilot"])?
  assert reply.status == 200
  assert reply.body.status == "ok"
  let stale = runners.health_response(30001, ok_sample, ["pilot"])?
  assert stale.status == 503
  assert stale.body.status == "down"
  let prefix = map_of(r"""{"ok":false,"reason":"lanes","pending":2,"verified":false,"disconnected":["pilot"],"queued":null,"queued_by_lane":{"pilot":null},"stalled":[{"lane":"pilot","reason":"demand unseen"}],"secret":"private-token","oldest":{"id":12345}}""")?
  let degraded = runners.health_response(0, sample_of(prefix), ["pilot"])?
  assert degraded.status == 200 and degraded.body.status == "degraded"
  assert "private-token" not in json.encode(degraded.body)?
  assert "12345" not in json.encode(degraded.body)?
  let checks = degraded.body.checks
  assert checks.get("lanes")?.status == "degraded"
  assert checks.get("registrations")?.detail == "2 unconfirmed removals"
  assert checks.get("vm")?.detail == "unverified"
  assert checks.get("pilot")?.detail == "demand unseen"
  assert checks.get("github")?.detail == "demand unknown for pilot"
}

const ACTIONS_CHILD = r"""
use runners
cli main(config: Path, base: Str) {
  let settings = json.decode(config.read_text()?)?.require(Map[Any])?
  var state = runners.actions_new(settings, base)
  var first = "ok"
  match runners.actions_read(state, "owner/project", "runs", 5s) {
    Ok(value) => { state = value.state; first = "ok" }
    Err(problem) => { first = problem.message }
  }
  let second = runners.actions_read(state, "owner/project", "runs", 5s)?
  print (json.encode({first: first, value: second.value, state: second.state.tokens.len()})?)
}
"""

type CapturedRequest = {method: Str, target: Str, headers: Map[Str], body: Str}

proc read_request(connection: TcpConnection) -> Result[CapturedRequest, Error] {
  var buffer = b""
  var parsed = net.parse_request_head(buffer)?
  while parsed == null {
    let part = connection.recv(4096, timeout: 5s)?
    if part.is_empty() { fail "incomplete request" }
    buffer = bytes.concat([buffer, part])
    parsed = net.parse_request_head(buffer)?
  }
  guard let head = parsed else { fail "missing head" }
  var length = 0
  var headers: Map[Str] = {}
  for header in head.headers {
    headers = headers.set(header.name.lower(), header.value)
    if header.name.lower() == "content-length" { length = header.value.parse_int()? }
  }
  var body = buffer[head.consumed..]
  while body.len() < length {
    let part = connection.recv(4096, timeout: 5s)?
    if part.is_empty() { break }
    body = bytes.concat([body, part])
  }
  Ok({method: head.method, target: head.target, headers: headers, body: body.utf8() ?? ""})
}

proc respond_json(connection: TcpConnection, status: Int, body: Str) {
  let head = f"HTTP/1.1 {status} OK\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n"
  connection.send(bytes.concat([bytes.from_text(head), bytes.from_text(body)]), timeout: 5s)?
  connection.close()
}

test actions_reader_rejects_malformed_grant_and_renews [fs, process, net, time, error] {
  let openssl = process.which("openssl")?
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  let key = dir / "app.pem"
  let generated = process.capture(process.command_argv("openssl", ["openssl", "genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", key.display()]))?
  assert generated.status.ok
  let settings = dir / "apps.json"
  settings.write(f"{{\"owner\":{{\"client\":\"test\",\"installation\":1,\"key\":{json.encode(key.display())?},\"repositories\":[\"owner/project\"]}}}}")
  let child_script = dir / "child.xsh"
  child_script.write(ACTIONS_CHILD)
  let listener = net.listen("127.0.0.1", 0)?
  let base = f"http://127.0.0.1:{listener.port}"
  let runtime = process.which("xsh")?
  let command = process.command_argv(runtime, [runtime, child_script, "--", settings, base], env: {XSH_MODULE_PATH: "deploy/observer"})
  let child = process.spawn_duplex(command, lifetime: 15s)?
  let first = listener.accept(timeout: 5s)?
  let first_request = read_request(first)?
  assert first_request.method == "POST" and first_request.target == "/app/installations/1/access_tokens"
  respond_json(first, 200, r"""{"token":42,"permissions":{"actions":"read"},"expires_at":"2099-01-01T00:00:00.000Z"}""")
  let second = listener.accept(timeout: 5s)?
  let second_request = read_request(second)?
  assert second_request.method == "POST" and second_request.target == "/app/installations/1/access_tokens"
  respond_json(second, 200, r"""{"token":"test","permissions":{"actions":"read"},"expires_at":"2099-01-01T00:00:00.000Z"}""")
  let third = listener.accept(timeout: 5s)?
  let third_request = read_request(third)?
  assert third_request.method == "GET" and third_request.target == "/repos/owner/project/actions/runs"
  assert (third_request.headers.get("authorization") ?? "") == "Bearer test"
  assert (third_request.headers.get("user-agent") ?? "") == "stats-observer"
  respond_json(third, 200, r"""{"total_count":0}""")
  var output = b""
  while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
  let status = wait child?
  assert status.ok, output as Str
  let result = json.decode(output as Str)?.require(Map[Any])?
  assert result.get("first")?.require(Str)? == "invalid Actions grant"
  assert result.get("value")?.require(Map[Any])?.get("total_count")?.require(Int)? == 0
  assert result.get("state")?.require(Int)? == 1
  assert !("Bearer" in output as Str)
}

const FAILING_GITHUB_SERVER = r"""
let log_path = fp"{args[0]}"
let listener = net.listen("127.0.0.1", 0)?
print $listener.port
io.flush_stdout()?
loop {
  let connection = match listener.accept(timeout: 2s) { Ok(value) => value, Err(_) => { break } }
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
  let previous = if log_path.exists()? { log_path.read_text()? } else { "" }
  log_path.write(previous + parsed.method + " " + target + "\n")
  if target.starts_with("/app/installations/") {
    let body = "{\"token\":\"test\",\"permissions\":{\"actions\":\"read\"},\"expires_at\":\"2099-01-01T00:00:00.000Z\"}"
    let wire = f"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
    let _ = connection.send(bytes.from_text(wire), timeout: 2s)
  } else {
    let _ = connection.send(bytes.from_text("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"), timeout: 2s)
  }
  let _ = connection.close()
}
"""

test five_failing_scans_keep_one_github_token [fs, process, net, time, error] {
  let openssl = process.which("openssl")?
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  let key = dir / "app.pem"
  let generated = process.capture(process.command_argv(openssl, [openssl, "genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", key.display()]))?
  assert generated.status.ok
  let log = dir / "github.log"
  let script = dir / "server.xsh"
  script.write(FAILING_GITHUB_SERVER)
  let runtime = process.which("xsh")?
  let server = process.spawn_duplex(process.command_argv(runtime, [runtime, script, log]), lifetime: 30s)?
  defer { server.cancel(signal: "TERM", kill_after: 1s) }
  guard let port_line = server.read_stdout_line(128, timeout: 10s)? else { fail "github server did not start" }
  let base = f"http://127.0.0.1:{port_line as Str as Int}"
  let config: Map[Any] = {owner: {client: "test", installation: 1, key: key.display(), repositories: ["owner/project"]}}
  let lane = map_of(r"""{"name":"pilot","trusted_repositories":["owner/project"],"trusted_workflows":["build.yml"],"trusted_refs":["refs/heads/main"],"trusted_events":["push"]}""")?
  var state = runners.actions_new(config, base: base)
  var scans_ok = true
  for _ in range(5) {
    match runners.queued_jobs(lane, ["mac"], state, runners.actions_read) {
      Ok(value) => {
        state = value.state
        let jobs: List[Map[Any]]? = value.jobs
        if jobs != null { scans_ok = false }
      },
      Err(_) => { scans_ok = false },
    }
  }
  assert scans_ok, "failing scans did not return null jobs and state"
  assert state.tokens.len() == 1
  assert log.exists()?
  let requests = log.read_text()?.split("\n")
  let posts = [line for line in requests if line.starts_with("POST ")].len()
  assert posts == 1, f"minted {posts} tokens across five failing scans"
}
