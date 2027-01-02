use fixture
use routes
use transport
use wire

type Counts = {written: Int}
type Operation = {rows: Counts}
type Oracle = {status: Int, body: Str, text: Str?, retryAfter: Str?, operations: List[Operation]}
type Case = {abort: Bool, seed: Oracle, mixed: Oracle, retry: Oracle?}
type Reply = {status: Int, body: Bytes, retry: Bool, written: Int}
type Window = {window_count: Int, last_received_at_ms: Int?, last_rejected_at_ms: Int?}
type ErrorDetail = {code: Str, message: Str}
type ErrorResponse = {error: ErrorDetail}

proc clock_now() -> Int { fixture.NOW }

proc window(database: Path) -> Result[Window, Error] {
  with db = sqlite.open(database, mode: .ReadOnly)? {
    let rows = sqlite.rows(db, "SELECT window_count, last_received_at_ms, last_rejected_at_ms FROM hosts WHERE host_id = ?", [fixture.HOST])?.require(List[Window])?
    rows[0]
  }?
}

proc route_exchange(database: Path, frame: Bytes) -> Result[Reply, Error] {
  let request = transport.Request(method: "POST", target: "/ingest/v2/batches", authorization: f"Bearer {fixture.TOKEN}", content_type: "application/vnd.stats.ingest.v2", encoding: null, gateway_secret: null, tailnet_identity: null, body: frame)
  with db = sqlite.open(database, mode: .ReadWrite)? {
    let response = match routes.handle(request, db, null, clock_now) {
      Ok(value) => value
      Err(_) => transport.Response(status: 500, media: "application/json", body: b"{\"error\":{\"code\":\"internal\",\"message\":\"internal error\"}}", retry_after_seconds: null)
    }
    let written = db.query("SELECT total_changes()")?.rows[0][0].require(Int)?
    Reply(status: response.status, body: response.body, retry: response.retry_after_seconds == 60, written:)
  }
}

proc cases() -> Result[List[Case], Error] {
  json.decode(p"packages/xsh-receiver/fixtures/node/accounting_profiles_test/cases.json".read_text()?)?.require(List[Case])?
}

proc snapshot_file(name: Str) -> Result[fixture.Snapshot, Error] {
  json.decode(fp"packages/xsh-receiver/fixtures/node/accounting_profiles_test/{name}".read_text()?)?.require(fixture.Snapshot)?
}

test mixed_insert_rejection_duplicate_and_rollback_match_node {
  let seed_frame = p"packages/xsh-receiver/fixtures/node/accounting_profiles_test/seed.bin".read_bytes()?
  let mixed_frame = p"packages/xsh-receiver/fixtures/node/accounting_profiles_test/mixed.bin".read_bytes()?
  let mixed_ack = wire.ack(1, 1, [wire.Rejection("3", .InvalidSample)])?
  for expected in cases()? {
    with root = fs.tempdir_in(p".work/tmp")? {
      let database = fixture.setup(root)?
      let at = fixture.NOW
      let seeded = route_exchange(database, seed_frame)?
      assert seeded.status == 200 and expected.seed.status == 200
      assert seeded.written == expected.seed.operations[0].rows.written
      assert fixture.snapshot(database)? == snapshot_file("seed.json")?
      assert window(database)? == Window(window_count: 1, last_received_at_ms: at, last_rejected_at_ms: null)
      if expected.abort {
        with db = sqlite.open(database)? {
          let _ = db.execute("CREATE TRIGGER abort_mixed BEFORE INSERT ON rollups BEGIN SELECT RAISE(ABORT, 'synthetic failure'); END")?
        }
      }
      let before = fixture.snapshot(database)?
      let actual = route_exchange(database, mixed_frame)?
      assert actual.status == expected.mixed.status and !actual.retry and expected.mixed.retryAfter == null
      assert actual.written == expected.mixed.operations[0].rows.written
      if expected.abort {
        assert expected.mixed.status == 500
        assert fixture.snapshot(database)? == before
        assert window(database)? == Window(window_count: 1, last_received_at_ms: at, last_rejected_at_ms: null)
        with db = sqlite.open(database)? { let _ = db.execute("DROP TRIGGER abort_mixed")? }
        let retried = route_exchange(database, mixed_frame)?
        guard let control = expected.retry else { fail "missing recorded retry result" }
        assert retried.status == 200 and control.status == 200 and retried.body.hex() == control.body
        assert retried.body == mixed_ack
        assert !retried.retry and control.retryAfter == null
        assert retried.written == control.operations[0].rows.written
        assert fixture.snapshot(database)? == snapshot_file("retried.json")?
      } else {
        assert expected.mixed.status == 200 and actual.body.hex() == expected.mixed.body
        assert actual.body == mixed_ack
        assert fixture.snapshot(database)? == snapshot_file("mixed.json")?
      }
      assert window(database)? == Window(window_count: 2, last_received_at_ms: at, last_rejected_at_ms: null)
    }
  }
}
