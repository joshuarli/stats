use fixture
use history_window
use storage
use wire

type Hour = {bucket_ms: Int, coverage_ms: Int, partial: Int, payload: Str}
type Version = {host_id: Str, version: Int}
type Acks = {initial: Str, late: Str, retry: Str}

proc hours(database: Path) -> Result[List[Hour], Error] {
  with db = sqlite.open(database, mode: .ReadOnly)? {
    sqlite.rows(db, "SELECT bucket_ms, coverage_ms, partial, payload FROM rollups WHERE host_id = ? AND resolution = '1h' ORDER BY bucket_ms", [fixture.HOST])?.require(List[Hour])?
  }?
}

proc native_ingest(database: Path, frame: Bytes) -> Result[Bytes, Error] {
  let result = storage.ingest(database, fixture.TOKEN, wire.decode(frame)?, fixture.NOW)?
  wire.ack(result.accepted, result.duplicates, result.rejected)?
}

proc expected_frame(name: Str) -> Result[Bytes, Error] {
  fp"packages/xsh-receiver/fixtures/node/hour_retry_test/{name}.bin".read_bytes()?
}

proc expected_snapshot(name: Str) -> Result[fixture.Snapshot, Error] {
  json.decode(fp"packages/xsh-receiver/fixtures/node/hour_retry_test/{name}.json".read_text()?)?.require(fixture.Snapshot)?
}

proc expected_acks() -> Result[Acks, Error] {
  json.decode(p"packages/xsh-receiver/fixtures/node/hour_retry_test/acks.json".read_text()?)?.require(Acks)?
}

proc compare_history(native: Path, reference: Path, range: history_window.Range, expected: Bytes) -> Result[Bytes, Error] {
  let actual = fixture.read_history(reference, fixture.HOST, fixture.NOW, range:)?
  assert expected.starts_with(b"STC1")
  assert actual == expected
  let own_native = fixture.read_history(native, fixture.HOST, fixture.NOW, range:)?
  assert own_native == expected
  assert fixture.snapshot(native)? == fixture.snapshot(reference)?
  actual
}

test late_sample_rebuilds_finalized_hour_and_duplicate_retry_is_stable {
  let acks = expected_acks()?
  let initial_frame = expected_frame("initial_frame")?
  let late_frame = expected_frame("late_frame")?
  with left = fs.tempdir_in(p".work/tmp")? {
    with right = fs.tempdir_in(p".work/tmp")? {
      let native = fixture.setup(left)?
      let reference = fixture.setup(right)?
      let hour = fixture.NOW / 3600000 * 3600000 - 10800000
      assert native_ingest(native, initial_frame)?.hex() == acks.initial
      assert native_ingest(reference, initial_frame)?.hex() == acks.initial
      assert fixture.snapshot(native)? == expected_snapshot("initial_ingested")?
      assert fixture.snapshot(native)? == fixture.snapshot(reference)?
      let before_frame = compare_history(native, reference, .Month, expected_frame("before_month")?)?
      assert fixture.snapshot(native)? == expected_snapshot("initial_history")?
      let before_hours = hours(native)?
      assert before_hours.len() == 2 and before_hours[0].bucket_ms == hour and before_hours[1].bucket_ms == hour + 3600000
      assert fixture.snapshot(native)?.pending == "[]"

      # Both writers reopen the finalized databases. The late sample changes the
      # middle minute and its successor, and queues the finalized hour again.
      assert native_ingest(native, late_frame)? == b"STA2\x02\x01\x00\x00"
      assert native_ingest(reference, late_frame)? == b"STA2\x02\x01\x00\x00"
      let queued = fixture.snapshot(native)?
      assert queued == expected_snapshot("late_ingested")?
      assert queued == fixture.snapshot(reference)? and queued.pending != "[]"
      let after_frame = compare_history(native, reference, .Month, expected_frame("after_month")?)?
      let after_hours = hours(native)?
      assert before_frame != after_frame
      assert after_hours.len() == 2 and after_hours[0] != before_hours[0] and after_hours[1] == before_hours[1]
      assert fixture.snapshot(native)?.pending == "[]"
      let _ = compare_history(native, reference, .Day, expected_frame("after_day")?)?
      let _ = compare_history(native, reference, .Week, expected_frame("after_week")?)?
      assert fixture.snapshot(native)? == expected_snapshot("late_history")?

      # Swap writers after another reopen and replay the already accepted frame.
      let before_retry = fixture.snapshot(native)?
      assert native_ingest(native, late_frame)? == b"STA2\x02\x00\x01\x00"
      assert native_ingest(reference, late_frame)? == b"STA2\x02\x00\x01\x00"
      let retried = fixture.snapshot(native)?
      assert retried == expected_snapshot("retry")?
      assert retried == fixture.snapshot(reference)?
      assert retried.samples == before_retry.samples and retried.rollups == before_retry.rollups and retried.pending == before_retry.pending
      let prior_versions = json.decode(before_retry.versions)?.require(List[Version])?
      let versions = json.decode(retried.versions)?.require(List[Version])?
      assert prior_versions.len() == 1 and versions.len() == 1
      assert versions[0].host_id == prior_versions[0].host_id and versions[0].version == prior_versions[0].version + 1
      assert compare_history(native, reference, .Month, expected_frame("after_month")?)? == after_frame
      assert hours(native)? == after_hours
    }
  }
}
