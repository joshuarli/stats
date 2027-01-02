# Expected envelopes were recorded once from the Node statsctl CLI under Node
# 26.13.1 at revision c7a90118 before the reference was retired. No Node runs here.
const HOST_CHILD = r"""
use stats-check as stats_check
cli main(names: Str, timeout_ms: Int) {
  let observed = stats_check.check_hosts(names, time.millis(timeout_ms))?
  var wire = observed.wire
  if "result" in wire {
    let value = wire.get("result")?.require(Map[Any])?
    wire = wire.set("result", value.set("generatedAtMs", 0).set("origin", "fixture"))
  }
  print (json.encode(wire)?)
}
"""
const SERVICE_CHILD = r"""
use stats-check as stats_check
cli main(service: Str) {
  let envelope = stats_check.service_envelope(service, 5s)? ?? {}
  print (json.encode(envelope.set("generatedAtMs", 0).set("origin", "fixture"))?)
}
"""

type Scenario = {name: Str, incident: Str}

proc request_target(connection: TcpConnection) -> Result[Str, Error] {
  var buffer = b""
  var head = net.parse_request_head(buffer)?
  while head == null {
    let part = connection.recv(4096, timeout: 5s)?
    if part.is_empty() { fail "incomplete request" }
    buffer = bytes.concat([buffer, part])
    head = net.parse_request_head(buffer)?
  }
  guard let parsed = head else { fail "missing target" }
  Ok(parsed.target)
}

proc respond(connection: TcpConnection, body: Str, status = 200) {
  let head = f"HTTP/1.1 {status} Synthetic\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n"
  connection.send(bytes.concat([bytes.from_text(head), bytes.from_text(body)]), timeout: 5s)?
  connection.close()
}

test hosts_check_in_process_matches_recorded_envelope [fs, net, process, error] {
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  root.write(p"child.xsh", HOST_CHILD)
  let fixture = json.read(p"deploy/observer/tests/fixtures/stats_check.json")?.require(Map[Any])?
  let expected = fixture.get("hosts")?.require(Map[Any])?.get("warn-retired")?.require(Map[Any])?.get("envelope")?.require(Map[Any])?
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let command = process.command_argv("xsh", ["xsh", dir / "child.xsh", "--", "alpha,gone", "5000"], env: {XSH_MODULE_PATH: "deploy/observer", STATS_URL: origin})
  let child = process.spawn_duplex(command, lifetime: 10s)?
  let roster = r"""{"hosts":[{"name":"alpha","revoked":false,"lastReceivedAtMs":1,"freshness":{"state":"reporting","staleAfterMs":120000},"collection":{"sampleIntervalMs":1000},"observedSampleIntervalMs":2000}],"retiredHosts":1}"""
  let retired = r"""{"hosts":[{"hostId":"h_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","name":"gone","createdAtMs":1,"lastReceivedAtMs":2,"revoked":true,"online":false,"retired":{"atMs":2,"reason":"done"}}],"next":null}"""
  let first = listener.accept(timeout: 5s)?
  let first_target = request_target(first)?
  assert first_target == "/api/v1/hosts"
  respond(first, roster)
  let second = listener.accept(timeout: 5s)?
  let second_target = request_target(second)?
  assert second_target == "/api/v1/hosts/retired?name=gone&limit=1"
  respond(second, retired)
  var output = b""
  while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
  let status = wait child?
  assert status.ok, output as Str
  let actual = json.decode(output as Str)?.require(Map[Any])?
  assert actual.get("ok")?.require(Bool)? == false
  assert json.encode(actual.get("result")?)? == json.encode(expected)?
}

test service_check_in_process_matches_recorded_envelopes [fs, net, process, error] {
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  root.write(p"child.xsh", SERVICE_CHILD)
  let fixture = json.read(p"deploy/observer/tests/fixtures/stats_check.json")?.require(Map[Any])?
  let services = fixture.get("services")?.require(Map[Any])?
  let config = r"""{"name":"worker","hostIds":["h_0123456789abcdef0123456789abcdef"],"healthUrl":"https://example.invalid/health","unit":"worker.service","createdAtMs":1,"health":{"status":"ok","atMs":1000,"ms":5,"httpStatus":200,"reason":null,"checks":[]}}"""
  let history = r"""{"projectId":"worker","worker":"worker","deployments":[{"id":"00000000-0000-4000-8000-000000000001","atMs":1000,"source":"marker","message":"release","versions":[{"id":"v1","percentage":100}],"deferred":false}],"markers":[{"deploymentId":"00000000-0000-4000-8000-000000000001","markerId":"m-v1","hostIds":[]}]}"""
  let changes = r"""{"service":"worker","retentionMs":604800000,"limit":200,"transitions":[{"atMs":1000,"status":"ok","httpStatus":200,"reason":null},{"atMs":1,"status":"down","httpStatus":503,"reason":"offline"}]}"""
  let scenarios: List[Scenario] = [
    {name: "ok", incident: r"""{"state":"ok","reason":"test","atMs":1000,"fromMs":0,"toMs":1000,"rule":{"lookbackMinutes":1440,"maxHistoryFrames":15000,"currentMinutes":5,"maxCurrentMinutes":30,"minEvents":20,"minFailed":10,"minBadMinutes":3,"minBaselineEvents":100,"minRise":0.1,"unprovenShare":0.5,"recoveryMinutes":15,"silentAfterMs":420000},"operations":[],"moreOperations":false,"producers":{"state":"reporting","reporting":1,"stopped":0,"silentCount":0,"expected":1,"silent":[]},"coverage":null,"gaps":["some gap"],"notDetected":"edge failures"}"""},
    {name: "silent", incident: r"""{"state":"silent","reason":"test","atMs":1000,"fromMs":0,"toMs":1000,"rule":{"lookbackMinutes":1440,"maxHistoryFrames":15000,"currentMinutes":5,"maxCurrentMinutes":30,"minEvents":20,"minFailed":10,"minBadMinutes":3,"minBaselineEvents":100,"minRise":0.1,"unprovenShare":0.5,"recoveryMinutes":15,"silentAfterMs":420000},"operations":[],"moreOperations":false,"producers":{"state":"reporting","reporting":1,"stopped":0,"silentCount":0,"expected":1,"silent":[]},"coverage":null,"gaps":["some gap"],"notDetected":"edge failures"}"""},
    {name: "unknown", incident: r"""{"state":"unknown","reason":"test","atMs":1000,"fromMs":0,"toMs":1000,"rule":{"lookbackMinutes":1440,"maxHistoryFrames":15000,"currentMinutes":5,"maxCurrentMinutes":30,"minEvents":20,"minFailed":10,"minBadMinutes":3,"minBaselineEvents":100,"minRise":0.1,"unprovenShare":0.5,"recoveryMinutes":15,"silentAfterMs":420000},"operations":[],"moreOperations":false,"producers":{"state":"reporting","reporting":1,"stopped":0,"silentCount":0,"expected":1,"silent":[]},"coverage":null,"gaps":["some gap"],"notDetected":"edge failures"}"""},
  ]
  for item in scenarios {
    let name = item.name
    let incident = item.incident
    let listener = net.listen("127.0.0.1", 0)?
    let origin = f"http://127.0.0.1:{listener.port}"
    let command = process.command_argv("xsh", ["xsh", dir / "child.xsh", "--", "worker"], env: {XSH_MODULE_PATH: "deploy/observer", STATS_URL: origin})
    let child = process.spawn_duplex(command, lifetime: 10s)?
    var connections = [listener.accept(timeout: 5s)?]
    var targets: List[Str] = []
    while connections.len() < 4 {
      connections += [listener.accept(timeout: 5s)?]
    }
    for connection in connections {
      let target = request_target(connection)?
      targets += [target]
      let body = match target {
        "/api/v1/services/worker" => config
        "/api/v1/services/worker/deployments" => history
        "/api/v1/services/worker/health/transitions" => changes
        "/api/observe/worker/external/incident" => incident
        else => { fail f"unexpected request {target}" }
      }
      respond(connection, body)
    }
    var output = b""
    while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
    let status = wait child?
    assert status.ok, output as Str
    let actual = json.decode(output as Str)?.require(Map[Any])?
    let expected = services.get(name)?.require(Map[Any])?.get("envelope")?.require(Map[Any])?
    assert actual == expected, f"service envelope {name}"
    assert targets.len() == 4
  }
}

test hosts_check_timeout_returns_no_evidence [fs, net, process, error] {
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  root.write(p"child.xsh", HOST_CHILD)
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let command = process.command_argv("xsh", ["xsh", dir / "child.xsh", "--", "alpha", "300"], env: {XSH_MODULE_PATH: "deploy/observer", STATS_URL: origin})
  let child = process.spawn_duplex(command, lifetime: 10s)?
  let connection = listener.accept(timeout: 5s)?
  let _ = request_target(connection)?
  var output = b""
  while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
  let status = wait child?
  assert status.ok, output as Str
  assert json.encode(json.decode(output as Str)?)? == "{\"ok\":false}"
  connection.close()
}

test transient_gateway_statuses_retry_for_hosts {
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  root.write(p"child.xsh", HOST_CHILD)
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let command = process.command_argv("xsh", ["xsh", dir / "child.xsh", "--", "alpha", "5000"], env: {XSH_MODULE_PATH: "deploy/observer", STATS_URL: origin})
  let child = process.spawn_duplex(command, lifetime: 15s)?
  let roster = r"""{"hosts":[{"name":"alpha","revoked":false,"lastReceivedAtMs":1,"freshness":{"state":"reporting","staleAfterMs":120000},"collection":{"sampleIntervalMs":10000}}],"retiredHosts":0}"""
  for attempt in range(3) {
    let connection = listener.accept(timeout: 5s)?
    let target = request_target(connection)?
    assert target == "/api/v1/hosts"
    if attempt < 2 { respond(connection, "{}", 502) } else { respond(connection, roster) }
  }
  var output = b""
  while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
  let status = wait child?
  assert status.ok, output as Str
  let actual = json.decode(output as Str)?.require(Map[Any])?
  assert actual.get("ok")?.require(Bool)? == true
}

test transient_gateway_statuses_retry_for_incident_read {
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  root.write(p"child.xsh", SERVICE_CHILD)
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let command = process.command_argv("xsh", ["xsh", dir / "child.xsh", "--", "worker"], env: {XSH_MODULE_PATH: "deploy/observer", STATS_URL: origin})
  let child = process.spawn_duplex(command, lifetime: 15s)?
  let config = r"""{"name":"worker","hostIds":["h_0123456789abcdef0123456789abcdef"],"healthUrl":"https://example.invalid/health","unit":"worker.service","createdAtMs":1,"health":{"status":"ok","atMs":1000,"ms":5,"httpStatus":200,"reason":null,"checks":[]}}"""
  let history = r"""{"projectId":"worker","worker":"worker","deployments":[{"id":"00000000-0000-4000-8000-000000000001","atMs":1000,"source":"marker","message":"release","versions":[{"id":"v1","percentage":100}],"deferred":false}],"markers":[{"deploymentId":"00000000-0000-4000-8000-000000000001","markerId":"m-v1","hostIds":[]}]}"""
  let changes = r"""{"service":"worker","retentionMs":604800000,"limit":200,"transitions":[]}"""
  let incident = r"""{"state":"ok","reason":"test","atMs":1000,"fromMs":0,"toMs":1000,"rule":{"lookbackMinutes":1440,"maxHistoryFrames":15000,"currentMinutes":5,"maxCurrentMinutes":30,"minEvents":20,"minFailed":10,"minBadMinutes":3,"minBaselineEvents":100,"minRise":0.1,"unprovenShare":0.5,"recoveryMinutes":15,"silentAfterMs":420000},"operations":[],"moreOperations":false,"producers":{"state":"reporting","reporting":1,"stopped":0,"silentCount":0,"expected":1,"silent":[]},"coverage":null,"gaps":[],"notDetected":"edge failures"}"""
  var incident_calls = 0
  for _ in range(6) {
    let connection = listener.accept(timeout: 10s)?
    let target = request_target(connection)?
    if target == "/api/v1/services/worker" { respond(connection, config)
    } else if target == "/api/v1/services/worker/deployments" { respond(connection, history)
    } else if target == "/api/v1/services/worker/health/transitions" { respond(connection, changes)
    } else if target == "/api/observe/worker/external/incident" {
      incident_calls += 1
      if incident_calls <= 2 { respond(connection, "{}", 503) } else { respond(connection, incident) }
    } else { fail f"unexpected request {target}" }
  }
  assert incident_calls == 3
  var output = b""
  while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
  let status = wait child?
  assert status.ok, output as Str
  let envelope = json.decode(output as Str)?.require(Map[Any])?
  assert "error" not in envelope
  assert envelope.get("payload")?.require(Map[Any])?.get("incident")?.require(Map[Any])?.get("state")?.require(Str)? == "ok"
}

test retired_unexpected_json_is_a_failure_not_an_exit {
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  root.write(p"child.xsh", HOST_CHILD)
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let command = process.command_argv("xsh", ["xsh", dir / "child.xsh", "--", "alpha", "5000"], env: {XSH_MODULE_PATH: "deploy/observer", STATS_URL: origin})
  let child = process.spawn_duplex(command, lifetime: 15s)?
  let roster = r"""{"hosts":[],"retiredHosts":1}"""
  let first = listener.accept(timeout: 5s)?
  assert request_target(first)? == "/api/v1/hosts"
  respond(first, roster)
  let second = listener.accept(timeout: 5s)?
  assert request_target(second)? == "/api/v1/hosts/retired?name=alpha&limit=1"
  respond(second, "[1]")
  var output = b""
  while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
  let status = wait child?
  assert status.ok, output as Str
  let actual = json.decode(output as Str)?.require(Map[Any])?
  assert actual.get("ok")?.require(Bool)? == false
  let error = actual.get("result")?.require(Map[Any])?.get("error")?.require(Map[Any])?
  assert error.get("code")?.require(Str)? == "contract"
  let message = error.get("message")?.require(Str)?
  assert "invalid next page" in message
}

test plain_http_is_refused_for_non_loopback_origins {
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  root.write(p"child.xsh", HOST_CHILD)
  for origin in ["http://evil.example.com", "http://127.0.0.2", "http://10.0.0.1"] {
    let command = process.command_argv("xsh", ["xsh", dir / "child.xsh", "--", "alpha", "1000"], env: {XSH_MODULE_PATH: "deploy/observer", STATS_URL: origin})
    let child = process.spawn_duplex(command, lifetime: 10s)?
    var output = b""
    while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
    let status = wait child?
    assert status.ok, output as Str
    let actual = json.decode(output as Str)?.require(Map[Any])?
    assert actual.get("ok")?.require(Bool)? == false
    let error = actual.get("result")?.require(Map[Any])?.get("error")?.require(Map[Any])?
    assert error.get("code")?.require(Str)? == "usage"
    assert error.get("message")?.require(Str)? == "origin must be https, or http on loopback or the tailnet"
  }
}

test service_unexpected_json_is_a_failure_not_an_exit {
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  root.write(p"child.xsh", SERVICE_CHILD)
  let config = r"""{"name":"worker","hostIds":["h_0123456789abcdef0123456789abcdef"],"healthUrl":"https://example.invalid/health","unit":"worker.service","createdAtMs":1,"health":{"status":"ok","atMs":1000,"ms":5,"httpStatus":200,"reason":null,"checks":[]}}"""
  let history = r"""{"projectId":"worker","worker":"worker","deployments":[{"id":"00000000-0000-4000-8000-000000000001","atMs":1000,"source":"marker","message":"release","versions":[{"id":"v1","percentage":100}],"deferred":false}],"markers":[{"deploymentId":"00000000-0000-4000-8000-000000000001","markerId":"m-v1","hostIds":[]}]}"""
  let changes = r"""{"service":"worker","retentionMs":604800000,"limit":200,"transitions":[]}"""
  let incident = r"""{"state":"ok","reason":"test","atMs":1000,"fromMs":0,"toMs":1000,"rule":{"lookbackMinutes":1440,"maxHistoryFrames":15000,"currentMinutes":5,"maxCurrentMinutes":30,"minEvents":20,"minFailed":10,"minBadMinutes":3,"minBaselineEvents":100,"minRise":0.1,"unprovenShare":0.5,"recoveryMinutes":15,"silentAfterMs":420000},"operations":[],"moreOperations":false,"producers":{"state":"reporting","reporting":1,"stopped":0,"silentCount":0,"expected":1,"silent":[]},"coverage":null,"gaps":[],"notDetected":"edge failures"}"""
  for mode in ["config-array", "incident-array"] {
    let listener = net.listen("127.0.0.1", 0)?
    let origin = f"http://127.0.0.1:{listener.port}"
    let command = process.command_argv("xsh", ["xsh", dir / "child.xsh", "--", "worker"], env: {XSH_MODULE_PATH: "deploy/observer", STATS_URL: origin})
    let child = process.spawn_duplex(command, lifetime: 15s)?
    for _ in range(4) {
      let connection = listener.accept(timeout: 5s)?
      let target = request_target(connection)?
      if target == "/api/v1/services/worker" {
        respond(connection, if mode == "config-array" { "[]" } else { config })
      } else if target == "/api/v1/services/worker/deployments" {
        respond(connection, history)
      } else if target == "/api/v1/services/worker/health/transitions" {
        respond(connection, changes)
      } else if target == "/api/observe/worker/external/incident" {
        respond(connection, if mode == "incident-array" { "[]" } else { incident })
      } else { fail f"unexpected request {target}" }
    }
    var output = b""
    while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
    let status = wait child?
    assert status.ok, output as Str
    let envelope = json.decode(output as Str)?.require(Map[Any])?
    if mode == "config-array" {
      let error = envelope.get("error")?.require(Map[Any])?
      assert error.get("code")?.require(Str)? == "contract"
    } else {
      assert "error" not in envelope
      let payload = envelope.get("payload")?.require(Map[Any])?
      assert payload.get("incident")? == null
    }
  }
}
