use rollups

type Entry = {payload: Str, delta: Str, mono: Int}
type Case = {rows: List[Entry], expected: Str}
type Row = {payload: Str}

test energy_and_services_match_node_rollups [fs, error] {
  let cases = json.decode(p"packages/xsh-receiver/fixtures/node/energy_rollup_test/rollups.json".read_text()?)?.require(List[Case])?
  for scenario in cases {
    with db = sqlite.memory()? {
      let _ = db.execute("CREATE TABLE hosts (host_id TEXT PRIMARY KEY, collection TEXT)")?
      let _ = db.execute("CREATE TABLE samples (host_id TEXT, at_ms INTEGER, mono_ms INTEGER, payload TEXT, delta TEXT)")?
      let _ = db.execute("CREATE TABLE rollups (host_id TEXT, resolution TEXT, bucket_ms INTEGER, coverage_ms INTEGER, partial INTEGER, payload TEXT, PRIMARY KEY(host_id, resolution, bucket_ms))")?
      let _ = db.execute("CREATE TABLE rollup_pending_hours (host_id TEXT, hour_ms INTEGER, PRIMARY KEY(host_id, hour_ms))")?
      let _ = db.execute("INSERT INTO hosts VALUES ('host', NULL)")?
      for row in scenario.rows { let _ = db.execute("INSERT INTO samples VALUES ('host', 60000, ?, ?, ?)", [row.mono, row.payload, row.delta])? }
      db.begin()
      rollups.rebuild(db, "host", [60000])
      let actual = sqlite.rows(db, "SELECT payload FROM rollups")?.require(List[Row])?
      assert actual.len() == 1
      if actual[0].payload != scenario.expected { test.fail(f"Node: {scenario.expected}; XSH: {actual[0].payload}") }
      db.rollback()
    }
  }
}

test invalid_energy_and_service_data_fail_without_writing {
  with db = sqlite.memory()? {
    let _ = db.execute("CREATE TABLE hosts (host_id TEXT PRIMARY KEY, collection TEXT)")?
    let _ = db.execute("CREATE TABLE samples (host_id TEXT, at_ms INTEGER, mono_ms INTEGER, payload TEXT, delta TEXT)")?
    let _ = db.execute("CREATE TABLE rollups (host_id TEXT, resolution TEXT, bucket_ms INTEGER, coverage_ms INTEGER, partial INTEGER, payload TEXT, PRIMARY KEY(host_id, resolution, bucket_ms))")?
    let _ = db.execute("CREATE TABLE rollup_pending_hours (host_id TEXT, hour_ms INTEGER, PRIMARY KEY(host_id, hour_ms))")?
    let _ = db.execute("INSERT INTO hosts VALUES ('host', NULL)")?
    let delta = """{"intervalMs":1,"disks":{},"nets":{}}"""
    for field in [
      """"gpu":null""", """"gpu":{"active":"18446744073709551616","total":"1"}""", """"power":null""", """"power":{"batteryMwSum":"1"}""",
      """"services":null""", """"services":[{"name":"a","cpuUsec":"01"}]""", """"services":[{"name":"a","unavailable":true,"cpuUsec":"1"}]""", """"services":[{"name":"a","cpuUsec":"1"},{"name":"a","cpuUsec":"2"}]""",
    ] {
      let payload = f"""{{"seq":"1","atMs":"1","monoMs":"1","cpuCount":1,{field}}}"""
      let _ = db.execute("INSERT INTO samples VALUES ('host', 1, 1, ?, ?)", [payload, delta])?
      db.begin()
      assert rollups.rebuild(db, "host", [0]) is Err(_)
      assert sqlite.rows(db, "SELECT payload FROM rollups")?.require(List[Row])?.is_empty()
      db.rollback()
      let _ = db.execute("DELETE FROM samples")?
    }
    let payload = """{"seq":"1","atMs":"1","monoMs":"1","cpuCount":1}"""
    for field in [
      """"gpu":null""", """"gpu":{"active":"01","total":"1"}""", """"power":{}""", """"power":{"systemMwSum":"1"}""", """"services":null""",
      """"services":{"a":{"cpuUsec":"1","ioReadBytes":"1"}}""", """"services":{"a":{"cpuUsec":"18446744073709551616"}}""", """"services":{"Bad":{"cpuUsec":"1"}}""",
    ] {
      let bad = f"""{{"intervalMs":1,"disks":{{}},"nets":{{}},{field}}}"""
      let _ = db.execute("INSERT INTO samples VALUES ('host', 1, 1, ?, ?)", [payload, bad])?
      db.begin()
      assert rollups.rebuild(db, "host", [0]) is Err(_)
      assert sqlite.rows(db, "SELECT payload FROM rollups")?.require(List[Row])?.is_empty()
      db.rollback()
      let _ = db.execute("DELETE FROM samples")?
    }
  }
}
