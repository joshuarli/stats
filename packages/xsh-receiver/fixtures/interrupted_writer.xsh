use fixture
use node_control
use receiver

cli main(database: Path, ready_port: Int) {
  node_control.validate(database)
  let ready = net.connect("127.0.0.1", ready_port, timeout: 5s)?
  ready.send(b"R", timeout: 5s)
  ready.close()
  let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
  let listener = net.listen("127.0.0.1", 0)?
  let client = net.connect("127.0.0.1", listener.port, timeout: 5s)?
  let server = listener.accept(timeout: 5s)?
  let token = fixture.TOKEN
  let length = frame.len()
  let headers = f"POST /ingest/v2/batches HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {token}\r\nContent-Type: application/vnd.stats.ingest.v2\r\nContent-Length: {length}\r\n\r\n"
  client.send(bytes.concat([bytes.from_text(headers), frame]), timeout: 5s)
  receiver.serve(server, database, "synthetic-gateway", fixture.NOW)
  fail "writer committed before interruption"
}
