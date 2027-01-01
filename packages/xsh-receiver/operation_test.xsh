use fixture
use operation
use receiver
use storage
use wire

test host_ingest_work_counts_each_outcome_and_rejects_unknown_codes {
  let empty = operation.empty(42)
  assert empty.received == 0 and empty.persisted == 0 and empty.duplicate == 0 and empty.inputBytes == 42
  let outcome = storage.Outcome(accepted: 2, duplicates: 1, rejected: [wire.Rejection(seq: "1", code: "invalid_sample"), wire.Rejection(seq: "2", code: "too_old"), wire.Rejection(seq: "3", code: "conflict"), wire.Rejection(seq: "4", code: "conflict")])
  let work = operation.completed(42, 7, outcome)?
  assert work.received == 7 and work.persisted == 2 and work.duplicate == 1
  assert work.rejected == operation.Rejections(invalid_sample: 1, too_old: 1, conflict: 2)
  let invalid = storage.Outcome(accepted: 0, duplicates: 0, rejected: [wire.Rejection(seq: "1", code: "unknown")])
  assert operation.completed(0, 1, invalid) is Err(_)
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
