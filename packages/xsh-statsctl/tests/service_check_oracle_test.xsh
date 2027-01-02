##! Compare service checks with the independent Node CLI on loopback fixtures.
type Case = {config: Str, history: Str, incident: Str, changes: Str, status: Int}

proc command(node: Bool, origin: Str, options: List[Str]) -> Result[Command, Error] {
  fail "fixture origin must be loopback" unless rx"\Ahttp://127\.0\.0\.1:[1-9][0-9]{0,4}\z".matches(origin)
  let origins = [options[index + 1] for index in range(options.len()) if options[index] == "--origin" and index + 1 < options.len()]
  fail "explicit fixture origin required" unless origins == [origin] and [option for option in options if option.starts_with("--origin=")].is_empty() and "--" not in options
  let scratch = f"{fs.cwd()?}/../../.work/tmp"
  let clean_env = {HOME: scratch, XDG_CONFIG_HOME: scratch, XDG_STATE_HOME: scratch, XDG_CACHE_HOME: scratch, TMPDIR: scratch, STATS_URL: origin, STATSCTL_TARGET: "orange", NO_COLOR: "1"}
  if node { return Ok(process.command_argv(process.which("node")?, ["node", "--experimental-strip-types", "../../cloudflare/src/cli/statsctl.ts", @options], env_clear: true, env: clean_env)) }
  Ok(process.command_argv(process.which("xsh")?, ["xsh", "statsctl.xsh", "--", @options], env_clear: true, env: clean_env))
}

proc compare(fixture: Case, machine: Bool, statuses: Map[Int] = {}) {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let options = ["service", "check", "--service", "worker", "--origin", origin, @if machine { ["--json"] } else { [] }]
  let commands = [command(false, origin, options)?, command(true, origin, options)?]
  var outputs = []
  var errors = []
  for plan in commands {
    let child = process.spawn_duplex(plan, lifetime: 20s)?
    # Both clients must start all four reads without waiting for a response.
    let connections = [listener.accept(timeout: 10s)? for _ in range(4)]
    for connection in connections {
      var request = b""
      var head = net.parse_request_head(request)?
      while head == null { request = bytes.concat([request, connection.recv(4096, timeout: 10s)?]); head = net.parse_request_head(request)? }
      assert head != null
      let target = head.target
      let body = match target {
        "/api/v1/services/worker" => fixture.config
        "/api/v1/services/worker/deployments" => fixture.history
        "/api/v1/services/worker/health/transitions" => fixture.changes
        "/api/observe/worker/external/incident" => fixture.incident
        else => { fail f"unexpected request {target}" }
      }
      let code = statuses.get(target) ?? 200
      let response = f"HTTP/1.1 {code} fixture\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
      connection.send(bytes.from_text(response), timeout: 10s)
      connection.close()
    }
    var output = b""
    while let part = child.read_stdout(65536, timeout: 10s)? { output = bytes.concat([output, part]) }
    let output_text = output as Str
    let normalized = if machine { json.encode(json.decode(output_text)?.require(Map[Any])?.set("generatedAtMs", 0))? } else { output_text }
    outputs += [normalized]
    var error = b""
    while let part = child.read_stderr(65536, timeout: 10s)? { error = bytes.concat([error, part]) }
    errors += [error as Str]
    let status = wait child?
    fail f"unexpected status {status.exit_code()?}; stdout {output_text}; stderr {error as Str}" if status.exit_code()? != fixture.status
  }
  if outputs[0] != outputs[1] { print f"xsh: {outputs[0]}\nnode: {outputs[1]}" }
  assert outputs[0] == outputs[1]
  assert errors[0] == errors[1]
}

test failures_and_best_effort_reads_match_node {
  let config = r"""{"name":"worker","hostIds":[],"healthUrl":"http://example.invalid","unit":null,"createdAtMs":1}"""
  let history = r"""{"projectId":"worker","worker":"worker","deployments":[],"markers":[]}"""
  let fixture = {config: config, history: history, incident: "{}", changes: "{}", status: 5}
  for machine in [false, true] {
    compare(fixture, machine)
    compare({config: config, history: history, incident: "null", changes: "null", status: 3}, machine, statuses: {"/api/v1/services/worker": 401})
    compare({config: config, history: history, incident: "null", changes: "null", status: 4}, machine, statuses: {"/api/v1/services/worker": 404})
    compare({config: config, history: history, incident: "null", changes: "null", status: 3}, machine, statuses: {"/api/v1/services/worker": 304})
    compare({config: config.replace("\"worker\"", with: "\"other\""), history: history, incident: "null", changes: "null", status: 4}, machine)
    compare({config: config, history: "{}", incident: "null", changes: "null", status: 4}, machine)
  }
}

test check_matches_node_for_pending_failure_and_finite {
  let history = r"""{"projectId":"worker","worker":"worker","deployments":[],"markers":[]}"""
  let changes = r"""{"service":"worker","retentionMs":604800000,"limit":200,"transitions":[]}"""
  let pending = r"""{"name":"worker","hostIds":[],"healthUrl":"http://example.invalid","unit":null,"createdAtMs":1}"""
  let down = r"""{"name":"worker","hostIds":[],"healthUrl":null,"unit":null,"createdAtMs":1}"""
  let finite = r"""{"name":"worker","hostIds":[],"healthUrl":null,"unit":null,"createdAtMs":1,"lifecycle":"finite","health":{"status":"unprobed"}}"""
  for machine in [false, true] {
    compare({config: pending, history: history, changes: changes, incident: "null", status: 5}, machine)
    compare({config: down, history: history, changes: changes, incident: "null", status: 7}, machine)
    compare({config: finite, history: history, changes: changes, incident: "null", status: 0}, machine)
  }
}

test recorded_marker_transitions_and_incident_match_node {
  let config = r"""{"name":"worker","hostIds":["h_0123456789abcdef0123456789abcdef"],"healthUrl":"https://example.invalid/health","unit":"worker.service","createdAtMs":1,"health":{"status":"ok","atMs":1000,"ms":5,"httpStatus":200,"reason":null,"checks":[]}}"""
  let history = r"""{"projectId":"worker","worker":"worker","deployments":[{"id":"00000000-0000-4000-8000-000000000001","atMs":1000,"source":"marker","message":"release\nmessage","versions":[{"id":"v1","percentage":100}],"deferred":false}],"markers":[{"deploymentId":"00000000-0000-4000-8000-000000000001","markerId":"m-v1","hostIds":[]}]}"""
  let tied = r"""{"projectId":"worker","worker":"worker","deployments":[{"id":"00000000-0000-4000-8000-00000000000A","atMs":1000,"source":"marker","message":null,"versions":[{"id":"upper","percentage":100}],"deferred":false},{"id":"00000000-0000-4000-8000-00000000000a","atMs":1000,"source":"marker","message":null,"versions":[{"id":"lower","percentage":100}],"deferred":false}],"markers":[{"deploymentId":"00000000-0000-4000-8000-00000000000A","markerId":"upper","hostIds":[]},{"deploymentId":"00000000-0000-4000-8000-00000000000a","markerId":"lower","hostIds":[]}]}"""
  let changes = r"""{"service":"worker","retentionMs":604800000,"limit":200,"transitions":[{"atMs":1000,"status":"ok","httpStatus":200,"reason":null},{"atMs":1,"status":"down","httpStatus":503,"reason":"offline"}]}"""
  let base = r"""{"state":"STATE","reason":"test","atMs":1000,"fromMs":0,"toMs":1000,"rule":{"lookbackMinutes":1440,"maxHistoryFrames":15000,"currentMinutes":5,"maxCurrentMinutes":30,"minEvents":20,"minFailed":10,"minBadMinutes":3,"minBaselineEvents":100,"minRise":0.1,"unprovenShare":0.5,"recoveryMinutes":15,"silentAfterMs":420000},"operations":[],"moreOperations":false,"producers":{"state":"reporting","reporting":1,"stopped":0,"silentCount":0,"expected":1,"silent":[]},"coverage":null,"gaps":["some gap"],"notDetected":"edge failures","private":"remove"}"""
  let operation = r"""{"operation":"write","state":"unproven","reason":"no baseline","source":"frames","current":{"fromMs":0,"toMs":300000,"events":10,"failed":6,"cancelled":1,"share":0.666,"cancelledShare":0.1},"baseline":null,"threshold":null,"sinceOnset":null,"cancellationRise":false,"cancellationBaseline":null,"cancellationThreshold":null}"""
  let unknown = base.replace("STATE", with: "unknown").replace("\"operations\":[]", with: "\"operations\":[" + operation + "]")
  let failing = operation.replace("\"unproven\"", with: "\"failing\"").replace("\"sinceOnset\":null", with: r""""sinceOnset":{"events":30,"failed":15,"cancelled":2,"share":0.5,"cancelledShare":0.0666,"onsetMs":1000,"durationMs":180000,"badMinutes":3}""")
  let active = base.replace("STATE", with: "incident").replace("\"operations\":[]", with: "\"operations\":[" + failing + "]")
  let cancelling = operation.replace("\"unproven\"", with: "\"cancelling\"").replace("\"cancellationBaseline\":null", with: r""""cancellationBaseline":{"fromMs":0,"toMs":1000,"events":30,"failed":1,"cancelled":2,"share":0.04,"cancelledShare":0.05,"hours":2}""").replace("\"cancellationThreshold\":null", with: "\"cancellationThreshold\":0.2")
  let coverage = r"""{"state":"insufficient","reason":"missing","fromMs":0,"toMs":1000,"expected":2,"basis":"declared","reported":1,"unframed":0,"missing":{"count":1,"unidentified":1,"producers":[]}}"""
  let cancelled = base.replace("STATE", with: "cancelling").replace("\"operations\":[]", with: "\"operations\":[" + cancelling + "]").replace("\"coverage\":null", with: "\"coverage\":" + coverage)
  for machine in [false, true] {
    compare({config: config, history: history, changes: changes, incident: base.replace("STATE", with: "ok"), status: 0}, machine)
    compare({config: config, history: tied, changes: changes, incident: base.replace("STATE", with: "ok"), status: 0}, machine)
    compare({config: config, history: history, changes: changes, incident: base.replace("STATE", with: "incident"), status: 7}, machine)
    compare({config: config, history: history, changes: changes, incident: base.replace("STATE", with: "silent"), status: 5}, machine)
    compare({config: config, history: history, changes: changes, incident: base.replace("STATE", with: "unknown"), status: 0}, machine)
    compare({config: config.replace("\"createdAtMs\":1", with: "\"lifecycle\":\"finite\",\"createdAtMs\":1"), history: history, changes: changes, incident: base.replace("STATE", with: "silent"), status: 0}, machine)
    compare({config: config, history: history, changes: changes, incident: base.replace("STATE", with: "insufficient-coverage"), status: 5}, machine)
    compare({config: config, history: history, changes: changes, incident: unknown, status: 5}, machine)
    compare({config: config, history: history, changes: changes, incident: active, status: 7}, machine)
    compare({config: config, history: history, changes: changes, incident: cancelled, status: 0}, machine)
    compare({config: config, history: history, changes: changes, incident: base.replace("STATE", with: "ok").replace("\"minEvents\":20", with: "\"minEvents\":9007199254740993"), status: 0}, machine)
  }
}

test help_and_invalid_options_match_node {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  for args in [["service", "check", "--help", "--origin", origin], ["service", "check", "--origin", origin, "--json"], ["service", "check", "--service", "BAD", "--origin", origin, "--json"]] {
    let actual = process.capture(command(false, origin, args)?)?
    let reference = process.capture(command(true, origin, args)?)?
    assert actual.status.exit_code()? == reference.status.exit_code()?
    if "--help" in args {
      let expected = (reference.stdout as Str).split("\nglobal options:\n")[0].replace("targets: orange origin and Node origin; exits 2 with unsupported_on_target on another target", with: "targets: authenticated loopback proxy")
      assert (actual.stdout as Str).split("\nglobal options:\n")[0] == expected
    } else {
      assert actual.stderr == reference.stderr
      assert json.encode(json.decode(actual.stdout as Str)?.require(Map[Any])?.set("generatedAtMs", 0))? == json.encode(json.decode(reference.stdout as Str)?.require(Map[Any])?.set("generatedAtMs", 0))?
    }
  }
  let duplicate = ["service", "check", "--service", "worker", "--service", "BAD", "--origin", origin, "--json"]
  let actual = process.capture(command(false, origin, duplicate)?)?
  assert actual.status.exit_code()? == 2
}

test stalled_parallel_reads_share_the_15_second_bound {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let args = ["service", "check", "--service", "worker", "--origin", origin, "--json"]
  for node in [false, true] {
    let start = time.now()
    let child = process.spawn_duplex(command(node, origin, args)?, lifetime: 22s)?
    let connections = [listener.accept(timeout: 5s)? for _ in range(4)]
    var output = b""
    while let part = child.read_stdout(65536, timeout: 20s)? { output = bytes.concat([output, part]) }
    var errors = b""
    while let part = child.read_stderr(65536, timeout: 5s)? { errors = bytes.concat([errors, part]) }
    let status = wait child?
    let elapsed = time.now() - start
    for connection in connections { connection.close() }
    assert status.exit_code()? == 4
    assert elapsed >= 14000 and elapsed < 20000
    let envelope = json.decode(output as Str)?.require(Map[Any])?
    assert envelope.get("error")?.require(Map[Any])?.get("code")? == "timeout"
    assert "request exceeded 15000 ms" in errors as Str
  }
}

test required_failure_is_reported_before_other_reads_complete {
  for failed_path in ["/api/v1/services/worker", "/api/v1/services/worker/deployments"] {
    for node in [false, true] {
      let listener = net.listen("127.0.0.1", 0)?
      let origin = f"http://127.0.0.1:{listener.port}"
      let options = ["service", "check", "--service", "worker", "--origin", origin, "--json"]
      let child = process.spawn_duplex(command(node, origin, options)?, lifetime: 20s)?
      let connections = [listener.accept(timeout: 5s)? for _ in range(4)]
      let pending = collect { for connection in connections {
        var request = b""
        var head = net.parse_request_head(request)?
        while head == null { request = bytes.concat([request, connection.recv(4096, timeout: 5s)?]); head = net.parse_request_head(request)? }
        assert head != null
        if head.target == failed_path { connection.send(b"HTTP/1.1 401 fixture\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", timeout: 5s) } else { yield connection }
      } }
      let output = child.read_stdout(65536, timeout: 3s)?
      assert output != null
      let response = json.decode(output as Str)?.require(Map[Any])?
      assert response.get("error")?.require(Map[Any])?.get("code")? == "unauthorized"
      if node { for connection in pending { connection.send(b"HTTP/1.1 200 fixture\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}", timeout: 5s) } }
      for connection in connections { connection.close() }
      while let _ = child.read_stdout(65536, timeout: 5s)? {}
      while let _ = child.read_stderr(65536, timeout: 5s)? {}
      let status = wait child?
      assert status.exit_code()? == 3
      listener.close()
    }
  }
}
