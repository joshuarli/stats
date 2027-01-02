use probes
use targets

const SERVER = r"""
let listener = net.listen("127.0.0.1", 0)?
print $listener.port
io.flush_stdout()?
let big = "z".repeat(100000)?
loop {
  let connection = match listener.accept(timeout: 30s) {
    Ok(value) => value,
    Err(_) => { break },
  }
  var buffer = b""
  var head = net.parse_request_head(buffer)?
  while head == null {
    let part = connection.recv(4096, timeout: 5s)?
    if part.is_empty() { break }
    buffer = bytes.concat([buffer, part])
    head = net.parse_request_head(buffer)?
  }
  guard let parsed = head else { let _ = connection.close(); continue }
  let target = parsed.target
  if target == "/blob" {
    let head_text = f"HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: {big.byte_len()}\r\netag: \"v1\"\r\nConnection: close\r\n\r\n"
    let _ = connection.send(bytes.concat([bytes.from_text(head_text), bytes.from_text(big)]), timeout: 5s)
  } else if target == "/chunked" {
    let head_text = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nTransfer-Encoding: chunked\r\netag: W/\"x\"\r\nConnection: close\r\n\r\n"
    let part1 = "hello "
    let part2 = "world\n"
    let body = f"6\r\n{part1}\r\n6\r\n{part2}\r\n0\r\n\r\n"
    let _ = connection.send(bytes.concat([bytes.from_text(head_text), bytes.from_text(body)]), timeout: 5s)
  } else if target == "/truncated" {
    let head_text = f"HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: {big.byte_len()}\r\nConnection: close\r\n\r\n"
    let _ = connection.send(bytes.concat([bytes.from_text(head_text), bytes.from_text(big[0..1000])]), timeout: 5s)
  } else if target == "/missing" {
    let body = "missing"
    let head_text = f"HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n"
    let _ = connection.send(bytes.concat([bytes.from_text(head_text), bytes.from_text(body)]), timeout: 5s)
  } else if target == "/health-ok" {
    let body = "{\"service\":\"stats\",\"status\":\"ok\",\"checks\":{}}"
    let head_text = f"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n"
    let _ = connection.send(bytes.concat([bytes.from_text(head_text), bytes.from_text(body)]), timeout: 5s)
  } else if target == "/health-degraded" {
    let body = "{\"service\":\"stats\",\"status\":\"degraded\",\"checks\":{}}"
    let head_text = f"HTTP/1.1 200 OK\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n"
    let _ = connection.send(bytes.concat([bytes.from_text(head_text), bytes.from_text(body)]), timeout: 5s)
  } else if target == "/health-wrong" {
    let body = "{\"service\":\"other\",\"status\":\"ok\",\"checks\":{}}"
    let head_text = f"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n"
    let _ = connection.send(bytes.concat([bytes.from_text(head_text), bytes.from_text(body)]), timeout: 5s)
  } else if target == "/health-redirect" {
    let head_text = "HTTP/1.1 302 Found\r\nLocation: /health-ok\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
    let _ = connection.send(bytes.from_text(head_text), timeout: 5s)
  } else if target == "/health-text" {
    let body = "{\"service\":\"stats\",\"status\":\"ok\",\"checks\":{}}"
    let head_text = f"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n"
    let _ = connection.send(bytes.concat([bytes.from_text(head_text), bytes.from_text(body)]), timeout: 5s)
  } else if target == "/http-ok" {
    let _ = connection.send(bytes.from_text("HTTP/1.1 204 No Content\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"), timeout: 5s)
  } else if target == "/http-redirect" {
    let _ = connection.send(bytes.from_text("HTTP/1.1 302 Found\r\nLocation: /http-ok\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"), timeout: 5s)
  } else if target == "/http-fail" {
    let _ = connection.send(bytes.from_text("HTTP/1.1 503 Service Unavailable\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"), timeout: 5s)
  } else {
    let _ = connection.send(bytes.from_text("HTTP/1.1 404 Not Found\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"), timeout: 5s)
  }
  let _ = connection.close()
}
"""

test content_and_probe_paths [fs, process, time, net, error] { |ctx|
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  let server_path = dir / "server.xsh"
  server_path.write(SERVER)
  let runtime = process.which("xsh")?
  let server = process.spawn_duplex(process.command_argv(runtime, [runtime, server_path]), lifetime: 30s)?
  defer { server.cancel(signal: "TERM", kill_after: 1s) }
  guard let port_line = server.read_stdout_line(128, timeout: 5s)? else { fail "server did not start" }
  let port = port_line as Str as Int
  let big = "z".repeat(100000)?
  let sha256 = hash.sha256(bytes.from_text(big)).hex()
  let blob = targets.ContentTarget(name: "x", url: f"http://origin.test:{port}/blob", path: .Direct, resolve: "127.0.0.1", sha256: sha256, intervalS: null)
  let good = probes.content_check(blob, 5s)?
  assert good.get("ok")?.require(Bool)? == true
  assert good.get("bytes")?.require(Int)? == 100000
  assert good.get("sha256")?.require(Str)? == sha256
  assert good.get("path")?.require(Str)? == "direct"
  assert good.get("complete")?.require(Bool)? == true
  assert good.get("digestOk")?.require(Bool)? == true
  assert good.get("etag")?.require(Str)? == "\"v1\""
  let wrong = targets.ContentTarget(name: "x", url: f"http://origin.test:{port}/blob", path: .Direct, resolve: "127.0.0.1", sha256: "0".repeat(64)?, intervalS: null)
  let bad_digest = probes.content_check(wrong, 5s)?
  assert bad_digest.get("ok")?.require(Bool)? == false and bad_digest.get("digestOk")?.require(Bool)? == false
  let chunked = targets.ContentTarget(name: "x", url: f"http://origin.test:{port}/chunked", path: .Direct, resolve: "127.0.0.1", sha256: hash.sha256(bytes.from_text("hello world\n")).hex(), intervalS: null)
  let chunked_result = probes.content_check(chunked, 5s)?
  assert chunked_result.get("ok")?.require(Bool)? == true
  assert chunked_result.get("bytes")?.require(Int)? == 12
  assert chunked_result.get("etag")?.require(Str)? == "W/\"x\""
  let truncated = targets.ContentTarget(name: "x", url: f"http://origin.test:{port}/truncated", path: .Direct, resolve: "127.0.0.1", sha256: null, intervalS: null)
  let truncated_result = probes.content_check(truncated, 5s)?
  assert truncated_result.get("ok")?.require(Bool)? == false
  assert truncated_result.get("error")?.require(Str)? == "aborted"
  assert truncated_result.get("bytes")?.require(Int)? == 1000
  # Re-run server for remaining routes because truncated server exits after that request.
  let missing = targets.ContentTarget(name: "x", url: f"http://origin.test:{port}/missing", path: .Direct, resolve: "127.0.0.1", sha256: null, intervalS: null)
  let missing_result = probes.content_check(missing, 5s)?
  assert missing_result.get("ok")?.require(Bool)? == false
  assert missing_result.get("status")?.require(Int)? == 404
  let other_resolve = targets.ContentTarget(name: "x", url: f"http://origin.test:{port}/blob", path: .Direct, resolve: "127.0.0.2", sha256: null, intervalS: null)
  assert probes.content_check(other_resolve, 500ms)?.get("ok")?.require(Bool)? == false
  assert probes.health_check(f"http://127.0.0.1:{port}/health-ok")?.ok == true
  assert probes.health_check(f"http://127.0.0.1:{port}/health-degraded")?.ok == true
  assert probes.health_check(f"http://127.0.0.1:{port}/health-wrong")?.ok == false
  assert probes.health_check(f"http://127.0.0.1:{port}/health-redirect")?.ok == false
  assert probes.health_check(f"http://127.0.0.1:{port}/health-text")?.ok == false
  assert probes.http_check(f"http://127.0.0.1:{port}/http-ok")?.ok == true
  assert probes.http_check(f"http://127.0.0.1:{port}/http-redirect")?.ok == false
  assert probes.http_check(f"http://127.0.0.1:{port}/http-fail")?.ok == false
  assert probes.tcp_check("127.0.0.1", port, timeout: 1s)?.ok == true
  assert probes.tcp_check("127.0.0.1", 1, timeout: 200ms)?.ok == false
}
