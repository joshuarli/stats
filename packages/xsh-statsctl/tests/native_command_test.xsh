proc request_path(connection: TcpConnection) -> Result[Str, Error] {
  var request = b""
  var head = net.parse_request_head(request)?
  while head == null { request = bytes.concat([request, connection.recv(4096, timeout: 5s)?]); head = net.parse_request_head(request)? }
  guard head != null else { fail "missing request" }
  head.target
}

test native_retries_transient_responses_with_same_window {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let options = ["native", "series", "--family", "rss_bytes", "--origin", origin, "--json"]
  let commands = [process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @options], env: {STATSCTL_TARGET: "node"}), process.command_argv("node", ["node", "--experimental-strip-types", "../../cloudflare/src/cli/statsctl.ts", @options], env: {STATSCTL_TARGET: "node"})]
  var results: List[Str] = []
  for command in commands {
    let child = process.spawn_duplex(command, lifetime: 10s)?
    var first = ""
    for i in range(3) {
      let connection = listener.accept(timeout: 5s)?
      let path = request_path(connection)?
      assert path.starts_with("/api/observe/stats-infra/metrics/native?family=rss_bytes&from=")
      if i == 0 { first = path } else { assert path == first }
      let body = if i < 2 { "{}" } else { """{"family":"rss_bytes","fromMs":0,"toMs":1,"identities":[],"points":[]}""" }
      let code = if i < 2 { 503 } else { 200 }
      let response = f"HTTP/1.1 {code} fixture\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
      connection.send(bytes.from_text(response), timeout: 5s)
      connection.close()
    }
    var output = b""
    while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
    while let _ = child.read_stderr(65536, timeout: 5s)? {}
    results += [json.encode(json.decode(output as Str)?.require(Map[Any])?.set("generatedAtMs", 0))?]
    assert (wait child?).ok
  }
  assert results[0] == results[1]
}

test native_interruption_cancels_active_read { |ctx|
  let work = test.temp_dir(ctx, name: "native-signal")?
  for signal in ["INT", "TERM"] {
    let listener = net.listen("127.0.0.1", 0)?
    let origin = f"http://127.0.0.1:{listener.port}"
    let out = work / f"{signal}.out"
    let err = work / f"{signal}.err"
    let command = process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", "native", "series", "--family", "rss_bytes", "--origin", origin, "--json"], env: {STATSCTL_TARGET: "node"}, stdout: out, stderr: err)
    let child = spawn command ?
    var reaped = false
    defer { if !reaped { child.cancel(signal: "KILL", kill_after: 0ms) } }
    let connection = listener.accept(timeout: 5s)?
    defer connection.close()
    assert request_path(connection)?.starts_with("/api/observe/stats-infra/metrics/native?family=rss_bytes&from=")
    process.kill(child.pid, signal:)
    guard let result = process.wait_timeout([child], 3s)? else { fail f"still waiting after SIG{signal}" }
    reaped = true
    let number = if signal == "INT" { 2 } else { 15 }
    assert result.status.signaled() and result.status.signal_number()? == number, err.read_text()?
    assert out.read_text()? == "" and err.read_text()? == "interrupted\n"
    assert listener.accept(timeout: 20ms) is Err(.Timeout)
  }
}
