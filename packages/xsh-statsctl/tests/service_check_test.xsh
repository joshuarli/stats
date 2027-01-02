##! Service check behaviour against recorded loopback fixtures.
type StatusEntry = {path: Str, status: Int}
type Case = {id: Str, machine: Bool, config: Str, history: Str, incident: Str, changes: Str, statuses: List[StatusEntry], requests: List[Str], code: Int, stdout: Str, stderr: Str}
type UsageCase = {id: Str, args: List[Str], requests: List[Str], code: Int, stdout: Str, stderr: Str}
type RequiredCase = {id: Str, machine: Bool, config: Str, history: Str, incident: Str, changes: Str, statuses: List[StatusEntry], failed_path: Str, requests: List[Str], code: Int, stdout: Str, stderr: Str}
type Fixture = {cases: List[Case], usage_cases: List[UsageCase], timeout_cases: List[Case], required_cases: List[RequiredCase]}

proc canonical(text: Str) -> Result[Str, Error] {
  let doc = json.decode(text)?.require(Map[Any])?
  Ok(json.encode(doc.set("generatedAtMs", 0).set("origin", "ORIGIN"))?)
}

proc read_request(connection: TcpConnection) -> Result[Str, Error] {
  var request = b""
  var head = net.parse_request_head(request)?
  while head == null {
    request = bytes.concat([request, connection.recv(4096, timeout: 60s)?])
    head = net.parse_request_head(request)?
  }
  assert head != null
  Ok(head.target)
}

proc body_for(item: Case, target: Str) -> Result[Str, Error] {
  match target {
    "/api/v1/services/worker" => Ok(item.config)
    "/api/v1/services/worker/deployments" => Ok(item.history)
    "/api/v1/services/worker/health/transitions" => Ok(item.changes)
    "/api/observe/worker/external/incident" => Ok(item.incident)
    else => { fail f"unexpected request {target}" }
  }
}

proc status_for(item: Case, target: Str) -> Int {
  for entry in item.statuses { if entry.path == target { return entry.status } }
  200
}

proc run_case(item: Case) -> Result[Unit, Error] {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let options = ["service", "check", "--service", "worker", "--origin", origin, @if item.machine { ["--json"] } else { [] }]
  let child = process.spawn_duplex(process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @options], accept: [0, 3, 4, 5, 7]), lifetime: 60s)?
  let connections = [listener.accept(timeout: 60s)? for _ in range(4)]
  var targets: List[Str] = []
  for connection in connections {
    let target = read_request(connection)?
    targets += [target]
    let body = body_for(item, target)?
    let code = status_for(item, target)
    let response = f"HTTP/1.1 {code} fixture\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
    connection.send(bytes.from_text(response), timeout: 60s)
    connection.close()
  }
  var output = b""
  while let part = child.read_stdout(65536, timeout: 60s)? { output = bytes.concat([output, part]) }
  var errors = b""
  while let part = child.read_stderr(65536, timeout: 60s)? { errors = bytes.concat([errors, part]) }
  let status = wait child?
  let text = (output as Str).replace(origin, with: "ORIGIN")
  let stderr = (errors as Str).replace(origin, with: "ORIGIN")
  assert (targets |> sort()) == item.requests, item.id
  assert status.exit_code()? == item.code, f"{item.id}: exit {status.exit_code()?}"
  if item.machine {
    assert canonical(text)? == canonical(item.stdout)?, item.id
  } else {
    assert text == item.stdout, item.id
  }
  assert stderr == item.stderr, item.id
  Ok(())
}

proc run_usage(item: UsageCase) -> Result[Unit, Error] {
  let result = process.capture(process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @item.args]))?
  assert result.status.exit_code()? == item.code, item.id
  let stdout = (result.stdout as Str).replace("http://127.0.0.1:1", with: "ORIGIN")
  let stderr = (result.stderr as Str).replace("http://127.0.0.1:1", with: "ORIGIN")
  if "--help" in item.args {
    assert stdout == item.stdout, item.id
  } else {
    assert canonical(stdout)? == canonical(item.stdout)?, item.id
  }
  assert stderr == item.stderr, item.id
  Ok(())
}

proc fixture() -> Result[Fixture, Error] {
  json.read(p"tests/fixtures/service_check.json")?.require(Fixture)
}

test service_check_fixture_cases {
  let recorded = fixture()?
  for item in recorded.cases { run_case(item)? }
}

test service_check_usage_and_help {
  let recorded = fixture()?
  for item in recorded.usage_cases { run_usage(item)? }
  let duplicate = ["service", "check", "--service", "worker", "--service", "BAD", "--origin", "http://127.0.0.1:1", "--json"]
  let actual = process.capture(process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @duplicate]))?
  assert actual.status.exit_code()? == 2
}

test stalled_parallel_reads_share_the_15_second_bound {
  let recorded = fixture()?
  for item in recorded.timeout_cases {
    let listener = net.listen("127.0.0.1", 0)?
    let origin = f"http://127.0.0.1:{listener.port}"
    let args = ["service", "check", "--service", "worker", "--origin", origin, "--json"]
    let start = time.now()
    let child = process.spawn_duplex(process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @args], accept: [0, 3, 4, 5, 7]), lifetime: 60s)?
    let connections = [listener.accept(timeout: 60s)? for _ in range(4)]
    var targets: List[Str] = []
    for connection in connections { targets += [read_request(connection)?] }
    var output = b""
    while let part = child.read_stdout(65536, timeout: 30s)? { output = bytes.concat([output, part]) }
    var errors = b""
    while let part = child.read_stderr(65536, timeout: 60s)? { errors = bytes.concat([errors, part]) }
    let status = wait child?
    let elapsed = time.now() - start
    for connection in connections { connection.close() }
    assert status.exit_code()? == item.code
    assert elapsed >= 14000 and elapsed < 28000
    assert (targets |> sort()) == item.requests
    let text = (output as Str).replace(origin, with: "ORIGIN")
    let stderr = (errors as Str).replace(origin, with: "ORIGIN")
    assert canonical(text)? == canonical(item.stdout)?
    assert stderr == item.stderr
  }
}

test required_failure_is_reported_before_other_reads_complete {
  let recorded = fixture()?
  for item in recorded.required_cases {
    let listener = net.listen("127.0.0.1", 0)?
    let origin = f"http://127.0.0.1:{listener.port}"
    let options = ["service", "check", "--service", "worker", "--origin", origin, "--json"]
    let child = process.spawn_duplex(process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @options], accept: [0, 3, 4, 5, 7]), lifetime: 60s)?
    let connections = [listener.accept(timeout: 60s)? for _ in range(4)]
    var targets: List[Str] = []
    var pending: List[TcpConnection] = []
    for connection in connections {
      let target = read_request(connection)?
      targets += [target]
      if target == item.failed_path {
        connection.send(b"HTTP/1.1 401 fixture\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", timeout: 60s)
        connection.close()
      } else {
        pending += [connection]
      }
    }
    let output = child.read_stdout_line(65536, timeout: 10s)?
    assert output != null
    let line = output as Str
    assert canonical(line.trim())? == canonical(item.stdout.trim())?
    for connection in pending { connection.close() }
    while let _ = child.read_stdout(65536, timeout: 60s)? {}
    var errors = b""
    while let part = child.read_stderr(65536, timeout: 60s)? { errors = bytes.concat([errors, part]) }
    let status = wait child?
    assert (targets |> sort()) == item.requests
    assert status.exit_code()? == item.code
    assert (errors as Str).replace(origin, with: "ORIGIN") == item.stderr
    listener.close()
  }
}
