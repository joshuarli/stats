use fixture
use history_data
use history_rows
use history_window
use storage
use wire

type Window = {collection: Str?, payloads: List[Str]}
type Windows = {minute_before: Window, minute_one: Window, selected_hour: Window, whole: Window, max_minute: Window, max_hour: Window, corrupt_error: Bool, corrupt_removed: Window}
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

proc windows() -> Result[Windows, Error] {
  json.decode(p"packages/xsh-receiver/fixtures/node/rolled_rows_test/windows.json".read_text()?)?.require(Windows)?
}

proc snapshot_file(name: Str) -> Result[fixture.Snapshot, Error] {
  json.decode(fp"packages/xsh-receiver/fixtures/node/rolled_rows_test/{name}".read_text()?)?.require(fixture.Snapshot)?
}

proc execute(database: Path, statement: Str) {
  with db = sqlite.open(database, mode: .ReadWrite)? {
    let _ = db.execute(statement)?
  }
}

proc prepare(database: Path) {
  p"packages/xsh-receiver/fixtures/node/setup.sqlite".copy(to: database)?
  let frame = p"packages/xsh-receiver/fixtures/node/rolled_rows_test/prepare_frame.bin".read_bytes()?
  let outcome = storage.ingest(database, fixture.TOKEN, wire.decode(frame)?, fixture.NOW)?
  assert wire.ack(outcome.accepted, outcome.duplicates, outcome.rejected)? == b"STA2\x02\x03\x00\x00"
  execute(database, "UPDATE hosts SET collection = '{\"profile\":\"persistent\",\"sampleIntervalMs\":15000}' WHERE host_id = 'h_0123456789abcdef0123456789abcdef'")
  execute(database, "INSERT INTO hosts (host_id, name, token_hash, created_at_ms) VALUES ('other', 'other', 'unused', 0)")
  execute(database, "INSERT INTO rollup_pending_hours (host_id, hour_ms) VALUES ('other', 0)")
}

proc pending(database: Path) -> Result[List[Pending], Error] {
  with db = sqlite.open(database, mode: .ReadOnly)? {
    sqlite.rows(db, "SELECT host_id, hour_ms FROM rollup_pending_hours ORDER BY host_id, hour_ms")?.require(List[Pending])?
  }?
}

proc seed_maximum(database: Path) {
  p"packages/xsh-receiver/fixtures/node/setup.sqlite".copy(to: database)?
  let frame = p"packages/xsh-receiver/fixtures/node/rolled_rows_test/max_frame.bin".read_bytes()?
  let outcome = storage.ingest(database, fixture.TOKEN, wire.decode(frame)?, fixture.NOW)?
  assert outcome.accepted == 1 and outcome.duplicates == 0 and outcome.rejected.is_empty()
}

test minute_and_hour_reads_match_node_and_preserve_other_hosts {
  with root = fs.tempdir_in(p".work/tmp")? {
    let native = root.host_path()? / "stats.sqlite"
    prepare(native)
    let hour = fixture.NOW / 3600000 * 3600000
    let before = fixture.snapshot(native)?
    let minutes = load(native, fixture.HOST, hour - 60000, hour, .Minute)?
    let node_minutes = windows()?.minute_before
    assert minutes == node_minutes
    assert minutes.collection == """{"profile":"persistent","sampleIntervalMs":15000}"""
    assert minutes.payloads.len() == 2
    assert json.decode(minutes.payloads[0])?.require(Bucket)?.bucketMs == hour - 60000
    assert json.decode(minutes.payloads[1])?.require(Bucket)?.bucketMs == hour
    assert fixture.snapshot(native)? == before
    let one = load(native, fixture.HOST, hour, hour, .Minute)?
    assert one.payloads.len() == 1 and one.payloads[0] == minutes.payloads[1]
    assert one == windows()?.minute_one
    let bad_profile = "UPDATE hosts SET collection = '{' WHERE host_id = 'h_0123456789abcdef0123456789abcdef'"
    execute(native, bad_profile)
    let invalid_profile = fixture.snapshot(native)?
    assert load(native, fixture.HOST, hour, hour + 1, .Hour) is Err(_)
    assert fixture.snapshot(native)? == invalid_profile
    let restore = "UPDATE hosts SET collection = '{\"profile\":\"persistent\",\"sampleIntervalMs\":15000}' WHERE host_id = 'h_0123456789abcdef0123456789abcdef'"
    execute(native, restore)
    let trigger = "CREATE TRIGGER stop_delete BEFORE DELETE ON rollup_pending_hours WHEN OLD.host_id = 'h_0123456789abcdef0123456789abcdef' BEGIN SELECT RAISE(ABORT, 'leave pending'); END"
    execute(native, trigger)
    assert load(native, fixture.HOST, hour, hour + 1, .Hour) is Err(_)
    assert fixture.snapshot(native)? == before
    execute(native, "DROP TRIGGER stop_delete")
    let selected = load(native, fixture.HOST, hour, hour + 1, .Hour)?
    let expected = windows()?.selected_hour
    assert selected == expected and selected.payloads.len() == 1
    assert json.decode(selected.payloads[0])?.require(Bucket)?.bucketMs == hour
    assert fixture.snapshot(native)? == snapshot_file("selected_snapshot.json")?
    assert pending(native)? == [Pending("other", 0)]
    let whole = load(native, fixture.HOST, hour - 3600000, hour, .Hour)?
    assert whole == windows()?.whole
    assert whole.payloads.len() == 2
    assert json.decode(whole.payloads[0])?.require(Bucket)?.bucketMs == hour - 3600000
    assert json.decode(whole.payloads[1])?.require(Bucket)?.bucketMs == hour
    let after = fixture.snapshot(native)?
    assert load(native, "missing", hour, hour + 1, .Hour) is Err(_)
    assert load(native, fixture.HOST, -1, hour, .Minute) is Err(_)
    assert load(native, fixture.HOST, hour + 1, hour, .Hour) is Err(_)
    assert load(native, fixture.HOST, 0, 2592000001, .Hour) is Err(_)
    assert load(native, fixture.HOST, 0, 2592000000, .Minute) is Ok(_)
    assert load(native, fixture.HOST, 9007199254740991, 9007199254740991, .Minute) is Ok(_)
    assert load(native, fixture.HOST, 9007199254740992, 9007199254740992, .Minute) is Err(_)
    assert fixture.snapshot(native)? == after
  }
}

test maximum_u64_uptime_minute_matches_node {
  with root = fs.tempdir_in(p".work/tmp")? {
    let native = root.host_path()? / "stats.sqlite"
    seed_maximum(native)
    let now = fixture.NOW
    let minute = now / 60000 * 60000
    let actual = load(native, fixture.HOST, minute, minute, .Minute)?
    assert actual == windows()?.max_minute
    assert actual.payloads.len() == 1
  }
}

test maximum_u64_uptime_hour_matches_node {
  with root = fs.tempdir_in(p".work/tmp")? {
    let native = root.host_path()? / "stats.sqlite"
    seed_maximum(native)
    let hour = fixture.NOW / 3600000 * 3600000
    let expected_hour = windows()?.max_hour
    let actual_hour = load(native, fixture.HOST, hour, hour, .Hour)?
    assert actual_hour == expected_hour
  }
}

test corrupt_selected_payload_fails_after_hour_finalization_like_node {
  with root = fs.tempdir_in(p".work/tmp")? {
    let native = root.host_path()? / "stats.sqlite"
    prepare(native)
    let hour = fixture.NOW / 3600000 * 3600000
    let corrupt = hour - 7200000
    let insert = f"INSERT INTO rollups (host_id, resolution, bucket_ms, coverage_ms, partial, payload) VALUES ('{fixture.HOST}', '1h', {corrupt}, 0, 1, '{{')"
    execute(native, insert)
    assert load(native, fixture.HOST, corrupt, hour, .Hour) is Err(_)
    assert fixture.snapshot(native)? == snapshot_file("corrupt_snapshot.json")?
    assert pending(native)? == [Pending("other", 0)]
    let remove = f"DELETE FROM rollups WHERE host_id = '{fixture.HOST}' AND resolution = '1h' AND bucket_ms = {corrupt}"
    execute(native, remove)
    assert load(native, fixture.HOST, corrupt, hour, .Hour)? == windows()?.corrupt_removed
    assert fixture.snapshot(native)? == snapshot_file("removed_snapshot.json")?
  }
}
