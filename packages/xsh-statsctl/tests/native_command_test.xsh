use discovery
use native_series

type NativeCase = {id: Str, machine: Bool, span: Str, response_code: Int, body: Str, pad_count: Int, pad_mode: Str, requests: List[Str], code: Int, stdout: Str, stderr: Str}
type UsageCase = {id: Str, args: List[Str], requests: List[Str], code: Int, stdout: Str, stderr: Str}
type Fixture = {cases: List[NativeCase], usage_cases: List[UsageCase], retry_cases: List[NativeCase], families: List[Str]}

proc request_path(connection: TcpConnection) -> Result[Str, Error] {
  var request = b""
  var head = net.parse_request_head(request)?
  while head == null { request = bytes.concat([request, connection.recv(4096, timeout: 60s)?]); head = net.parse_request_head(request)? }
  guard head != null else { fail "missing request" }
  head.target
}

proc canonical(text: Str) -> Result[Str, Error] {
  let doc = json.decode(text)?.require(Map[Any])?
  Ok(json.encode(doc.set("generatedAtMs", 0).set("origin", "ORIGIN"))?)
}

proc duration_of(span: Str) -> Int {
  match span { "1h" => 3600000, "6h" => 21600000, "24h" => 86400000, "7d" => 604800000, else => 2592000000 }
}

proc run_case(item: NativeCase) -> Result[Unit, Error] {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  var options = ["native", "series", "--family", "rss_bytes", "--window", item.span, "--origin", origin]
  if item.machine { options += ["--json"] }
  let before = time.now()
  let child = process.spawn_duplex(process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @options], accept: [0, 3, 4]), lifetime: 60s)?
  let body = if item.pad_count > 0 {
    if item.pad_mode == "json" { f"""{{"family":"rss_bytes","fromMs":0,"toMs":1,"identities":[],"points":[],"padding":"{"x".repeat(item.pad_count)?}"}}""" } else { "x".repeat(item.pad_count)? }
  } else { item.body }
  var actual_path = ""
  for _ in range(item.requests.len()) {
    let connection = listener.accept(timeout: 60s)?
    let target = request_path(connection)?
    actual_path = target
    let parts = target.split("&")
    assert parts.len() == 3 and parts[0] == "/api/observe/stats-infra/metrics/native?family=rss_bytes"
    assert parts[1].starts_with("from=") and parts[2].starts_with("to=")
    let from = parts[1][5..] as Int
    let to = parts[2][3..] as Int
    assert to - from == duration_of(item.span) and to >= before and to <= time.now()
    let normalized = parts[0] + "&from=FROM&to=TO"
    assert normalized == item.requests[0]
    let headers = f"HTTP/1.1 {item.response_code} fixture\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n"
    let response = headers + body
    let sent = connection.send(bytes.from_text(response), timeout: 60s)
    if body.byte_len() <= 8388608 { sent? } else if sent is Err(.Timeout) { fail "oversized response send timed out" }
    connection.close()
  }
  var output = b""
  while let part = child.read_stdout(65536, timeout: 60s)? { output = bytes.concat([output, part]) }
  var errors = b""
  while let part = child.read_stderr(65536, timeout: 60s)? { errors = bytes.concat([errors, part]) }
  let status = wait child?
  let text = (output as Str).replace(actual_path, with: "/native-fixture").replace(origin, with: "ORIGIN")
  let stderr = (errors as Str).replace(actual_path, with: "/native-fixture").replace(origin, with: "ORIGIN")
  assert status.exit_code()? == item.code, item.id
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
  if "--json" in item.args and stdout.trim() != "" {
    assert canonical(stdout)? == canonical(item.stdout)?, item.id
  } else {
    assert stdout == item.stdout, item.id
  }
  assert stderr == item.stderr, item.id
  Ok(())
}

test native_series_cli_matches_recorded_fixtures {
  let fixture = json.read(p"tests/fixtures/native_cli.json")?.require(Fixture)?
  for item in fixture.cases { run_case(item)? }
}

test native_series_catalog_matches_recorded_families {
  let fixture = json.read(p"tests/fixtures/native_cli.json")?.require(Fixture)?
  let families = fixture.families
  assert families.len() == 34
  assert [f"{family}" for family in native_series.families()] == families
  for name in families {
    let selected = native_series.parse_family(name)
    assert selected != null
    let route = discovery.resource(.NativeSeries(selected, .Hour, 3600000))
    assert route == f"/api/observe/stats-infra/metrics/native?family={name}&from=0&to=3600000"
  }
  assert native_series.parse_family("unknown") == null
}

test native_series_usage_and_help_match_recorded_fixtures {
  let fixture = json.read(p"tests/fixtures/native_cli.json")?.require(Fixture)?
  for item in fixture.usage_cases { run_usage(item)? }
}

test native_retries_transient_responses_with_same_window {
  let fixture = json.read(p"tests/fixtures/native_cli.json")?.require(Fixture)?
  for item in fixture.retry_cases {
    let listener = net.listen("127.0.0.1", 0)?
    let origin = f"http://127.0.0.1:{listener.port}"
    let options = ["native", "series", "--family", "rss_bytes", "--origin", origin, "--json"]
    let before = time.now()
    let child = process.spawn_duplex(process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @options], accept: [0, 3, 4]), lifetime: 60s)?
    var first = ""
    var seen: List[Str] = []
    for i in range(item.requests.len()) {
      let connection = listener.accept(timeout: 60s)?
      let full_path = request_path(connection)?
      if i == 0 { first = full_path } else { assert full_path == first }
      let parts = full_path.split("&")
      assert parts.len() == 3 and parts[0] == "/api/observe/stats-infra/metrics/native?family=rss_bytes"
      let from = parts[1][5..] as Int
      let to = parts[2][3..] as Int
      assert to - from == 3600000 and to >= before and to <= time.now()
      seen += [parts[0] + "&from=FROM&to=TO"]
      let body = if i < 2 { "{}" } else { """{"family":"rss_bytes","fromMs":0,"toMs":1,"identities":[],"points":[]}""" }
      let code = if i < 2 { 503 } else { 200 }
      let response = f"HTTP/1.1 {code} fixture\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
      connection.send(bytes.from_text(response), timeout: 60s)
      connection.close()
    }
    assert seen == item.requests
    var output = b""
    while let part = child.read_stdout(65536, timeout: 60s)? { output = bytes.concat([output, part]) }
    var errors = b""
    while let part = child.read_stderr(65536, timeout: 60s)? { errors = bytes.concat([errors, part]) }
    let status = wait child?
    let text = (output as Str).replace(first, with: "/native-fixture").replace(origin, with: "ORIGIN")
    let stderr = (errors as Str).replace(first, with: "/native-fixture").replace(origin, with: "ORIGIN")
    assert status.exit_code()? == item.code
    assert canonical(text)? == canonical(item.stdout)?
    assert stderr == item.stderr
  }
}

test native_interruption_cancels_active_read { |ctx|
  let work = test.temp_dir(ctx, name: "native-signal")?
  for signal in ["INT", "TERM"] {
    let listener = net.listen("127.0.0.1", 0)?
    let origin = f"http://127.0.0.1:{listener.port}"
    let out = work / f"{signal}.out"
    let err = work / f"{signal}.err"
    let command = process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", "native", "series", "--family", "rss_bytes", "--origin", origin, "--json"], stdout: out, stderr: err)
    let child = spawn command ?
    var reaped = false
    defer { if !reaped { child.cancel(signal: "KILL", kill_after: 0ms) } }
    let connection = listener.accept(timeout: 60s)?
    defer connection.close()
    assert request_path(connection)?.starts_with("/api/observe/stats-infra/metrics/native?family=rss_bytes&from=")
    process.kill(child.pid, signal:)
    guard let result = process.wait_timeout([child], 10s)? else { fail f"still waiting after SIG{signal}" }
    reaped = true
    let number = if signal == "INT" { 2 } else { 15 }
    assert result.status.signaled() and result.status.signal_number()? == number, err.read_text()?
    assert out.read_text()? == "" and err.read_text()? == "interrupted\n"
    assert listener.accept(timeout: 20ms) is Err(.Timeout)
  }
}
