use fixture
use routes
use transport

type Counts = {written: Int}
type Operation = {rows: Counts}
type OracleResult = {status: Int, body: Str, text: Str?, retryAfter: Str?, operations: List[Operation]}
type Reply = {status: Int, body: Bytes, retry_after: Bool, written: Int}
type ErrorDetail = {code: Str, message: Str}
type Rejection = {seq: Str, code: Str}
type ErrorResponse = {error: ErrorDetail, rejected: List[Rejection]?}
type TableName = {name: Str}
type TableRows = {name: Str, rows: Str}
type HostWindow = {window_start_ms: Int, window_count: Int, last_received_at_ms: Int?, last_rejected_at_ms: Int?}
type Entry = {frame: List[Int], expected: OracleResult, snapshot: fixture.Snapshot}
type TriggerCase = {abort: Bool, expected: OracleResult, snapshot: fixture.Snapshot}
type LinuxRecorded = {first: OracleResult, first_snapshot: fixture.Snapshot, second: OracleResult, second_snapshot: fixture.Snapshot}
type NodeCheck = {status: Int}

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
    let written = db.query("SELECT total_changes()")?.rows[0][0].require(Int)?
    Reply(status: response.status, body: response.body, retry_after: response.retry_after_seconds == 60, written:)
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
    with root = fs.tempdir_in(p".work/tmp")? {
      let database = fixture.setup(root)?
      with db = sqlite.open(database)? {
        let _ = db.execute("CREATE TABLE ingest_audit (seq TEXT NOT NULL)")?
        let _ = db.execute("CREATE TRIGGER audit_sample AFTER INSERT ON samples BEGIN INSERT INTO ingest_audit VALUES (NEW.seq); END")?
        if item.abort { let _ = db.execute("CREATE TRIGGER abort_rollup BEFORE INSERT ON rollups BEGIN INSERT INTO ingest_audit VALUES ('failed'); SELECT RAISE(ABORT, 'injected'); END")? }
      }
      let before = all_rows(database)?
      let actual = route_exchange(database, frame, fixture.NOW)?
      assert actual.status == item.expected.status
      assert actual.written == item.expected.operations[0].rows.written
      assert fixture.snapshot(database)? == item.snapshot
      if item.abort {
        assert all_rows(database)? == before
      } else {
        with db = sqlite.open(database, mode: .ReadOnly)? {
          assert sqlite.rows(db, "SELECT seq FROM ingest_audit ORDER BY seq")?.len() == 1
        }
      }
    }
  }
}

test system_rows_and_multi_sample_rollups_write_as_node_did {
  let recorded = linux_recorded()?
  let frame = p"fixtures/v2/frames/linux-normal-system.stb2".read_bytes()?
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let first = route_exchange(database, frame, fixture.NOW)?
    assert first.status == recorded.first.status and first.written == recorded.first.operations[0].rows.written
    assert fixture.snapshot(database)? == recorded.first_snapshot
    let second = route_exchange(database, frame, fixture.NOW)?
    assert second.status == recorded.second.status and second.written == recorded.second.operations[0].rows.written
    assert fixture.snapshot(database)? == recorded.second_snapshot
  }
}

test refused_requests_write_nothing {
  let expected = pre_admission()?
  let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let before = all_rows(database)?
    let cases = [
      {method: "POST", media: "application/vnd.stats.ingest.v2", token: ""},
      {method: "POST", media: "application/vnd.stats.ingest.v2", token: "nft_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},
      {method: "POST", media: "application/json", token: fixture.TOKEN},
      {method: "PUT", media: "application/vnd.stats.ingest.v2", token: fixture.TOKEN},
    ]
    assert expected.len() == cases.len()
    for i in range(cases.len()) {
      let item = cases[i]
      let actual = route_exchange(database, frame, fixture.NOW, method: item.method, token: item.token, media: item.media)?
      assert actual.status == expected[i].status and actual.written == 0
    }
    assert all_rows(database)? == before
  }
}

test ingest_transitions_match_node_across_reopen {
  let recorded = entries()?
  let names = ["accept", "accept", "conflict", "reject", "old", "malformed", "accept", "accept", "accept", "later", "mixed"]
  let statuses = [200, 200, 400, 400, 400, 400, 200, 429, 429, 200, 200]
  let counts = [1, 2, 3, 4, 5, 5, 6, 6, 6, 1, 2]
  let later = fixture.NOW + 60000
  assert recorded.len() == names.len()
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    for i in range(names.len()) {
      let entry = recorded[i]
      let expected = entry.expected
      let now = if i < 9 { fixture.NOW } else { later }
      let before = all_rows(database)?
      let actual = route_exchange(database, bytes.from_ints(entry.frame)?, now)?
      assert expected.status == statuses[i]
      assert actual.status == expected.status
      assert actual.written == expected.operations[0].rows.written, names[i]
      assert actual.retry_after == (expected.retryAfter == "60")
      if actual.status == 200 { assert actual.body.hex() == expected.body }
      if expected.text != null {
        let body = json.decode(actual.body as Str)?.require(ErrorResponse)?
        let reference = json.decode(expected.text)?.require(ErrorResponse)?
        assert body == reference
      }
      let after = all_rows(database)?
      assert fixture.snapshot(database)? == entry.snapshot
      let window = host_window(database)?
      assert window.window_count == counts[i]
      assert window.window_start_ms == now
      assert window.last_received_at_ms == now
      if i >= 2 and i < 9 { assert window.last_rejected_at_ms == fixture.NOW }
      if names[i] == "malformed" or expected.status == 429 { assert after == before }
      if i == 0 { assert changed(before, after) == ["host_history_versions", "hosts", "rollup_pending_hours", "rollups", "samples"] }
      if i == 1 or i == 6 { assert changed(before, after) == ["host_history_versions", "hosts"] }
      if i >= 2 and i <= 4 { assert changed(before, after) == ["hosts"] }
    }
  }
}
