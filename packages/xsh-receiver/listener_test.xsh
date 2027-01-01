use fixture
use listener
use node_control

const GATEWAY = "synthetic-gateway"

pure post(body: Bytes) -> Bytes {
  bytes.concat([bytes.from_text(f"POST /ingest/v2/batches HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {fixture.TOKEN}\r\nContent-Type: application/vnd.stats.ingest.v2\r\nContent-Length: {body.len()}\r\n\r\n"), body])
}

proc reply(connection: TcpConnection) -> Result[Bytes, Error] {
  var output = b""
  while true {
    let part = connection.recv(65536, timeout: 5s)?
    break when part.is_empty()
    output = bytes.concat([output, part])
  }
  output
}

test serial_ingest_duplicate_history_and_restart {
  with root = fs.tempdir_in(p".work/tmp")? {
    with reference_root = fs.tempdir_in(p".work/tmp")? {
      let database = fixture.setup(root)?
      let reference = fixture.setup(reference_root)?
      let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
      let expected = node_control.ingest(reference, frame)?
      let duplicate = node_control.ingest(reference, frame)?
      let socket = listener.open()?
      let bad = net.connect("127.0.0.1", socket.port, timeout: 2s)?
      let first = net.connect("127.0.0.1", socket.port, timeout: 2s)?
      let second = net.connect("127.0.0.1", socket.port, timeout: 2s)?
      let history = net.connect("127.0.0.1", socket.port, timeout: 2s)?
      bad.send(b"BAD\r\n\r\n", timeout: 2s)
      first.send(post(frame), timeout: 2s)
      second.send(post(frame), timeout: 2s)
      history.send(bytes.from_text(f"GET /api/v1/hosts/{fixture.HOST}/history?range=1h&kind=summary HTTP/1.1\r\nHost: localhost\r\nStats-Gateway-Secret: {GATEWAY}\r\nStats-Tailnet-Identity: user:synthetic\r\n\r\n"), timeout: 2s)
      listener.serve(socket, database, GATEWAY, fixture.NOW, 4, 10s)
      assert reply(bad)?.starts_with(b"HTTP/1.1 400 ")
      let first_response = reply(first)?
      let second_response = reply(second)?
      assert first_response.ends_with(expected) and second_response.ends_with(duplicate)
      let history_response = reply(history)?
      assert history_response.starts_with(b"HTTP/1.1 200 ")
      assert history_response.ends_with(node_control.history(reference)?)
      bad.close()
      first.close()
      second.close()
      history.close()
      let again = listener.open()?
      let client = net.connect("127.0.0.1", again.port, timeout: 2s)?
      client.send(post(frame), timeout: 2s)
      listener.serve(again, database, GATEWAY, fixture.NOW, 1, 5s)
      assert reply(client)?.ends_with(duplicate)
      client.close()
    }
  }
}

test listener_stops_at_deadline {
  let socket = listener.open()?
  assert listener.serve(socket, p".work/tmp/no-listener-db", GATEWAY, fixture.NOW, 1, 30ms) is Err(_)
}

test listener_rejects_other_loopback_addresses {
  let socket = net.listen("127.0.0.2", 0)?
  assert listener.serve(socket, p".work/tmp/no-listener-db", GATEWAY, fixture.NOW, 1, 1s) is Err(_)
}

test deadline_closes_an_incomplete_request {
  let socket = listener.open()?
  let client = net.connect("127.0.0.1", socket.port, timeout: 2s)?
  client.send(b"GET / HTTP/1.1\r\n", timeout: 2s)
  assert listener.serve(socket, p".work/tmp/no-listener-db", GATEWAY, fixture.NOW, 1, 30ms) is Err(_)
  assert client.recv(4096, timeout: 2s)?.is_empty()
  client.close()
}
