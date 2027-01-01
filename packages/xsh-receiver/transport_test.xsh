use fixture
use gateway
use receiver
use transport

type Pair = {client: TcpConnection, server: TcpConnection}

proc pair() -> Result[Pair] {
  let listener = net.listen("127.0.0.1", 0)?
  let client = net.connect("127.0.0.1", listener.port, timeout: 2s)?
  let server = listener.accept(timeout: 2s)?
  Ok(Pair(client:, server:))
}

proc rejected(request: Bytes) -> Result[Bool] {
  let sockets = pair()?
  sockets.client.send(request, timeout: 2s)
  sockets.client.shutdown(how: .Write)
  transport.read_request(sockets.server) is Err(_)
}

test binary_request_and_response {
  let sockets = pair()?
  let body = b"\x00\xff\x0d\x0a"
  sockets.client.send(bytes.concat([b"POST /ingest?x=1 HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer secret\r\nContent-Type: application/octet-stream\r\nContent-Encoding: identity\r\nContent-Length: 4\r\n\r\n", body]), timeout: 2s)
  let request = transport.read_request(sockets.server)?
  assert request.method == "POST"
  assert request.target == "/ingest?x=1"
  assert request.authorization == "Bearer secret"
  assert request.content_type == "application/octet-stream"
  assert request.encoding == "identity"
  assert request.body == body
  transport.respond(sockets.server, transport.Response(status: 200, media: "application/octet-stream", body:, retry_after_seconds: null))
  let expected = bytes.concat([b"HTTP/1.1 200 Response\r\nContent-Type: application/octet-stream\r\nContent-Length: 4\r\nConnection: close\r\n\r\n", body])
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
  assert rejected(b"POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 65537\r\n\r\n")?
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
  assert transport.read_request(sockets.server)?.body == body
  let oversized = bytes.concat([b"GET / HTTP/1.1\r\nHost: x\r\nX: ", b"x".repeat(16384)?, b"\r\n\r\n"])
  assert rejected(oversized)?
}

test incomplete_request_expires {
  let sockets = pair()?
  sockets.client.send(b"POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 1\r\n\r\n", timeout: 2s)
  assert transport.read_request(sockets.server) is Err(_)
}

test gateway_headers_are_separate_and_cannot_repeat {
  let sockets = pair()?
  sockets.client.send(b"GET / HTTP/1.1\r\nHost: x\r\nStats-Gateway-Secret: shared\r\nStats-Tailnet-Identity: user:person\r\n\r\n", timeout: 2s)
  let request = transport.read_request(sockets.server)?
  assert gateway.authorized(request, "shared")
  let host_only = pair()?
  host_only.client.send(b"GET / HTTP/1.1\r\nHost: x\r\nStats-Tailnet-Identity: user:person\r\nAuthorization: Bearer shared\r\n\r\n", timeout: 2s)
  assert !gateway.authorized(transport.read_request(host_only.server)?, "shared")
  assert rejected(b"GET / HTTP/1.1\r\nHost: x\r\nStats-Gateway-Secret: shared\r\nstats-gateway-secret: shared\r\nStats-Tailnet-Identity: user:person\r\n\r\n")?
  assert rejected(b"GET / HTTP/1.1\r\nHost: x\r\nStats-Gateway-Secret: shared\r\nStats-Tailnet-Identity: user:person\r\nstats-tailnet-identity: user:person\r\n\r\n")?
}

test oversized_length_has_typed_error {
  for declared in ["65537", "999999999999999999999999999999"] {
    let sockets = pair()?
    let request = f"POST / HTTP/1.1\r\nHost: x\r\nContent-Length: {declared}\r\n\r\n"
    sockets.client.send(bytes.from_text(request), timeout: 2s)
    assert transport.read_request(sockets.server) is Err(transport.TransportError.BodyTooLarge {..})
  }
}

# Delayed writes force the reader to cross socket boundaries within framing and data.
test streamed_chunks_split_across_receives {
  let listener = net.listen("127.0.0.1", 0)?
  let port = listener.port
  let script = "const n = require('node:net'); const s = n.connect(+process.argv[1], '127.0.0.1'); const parts = ['POST / HTTP/1.1\\r\\nHost: x\\r\\nTransfer-Encoding: ChUnKeD\\r\\n\\r\\n', '4;foo=\\\"a', '\\\"\\r', '\\nS', 'TB2\\r', '\\n2\\r\\n', '\\u0000', 'x\\r\\n0\\r\\nX-Note: yes\\r', '\\n\\r\\n']; s.on('connect', async () => { for (const p of parts) { s.write(p, 'latin1'); await new Promise(r => setTimeout(r, 30)); } s.end(); }); s.on('error', () => process.exit(1));"
  let child = spawn run node -e $script $port ?
  let server = listener.accept(timeout: 2s)?
  let request = transport.read_request(server)?
  assert request.body == b"STB2\x00x"
  server.close()
  let status = wait child?
  assert status.ok
}

test chunked_limit_and_framing_rejections {
  let sockets = pair()?
  let body = b"z".repeat(65536)?
  sockets.client.send(bytes.concat([b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n10000\r\n", body, b"\r\n0\r\n\r\n"]), timeout: 2s)
  assert transport.read_request(sockets.server)?.body == body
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
    b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\nextra",
  ] { assert rejected(request)? }
  let long_line = bytes.concat([b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n1;", b"x".repeat(16384)?, b"\r\n"])
  assert rejected(long_line)?
  let many_chunks = bytes.concat([b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n", b"1\r\nx\r\n".repeat(3300)?, b"0\r\n\r\n"])
  assert rejected(many_chunks)?
}

test chunked_incomplete_expires {
  let sockets = pair()?
  sockets.client.send(b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n1\r\na\r\n", timeout: 2s)
  assert transport.read_request(sockets.server) is Err(_)
}

# Framing errors are decided before the receiver touches the unused database.
proc framing_status(request: Bytes) -> Result[Bytes] {
  let sockets = pair()?
  sockets.client.send(request, timeout: 2s)
  sockets.client.shutdown(how: .Write)
  receiver.serve(sockets.server, p".work/tmp/unused-transport-test", "synthetic", 0)
  sockets.client.recv(4096, timeout: 2s)
}

test oversized_framing_is_http_413 {
  let declared = b"POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 65537\r\n\r\n"
  let chunked = b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n10001\r\n"
  let overflow = b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\nfffffffffffffffffffffffff\r\n"
  for request in [declared, chunked, overflow] {
    assert framing_status(request)?.starts_with(b"HTTP/1.1 413 ")
  }
  let ambiguous = b"POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 65537\r\nTransfer-Encoding: chunked\r\n\r\n"
  assert framing_status(ambiguous)?.starts_with(b"HTTP/1.1 400 ")
  let truncated = b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n1\r\na"
  let unsupported = b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: gzip\r\n\r\n"
  assert framing_status(truncated)?.starts_with(b"HTTP/1.1 400 ")
  assert framing_status(unsupported)?.starts_with(b"HTTP/1.1 400 ")
  let accumulated = bytes.concat([b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n10000\r\n", b"z".repeat(65536)?, b"\r\n1\r\n"])
  assert framing_status(accumulated)?.starts_with(b"HTTP/1.1 413 ")
}

# Exercise the actual STB2 receiver, not just the transport decoder.
test chunked_stb2_reaches_receiver_and_matches_ack {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let frame = fixture.oracle("linux-frame", database)?
    let sockets = pair()?
    let header = f"POST /ingest/v2/batches HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {fixture.TOKEN}\r\nContent-Type: application/vnd.stats.ingest.v2\r\nTransfer-Encoding: chunked\r\n\r\n"
    var pieces = [bytes.from_text(header), b"4\r\n", frame[..4], b"\r\n"]
    for i in range(4, frame.len()) { pieces += [b"1\r\n", frame[i..i + 1], b"\r\n"] }
    pieces += [b"0\r\n\r\n"]
    sockets.client.send(bytes.concat(pieces), timeout: 2s)
    receiver.serve(sockets.server, database, "synthetic", fixture.NOW)
    sockets.server.close()
    var output = b""
    while true {
      let part = sockets.client.recv(65536, timeout: 2s)?
      break when part.is_empty()
      output = bytes.concat([output, part])
    }
    guard let end = output.find(b"\r\n\r\n") else { fail "missing response head" }
    assert output.starts_with(b"HTTP/1.1 200 ")
    with reference_root = fs.tempdir_in(p".work/tmp")? {
      let reference = fixture.setup(reference_root)?
      assert output[end + 4..] == fixture.oracle("linux-ingest", reference)?
    }
  }
}

# A peer making progress must not restart the five-second request deadline.
test chunk_progress_does_not_reset_deadline {
  let listener = net.listen("127.0.0.1", 0)?
  let port = listener.port
  let script = "const n = require('node:net'); const s = n.connect(+process.argv[1], '127.0.0.1'); s.on('connect', () => { s.write('POST / HTTP/1.1\\r\\nHost: x\\r\\nTransfer-Encoding: chunked\\r\\n\\r\\n'); let count = 0; const timer = setInterval(() => { s.write('1\\r\\na\\r\\n'); if (++count === 4) clearInterval(timer); }, 900); }); s.on('close', () => process.exit(0)); s.on('error', () => process.exit(0)); setTimeout(() => process.exit(2), 10000).unref();"
  let child = spawn run node -e $script $port ?
  let server = listener.accept(timeout: 2s)?
  let start = time.monotonic()?
  assert transport.read_request(server) is Err(_)
  let elapsed = time.monotonic()? - start
  server.close()
  let status = wait child?
  assert status.ok
  assert elapsed >= 4500000000
  assert elapsed < 6500000000
}

test chunk_extensions_and_empty_body {
  let sockets = pair()?
  sockets.client.send(b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n1;foo=\"\xff\t\\\"x\"\r\na\r\n0;end=token\r\nX-Note: yes\r\n\r\n", timeout: 2s)
  assert transport.read_request(sockets.server)?.body == b"a"
  let empty = pair()?
  empty.client.send(b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", timeout: 2s)
  assert transport.read_request(empty.server)?.body == b""
}
