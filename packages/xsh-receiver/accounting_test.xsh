use fixture
use node_control
use operation
use receiver

type Rejections = {invalid_sample: Int, too_old: Int, conflict: Int}
type Work = {received: Int, persisted: Int, duplicate: Int, rejected: Rejections, inputBytes: Int}
type Counts = {read: Int, written: Int, statements: Int}
type Operation = {operation: Str, work: Work, rows: Counts, durationMs: Int?}
type OracleResult = {status: Int, body: Str, text: Str?, retryAfter: Str?, operations: List[Operation]}
type Reply = {status: Int, body: Bytes, retry_after: Bool, work: operation.Work?, summary: operation.Summary}
type ErrorDetail = {code: Str, message: Str}
type Rejection = {seq: Str, code: Str}
type ErrorResponse = {error: ErrorDetail, rejected: List[Rejection]?}
type TableName = {name: Str}
type TableRows = {name: Str, rows: Str}
type HostWindow = {window_start_ms: Int, window_count: Int, last_received_at_ms: Int?, last_rejected_at_ms: Int?}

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

proc node(command: Str, database: Path, scenario: Str, now: Int) -> Result[Bytes, Error] {
  fail "invalid accounting scenario" unless scenario in ["accept", "reject", "old", "conflict", "malformed", "mixed"]
  fail "invalid accounting clock" if now < 172800001 or now > 9007199254440990
  node_control.validate(database)
  let sequence = if scenario == "reject" { "9" } else if scenario == "old" { "8" } else { "1" }
  let at = if scenario == "reject" { now + 300001 } else if scenario == "old" { now - 172800001 } else { fixture.NOW }
  let uptime = if scenario == "conflict" { "11" } else { "10" }
  let sample = f"""{{"seq":"{sequence}","atMs":"{at}","monoMs":"1","cpuCount":8,"uptimeMs":"{uptime}"}}"""
  let invalid_at = now + 300001
  let samples = if scenario == "mixed" { f"""{sample},{{"seq":"9","atMs":"{invalid_at}","monoMs":"1","cpuCount":8,"uptimeMs":"10"}}""" } else { sample }
  let batch = f"""{{"hostId":"{fixture.HOST}","bootId":"3f2a9c1e-8b7d-4c6a-9e5f-1a2b3c4d5e6f","samples":[{samples}]}}"""
  let frame = if scenario == "malformed" { b"broken" } else { node_control.call(.Encode, database, batch, now)? }
  match command {
    "frame" => frame,
    "send" => node_control.call(.Send, database, frame.hex(), now)?,
    else => fail "invalid accounting command",
  }
}

proc native(database: Path, frame: Bytes, now: Int, method = "POST", token = fixture.TOKEN, media = "application/vnd.stats.ingest.v2") -> Result[Reply, Error] {
  let listener = net.listen("127.0.0.1", 0)?
  let client = net.connect("127.0.0.1", listener.port, timeout: 2s)?
  let server = listener.accept(timeout: 2s)?
  let length = frame.len()
  let authorization = if token.is_empty() { "" } else { f"Authorization: Bearer {token}\r\n" }
  let headers = f"{method} /ingest/v2/batches HTTP/1.1\r\nHost: localhost\r\n{authorization}Content-Type: {media}\r\nContent-Length: {length}\r\n\r\n"
  client.send(bytes.concat([bytes.from_text(headers), frame]), timeout: 2s)
  let observed = receiver.serve_observed(server, database, "synthetic-gateway", now)?
  observed.delivery?
  guard let summary = observed.summary else { fail "missing operation summary" }
  guard let measured = observed.work else { fail "missing host.ingest work" }
  let work = if measured is Ok(_) { measured? } else { summary.work }
  server.close()
  var output = b""
  while true {
    let chunk = client.recv(65536, timeout: 2s)?
    break when chunk.is_empty()
    output = bytes.concat([output, chunk])
  }
  guard let end = output.find(b"\r\n\r\n") else { fail "missing response header" }
  let head = output[..end] as Str
  let status = head[9..12] as Int
  Ok(Reply(status:, body: output[end + 4..], retry_after: head.find("\r\nRetry-After: 60\r\n") != null, work:, summary:))
}

test writes_include_triggers_and_aborted_transactions_match_node {
  for abort in [false, true] {
    with native_root = fs.tempdir_in(p".work/tmp")? {
      with node_root = fs.tempdir_in(p".work/tmp")? {
        let native_db = fixture.setup(native_root)?
        let node_db = fixture.setup(node_root)?
        for path_value in [native_db, node_db] {
          with db = sqlite.open(path_value)? {
            let _ = db.execute("CREATE TABLE ingest_audit (seq TEXT NOT NULL)")?
            let _ = db.execute("CREATE TRIGGER audit_sample AFTER INSERT ON samples BEGIN INSERT INTO ingest_audit VALUES (NEW.seq); END")?
            if abort { let _ = db.execute("CREATE TRIGGER abort_rollup BEFORE INSERT ON rollups BEGIN INSERT INTO ingest_audit VALUES ('failed'); SELECT RAISE(ABORT, 'injected'); END")? }
          }
        }
        let before = all_rows(native_db)?
        let frame = node("frame", node_db, "accept", fixture.NOW)?
        let actual = native(native_db, frame, fixture.NOW)?
        let expected = json.decode(node("send", node_db, "accept", fixture.NOW)?.utf8()?)?.require(OracleResult)?
        assert expected.operations.len() == 1
        let op = expected.operations[0]
        assert actual.status == expected.status
        assert actual.summary.rows.read == 0 and op.rows.read == 0
        assert actual.summary.rows.written == op.rows.written
        assert json.encode(actual.summary.work)? == json.encode(op.work)?
        assert actual.summary.durationMs >= 0
        assert all_rows(native_db)? == all_rows(node_db)?
        if abort {
          assert actual.status == 500 and actual.summary.rows.written == 5
          assert actual.summary.work.received == 1 and actual.summary.work.persisted == 0
          assert all_rows(native_db)? == before
        } else {
          assert actual.status == 200 and actual.summary.rows.written == 6
        }
      }
    }
  }
}

test system_rows_and_multi_sample_rollup_are_metered {
  with native_root = fs.tempdir_in(p".work/tmp")? {
    with node_root = fs.tempdir_in(p".work/tmp")? {
      let native_db = fixture.setup(native_root)?
      let node_db = fixture.setup(node_root)?
      let frame = p"fixtures/v2/frames/linux-normal-system.stb2".read_bytes()?
      for _ in range(2) {
        let actual = native(native_db, frame, fixture.NOW)?
        let response = node_control.call(.Send, node_db, frame.hex(), fixture.NOW)?
        let expected = json.decode(response as Str)?.require(OracleResult)?
        assert expected.operations.len() == 1
        assert actual.status == 200 and expected.status == 200
        assert actual.summary.rows.read == 0 and expected.operations[0].rows.read == 0
        assert actual.summary.rows.written == expected.operations[0].rows.written
        assert json.encode(actual.summary.work)? == json.encode(expected.operations[0].work)?
        assert all_rows(native_db)? == all_rows(node_db)?
      }
    }
  }
}

type NodeCheck = {status: Int, work: Work, rows: Counts}

test pre_admission_work_matches_production_node {
  with native_root = fs.tempdir_in(p".work/tmp")? {
    with node_root = fs.tempdir_in(p".work/tmp")? {
      let native_db = fixture.setup(native_root)?
      let node_db = fixture.setup(node_root)?
      let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
      let source = r"""
import { DatabaseSync } from 'node:sqlite';
import { InstallationCore } from './cloudflare/src/core/installation/installation.ts';
import { nodeSqlScopes } from './cloudflare/src/node/sql.ts';
const db = new DatabaseSync(process.argv[1]);
const frame = Buffer.from(process.argv[2], 'hex');
const cases = [
  { method: 'POST', media: 'application/vnd.stats.ingest.v2', token: '' },
  { method: 'POST', media: 'application/vnd.stats.ingest.v2', token: 'nft_' + 'b'.repeat(43) },
  { method: 'POST', media: 'application/json', token: 'nft_' + 'a'.repeat(43) },
  { method: 'PUT', media: 'application/vnd.stats.ingest.v2', token: 'nft_' + 'a'.repeat(43) }
];
try {
  const results = [];
  for (const item of cases) {
    const operations = [];
    const core = new InstallationCore({ sql: nodeSqlScopes(db), clock: { now: () => 1793510460000 }, scheduler: { pending: async () => null, at: async () => {} }, operations: { invocation: () => {}, operation: value => operations.push(value) }, probesServices: false }, { projects: () => '[]', deploymentsEnabled: () => false });
    const headers = { 'content-type': item.media, ...(item.token ? { authorization: `Bearer ${item.token}` } : {}) };
    const response = await core.fetch(new Request('https://installation/ingest', { method: item.method, headers, body: frame }));
    if (operations.length !== 1 || operations[0].operation !== 'host.ingest') throw new Error('missing host.ingest');
    results.push({ status: response.status, work: operations[0].work, rows: operations[0].rows });
  }
  process.stdout.write(JSON.stringify(results));
} finally { db.close(); }
"""
      let encoded = frame.hex()
      let output = run.text node --input-type=module -e $source $node_db $encoded
      let expected = json.decode(output)?.require(List[NodeCheck])?
      let actual = [native(native_db, frame, fixture.NOW, token: "")?, native(native_db, frame, fixture.NOW, token: "nft_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")?, native(native_db, frame, fixture.NOW, media: "application/json")?, native(native_db, frame, fixture.NOW, method: "PUT")?]
      assert actual.len() == expected.len()
      for i in range(actual.len()) {
        assert actual[i].status == expected[i].status
        assert json.encode(actual[i].work)? == json.encode(expected[i].work)?
        assert actual[i].summary.rows.read == 0 and expected[i].rows.read == 0
        assert actual[i].summary.rows.written == expected[i].rows.written
        assert actual[i].summary.durationMs >= 0
      }
      assert all_rows(native_db)? == all_rows(node_db)?
    }
  }
}

test committed_summary_survives_failed_response_delivery {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let frame = node("frame", database, "accept", fixture.NOW)?
    let listener = net.listen("127.0.0.1", 0)?
    let client = net.connect("127.0.0.1", listener.port, timeout: 2s)?
    let server = listener.accept(timeout: 2s)?
    let token = fixture.TOKEN
    let length = frame.len()
    let headers = f"POST /ingest/v2/batches HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {token}\r\nContent-Type: application/vnd.stats.ingest.v2\r\nContent-Length: {length}\r\n\r\n"
    client.send(bytes.concat([bytes.from_text(headers), frame]), timeout: 2s)
    server.shutdown()
    let result = receiver.serve_observed(server, database, "synthetic-gateway", fixture.NOW)?
    assert result.delivery is Err(_)
    guard let summary = result.summary else { fail "missing operation summary" }
    assert summary.work.persisted == 1 and summary.work.received == 1
    assert summary.rows.written == 5 and summary.rows.read == 0
    with db = sqlite.open(database, mode: .ReadOnly)? {
      assert sqlite.rows(db, "SELECT seq FROM samples")?.len() == 1
    }
    server.close()
    client.close()
  }
}

test accounting_transitions_match_node_across_reopen [fs, process, net, time, error] {
  with native_root = fs.tempdir_in(p".work/tmp")? {
    with node_root = fs.tempdir_in(p".work/tmp")? {
      let native_db = fixture.setup(native_root)?
      let node_db = fixture.setup(node_root)?
      let names = ["accept", "accept", "conflict", "reject", "old", "malformed", "accept", "accept", "accept"]
      let statuses = [200, 200, 400, 400, 400, 400, 200, 429, 429]
      let counts = [1, 2, 3, 4, 5, 5, 6, 6, 6]
      # The initial and transaction-local maintenance checks are counted.
      let native_statements = [14, 6, 5, 4, 4, 1, 6, 3, 3]
      let node_statements = [14, 6, 5, 4, 4, 1, 6, 3, 3]
      for i in range(names.len()) {
        let before = all_rows(native_db)?
        let frame = node("frame", node_db, names[i], fixture.NOW)?
        let actual = native(native_db, frame, fixture.NOW)?
        let response = node("send", node_db, names[i], fixture.NOW)?.utf8()?
        let expected = json.decode(response)?.require(OracleResult)?
        assert expected.status == statuses[i]
        assert actual.status == expected.status
        assert actual.retry_after == (expected.retryAfter == "60")
        if actual.status == 200 { assert actual.body.hex() == expected.body }
        if expected.text != null {
          let body = json.decode(actual.body as Str)?.require(ErrorResponse)?
          let reference = json.decode(expected.text)?.require(ErrorResponse)?
          assert body == reference
        }
        let after = all_rows(native_db)?
        assert after == all_rows(node_db)?
        let window = host_window(native_db)?
        assert window.window_count == counts[i]
        assert window.window_start_ms == fixture.NOW
        assert window.last_received_at_ms == fixture.NOW
        if i >= 2 { assert window.last_rejected_at_ms == fixture.NOW }
        if names[i] == "malformed" or expected.status == 429 { assert after == before }
        if i == 0 { assert changed(before, after) == ["host_history_versions", "hosts", "rollup_pending_hours", "rollups", "samples"] }
        if i == 1 or i == 6 { assert changed(before, after) == ["host_history_versions", "hosts"] }
        if i >= 2 and i <= 4 { assert changed(before, after) == ["hosts"] }
        assert expected.operations.len() == 1
        let work = expected.operations[0].work
        assert expected.operations[0].operation == "host.ingest"
        assert actual.summary.operation == .HostIngest
        assert actual.work != null and json.encode(actual.work)? == json.encode(work)?
        assert actual.summary.work == actual.work
        assert actual.summary.rows.read == 0 and expected.operations[0].rows.read == 0
        assert actual.summary.rows.written == expected.operations[0].rows.written
        assert actual.summary.rows.statements == native_statements[i]
        assert expected.operations[0].rows.statements == node_statements[i]
        assert actual.summary.durationMs >= 0
        assert work.inputBytes == frame.len()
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
      let later = fixture.NOW + 60000
      let frame = node("frame", node_db, "accept", later)?
      let actual = native(native_db, frame, later)?
      let response = node("send", node_db, "accept", later)?.utf8()?
      let expected = json.decode(response)?.require(OracleResult)?
      assert expected.operations.len() == 1
      assert actual.work != null and json.encode(actual.work)? == json.encode(expected.operations[0].work)?
      assert actual.status == 200 and expected.status == 200
      assert actual.body.hex() == expected.body
      assert all_rows(native_db)? == all_rows(node_db)?
      let new_window = host_window(native_db)?
      assert new_window.window_start_ms == later and new_window.window_count == 1
      let mixed = node("frame", node_db, "mixed", later)?
      let partial = native(native_db, mixed, later)?
      let result = json.decode(node("send", node_db, "mixed", later)?.utf8()?)?.require(OracleResult)?
      assert result.operations.len() == 1
      assert partial.work != null and json.encode(partial.work)? == json.encode(result.operations[0].work)?
      assert partial.status == 200 and result.status == 200
      assert partial.body.hex() == result.body
      assert result.operations[0].work.received == 2
      assert result.operations[0].work.duplicate == 1 and result.operations[0].work.rejected.invalid_sample == 1
      assert all_rows(native_db)? == all_rows(node_db)?
    }
  }
}
