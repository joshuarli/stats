use fixture
use http
use routes
use transport

enum Framing { Length, Chunked }
type Reply = {head: Bytes, body: Bytes}

proc clock_now() -> Int { fixture.NOW }

proc exchange(database: Path, wire_bytes: Bytes) -> Result[Reply, Error] {
  let listener = net.listen("127.0.0.1", 0)?
  let client = net.connect("127.0.0.1", listener.port, timeout: 5s)?
  let server = listener.accept(timeout: 5s)?
  client.send(wire_bytes, timeout: 5s)?
  let started = time.monotonic()?
  let wire = http.Wire(tcp: server, fd: -1)
  let pending = http.read_head(wire, started + 5000000000, started + 5000000000)?
  let request = http.read_body(wire, pending, http.MAX_BODY, started + 5000000000)?
  let inner = transport.Request(
    method: request.method, target: request.target, authorization: http.header(request, "authorization"),
    content_type: http.header(request, "content-type"), encoding: http.header(request, "content-encoding"),
    gateway_secret: null, tailnet_identity: null, body: request.body, origin: http.header(request, "origin"),
    request_origin: request.origin, sec_fetch_site: http.header(request, "sec-fetch-site"),
    if_none_match: http.header(request, "if-none-match"), content_length: if request.too_large { http.MAX_BODY + 1 } else { request.body.len() },
  )
  let response = with db = sqlite.open(database, mode: .ReadWrite)? {
    match routes.handle(inner, db, null, clock_now) {
      Ok(value) => value
      Err(_) => transport.Response(status: 500, media: "application/json", body: b"{\"error\":{\"code\":\"internal\",\"message\":\"internal error\"}}", retry_after_seconds: null)
    }
  }
  let outgoing = http.Response(status: response.status, media: if response.media == "" { null } else { response.media }, body: response.body, headers: [])
  http.write_response(wire, outgoing, request.method)?
  server.shutdown(how: .Write)?
  var output = b""
  while true {
    let part = client.recv(65536, timeout: 5s)?
    break when part.is_empty()
    output = bytes.concat([output, part])
  }
  server.close()
  client.close()
  listener.close()
  guard let end = output.find(b"\r\n\r\n") else { fail "missing HTTP response head" }
  Ok(Reply(head: output[..end], body: output[end + 4..]))
}

pure request(body: Bytes, framing: Framing, size_hex: Str) -> Bytes {
  let token = fixture.TOKEN
  let length = body.len()
  let headers = f"POST /ingest/v2/batches HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {token}\r\nContent-Type: application/vnd.stats.ingest.v2\r\n"
  match framing {
    Length => bytes.concat([bytes.from_text(f"{headers}Content-Length: {length}\r\n\r\n"), body]),
    Chunked => bytes.concat([bytes.from_text(f"{headers}Transfer-Encoding: chunked\r\n\r\n{size_hex}\r\n"), body, b"\r\n0\r\n\r\n"]),
  }
}

test request_body_limit_preserves_database_and_allows_followup {
  let accepted = json.decode(p"packages/xsh-receiver/fixtures/node/body_limit_test/accepted.json".read_text()?)?.require(fixture.Snapshot)?
  for framing in [Length, Chunked] {
    with root = fs.tempdir_in(p".work/tmp")? {
      let database = fixture.setup(root)?
      let before = fixture.snapshot(database)?
      for case in [{size: 65535, hex: "ffff"}, {size: 65536, hex: "10000"}, {size: 65537, hex: "10001"}] {
        let size = case.size
        let hex = case.hex
        let body = b"z".repeat(size)?
        let reply = exchange(database, request(body, framing, hex))?
        if size <= 65536 {
          assert reply.head.starts_with(b"HTTP/1.1 400 ")
        } else {
          assert reply.head.starts_with(b"HTTP/1.1 413 ")
        }
        assert fixture.snapshot(database)? == before
      }
      let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
      let reply = exchange(database, request(frame, .Length, ""))?
      assert reply.head.starts_with(b"HTTP/1.1 200 ")
      assert reply.body == b"STA2\x02\x01\x00\x00"
      let after = fixture.snapshot(database)?
      assert after.samples != before.samples
      assert after == accepted
    }
  }
}
