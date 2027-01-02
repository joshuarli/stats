use history_data
use history_volume
use history_window

type PayloadRow = {payload: Str}
const NOW = 1800000000000

proc setup(database: Path) {
  p"packages/xsh-receiver/fixtures/node/history_volume_test/volume.sqlite".copy(to: database)?
}

proc oracle(host: Str, from_ms: Int, to_ms: Int, kind: Str, now: Int, state: Str = "base") -> Result[Str, Error] {
  let key = f"{state}|{host}|{from_ms}|{to_ms}|{kind}|{now}"
  let table = json.decode(p"packages/xsh-receiver/fixtures/node/history_volume_test/expected.json".read_text()?)?.require(Map[Any])?
  let value = table.get(key)?.require(Str)?
  Ok(value)
}

proc compare(database: Path, host: Str, from_ms: Int, to_ms: Int, resolution: history_window.Resolution, now = NOW, state = "base") {
  let kind = match resolution { history_window.Raw => "raw", history_window.Minute => "1m", history_window.Hourly => "1h" }
  let expected = oracle(host, from_ms, to_ms, kind, now, state)?
  with db = sqlite.open(database, mode: .ReadOnly)? {
    db.begin()
    let source: history_data.Source = if resolution == .Raw {
      let rows = sqlite.rows(db, "SELECT at_ms,delta,payload FROM samples WHERE host_id=? AND at_ms>=? AND at_ms<=? ORDER BY at_ms,received_at_ms", [host, from_ms, to_ms])?.require(List[history_data.Row])?
      let source: history_data.Source = .Raw(rows)
      source
    } else {
      let rows = sqlite.rows(db, "SELECT payload FROM rollups WHERE host_id=? AND resolution=? AND bucket_ms>=? AND bucket_ms<=? ORDER BY bucket_ms", [host, kind, from_ms, to_ms])?.require(List[PayloadRow])?
      let source: history_data.Source = .Rolled([row.payload for row in rows])
      source
    }
    let result = history_volume.load(db, host, source, from_ms, to_ms, resolution, now)?
    assert db.in_transaction()?
    let actual = history_volume.serialize(result)?
    if actual != expected { test.fail(f"{kind} {from_ms}..{to_ms}: XSH {actual}; Node {expected}") }
    db.rollback()
  }
}

test raw_and_rolled_window_edges_match_node {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = root.host_path()? / "volume.sqlite"
    setup(database)
    let day = 86400000
    for bounds in [[NOW - 60000, NOW], [NOW - 1, NOW - 1], [NOW - day, NOW - day + 1]] { compare(database, "host", bounds[0], bounds[1], .Raw) }
    for bounds in [[NOW - 3600001, NOW - 1], [NOW - 60001, NOW], [NOW - 2 * day - 1, NOW - 2 * day + 60001], [NOW - 2 * day, NOW - 2 * day + 1], [NOW - 2 * day + 1, NOW - 2 * day + 1]] { compare(database, "host", bounds[0], bounds[1], .Minute) }
    for bounds in [[NOW - 3600001, NOW], [NOW - 7200000, NOW - 3600001], [NOW - 7 * day - 1, NOW - 7 * day + 3600001], [NOW - 7 * day, NOW - 7 * day + 1], [NOW - 8 * day, NOW - 7 * day - 1], [NOW - 30 * day, NOW], [NOW - 1, NOW]] { compare(database, "host", bounds[0], bounds[1], .Hourly) }
    assert "\"boundaryLimited\":true" in oracle("host", NOW - 2 * day - 1, NOW - 2 * day + 60001, "1m", NOW)?
    assert "\"boundaryLimited\":true" in oracle("host", NOW - 7 * day - 1, NOW - 7 * day + 3600001, "1h", NOW)?
    assert "\"uptimeMs\":\"18446744073709551615\"" in oracle("host", NOW - 1, NOW, "raw", NOW)?
    let kinds: List[history_window.Resolution] = [.Raw, .Minute, .Hourly]
    for kind in kinds { compare(database, "missing", NOW - 3600000, NOW, kind) }
  }
}

test raw_and_edge_zero_interval_follow_distinct_node_rules {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = root.host_path()? / "volume.sqlite"
    setup(database)
    let delta = r"""{"intervalMs":0,"disks":{"8:0":{"readSectors":"7","writeSectors":"0"}},"nets":{"eth0":{"rxBytes":"11"}}}"""
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("UPDATE samples SET delta=? WHERE host_id=? AND at_ms=?", [delta, "host", NOW - 1])?
    }
    compare(database, "host", NOW - 1, NOW - 1, .Raw, state: "modified")
    compare(database, "host", NOW - 1, NOW - 1, .Minute, state: "modified")
    compare(database, "host", NOW - 1, NOW - 1, .Hourly, state: "modified")
    assert "\"window\":{}" in oracle("host", NOW - 1, NOW - 1, "raw", NOW, "modified")?
    assert "\"diskReadBytes\":\"3584\"" in oracle("host", NOW - 1, NOW - 1, "1m", NOW, "modified")?
  }
}

test named_ranges_crossing_epoch_match_node_edges {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = root.host_path()? / "volume.sqlite"
    setup(database)
    let delta = r"""{"intervalMs":1000,"disks":{},"nets":{"eth0":{"id":"eth0","rxBytes":"7","rxPackets":"0","rxDrops":"0","rxErrors":"0","txBytes":"3","txPackets":"0","txErrors":"0"}}}"""
    let sample = r"""{"atMs":"0"}"""
    let rollup = r"""{"bucketMs":0,"disks":{},"nets":{"eth0":{"rxBytes":"7","txBytes":"3"}}}"""
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("INSERT INTO samples VALUES (?,?,?,?,?)", ["host", 0, 0, delta, sample])?
      let _ = db.execute("INSERT INTO rollups VALUES (?,?,?,?)", ["host", "1m", 0, rollup])?
      let _ = db.execute("INSERT INTO rollups VALUES (?,?,?,?)", ["host", "1h", 0, rollup])?
    }
    compare(database, "host", -3600000, 0, .Raw, now: 1000, state: "epoch")
    compare(database, "host", -60001, 0, .Minute, now: 1000, state: "epoch")
    compare(database, "host", -3600001, 0, .Hourly, now: 1000, state: "epoch")
    compare(database, "host", -2592000000, 0, .Hourly, now: 1000, state: "epoch")
  }
}

test malformed_and_mismatched_sources_fail_closed {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = root.host_path()? / "volume.sqlite"
    setup(database)
    with db = sqlite.open(database, mode: .ReadOnly)? {
      assert history_volume.load(db, "host", .Raw([]), 0, NOW, .Minute, NOW) is Err(_)
      assert history_volume.load(db, "host", .Rolled([]), 0, NOW, .Raw, NOW) is Err(_)
      assert history_volume.load(db, "host", .Raw([]), -9007199254740992, NOW, .Raw, NOW) is Err(_)
      let invalid = history_data.Row(at_ms: NOW, delta: r"""{"intervalMs":1,"disks":{"8:0":{"readSectors":"-1"}},"nets":{}}""", payload: "{}")
      assert history_volume.load(db, "host", .Raw([invalid]), 0, NOW, .Raw, NOW) is Err(_)
      let broken = r"""{"bucketMs":1799999940000,"disks":{"8:0":{"readSectors":null}},"nets":{}}"""
      assert history_volume.load(db, "host", .Rolled([broken]), NOW - 60000, NOW, .Minute, NOW) is Err(_)
    }
  }
}
