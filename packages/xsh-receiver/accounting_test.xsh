use fixture
use http
use meter
use routes
use storage
use transport
use wire

type Rejections = {invalid_sample: Int, too_old: Int, conflict: Int}
type Work = {received: Int, persisted: Int, duplicate: Int, rejected: Rejections, inputBytes: Int}
type Counts = {read: Int, written: Int, statements: Int}
type Operation = {operation: Str, work: Work, rows: Counts, durationMs: Int?}
type OracleResult = {status: Int, body: Str, text: Str?, retryAfter: Str?, operations: List[Operation]}
type Reply = {status: Int, body: Bytes, retry_after: Bool}
type ErrorDetail = {code: Str, message: Str}
type Rejection = {seq: Str, code: Str}
type ErrorResponse = {error: ErrorDetail, rejected: List[Rejection]?}
type TableName = {name: Str}
type TableRows = {name: Str, rows: Str}
type HostWindow = {window_start_ms: Int, window_count: Int, last_received_at_ms: Int?, last_rejected_at_ms: Int?}
type Entry = {frame: List[Int], expected: OracleResult, snapshot: fixture.Snapshot}
type TriggerCase = {abort: Bool, expected: OracleResult, snapshot: fixture.Snapshot}
type LinuxRecorded = {first: OracleResult, first_snapshot: fixture.Snapshot, second: OracleResult, second_snapshot: fixture.Snapshot}
type NodeCheck = {status: Int, work: Work, rows: Counts}

proc clock_now() -> Int { fixture.NOW }
proc clock_later() -> Int { fixture.NOW + 60000 }

proc host_window(database: Path) -> Result[HostWindow, Error] {
  with db = sqlite.open(database, mode: .ReadOnly)? {
    let rows = sqlite.rows(db, "SELECT window_start_ms, window_count, last_received_at_ms, last_rejected_at_ms FROM hosts WHERE host_id = ?", [fixture.HOST])?.require(List[HostWindow])?
    rows[0]
  }?
}

proc all_rows(database: Path) -> Result[List[TableRows], Error] {
  with db = sqlite.open(database, mode: .ReadOnly)? {
    let tables = sqlite.rows(db, "SELECT name FROM sqlite_schema WHERE type = 'table' ORDER BY name")?.require(List[TableName])?
    let result: List[TableRows] = collect {
      for table in tables {
        fail "invalid table name" unless rx"\A[a-z_][a-z0-9_]*\z".matches(table.name)
        let query = f"SELECT * FROM \"{table.name}\" ORDER BY 1"
        let rows = json.encode(sqlite.rows(db, query)?)?
        yield TableRows(name: table.name, rows:)
      }
    }
    result
  }?
}

pure changed(before: List[TableRows], after: List[TableRows]) -> List[Str] {
  collect {
    for i in range(before.len()) {
      yield before[i].name when before[i] != after[i]
    }
  }
}

proc route_exchange(database: Path, frame: Bytes, now: Int, method = "POST", token: Str = fixture.TOKEN, media: Str = "application/vnd.stats.ingest.v2") -> Result[Reply, Error] {
  let authorization: Str? = if token.is_empty() { null } else { f"Bearer {token}" }
  let request = transport.Request(method:, target: "/ingest/v2/batches", authorization:, content_type: media, encoding: null, gateway_secret: null, tailnet_identity: null, body: frame)
  with db = sqlite.open(database, mode: .ReadWrite)? {
    let result = if now == fixture.NOW { routes.handle(request, db, null, clock_now) } else { routes.handle(request, db, null, clock_later) }
    let response = match result {
      Ok(value) => value
      Err(_) => transport.Response(status: 500, media: "application/json", body: b"{\"error\":{\"code\":\"internal\",\"message\":\"internal error\"}}", retry_after_seconds: null)
    }
    Reply(status: response.status, body: response.body, retry_after: response.retry_after_seconds == 60)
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

pure empty_work(received: Int, input_bytes: Int) -> Work {
  Work(received:, persisted: 0, duplicate: 0, rejected: Rejections(invalid_sample: 0, too_old: 0, conflict: 0), inputBytes: input_bytes)
}

proc meter_call(database: Path, frame: Bytes, now: Int, tally: SqliteDb) -> Result[Work, Error] {
  let batch = match wire.decode(frame) {
    Ok(value) => value
    Err(_) => { return Ok(empty_work(0, frame.len())) }
  }
  let result = storage.ingest(database, fixture.TOKEN, batch, now, tally: tally)
  match result {
    Ok(outcome) => Ok(work_of(meter.received(tally)?, outcome, frame.len())),
    Err(_) => Ok(empty_work(meter.received(tally)?, frame.len())),
  }
}

proc entries() -> Result[List[Entry], Error] {
  json.decode(p"packages/xsh-receiver/fixtures/node/accounting_test/transitions.json".read_text()?)?.require(List[Entry])?
}

proc trigger_cases() -> Result[List[TriggerCase], Error] {
  json.decode(p"packages/xsh-receiver/fixtures/node/accounting_test/triggers.json".read_text()?)?.require(List[TriggerCase])?
}

proc linux_recorded() -> Result[LinuxRecorded, Error] {
  json.decode(p"packages/xsh-receiver/fixtures/node/accounting_test/linux.json".read_text()?)?.require(LinuxRecorded)?
}

proc pre_admission() -> Result[List[NodeCheck], Error] {
  json.decode(p"packages/xsh-receiver/fixtures/node/accounting_test/pre_admission.json".read_text()?)?.require(List[NodeCheck])?
}

test writes_include_triggers_and_aborted_transactions_match_node {
  let frame = p"packages/xsh-receiver/fixtures/node/accounting_test/accept.bin".read_bytes()?
  for item in trigger_cases()? {
    let abort = item.abort
    let expected = item.expected
    with native_root = fs.tempdir_in(p".work/tmp")? {
      with meter_root = fs.tempdir_in(p".work/tmp")? {
        let native_db = fixture.setup(native_root)?
        let meter_db = fixture.setup(meter_root)?
        for path_value in [native_db, meter_db] {
          with db = sqlite.open(path_value)? {
            let _ = db.execute("CREATE TABLE ingest_audit (seq TEXT NOT NULL)")?
            let _ = db.execute("CREATE TRIGGER audit_sample AFTER INSERT ON samples BEGIN INSERT INTO ingest_audit VALUES (NEW.seq); END")?
            if abort { let _ = db.execute("CREATE TRIGGER abort_rollup BEFORE INSERT ON rollups BEGIN INSERT INTO ingest_audit VALUES ('failed'); SELECT RAISE(ABORT, 'injected'); END")? }
          }
        }
        let before = all_rows(native_db)?
        let actual = route_exchange(native_db, frame, fixture.NOW)?
        with tally = sqlite.memory()? {
          meter.initialize(tally)
          let work = meter_call(meter_db, frame, fixture.NOW, tally)?
          let rows = meter.snapshot(tally)?
          assert expected.operations.len() == 1
          let op = expected.operations[0]
          assert actual.status == expected.status
          assert rows.read == 0 and op.rows.read == 0
          assert rows.written == op.rows.written
          assert json.encode(work)? == json.encode(op.work)?
        }
        assert fixture.snapshot(native_db)? == fixture.snapshot(meter_db)?
        assert fixture.snapshot(native_db)? == item.snapshot
        if abort {
          assert actual.status == 500 and expected.operations[0].rows.written == 5
          assert expected.operations[0].work.received == 1 and expected.operations[0].work.persisted == 0
          assert all_rows(native_db)? == before
          assert all_rows(meter_db)? == before
        } else {
          assert actual.status == 200 and expected.operations[0].rows.written == 6
          with db = sqlite.open(native_db, mode: .ReadOnly)? {
            assert sqlite.rows(db, "SELECT seq FROM ingest_audit ORDER BY seq")?.len() == 1
          }
        }
      }
    }
  }
}

test system_rows_and_multi_sample_rollup_are_metered {
  let recorded = linux_recorded()?
  let frame = p"fixtures/v2/frames/linux-normal-system.stb2".read_bytes()?
  with native_root = fs.tempdir_in(p".work/tmp")? {
    with meter_root = fs.tempdir_in(p".work/tmp")? {
      let native_db = fixture.setup(native_root)?
      let meter_db = fixture.setup(meter_root)?
      for i in range(2) {
        let expected = if i == 0 { recorded.first } else { recorded.second }
        let expected_snapshot = if i == 0 { recorded.first_snapshot } else { recorded.second_snapshot }
        let actual = route_exchange(native_db, frame, fixture.NOW)?
        assert expected.operations.len() == 1
        let expected_op = expected.operations[0]
        assert actual.status == 200 and expected.status == 200
        with tally = sqlite.memory()? {
          meter.initialize(tally)
          let work = meter_call(meter_db, frame, fixture.NOW, tally)?
          let rows = meter.snapshot(tally)?
          assert rows.read == 0 and expected_op.rows.read == 0
          assert rows.written == expected_op.rows.written
          assert json.encode(work)? == json.encode(expected_op.work)?
        }
        assert all_rows(native_db)? == all_rows(meter_db)?
        assert fixture.snapshot(native_db)? == expected_snapshot
      }
    }
  }
}

test pre_admission_work_matches_production_node {
  let expected = pre_admission()?
  let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
  with native_root = fs.tempdir_in(p".work/tmp")? {
    let native_db = fixture.setup(native_root)?
    let before = fixture.snapshot(native_db)?
    let cases = [
      {method: "POST", media: "application/vnd.stats.ingest.v2", token: ""},
      {method: "POST", media: "application/vnd.stats.ingest.v2", token: "nft_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},
      {method: "POST", media: "application/json", token: fixture.TOKEN},
      {method: "PUT", media: "application/vnd.stats.ingest.v2", token: fixture.TOKEN},
    ]
    assert expected.len() == cases.len()
    for i in range(cases.len()) {
      let item = cases[i]
      let actual = route_exchange(native_db, frame, fixture.NOW, method: item.method, token: item.token, media: item.media)?
      assert actual.status == expected[i].status
      assert expected[i].rows.read == 0 and expected[i].rows.written == 0
    }
    assert fixture.snapshot(native_db)? == before
  }
}

test committed_summary_survives_failed_response_delivery {
  let frame = p"packages/xsh-receiver/fixtures/node/accounting_test/accept.bin".read_bytes()?
  let all_entries = entries()?
  assert all_entries.len() == 11
  let expected = all_entries[0].expected
  assert expected.operations.len() == 1
  let expected_op = expected.operations[0]
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    with tally = sqlite.memory()? {
      meter.initialize(tally)
      let batch = wire.decode(frame)?
      let outcome = storage.ingest(database, fixture.TOKEN, batch, fixture.NOW, tally: tally)?
      let work = work_of(meter.received(tally)?, outcome, frame.len())
      let rows = meter.snapshot(tally)?
      assert work.persisted == 1 and work.received == 1
      assert rows.written == 5 and rows.read == 0
      assert rows.written == expected_op.rows.written and json.encode(work)? == json.encode(expected_op.work)?
      let listener = net.listen("127.0.0.1", 0)?
      let client = net.connect("127.0.0.1", listener.port, timeout: 2s)?
      let server = listener.accept(timeout: 2s)?
      client.close()
      listener.close()
      server.shutdown()
      let delivery = http.write_response(http.Wire(tcp: server, fd: -1), http.Response(status: 200, media: "application/vnd.stats.ingest-ack.v2", body: wire.ack(outcome.accepted, outcome.duplicates, outcome.rejected)?, headers: []), "POST")
      assert delivery is Err(_)
      with db = sqlite.open(database, mode: .ReadOnly)? {
        assert sqlite.rows(db, "SELECT seq FROM samples")?.len() == 1
      }
      server.close()
    }
  }
}

test accounting_transitions_match_node_across_reopen {
  let recorded = entries()?
  let names = ["accept", "accept", "conflict", "reject", "old", "malformed", "accept", "accept", "accept"]
  let statuses = [200, 200, 400, 400, 400, 400, 200, 429, 429]
  let counts = [1, 2, 3, 4, 5, 5, 6, 6, 6]
  let node_statements = [14, 6, 5, 4, 4, 1, 6, 3, 3]
  assert recorded.len() == 11
  with native_root = fs.tempdir_in(p".work/tmp")? {
    with meter_root = fs.tempdir_in(p".work/tmp")? {
      let native_db = fixture.setup(native_root)?
      let meter_db = fixture.setup(meter_root)?
      for i in range(names.len()) {
        let entry = recorded[i]
        let frame = bytes.from_ints(entry.frame)?
        let expected = entry.expected
        let before = all_rows(native_db)?
        let actual = route_exchange(native_db, frame, fixture.NOW)?
        assert expected.status == statuses[i]
        assert actual.status == expected.status
        assert actual.retry_after == (expected.retryAfter == "60")
        if actual.status == 200 { assert actual.body.hex() == expected.body }
        if expected.text != null {
          let body = json.decode(actual.body as Str)?.require(ErrorResponse)?
          let reference = json.decode(expected.text)?.require(ErrorResponse)?
          assert body == reference
        }
        with tally = sqlite.memory()? {
          meter.initialize(tally)
          let work = meter_call(meter_db, frame, fixture.NOW, tally)?
          let rows = meter.snapshot(tally)?
          assert expected.operations.len() == 1
          assert expected.operations[0].operation == "host.ingest"
          assert rows.read == 0 and expected.operations[0].rows.read == 0
          assert rows.written == expected.operations[0].rows.written
          assert expected.operations[0].rows.statements == node_statements[i]
          assert json.encode(work)? == json.encode(expected.operations[0].work)?
          assert expected.operations[0].work.inputBytes == frame.len()
          if names[i] == "malformed" { assert work.received == 0 and expected.operations[0].rows.written == 0 }
          if names[i] == "conflict" { assert work.rejected.conflict == 1 and work.persisted == 0 }
          if names[i] == "reject" { assert work.rejected.invalid_sample == 1 and work.persisted == 0 }
          if names[i] == "old" { assert work.rejected.too_old == 1 and work.persisted == 0 }
          if i == 0 { assert work.received == 1 and work.persisted == 1 and work.duplicate == 0 }
          if i == 1 { assert work.received == 1 and work.persisted == 0 and work.duplicate == 1 }
          if i == 0 { assert expected.operations[0].rows.written == 5 }
          if i == 1 { assert expected.operations[0].rows.written == 2 }
          if names[i] == "conflict" or names[i] == "reject" or names[i] == "old" { assert expected.operations[0].rows.written == 1 }
          if expected.status == 429 { assert work.received == 0 and expected.operations[0].rows.written == 0 }
        }
        let after = all_rows(native_db)?
        assert after == all_rows(meter_db)?
        assert fixture.snapshot(native_db)? == entry.snapshot
        assert fixture.snapshot(native_db)? == fixture.snapshot(meter_db)?
        let window = host_window(native_db)?
        assert window.window_count == counts[i]
        assert window.window_start_ms == fixture.NOW
        assert window.last_received_at_ms == fixture.NOW
        if i >= 2 { assert window.last_rejected_at_ms == fixture.NOW }
        if names[i] == "malformed" or expected.status == 429 { assert after == before }
        if i == 0 { assert changed(before, after) == ["host_history_versions", "hosts", "rollup_pending_hours", "rollups", "samples"] }
        if i == 1 or i == 6 { assert changed(before, after) == ["host_history_versions", "hosts"] }
        if i >= 2 and i <= 4 { assert changed(before, after) == ["hosts"] }
      }
      let later_entry = recorded[9]
      let later = fixture.NOW + 60000
      let frame = bytes.from_ints(later_entry.frame)?
      let actual = route_exchange(native_db, frame, later)?
      let expected = later_entry.expected
      assert expected.operations.len() == 1
      with tally = sqlite.memory()? {
        meter.initialize(tally)
        let work = meter_call(meter_db, frame, later, tally)?
        assert json.encode(work)? == json.encode(expected.operations[0].work)?
      }
      assert actual.status == 200 and expected.status == 200
      assert actual.body.hex() == expected.body
      assert all_rows(native_db)? == all_rows(meter_db)?
      assert fixture.snapshot(native_db)? == later_entry.snapshot
      assert fixture.snapshot(native_db)? == fixture.snapshot(meter_db)?
      let new_window = host_window(native_db)?
      assert new_window.window_start_ms == later and new_window.window_count == 1
      let mixed_entry = recorded[10]
      let mixed = bytes.from_ints(mixed_entry.frame)?
      let partial = route_exchange(native_db, mixed, later)?
      let result = mixed_entry.expected
      assert result.operations.len() == 1
      with tally = sqlite.memory()? {
        meter.initialize(tally)
        let work = meter_call(meter_db, mixed, later, tally)?
        assert json.encode(work)? == json.encode(result.operations[0].work)?
      }
      assert partial.status == 200 and result.status == 200
      assert partial.body.hex() == result.body
      assert result.operations[0].work.received == 2
      assert result.operations[0].work.duplicate == 1 and result.operations[0].work.rejected.invalid_sample == 1
      assert all_rows(native_db)? == all_rows(meter_db)?
      assert fixture.snapshot(native_db)? == mixed_entry.snapshot
      assert fixture.snapshot(native_db)? == fixture.snapshot(meter_db)?
    }
  }
}
