use fixture
use listener
use node_control

const GATEWAY = "synthetic-gateway"

proc response(connection: TcpConnection) -> Result[Bytes, Error] {
  var output = b""
  while true {
    let part = connection.recv(65536, timeout: 2s)?
    break when part.is_empty()
    output = bytes.concat([output, part])
  }
  output
}

proc post(frame: Bytes) -> Bytes {
  bytes.concat([bytes.from_text(f"POST /ingest/v2/batches HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {fixture.TOKEN}\r\nContent-Type: application/vnd.stats.ingest.v2\r\nContent-Length: {frame.len()}\r\n\r\n"), frame])
}

test stalled_ingest_shutdown_and_restart {
  with root = fs.tempdir_in(p".work/tmp")? {
    with reference_root = fs.tempdir_in(p".work/tmp")? {
      let database = fixture.setup(root)?
      let reference = fixture.setup(reference_root)?
      let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
      let expected = node_control.ingest(reference, frame)?
      let expected_history = node_control.history(reference)?
      let before = database.read_bytes()?
      let rows = fixture.snapshot(database)?
      let socket = listener.open()?
      let port = socket.port
      let stalled = net.connect("127.0.0.1", port, timeout: 2s)?
      defer stalled.close()
      let request = post(frame)
      stalled.send(request[..request.len() - 1], timeout: 2s)
      assert listener.serve(socket, database, GATEWAY, fixture.NOW, 1, 100ms) is Err(_)
      assert stalled.recv(4096, timeout: 2s)?.is_empty()
      assert net.connect("127.0.0.1", port, timeout: 2s) is Err(_)
      assert database.read_bytes()? == before
      assert fixture.snapshot(database)? == rows
      let restarted = listener.open()?
      let ingest = net.connect("127.0.0.1", restarted.port, timeout: 2s)?
      defer ingest.close()
      let history = net.connect("127.0.0.1", restarted.port, timeout: 2s)?
      defer history.close()
      ingest.send(post(frame), timeout: 2s)
      history.send(bytes.from_text(f"GET /api/v1/hosts/{fixture.HOST}/history?range=1h&kind=summary HTTP/1.1\r\nHost: localhost\r\nStats-Gateway-Secret: {GATEWAY}\r\nStats-Tailnet-Identity: user:synthetic\r\n\r\n"), timeout: 2s)
      listener.serve(restarted, database, GATEWAY, fixture.NOW, 2, 10s)
      let ack = response(ingest)?
      assert ack.starts_with(b"HTTP/1.1 200 ") and ack.ends_with(expected)
      let result = response(history)?
      assert result.starts_with(b"HTTP/1.1 200 ") and result.ends_with(expected_history)
      assert fixture.snapshot(database)? == fixture.snapshot(reference)?
    }
  }
}
