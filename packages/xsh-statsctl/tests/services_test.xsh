type Response = {status: Int, body: Str, spaces: Int}
type ServiceCase = {id: Str, machine: Bool, responses: List[Response], requests: List[Str], code: Int, stdout: Str, stderr: Str}
type OptionCase = {id: Str, args: List[Str], requests: List[Str], code: Int, stdout: Str, stderr: Str}
type Fixture = {cases: List[ServiceCase], option_cases: List[OptionCase]}

proc canonical(text: Str) -> Result[Str, Error] {
  let doc = json.decode(text)?.require(Map[Any])?
  Ok(json.encode(doc.set("generatedAtMs", 0).set("origin", "ORIGIN"))?)
}

proc run_case(item: ServiceCase) -> Result[Unit, Error] {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  var options = ["services", "--origin", origin]
  if item.machine { options += ["--json"] }
  let child = process.spawn_duplex(process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @options], accept: [0, 2, 3, 4, 5, 6, 7, 8]), lifetime: 60s)?
  var seen: List[Str] = []
  for reply in item.responses {
    let connection = listener.accept(timeout: 60s)?
    var request = b""
    var head = net.parse_request_head(request)?
    while head == null { request = bytes.concat([request, connection.recv(4096, timeout: 60s)?]); head = net.parse_request_head(request)? }
    assert head != null
    seen += [head.target]
    let body = if reply.spaces > 0 { " ".repeat(reply.spaces)? } else { reply.body }
    let response = f"HTTP/1.1 {reply.status} fixture\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
    let _ = connection.send(bytes.from_text(response), timeout: 60s)
    connection.close()
  }
  var output = b""
  while let part = child.read_stdout(65536, timeout: 60s)? { output = bytes.concat([output, part]) }
  var errors = b""
  while let part = child.read_stderr(65536, timeout: 60s)? { errors = bytes.concat([errors, part]) }
  let status = wait child?
  let text = (output as Str).replace(origin, with: "ORIGIN")
  let stderr = (errors as Str).replace(origin, with: "ORIGIN")
  assert seen == item.requests, item.id
  assert status.exit_code()? == item.code, item.id
  assert "private-token" not in text, item.id
  if item.machine {
    assert canonical(text)? == canonical(item.stdout)?, item.id
  } else {
    assert text == item.stdout, item.id
  }
  assert stderr == item.stderr, item.id
  Ok(())
}

proc run_option(item: OptionCase) -> Result[Unit, Error] {
  let actual = process.capture(process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @item.args]))?
  assert actual.status.exit_code()? == item.code, item.id
  assert canonical(actual.stdout as Str)? == canonical(item.stdout)?, item.id
  assert (actual.stderr as Str) == item.stderr, item.id
  Ok(())
}

test services_fixture_cases {
  let fixture = json.read(p"tests/fixtures/services.json")?.require(Fixture)?
  for item in fixture.cases { run_case(item)? }
}

test service_option_errors {
  let fixture = json.read(p"tests/fixtures/services.json")?.require(Fixture)?
  for item in fixture.option_cases { run_option(item)? }
}
