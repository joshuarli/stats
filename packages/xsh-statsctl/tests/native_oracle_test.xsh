use discovery
use native_series

type NativeResult = {out: Str, err: Str, status: Int}

proc native_pair(body: Str, machine: Bool, span = "1h", expected = 0, response_code = 200) {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let options = ["native", "series", "--family", "rss_bytes", "--window", span, "--origin", origin, @if machine { ["--json"] } else { [] }]
  let commands = [process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @options], env: {STATSCTL_TARGET: "node"}), process.command_argv("node", ["node", "--experimental-strip-types", "../../cloudflare/src/cli/statsctl.ts", @options], env: {STATSCTL_TARGET: "node"})]
  let results: List[NativeResult] = collect {
    for command in commands {
      let before = time.now()
      let child = process.spawn_duplex(command, lifetime: 20s)?
      let connection = listener.accept(timeout: 5s)?
      var request = b""
      var head = net.parse_request_head(request)?
      while head == null { request = bytes.concat([request, connection.recv(4096, timeout: 5s)?]); head = net.parse_request_head(request)? }
      assert head != null
      let actual_path = head.target
      let parts = actual_path.split("&")
      assert parts.len() == 3 and parts[0] == "/api/observe/stats-infra/metrics/native?family=rss_bytes"
      assert parts[1].starts_with("from=") and parts[2].starts_with("to=")
      let from = parts[1][5..] as Int
      let to = parts[2][3..] as Int
      let duration = match span { "1h" => 3600000, "6h" => 21600000, "24h" => 86400000, "7d" => 604800000, else => 2592000000 }
      assert to - from == duration and to >= before and to <= time.now()
      let headers = f"HTTP/1.1 {response_code} fixture\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n"
      let response = headers + body
      let sent = connection.send(bytes.from_text(response), timeout: 10s)
      if body.byte_len() <= 8388608 { sent? } else if sent is Err(.Timeout) { fail "oversized response send timed out" }
      connection.close()
      var output = b""
      while let part = child.read_stdout(65536, timeout: 10s)? { output = bytes.concat([output, part]) }
      var errors = b""
      while let part = child.read_stderr(65536, timeout: 10s)? { errors = bytes.concat([errors, part]) }
      let text = (output as Str).replace(actual_path, with: "/native-fixture")
      let normalized = if machine { json.encode(json.decode(text)?.require(Map[Any])?.set("generatedAtMs", 0))? } else { text }
      yield NativeResult(out: normalized, err: (errors as Str).replace(actual_path, with: "/native-fixture"), status: (wait child?).exit_code()?)
    }
  }
  if results[0] != results[1] { print f"xsh: {results[0].out}\nnode: {results[1].out}\nxsh stderr: {results[0].err}\nnode stderr: {results[1].err}" }
  assert results[0].status == expected and results[1].status == expected
  assert results[0] == results[1]
}

test native_series_real_cli_matches_node {
  let empty = r"""{"family":"rss_bytes","fromMs":0,"toMs":3600000,"identities":[],"points":[]}"""
  let series = r"""{"family":"rss_bytes","fromMs":1700000000000,"toMs":1700003600000,"identities":[null,{"release":"v1","sourceCommit":"abc","node":"v26.13.1","processStartMs":1699999999000}],"points":[{"atMs":1700000000000,"identity":0,"value":null},{"atMs":1700000001000,"identity":1,"value":{"z":1,"a":2}}]}"""
  for machine in [false, true] {
    for span in ["1h", "6h", "24h", "7d", "30d"] { native_pair(empty, machine, span:) }
    native_pair(series, machine)
  }
}

test native_series_malformed_and_http_errors_match_node {
  native_pair("{}", true, expected: 4)
  native_pair("null", true, expected: 4)
  native_pair(r"""{"family":"rss_bytes","fromMs":0,"toMs":1,"identities":[],"points":[{"atMs":0,"identity":0,"value":1}]}""", true, expected: 4)
  native_pair("{", true, expected: 4)
  native_pair("{}", true, expected: 3, response_code: 401)
  native_pair("{}", true, expected: 4, response_code: 404)
}

test native_series_accepts_history_over_one_mib {
  let padding = "x".repeat(1048577)?
  let body = f"{{\"family\":\"rss_bytes\",\"fromMs\":0,\"toMs\":1,\"identities\":[],\"points\":[],\"padding\":\"{padding}\"}}"
  native_pair(body, true)
}

test native_series_rejects_history_over_eight_mib {
  let padding = "x".repeat(8388609)?
  native_pair(padding, true, expected: 4)
}

test native_series_catalog_matches_node {
  let source = "import {nativeCatalog} from '../../cloudflare/src/metrics/catalog.ts'; process.stdout.write(JSON.stringify(Object.keys(nativeCatalog)));"
  let output = run.text node --experimental-strip-types --input-type=module -e $source
  let families = json.decode(output)?.require(List[Str])?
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

test native_series_orange_target_fails_without_a_request {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let options = ["native", "series", "--family", "rss_bytes", "--origin", origin, "--json"]
  for target in ["", "orange", "invalid"] {
    let actual = run.capture --text STATSCTL_TARGET=$target xsh statsctl.xsh -- @options
    let reference = run.capture --text STATSCTL_TARGET=$target node --experimental-strip-types ../../cloudflare/src/cli/statsctl.ts @options
    assert actual.status.exit_code()? == 2 and reference.status.exit_code()? == 2
    assert actual.stderr == reference.stderr
    assert json.encode(json.decode(actual.stdout)?.require(Map[Any])?.set("generatedAtMs", 0))? == json.encode(json.decode(reference.stdout)?.require(Map[Any])?.set("generatedAtMs", 0))?
    assert listener.accept(timeout: 20ms) is Err(.Timeout)
  }
}

test native_series_usage_and_help_match_node {
  for options in [["native", "series", "--help"], ["native", "series", "--origin", "http://127.0.0.1:1", "--json"], ["native", "series", "--family", "unknown", "--origin", "http://127.0.0.1:1", "--json"], ["native", "series", "--family", "rss_bytes", "--window", "2h", "--origin", "http://127.0.0.1:1", "--json"]] {
    let actual = run.capture --text STATSCTL_TARGET=node xsh statsctl.xsh -- @options
    let reference = run.capture --text STATSCTL_TARGET=node node --experimental-strip-types ../../cloudflare/src/cli/statsctl.ts @options
    assert actual.status.exit_code()? == reference.status.exit_code()?
    if "--help" in options {
      let expected = reference.stdout.split("\nglobal options:\n")[0].replace("targets: Node origin; exits 2 with unsupported_on_target on another target", with: "targets: authenticated loopback proxy (STATSCTL_TARGET=node)")
      assert actual.stdout.split("\nglobal options:\n")[0] == expected
    } else {
      assert actual.stderr == reference.stderr
      assert json.encode(json.decode(actual.stdout)?.require(Map[Any])?.set("generatedAtMs", 0))? == json.encode(json.decode(reference.stdout)?.require(Map[Any])?.set("generatedAtMs", 0))?
    }
  }
}
