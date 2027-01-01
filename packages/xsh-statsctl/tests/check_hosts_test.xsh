use check_hosts

type Case = {name: Str, expected: check_hosts.State}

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

proc compare_roster(body: Str, machine: Bool, retired: Str? = null, names: Str = "paced,duplicate,disabled") {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let options = ["check", "hosts", "--hosts", names, "--origin", origin] + (if machine { ["--json"] } else { [] })
  let commands = [process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @options]),
    process.command_argv("node", ["node", "--experimental-strip-types", "../../cloudflare/src/cli/statsctl.ts", @options])]
  var outputs: List[Str] = []
  var errors: List[Str] = []
  var exits: List[Int] = []
  for command in commands {
    let child = process.spawn_duplex(command, lifetime: 10s)?
    for index in range(if retired == null { 1 } else { 2 }) {
      let connection = listener.accept(timeout: 5s)?
      var request = b""
      var head = net.parse_request_head(request)?
      while head == null { request = bytes.concat([request, connection.recv(4096, timeout: 5s)?]); head = net.parse_request_head(request)? }
      let expected = if index == 0 { "/api/v1/hosts" } else { "/api/v1/hosts/retired?name=lost&limit=1" }
      assert head != null and head.target == expected
      let response_body = if index == 0 { body } else { retired ?? "" }
      connection.send(bytes.from_text(f"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {response_body.byte_len()}\r\nConnection: close\r\n\r\n{response_body}"), timeout: 5s)
      connection.close()
    }
    var output = b""
    while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
    var error = b""
    while let part = child.read_stderr(65536, timeout: 5s)? { error = bytes.concat([error, part]) }
    let status = wait child?
    let text = output as Str
    if machine {
      let decoded = json.decode(text)?.require(Map[Any])?
      outputs += [json.encode(decoded.set("generatedAtMs", 0))?]
    } else { outputs += [text] }
    errors += [error as Str]
    exits += [status.exit_code()?]
  }
  assert exits[0] == exits[1]
  assert errors[0] == errors[1]
  assert outputs[0] == outputs[1]
}

test host_check_matches_node_for_roster_and_cadence {
  let roster = """{"hosts":[{"name":"paced","revoked":false,"lastReceivedAtMs":0,"freshness":{"state":"reporting","staleAfterMs":900000},"collection":{"sampleIntervalMs":1000},"observedSampleIntervalMs":2500},{"name":"duplicate","revoked":false,"lastReceivedAtMs":0},{"name":"duplicate","revoked":true,"lastReceivedAtMs":null},{"name":"disabled","revoked":true,"lastReceivedAtMs":0}],"retiredHosts":0}"""
  for machine in [false, true] { compare_roster(roster, machine) }
  compare_roster(roster, true, null, "paced")
  let wide = """{"hosts":[{"name":"paced","revoked":false,"lastReceivedAtMs":0,"freshness":{"state":"reporting","staleAfterMs":1},"collection":{"sampleIntervalMs":9007199254740991},"observedSampleIntervalMs":1000}]}"""
  compare_roster(wide, true)
}

test host_check_rejects_invalid_roster_like_node {
  for body in ["{}", """{"hosts":[{"name":"x","revoked":false}]}""", """{"hosts":[{"name":"x","revoked":false,"lastReceivedAtMs":null,"freshness":null}]}"""] {
    compare_roster(body, true)
  }
}

test host_check_retired_lookup_matches_node {
  let roster = """{"hosts":[],"retiredHosts":1}"""
  let retired = """{"hosts":[{"hostId":"h_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","name":"lost","createdAtMs":1,"lastReceivedAtMs":0,"revoked":true,"online":false,"retired":{"atMs":2,"reason":"done"}}],"next":null}"""
  for machine in [false, true] { compare_roster(roster, machine, retired, "lost") }
  compare_roster(roster, true, """{"hosts":[{}],"next":null}""", "lost")
}

test host_check_rejects_invalid_options_before_fetch {
  for local in [["--hosts", ""], ["--hosts", "a,a"], ["--hosts", "a, "], ["--hosts", "a", "--max-age", "8d"], ["--hosts", "a", "--max-age", "0s"]] {
    for machine in [false, true] {
      let options = ["check", "hosts", @local, "--origin", "http://127.0.0.1:1"] + (if machine { ["--json"] } else { [] })
      let actual = run.capture --text xsh statsctl.xsh -- @options
      let reference = run.capture --text node --experimental-strip-types ../../cloudflare/src/cli/statsctl.ts @options
      assert actual.status.exit_code()? == 2 and reference.status.exit_code()? == 2
      assert actual.stderr == reference.stderr
      if machine {
        let got = json.decode(actual.stdout)?.require(Map[Any])?
        let expected = json.decode(reference.stdout)?.require(Map[Any])?
        assert json.encode(got.set("generatedAtMs", 0))? == json.encode(expected.set("generatedAtMs", 0))?
      } else { assert actual.stdout == reference.stdout }
    }
  }
}
