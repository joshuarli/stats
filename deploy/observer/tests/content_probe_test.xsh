use probes
use targets

# Error codes and timeout behavior were recorded once from observer.mjs
# contentCheck under Node 26.13.1 at revision c7a90118; this test uses only XSH.
const SERVER = r"""
let listener = net.listen("127.0.0.1", 0)?
print $listener.port
io.flush_stdout()?
loop {
  let connection = match listener.accept(timeout: 30s) {
    Ok(value) => value,
    Err(_) => { break },
  }
  var buffer = b""
  var head = net.parse_request_head(buffer)?
  while head == null {
    let part = connection.recv(4096, timeout: 2s)?
    if part.is_empty() { break }
    buffer = bytes.concat([buffer, part])
    head = net.parse_request_head(buffer)?
  }
  guard let parsed = head else { let _ = connection.close(); continue }
  let target = parsed.target
  if target == "/hints" {
    let wire = "HTTP/1.1 103 Early Hints\r\nLink: a\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
    let _ = connection.send(bytes.from_text(wire), timeout: 2s)
  } else if target == "/drip" {
    let _ = connection.send(bytes.from_text("HTTP/1.1 200 OK\r\nContent-Length: 10\r\nConnection: close\r\n\r\n"), timeout: 2s)
    for _ in range(10) {
      time.sleep(80ms)
      let _ = connection.send(bytes.from_text("x"), timeout: 2s)
    }
  } else if target == "/hang" {
    time.sleep(5s)
  } else if target == "/hugecl" {
    let _ = connection.send(bytes.from_text("HTTP/1.1 200 OK\r\nContent-Length: 99999999999999999999\r\n\r\nok"), timeout: 2s)
  } else if target == "/chunkover" {
    let _ = connection.send(bytes.from_text("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nFFFFFFFFFFFFFFFFFFFF\r\nok"), timeout: 2s)
  } else if target == "/short" {
    let _ = connection.send(bytes.from_text("HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nok"), timeout: 2s)
  } else if target == "/chunktrail" {
    let _ = connection.send(bytes.from_text("HTTP/1.1 103 Early Hints\r\nLink: a\r\n\r\nHTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n2\r\nok\r\n0\r\n\r\n"), timeout: 2s)
  } else if target == "/http-hints" {
    let _ = connection.send(bytes.from_text("HTTP/1.1 103 Early Hints\r\nLink: a\r\n\r\nHTTP/1.1 204 No Content\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"), timeout: 2s)
  } else if target == "/health-hints" {
    let body = "{\"service\":\"stats\",\"status\":\"ok\",\"checks\":{}}"
    let wire = f"HTTP/1.1 103 Early Hints\r\nLink: a\r\n\r\nHTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
    let _ = connection.send(bytes.from_text(wire), timeout: 2s)
  }
  let _ = connection.close()
}
"""
const RESET_SERVER = r"""
let listener = net.listen("127.0.0.1", 0)?
print $listener.port
io.flush_stdout()?
loop {
  let connection = match listener.accept(timeout: 30s) { Ok(value) => value, Err(_) => { break } }
  let _ = connection.close()
}
"""

proc target(path: Str, port: Int) -> Result[targets.ContentTarget, Error] {
  Ok(targets.ContentTarget(name: "t", url: f"http://origin.test:{port}{path}", path: .Direct, resolve: "127.0.0.1", sha256: null, intervalS: null))
}

test content_failures_are_records_and_timeout_is_inactivity {
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  let script = dir / "server.xsh"
  script.write(SERVER)
  let runtime = process.which("xsh")?
  let server = process.spawn_duplex(process.command_argv(runtime, [runtime, script]), lifetime: 40s)?
  defer { server.cancel(signal: "TERM", kill_after: 1s) }
  guard let line = server.read_stdout_line(128, timeout: 10s)? else { fail "content server did not start" }
  let port = line as Str as Int
  let hints = probes.content_check(target("/hints", port)?, 2s)?
  assert hints.get("ok")?.require(Bool)? == true and hints.get("status")?.require(Int)? == 200
  let chunk_trail = probes.content_check(target("/chunktrail", port)?, 2s)?
  assert chunk_trail.get("ok")?.require(Bool)? == true and chunk_trail.get("bytes")?.require(Int)? == 2
  assert probes.http_check(f"http://127.0.0.1:{port}/http-hints")?.ok == true
  assert probes.health_check(f"http://127.0.0.1:{port}/health-hints")?.ok == true
  let drip = probes.content_check(target("/drip", port)?, 500ms)?
  assert drip.get("ok")?.require(Bool)? == true and drip.get("bytes")?.require(Int)? == 10
  let short = probes.content_check(target("/short", port)?, 2s)?
  assert short.get("ok")?.require(Bool)? == false and short.get("error")?.require(Str)? == "aborted" and short.get("bytes")?.require(Int)? == 2
  let huge = probes.content_check(target("/hugecl", port)?, 2s)?
  assert huge.get("ok")?.require(Bool)? == false and huge.get("error")?.require(Str)? == "HPE_INVALID_CONTENT_LENGTH"
  let chunk = probes.content_check(target("/chunkover", port)?, 2s)?
  assert chunk.get("ok")?.require(Bool)? == false and chunk.get("error")?.require(Str)? == "HPE_INVALID_CHUNK_SIZE"
  let hang = probes.content_check(target("/hang", port)?, 300ms)?
  assert hang.get("ok")?.require(Bool)? == false and hang.get("error")?.require(Str)? == "ETIMEDOUT"
  let refused = probes.content_check(targets.ContentTarget(name: "t", url: "http://origin.test:1/x", path: .Direct, resolve: "127.0.0.1", sha256: null, intervalS: null), 500ms)?
  assert refused.get("ok")?.require(Bool)? == false and refused.get("error")?.require(Str)? == "ECONNREFUSED"
  let reset_root = fs.tempdir_in(p".work/tmp")?
  let reset_dir = reset_root.host_path()?
  let reset_script = reset_dir / "reset.xsh"
  reset_script.write(RESET_SERVER)
  let reset_server = process.spawn_duplex(process.command_argv(runtime, [runtime, reset_script]), lifetime: 40s)?
  defer { reset_server.cancel(signal: "TERM", kill_after: 1s) }
  guard let reset_line = reset_server.read_stdout_line(128, timeout: 10s)? else { fail "reset server did not start" }
  let reset_port = reset_line as Str as Int
  let reset = probes.content_check(target("/x", reset_port)?, 2s)?
  assert reset.get("ok")?.require(Bool)? == false and reset.get("error")?.require(Str)? == "ECONNRESET"
}

const SLOW_SERVER = r"""
let listener = net.listen("127.0.0.1", 0)?
print $listener.port
io.flush_stdout()?
loop {
  let connection = match listener.accept(timeout: 30s) { Ok(value) => value, Err(_) => { break } }
  let _ = connection.recv(4096, timeout: 2s)
  time.sleep(1500ms)
  let wire = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
  let _ = connection.send(bytes.from_text(wire), timeout: 2s)
  let _ = connection.close()
}
"""
const FAST_SERVER = r"""
let log_path = fp"{args[0]}"
let listener = net.listen("127.0.0.1", 0)?
print $listener.port
io.flush_stdout()?
loop {
  let connection = match listener.accept(timeout: 30s) { Ok(value) => value, Err(_) => { break } }
  let _ = connection.recv(4096, timeout: 2s)
  let previous = if log_path.exists()? { log_path.read_text()? } else { "" }
  log_path.write(previous + "x\n")
  let wire = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
  let _ = connection.send(bytes.from_text(wire), timeout: 2s)
  let _ = connection.close()
}
"""

test content_results_are_written_and_scheduled_as_each_target_finishes {
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  let runtime = process.which("xsh")?
  let slow_script = dir / "slow.xsh"
  slow_script.write(SLOW_SERVER)
  let slow_server = process.spawn_duplex(process.command_argv(runtime, [runtime, slow_script]), lifetime: 30s)?
  defer { slow_server.cancel(signal: "TERM", kill_after: 1s) }
  guard let slow_line = slow_server.read_stdout_line(128, timeout: 10s)? else { fail "slow server did not start" }
  let slow_port = slow_line as Str as Int
  let fast_log = dir / "fast.log"
  let fast_script = dir / "fast.xsh"
  fast_script.write(FAST_SERVER)
  let fast_server = process.spawn_duplex(process.command_argv(runtime, [runtime, fast_script, fast_log]), lifetime: 30s)?
  defer { fast_server.cancel(signal: "TERM", kill_after: 1s) }
  guard let fast_line = fast_server.read_stdout_line(128, timeout: 10s)? else { fail "fast server did not start" }
  let fast_port = fast_line as Str as Int
  let targets_file = dir / "targets.json"
  let slow_target = f"{{\"name\":\"slow\",\"path\":\"direct\",\"resolve\":\"127.0.0.1\",\"url\":\"http://origin.test:{slow_port}/slow\"}}"
  let fast_target = f"{{\"name\":\"fast\",\"path\":\"direct\",\"resolve\":\"127.0.0.1\",\"url\":\"http://origin.test:{fast_port}/fast\",\"intervalS\":1}}"
  targets_file.write(f"[{slow_target},{fast_target}]")
  let state = dir / "state"
  let candidate = dir / "candidate"
  candidate.mkdir()
  let observer_script = dir / "observer-copy"
  observer_script.mkdir()
  for entry in fs.children(p"deploy/observer")? {
    if entry.kind == "file" and entry.name.ends_with(".xsh") and entry.name != "deploy.xsh" {
      entry.path.copy(to: observer_script / entry.name)
    }
  }
  for name in ["check_hosts.xsh", "service_check.xsh", "service_incident.xsh", "services.xsh", "display.xsh"] {
    (p"packages/xsh-statsctl" / name).copy(to: observer_script / name)
  }
  let command = process.command_argv(runtime, [runtime, observer_script / "observer.xsh", "--state-dir", state, "--candidate-dir", candidate,
    "--hosts", "alpha", "--health", "http://127.0.0.1:1/health", "--interval-s", "60",
    "--content-file", targets_file, "--content-interval-s", "10"], env: {STATS_URL: "http://127.0.0.1:1"})
  let observer = process.spawn_duplex(command, lifetime: 30s)?
  defer { observer.cancel(signal: "TERM", kill_after: 1s) }
  let started = time.now()
  while time.now() - started < 1000 {
    if (state / "content.jsonl").exists()? { break }
    time.sleep(25ms)
  }
  time.sleep(100ms)
  let early_text = if (state / "content.jsonl").exists()? { (state / "content.jsonl").read_text()? } else { "" }
  assert early_text != ""
  assert "\"condition\":\"fast\"" in early_text
  assert "\"condition\":\"slow\"" not in early_text
  while time.now() - started < 2200 {
    let count = if fast_log.exists()? {
      let lines = fast_log.read_lines()?
      lines.len()
    } else { 0 }
    if count >= 2 { break }
    time.sleep(25ms)
  }
  let fast_count = if fast_log.exists()? {
    let lines = fast_log.read_lines()?
    lines.len()
  } else { 0 }
  assert fast_count >= 2, f"fast target was only checked {fast_count} times by 2.2s"
}

const TLS_GARBAGE_SERVER = r"""
let listener = net.listen("127.0.0.1", 0)?
print $listener.port
io.flush_stdout()?
loop {
  let connection = match listener.accept(timeout: 30s) { Ok(value) => value, Err(_) => { break } }
  let _ = connection.send(bytes.from_text("garbage"), timeout: 2s)
  time.sleep(300ms)
  let _ = connection.close()
}
"""
const BIG_SERVER = r"""
let listener = net.listen("127.0.0.1", 0)?
print $listener.port
io.flush_stdout()?
let chunk = bytes.zero(65536)?
let connection = listener.accept(timeout: 30s)?
let _ = connection.recv(4096, timeout: 2s)
let head = "HTTP/1.1 200 OK\r\nContent-Length: 16777217\r\nConnection: close\r\n\r\n"
let _ = connection.send(bytes.from_text(head), timeout: 2s)
var sent = 0
for _ in range(258) {
  match connection.send(chunk, timeout: 5s) {
    Ok(_) => { sent += 1 },
    Err(_) => { break },
  }
}
let _ = connection.close()
time.sleep(100ms)
"""

test tls_garbage_and_oversize_body_are_failure_records {
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  let runtime = process.which("xsh")?
  let tls_script = dir / "tls.xsh"
  tls_script.write(TLS_GARBAGE_SERVER)
  let tls_server = process.spawn_duplex(process.command_argv(runtime, [runtime, tls_script]), lifetime: 30s)?
  defer { tls_server.cancel(signal: "TERM", kill_after: 1s) }
  guard let tls_line = tls_server.read_stdout_line(128, timeout: 10s)? else { fail "tls server did not start" }
  let tls_port = tls_line as Str as Int
  let https_target = targets.ContentTarget(name: "t", url: f"https://origin.test:{tls_port}/x", path: .Direct, resolve: "127.0.0.1", sha256: null, intervalS: null)
  let tls_result = probes.content_check(https_target, 2s)?
  assert tls_result.get("ok")?.require(Bool)? == false
  assert tls_result.get("error")?.require(Str)? == "EPROTO"
  let big_script = dir / "big.xsh"
  big_script.write(BIG_SERVER)
  let big_server = process.spawn_duplex(process.command_argv(runtime, [runtime, big_script]), lifetime: 40s)?
  defer { big_server.cancel(signal: "TERM", kill_after: 1s) }
  guard let big_line = big_server.read_stdout_line(128, timeout: 10s)? else { fail "big server did not start" }
  let big_port = big_line as Str as Int
  let big_target = targets.ContentTarget(name: "t", url: f"http://origin.test:{big_port}/x", path: .Direct, resolve: "127.0.0.1", sha256: null, intervalS: null)
  let big_result = probes.content_check(big_target, 20s)?
  assert big_result.get("ok")?.require(Bool)? == false
  assert big_result.get("error")?.require(Str)? == "ERR_BODY_TOO_LARGE"
}
