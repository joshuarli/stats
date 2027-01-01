const deployment_id = "00000000-0000-4000-8000-000000000001"
const history = """{"projectId":"stats","worker":"worker","enabled":true,"sync":null,"versions":[],"deployments":[{"id":"00000000-0000-4000-8000-000000000003","atMs":1690000000000,"source":"api","message":null,"deferred":false,"versions":[{"id":"00000000-0000-4000-8000-000000000004","percentage":100}]},{"id":"00000000-0000-4000-8000-000000000001","atMs":1700000000000,"source":"api","message":null,"deferred":false,"versions":[{"id":"00000000-0000-4000-8000-000000000002","percentage":100}]}]}"""

pure comparison() -> Str {
  r"""{"deploymentId":"00000000-0000-4000-8000-000000000001","window":"1h","before":{"fromMs":1700000000000,"toMs":1700003600000},"after":{"fromMs":1700003900000,"toMs":1700007500000},"readyAtMs":1700007600000,"beforeInvocations":120,"afterInvocations":null,"spec":{"before":{"deploymentId":null,"versionIds":[],"fromMs":1700000000000,"toMs":1700003600000},"after":{"deploymentId":"00000000-0000-4000-8000-000000000001","versionIds":["version"],"fromMs":1700003900000,"toMs":1700007500000},"scope":{"operation":"host.history","workloadClass":"warm"},"measurementRevision":{"measurement":1,"observeFilter":2,"pricing":"p1"}},"reasons":["not ready"],"reasonCodes":["not-ready"],"deferredObjects":false,"analyticsInvocations":{"before":[{"atMs":1700000000000,"value":12.5}],"after":[]},"warnings":["warning"],"metrics":[{"metric":"cpu","label":"CPU","unit":"ms","before":1.25,"after":null,"delta":null,"deltaPercent":null,"verdict":"insufficient-data","reason":"missing","reasonCode":"application-gap","basis":"observed-work"}]}"""
}

type Outcome = {out: Str, err: Str, code: Int}

proc compare_pair(body: Str, latest: Bool, machine: Bool, expected = 0, http_status = 200, span = "1h") {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let selected = if latest { "latest" } else { deployment_id }
  let options = ["compare", "--project", "stats", "--deployment", selected, "--window", span, "--origin", origin, @if machine { ["--json"] } else { [] }]
  let commands = [process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @options]), process.command_argv("node", ["node", "--experimental-strip-types", "../../cloudflare/src/cli/statsctl.ts", @options])]
  let outputs: List[Outcome] = collect {
    for command in commands {
      let child = process.spawn_duplex(command, lifetime: 10s)?
      for step in range(if latest { 2 } else { 1 }) {
        let connection = listener.accept(timeout: 5s)?
        var request = b""
        var head = net.parse_request_head(request)?
        while head == null {
          request = bytes.concat([request, connection.recv(4096, timeout: 5s)?])
          head = net.parse_request_head(request)?
        }

        assert head != null
        let is_history = latest and step == 0
        assert head.target == (if is_history { "/api/v1/projects/stats/deployments" } else { f"/api/v1/projects/stats/deployments/{deployment_id}/comparison?window={span}" })
        let value = if is_history { history } else { body }
        let code = if is_history { 200 } else { http_status }
        let response = f"HTTP/1.1 {code} fixture\r\nContent-Type: application/json\r\nContent-Length: {value.byte_len()}\r\nConnection: close\r\n\r\n{value}"
        connection.send(bytes.from_text(response), timeout: 5s)
        connection.close()
      }

      var output = b""
      while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
      var errors = b""
      while let part = child.read_stderr(65536, timeout: 5s)? { errors = bytes.concat([errors, part]) }
      let text = output as Str
      let normalized = if machine {
        json.encode(json.decode(text)?.require(Map[Any])?.set("generatedAtMs", 0))?
      } else {
        text
      }
      yield Outcome(out: normalized, err: errors as Str, code: (wait child?).exit_code()?)
    }
  }
  if outputs[0] != outputs[1] { print f"xsh: {outputs[0].out}\nnode: {outputs[1].out}\nxsh stderr: {outputs[0].err}\nnode stderr: {outputs[1].err}" }
  assert outputs[0].code == expected and outputs[1].code == expected
  assert outputs[0] == outputs[1]
}

test compare_exact_and_latest_cli_match_node {
  for machine in [false, true] {
    for latest in [false, true] { compare_pair(comparison(), latest, machine) }
    let six = comparison().replace("\"window\":\"1h\"", with: "\"window\":\"6h\"").replace("1700003600000", with: "1700021600000").replace("1700007500000", with: "1700025500000")
    let day = comparison().replace("\"window\":\"1h\"", with: "\"window\":\"24h\"").replace("1700003600000", with: "1700086400000").replace("1700007500000", with: "1700090300000")
    compare_pair(six, false, machine, span: "6h")
    compare_pair(day, true, machine, span: "24h")
    for number in ["1.23456", "-1.23456", "0.00004", "99999999.25", "9007199254740991"] {
      compare_pair(comparison().replace("1.25", with: number), false, machine)
    }
  }
}

test compare_cli_failures_match_node {
  for code in [401, 404] { compare_pair("{}", false, true, expected: if code == 401 { 3 } else { 4 }, http_status: code) }
  compare_pair(comparison().replace("\"deferredObjects\":false", with: "\"deferredObjects\":0"), false, true, expected: 4)
}

test compare_options_and_help_match_node {
  for args in [["compare", "--help"], ["compare", "--project", "stats", "--json"], ["compare", "--project", "BAD", "--deployment", deployment_id, "--origin", "http://127.0.0.1:1", "--json"], ["compare", "--project", "stats", "--deployment", "invalid", "--origin", "http://127.0.0.1:1", "--json"], ["compare", "--project", "stats", "--deployment", deployment_id, "--window", "7d", "--origin", "http://127.0.0.1:1", "--json"]] {
    let actual = run.capture --text xsh statsctl.xsh -- @args
    let reference = run.capture --text node --experimental-strip-types ../../cloudflare/src/cli/statsctl.ts @args
    assert actual.status.exit_code()? == reference.status.exit_code()?
    if "--help" in args {
      let expected = reference.stdout.split("\nglobal options:\n")[0].replace("targets: orange origin; exits 2 with unsupported_on_target on another target", with: "targets: authenticated loopback proxy")
      assert actual.stdout.split("\nglobal options:\n")[0] == expected
    } else {
      assert actual.stderr == reference.stderr
      assert json.encode(json.decode(actual.stdout)?.require(Map[Any])?.set("generatedAtMs", 0))? == json.encode(json.decode(reference.stdout)?.require(Map[Any])?.set("generatedAtMs", 0))?
    }
  }
}
