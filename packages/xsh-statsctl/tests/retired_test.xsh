use discovery
use hosts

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

test retired_request_uses_loopback_and_returns_a_page {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let options = ["hosts", "--retired", "--name", "a & b", "--limit", "2", "--before", "x/y", "--origin", origin]
  for machine in [false, true] {
    let flags = if machine { options + ["--json"] } else { options }
    let commands = [process.command_argv("xsh", ["xsh", "statsctl.xsh", "--"] + flags),
      process.command_argv("node", ["node", "--experimental-strip-types", "../../cloudflare/src/cli/statsctl.ts"] + flags)]
    var outputs: List[Str] = []
    for command in commands {
      let child = process.spawn_duplex(command, lifetime: 10s)?
      let connection = listener.accept(timeout: 5s)?
      var request = b""
      var head = net.parse_request_head(request)?
      while head == null {
        request = bytes.concat([request, connection.recv(4096, timeout: 5s)?])
        head = net.parse_request_head(request)?
      }
      assert head != null
      assert head.target == "/api/v1/hosts/retired?name=a+%26+b&limit=2&before=x%2Fy"
      let body = """{"hosts":[{"hostId":"h_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","name":"old","createdAtMs":1,"lastReceivedAtMs":null,"revoked":true,"online":false,"retired":{"atMs":2,"reason":"done"}}],"next":"cursor"}"""
      let response = f"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
      connection.send(bytes.from_text(response), timeout: 5s)?
      var output = b""
      while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
      let text = output.utf8()?
      if machine {
        let envelope = json.decode(text)?.require(Map[Any])?
        outputs = outputs.push(json.encode(envelope.set("generatedAtMs", 0))?)
      } else { outputs = outputs.push(text) }
      let status = wait child?
      assert status.ok
    }
    assert outputs[0] == outputs[1]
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
    let child = process.spawn_duplex(command, lifetime: 10s)?
    let connection = listener.accept(timeout: 5s)?
    let _ = connection.recv(4096, timeout: 5s)?
    let body = fixture.body
    let status_code = fixture.status
    let response = f"HTTP/1.1 {status_code} fixture\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
    connection.send(bytes.from_text(response), timeout: 5s)?
    let output = child.read_stdout_line(10000, timeout: 5s)?
    assert output != null
    let envelope = json.decode(output.utf8()?)?.require(Map[Any])?
    let failure = envelope.get("error")?.require(Map[Any])?
    assert failure.get("code")?.require(Str)? == fixture.code
    let status = wait child?
    assert status.exit_code()? == fixture.exit
  }
}
