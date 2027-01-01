use fixture
use node_control
use receiver

type Reply = {status: Int, body: Bytes}
type NodeReply = {status: Int, body: Str, text: Str?}
type ErrorDetail = {code: Str, message: Str}
type Rejection = {seq: Str, code: Str}
type ErrorResponse = {error: ErrorDetail, rejected: List[Rejection]?}
type Pending = {hour_ms: Int}
type Sample = {seq: Str, elapsed_ms: Int, delta: Str}
type Step = {frame: Bytes, now: Int, status: Int, ack: Bytes?}
type TableName = {name: Str}
type TableRows = {name: Str, rows: Str}

pure sample(seq: Int, at: Int, mono: Int, value: Int) -> Str {
  f"""{{"seq":"{seq}","atMs":"{at}","monoMs":"{mono}","cpu":{{"user":"{value}","system":"{value}","idle":"{value}","total":"{value}"}},"uptimeMs":"{mono}"}}"""
}

proc frame(database: Path, samples: List[Str]) -> Result[Bytes, Error] {
  let payload = samples.join(",")
  let source = f"""{{"hostId":"{fixture.HOST}","bootId":"3f2a9c1e-8b7d-4c6a-9e5f-1a2b3c4d5e6f","samples":[{payload}]}}"""
  node_control.call(.Encode, database, source)
}

proc node(database: Path, body: Bytes, now: Int) -> Result[NodeReply, Error] {
  let result = node_control.call(.Send, database, body.hex(), now)?.utf8()?
  json.decode(result)?.require()?
}

proc native(database: Path, body: Bytes, now: Int) -> Result[Reply, Error] {
  let listener = net.listen("127.0.0.1", 0)?
  let client = net.connect("127.0.0.1", listener.port, timeout: 5s)?
  let server = listener.accept(timeout: 5s)?
  let token = fixture.TOKEN
  let length = body.len()
  let header = f"POST /ingest/v2/batches HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {token}\r\nContent-Type: application/vnd.stats.ingest.v2\r\nContent-Length: {length}\r\n\r\n"
  client.send(bytes.concat([bytes.from_text(header), body]), timeout: 5s)
  receiver.serve(server, database, "synthetic-gateway", now)
  server.close()
  var response = b""
  while true {
    let chunk = client.recv(65536, timeout: 5s)?
    break when chunk.is_empty()
    response = bytes.concat([response, chunk])
  }
  client.close()
  guard let end = response.find(b"\r\n\r\n") else { fail "missing response header" }
  let head = response[..end] as Str
  Reply(head[9..12] as Int, response[end + 4..])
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

proc compare(native_first: Bool) {
  with root = fs.tempdir_in(p".work/tmp")? {
    with reference_root = fs.tempdir_in(p".work/tmp")? {
      let mixed_db = fixture.setup(root)?
      let reference = fixture.setup(reference_root)?
      let hour = fixture.NOW / 3600000 * 3600000
      let one = sample(1, hour - 30000, 1000, 10)
      let two = sample(2, hour - 10000, 2000, 20)
      let three = sample(3, hour + 30000, 3000, 30)
      let four = sample(4, hour + 60000, 4000, 40)
      let conflict = sample(2, hour - 10000, 2000, 21)
      let steps = [
        Step(frame: frame(reference, [one])?, now: fixture.NOW, status: 200, ack: b"STA2\x02\x01\x00\x00"),
        Step(frame: frame(reference, [three])?, now: fixture.NOW, status: 200, ack: b"STA2\x02\x01\x00\x00"),
        Step(frame: frame(reference, [two])?, now: fixture.NOW, status: 200, ack: b"STA2\x02\x01\x00\x00"),
        Step(frame: frame(reference, [one])?, now: fixture.NOW, status: 200, ack: b"STA2\x02\x00\x01\x00"),
        Step(frame: frame(reference, [two, three, four])?, now: fixture.NOW, status: 200, ack: b"STA2\x02\x01\x02\x00"),
        Step(frame: frame(reference, [one])?, now: fixture.NOW + 60000, status: 200, ack: b"STA2\x02\x00\x01\x00"),
        Step(frame: frame(reference, [conflict])?, now: fixture.NOW + 60000, status: 400, ack: null),
        Step(frame: frame(reference, [one])?, now: fixture.NOW + 172800001, status: 400, ack: null),
      ]
      for i in range(steps.len()) {
        let step = steps[i]
        let before = fixture.snapshot(mixed_db)?
        let expected = node(reference, step.frame, step.now)?
        let even = i % 2 == 0
        let use_native = even == native_first
        let actual = if use_native {
          native(mixed_db, step.frame, step.now)?
        } else {
          let result = node(mixed_db, step.frame, step.now)?
          assert result.status == expected.status and result.body == expected.body and result.text == expected.text
          Reply(result.status, b"")
        }
        assert expected.status == step.status and actual.status == expected.status
        if let ack = step.ack {
          assert expected.body == ack.hex()
          if use_native { assert actual.body == ack }
        } else {
          guard let text = expected.text else { fail "missing Node rejection" }
          let expected_error = json.decode(text)?.require(ErrorResponse)?
          if i == 6 { assert expected_error.error.code == "conflict" }
          if i == 7 { assert expected_error.error.code == "too_old" }
          if use_native {
            let actual_error = json.decode(actual.body as Str)?.require(ErrorResponse)?
            assert actual_error == expected_error
          }
        }
        let after = fixture.snapshot(mixed_db)?
        assert after == fixture.snapshot(reference)?
        assert all_rows(mixed_db)? == all_rows(reference)?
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
}

test consecutive_writers_match_node_across_hour_boundary {
  compare(true)
  compare(false)
}
