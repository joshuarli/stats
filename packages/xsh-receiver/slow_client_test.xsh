use fixture
use http
use routes
use transport

proc clock_now() -> Int { fixture.NOW }

proc post(frame: Bytes) -> Bytes {
  bytes.concat([bytes.from_text(f"POST /ingest/v2/batches HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {fixture.TOKEN}\r\nContent-Type: application/vnd.stats.ingest.v2\r\nContent-Length: {frame.len()}\r\n\r\n"), frame])
}

proc routed(database: Path, request: transport.Request) -> Result[transport.Response, Error] {
  with db = sqlite.open(database, mode: .ReadWrite)? {
    match routes.handle(request, db, "user:synthetic", clock_now) {
      Ok(response) => response
      Err(_) => transport.Response(status: 500, media: "application/json", body: b"{\"error\":{\"code\":\"internal\",\"message\":\"internal error\"}}", retry_after_seconds: null)
    }
  }
}

proc client_reply(connection: TcpConnection) -> Result[Bytes, Error] {
  var output = b""
  while true {
    let part = connection.recv(65536, timeout: 2s)?
    break when part.is_empty()
    output = bytes.concat([output, part])
  }
  output
}

test stalled_ingest_shutdown_and_restart {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
    let expected = b"STA2\x02\x01\x00\x00"
    let expected_history = p"packages/xsh-receiver/fixtures/node/slow_client_test/history.bin".read_bytes()?
    let before = database.read_bytes()?
    let rows = fixture.snapshot(database)?
    let listener = net.listen("127.0.0.1", 0)?
    let stalled = net.connect("127.0.0.1", listener.port, timeout: 2s)?
    defer stalled.close()
    let server = listener.accept(timeout: 2s)?
    let request = post(frame)
    stalled.send(request[..request.len() - 1], timeout: 2s)
    let started = time.monotonic()?
    let wire = http.Wire(tcp: server, fd: -1)
    let pending = http.read_head(wire, started + 100000000, started + 100000000)?
    let received = http.read_body(wire, pending, http.MAX_BODY, started + 100000000)
    assert received is Err(_)
    server.close()
    listener.close()
    assert stalled.recv(4096, timeout: 2s)?.is_empty()
    assert database.read_bytes()? == before
    assert fixture.snapshot(database)? == rows
    let ingest_request = transport.Request(method: "POST", target: "/ingest/v2/batches", authorization: f"Bearer {fixture.TOKEN}", content_type: "application/vnd.stats.ingest.v2", encoding: null, gateway_secret: null, tailnet_identity: null, body: frame)
    let ack = routed(database, ingest_request)?
    assert ack.status == 200 and ack.body.ends_with(expected)
    let history_request = transport.Request(method: "GET", target: f"/api/v1/hosts/{fixture.HOST}/history?range=1h&kind=summary", authorization: null, content_type: null, encoding: null, gateway_secret: null, tailnet_identity: null, body: b"")
    let result = routed(database, history_request)?
    assert result.status == 200 and result.body.ends_with(expected_history)
    let final_snapshot = json.decode(p"packages/xsh-receiver/fixtures/node/slow_client_test/after_history.json".read_text()?)?.require(fixture.Snapshot)?
    assert fixture.snapshot(database)? == final_snapshot
  }
}
