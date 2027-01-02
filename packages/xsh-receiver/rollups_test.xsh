use fixture
use rollups
use storage
use wire

type Row = {payload: Str, coverage_ms: Int, partial: Int}
type ExpectedStr = {expected: Str}
type BoundaryCase = {phase: Int, bucket: Int, expected: Str}
type LabeledExpected = {label: Str, expected: Str}
type Pending = {hour_ms: Int}

proc insert(db: SqliteDb, seq: Str, at: Int, mono: Int, payload: Str, delta: Str) {
  let _ = db.execute("INSERT INTO samples VALUES ('host', ?, ?, ?, ?, ?)", [seq, at, mono, payload, delta])?
}

test cpu_minute_matches_node_and_rebuilds_pending {
  with db = sqlite.memory()? {
    let _ = db.execute("CREATE TABLE hosts (host_id TEXT PRIMARY KEY, collection TEXT)")?
    let _ = db.execute("CREATE TABLE samples (host_id TEXT, seq TEXT, at_ms INTEGER, mono_ms INTEGER, payload TEXT, delta TEXT)")?
    let _ = db.execute("CREATE TABLE rollups (host_id TEXT, resolution TEXT, bucket_ms INTEGER, coverage_ms INTEGER, partial INTEGER, payload TEXT, PRIMARY KEY(host_id, resolution, bucket_ms))")?
    let _ = db.execute("CREATE TABLE rollup_pending_hours (host_id TEXT, hour_ms INTEGER, PRIMARY KEY(host_id, hour_ms))")?
    let _ = db.execute("INSERT INTO hosts VALUES ('host', NULL)")?
    let sample1 = """{"seq":"1","atMs":"60001","monoMs":"1","cpuCount":8,"cpu":{"user":"1","system":"2","idle":"3","total":"6"}}"""
    let sample2 = """{"seq":"2","atMs":"60002","monoMs":"2","cpuCount":16,"cpu":{"user":"2","system":"3","idle":"4","total":"9"}}"""
    let delta1 = """{"intervalMs":0,"disks":{},"nets":{}}"""
    let delta2 = """{"intervalMs":30000,"cpu":{"user":"18446744073709551615","system":"2","idle":"3","total":"18446744073709551615"},"disks":{},"nets":{}}"""
    let sample3 = """{"seq":"3","atMs":"60003","monoMs":"3","cpu":{"user":"3","system":"4","idle":"5","total":"12"}}"""
    let delta3 = """{"intervalMs":20000,"cpu":{"user":"1","system":"2","idle":"3","total":"5","iowait":"9"},"disks":{},"nets":{}}"""
    insert(db, "1", 60001, 1, sample1, delta1)
    insert(db, "2", 60002, 2, sample2, delta2)
    insert(db, "3", 60003, 3, sample3, delta3)
    db.begin()
    rollups.rebuild(db, "host", [60000, 60000])
    let actual = sqlite.rows(db, "SELECT payload, coverage_ms, partial FROM rollups")?.require(List[Row])?
    let pending = sqlite.rows(db, "SELECT hour_ms FROM rollup_pending_hours")?.require(List[Pending])?
    let expected = json.decode(p"packages/xsh-receiver/fixtures/node/rollups_test/cpu_minute.json".read_text()?)?.require(ExpectedStr)?.expected
    assert actual.len() == 1 and actual[0].payload == expected
    assert actual[0].coverage_ms == 50000 and actual[0].partial == 0
    assert pending.len() == 1 and pending[0].hour_ms == 0
    db.rollback()
    assert sqlite.rows(db, "SELECT payload, coverage_ms, partial FROM rollups")?.require(List[Row])?.is_empty()
  }
}

test unsupported_rows_and_profile_fail_inside_transaction {
  with db = sqlite.memory()? {
    let _ = db.execute("CREATE TABLE hosts (host_id TEXT PRIMARY KEY, collection TEXT)")?
    let _ = db.execute("CREATE TABLE samples (host_id TEXT, seq TEXT, at_ms INTEGER, mono_ms INTEGER, payload TEXT, delta TEXT)")?
    let _ = db.execute("CREATE TABLE rollups (host_id TEXT, resolution TEXT, bucket_ms INTEGER, coverage_ms INTEGER, partial INTEGER, payload TEXT, PRIMARY KEY(host_id, resolution, bucket_ms))")?
    let _ = db.execute("CREATE TABLE rollup_pending_hours (host_id TEXT, hour_ms INTEGER, PRIMARY KEY(host_id, hour_ms))")?
    let _ = db.execute("INSERT INTO hosts VALUES ('host', NULL)")?
    insert(db, "1", 1, 1, """{"seq":"1","atMs":"1","monoMs":"1","load":{}}""", """{"intervalMs":0,"disks":{},"nets":{}}""")
    db.begin()
    assert rollups.rebuild(db, "host", [0]) is Err(_)
    db.rollback()
    for uptime in ["", "-1", "01", "18446744073709551616"] {
      let payload = f"""{{"seq":"1","atMs":"1","monoMs":"1","uptimeMs":"{uptime}"}}"""
      let _ = db.execute("UPDATE samples SET payload = ?", [payload])?
      db.begin()
      assert rollups.rebuild(db, "host", [0]) is Err(_)
      db.rollback()
    }
    let _ = db.execute("UPDATE hosts SET collection = '{}' WHERE host_id = 'host'")?
    db.begin()
    assert rollups.rebuild(db, "host", [0]) is Err(_)
    db.rollback()
  }
}

pure boundary_sample(seq: Int, at: Int, mono: Int, counter: Int) -> wire.Sample {
  let payload = f"""{{"atMs":"{at}","cpu":{{"idle":"{counter}","system":"{counter}","total":"{counter}","user":"{counter}"}},"monoMs":"{mono}","seq":"{seq}"}}"""
  wire.Sample(seq: f"{seq}", at_ms: at, mono_ms: mono, payload:)
}

pure boundary_batch(samples: List[wire.Sample]) -> wire.Batch {
  wire.Batch(host_id: fixture.HOST, boot_id: "boot", host_system: null, samples: [wire.Entry(seq: sample.seq, sample:) for sample in samples])
}

proc compare_boundary(db: SqliteDb, bucket: Int, phase: Int) {
  let actual = sqlite.rows(db, "SELECT payload, coverage_ms, partial FROM rollups WHERE host_id = ? AND resolution = '1m' AND bucket_ms = ?", [fixture.HOST, bucket])?.require(List[Row])?
  var expected = ""
  for item in json.decode(p"packages/xsh-receiver/fixtures/node/rollups_test/boundary.json".read_text()?)?.require(List[BoundaryCase])? {
    if item.phase == phase and item.bucket == bucket { expected = item.expected }
  }
  fail "missing recorded boundary rollup" if expected == ""
  let decoded = json.decode(expected)?.require(RowPayload?)?
  if decoded == null { assert actual.is_empty(); return }
  assert actual.len() == 1 and actual[0].payload == expected
  assert actual[0].coverage_ms == decoded.coverageMs
  assert actual[0].partial == (if decoded.partial { 1 } else { 0 })
}

type RowPayload = {coverageMs: Int, partial: Bool}

type CadenceCase = {profile: Str?, rows: List[MemoryInput], expected: Str}

test registered_cadence_minute_matches_node {
  let cases = json.decode(p"packages/xsh-receiver/fixtures/node/rollups_test/registered_cadence.json".read_text()?)?.require(List[CadenceCase])?
  assert cases.len() == 11
  for scenario in cases {
    with db = sqlite.memory()? {
      let _ = db.execute("CREATE TABLE hosts (host_id TEXT PRIMARY KEY, collection TEXT)")?
      let _ = db.execute("CREATE TABLE samples (host_id TEXT, seq TEXT, at_ms INTEGER, mono_ms INTEGER, payload TEXT, delta TEXT)")?
      let _ = db.execute("CREATE TABLE rollups (host_id TEXT, resolution TEXT, bucket_ms INTEGER, coverage_ms INTEGER, partial INTEGER, payload TEXT, PRIMARY KEY(host_id, resolution, bucket_ms))")?
      let _ = db.execute("CREATE TABLE rollup_pending_hours (host_id TEXT, hour_ms INTEGER, PRIMARY KEY(host_id, hour_ms))")?
      let _ = db.execute("INSERT INTO hosts VALUES ('host', ?)", [scenario.profile])?
      for i in range(scenario.rows.len()) { insert(db, f"{i + 1}", 60000 + i, i + 1, scenario.rows[i].payload, scenario.rows[i].delta) }
      db.begin()
      rollups.rebuild(db, "host", [60000])
      let rows = sqlite.rows(db, "SELECT payload, coverage_ms, partial FROM rollups")?.require(List[Row])?
      let expected = json.decode(scenario.expected)?.require(RowPayload)?
      assert rows.len() == 1 and rows[0].payload == scenario.expected
      assert rows[0].coverage_ms == expected.coverageMs and rows[0].partial == (if expected.partial { 1 } else { 0 })
      db.rollback()
      assert sqlite.rows(db, "SELECT payload, coverage_ms, partial FROM rollups")?.require(List[Row])?.is_empty()
      assert sqlite.rows(db, "SELECT hour_ms FROM rollup_pending_hours")?.require(List[Pending])?.is_empty()
    }
  }
}

test malformed_collection_rolls_back_ingest_transaction {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let first = storage.ingest(database, fixture.TOKEN, boundary_batch([boundary_sample(1, fixture.NOW - 1000, 1000, 10)]), fixture.NOW)?
    assert first.accepted == 1
    with db = sqlite.open(database)? {
      let _ = db.execute("UPDATE hosts SET collection = ? WHERE host_id = ?", ["""{"profile":"persistent","families":["cpu","cpu"]}""", fixture.HOST])?
    }
    let before = fixture.snapshot(database)?
    assert storage.ingest(database, fixture.TOKEN, boundary_batch([boundary_sample(2, fixture.NOW - 500, 1500, 20)]), fixture.NOW) is Err(_)
    assert fixture.snapshot(database)? == before
  }
}

test boundary_rebuilds_match_node_after_late_sample_and_gap {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let first = storage.ingest(database, fixture.TOKEN, boundary_batch([boundary_sample(3, 120000, 61000, 40), boundary_sample(1, 59999, 1000, 10)]), 180000)?
    assert first.accepted == 2
    with db = sqlite.open(database)? {
      for bucket in [0, 60000, 120000, 180000] { compare_boundary(db, bucket, 1) }
    }
    let late = storage.ingest(database, fixture.TOKEN, boundary_batch([boundary_sample(2, 60000, 31000, 20)]), 180000)?
    assert late.accepted == 1
    with db = sqlite.open(database)? {
      for bucket in [0, 60000, 120000, 180000] { compare_boundary(db, bucket, 2) }
    }
    let gap = storage.ingest(database, fixture.TOKEN, boundary_batch([boundary_sample(4, 180000, 181000, 5)]), 180000)?
    assert gap.accepted == 1
    with db = sqlite.open(database)? {
      for bucket in [0, 60000, 120000, 180000] { compare_boundary(db, bucket, 3) }
      let pending = sqlite.rows(db, "SELECT hour_ms FROM rollup_pending_hours")?.require(List[Pending])?
      assert pending.len() == 1 and pending[0].hour_ms == 0
      let _ = db.execute("DELETE FROM samples WHERE at_ms = 180000")?
      db.begin()
      rollups.rebuild(db, fixture.HOST, [180000, 3600000])
      let removed = sqlite.rows(db, "SELECT payload, coverage_ms, partial FROM rollups WHERE bucket_ms = 180000")?.require(List[Row])?
      assert removed.is_empty()
      let hours = sqlite.rows(db, "SELECT hour_ms FROM rollup_pending_hours ORDER BY hour_ms")?.require(List[Pending])?
      assert hours.len() == 2 and hours[0].hour_ms == 0 and hours[1].hour_ms == 3600000
      db.rollback()
    }
  }
}

proc uptime_case(label: Str, samples: List[Str]) {
  with db = sqlite.memory()? {
    let _ = db.execute("CREATE TABLE hosts (host_id TEXT PRIMARY KEY, collection TEXT)")?
    let _ = db.execute("CREATE TABLE samples (host_id TEXT, seq TEXT, at_ms INTEGER, mono_ms INTEGER, payload TEXT, delta TEXT)")?
    let _ = db.execute("CREATE TABLE rollups (host_id TEXT, resolution TEXT, bucket_ms INTEGER, coverage_ms INTEGER, partial INTEGER, payload TEXT, PRIMARY KEY(host_id, resolution, bucket_ms))")?
    let _ = db.execute("CREATE TABLE rollup_pending_hours (host_id TEXT, hour_ms INTEGER, PRIMARY KEY(host_id, hour_ms))")?
    let _ = db.execute("INSERT INTO hosts VALUES ('host', NULL)")?
    let delta = """{"intervalMs":1000,"disks":{},"nets":{}}"""
    for i in range(samples.len()) {
      insert(db, f"{i}", 60000 + i, i, samples[i], delta)
    }
    var expected = ""
    for item in json.decode(p"packages/xsh-receiver/fixtures/node/rollups_test/uptime.json".read_text()?)?.require(List[LabeledExpected])? {
      if item.label == label { expected = item.expected }
    }
    fail "missing recorded uptime rollup" if expected == ""
    db.begin()
    rollups.rebuild(db, "host", [60000])
    let actual = sqlite.rows(db, "SELECT payload, coverage_ms, partial FROM rollups")?.require(List[Row])?
    assert actual.len() == 1 and actual[0].payload == expected
    db.rollback()
  }
}

test uptime_gauges_match_node_with_cpu_and_first_seen_order {
  let empty = """{"seq":"0","atMs":"60000","monoMs":"0"}"""
  let uptime = """{"seq":"1","atMs":"60001","monoMs":"1","uptimeMs":"12345"}"""
  let cpu = """{"seq":"2","atMs":"60002","monoMs":"2","cpuCount":8,"cpu":{"user":"1","system":"2","idle":"3","total":"6"}}"""
  let both = """{"seq":"3","atMs":"60003","monoMs":"3","uptimeMs":"67890","cpuCount":16,"cpu":{"user":"2","system":"3","idle":"4","total":"9"}}"""
  uptime_case("uptime_gauges_1", [empty, uptime, cpu, both])
  uptime_case("uptime_gauges_2", [cpu, uptime, both])
  uptime_case("uptime_gauges_3", [both])
  uptime_case("uptime_gauges_4", [empty])
}

test uptime_u64_and_large_sum_match_node {
  let maximum = """{"seq":"1","atMs":"60000","monoMs":"1","uptimeMs":"18446744073709551615"}"""
  let rounding = """{"seq":"2","atMs":"60001","monoMs":"2","uptimeMs":"9007199254740993"}"""
  uptime_case("uptime_u64_1", [maximum, rounding])
  var samples = [maximum for _ in range(60)]
  uptime_case("uptime_u64_2", samples)
}

test load_gauges_match_node_order_sums_and_omissions {
  let empty = """{"seq":"0","atMs":"60000","monoMs":"0"}"""
  let load = """{"seq":"1","atMs":"60001","monoMs":"1","load":{"one":"0.100","five":"0.001","fifteen":"999999.999"}}"""
  let cpu = """{"seq":"2","atMs":"60002","monoMs":"2","cpuCount":8}"""
  let uptime = """{"seq":"3","atMs":"60003","monoMs":"3","uptimeMs":"123"}"""
  let both = """{"seq":"4","atMs":"60004","monoMs":"4","load":{"one":"0.200","five":"0.002","fifteen":"0.001"},"uptimeMs":"2","cpuCount":4}"""
  uptime_case("load_gauges_1", [empty, load, both])
  uptime_case("load_gauges_2", [cpu, load, uptime, both])
  uptime_case("load_gauges_3", [uptime, cpu, load, both])
  uptime_case("load_gauges_4", [both])
  uptime_case("load_gauges_5", [empty])
  let values = ["0.001", "0.100", "0.200", "0.333", "1.001", "999999.999"]
  var many = []
  for i in range(60) {
    let one = values[i % values.len()]
    let five = values[i * 3 % values.len()]
    let fifteen = values[i * 5 % values.len()]
    many += [f"""{{"seq":"{i}","atMs":"60000","monoMs":"{i}","load":{{"one":"{one}","five":"{five}","fifteen":"{fifteen}"}}}}"""]
  }
  uptime_case("load_gauges_6", many)
}

test invalid_load_rows_fail_closed {
  with db = sqlite.memory()? {
    let _ = db.execute("CREATE TABLE hosts (host_id TEXT PRIMARY KEY, collection TEXT)")?
    let _ = db.execute("CREATE TABLE samples (host_id TEXT, seq TEXT, at_ms INTEGER, mono_ms INTEGER, payload TEXT, delta TEXT)")?
    let _ = db.execute("CREATE TABLE rollups (host_id TEXT, resolution TEXT, bucket_ms INTEGER, coverage_ms INTEGER, partial INTEGER, payload TEXT, PRIMARY KEY(host_id, resolution, bucket_ms))")?
    let _ = db.execute("CREATE TABLE rollup_pending_hours (host_id TEXT, hour_ms INTEGER, PRIMARY KEY(host_id, hour_ms))")?
    let _ = db.execute("INSERT INTO hosts VALUES ('host', NULL)")?
    let delta = """{"intervalMs":0,"disks":{},"nets":{}}"""
    for value in ["", "-1.000", "01.000", "1.0", "1.0000", "1000000.000", "1e3", "a.000"] {
      let payload = f"""{{"seq":"1","atMs":"1","monoMs":"1","load":{{"one":"{value}","five":"0.000","fifteen":"0.000"}}}}"""
      insert(db, "1", 1, 1, payload, delta)
      db.begin()
      assert rollups.rebuild(db, "host", [0]) is Err(_)
      db.rollback()
      let _ = db.execute("DELETE FROM samples")?
    }
    for invalid in ["null", "{}", "{\"one\":\"0.000\",\"five\":\"0.000\",\"fifteen\":\"0.000\",\"extra\":0}"] {
      let payload = f"""{{"seq":"1","atMs":"1","monoMs":"1","load":{invalid}}}"""
      insert(db, "1", 1, 1, payload, delta)
      db.begin()
      assert rollups.rebuild(db, "host", [0]) is Err(_)
      db.rollback()
      let _ = db.execute("DELETE FROM samples")?
    }
  }
}

type MemoryInput = {payload: Str, delta: Str}
type MemoryCase = {rows: List[MemoryInput], expected: Str}

test memory_rollups_match_node_gauges_swap_and_counter_resets {
  let cases = json.decode(p"packages/xsh-receiver/fixtures/node/rollups_test/memory_rollups.json".read_text()?)?.require(List[MemoryCase])?
  for scenario in cases {
    with db = sqlite.memory()? {
      let _ = db.execute("CREATE TABLE hosts (host_id TEXT PRIMARY KEY, collection TEXT)")?
      let _ = db.execute("CREATE TABLE samples (host_id TEXT, seq TEXT, at_ms INTEGER, mono_ms INTEGER, payload TEXT, delta TEXT)")?
      let _ = db.execute("CREATE TABLE rollups (host_id TEXT, resolution TEXT, bucket_ms INTEGER, coverage_ms INTEGER, partial INTEGER, payload TEXT, PRIMARY KEY(host_id, resolution, bucket_ms))")?
      let _ = db.execute("CREATE TABLE rollup_pending_hours (host_id TEXT, hour_ms INTEGER, PRIMARY KEY(host_id, hour_ms))")?
      let _ = db.execute("INSERT INTO hosts VALUES ('host', NULL)")?
      for i in range(scenario.rows.len()) { insert(db, f"{i}", 60000 + i, i, scenario.rows[i].payload, scenario.rows[i].delta) }
      db.begin()
      rollups.rebuild(db, "host", [60000])
      let actual = sqlite.rows(db, "SELECT payload, coverage_ms, partial FROM rollups")?.require(List[Row])?
      assert actual.len() == 1 and actual[0].payload == scenario.expected
      db.rollback()
    }
  }
}

test invalid_memory_and_swap_delta_fail_closed {
  with db = sqlite.memory()? {
    let _ = db.execute("CREATE TABLE hosts (host_id TEXT PRIMARY KEY, collection TEXT)")?
    let _ = db.execute("CREATE TABLE samples (host_id TEXT, seq TEXT, at_ms INTEGER, mono_ms INTEGER, payload TEXT, delta TEXT)")?
    let _ = db.execute("CREATE TABLE rollups (host_id TEXT, resolution TEXT, bucket_ms INTEGER, coverage_ms INTEGER, partial INTEGER, payload TEXT, PRIMARY KEY(host_id, resolution, bucket_ms))")?
    let _ = db.execute("CREATE TABLE rollup_pending_hours (host_id TEXT, hour_ms INTEGER, PRIMARY KEY(host_id, hour_ms))")?
    let _ = db.execute("INSERT INTO hosts VALUES ('host', NULL)")?
    let delta = """{"intervalMs":1,"disks":{},"nets":{}}"""
    for memory in ["null", "{}", """{"total":"1","available":"2","swapTotal":"3","swapFree":"4","swapIn":"1"}""", """{"total":"1","available":"2","swapTotal":"3","swapFree":"4","pressure":null}""", """{"total":"1","available":"2","swapTotal":"3","swapFree":"4","pressure":"bad"}""", """{"total":"18446744073709551616","available":"2","swapTotal":"3","swapFree":"4"}"""] {
      let payload = f"""{{"seq":"1","atMs":"1","monoMs":"1","mem":{memory}}}"""
      insert(db, "1", 1, 1, payload, delta)
      db.begin()
      assert rollups.rebuild(db, "host", [0]) is Err(_)
      db.rollback()
      let _ = db.execute("DELETE FROM samples")?
    }
    let payload = """{"seq":"1","atMs":"1","monoMs":"1","mem":{"total":"1","available":"2","swapTotal":"3","swapFree":"4"}}"""
    for invalid in ["null", "{}", """{"swapIn":"1"}""", """{"swapIn":"01","swapOut":"1"}""", """{"swapIn":"18446744073709551616","swapOut":"1"}"""] {
      let bad = f"""{{"intervalMs":1,"swap":{invalid},"disks":{{}},"nets":{{}}}}"""
      insert(db, "1", 1, 1, payload, bad)
      db.begin()
      assert rollups.rebuild(db, "host", [0]) is Err(_)
      db.rollback()
      let _ = db.execute("DELETE FROM samples")?
    }
  }
}

type DeviceInput = {payload: Str, delta: Str}
type DeviceCase = {rows: List[DeviceInput], expected: Str}

test disk_and_network_rollups_match_node {
  let cases = json.decode(p"packages/xsh-receiver/fixtures/node/rollups_test/device_rollups.json".read_text()?)?.require(List[DeviceCase])?
  with db = sqlite.memory()? {
      let _ = db.execute("CREATE TABLE hosts (host_id TEXT PRIMARY KEY, collection TEXT)")?
      let _ = db.execute("CREATE TABLE samples (host_id TEXT, seq TEXT, at_ms INTEGER, mono_ms INTEGER, payload TEXT, delta TEXT)")?
      let _ = db.execute("CREATE TABLE rollups (host_id TEXT, resolution TEXT, bucket_ms INTEGER, coverage_ms INTEGER, partial INTEGER, payload TEXT, PRIMARY KEY(host_id, resolution, bucket_ms))")?
      let _ = db.execute("CREATE TABLE rollup_pending_hours (host_id TEXT, hour_ms INTEGER, PRIMARY KEY(host_id, hour_ms))")?
      let _ = db.execute("INSERT INTO hosts VALUES ('host', NULL)")?
    for scenario in cases {
      db.begin()
      let _ = db.execute("DELETE FROM samples")?
      for i in range(scenario.rows.len()) { insert(db, f"{i}", 60000 + i, i, scenario.rows[i].payload, scenario.rows[i].delta) }
      rollups.rebuild(db, "host", [60000])
      let rows = sqlite.rows(db, "SELECT payload, coverage_ms, partial FROM rollups")?.require(List[Row])?
      assert rows.len() == 1 and rows[0].payload == scenario.expected
      db.commit()
    }
  }
}

test invalid_device_deltas_fail_without_writing {
  with db = sqlite.memory()? {
    let _ = db.execute("CREATE TABLE hosts (host_id TEXT PRIMARY KEY, collection TEXT)")?
    let _ = db.execute("CREATE TABLE samples (host_id TEXT, seq TEXT, at_ms INTEGER, mono_ms INTEGER, payload TEXT, delta TEXT)")?
    let _ = db.execute("CREATE TABLE rollups (host_id TEXT, resolution TEXT, bucket_ms INTEGER, coverage_ms INTEGER, partial INTEGER, payload TEXT, PRIMARY KEY(host_id, resolution, bucket_ms))")?
    let _ = db.execute("CREATE TABLE rollup_pending_hours (host_id TEXT, hour_ms INTEGER, PRIMARY KEY(host_id, hour_ms))")?
    let _ = db.execute("INSERT INTO hosts VALUES ('host', NULL)")?
    let sample = """{"seq":"1","atMs":"1","monoMs":"1","cpuCount":1}"""
    for bad in [
      """{"intervalMs":1,"disks":{"8:0":{}},"nets":{}}""",
      """{"intervalMs":1,"disks":{"8:0":{"id":"8:1","name":"sda","reads":"1","readSectors":"2","writes":"3","writeSectors":"4"}},"nets":{}}""",
      """{"intervalMs":1,"disks":{"8:0":{"id":"8:0","name":"sda","reads":"18446744073709551616","readSectors":"2","writes":"3","writeSectors":"4"}},"nets":{}}""",
      """{"intervalMs":1,"disks":{"8:0":{"id":"8:0","name":"sda","reads":"1","readSectors":"2","writes":"3","writeSectors":"4","readMs":null}},"nets":{}}""",
      """{"intervalMs":1,"disks":{},"nets":{"eth0":{"id":"eth0","rxBytes":"01","rxPackets":"1","rxDrops":"1","rxErrors":"1","txBytes":"1","txPackets":"1","txErrors":"1"}}}""",
      """{"intervalMs":1,"disks":{},"nets":{"eth0":{"id":"eth0","rxBytes":"1","rxPackets":"1","rxDrops":"1","rxErrors":"1","txBytes":"1","txPackets":"1","txErrors":"1","txDrops":null}}}""",
    ] {
      insert(db, "1", 1, 1, sample, bad)
      db.begin()
      assert rollups.rebuild(db, "host", [0]) is Err(_)
      assert sqlite.rows(db, "SELECT payload, coverage_ms, partial FROM rollups")?.require(List[Row])?.is_empty()
      db.rollback()
      let _ = db.execute("DELETE FROM samples")?
    }
  }
}
