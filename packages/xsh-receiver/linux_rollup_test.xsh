use rollups

type Entry = {payload: Str, delta: Str, mono: Int}
type Case = {rows: List[Entry], expected: Str}
type Row = {payload: Str}

test linux_rollups_match_production_node [fs, error] {
  let cases = json.decode(p"packages/xsh-receiver/fixtures/node/linux_rollup_test/cases.json".read_text()?)?.require(List[Case])?
  for scenario in cases {
    with db = sqlite.memory()? {
      let _ = db.execute("CREATE TABLE hosts (host_id TEXT PRIMARY KEY, collection TEXT)")?
      let _ = db.execute("CREATE TABLE samples (host_id TEXT, at_ms INTEGER, mono_ms INTEGER, payload TEXT, delta TEXT)")?
      let _ = db.execute("CREATE TABLE rollups (host_id TEXT, resolution TEXT, bucket_ms INTEGER, coverage_ms INTEGER, partial INTEGER, payload TEXT, PRIMARY KEY(host_id, resolution, bucket_ms))")?
      let _ = db.execute("CREATE TABLE rollup_pending_hours (host_id TEXT, hour_ms INTEGER, PRIMARY KEY(host_id, hour_ms))")?
      let _ = db.execute("INSERT INTO hosts VALUES ('host', NULL)")?
      for row in scenario.rows {
        let _ = db.execute("INSERT INTO samples VALUES ('host', ?, ?, ?, ?)", [1793510400000, row.mono, row.payload, row.delta])?
      }
      db.begin()
      rollups.rebuild(db, "host", [1793510400000])
      let actual = sqlite.rows(db, "SELECT payload FROM rollups")?.require(List[Row])?
      assert actual.len() == 1
      if actual[0].payload != scenario.expected { test.fail(f"Node: {scenario.expected}; XSH: {actual[0].payload}") }
      db.rollback()
    }
  }
}

test invalid_linux_samples_fail_closed {
  with db = sqlite.memory()? {
    let _ = db.execute("CREATE TABLE hosts (host_id TEXT PRIMARY KEY, collection TEXT)")?
    let _ = db.execute("CREATE TABLE samples (host_id TEXT, at_ms INTEGER, mono_ms INTEGER, payload TEXT, delta TEXT)")?
    let _ = db.execute("CREATE TABLE rollups (host_id TEXT, resolution TEXT, bucket_ms INTEGER, coverage_ms INTEGER, partial INTEGER, payload TEXT, PRIMARY KEY(host_id, resolution, bucket_ms))")?
    let _ = db.execute("CREATE TABLE rollup_pending_hours (host_id TEXT, hour_ms INTEGER, PRIMARY KEY(host_id, hour_ms))")?
    let _ = db.execute("INSERT INTO hosts VALUES ('host', NULL)")?
    let delta = """{"intervalMs":0,"disks":{},"nets":{}}"""
    for field in [
      """"psi":null""", """"psi":{}""", """"psi":{"cpu":{"some10":"1.00","some60":"1.00","some300":"1.00","total":"0","full10":"1.00"}}""",
      """"filesystems":null""", """"filesystems":[{"id":"bad","type":"ext4","total":"1","available":"1"}]""", """"filesystems":[{"id":"/","type":"ext4","total":"01","available":"1"}]""",
      """"block":null""", """"block":{"buckets":[],"count":"1","totalUs":"1","minUs":"1","maxUs":"1"}""",
    ] {
      let payload = f"""{{"seq":"1","atMs":"1","monoMs":"1","cpuCount":1,{field}}}"""
      let _ = db.execute("INSERT INTO samples VALUES ('host', 1, 1, ?, ?)", [payload, delta])?
      db.begin()
      assert rollups.rebuild(db, "host", [0]) is Err(_)
      assert sqlite.rows(db, "SELECT payload FROM rollups")?.require(List[Row])?.is_empty()
      db.rollback()
      let _ = db.execute("DELETE FROM samples")?
    }
  }
}
