use fixture
use history_data
use history_rows
use history_window
use node_control

type Window = {collection: Str?, payloads: List[Str]}
enum Resolution { Minute, Hour }

proc load(database: Path, host_id: Str, from_ms: Int, to_ms: Int, resolution: Resolution) -> Result[Window, Error] {
  let kind: history_window.Resolution = if resolution == .Minute { .Minute } else { .Hourly }
  let window = history_window.Window(range: null, from_ms:, to_ms:, resolution: kind)
  let result = history_rows.load(database, host_id, window, fixture.NOW, false)?
  match result.source {
    history_data.Rolled(payloads) => Window(collection: result.collection, payloads:)
    history_data.Raw(_) => fail "expected rollup rows"
  }
}

type Bucket = {bucketMs: Int}
type Pending = {host_id: Str, hour_ms: Int}

proc execute(database: Path, statement: Str) {
  with db = sqlite.open(database, mode: .ReadWrite)? {
    let _ = db.execute(statement)?
  }
}

proc prepare(database: Path) {
  let hour = fixture.NOW / 3600000 * 3600000
  let before = hour - 30000
  let first = hour + 30000
  let last = hour + 120000
  let source = f"""{{"hostId":"{fixture.HOST}","bootId":"3f2a9c1e-8b7d-4c6a-9e5f-1a2b3c4d5e6f","samples":[{{"seq":"1","atMs":"{before}","monoMs":"1000","uptimeMs":"1000"}},{{"seq":"2","atMs":"{first}","monoMs":"2000","uptimeMs":"2000"}},{{"seq":"3","atMs":"{last}","monoMs":"3000","uptimeMs":"3000"}}]}}"""
  let frame = node_control.call(.Encode, database, source)?
  assert node_control.ingest(database, frame)? == b"STA2\x02\x03\x00\x00"
  execute(database, "UPDATE hosts SET collection = '{\"profile\":\"persistent\",\"sampleIntervalMs\":15000}' WHERE host_id = 'h_0123456789abcdef0123456789abcdef'")
  execute(database, "INSERT INTO hosts (host_id, name, token_hash, created_at_ms) VALUES ('other', 'other', 'unused', 0)")
  execute(database, "INSERT INTO rollup_pending_hours (host_id, hour_ms) VALUES ('other', 0)")
}

proc node(database: Path, host: Str, from_ms: Int, to_ms: Int, resolution: Resolution) -> Result[Window, Error] {
  let source = r"""
import { DatabaseSync } from 'node:sqlite';
import { InstallationCore } from './cloudflare/src/core/installation/installation.ts';
import { nodeSqlScopes } from './cloudflare/src/node/sql.ts';
const [path, host, from, to, resolution] = process.argv.slice(1);
const db = new DatabaseSync(path);
try {
  const scope = nodeSqlScopes(db);
  const sql = scope.open();
  const core = new InstallationCore({ sql: scope, clock: { now: () => 1793510460000 }, scheduler: { pending: async () => null, at: async () => {} }, operations: { invocation: () => {}, operation: () => {} }, probesServices: false }, { projects: () => '[]', deploymentsEnabled: () => false });
  const row = db.prepare('SELECT collection FROM hosts WHERE host_id = ?').get(host);
  if (!row) throw new Error('unknown host');
  core.historyBuilder(sql, host, Number(from), Number(to), {}, resolution, 1793510460000);
  const payloads = db.prepare('SELECT payload FROM rollups WHERE host_id = ? AND resolution = ? AND bucket_ms >= ? AND bucket_ms <= ? ORDER BY bucket_ms ASC').all(host, resolution, Number(from), Number(to)).map(row => row.payload);
  process.stdout.write(JSON.stringify({ collection: row.collection, payloads }));
} finally { db.close(); }
"""
  let first = f"{from_ms}"
  let last = f"{to_ms}"
  let kind = if resolution == .Minute { "1m" } else { "1h" }
  let result = run.capture --text node --input-type=module -e $source $database $host $first $last $kind
  fail "Node history builder failed" unless result.status.ok
  json.decode(result.stdout)?.require()?
}

proc pending(database: Path) -> Result[List[Pending], Error] {
  with db = sqlite.open(database, mode: .ReadOnly)? {
    sqlite.rows(db, "SELECT host_id, hour_ms FROM rollup_pending_hours ORDER BY host_id, hour_ms")?.require(List[Pending])?
  }?
}

test minute_and_hour_reads_match_node_and_preserve_other_hosts {
  with left = fs.tempdir_in(p".work/tmp")? {
    with right = fs.tempdir_in(p".work/tmp")? {
      let native = fixture.setup(left)?
      let reference = fixture.setup(right)?
      prepare(native)
      prepare(reference)
      let hour = fixture.NOW / 3600000 * 3600000
      let before = fixture.snapshot(native)?
      let minutes = load(native, fixture.HOST, hour - 60000, hour, .Minute)?
      let node_minutes = node(reference, fixture.HOST, hour - 60000, hour, .Minute)?
      assert minutes == node_minutes
      assert minutes.collection == """{"profile":"persistent","sampleIntervalMs":15000}"""
      assert minutes.payloads.len() == 2
      assert json.decode(minutes.payloads[0])?.require(Bucket)?.bucketMs == hour - 60000
      assert json.decode(minutes.payloads[1])?.require(Bucket)?.bucketMs == hour
      assert fixture.snapshot(native)? == before and fixture.snapshot(reference)? == before
      let one = load(native, fixture.HOST, hour, hour, .Minute)?
      assert one.payloads.len() == 1 and one.payloads[0] == minutes.payloads[1]
      assert one == node(reference, fixture.HOST, hour, hour, .Minute)?
      let bad_profile = "UPDATE hosts SET collection = '{' WHERE host_id = 'h_0123456789abcdef0123456789abcdef'"
      execute(native, bad_profile)
      execute(reference, bad_profile)
      let invalid_profile = fixture.snapshot(native)?
      assert load(native, fixture.HOST, hour, hour + 1, .Hour) is Err(_)
      assert node(reference, fixture.HOST, hour, hour + 1, .Hour) is Err(_)
      assert fixture.snapshot(native)? == invalid_profile and fixture.snapshot(reference)? == invalid_profile
      let restore = "UPDATE hosts SET collection = '{\"profile\":\"persistent\",\"sampleIntervalMs\":15000}' WHERE host_id = 'h_0123456789abcdef0123456789abcdef'"
      execute(native, restore)
      execute(reference, restore)
      let trigger = "CREATE TRIGGER stop_delete BEFORE DELETE ON rollup_pending_hours WHEN OLD.host_id = 'h_0123456789abcdef0123456789abcdef' BEGIN SELECT RAISE(ABORT, 'leave pending'); END"
      execute(native, trigger)
      execute(reference, trigger)
      assert load(native, fixture.HOST, hour, hour + 1, .Hour) is Err(_)
      assert node(reference, fixture.HOST, hour, hour + 1, .Hour) is Err(_)
      assert fixture.snapshot(native)? == before and fixture.snapshot(reference)? == before
      execute(native, "DROP TRIGGER stop_delete")
      execute(reference, "DROP TRIGGER stop_delete")
      let selected = load(native, fixture.HOST, hour, hour + 1, .Hour)?
      let expected = node(reference, fixture.HOST, hour, hour + 1, .Hour)?
      assert selected == expected and selected.payloads.len() == 1
      assert json.decode(selected.payloads[0])?.require(Bucket)?.bucketMs == hour
      assert fixture.snapshot(native)? == fixture.snapshot(reference)?
      assert pending(native)? == [Pending("other", 0)]
      let whole = load(native, fixture.HOST, hour - 3600000, hour, .Hour)?
      assert whole == node(reference, fixture.HOST, hour - 3600000, hour, .Hour)?
      assert whole.payloads.len() == 2
      assert json.decode(whole.payloads[0])?.require(Bucket)?.bucketMs == hour - 3600000
      assert json.decode(whole.payloads[1])?.require(Bucket)?.bucketMs == hour
      let after = fixture.snapshot(native)?
      assert load(native, "missing", hour, hour + 1, .Hour) is Err(_)
      assert node(reference, "missing", hour, hour + 1, .Hour) is Err(_)
      assert load(native, fixture.HOST, -1, hour, .Minute) is Err(_)
      assert load(native, fixture.HOST, hour + 1, hour, .Hour) is Err(_)
      assert load(native, fixture.HOST, 0, 2592000001, .Hour) is Err(_)
      assert load(native, fixture.HOST, 0, 2592000000, .Minute) is Ok(_)
      assert load(native, fixture.HOST, 9007199254740991, 9007199254740991, .Minute) is Ok(_)
      assert load(native, fixture.HOST, 9007199254740992, 9007199254740992, .Minute) is Err(_)
      assert fixture.snapshot(native)? == after
    }
  }
}

proc seed_maximum(native: Path, reference: Path) {
  let now = fixture.NOW
  let source = f"""{{"hostId":"{fixture.HOST}","bootId":"3f2a9c1e-8b7d-4c6a-9e5f-1a2b3c4d5e6f","samples":[{{"seq":"1","atMs":"{now}","monoMs":"1","uptimeMs":"18446744073709551615"}}]}}"""
  let frame = node_control.call(.Encode, native, source)?
  assert node_control.ingest(native, frame)? == node_control.ingest(reference, frame)?
}

test maximum_u64_uptime_minute_matches_node {
  with left = fs.tempdir_in(p".work/tmp")? {
    with right = fs.tempdir_in(p".work/tmp")? {
      let native = fixture.setup(left)?
      let reference = fixture.setup(right)?
      let now = fixture.NOW
      seed_maximum(native, reference)
      let minute = now / 60000 * 60000
      let actual = load(native, fixture.HOST, minute, minute, .Minute)?
      assert actual == node(reference, fixture.HOST, minute, minute, .Minute)?
      assert actual.payloads.len() == 1
    }
  }
}

test maximum_u64_uptime_hour_matches_node {
  with left = fs.tempdir_in(p".work/tmp")? {
    with right = fs.tempdir_in(p".work/tmp")? {
      let native = fixture.setup(left)?
      let reference = fixture.setup(right)?
      seed_maximum(native, reference)
      let hour = fixture.NOW / 3600000 * 3600000
      let expected_hour = node(reference, fixture.HOST, hour, hour, .Hour)?
      let actual_hour = load(native, fixture.HOST, hour, hour, .Hour)?
      assert actual_hour == expected_hour
    }
  }
}

test corrupt_selected_payload_fails_after_hour_finalization_like_node {
  with left = fs.tempdir_in(p".work/tmp")? {
    with right = fs.tempdir_in(p".work/tmp")? {
      let native = fixture.setup(left)?
      let reference = fixture.setup(right)?
      prepare(native)
      prepare(reference)
      let hour = fixture.NOW / 3600000 * 3600000
      let corrupt = hour - 7200000
      let insert = f"INSERT INTO rollups (host_id, resolution, bucket_ms, coverage_ms, partial, payload) VALUES ('{fixture.HOST}', '1h', {corrupt}, 0, 1, '{{')"
      execute(native, insert)
      execute(reference, insert)
      assert load(native, fixture.HOST, corrupt, hour, .Hour) is Err(_)
      assert node(reference, fixture.HOST, corrupt, hour, .Hour) is Err(_)
      assert fixture.snapshot(native)? == fixture.snapshot(reference)?
      assert pending(native)? == [Pending("other", 0)]
      let remove = f"DELETE FROM rollups WHERE host_id = '{fixture.HOST}' AND resolution = '1h' AND bucket_ms = {corrupt}"
      execute(native, remove)
      execute(reference, remove)
      assert load(native, fixture.HOST, corrupt, hour, .Hour)? == node(reference, fixture.HOST, corrupt, hour, .Hour)?
      assert fixture.snapshot(native)? == fixture.snapshot(reference)?
    }
  }
}
