use fixture
use http
use routes
use transport

type Pair = {client: TcpConnection, server: TcpConnection}

proc pair() -> Result[Pair] {
  let listener = net.listen("127.0.0.1", 0)?
  let client = net.connect("127.0.0.1", listener.port, timeout: 2s)?
  let server = listener.accept(timeout: 2s)?
  Ok(Pair(client:, server:))
}

proc parse_request(server: TcpConnection, limit = http.MAX_BODY, deadline_ns = 5000000000) -> Result[http.Request, Error] {
  let started = time.monotonic()?
  let wire = http.Wire(tcp: server, fd: -1)
  let pending = http.read_head(wire, started + deadline_ns, started + deadline_ns)?
  http.read_body(wire, pending, limit, started + deadline_ns)
}

proc rejected(request: Bytes) -> Result[Bool, Error] {
  let sockets = pair()?
  sockets.client.send(request, timeout: 2s)
  sockets.client.shutdown(how: .Write)
  Ok(parse_request(sockets.server) is Err(_))
}

proc body_too_large(request: Bytes) -> Result[Bool, Error] {
  let sockets = pair()?
  sockets.client.send(request, timeout: 2s)
  sockets.client.shutdown(how: .Write)
  let parsed = parse_request(sockets.server)?
  Ok(parsed.too_large)
}

proc spawn_script(root: FsRoot, name: Str, source: Str, port: Int) -> Result[ProcessHandle, Error] {
  let path = root.host_path()? / name
  path.write(source)
  let xsh = process.which("xsh")?
  var environment: Map[Bytes] = {}
  environment["PATH"] = bytes.from_text(e"PATH" ?? "")
  environment["TMPDIR"] = bytes.from_text(e"TMPDIR" ?? ".work/tmp")
  environment["HOME"] = bytes.from_text(e"HOME" ?? "")
  environment["XDG_CACHE_HOME"] = bytes.from_text(e"HOME" ?? "")
  spawn process.command_argv(xsh, [xsh.display(), path.display(), f"{port}"], env_clear: true, env: environment) ?
}

test binary_request_and_response {
  let sockets = pair()?
  let body = b"\x00\xff\x0d\x0a"
  sockets.client.send(bytes.concat([b"POST /ingest?x=1 HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer secret\r\nContent-Type: application/octet-stream\r\nContent-Encoding: identity\r\nContent-Length: 4\r\n\r\n", body]), timeout: 2s)
  let request = parse_request(sockets.server)?
  assert request.method == "POST"
  assert request.target == "/ingest?x=1"
  assert http.header(request, "authorization") == "Bearer secret"
  assert http.header(request, "content-type") == "application/octet-stream"
  assert http.header(request, "content-encoding") == "identity"
  assert request.body == body
  http.write_response(http.Wire(tcp: sockets.server, fd: -1), http.Response(status: 200, media: "application/octet-stream", body:, headers: []), "POST")?
  let expected = bytes.concat([b"HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: 4\r\nConnection: close\r\n\r\n", body])
  var reply = b""
  while reply.len() < expected.len() {
    let part = sockets.client.recv(expected.len() - reply.len(), timeout: 2s)?
    fail "incomplete response" when part.is_empty()
    reply = bytes.concat([reply, part])
  }
  assert reply == expected
}

test rejects_ambiguous_and_incomplete_requests {
  assert rejected(b"POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 1\r\nContent-Length: 1\r\n\r\na")?
  assert rejected(b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nContent-Length: 0\r\n\r\n")?
  assert body_too_large(b"POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 65537\r\n\r\n")?
  assert rejected(b"POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\n\r\na")?
  assert rejected(b"POST / HTTP/1.1\r\nHost: x\r\nContent-Length: -1\r\n\r\n")?
  assert rejected(b"GET / HTTP/1.1\r\nHost: x\r\nAuthorization: a\r\nAuthorization: b\r\n\r\n")?
  assert rejected(b"GET / HTTP/1.1\r\n\r\n")?
  assert rejected(b"GET / HTTP/1.0\r\nHost: x\r\n\r\n")?
}

test accepts_limit_and_rejects_large_head {
  let sockets = pair()?
  let body = b"z".repeat(65536)?
  sockets.client.send(bytes.concat([b"POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 65536\r\n\r\n", body]), timeout: 2s)
  assert parse_request(sockets.server)?.body == body
  let oversized = bytes.concat([b"GET / HTTP/1.1\r\nHost: x\r\nX: ", b"x".repeat(16384)?, b"\r\n\r\n"])
  assert rejected(oversized)?
}

test incomplete_request_expires {
  let sockets = pair()?
  sockets.client.send(b"POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 1\r\n\r\n", timeout: 2s)
  assert parse_request(sockets.server) is Err(_)
}

test gateway_headers_are_separate_and_cannot_repeat {
  let sockets = pair()?
  sockets.client.send(b"GET / HTTP/1.1\r\nHost: x\r\nStats-Gateway-Secret: shared\r\nStats-Tailnet-Identity: user:person\r\n\r\n", timeout: 2s)
  let request = parse_request(sockets.server)?
  assert http.header(request, "stats-gateway-secret") == "shared"
  assert http.header(request, "stats-tailnet-identity") == "user:person"
  assert rejected(b"GET / HTTP/1.1\r\nHost: x\r\nStats-Gateway-Secret: shared\r\nstats-gateway-secret: shared\r\nStats-Tailnet-Identity: user:person\r\n\r\n")?
  assert rejected(b"GET / HTTP/1.1\r\nHost: x\r\nStats-Gateway-Secret: shared\r\nStats-Tailnet-Identity: user:person\r\nstats-tailnet-identity: user:person\r\n\r\n")?
}

test oversized_length_has_typed_error {
  for declared in ["65537", "999999999999999999999999999999"] {
    let request = f"POST / HTTP/1.1\r\nHost: x\r\nContent-Length: {declared}\r\n\r\n"
    assert body_too_large(bytes.from_text(request))?
  }
}

# Delayed writes force the reader to cross socket boundaries within framing and data.
test streamed_chunks_split_across_receives {
  let listener = net.listen("127.0.0.1", 0)?
  let port = listener.port
  with root = fs.tempdir_in(p".work/tmp")? {
    let script = r"""cli main(port: Int) {
  let connection = net.connect("127.0.0.1", port, timeout: 5s)?
  let parts: List[Bytes] = [b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: ChUnKeD\r\n\r\n", b"4;foo=\"a", b"\"\r", b"\nS", b"TB2\r", b"\n2\r\n", b"\x00", b"x\r\n0\r\nX-Note: yes\r", b"\n\r\n"]
  for part in parts {
    connection.send(part, timeout: 5s)?
    time.sleep(30ms)?
  }
  connection.close()
}
"""
    let child = spawn_script(root, "streamed.xsh", script, port)?
    let server = listener.accept(timeout: 5s)?
    let request = parse_request(server)?
    assert request.body == b"STB2\x00x"
    server.close()
    let status = wait child?
    assert status.ok
  }
}

test chunked_limit_and_framing_rejections {
  let sockets = pair()?
  let body = b"z".repeat(65536)?
  sockets.client.send(bytes.concat([b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n10000\r\n", body, b"\r\n0\r\n\r\n"]), timeout: 2s)
  assert parse_request(sockets.server)?.body == body
  for request in [
    b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
    b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: gzip, chunked\r\n\r\n0\r\n\r\n",
    b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: gzip\r\n\r\n",
    b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nContent-Length: 65537\r\n\r\n",
    b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n2\r\na",
    b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n1\r\na\r\n",
    b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n",
    b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n1\r\naXX0\r\n\r\n",
    b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\ng\r\n",
    b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n1;bad=\r\na\r\n0\r\n\r\n",
    b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n0\r\nContent-Length: 0\r\n\r\n",
    b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n bad: folded\r\n\r\n",
  ] { assert rejected(request)? }
  # The production HTTP reader leaves bytes after a complete chunked body for the next request.
  let trailing = pair()?
  trailing.client.send(b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\nextra", timeout: 2s)
  trailing.client.shutdown(how: .Write)
  assert parse_request(trailing.server)?.body == b""
  let long_line = bytes.concat([b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n1;", b"x".repeat(16384)?, b"\r\n"])
  assert rejected(long_line)?
  let many_chunks = bytes.concat([b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n", b"1\r\nx\r\n".repeat(3300)?, b"0\r\n\r\n"])
  assert rejected(many_chunks)?
}

test chunked_incomplete_expires {
  let sockets = pair()?
  sockets.client.send(b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n1\r\na\r\n", timeout: 2s)
  assert parse_request(sockets.server) is Err(_)
}

proc framing_status(request: Bytes) -> Result[Int, Error] {
  let sockets = pair()?
  sockets.client.send(request, timeout: 2s)
  sockets.client.shutdown(how: .Write)
  let parsed = match parse_request(sockets.server) {
    Ok(value) => value
    Err(_) => { return Ok(400) }
  }
  let inner = transport.Request(method: parsed.method, target: parsed.target, authorization: http.header(parsed, "authorization"), content_type: http.header(parsed, "content-type"), encoding: http.header(parsed, "content-encoding"), gateway_secret: null, tailnet_identity: null, body: parsed.body, content_length: if parsed.too_large { http.MAX_BODY + 1 } else { parsed.body.len() })
  with db = sqlite.memory()? {
    let response = routes.handle(inner, db, null, clock_now)?
    response.status
  }
}

proc clock_now() -> Int { fixture.NOW }

test oversized_framing_is_http_413 {
  let authorization = f"Authorization: Bearer {fixture.TOKEN}\r\nContent-Type: application/vnd.stats.ingest.v2\r\n"
  let declared = bytes.from_text(f"POST /ingest/v2/batches HTTP/1.1\r\nHost: x\r\n{authorization}Content-Length: 65537\r\n\r\n")
  let chunked = bytes.from_text(f"POST /ingest/v2/batches HTTP/1.1\r\nHost: x\r\n{authorization}Transfer-Encoding: chunked\r\n\r\n10001\r\n")
  let overflow = bytes.from_text(f"POST /ingest/v2/batches HTTP/1.1\r\nHost: x\r\n{authorization}Transfer-Encoding: chunked\r\n\r\nfffffffffffffffffffffffff\r\n")
  for request in [declared, chunked, overflow] {
    assert framing_status(request)? == 413
  }
  let ambiguous = bytes.from_text(f"POST /ingest/v2/batches HTTP/1.1\r\nHost: x\r\n{authorization}Content-Length: 65537\r\nTransfer-Encoding: chunked\r\n\r\n")
  assert framing_status(ambiguous)? == 400
  let truncated = bytes.from_text(f"POST /ingest/v2/batches HTTP/1.1\r\nHost: x\r\n{authorization}Transfer-Encoding: chunked\r\n\r\n1\r\na")
  let unsupported = bytes.from_text(f"POST /ingest/v2/batches HTTP/1.1\r\nHost: x\r\n{authorization}Transfer-Encoding: gzip\r\n\r\n")
  assert framing_status(truncated)? == 400
  assert framing_status(unsupported)? == 400
  let accumulated = bytes.concat([bytes.from_text(f"POST /ingest/v2/batches HTTP/1.1\r\nHost: x\r\n{authorization}Transfer-Encoding: chunked\r\n\r\n10000\r\n"), b"z".repeat(65536)?, b"\r\n1\r\n"])
  assert framing_status(accumulated)? == 413
}

# Exercise the actual STB2 receiver, not just the transport decoder.
test chunked_stb2_reaches_receiver_and_matches_ack {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let frame = p"fixtures/v2/frames/linux-normal.stb2".read_bytes()?
    let sockets = pair()?
    let header = f"POST /ingest/v2/batches HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {fixture.TOKEN}\r\nContent-Type: application/vnd.stats.ingest.v2\r\nTransfer-Encoding: chunked\r\n\r\n"
    var pieces = [bytes.from_text(header), b"4\r\n", frame[..4], b"\r\n"]
    for i in range(4, frame.len()) { pieces += [b"1\r\n", frame[i..i + 1], b"\r\n"] }
    pieces += [b"0\r\n\r\n"]
    sockets.client.send(bytes.concat(pieces), timeout: 2s)
    let request = parse_request(sockets.server)?
    let inner = transport.Request(method: request.method, target: request.target, authorization: http.header(request, "authorization"), content_type: http.header(request, "content-type"), encoding: http.header(request, "content-encoding"), gateway_secret: null, tailnet_identity: null, body: request.body, content_length: request.body.len())
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let response = routes.handle(inner, db, null, clock_now)?
      assert response.status == 200
      assert response.body == b"STA2\x02\x02\x00\x00"
    }
    sockets.server.close()
  }
}

# A peer making progress must not restart the five-second request deadline.
test chunk_progress_does_not_reset_deadline {
  let listener = net.listen("127.0.0.1", 0)?
  let port = listener.port
  with root = fs.tempdir_in(p".work/tmp")? {
    let script = r"""cli main(port: Int) {
  let connection = net.connect("127.0.0.1", port, timeout: 5s)?
  connection.send(b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n", timeout: 5s)?
  for _ in range(4) {
    time.sleep(900ms)?
    connection.send(b"1\r\na\r\n", timeout: 5s)?
  }
  let _ = connection.recv(1, timeout: 10s)?
  connection.close()
}
"""
    let child = spawn_script(root, "progress.xsh", script, port)?
    let server = listener.accept(timeout: 5s)?
    let start = time.monotonic()?
    assert parse_request(server) is Err(_)
    let elapsed = time.monotonic()? - start
    server.close()
    let status = wait child?
    assert status.ok
    assert elapsed >= 4500000000
    assert elapsed < 6500000000
  }
}

test chunk_extensions_and_empty_body {
  let sockets = pair()?
  sockets.client.send(b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n1;foo=\"\xff\t\\\"x\"\r\na\r\n0;end=token\r\nX-Note: yes\r\n\r\n", timeout: 2s)
  assert parse_request(sockets.server)?.body == b"a"
  let empty = pair()?
  empty.client.send(b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", timeout: 2s)
  assert parse_request(empty.server)?.body == b""
}
