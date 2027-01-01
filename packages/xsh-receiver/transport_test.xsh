use transport
use gateway

type Pair = {client: TcpConnection, server: TcpConnection}

proc pair() -> Result[Pair] {
  let listener = net.listen("127.0.0.1", 0)?
  let client = net.connect("127.0.0.1", listener.port, timeout: 2s)?
  let server = listener.accept(timeout: 2s)?
  Ok(Pair(client: client, server: server))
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
  transport.respond(sockets.server, transport.Response(status: 200, media: "application/octet-stream", body: body, retry_after_seconds: null))
  let expected = bytes.concat([b"HTTP/1.1 200 Response\r\nContent-Type: application/octet-stream\r\nContent-Length: 4\r\nConnection: close\r\n\r\n", body])
  var reply = b""
  while reply.len() < expected.len() {
    let part = sockets.client.recv(expected.len() - reply.len(), timeout: 2s)?
    fail "incomplete response" when part.len() == 0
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
