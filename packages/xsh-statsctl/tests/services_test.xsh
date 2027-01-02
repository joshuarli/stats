proc services_pair(body: Str, machine: Bool, expected_status = 0, http_status = 200) {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let options = ["services", "--origin", origin, @if machine { ["--json"] } else { [] }]
  let commands = [process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @options]), process.command_argv("node", ["node", "--experimental-strip-types", "../../cloudflare/src/cli/statsctl.ts", @options])]
  var outputs = []
  var diagnostics = []
  for command in commands {
    let child = process.spawn_duplex(command, lifetime: 10s)?
    let connection = listener.accept(timeout: 5s)?
    var request = b""
    var head = net.parse_request_head(request)?
    while head == null { request = bytes.concat([request, connection.recv(4096, timeout: 5s)?]); head = net.parse_request_head(request)? }
    assert head != null and head.target == "/api/v1/services"
    let response = f"HTTP/1.1 {http_status} fixture\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
    connection.send(bytes.from_text(response), timeout: 5s)
    connection.close()
    var output = b""
    while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
    let text = output as Str
    assert "private-token" not in text
    if machine { outputs += [json.encode(json.decode(text)?.require(Map[Any])?.set("generatedAtMs", 0))?] } else { outputs += [text] }
    var errors = b""
    while let part = child.read_stderr(65536, timeout: 5s)? { errors = bytes.concat([errors, part]) }
    diagnostics += [errors as Str]
    let status = wait child?
    fail f"command failed: {text} {errors as Str}" when status.exit_code()? != expected_status
  }
  if outputs[0] != outputs[1] { print f"xsh: {outputs[0]}\nnode: {outputs[1]}" }
  assert outputs[0] == outputs[1]
  assert diagnostics[0] == diagnostics[1]
}

test services_match_node_text_json_and_optional_fields {
  let body = r"""{"services":[{"name":"zeta","hostIds":["h_0123456789abcdef0123456789abcdef"],"healthUrl":null,"unit":null,"createdAtMs":0,"lifecycle":"finite","secret":"private-token"},{"name":"alpha","hostIds":[],"healthUrl":"https://example.test/","unit":"stats.service","createdAtMs":42,"expectedProducers":2,"health":{"status":"down","atMs":12,"ms":3,"httpStatus":503,"reason":"offline","checks":[{"name":"db","status":"degraded","secret":"private-token"}]},"latestDeployment":{"status":"unavailable"}},{"name":"middle","hostIds":[],"healthUrl":null,"unit":null,"createdAtMs":1,"health":{"status":"missing"},"latestDeployment":null}]}"""
  for machine in [false, true] { services_pair(body, machine); services_pair("""{"services":[]}""", machine) }
}

test latest_marker_and_health_states_match_node {
  let body = r"""{"services":[{"name":"worker","hostIds":[],"healthUrl":"http://localhost/health","unit":null,"createdAtMs":1.0,"lifecycle":"continuous","health":{"status":"ok","atMs":10,"ms":9,"httpStatus":null,"reason":null,"checks":[]},"latestDeployment":{"status":"available","versions":[],"deployment":{"id":"00000000-0000-4000-8000-0000000000AA","atMs":20,"source":"marker","message":"new\nline","versions":[{"id":"v1.2.3+git","percentage":100.0}],"deferred":false}}},{"name":"failed","hostIds":[],"healthUrl":null,"unit":null,"createdAtMs":0,"health":{"status":"down","atMs":1,"ms":0,"httpStatus":null,"reason":null,"checks":[]},"latestDeployment":{"status":"available","versions":[],"deployment":{}}},{"name":"other","hostIds":[],"healthUrl":null,"unit":null,"createdAtMs":0,"health":{"status":"unprobed"},"latestDeployment":{"status":"none"}}]}"""
  for machine in [false, true] { services_pair(body, machine) }
}

test service_state_variants_and_fallbacks_match_node {
  let body = r"""{"services":[{"name":"absent","hostIds":[],"healthUrl":null,"unit":null,"createdAtMs":0},{"name":"unprobed","hostIds":[],"healthUrl":"http://localhost","unit":null,"createdAtMs":1,"health":{"status":"unprobed","secret":"private-token"},"latestDeployment":{"status":"none","secret":"private-token"}},{"name":"missing","hostIds":[],"healthUrl":null,"unit":null,"createdAtMs":2,"health":{"status":"missing"},"latestDeployment":{"status":"unavailable"}},{"name":"healthy","hostIds":[],"healthUrl":"http://localhost","unit":null,"createdAtMs":3,"health":{"status":"ok","atMs":1,"ms":2,"httpStatus":200,"reason":null,"checks":[{"name":"disk","status":"degraded"},{"name":"net","status":"down"}]}},{"name":"degraded","hostIds":[],"healthUrl":"http://localhost","unit":null,"createdAtMs":4,"health":{"status":"degraded","atMs":1,"ms":2,"httpStatus":null,"reason":"slow","checks":[]},"latestDeployment":{"status":"unexpected"}},{"name":"down","hostIds":[],"healthUrl":"http://localhost","unit":null,"createdAtMs":5,"health":{"status":"down","atMs":1,"ms":2,"httpStatus":503,"reason":null,"checks":[]},"latestDeployment":{"status":"available","versions":[],"deployment":{"id":"00000000-0000-4000-8000-0000000000aa","atMs":6,"source":"marker","message":"a\nb","versions":[{"id":"v1","percentage":100}],"deferred":false}}}]}"""
  for machine in [false, true] { services_pair(body, machine) }
}

test unicode_service_table_matches_node {
  let body = """{"services":[{"name":"😀-worker","hostIds":[],"healthUrl":"https://example.test/😀 ","unit":"😀.service","createdAtMs":1,"health":{"status":"degraded","atMs":1,"ms":0,"httpStatus":200,"reason":null,"checks":[]}}]}"""
  services_pair(body, false)
  services_pair(body, true)
}

test service_names_count_utf16_units_like_node {
  let base = """{"services":[{"name":"NAME","hostIds":[],"healthUrl":null,"unit":null,"createdAtMs":1}]}"""
  for name in ["界".repeat(32)?, "😀".repeat(16)?, "é".repeat(16)?] {
    services_pair(base.replace("NAME", with: name), true)
    services_pair(base.replace("NAME", with: name + "a"), true, expected_status: 4)
  }
}

test table_trims_trailing_whitespace_like_node {
  let body = r"""{"services":[{"name":"a","hostIds":[],"healthUrl":"","unit":null,"createdAtMs":1},{"name":"b","hostIds":[],"healthUrl":"url  ","unit":null,"createdAtMs":1},{"name":"c","hostIds":[],"healthUrl":"url\ufeff","unit":null,"createdAtMs":1},{"name":"d","hostIds":[],"healthUrl":"url\u0085","unit":null,"createdAtMs":1}]}"""
  services_pair(body, false)
}

test invalid_service_contracts_match_node_errors {
  let base = """{"services":[{"name":"worker","hostIds":[],"healthUrl":null,"unit":null,"createdAtMs":1}]}"""
  let host = """"hostIds":["bad"]"""
  let expected = """"expectedProducers":0,"createdAtMs":1"""
  let invalid_health = """"health":{"status":"broken"},"createdAtMs":1"""
  let invalid_check = """"health":{"status":"ok","atMs":1,"ms":1,"httpStatus":null,"reason":null,"checks":[{"name":"test","status":"ok"}]},"createdAtMs":1"""
  services_pair("{}", true, expected_status: 4)
  services_pair(base.replace("\"hostIds\":[]", with: host), true, expected_status: 4)
  services_pair(base.replace("\"createdAtMs\":1", with: expected), true, expected_status: 4)
  services_pair(base.replace("\"createdAtMs\":1", with: invalid_health), true, expected_status: 4)
  services_pair(base.replace("\"createdAtMs\":1", with: invalid_check), true, expected_status: 4)
  services_pair(base.replace("\"createdAtMs\":1", with: "\"createdAtMs\":-1"), true, expected_status: 4)
  let entry = """{"name":"worker","hostIds":[],"healthUrl":null,"unit":null,"createdAtMs":1}"""
  services_pair("{\"services\":[" + [entry for _ in range(1001)].join(",") + "]}", true, expected_status: 4)
}

test service_http_errors_and_body_limit_match_node {
  services_pair("{}", true, expected_status: 3, http_status: 401)
  services_pair("{}", false, expected_status: 3, http_status: 401)
  services_pair("{}", true, expected_status: 4, http_status: 404)
  services_pair("{}", true, expected_status: 3, http_status: 302)
  services_pair(" ".repeat(1048577)?, true, expected_status: 4)
}

test service_host_list_limit_matches_node {
  let id = "h_0123456789abcdef0123456789abcdef"
  let base = """{"services":[{"name":"worker","hostIds":HOSTS,"healthUrl":null,"unit":null,"createdAtMs":1}]}"""
  let accepted = json.encode([id for _ in range(200)])?
  let rejected = json.encode([id for _ in range(201)])?
  services_pair(base.replace("HOSTS", with: accepted), true)
  services_pair(base.replace("HOSTS", with: rejected), true, expected_status: 4)
}

test service_option_errors_match_node {
  for options in [["services", "--wat", "--json"], ["services", "--origin", "--json"], ["services", "--name", "box", "--json"]] {
    let commands = [process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @options]), process.command_argv("node", ["node", "--experimental-strip-types", "../../cloudflare/src/cli/statsctl.ts", @options])]
    var outputs = []
    var errors = []
    for command in commands {
      let child = process.spawn_duplex(command, lifetime: 10s)?
      var output = b""
      while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
      var stderr = b""
      while let part = child.read_stderr(65536, timeout: 5s)? { stderr = bytes.concat([stderr, part]) }
      assert (wait child?).exit_code()? == 2
      outputs += [json.encode(json.decode(output as Str)?.require(Map[Any])?.set("generatedAtMs", 0))?]
      errors += [stderr as Str]
    }
    assert outputs[0] == outputs[1] and errors[0] == errors[1]
  }
}

test service_retries_transient_responses {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let options = ["services", "--origin", origin, "--json"]
  let commands = [process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @options]), process.command_argv("node", ["node", "--experimental-strip-types", "../../cloudflare/src/cli/statsctl.ts", @options])]
  var outputs = []
  for command in commands {
    let child = process.spawn_duplex(command, lifetime: 10s)?
    for i in range(3) {
      let connection = listener.accept(timeout: 5s)?
      let request = connection.recv(4096, timeout: 5s)?
      let head = net.parse_request_head(request)?
      assert head != null and head.target == "/api/v1/services"
      let body = if i < 2 { "{}" } else { """{"services":[]}""" }
      let status = if i < 2 { 503 } else { 200 }
      let response = f"HTTP/1.1 {status} fixture\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
      connection.send(bytes.from_text(response), timeout: 5s)
      connection.close()
    }
    var output = b""
    while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
    outputs += [json.encode(json.decode(output as Str)?.require(Map[Any])?.set("generatedAtMs", 0))?]
    assert (wait child?).ok
  }
  assert outputs[0] == outputs[1]
}
