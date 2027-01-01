use fixture
use node_control
use operation
use receiver
use storage
use wire

type NodeReply = {status: Int, text: Str}

test host_ingest_work_counts_each_outcome_and_rejects_unknown_codes {
  let empty = operation.empty(42)
  assert empty.received == 0 and empty.persisted == 0 and empty.duplicate == 0 and empty.inputBytes == 42
  let outcome = storage.Outcome(accepted: 2, duplicates: 1, rejected: [wire.Rejection("1", .InvalidSample), wire.Rejection("2", .TooOld), wire.Rejection("3", .Conflict), wire.Rejection("4", .Conflict)])
  let work = operation.completed(42, 7, outcome)?
  assert work.received == 7 and work.persisted == 2 and work.duplicate == 1
  assert work.rejected == operation.Rejections(invalid_sample: 1, too_old: 1, conflict: 2)
  assert json.decode("""{"seq":"1","code":"unknown"}""")?.require(wire.Rejection) is Err(_)
}

test rejected_sample_response_keeps_json_codes {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let original = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
    let body = bytes.concat([original[..39], bytes.from_ints([1, 2, 3, 16, 0, 1])?])
    let listener = net.listen("127.0.0.1", 0)?
    let client = net.connect("127.0.0.1", listener.port, timeout: 2s)?
    let server = listener.accept(timeout: 2s)?
    let token = fixture.TOKEN
    let length = body.len()
    let headers = f"POST /ingest/v2/batches HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {token}\r\nContent-Type: application/vnd.stats.ingest.v2\r\nContent-Length: {length}\r\n\r\n"
    client.send(bytes.concat([bytes.from_text(headers), body]), timeout: 2s)
    receiver.serve(server, database, "synthetic-gateway", fixture.NOW)
    server.close()
    var response = b""
    while true {
      let chunk = client.recv(65536, timeout: 2s)?
      break when chunk.is_empty()
      response = bytes.concat([response, chunk])
    }
    client.close()
    assert response.starts_with(b"HTTP/1.1 400 ")
    guard let end = response.find(b"\r\n\r\n") else { fail "missing HTTP response head" }
    assert response[end + 4..] == b"{\"error\":{\"code\":\"invalid_sample\",\"message\":\"no samples were accepted\"},\"rejected\":[{\"code\":\"invalid_sample\",\"seq\":\"1\"}]}"
    with node_root = fs.tempdir_in(p".work/tmp")? {
      let reference = fixture.setup(node_root)?
      let reply = json.decode(node_control.call(.Send, reference, body.hex())?.utf8()?)?.require(NodeReply)?
      assert reply.status == 400
      assert json.encode(json.decode(reply.text)?)? == json.encode(json.decode(response[end + 4..].utf8()?)?)?
    }
  }
}

proc observe(database: Path, target: Str, body: Bytes) -> Result[receiver.Observed, Error] {
  let listener = net.listen("127.0.0.1", 0)?
  let client = net.connect("127.0.0.1", listener.port, timeout: 2s)?
  let server = listener.accept(timeout: 2s)?
  let token = fixture.TOKEN
  let length = body.len()
  let headers = f"POST {target} HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {token}\r\nContent-Type: application/vnd.stats.ingest.v2\r\nContent-Length: {length}\r\n\r\n"
  client.send(bytes.concat([bytes.from_text(headers), body]), timeout: 2s)
  let result = receiver.serve_observed(server, database, "synthetic-gateway", fixture.NOW)?
  server.close()
  client.close()
  result
}

test failed_ingest_is_distinct_from_an_unobserved_route {
  with root = fs.tempdir_in(p".work/tmp")? {
    let db = root.host_path()? / "missing.sqlite"
    let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
    let failed = observe(db, "/ingest/v2/batches", frame)?
    assert failed.delivery is Ok(_)
    guard let work = failed.work else { fail "missing failed ingest observation" }
    assert work is Err(_)
    let other = observe(db, "/unrelated", frame)?
    assert other.delivery is Ok(_)
    assert other.work == null
  }
}
