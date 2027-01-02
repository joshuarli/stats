##! Host check behaviour, recorded loopback fixtures and cancellation.
use check_hosts

type Case = {name: Str, expected: check_hosts.State}
type FixtureCase = {name: Str, names: Str, roster: Str, retired: Str?, max_age: Str, machine: Bool, requests: List[Str], code: Int, stdout: Str, stderr: Str}
type InvalidOption = {id: Str, local: List[Str], machine: Bool, code: Int, stdout: Str, stderr: Str}
type Fixture = {cases: List[FixtureCase], invalid_options: List[InvalidOption]}

proc requested(connection: TcpConnection) -> Result[Str, Error] {
  var request = b""
  var head = net.parse_request_head(request)?
  while head == null {
    let part = connection.recv(4096, timeout: 60s)?
    guard !part.is_empty() and request.len() + part.len() <= 16384 else { fail "expected a complete host request" }
    request = bytes.concat([request, part])
    head = net.parse_request_head(request)?
  }
  assert head != null
  Ok(head.target)
}

proc respond(connection: TcpConnection, status: Int, body: Str) {
  let response = f"HTTP/1.1 {status} Test\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
  connection.send(bytes.from_text(response), timeout: 60s)
}

proc canonical(text: Str) -> Result[Str, Error] {
  let doc = json.decode(text)?.require(Map[Any])?
  Ok(json.encode(doc.set("generatedAtMs", 0).set("origin", "ORIGIN"))?)
}

proc run_fixture_case(item: FixtureCase) -> Result[Unit, Error] {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  var args = ["check", "hosts", "--hosts", item.names, "--origin", origin]
  if item.max_age != "" { args += ["--max-age", item.max_age] }
  if item.machine { args += ["--json"] }
  let child = process.spawn_duplex(process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @args], accept: [0, 2, 3, 4, 7]), lifetime: 60s)?
  for index in range(item.requests.len()) {
    let connection = listener.accept(timeout: 60s)?
    let target = requested(connection)?
    assert target == item.requests[index], f"{item.name}: {target}"
    let body = if index == 0 { item.roster } else { item.retired ?? item.roster }
    respond(connection, 200, body)
    connection.close()
  }
  var output = b""
  while let part = child.read_stdout(65536, timeout: 60s)? { output = bytes.concat([output, part]) }
  var errors = b""
  while let part = child.read_stderr(65536, timeout: 60s)? { errors = bytes.concat([errors, part]) }
  let status = wait child?
  let raw = (output as Str).replace(origin, with: "ORIGIN")
  let stderr = (errors as Str).replace(origin, with: "ORIGIN")
  assert status.exit_code()? == item.code, f"{item.name}: exit {status.exit_code()?}"
  if item.machine {
    assert canonical(raw)? == canonical(item.stdout)?, item.name
    if item.code == 4 {
      let envelope = json.decode(raw)?.require(Map[Any])?
      assert envelope.get("error")?.require(Map[Any])?.get("code")?.require(Str)? == "contract", item.name
    }
  } else {
    assert raw == item.stdout, item.name
  }
  assert stderr == item.stderr, item.name
  assert listener.accept(timeout: 20ms) is Err(.Timeout)
  Ok(())
}

proc run_invalid_option(item: InvalidOption) -> Result[Unit, Error] {
  let origin = "http://127.0.0.1:1"
  let args = ["check", "hosts", @item.local, "--origin", origin, @if item.machine { ["--json"] } else { [] }]
  let actual = process.capture(process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @args]))?
  assert actual.status.exit_code()? == item.code, item.id
  let stdout = (actual.stdout as Str).replace(origin, with: "ORIGIN")
  let stderr = (actual.stderr as Str).replace(origin, with: "ORIGIN")
  if item.machine {
    assert canonical(stdout)? == canonical(item.stdout)?, item.id
  } else {
    assert stdout == item.stdout, item.id
  }
  assert stderr == item.stderr, item.id
  Ok(())
}

proc fixture() -> Result[Fixture, Error] {
  json.read(p"tests/fixtures/check_hosts.json")?.require(Fixture)
}

test check_host_age_and_cadence_boundaries {
  let roster = check_hosts.decode(json.decode("""{"hosts":[{"name":"fresh","revoked":false,"lastReceivedAtMs":880001},{"name":"edge","revoked":false,"lastReceivedAtMs":880000},{"name":"future","revoked":false,"lastReceivedAtMs":1000001},{"name":"disabled","revoked":true,"lastReceivedAtMs":999999},{"name":"twice","revoked":false,"lastReceivedAtMs":null},{"name":"twice","revoked":false,"lastReceivedAtMs":null},{"name":"paced","revoked":false,"lastReceivedAtMs":null,"freshness":{"state":"offline","staleAfterMs":900000},"collection":{"sampleIntervalMs":10000},"observedSampleIntervalMs":20000}]}""")?)?
  let cases: List[Case] = [{name: "fresh", expected: .Reporting}, {name: "edge", expected: .Stale}, {name: "future", expected: .Stale}, {name: "disabled", expected: .Revoked}, {name: "twice", expected: .Ambiguous}, {name: "absent", expected: .Missing}, {name: "paced", expected: .Offline}]
  for {name, expected} in cases {
    assert check_hosts.judge(name, roster, null, 1000000).state == expected
  }
  assert check_hosts.judge("paced", roster, null, 1000000).max_age == 900000
  assert check_hosts.judge("paced", roster, 30000, 1000000).state == .Stale
  assert check_hosts.warnings(["paced"], roster)?[0].message == "paced is registered to sample every 10s but samples about every 20s; make its agent configuration and its registration agree"
  assert check_hosts.duration("7d")? == 604800000
  for bad in ["0s", "01m", "8d", "1ms", "1000000s"] { assert check_hosts.duration(bad) is Err(_) }
  let boundary = check_hosts.decode(json.decode("""{"hosts":[{"name":"x","revoked":false,"lastReceivedAtMs":1e3,"freshness":{"state":"reporting","staleAfterMs":1.0},"collection":{"sampleIntervalMs":3000},"observedSampleIntervalMs":4500}]}""")?)?
  assert check_hosts.judge("x", boundary, null, 0).last == 1000
  assert check_hosts.warnings(["x"], boundary)?.is_empty()
}

test host_check_matches_recorded_responses {
  let recorded = fixture()?
  for item in recorded.cases {
    if item.name.starts_with("broken") or item.name.starts_with("reject") { continue }
    run_fixture_case(item)?
  }
}

test host_check_rejects_malformed_responses {
  let recorded = fixture()?
  for item in recorded.cases {
    if !item.name.starts_with("broken") and !item.name.starts_with("reject") { continue }
    run_fixture_case(item)?
    assert item.code == 4, item.name
  }
}

test host_check_invalid_options_fail_before_fetch {
  let recorded = fixture()?
  for item in recorded.invalid_options { run_invalid_option(item)? }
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
        let incoming = listener.accept(timeout: 60s)?
        defer incoming.close()
        assert requested(incoming)? == "/api/v1/hosts"
        let body = if status == 200 { """{"hosts":[],"retiredHosts":2}""" } else { "" }
        respond(incoming, status, body)
      }
    }
    let connection = listener.accept(timeout: 60s)?
    defer connection.close()
    let expected = if signal == "INT" { "/api/v1/hosts" } else { "/api/v1/hosts/retired?name=alpha&limit=1" }
    assert requested(connection)? == expected
    process.kill(child.pid, signal:)
    guard let result = process.wait_timeout([child], 10s)? else { fail f"still waiting after SIG{signal}" }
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
  within 30s {
    let writer = unix.open_fd(input, write: true, nonblock: true)?
    defer unix.close_fd(writer)
    let module = p"display.xsh".read_bytes()?
    assert unix.write_fd(writer, module)? == module.len()
    # XSH opens this FIFO read/write. Only a drained FIFO proves the reader started.
    wait until unix.poll_fds([{fd: writer, events: ["readable"]}], 0ms)?.is_empty() within 10s every 1ms
    process.kill(child.pid, signal: "INT")
  }
  guard let result = process.wait_timeout([child], 10s)? else { fail "command did not stop during preparation" }
  reaped = true
  let actual = if result.status.signaled() { f"signal {result.status.signal_number()?}" } else { f"exit {result.status.exit_code()?}" }
  assert result.status.exited_with(3), f"{actual}: {(work / "err").read_text()?}"
  assert (work / "out").read_text()? == "" and (work / "err").read_text()? == ""
  assert listener.accept(timeout: 20ms) is Err(.Timeout)
}
