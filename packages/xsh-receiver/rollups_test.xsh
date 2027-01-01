use fixture
use rollups
use storage
use wire

type Row = {payload: Str, coverage_ms: Int, partial: Int}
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
  let source = r"""
import {computeDelta} from './cloudflare/src/delta.ts';
import {rollupFromRaw} from './cloudflare/src/aggregate.ts';
const phase = Number(process.argv[1]), bucket = Number(process.argv[2]);
const sample = (seq, atMs, monoMs, n) => ({seq: String(seq), atMs: String(atMs), monoMs: String(monoMs), cpu: {idle: String(n), system: String(n), total: String(n), user: String(n)}});
const samples = [sample(1, 59999, 1000, 10), sample(3, 120000, 61000, 40)];
if (phase >= 2) samples.push(sample(2, 60000, 31000, 20));
if (phase >= 3) samples.push(sample(4, 180000, 181000, 5));
samples.sort((a, b) => Number(a.monoMs) - Number(b.monoMs));
const rows = samples.map((s, i) => ({sample: s, delta: computeDelta(samples[i - 1], s, i ? Number(s.monoMs) - Number(samples[i - 1].monoMs) : 0)})).filter(row => Number(row.sample.atMs) >= bucket && Number(row.sample.atMs) < bucket + 60000);
process.stdout.write(JSON.stringify(rollupFromRaw(rows, bucket, 60000, null)));
"""
  let phase_arg = f"{phase}"
  let bucket_arg = f"{bucket}"
  let expected = run.text node --input-type=module -e $source $phase_arg $bucket_arg
  let decoded = json.decode(expected)?.require(RowPayload?)?
  if decoded == null { assert actual.is_empty(); return }
  assert actual.len() == 1 and actual[0].payload == expected
  assert actual[0].coverage_ms == decoded.coverageMs
  assert actual[0].partial == (if decoded.partial { 1 } else { 0 })
}

type RowPayload = {coverageMs: Int, partial: Bool}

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

proc uptime_case(samples: List[Str]) {
  with db = sqlite.memory()? {
    let _ = db.execute("CREATE TABLE hosts (host_id TEXT PRIMARY KEY, collection TEXT)")?
    let _ = db.execute("CREATE TABLE samples (host_id TEXT, seq TEXT, at_ms INTEGER, mono_ms INTEGER, payload TEXT, delta TEXT)")?
    let _ = db.execute("CREATE TABLE rollups (host_id TEXT, resolution TEXT, bucket_ms INTEGER, coverage_ms INTEGER, partial INTEGER, payload TEXT, PRIMARY KEY(host_id, resolution, bucket_ms))")?
    let _ = db.execute("CREATE TABLE rollup_pending_hours (host_id TEXT, hour_ms INTEGER, PRIMARY KEY(host_id, hour_ms))")?
    let _ = db.execute("INSERT INTO hosts VALUES ('host', NULL)")?
    let delta = """{"intervalMs":1000,"disks":{},"nets":{}}"""
    var rows = []
    for i in range(samples.len()) {
      insert(db, f"{i}", 60000 + i, i, samples[i], delta)
      rows += [f"""{{"sample":{samples[i]},"delta":{delta}}}"""]
    }
    let input = f"[{rows.join(",")}]"
    let source = r"""
import {rollupFromRaw} from './cloudflare/src/aggregate.ts';
process.stdout.write(JSON.stringify(rollupFromRaw(JSON.parse(process.argv[1]), 60000, 60000, null)));
"""
    let expected = run.text node --input-type=module -e $source $input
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
  uptime_case([empty, uptime, cpu, both])
  uptime_case([cpu, uptime, both])
  uptime_case([both])
  uptime_case([empty])
}

test uptime_u64_and_large_sum_match_node {
  let maximum = """{"seq":"1","atMs":"60000","monoMs":"1","uptimeMs":"18446744073709551615"}"""
  let rounding = """{"seq":"2","atMs":"60001","monoMs":"2","uptimeMs":"9007199254740993"}"""
  uptime_case([maximum, rounding])
  var samples = [maximum for _ in range(60)]
  uptime_case(samples)
}

test load_gauges_match_node_order_sums_and_omissions {
  let empty = """{"seq":"0","atMs":"60000","monoMs":"0"}"""
  let load = """{"seq":"1","atMs":"60001","monoMs":"1","load":{"one":"0.100","five":"0.001","fifteen":"999999.999"}}"""
  let cpu = """{"seq":"2","atMs":"60002","monoMs":"2","cpuCount":8}"""
  let uptime = """{"seq":"3","atMs":"60003","monoMs":"3","uptimeMs":"123"}"""
  let both = """{"seq":"4","atMs":"60004","monoMs":"4","load":{"one":"0.200","five":"0.002","fifteen":"0.001"},"uptimeMs":"2","cpuCount":4}"""
  uptime_case([empty, load, both])
  uptime_case([cpu, load, uptime, both])
  uptime_case([uptime, cpu, load, both])
  uptime_case([both])
  uptime_case([empty])
  let values = ["0.001", "0.100", "0.200", "0.333", "1.001", "999999.999"]
  var many: List[Str] = []
  for i in range(60) {
    let one = values[i % values.len()]
    let five = values[(i * 3) % values.len()]
    let fifteen = values[(i * 5) % values.len()]
    many += [f"""{{"seq":"{i}","atMs":"60000","monoMs":"{i}","load":{{"one":"{one}","five":"{five}","fifteen":"{fifteen}"}}}}"""]
  }
  uptime_case(many)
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
