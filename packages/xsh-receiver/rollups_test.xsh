use rollups

type Row = {payload: Str, coverage_ms: Int, partial: Int}
type Pending = {hour_ms: Int}

proc insert(db: SqliteDb, seq: Str, at: Int, mono: Int, payload: Str, delta: Str) -> Result[Unit, Error] {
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
    let source = r"""
import {rollupFromRaw} from './cloudflare/src/aggregate.ts';
const rows = JSON.parse(process.argv[1]);
process.stdout.write(JSON.stringify(rollupFromRaw(rows, 60000, 60000, null)));
"""
    let input = f"""[{{"sample":{sample1},"delta":{delta1}}},{{"sample":{sample2},"delta":{delta2}}},{{"sample":{sample3},"delta":{delta3}}}]"""
    let expected = run.text node --input-type=module -e $source $input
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
    let _ = db.execute("UPDATE hosts SET collection = '{}' WHERE host_id = 'host'")?
    db.begin()
    assert rollups.rebuild(db, "host", [0]) is Err(_)
    db.rollback()
  }
}
