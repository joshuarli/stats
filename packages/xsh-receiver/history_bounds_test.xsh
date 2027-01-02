use fixture
use history_window

type Recorded = {label: Str, status: Int, media: Str?, hex: Str}
type Table = {rows: Int}
type Window = {fromMs: Int, toMs: Int, resolution: Str, stepMs: Int}
type Node = {metadata: Window}
type Document = {node: Node}
type Metadata = {metadata: Document, tables: List[Table]}

proc expected_frame(label: Str) -> Result[Recorded, Error] {
  for item in json.decode(p"packages/xsh-receiver/fixtures/node/history_bounds_test/expected.json".read_text()?)?.require(List[Recorded])? {
    if item.label == label { return item }
  }
  fail "missing recorded history bounds frame"
}

proc insert_raw(database: Path, timestamp: Int, sequence: Int, elapsed: Int) {
  let payload = f"""{{"seq":"{sequence}","atMs":"{timestamp}","monoMs":"{sequence}","cpuCount":8}}"""
  let delta = f"""{{"intervalMs":{elapsed},"disks":{{}},"nets":{{}}}}"""
  with db = sqlite.open(database, mode: .ReadWrite)? {
    let _ = db.execute("INSERT INTO samples (host_id,boot_id,seq,at_ms,received_at_ms,mono_ms,elapsed_ms,delta,payload) VALUES (?,?,?,?,?,?,?,?,?)", [fixture.HOST, "synthetic", f"{sequence}", timestamp, timestamp, sequence, elapsed, delta, payload])?
  }
}

pure row_count(frame: Bytes) -> Result[Int, Error] {
  let size = bytes.unpack_le(frame, 4, offset: 8)?
  let meta = json.decode(frame[16..16 + size] as Str)?.require(Metadata)?
  fail "unexpected history table" unless meta.tables.len() == 1
  Ok(meta.tables[0].rows)
}

pure window(frame: Bytes) -> Result[Window, Error] {
  let size = bytes.unpack_le(frame, 4, offset: 8)?
  Ok(json.decode(frame[16..16 + size] as Str)?.require(Metadata)?.metadata.node.metadata)
}

pure at(frame: Bytes, index: Int) -> Result[Float, Error] {
  let size = bytes.unpack_le(frame, 4, offset: 8)?
  let data = (16 + size + 7) / 8 * 8
  bytes.unpack_float(frame, data + index * 8, "binary64", "little")
}

test raw_window_crossing_epoch_matches_node {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let times = [0, 1, 14999, 15000, 15001]
    for i in range(times.len()) { insert_raw(database, times[i], i + 1, if i == 0 { 0 } else { 1000 }) }
    for clock in [0, 1, 14999, 15000, 15001] {
      let expected = expected_frame(f"raw_{clock}")?
      assert expected.status == 200 and expected.media == "application/vnd.stats.history.v1"
      let actual = fixture.read_history(database, fixture.HOST, clock)?
      let count = if clock < 15000 { 1 } else { 4 }
      assert actual.hex() == expected.hex and row_count(actual)? == count
      assert window(actual)?.fromMs == clock / 15000 * 15000 - 3600000
      for i in range(count) { assert at(actual, i)? == times[i].float() }
    }
    insert_raw(database, -1, 6, 1000)
    assert fixture.read_history(database, fixture.HOST, 15000) is Err(_)
  }
}

proc set_cadence(database: Path, cadence: Int?) {
  let profile = if let interval = cadence { f"""{{"profile":"persistent","sampleIntervalMs":{interval},"uploadIntervalMs":300000,"requestTimeoutMs":10000,"maxQueueSamples":120,"families":["cpu"]}}""" } else { null }
  with db = sqlite.open(database, mode: .ReadWrite)? {
    let _ = db.execute("UPDATE hosts SET collection = ? WHERE host_id = ?", [profile, fixture.HOST])?
  }
}

proc insert_rollup(database: Path, bucket: Int, resolution: Str, coverage: Int) {
  let payload = f"""{{"v":1,"bucketMs":{bucket},"samples":1,"coverageMs":{coverage},"partial":true,"gauges":{{"cpuCount":{{"sum":8,"count":1}}}},"psi":{{}},"disks":{{}},"nets":{{}},"filesystems":{{}}}}"""
  with db = sqlite.open(database, mode: .ReadWrite)? {
    let _ = db.execute("INSERT INTO rollups (host_id,resolution,bucket_ms,coverage_ms,partial,payload) VALUES (?,?,?,?,1,?)", [fixture.HOST, resolution, bucket, coverage, payload])?
  }
}

pure coverage_at(frame: Bytes, count: Int, index: Int) -> Result[Float, Error] {
  let size = bytes.unpack_le(frame, 4, offset: 8)?
  let data = (16 + size + 7) / 8 * 8
  bytes.unpack_float(frame, data + (count + index) * 8, "binary64", "little")
}

test cadence_changes_gap_coverage_without_changing_inclusion {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let end = fixture.NOW / 15000 * 15000
    let start = end - 3600000
    let times = [start - 1, start, start + 1000, end - 1000, end, end + 1]
    let durations = [0, 1, 70000, 0, 15000, 1]
    for i in range(times.len()) { insert_raw(database, times[i], i + 1, durations[i]) }
    let cadences: List[Int?] = [null, 15000, 60000]
    let clipped = [70000.0, 15000.0, 60000.0]
    let steps = [15000, 15000, 60000]
    for i in range(cadences.len()) {
      set_cadence(database, cadences[i])
      let expected = expected_frame(f"cadence_{i}")?
      assert expected.status == 200 and expected.media == "application/vnd.stats.history.v1"
      let actual = fixture.read_history(database, fixture.HOST, fixture.NOW + 1234)?
      assert actual.hex() == expected.hex and row_count(actual)? == 4
      assert window(actual)?.stepMs == steps[i]
      for j in range(4) { assert at(actual, j)? == times[j + 1].float() }
      assert coverage_at(actual, 4, 0)? == 1.0
      assert coverage_at(actual, 4, 1)? == clipped[i]
      assert coverage_at(actual, 4, 2)? == 0.0
      assert coverage_at(actual, 4, 3)? == 15000.0
    }
  }
}

test rolled_windows_crossing_epoch_match_node {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    insert_rollup(database, 0, "1m", 10000)
    insert_rollup(database, 60000, "1m", 20000)
    insert_rollup(database, 0, "1h", 30000)
    insert_rollup(database, 3600000, "1h", 40000)
    let ranges: List[history_window.Range] = [.Day, .Week, .Month]
    for range in ranges {
      let name = if range == .Day { "day" } else if range == .Week { "week" } else { "month" }
      let expected = expected_frame(f"rolled_{name}")?
      assert expected.status == 200 and expected.media == "application/vnd.stats.history.v1"
      let actual = fixture.read_history(database, fixture.HOST, 15000, range:)?
      assert actual.hex() == expected.hex and row_count(actual)? == 1 and at(actual, 0)? == 0.0
    }
    insert_rollup(database, -60000, "1m", 1000)
    assert fixture.read_history(database, fixture.HOST, 15000, range: .Day) is Err(_)
  }
}

test missing_and_late_minutes_follow_node_after_cadence_change {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let end = fixture.NOW / 60000 * 60000
    let start = end - 86400000
    for bucket in [start - 60000, start, start + 120000, end - 60000, end, end + 60000] {
      insert_rollup(database, bucket, "1m", 30000)
    }
    let before_node = expected_frame("late_before")?
    let before = fixture.read_history(database, fixture.HOST, end, range: .Day)?
    assert before_node.status == 200 and before.hex() == before_node.hex and row_count(before)? == 4
    assert at(before, 0)? == start.float() and at(before, 1)? == (start + 120000).float() and at(before, 3)? == end.float()
    insert_rollup(database, start + 60000, "1m", 15000)
    set_cadence(database, 120000)
    let after_node = expected_frame("late_after")?
    let after = fixture.read_history(database, fixture.HOST, end, range: .Day)?
    assert after_node.status == 200 and after.hex() == after_node.hex and row_count(after)? == 5
    assert window(before)?.stepMs == 60000 and window(after)?.stepMs == 120000
    assert at(after, 1)? == (start + 60000).float()
    assert coverage_at(after, 5, 1)? == 15000.0
    assert before != after
  }
}
