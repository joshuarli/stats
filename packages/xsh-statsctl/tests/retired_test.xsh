use discovery
use hosts

type RetiredCase = {machine: Bool, name: Str, limit: Str, before: Str, requests: List[Str], code: Int, stdout: Str, stderr: Str}
type Fixture = {cases: List[RetiredCase]}

proc canonical(text: Str) -> Result[Str, Error] {
  let doc = json.decode(text)?.require(Map[Any])?
  Ok(json.encode(doc.set("generatedAtMs", 0).set("origin", "ORIGIN"))?)
}

test query_parameters_follow_url_search_params {
  let query: discovery.Query = .Retired("a b&é", 7, "x/y=+")
  assert discovery.resource(query) == "/api/v1/hosts/retired?name=a+b%26%C3%A9&limit=7&before=x%2Fy%3D%2B"
  let empty: discovery.Query = .Retired(null, null, null)
  assert discovery.resource(empty) == "/api/v1/hosts/retired?"
}

test retired_page_preserves_cursor_and_validates_every_row {
  let body = json.decode("""{"hosts":[{"hostId":"h_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","name":"old","createdAtMs":1,"lastReceivedAtMs":null,"revoked":true,"online":false,"retired":{"atMs":2,"reason":"done"}}],"next":"next/page"}""")?
  let page = hosts.render(body, true, null, true)?
  assert page.get("population")?.require(Str)? == "one page of retired hosts"
  assert page.get("next")?.require(Str)? == "next/page"
  assert page.get("retiredHosts")?.require(Int?)? == null
  let rows = page.get("hosts")?.require(List[Map[Any]])?
  assert rows.len() == 1 and rows[0].get("state")?.require(Str)? == "retired"
  let missing_cursor = json.decode("""{"hosts":[]}""")?
  assert hosts.render(missing_cursor, true, null, true) is Err(_)
  let invalid = json.decode("""{"hosts":[{"hostId":"bad"}],"next":null}""")?
  assert hosts.render(invalid, true, null, true) is Err(_)
}

test retired_request_returns_the_recorded_page {
  let fixture = json.read(p"tests/fixtures/retired.json")?.require(Fixture)?
  let body = """{"hosts":[{"hostId":"h_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","name":"old","createdAtMs":1,"lastReceivedAtMs":null,"revoked":true,"online":false,"retired":{"atMs":2,"reason":"done"}}],"next":"cursor"}"""
  for item in fixture.cases {
    let listener = net.listen("127.0.0.1", 0)?
    let origin = f"http://127.0.0.1:{listener.port}"
    var options = ["hosts", "--retired", "--name", item.name, "--limit", item.limit, "--before", item.before, "--origin", origin]
    if item.machine { options += ["--json"] }
    let child = process.spawn_duplex(process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @options]), lifetime: 60s)?
    for expected in item.requests {
      let connection = listener.accept(timeout: 60s)?
      var request = b""
      var head = net.parse_request_head(request)?
      while head == null {
        request = bytes.concat([request, connection.recv(4096, timeout: 60s)?])
        head = net.parse_request_head(request)?
      }
      assert head != null and head.target == expected
      let response = f"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
      connection.send(bytes.from_text(response), timeout: 60s)
      connection.close()
    }
    var output = b""
    while let part = child.read_stdout(65536, timeout: 60s)? { output = bytes.concat([output, part]) }
    var errors = b""
    while let part = child.read_stderr(65536, timeout: 60s)? { errors = bytes.concat([errors, part]) }
    let status = wait child?
    assert status.exit_code()? == item.code
    let text = (output as Str).replace(origin, with: "ORIGIN")
    if item.machine {
      assert canonical(text)? == canonical(item.stdout)?
    } else {
      assert text == item.stdout
    }
    assert (errors as Str).replace(origin, with: "ORIGIN") == item.stderr
  }
}

test invalid_page_bounds_fail_before_connecting {
  for value in ["0", "501", "1000", "-1", "1.0"] {
    let result = run.capture --text xsh statsctl.xsh -- hosts --retired --limit $value --origin http://127.0.0.1:1 --json
    assert result.status.exit_code()? == 2
    let envelope = json.decode(result.stdout)?.require(Map[Any])?
    let failure = envelope.get("error")?.require(Map[Any])?
    assert failure.get("code")?.require(Str)? == "usage"
    assert failure.get("message")?.require(Str)? == "--limit must be from 1 to 500"
    assert result.stderr == "statsctl: --limit must be from 1 to 500\n"
  }
}

test retired_response_failures_keep_their_exit_category {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  for fixture in [{status: 401, body: "{}", code: "unauthorized", exit: 3},
                  {status: 404, body: "{}", code: "not_found", exit: 4},
                  {status: 200, body: "{}", code: "contract", exit: 4}] {
    let command = process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", "hosts", "--retired", "--origin", origin, "--json"], accept: [0, 3, 4])
    let child = process.spawn_duplex(command, lifetime: 60s)?
    let connection = listener.accept(timeout: 60s)?
    let _ = connection.recv(4096, timeout: 60s)?
    let {body, status: status_code, ..} = fixture
    let response = f"HTTP/1.1 {status_code} fixture\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
    connection.send(bytes.from_text(response), timeout: 60s)
    let output = child.read_stdout_line(10000, timeout: 60s)?
    assert output != null
    let envelope = json.decode(output as Str)?.require(Map[Any])?
    let failure = envelope.get("error")?.require(Map[Any])?
    assert failure.get("code")?.require(Str)? == fixture.code
    let status = wait child?
    assert status.exit_code()? == fixture.exit
  }
}
