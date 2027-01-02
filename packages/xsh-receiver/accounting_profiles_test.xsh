use fixture
use meter
use routes
use storage
use transport
use wire

type Rejections = {invalid_sample: Int, too_old: Int, conflict: Int}
type Work = {received: Int, persisted: Int, duplicate: Int, rejected: Rejections, inputBytes: Int}
type Counts = {read: Int, written: Int, statements: Int}
type Operation = {work: Work, rows: Counts}
type Oracle = {status: Int, body: Str, text: Str?, retryAfter: Str?, operations: List[Operation]}
type Case = {abort: Bool, seed: Oracle, mixed: Oracle, retry: Oracle?}
type Reply = {status: Int, body: Bytes, retry: Bool}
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
    Reply(status: response.status, body: response.body, retry: response.retry_after_seconds == 60)
  }
}

pure work_of(received: Int, outcome: storage.Outcome, input_bytes: Int) -> Work {
  var invalid_sample = 0
  var too_old = 0
  var conflict = 0
  for item in outcome.rejected {
    match item.code {
      wire.InvalidSample => { invalid_sample += 1 },
      wire.TooOld => { too_old += 1 },
      wire.Conflict => { conflict += 1 },
    }
  }
  Work(received:, persisted: outcome.accepted, duplicate: outcome.duplicates, rejected: Rejections(invalid_sample:, too_old:, conflict:), inputBytes: input_bytes)
}

proc cases() -> Result[List[Case], Error] {
  json.decode(p"packages/xsh-receiver/fixtures/node/accounting_profiles_test/cases.json".read_text()?)?.require(List[Case])?
}

proc snapshot_file(name: Str) -> Result[fixture.Snapshot, Error] {
  json.decode(fp"packages/xsh-receiver/fixtures/node/accounting_profiles_test/{name}".read_text()?)?.require(fixture.Snapshot)?
}

test mixed_insert_rejection_duplicate_and_rollback_match_node {
  let recorded = cases()?
  let seed_frame = p"packages/xsh-receiver/fixtures/node/accounting_profiles_test/seed.bin".read_bytes()?
  let mixed_frame = p"packages/xsh-receiver/fixtures/node/accounting_profiles_test/mixed.bin".read_bytes()?
  for chosen in recorded {
    let abort = chosen.abort
    let expected = chosen
    with native_root = fs.tempdir_in(p".work/tmp")? {
      with meter_root = fs.tempdir_in(p".work/tmp")? {
        let native_db = fixture.setup(native_root)?
        let meter_db = fixture.setup(meter_root)?
        let at = fixture.NOW
        let seed_result = route_exchange(native_db, seed_frame)?
        assert seed_result.status == 200 and expected.seed.status == 200
        assert expected.seed.operations.len() == 1
        let seed_batch = wire.decode(seed_frame)?
        with seed_tally = sqlite.memory()? {
          meter.initialize(seed_tally)
          let seed_outcome = storage.ingest(meter_db, fixture.TOKEN, seed_batch, fixture.NOW, tally: seed_tally)?
          let seed_work = work_of(meter.received(seed_tally)?, seed_outcome, seed_frame.len())
          assert json.encode(seed_work)? == json.encode(expected.seed.operations[0].work)?
          let seed_rows = meter.snapshot(seed_tally)?
          assert seed_rows.read == expected.seed.operations[0].rows.read
          assert seed_rows.written == expected.seed.operations[0].rows.written
        }
        assert fixture.snapshot(native_db)? == fixture.snapshot(meter_db)?
        assert fixture.snapshot(native_db)? == snapshot_file("seed.json")?
        assert window(native_db)? == Window(window_count: 1, last_received_at_ms: at, last_rejected_at_ms: null)
        if abort {
          for database in [native_db, meter_db] {
            with db = sqlite.open(database)? {
              let _ = db.execute("CREATE TRIGGER abort_mixed BEFORE INSERT ON rollups BEGIN SELECT RAISE(ABORT, 'synthetic failure'); END")?
            }
          }
        }
        let before = fixture.snapshot(native_db)?
        let before_meter = fixture.snapshot(meter_db)?
        let actual = route_exchange(native_db, mixed_frame)?
        let mixed_batch = wire.decode(mixed_frame)?
        with mixed_tally = sqlite.memory()? {
          meter.initialize(mixed_tally)
          let mixed_result = storage.ingest(meter_db, fixture.TOKEN, mixed_batch, fixture.NOW, tally: mixed_tally)
          let mixed_meter = match mixed_result {
            Ok(outcome) => {
              let rows = meter.snapshot(mixed_tally)?
              assert rows.read == expected.mixed.operations[0].rows.read and rows.written == expected.mixed.operations[0].rows.written
              let work = work_of(meter.received(mixed_tally)?, outcome, mixed_frame.len())
              assert json.encode(work)? == json.encode(expected.mixed.operations[0].work)?
              Ok(())
            }
            Err(_) => {
              let work = Work(received: meter.received(mixed_tally)?, persisted: 0, duplicate: 0, rejected: Rejections(invalid_sample: 0, too_old: 0, conflict: 0), inputBytes: mixed_frame.len())
              let rows = meter.snapshot(mixed_tally)?
              assert rows.read == expected.mixed.operations[0].rows.read and rows.written == expected.mixed.operations[0].rows.written
              assert json.encode(work)? == json.encode(expected.mixed.operations[0].work)?
              Ok(())
            }
          }
          mixed_meter?
        }
        assert expected.mixed.operations.len() == 1
        assert actual.status == expected.mixed.status and !actual.retry and expected.mixed.retryAfter == null
        if abort {
          assert expected.mixed.status == 500
          assert expected.mixed.operations[0].work.received == 3
          assert expected.mixed.operations[0].work.persisted == 0 and expected.mixed.operations[0].work.duplicate == 0
          guard let text = expected.mixed.text else { fail "missing Node error body" }
          let native_error = json.decode(actual.body as Str)?.require(ErrorResponse)?
          let node_error = json.decode(text)?.require(ErrorResponse)?
          assert native_error.error.code == node_error.error.code
          assert fixture.snapshot(native_db)? == before
          assert fixture.snapshot(meter_db)? == before_meter
          assert window(native_db)? == Window(window_count: 1, last_received_at_ms: at, last_rejected_at_ms: null)
          for database in [native_db, meter_db] {
            with db = sqlite.open(database)? { let _ = db.execute("DROP TRIGGER abort_mixed")? }
          }
          let retried = route_exchange(native_db, mixed_frame)?
          guard let control = expected.retry else { fail "missing recorded retry result" }
          assert control.operations.len() == 1
          assert retried.status == control.status and retried.body.hex() == control.body
          assert retried.status == 200 and retried.body == wire.ack(1, 1, [wire.Rejection("3", .InvalidSample)])?
          assert !retried.retry and control.retryAfter == null
          with retry_tally = sqlite.memory()? {
            meter.initialize(retry_tally)
            let retry_outcome = storage.ingest(meter_db, fixture.TOKEN, mixed_batch, fixture.NOW, tally: retry_tally)?
            let retry_work = work_of(meter.received(retry_tally)?, retry_outcome, mixed_frame.len())
            assert json.encode(retry_work)? == json.encode(control.operations[0].work)?
            let rows = meter.snapshot(retry_tally)?
            assert rows.read == control.operations[0].rows.read and rows.written == control.operations[0].rows.written
          }
          assert fixture.snapshot(native_db)? == fixture.snapshot(meter_db)?
          assert fixture.snapshot(native_db)? == snapshot_file("retried.json")?
        } else {
          assert expected.mixed.status == 200 and actual.body.hex() == expected.mixed.body
          assert actual.body == wire.ack(1, 1, [wire.Rejection("3", .InvalidSample)])?
          assert expected.mixed.operations[0].work.received == 3 and expected.mixed.operations[0].work.persisted == 1 and expected.mixed.operations[0].work.duplicate == 1
          assert expected.mixed.operations[0].work.rejected.invalid_sample == 1
          assert fixture.snapshot(native_db)? == fixture.snapshot(meter_db)?
          assert fixture.snapshot(native_db)? == snapshot_file("mixed.json")?
        }
        assert window(native_db)? == Window(window_count: 2, last_received_at_ms: at, last_rejected_at_ms: null)
      }
    }
  }
}
