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

type CadenceCase = {profile: Str?, rows: List[MemoryInput], expected: Str}

test registered_cadence_minute_matches_node {
  let source = r"""
import {parseCollection} from './cloudflare/src/collection.ts';
import {rollupFromRaw} from './cloudflare/src/aggregate.ts';
const scenarios = [
  [null,[47999]], [null,[48000]],
  [{profile:'persistent'},[15000,15000,15000,2999]], [{profile:'persistent'},[15000,15000,15000,3000]],
  [{profile:'persistent',sampleIntervalMs:20001,uploadIntervalMs:30001,maxQueueSamples:2},[20001,20001,8000]],
  [{profile:'persistent',sampleIntervalMs:20001,uploadIntervalMs:30001,maxQueueSamples:2},[20001,20001,8001]],
  [{profile:'economical'},[47999]], [{profile:'economical'},[48000]], [{profile:'economical'},[120000]],
  [{profile:'economical',sampleIntervalMs:120000,uploadIntervalMs:125000,maxQueueSamples:2},[95999]],
  [{profile:'economical',sampleIntervalMs:120000,uploadIntervalMs:125000,maxQueueSamples:2},[96000]]
];
const cases=scenarios.map(([profile,intervals])=>{
  const resolved=profile===null ? null : parseCollection(profile);
  if (resolved!==null && !resolved.ok) throw new Error(resolved.message);
  const rows=intervals.map((elapsed,i)=>({sample:{seq:String(i+1),atMs:String(60000+i),monoMs:String(i+1),cpuCount:4},delta:{intervalMs:elapsed,disks:{},nets:{}}}));
  return {profile:profile===null ? null : JSON.stringify(resolved.collection),rows:rows.map(row=>({payload:JSON.stringify(row.sample),delta:JSON.stringify(row.delta)})),expected:JSON.stringify(rollupFromRaw(rows,60000,60000,resolved?.collection.sampleIntervalMs ?? null))};
});
process.stdout.write(JSON.stringify(cases));
"""
  let output = run.text node --input-type=module -e $source
  let cases = json.decode(output)?.require(List[CadenceCase])?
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
  var many = []
  for i in range(60) {
    let one = values[i % values.len()]
    let five = values[i * 3 % values.len()]
    let fifteen = values[i * 5 % values.len()]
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

type MemoryInput = {payload: Str, delta: Str}
type MemoryCase = {rows: List[MemoryInput], expected: Str}

test memory_rollups_match_node_gauges_swap_and_counter_resets {
  let source = r"""
import {computeDelta} from './cloudflare/src/delta.ts';
import {rollupFromRaw} from './cloudflare/src/aggregate.ts';
const mem = (total, available, swapTotal, swapFree, extra = {}) => ({total, available, swapTotal, swapFree, ...extra});
const sample = (i, extra) => ({seq:String(i), atMs:String(60000+i), monoMs:String(i*1000), ...extra});
const cases = [
 [sample(1,{mem:mem('100','60','50','30')}), sample(2,{load:{one:'0.100',five:'0.200',fifteen:'0.300'},mem:mem('200','90','70','40',{pressure:'warn',swapIn:'4',swapOut:'8'})}), sample(3,{mem:mem('120','100','20','30',{pressure:'critical',swapIn:'10',swapOut:'20'})}), sample(4,{mem:mem('99','1','8','0',{pressure:'normal',swapIn:'1',swapOut:'21'})})],
 [sample(1,{cpuCount:4}),sample(2,{mem:mem('18446744073709551615','9007199254740993','18446744073709551615','9007199254740993',{pressure:'critical',swapIn:'0',swapOut:'0'})}),sample(3,{uptimeMs:'1',mem:mem('18446744073709551615','9007199254740993','18446744073709551615','9007199254740993',{swapIn:'18446744073709551615',swapOut:'18446744073709551615'})}),sample(4,{mem:mem('1','2','3','4',{swapIn:'0',swapOut:'0'})})],
 [sample(1,{mem:mem('1','2','3','4',{pressure:'normal'})}), sample(2,{load:{one:'0.001',five:'0.002',fifteen:'0.003'}}), sample(3,{mem:mem('7','8','9','10',{pressure:'warn'})})],
 [sample(1,{mem:mem('1','2','3','4',{swapIn:'0',swapOut:'0'})}),sample(2,{mem:mem('1','2','3','4',{swapIn:'18446744073709551615',swapOut:'18446744073709551615'})}),sample(3,{mem:mem('1','2','3','4',{swapIn:'0',swapOut:'0'})}),sample(4,{mem:mem('1','2','3','4',{swapIn:'18446744073709551615',swapOut:'18446744073709551615'})})]
];
cases.push(Array.from({length: 60}, (_, i) => sample(i + 1, {mem:mem('18446744073709551615','9007199254740993','0','18446744073709551615')})));
const result = cases.map(samples => {
 const rows = samples.map((sample,i) => ({sample,delta:computeDelta(samples[i-1],sample,i ? 1000 : 0)}));
 return {rows:rows.map(row => ({payload:JSON.stringify(row.sample),delta:JSON.stringify(row.delta)})),expected:JSON.stringify(rollupFromRaw(rows,60000,60000,null))};
});
process.stdout.write(JSON.stringify(result));
"""
  let output = run.text node --input-type=module -e $source
  let cases = json.decode(output)?.require(List[MemoryCase])?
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
  let source = r"""
import {computeDelta} from './cloudflare/src/delta.ts';
import {rollupFromRaw} from './cloudflare/src/aggregate.ts';
const disk=(id,n,extra={})=>({id,name:'disk',reads:String(n),readSectors:String(n),writes:String(n),writeSectors:String(n),...extra});
const net=(id,n,extra={})=>({id,rxBytes:String(n),rxPackets:String(n),rxDrops:String(n),rxErrors:String(n),txBytes:String(n),txPackets:String(n),txErrors:String(n),...extra});
const sample=(i,disks,nets)=>({seq:String(i),atMs:String(60000+i),monoMs:String(i*1000),cpuCount:4,disks,nets});
const snapshots=[
 sample(1,[disk('8:0',0,{readMs:'0',ioMs:'0',weightedIoMs:'0'}),disk('8:1',3)],[net('eth0',0),net('10',0),net('2',0),net('constructor',0)]),
 sample(2,[disk('8:0',10,{readMs:'4',ioMs:'2',weightedIoMs:'6'}),disk('8:1',5,{writeMs:'10'}),disk('8:2',1)],[net('eth0',10,{txDrops:'2'}),net('10',10),net('2',10),net('constructor',3)]),
 sample(3,[disk('8:1',7,{writeMs:'12'}),disk('8:0',20,{readMs:'8',ioMs:'5',writeMs:'3',weightedIoMs:'9'}),disk('8:2',7)],[net('2',20),net('01',5),net('eth0',20,{txDrops:'4'}),net('10',20),net('constructor',5)]),
 sample(4,[disk('8:0',1),disk('8:1',10,{writeMs:'20'})],[net('2',2),net('eth0',22),net('01',7)]),
];
const extreme=[sample(1,[disk('8:0',0)],[net('9',0)]),sample(2,[disk('8:0','18446744073709551615')],[net('9','18446744073709551615')]),sample(3,[disk('8:0',0)],[net('9',0)]),sample(4,[disk('8:0','18446744073709551615')],[net('9','18446744073709551615')])];
const cases=[[snapshots[0],snapshots[2],snapshots[3]],snapshots,extreme];
process.stdout.write(JSON.stringify(cases.map(samples=>{
 const rows=samples.map((sample,i)=>({sample,delta:computeDelta(samples[i-1],sample,i ? Number(sample.monoMs)-Number(samples[i-1].monoMs) : 0)}));
 return {rows:rows.map(row=>({payload:JSON.stringify({seq:row.sample.seq,atMs:row.sample.atMs,monoMs:row.sample.monoMs,cpuCount:4}),delta:JSON.stringify(row.delta)})),expected:JSON.stringify(rollupFromRaw(rows,60000,60000,null))};
})));
"""
  let output = run.text node --input-type=module -e $source
  let cases = json.decode(output)?.require(List[DeviceCase])?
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
