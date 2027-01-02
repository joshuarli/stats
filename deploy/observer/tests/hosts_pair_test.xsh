use hosts-check as hosts_check

# Expected observations were recorded once from observer.mjs hostsCheck under
# Node 26.13.1 before the Node implementation was deleted. No Node runs here.
const OBSERVER = r"""
use deploy.observer.hosts-check as hosts_check
cli main(origin: Str, names: Str) {
  let runtime = process.which("xsh")?
  let observed = hosts_check.check_xsh(runtime, p"packages/xsh-statsctl/statsctl.xsh", origin, names, 5s)?
  print (json.encode(observed.wire)?)
}
"""

test rejects_non_loopback_origins_before_launch [process, error] {
  for origin in ["https://example.com:443", "http://127.0.0.2:80", "http://localhost:65536", "http://localhost:80\n", "http://localhost:80/path"] {
    assert hosts_check.check_xsh(p"missing-runtime", p"missing-script", origin, "alpha", 1s) is Err(_)
  }
}

proc pair(body: Str, status: Int, names: Str, expected_ok: Bool, expected: Map[Any]) {
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  root.write(p"observer.xsh", OBSERVER)
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let command = process.command_argv("xsh", ["xsh", dir / "observer.xsh", "--", origin, names], env: {XSH_MODULE_PATH: "."})
  let child = process.spawn_duplex(command, lifetime: 40s)?
  let connection = listener.accept(timeout: 20s)?
  var request = b""
  var head = net.parse_request_head(request)?
  while head == null {
    request = bytes.concat([request, connection.recv(4096, timeout: 20s)?])
    head = net.parse_request_head(request)?
  }
  assert head != null and head.target == "/api/v1/hosts"
  connection.send(
    bytes.from_text(
      f"HTTP/1.1 {status} Synthetic\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}",
    ),
    timeout: 5s,
  )
  connection.close()
  var output = b""
  while let part = child.read_stdout(65536, timeout: 20s)? { output = bytes.concat([output, part]) }
  var errors = b""
  while let part = child.read_stderr(65536, timeout: 20s)? { errors = bytes.concat([errors, part]) }
  let finished = wait child?
  assert finished.ok, errors as Str
  let observation = json.decode(output as Str)?.require(Map[Any])?
  assert observation.get("ok")?.require(Bool)? == expected_ok
  let result = observation.get("result")?.require(Map[Any])?
  let normalized = observation.set("result", result.set("generatedAtMs", 0).set("origin", "fixture"))
  assert json.encode(normalized)? == json.encode(expected)?, f"hosts pair: {body} {status} {names}"
}

test observer_and_real_statsctl_match_recorded_node [fs, net, process, error] {
  let fixtures = json.read(p"deploy/observer/tests/fixtures/hosts_pair.json")?.require(List[Map[Any]])?
  let healthy = r"""{"hosts":[{"name":"alpha","revoked":false,"lastReceivedAtMs":1,"freshness":{"state":"reporting","staleAfterMs":120000},"collection":{"sampleIntervalMs":10000}}],"retiredHosts":0}"""
  let stale = r"""{"hosts":[{"name":"alpha","revoked":false,"lastReceivedAtMs":1,"freshness":{"state":"stale","staleAfterMs":120000},"collection":{"sampleIntervalMs":10000}}],"retiredHosts":0}"""
  pair(healthy, 200, "alpha", true, fixtures[0])
  pair(stale, 200, "alpha", false, fixtures[1])
  pair(healthy, 200, "missing", false, fixtures[2])
  pair(healthy, 200, "alpha,missing", false, fixtures[3])
  pair("{}", 200, "alpha", false, fixtures[4])
  pair("{}", 500, "alpha", false, fixtures[5])
}

test real_statsctl_timeout_is_bounded [fs, net, process, error] {
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  root.write(p"observer.xsh", OBSERVER.replace("5s", with: "3s"))
  let xsh = process.which("xsh")?
  let warmed = process.capture(process.command_argv(xsh, [xsh, p"packages/xsh-statsctl/statsctl.xsh", "--", "help"], timeout: 20s))?
  assert warmed.status.ok
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let command = process.command_argv(xsh, [xsh, dir / "observer.xsh", "--", origin, "alpha"], env: {XSH_MODULE_PATH: "."})
  let child = process.spawn_duplex(command, lifetime: 10s)?
  let connection = listener.accept(timeout: 6s)?
  var output = b""
  while let part = child.read_stdout(65536, timeout: 6s)? { output = bytes.concat([output, part]) }
  let status = wait child?
  connection.close()
  assert status.ok
  let observation = json.decode(output as Str)?.require(Map[Any])?
  assert observation.get("ok")?.require(Bool)? == false
  assert "result" not in observation
}
