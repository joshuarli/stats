use fixture
use node_control
use receiver

type Reply = {head: Bytes, body: Bytes}
enum OracleAction { Frame, Ingest }

proc oracle(command: OracleAction, database: Path, name: Str) -> Result[Bytes, Error] {
  fail "unsupported corpus fixture" unless name in ["gpu-power", "linux-power", "services", "services-boundaries", "block-histogram"]
  node_control.validate(database)
  let frame = fp"fixtures/v2/frames/{name}.stb2".read_bytes()?
  match command {
    Frame => frame,
    Ingest => node_control.ingest(database, frame)?,
  }
}

proc exchange(database: Path, body: Bytes) -> Result[Reply, Error] {
  let length = body.len()
  let token = fixture.TOKEN
  let header = f"POST /ingest/v2/batches HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {token}\r\nContent-Type: application/vnd.stats.ingest.v2\r\nContent-Length: {length}\r\n\r\n"
  let listener = net.listen("127.0.0.1", 0)?
  let client = net.connect("127.0.0.1", listener.port, timeout: 2s)?
  let server = listener.accept(timeout: 2s)?
  client.send(bytes.concat([bytes.from_text(header), body]), timeout: 2s)
  receiver.serve(server, database, "synthetic-gateway", fixture.NOW)
  server.close()
  var output = b""
  while true {
    let chunk = client.recv(65536, timeout: 2s)?
    break when chunk.is_empty()
    output = bytes.concat([output, chunk])
  }
  guard let end = output.find(b"\r\n\r\n") else { fail "missing HTTP response head" }
  Ok(Reply(head: output[..end], body: output[end + 4..]))
}

proc compare(name: Str) {
  with native_root = fs.tempdir_in(p".work/tmp")? {
    with node_root = fs.tempdir_in(p".work/tmp")? {
      let native = fixture.setup(native_root)?
      let reference = fixture.setup(node_root)?
      let frame = oracle(.Frame, reference, name)?
      let first = exchange(native, frame)?
      assert first.head.starts_with(b"HTTP/1.1 200 ")
      assert first.body == oracle(.Ingest, reference, name)?
      assert first.body.len() >= 8 and bytes.unpack_le(first.body, 1, offset: 5)? > 0
      assert fixture.snapshot(native)? == fixture.snapshot(reference)?
      let before = fixture.snapshot(native)?
      assert before.samples != "[]" and before.rollups != "[]"
      let replay = exchange(native, frame)?
      assert replay.head.starts_with(b"HTTP/1.1 200 ")
      assert replay.body == oracle(.Ingest, reference, name)?
      assert bytes.unpack_le(replay.body, 1, offset: 5)? == 0 and bytes.unpack_le(replay.body, 1, offset: 6)? > 0
      let replayed = fixture.snapshot(native)?
      assert replayed == fixture.snapshot(reference)?
      assert replayed.samples == before.samples and replayed.rollups == before.rollups and replayed.pending == before.pending
      let cross_node = oracle(.Ingest, native, name)?
      let cross_native = exchange(reference, frame)?
      assert cross_native.head.starts_with(b"HTTP/1.1 200 ")
      assert cross_node == cross_native.body
      assert cross_node == replay.body
      let crossed = fixture.snapshot(native)?
      assert crossed == fixture.snapshot(reference)?
      assert crossed.samples == before.samples and crossed.rollups == before.rollups and crossed.pending == before.pending
    }
  }
}

test gpu_power_matches_node_both_writers { compare("gpu-power") }
test linux_power_matches_node_both_writers { compare("linux-power") }
test services_matches_node_both_writers { compare("services") }
test service_boundaries_match_node_both_writers { compare("services-boundaries") }
test histogram_matches_node_both_writers { compare("block-histogram") }
