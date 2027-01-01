type CheckCase = {name: Str, roster: Str, retired: Str, max_age: Str, expected: Str, exit: Int, warnings: Int}
type CheckResult = {envelope: Str, code: Int, stderr: Str, requests: List[Str]}

pure check_cases() -> List[CheckCase] {
  let fresh = """{"name":"fresh","revoked":false,"lastReceivedAtMs":1,"collection":{"sampleIntervalMs":1000},"freshness":{"state":"reporting","staleAfterMs":900000},"observedSampleIntervalMs":2000}"""
  let quiet = """{"name":"quiet","revoked":false,"lastReceivedAtMs":1,"collection":{"sampleIntervalMs":1000},"freshness":{"state":"reporting","staleAfterMs":900000},"observedSampleIntervalMs":1500}"""
  let duplicate = """{"name":"duplicate","revoked":false,"lastReceivedAtMs":1}"""
  let gone = """{"hosts":[{"hostId":"h_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","name":"gone","createdAtMs":1,"lastReceivedAtMs":null,"revoked":true,"online":false,"retired":{"atMs":2,"reason":"done"}}],"next":null}"""
  [
    {name: "missing", roster: "{\"hosts\":[]}", retired: "", max_age: "", expected: "missing", exit: 7, warnings: 0},
    {name: "duplicate", roster: f"{{\"hosts\":[{duplicate},{duplicate}]}}", retired: "", max_age: "", expected: "ambiguous", exit: 7, warnings: 0},
    {name: "fresh", roster: f"{{\"hosts\":[{fresh}]}}", retired: "", max_age: "", expected: "reporting", exit: 0, warnings: 1},
    {name: "fresh", roster: f"{{\"hosts\":[{fresh}]}}", retired: "", max_age: "2m", expected: "stale", exit: 7, warnings: 1},
    {name: "quiet", roster: f"{{\"hosts\":[{quiet}]}}", retired: "", max_age: "", expected: "reporting", exit: 0, warnings: 0},
    {name: "gone", roster: "{\"hosts\":[],\"retiredHosts\":1}", retired: gone, max_age: "", expected: "retired", exit: 7, warnings: 0},
    {name: "missing", roster: "{\"hosts\":[],\"retiredHosts\":1}", retired: "{\"hosts\":[],\"next\":null}", max_age: "", expected: "missing", exit: 7, warnings: 0},
  ]
}

proc requested(connection: TcpConnection) -> Result[Str, Error] {
  var request = b""
  var head = net.parse_request_head(request)?
  while head == null {
    let part = connection.recv(4096, timeout: 5s)?
    guard !part.is_empty() and request.len() + part.len() <= 16384 else { fail "expected a complete host request" }
    request = bytes.concat([request, part])
    head = net.parse_request_head(request)?
  }
  assert head != null
  Ok(head.target)
}

proc respond(connection: TcpConnection, status: Int, body: Str) {
  let response = f"HTTP/1.1 {status} Test\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
  connection.send(bytes.from_text(response), timeout: 5s)
}

proc check_host_case(item: CheckCase, incumbent: Bool) -> Result[CheckResult, Error] {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let args = ["check", "hosts", "--hosts", item.name, "--origin", origin, "--json", @if item.max_age == "" { [] } else { ["--max-age", item.max_age] }]
  let command = if incumbent {
    process.command_argv("node", ["node", "--experimental-strip-types", "../../cloudflare/src/cli/statsctl.ts", @args], accept: [0, 2, 3, 4, 7])
  } else {
    process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @args], accept: [0, 2, 3, 4, 7])
  }
  let child = process.spawn_duplex(command, lifetime: 12s)?
  let expected_requests = if item.retired == "" { 1 } else { 2 }
  let requests: List[Str] = collect {
    for i in range(expected_requests) {
      let connection = listener.accept(timeout: 5s)?
      yield requested(connection)?
      let body = if i == 0 { item.roster } else { item.retired }
      respond(connection, 200, body)
      connection.close()
    }
  }
  assert requests[0] == "/api/v1/hosts"
  if expected_requests == 2 { assert requests[1] == f"/api/v1/hosts/retired?name={item.name}&limit=1" }
  var output = b""
  while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
  var errors = b""
  while let part = child.read_stderr(65536, timeout: 5s)? { errors = bytes.concat([errors, part]) }
  let status = wait child?
  let value = json.decode(output as Str)?.require(Map[Any])?
  let normalized = value.set("generatedAtMs", 0).set("origin", "fixture")
  {envelope: json.encode(normalized)?, code: status.exit_code()?, stderr: errors as Str, requests}
}

proc assert_case(item: CheckCase, result: CheckResult) {
  let envelope = json.decode(result.envelope)?.require(Map[Any])?
  let payload = envelope.get("payload")?.require(Map[Any])?
  let hosts = payload.get("hosts")?.require(List[Map[Any]])?
  assert hosts.len() == 1 and hosts[0].get("name")?.require(Str)? == item.name
  assert hosts[0].get("state")?.require(Str)? == item.expected
  assert result.code == item.exit
  assert envelope.get("warnings")?.require(List[Any])?.len() == item.warnings
  assert payload.get("maxAgeMs")?.require(Int)? == 120000
}

test check_hosts_node_fixture_controls {
  for item in check_cases() { assert_case(item, check_host_case(item, true)?) }
}

test check_hosts_matches_node_through_loopback {
  for item in check_cases() {
    let reference = check_host_case(item, true)?
    assert_case(item, reference)
    let actual = check_host_case(item, false)?
    if actual != reference { print f"node: {reference.envelope}\nxsh: {actual.envelope}" }
    assert actual == reference
  }
}

test check_hosts_multiple_names_match_node {
  let item: CheckCase = CheckCase(
    name: "fresh,missing",
    roster: """{"hosts":[{"name":"fresh","revoked":false,"lastReceivedAtMs":1,"collection":{"sampleIntervalMs":1000},"freshness":{"state":"reporting","staleAfterMs":900000},"observedSampleIntervalMs":2000},{"name":"unselected","revoked":false,"lastReceivedAtMs":1,"collection":{"sampleIntervalMs":1000},"freshness":{"state":"reporting","staleAfterMs":900000},"observedSampleIntervalMs":2000}]}""",
    retired: "",
    max_age: "",
    expected: "",
    exit: 7,
    warnings: 1,
  )
  let reference = check_host_case(item, true)?
  let envelope = json.decode(reference.envelope)?.require(Map[Any])?
  let reports = envelope.get("payload")?.require(Map[Any])?.get("hosts")?.require(List[Map[Any]])?
  assert reports.len() == 2
  assert reports[0].get("state")?.require(Str)? == "reporting"
  assert reports[1].get("state")?.require(Str)? == "missing"
  assert reference.code == 7 and envelope.get("warnings")?.require(List[Any])?.len() == 1
  let actual = check_host_case(item, false)?
  assert actual == reference
}

pure malformed_cases() -> List[CheckCase] {
  [
    {name: "broken", roster: "{}", retired: "", max_age: "", expected: "contract", exit: 4, warnings: 0},
    {name: "broken", roster: "{\"hosts\":[{\"name\":\"broken\",\"revoked\":false,\"lastReceivedAtMs\":-1}]}", retired: "", max_age: "", expected: "contract", exit: 4, warnings: 0},
    {name: "broken", roster: "{\"hosts\":[{\"name\":\"broken\",\"revoked\":false,\"lastReceivedAtMs\":null,\"collection\":{\"sampleIntervalMs\":0},\"freshness\":{\"state\":\"reporting\",\"staleAfterMs\":10}}]}", retired: "", max_age: "", expected: "contract", exit: 4, warnings: 0},
    {name: "broken", roster: "{\"hosts\":[],\"retiredHosts\":1}", retired: "{\"hosts\":[{\"name\":\"broken\"}],\"next\":null}", max_age: "", expected: "contract", exit: 4, warnings: 0},
  ]
}

proc assert_contract_failure(result: CheckResult) {
  let envelope = json.decode(result.envelope)?.require(Map[Any])?
  assert result.code == 4
  assert envelope.get("error")?.require(Map[Any])?.get("code")?.require(Str)? == "contract"
}

test check_hosts_node_rejects_malformed_responses {
  for item in malformed_cases() { assert_contract_failure(check_host_case(item, true)?) }
}

test check_hosts_malformed_responses_match_node {
  for item in malformed_cases() {
    let reference = check_host_case(item, true)?
    assert_contract_failure(reference)
    let actual = check_host_case(item, false)?
    assert_contract_failure(actual)
    assert actual == reference
  }
}

test check_hosts_is_interrupted_during_an_active_read { |ctx|
  let work = test.temp_dir(ctx, name: "check-hosts-signal")?
  for signal in ["INT", "TERM"] {
    let listener = net.listen("127.0.0.1", 0)?
    let origin = f"http://127.0.0.1:{listener.port}"
    let out = work / f"{signal}.out"
    let err = work / f"{signal}.err"
    let command = process.command_argv(
      "xsh", ["xsh", "statsctl.xsh", "--", "check", "hosts", "--hosts", "alpha,beta", "--origin", origin, "--json"],
      stdout: out, stderr: err,
    )
    let child = spawn command ?
    var reaped = false
    defer {
      if !reaped { child.cancel(signal: "KILL", kill_after: 0ms) }
    }
    if signal == "TERM" {
      for status in [503, 200] {
        let incoming = listener.accept(timeout: 5s)?
        defer incoming.close()
        assert requested(incoming)? == "/api/v1/hosts"
        let body = if status == 200 { """{"hosts":[],"retiredHosts":2}""" } else { "" }
        respond(incoming, status, body)
      }
    }
    let connection = listener.accept(timeout: 5s)?
    defer connection.close()
    let expected = if signal == "INT" { "/api/v1/hosts" } else { "/api/v1/hosts/retired?name=alpha&limit=1" }
    assert requested(connection)? == expected
    process.kill(child.pid, signal:)
    guard let result = process.wait_timeout([child], 3s)? else { fail f"still waiting after SIG{signal}" }
    reaped = true
    let number = if signal == "INT" { 2 } else { 15 }
    assert result.status.signaled() and result.status.signal_number()? == number, err.read_text()?
    assert out.read_text()? == ""
    assert err.read_text()? == "interrupted\n"
    assert listener.accept(timeout: 20ms) is Err(.Timeout)
  }
}

test check_hosts_interrupted_before_dispatch_never_contacts_proxy { |ctx|
  let work = test.temp_dir(ctx, name: "check-hosts-before-dispatch")?
  let input = work / "display.xsh"
  fs.mkfifo(input, 0o600)
  for item in fs.children(p".")? {
    if item.path.name().ends_with(".xsh") and item.path.name() != "display.xsh" {
      item.path.copy(to: work / item.path.name())
    }
  }
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let command = process.command_argv(
    "xsh", ["xsh", work / "statsctl.xsh", "--", "check", "hosts", "--hosts", "alpha", "--origin", origin],
    stdout: work / "out", stderr: work / "err",
  )
  let child = spawn command ?
  var reaped = false
  defer {
    if !reaped { child.cancel(signal: "KILL", kill_after: 0ms) }
  }
  within 5s {
    let writer = unix.open_fd(input, write: true, nonblock: true)?
    defer unix.close_fd(writer)
    let module = p"display.xsh".read_bytes()?
    assert unix.write_fd(writer, module)? == module.len()
    # XSH opens this FIFO read/write. Only a drained FIFO proves the reader started.
    wait until unix.poll_fds([{fd: writer, events: ["readable"]}], 0ms)?.is_empty() within 3s every 1ms
    process.kill(child.pid, signal: "INT")
  }
  guard let result = process.wait_timeout([child], 3s)? else { fail "command did not stop during preparation" }
  reaped = true
  let actual = if result.status.signaled() { f"signal {result.status.signal_number()?}" } else { f"exit {result.status.exit_code()?}" }
  assert result.status.exited_with(3), f"{actual}: {(work / "err").read_text()?}"
  assert (work / "out").read_text()? == "" and (work / "err").read_text()? == ""
  assert listener.accept(timeout: 20ms) is Err(.Timeout)
}
