use deployments

proc deployments_pair(body: Str, machine: Bool, expected_status = 0, http_status = 200) {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let options = ["deployments", "--project", "stats", "--origin", origin, @if machine { ["--json"] } else { [] }]
  let commands = [process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @options]), process.command_argv("node", ["node", "--experimental-strip-types", "../../cloudflare/src/cli/statsctl.ts", @options])]
  let outputs: List[Str] = collect {
    for command in commands {
      let child = process.spawn_duplex(command, lifetime: 10s)?
      let connection = listener.accept(timeout: 5s)?
      var request = b""
      var head = net.parse_request_head(request)?
      while head == null { request = bytes.concat([request, connection.recv(4096, timeout: 5s)?]); head = net.parse_request_head(request)? }
      assert head != null and head.target == "/api/v1/projects/stats/deployments"
      let response = f"HTTP/1.1 {http_status} fixture\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
      connection.send(bytes.from_text(response), timeout: 5s)
      connection.close()
      var output = b""
      while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
      let text = output as Str
      if machine { yield json.encode(json.decode(text)?.require(Map[Any])?.set("generatedAtMs", 0))? } else { yield text }
      var errors = b""
      while let part = child.read_stderr(65536, timeout: 5s)? { errors = bytes.concat([errors, part]) }
      let status = wait child?
      fail f"command failed: {text} {errors as Str}" when status.exit_code()? != expected_status
    }
  }
  if outputs[0] != outputs[1] { print f"xsh: {outputs[0]}\nnode: {outputs[1]}" }
  assert outputs[0] == outputs[1]
}

test sync_age_uses_the_supplied_clock {
  let body = """{"projectId":"stats","worker":"worker","enabled":true,"sync":{"lastAttemptAtMs":20,"lastSuccessAtMs":10,"error":null,"truncated":false},"versions":[],"deployments":[]}"""
  let result = deployments.render(json.decode(body)?, "stats", true, 12345)?
  let sync = result.payload.get("sync")?.require(Map[Any])?
  assert sync.get("ageMs")?.require(Int)? == 12335
  let future = deployments.render(json.decode(body)?, "stats", true, 5)?
  assert future.payload.get("sync")?.require(Map[Any])?.get("ageMs")?.require(Int)? == 0
}

test deployment_http_errors_match_node {
  deployments_pair("{}", true, expected_status: 3, http_status: 401)
  deployments_pair("{}", true, expected_status: 4, http_status: 404)
  deployments_pair("{}", true, expected_status: 3, http_status: 302)
}

test deployment_body_limit_matches_node {
  deployments_pair(" ".repeat(1048577)?, true, expected_status: 4)
}

test deployment_fields_count_utf16_units_like_node {
  let fixture = """{"projectId":"stats","worker":"WORKER","enabled":true,"sync":null,"versions":[],"deployments":[{"id":"00000000-0000-4000-8000-000000000001","atMs":1700000000000,"source":"SOURCE","message":"MESSAGE","deferred":false,"versions":[{"id":"00000000-0000-4000-8000-0000000000a0","percentage":100}]}]}"""
  let worker = "漢".repeat(63)?
  let source = "😀".repeat(64)?
  let message = "界".repeat(1000)?
  let valid = fixture.replace("WORKER", with: worker).replace("SOURCE", with: source).replace("MESSAGE", with: message)
  deployments_pair(valid, true)
  for field in [worker, source, message] {
    deployments_pair(valid.replace(field, with: field + "a"), true, expected_status: 4)
  }
}

test invalid_histories_match_node_contract_errors {
  let base = """{"projectId":"stats","worker":"worker","enabled":true,"sync":null,"versions":[],"deployments":DEPLOYMENTS}"""
  let entry = """{"id":"00000000-0000-4000-8000-000000000001","atMs":1700000000000,"source":"api","message":null,"deferred":false,"versions":[{"id":"00000000-0000-4000-8000-0000000000a0","percentage":100}]}"""
  deployments_pair(base.replace("stats", with: "other").replace("DEPLOYMENTS", with: "[]"), true, expected_status: 4)
  deployments_pair(base.replace("DEPLOYMENTS", with: "[" + entry + "," + entry + "]"), true, expected_status: 4)
  deployments_pair(base.replace("DEPLOYMENTS", with: "[" + entry.replace("100", with: "90") + "]"), true, expected_status: 4)
  deployments_pair(base.replace("DEPLOYMENTS", with: "[" + entry.replace("1700000000000", with: "-1") + "]"), true, expected_status: 4)
  deployments_pair(base.replace("DEPLOYMENTS", with: "{}"), true, expected_status: 4)
  deployments_pair(base.replace("DEPLOYMENTS", with: "[" + entry.replace("100", with: "\"bad\"") + "]"), true, expected_status: 4)
}

test deployment_history_matches_node {
  let body = """{"projectId":"stats","worker":"worker","enabled":false,"sync":{"lastAttemptAtMs":1700000000000,"lastSuccessAtMs":null,"truncated":true,"error":"offline"},"versions":[],"deployments":[{"id":"00000000-0000-4000-8000-000000000002","atMs":1700003400000,"source":"wrangler","message":"hello","deferred":false,"versions":[{"id":"00000000-0000-4000-8000-000000000012","percentage":100}]},{"id":"00000000-0000-4000-8000-000000000001","atMs":1699999800000,"source":"api","message":null,"deferred":true,"versions":[{"id":"00000000-0000-4000-8000-000000000011","percentage":100}]}]}"""
  let empty = """{"projectId":"stats","worker":"worker","enabled":true,"sync":null,"versions":[],"deployments":[]}"""
  for machine in [false, true] { deployments_pair(body, machine); deployments_pair(empty, machine) }
}

test tied_deployments_and_split_versions_match_node {
  let body = r"""{"projectId":"stats","worker":"worker","enabled":true,"sync":{"lastAttemptAtMs":1,"lastSuccessAtMs":8640000000000000,"truncated":false,"error":null},"versions":[{"id":"00000000-0000-4000-8000-0000000000a0","tag":"a\nb","message":null}],"deployments":[{"id":"00000000-0000-4000-8000-000000000002","atMs":1699999800000,"source":"api","message":"line\nbreak","deferred":false,"versions":[{"id":"00000000-0000-4000-8000-0000000000B0","percentage":37.5},{"id":"00000000-0000-4000-8000-0000000000A0","percentage":62.5}]},{"id":"00000000-0000-4000-8000-000000000001","atMs":1699999800000,"source":"api","message":null,"deferred":false,"versions":[{"id":"00000000-0000-4000-8000-0000000000A0","percentage":100}]},{"id":"00000000-0000-4000-8000-000000000003","atMs":1700003400000,"source":"api","message":null,"deferred":false,"versions":[{"id":"00000000-0000-4000-8000-0000000000A0","percentage":100}]}]}"""
  for machine in [false, true] { deployments_pair(body, machine) }
  deployments_pair(body.replace("37.5", with: "0.0000001").replace("62.5", with: "99.9999999"), false)
}

test text_truncates_only_the_presentation {
  var entries = []
  for i in range(51) {
    let suffix = f"{i}"
    let padded = "0".repeat(12 - suffix.byte_len())? + suffix
    entries += [f"""{{"id":"00000000-0000-4000-8000-{padded}","atMs":1700000000000,"source":"api","message":null,"deferred":false,"versions":[{{"id":"00000000-0000-4000-8000-{padded}","percentage":100}}]}}"""]
  }
  let body = f"""{{"projectId":"stats","worker":"worker","enabled":true,"sync":null,"versions":[],"deployments":[{entries.join(",")}]}}"""
  for machine in [false, true] { deployments_pair(body, machine) }
}

test deployment_option_errors_match_node {
  for options in [["deployments", "--json"], ["deployments", "--origin", "http://127.0.0.1:1", "--project", "BAD", "--json"], ["deployments", "--wat", "--json"], ["deployments", "--project", "--json"], ["deployments", "--project", "stats", "--origin", "--json"]] {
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

test deployment_retries_transient_responses {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let options = ["deployments", "--project", "stats", "--origin", origin, "--json"]
  let commands = [process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @options]), process.command_argv("node", ["node", "--experimental-strip-types", "../../cloudflare/src/cli/statsctl.ts", @options])]
  var outputs = []
  for command in commands {
    let child = process.spawn_duplex(command, lifetime: 10s)?
    for i in range(3) {
      let connection = listener.accept(timeout: 5s)?
      let request = connection.recv(4096, timeout: 5s)?
      let head = net.parse_request_head(request)?
      assert head != null and head.target == "/api/v1/projects/stats/deployments"
      let body = if i < 2 { "{}" } else { """{"projectId":"stats","worker":"worker","enabled":true,"sync":null,"versions":[],"deployments":[]}""" }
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
