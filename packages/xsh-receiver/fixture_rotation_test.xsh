use fixture
use routes
use transport

type Reply = {status: Int, body: Bytes}
type ErrorDetail = {code: Str, message: Str}
type Rejection = {seq: Str, code: Str}
type ErrorResponse = {error: ErrorDetail, rejected: List[Rejection]?}
type Pending = {hour_ms: Int}
type Sample = {seq: Str, elapsed_ms: Int, delta: Str}
type StepRecord = {frame: List[Int], now: Int, status: Int, body: Str, text: Str?, snapshot: fixture.Snapshot, all_rows: Str}
type TableName = {name: Str}
type TableRows = {name: Str, rows: Str}

proc clock_now() -> Int { fixture.NOW }
proc clock_minute() -> Int { fixture.NOW + 60000 }
proc clock_old() -> Int { fixture.NOW + 172800001 }

proc deliver(database: Path, body: Bytes, now: Int) -> Result[Reply, Error] {
  let request = transport.Request(method: "POST", target: "/ingest/v2/batches", authorization: f"Bearer {fixture.TOKEN}", content_type: "application/vnd.stats.ingest.v2", encoding: null, gateway_secret: null, tailnet_identity: null, body:)
  with db = sqlite.open(database, mode: .ReadWrite)? {
    let result = if now == fixture.NOW { routes.handle(request, db, null, clock_now) } else if now == fixture.NOW + 60000 { routes.handle(request, db, null, clock_minute) } else { routes.handle(request, db, null, clock_old) }
    match result {
      Ok(response) => Reply(status: response.status, body: response.body)
      Err(_) => Reply(status: 500, body: b"{\"error\":{\"code\":\"internal\",\"message\":\"internal error\"}}")
    }
  }
}

proc pending(database: Path) -> Result[List[Pending], Error] {
  with db = sqlite.open(database, mode: .ReadOnly)? {
    sqlite.rows(db, "SELECT hour_ms FROM rollup_pending_hours WHERE host_id = ? ORDER BY hour_ms", [fixture.HOST])?.require(List[Pending])?
  }?
}

proc all_rows(database: Path) -> Result[List[TableRows], Error] {
  with db = sqlite.open(database, mode: .ReadOnly)? {
    let tables = sqlite.rows(db, "SELECT name FROM sqlite_schema WHERE type = 'table' ORDER BY name")?.require(List[TableName])?
    collect {
      for table in tables {
        fail "invalid fixture table name" unless rx"\A[a-z_][a-z0-9_]*\z".matches(table.name)
        let columns = sqlite.rows(db, "SELECT name FROM pragma_table_info(?)", [table.name])?.require(List[TableName])?
        fail "fixture table has no columns" when columns.is_empty()
        let order = [f"{i + 1}" for i in range(columns.len())].join(",")
        let query = f"SELECT * FROM \"{table.name}\" ORDER BY {order}"
        yield TableRows(name: table.name, rows: json.encode(sqlite.rows(db, query)?)?)
      }
    }
  }?
}

proc stored_samples(database: Path) -> Result[List[Sample], Error] {
  with db = sqlite.open(database, mode: .ReadOnly)? {
    sqlite.rows(db, "SELECT seq, elapsed_ms, delta FROM samples WHERE host_id = ? ORDER BY mono_ms", [fixture.HOST])?.require(List[Sample])?
  }?
}

test consecutive_writers_match_node_across_hour_boundary {
  let steps = json.decode(p"packages/xsh-receiver/fixtures/node/fixture_rotation_test/steps.json".read_text()?)?.require(List[StepRecord])?
  assert steps.len() == 8
  let statuses = [200, 200, 200, 200, 200, 200, 400, 400]
  let acks: List[Bytes?] = [b"STA2\x02\x01\x00\x00", b"STA2\x02\x01\x00\x00", b"STA2\x02\x01\x00\x00", b"STA2\x02\x00\x01\x00", b"STA2\x02\x01\x02\x00", b"STA2\x02\x00\x01\x00", null, null]
  with root = fs.tempdir_in(p".work/tmp")? {
    let mixed_db = fixture.setup(root)?
    let hour = fixture.NOW / 3600000 * 3600000
    for i in range(steps.len()) {
      let step = steps[i]
      let before = fixture.snapshot(mixed_db)?
      let frame = bytes.from_ints(step.frame)?
      let actual = deliver(mixed_db, frame, step.now)?
      let expected = step
      assert expected.status == statuses[i] and actual.status == expected.status
      if let ack = acks[i] {
        assert expected.body == ack.hex()
        assert actual.body == ack
      } else {
        guard let text = expected.text else { fail "missing Node rejection" }
        let expected_error = json.decode(text)?.require(ErrorResponse)?
        if i == 6 { assert expected_error.error.code == "conflict" }
        if i == 7 { assert expected_error.error.code == "too_old" }
        let actual_error = json.decode(actual.body as Str)?.require(ErrorResponse)?
        assert actual_error == expected_error
      }
      let after = fixture.snapshot(mixed_db)?
      assert after == step.snapshot
      assert all_rows(mixed_db)? == json.decode(step.all_rows)?.require(List[TableRows])?
      if i in [3, 5, 6, 7] { assert after.samples == before.samples and after.rollups == before.rollups and after.pending == before.pending }
      let hours = pending(mixed_db)?
      if i == 0 { assert hours == [Pending(hour - 3600000)] }
      if i > 0 { assert hours == [Pending(hour - 3600000), Pending(hour)] }
      let rows = stored_samples(mixed_db)?
      if i == 1 { assert rows.len() == 2 and rows[1].seq == "3" and rows[1].elapsed_ms == 2000 }
      if i == 2 {
        assert rows.len() == 3
        assert rows[0].seq == "1" and rows[1].seq == "2" and rows[2].seq == "3"
        assert rows[1].elapsed_ms == 1000 and rows[2].elapsed_ms == 1000
        assert rows[2].delta == """{"intervalMs":1000,"cpu":{"user":"10","system":"10","idle":"10","total":"10"},"disks":{},"nets":{}}"""
      }
      if i >= 4 { assert rows.len() == 4 }
    }
  }
}
