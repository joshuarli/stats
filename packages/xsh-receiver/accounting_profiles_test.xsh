use fixture
use node_control
use operation
use receiver
use wire

type Rejections = {invalid_sample: Int, too_old: Int, conflict: Int}
type Work = {received: Int, persisted: Int, duplicate: Int, rejected: Rejections, inputBytes: Int}
type Counts = {read: Int, written: Int, statements: Int}
type Operation = {work: Work, rows: Counts}
type Oracle = {status: Int, body: Str, text: Str?, retryAfter: Str?, operations: List[Operation]}
type Reply = {status: Int, body: Bytes, retry: Bool, summary: operation.Summary}
type Window = {window_count: Int, last_received_at_ms: Int?, last_rejected_at_ms: Int?}
type ErrorDetail = {code: Str, message: Str}
type ErrorResponse = {error: ErrorDetail}

proc window(database: Path) -> Result[Window, Error] {
  with db = sqlite.open(database, mode: .ReadOnly)? {
    let rows = sqlite.rows(db, "SELECT window_count, last_received_at_ms, last_rejected_at_ms FROM hosts WHERE host_id = ?", [fixture.HOST])?.require(List[Window])?
    rows[0]
  }?
}

proc send(database: Path, frame: Bytes) -> Result[Reply, Error] {
  let listener = net.listen("127.0.0.1", 0)?
  defer listener.close()
  let client = net.connect("127.0.0.1", listener.port, timeout: 2s)?
  defer client.close()
  let server = listener.accept(timeout: 2s)?
  defer server.close()
  let token = fixture.TOKEN
  let length = frame.len()
  let headers = f"POST /ingest/v2/batches HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {token}\r\nContent-Type: application/vnd.stats.ingest.v2\r\nContent-Length: {length}\r\n\r\n"
  client.send(bytes.concat([bytes.from_text(headers), frame]), timeout: 2s)
  let observed = receiver.serve_observed(server, database, "synthetic-gateway", fixture.NOW)?
  observed.delivery?
  guard let summary = observed.summary else { fail "missing operation summary" }
  server.shutdown()
  var data = b""
  while true {
    let chunk = client.recv(65536, timeout: 2s)?
    break when chunk.is_empty()
    data = bytes.concat([data, chunk])
  }
  guard let end = data.find(b"\r\n\r\n") else { fail "missing response header" }
  let head = data[..end] as Str
  Reply(status: head[9..12] as Int, body: data[end + 4..], retry: head.find("\r\nRetry-After: 60\r\n") != null, summary:)
}

proc reference(database: Path, frame: Bytes) -> Result[Oracle, Error] {
  let response = node_control.call(.Send, database, frame.hex(), fixture.NOW)?
  json.decode(response as Str)?.require(Oracle)?
}

test mixed_insert_rejection_duplicate_and_rollback_match_node {
  for abort in [false, true] {
    with native_root = fs.tempdir_in(p".work/tmp")? {
      with node_root = fs.tempdir_in(p".work/tmp")? {
        let native_db = fixture.setup(native_root)?
        let node_db = fixture.setup(node_root)?
        let at = fixture.NOW
        let invalid = at + 300001
        let prefix = f"""{{"hostId":"{fixture.HOST}","bootId":"3f2a9c1e-8b7d-4c6a-9e5f-1a2b3c4d5e6f","samples":["""
        let first = f"""{{"seq":"1","atMs":"{at}","monoMs":"1000","cpuCount":8,"uptimeMs":"10"}}"""
        let inserted = f"""{{"seq":"2","atMs":"{at}","monoMs":"2000","cpuCount":8,"uptimeMs":"20"}}"""
        let rejected = f"""{{"seq":"3","atMs":"{invalid}","monoMs":"3000","cpuCount":8,"uptimeMs":"30"}}"""
        let seed = node_control.call(.Encode, node_db, f"{prefix}{first}]}}")?
        let mixed = node_control.call(.Encode, node_db, f"{prefix}{first},{inserted},{rejected}]}}")?
        assert send(native_db, seed)?.status == 200
        assert reference(node_db, seed)?.status == 200
        assert fixture.snapshot(native_db)? == fixture.snapshot(node_db)?
        assert window(native_db)? == Window(window_count: 1, last_received_at_ms: at, last_rejected_at_ms: null)
        if abort {
          for database in [native_db, node_db] {
            with db = sqlite.open(database)? {
              let _ = db.execute("CREATE TRIGGER abort_mixed BEFORE INSERT ON rollups BEGIN SELECT RAISE(ABORT, 'synthetic failure'); END")?
            }
          }
        }
        let before = fixture.snapshot(native_db)?
        let actual = send(native_db, mixed)?
        let expected = reference(node_db, mixed)?
        assert expected.operations.len() == 1
        let measured = expected.operations[0]
        assert actual.status == expected.status and !actual.retry and expected.retryAfter == null
        assert json.encode(actual.summary.work)? == json.encode(measured.work)?
        assert actual.summary.rows.read == measured.rows.read and actual.summary.rows.written == measured.rows.written
        assert fixture.snapshot(native_db)? == fixture.snapshot(node_db)?
        if abort {
          assert expected.status == 500 and measured.work.received == 3
          assert measured.work.persisted == 0 and measured.work.duplicate == 0
          guard let text = expected.text else { fail "missing Node error body" }
          let native_error = json.decode(actual.body as Str)?.require(ErrorResponse)?
          let node_error = json.decode(text)?.require(ErrorResponse)?
          assert native_error.error.code == node_error.error.code
          assert fixture.snapshot(native_db)? == before
          assert window(native_db)? == Window(window_count: 1, last_received_at_ms: at, last_rejected_at_ms: null)
          for database in [native_db, node_db] {
            with db = sqlite.open(database)? { let _ = db.execute("DROP TRIGGER abort_mixed")? }
          }
          let retried = send(native_db, mixed)?
          let control = reference(node_db, mixed)?
          assert retried.status == control.status and retried.body.hex() == control.body
          assert retried.status == 200 and retried.body == wire.ack(1, 1, [wire.Rejection("3", .InvalidSample)])?
          assert !retried.retry and control.retryAfter == null
          assert json.encode(retried.summary.work)? == json.encode(control.operations[0].work)?
          assert retried.summary.rows.written == control.operations[0].rows.written
          assert fixture.snapshot(native_db)? == fixture.snapshot(node_db)?
        } else {
          assert expected.status == 200 and actual.body.hex() == expected.body
          assert actual.body == wire.ack(1, 1, [wire.Rejection("3", .InvalidSample)])?
          assert measured.work.received == 3 and measured.work.persisted == 1 and measured.work.duplicate == 1
          assert measured.work.rejected.invalid_sample == 1
        }
        assert window(native_db)? == Window(window_count: 2, last_received_at_ms: at, last_rejected_at_ms: null)
      }
    }
  }
}
